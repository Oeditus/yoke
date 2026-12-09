defmodule Yoke.CurePlugins do
  @moduledoc """
  Runs Cure Language Plugins (`cure_ast`, `cure_check`, `cure_fmt`, `cure_trust`)
  on diffs during code reviews and project audits, with opt-out support.

  Mirrors `Yoke.ElixirPlugins` for Cure projects:
    * Only invoked when `cwd` is a Cure project (`Cure.toml`, `cure.json`, or `*.cure` files)
    * Respects opt-out via `cure_plugins: false`, `YOKE_CURE_PLUGINS=false`, or
      `"cure_plugins": false` in `.yoke/config.json`
    * Computes proof-coverage metrics (modules, proof containers, proof chains,
      unproved assumption count) alongside static and compiler diagnostics
  """

  alias Yoke.Config
  alias Yoke.Cure.{AST, Checks, Compiler}
  alias Yoke.Cure.Checks.{Finding, Tips}

  @plugins ~w(cure_ast cure_check cure_fmt cure_trust)
  @max_findings_in_prompt 25

  @doc "Returns the supported Cure language plugin names in run order."
  @spec plugins() :: [String.t()]
  def plugins, do: @plugins

  @doc "Returns `true` when `cwd` is a Cure project."
  @spec cure_project?(String.t()) :: boolean()
  def cure_project?(cwd \\ ".") do
    Compiler.has_manifest?(cwd) or
      Compiler.discover_cure_files(cwd) != []
  end

  @doc """
  Returns `true` unless Cure language plugins have been opted out via `opts`,
  `YOKE_CURE_PLUGINS`, or `config.json` (`"cure_plugins": false`).
  """
  @spec enabled?(String.t(), keyword()) :: boolean()
  def enabled?(cwd \\ ".", opts \\ []) do
    case Keyword.get(opts, :cure_plugins) do
      val when is_boolean(val) ->
        val

      _ ->
        case env_toggle("YOKE_CURE_PLUGINS") do
          val when is_boolean(val) -> val
          nil -> config_enabled?(cwd)
        end
    end
  end

  @doc """
  Runs Cure plugins on changed `.cure` files in `cwd`.

  Options:
    * `:changed_files` — explicit list or `MapSet` of changed relative file paths
    * `:base_ref` — git revision to diff against when `:changed_files` is omitted
    * `:cure_plugins` — boolean override
    * `:plugins` — explicit subset of `plugins/0`
    * `:runner` — injectable `(bin, args, cwd) -> {output, exit_code}` for tests
  """
  @spec run_on_diff(String.t(), keyword()) :: {:ok, map()}
  def run_on_diff(cwd \\ ".", opts \\ []) do
    cond do
      not cure_project?(cwd) ->
        {:ok, skipped(:not_cure)}

      not enabled?(cwd, opts) ->
        {:ok, skipped(:opted_out)}

      true ->
        do_run_on_diff(cwd, opts)
    end
  end

  @doc """
  Computes proof-coverage metrics across a list of `.cure` file paths.
  """
  @spec proof_metrics([String.t()]) :: map()
  def proof_metrics(full_paths) when is_list(full_paths) do
    initial = %{
      files: length(full_paths),
      modules: 0,
      proofs: 0,
      inline_proofs: 0,
      fsms: 0,
      functions: 0,
      proof_chains: 0,
      pipe_calls: 0,
      tips: 0
    }

    acc =
      Enum.reduce(full_paths, initial, fn path, stats ->
        case AST.parse_file(path) do
          {:ok, ast} ->
            s = AST.summarize(ast)
            tip_count = length(Tips.check(ast, file: path))

            %{
              stats
              | modules: stats.modules + length(s.modules),
                proofs: stats.proofs + length(s.proofs),
                inline_proofs: stats.inline_proofs + Map.get(s, :inline_proofs, 0),
                fsms: stats.fsms + length(s.fsms),
                functions: stats.functions + length(s.functions),
                proof_chains: stats.proof_chains + s.proof_chains,
                pipe_calls: stats.pipe_calls + s.pipe_calls,
                tips: stats.tips + tip_count
            }

          _ ->
            stats
        end
      end)

    total_proofs = acc.proofs + acc.inline_proofs

    ratio =
      if acc.modules > 0 do
        Float.round(total_proofs / acc.modules, 2)
      else
        0.0
      end

    Map.put(acc, :proof_to_module_ratio, ratio)
  end

  @doc "Formats a Cure plugin report for LLM review/audit prompts."
  @spec format_for_prompt(map() | nil) :: String.t()
  def format_for_prompt(nil), do: ""
  def format_for_prompt(%{skipped: true}), do: ""

  def format_for_prompt(%{results: results, metrics: metrics, files: files}) do
    inline_proofs = Map.get(metrics, :inline_proofs, 0)
    tips = Map.get(metrics, :tips, 0)

    metrics_line =
      "Proof metrics (#{length(files)} changed file(s)): " <>
        "modules=#{metrics.modules}, proofs=#{metrics.proofs}, inline_proofs=#{inline_proofs} " <>
        "(ratio #{metrics.proof_to_module_ratio}), proof_chains=#{metrics.proof_chains}, " <>
        "fsms=#{metrics.fsms}, pipes=#{metrics.pipe_calls}, tips=#{tips}."

    sections =
      Enum.map_join(results, "\n\n", fn r ->
        header = "### Cure Plugin: #{r.plugin} (#{r.status})"

        body =
          if r.output == "", do: "Clean.", else: truncate_lines(r.output, @max_findings_in_prompt)

        "#{header}\n#{body}"
      end)

    "#{metrics_line}\n\n#{sections}"
  end

  def format_for_prompt(_), do: ""

  @doc "Formats a concise one-line summary for audit display."
  @spec format_summary(map() | nil) :: String.t() | nil
  def format_summary(nil), do: nil
  def format_summary(%{skipped: true}), do: nil

  def format_summary(%{results: results, metrics: metrics}) do
    statuses = Enum.map_join(results, ", ", fn r -> "#{r.plugin}: #{r.status}" end)
    total_proofs = metrics.proofs + Map.get(metrics, :inline_proofs, 0)
    tips = Map.get(metrics, :tips, 0)
    tips_part = if tips > 0, do: ", #{tips} tip(s)", else: ""

    "Cure plugins (#{statuses}) • Proofs: #{total_proofs}/#{metrics.modules} modules, #{metrics.proof_chains} proof chain(s)#{tips_part}"
  end

  def format_summary(_), do: nil

  # ---------------------------------------------------------------------
  # Internal execution
  # ---------------------------------------------------------------------

  defp do_run_on_diff(cwd, opts) do
    rel_files = resolve_changed_cure_files(cwd, opts)

    if rel_files == [] do
      {:ok, skipped(:no_cure_diff_files)}
    else
      full_paths = Enum.map(rel_files, &Path.join(cwd, &1))
      selected = Keyword.get(opts, :plugins) || @plugins
      metrics = proof_metrics(full_paths)

      results =
        Enum.map(selected, fn plugin ->
          run_plugin(plugin, rel_files, full_paths, cwd, opts)
        end)

      {:ok,
       %{
         skipped: false,
         files: rel_files,
         metrics: metrics,
         results: results
       }}
    end
  end

  defp run_plugin("cure_ast", _rel_files, full_paths, cwd, _opts) do
    {findings, errors} = Checks.check_files(full_paths, cwd: cwd)

    rel_findings =
      Enum.map(findings, fn f ->
        if is_binary(f.file), do: %{f | file: Path.relative_to(f.file, cwd)}, else: f
      end)

    lines =
      Enum.map(rel_findings, &Finding.format_line/1) ++
        Enum.map(errors, fn {p, r} ->
          "#{Path.relative_to(p, cwd)}:1 [HIGH] cure.parse: #{inspect(r)}"
        end)

    %{
      plugin: "cure_ast",
      status: if(lines == [], do: :ok, else: :findings),
      output: Enum.join(lines, "\n")
    }
  end

  defp run_plugin("cure_check", rel_files, _full_paths, cwd, opts) do
    case Compiler.check(rel_files, Keyword.put(opts, :cwd, cwd)) do
      {:ok, output} ->
        if Compiler.extract_tip_codes(output) != [] do
          %{plugin: "cure_check", status: :ok, output: output}
        else
          %{plugin: "cure_check", status: :ok, output: ""}
        end

      {:error, msg} ->
        %{plugin: "cure_check", status: :findings, output: msg}
    end
  end

  defp run_plugin("cure_fmt", rel_files, _full_paths, cwd, opts) do
    run_per_file_cli("cure_fmt", rel_files, fn file ->
      Compiler.fmt_check(file, Keyword.put(opts, :cwd, cwd))
    end)
  end

  defp run_plugin("cure_trust", rel_files, full_paths, cwd, opts) do
    modules =
      full_paths
      |> Enum.flat_map(fn path ->
        case AST.parse_file(path) do
          {:ok, ast} -> AST.summarize(ast).modules
          _ -> []
        end
      end)
      |> Enum.uniq()

    trusted_touched? =
      Enum.any?(modules, &String.starts_with?(&1, "Trusted.")) or
        Enum.any?(rel_files, fn p ->
          down = String.downcase(p)
          String.contains?(down, "/trusted/") or String.starts_with?(down, "trusted/")
        end)

    module_result =
      if modules == [] do
        %{plugin: "cure_trust", status: :ok, output: ""}
      else
        run_per_file_cli("cure_trust", modules, fn mod ->
          Compiler.audit_trust(mod, Keyword.put(opts, :cwd, cwd))
        end)
      end

    if trusted_touched? do
      case Compiler.audit_trust_check(Keyword.put(opts, :cwd, cwd)) do
        {:ok, _out} ->
          module_result

        {:error, msg} ->
          combined =
            [module_result.output, "[Trusted.* contract] #{msg}"]
            |> Enum.reject(&(&1 == ""))
            |> Enum.join("\n")

          %{plugin: "cure_trust", status: :findings, output: combined}
      end
    else
      module_result
    end
  end

  defp run_plugin(other, _rel_files, _full_paths, _cwd, _opts) do
    %{plugin: other, status: :skipped, output: "Unknown Cure plugin"}
  end

  defp run_per_file_cli(plugin, targets, fun) do
    if Compiler.available?() or is_function(fun, 1) do
      outcomes =
        Enum.map(targets, fn target ->
          case fun.(target) do
            {:ok, _out} -> {:ok, target, ""}
            {:error, msg} -> {:error, target, msg}
          end
        end)

      errors = Enum.filter(outcomes, fn {status, _, _} -> status == :error end)

      if errors == [] do
        %{plugin: plugin, status: :ok, output: ""}
      else
        body = Enum.map_join(errors, "\n", fn {:error, target, msg} -> "[#{target}] #{msg}" end)
        %{plugin: plugin, status: :findings, output: body}
      end
    else
      %{plugin: plugin, status: :skipped, output: "cure CLI unavailable"}
    end
  end

  defp resolve_changed_cure_files(cwd, opts) do
    candidates =
      case Keyword.get(opts, :changed_files) do
        list when is_list(list) ->
          list

        %MapSet{} = set ->
          MapSet.to_list(set)

        _ ->
          git_changed_files(cwd, Keyword.get(opts, :base_ref))
      end

    candidates
    |> Enum.filter(fn path ->
      String.ends_with?(path, ".cure") and File.regular?(Path.join(cwd, path))
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp git_changed_files(cwd, base_ref) do
    args =
      if is_binary(base_ref) and base_ref != "",
        do: ["diff", "--name-only", base_ref],
        else: ["diff", "--name-only"]

    case System.cmd("git", args, cd: cwd, stderr_to_stdout: true) do
      {out, 0} ->
        out
        |> String.split("\n", trim: true)
        |> case do
          [] -> Compiler.discover_cure_files(cwd)
          files -> files
        end

      _ ->
        Compiler.discover_cure_files(cwd)
    end
  rescue
    _ -> Compiler.discover_cure_files(cwd)
  end

  defp skipped(reason), do: %{skipped: true, reason: reason, results: [], files: [], metrics: %{}}

  defp env_toggle(var) do
    case System.get_env(var) do
      val when val in ["0", "false", "FALSE", "no", "NO"] -> false
      val when val in ["1", "true", "TRUE", "yes", "YES"] -> true
      _ -> nil
    end
  end

  defp config_enabled?(cwd) do
    case Config.load_config(cwd) do
      %{"cure_plugins" => false} -> false
      _ -> true
    end
  rescue
    _ -> true
  end

  defp truncate_lines(text, max_lines) do
    lines = String.split(text, "\n")

    if length(lines) > max_lines do
      Enum.take(lines, max_lines)
      |> Kernel.++(["... (#{length(lines) - max_lines} more line(s) truncated)"])
      |> Enum.join("\n")
    else
      text
    end
  end
end
