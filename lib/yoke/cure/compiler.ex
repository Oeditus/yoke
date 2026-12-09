defmodule Yoke.Cure.Compiler do
  @moduledoc """
  Tiered wrapper around the `cure` CLI compiler and verification tools.

  Uses `Yoke.Hands.Environment.build/1` for scrubbed subprocess environments and
  supports an injectable `:runner` (`(bin, args, cwd) -> {output, exit_code}`)
  for deterministic testing.

  Automatically enriches compiler errors (`Eddd`) with `cure explain <Eddd>`
  when `auto_explain_errors: true` (the default).
  """

  alias Yoke.Cure.AST
  alias Yoke.Cure.Config
  alias Yoke.Hands.Environment

  @error_code_regex ~r/\b(E\d{3,4})\b/
  @tip_code_regex ~r/\b(H\d{3})\b/
  @proof_hole_regex ~r/(?:\?[a-zA-Z_][a-zA-Z0-9_]*|\bunsolved goal\b|\bopen goal\b|\bproof hole\b|\btactic failed\b|\bproof failed\b)/i
  @max_explained_codes 3
  @ignored_dirs MapSet.new(~w(_build deps node_modules .git .yoke tmp target dist build))

  @type runner :: (String.t(), [String.t()], String.t() -> {String.t(), non_neg_integer()})

  @doc """
  Resolves the `cure` executable path, or `nil` if unavailable.

  Symlinks (including parent directory symlinks) are resolved to their real path
  because Erlang's `escript` archive loader fails to load `cure_escript:main/1`
  when invoked through a symlinked parent directory.
  """
  @spec executable() :: String.t() | nil
  def executable do
    raw =
      if Code.ensure_loaded?(Ragex.Cure.Loader) and
           function_exported?(Ragex.Cure.Loader, :find_executable, 0) do
        Ragex.Cure.Loader.find_executable() || System.find_executable("cure")
      else
        System.find_executable("cure")
      end

    resolve_realpath(raw)
  end

  @doc "Returns `true` when the `cure` CLI binary is available."
  @spec available?() :: boolean()
  def available?, do: is_binary(executable())

  @doc """
  Runs `cure check <target...>` (type-check + refinement/proof check + compiler
  tips `H001`–`H019` without codegen).

  Accepts a single path string or a list of file paths (Cure v0.40.0 multi-file
  `cure check`). Pass `tips: false` (or `hints: false`) to append `--no-tips`.
  """
  @spec check(String.t() | [String.t()], keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def check(target \\ ".", opts \\ []) do
    targets =
      case target do
        list when is_list(list) -> list
        path when is_binary(path) -> [path]
      end

    no_tips? =
      Keyword.get(opts, :tips) == false or Keyword.get(opts, :hints) == false

    flags = if no_tips?, do: ["--no-tips"], else: []
    run_cure(["check" | flags ++ targets], opts)
  end

  @doc """
  Runs `cure compile [target]`.

  When `target` is `nil` or `""`, compiles the entire `Cure.toml` project
  (Cure v0.40.0 project-wide `cure compile`). Pass `hints: true` (or
  `tips: true`) to emit compiler tips (`H001`–`H019`) via `--hints`.
  """
  @spec compile(String.t() | nil, keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def compile(target \\ nil, opts \\ []) do
    hints? = Keyword.get(opts, :hints, false) == true or Keyword.get(opts, :tips, false) == true
    flags = if hints?, do: ["--hints"], else: []

    target_args =
      if is_binary(target) and target != "", do: [target], else: []

    run_cure(["compile" | flags ++ target_args], opts)
  end

  @doc """
  Runs `cure fmt --check <target>` (Cure v0.39.0's fail-closed algebra formatter
  by default; pass `mode: :safe | :aggressive | :ast` to override).
  """
  @spec fmt_check(String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def fmt_check(target \\ ".", opts \\ []) do
    mode_flag =
      case Keyword.get(opts, :mode) do
        :safe -> ["--safe"]
        :aggressive -> ["--aggressive"]
        :ast -> ["--ast"]
        _ -> []
      end

    run_cure(["fmt", "--check"] ++ mode_flag ++ [target], opts)
  end

  @doc "Runs `cure test --doctests` (plus any extra args)."
  @spec test(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def test(opts \\ []) do
    extra = Keyword.get(opts, :args, [])
    run_cure(["test", "--doctests" | extra], opts)
  end

  @doc "Runs `cure verify --strict [target]`."
  @spec verify(String.t() | nil, keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def verify(target \\ nil, opts \\ []) do
    args =
      if is_binary(target) and target != "",
        do: ["verify", "--strict", target],
        else: ["verify", "--strict"]

    run_cure(args, opts)
  end

  @doc """
  Runs `cure audit trust <Module>` to print unproved assumptions reachable from a module.

  Supports Cure v0.39.0 flags:
    * `:path` — extra project source root (`--path <dir>`)
    * `:format` — `:text` (default) or `:json` (`--format <fmt>`)
    * `:strict` — boolean (`--strict`)
    * `:target` — e.g. `"atomvm"` (`--target <target>`)
  """
  @spec audit_trust(String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def audit_trust(module_name, opts \\ []) when is_binary(module_name) do
    flags =
      []
      |> maybe_flag("--path", Keyword.get(opts, :path))
      |> maybe_flag("--format", format_opt(Keyword.get(opts, :format)))
      |> maybe_flag("--target", Keyword.get(opts, :target))
      |> maybe_bool_flag("--strict", Keyword.get(opts, :strict))

    run_cure(["audit", "trust", module_name | flags], opts)
  end

  @doc """
  Runs `cure audit trust --check` to verify the `Trusted.*` contract (T1–T4)
  and reviewed `.trust` snapshots.
  """
  @spec audit_trust_check(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def audit_trust_check(opts \\ []) do
    flags =
      []
      |> maybe_flag("--format", format_opt(Keyword.get(opts, :format)))
      |> maybe_bool_flag("--strict", Keyword.get(opts, :strict))

    run_cure(["audit", "trust", "--check" | flags], opts)
  end

  @doc "Runs `cure doctor` to inspect environment, project, and source health."
  @spec doctor(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def doctor(opts \\ []) do
    run_cure(["doctor"], opts)
  end

  @doc "Runs `cure fix` (`--dry-run` by default)."
  @spec fix(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def fix(opts \\ []) do
    args = if Keyword.get(opts, :dry_run, true), do: ["fix", "--dry-run"], else: ["fix"]
    run_cure(args, opts)
  end

  @doc "Runs `cure migrate --proofs` (`--dry-run` by default) to migrate legacy proof files into `proofs/`."
  @spec migrate_proofs(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def migrate_proofs(opts \\ []) do
    args =
      if Keyword.get(opts, :dry_run, true),
        do: ["migrate", "--proofs", "--dry-run"],
        else: ["migrate", "--proofs"]

    run_cure(args, opts)
  end

  @doc "Runs `cure explain <code>` for a specific Cure compiler error (`Eddd`) or tip (`H001`–`H019`) code."
  @spec explain(String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def explain(code, opts \\ []) when is_binary(code) do
    run_cure(["explain", code], Keyword.put(opts, :auto_explain_errors, false))
  end

  @doc """
  Extracts unique Cure compiler error codes (e.g. `["E042", "E105"]`) from output text.
  """
  @spec extract_error_codes(String.t()) :: [String.t()]
  def extract_error_codes(output) when is_binary(output) do
    @error_code_regex
    |> Regex.scan(output, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  @doc """
  Extracts unique Cure compiler tip codes (`H001`–`H019`) from output text.
  """
  @spec extract_tip_codes(String.t()) :: [String.t()]
  def extract_tip_codes(output) when is_binary(output) do
    @tip_code_regex
    |> Regex.scan(output, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  @doc """
  Appends `cure explain <Eddd>` explanations to compiler output when Cure error
  codes are present and `auto_explain_errors` is enabled, plus a proof-assistant
  hint directing the agent to `mcp_cure_get_proof_state` / `mcp_cure_try_tactic`
  when proof holes or tactic failures appear in the diagnostic output.
  """
  @spec enrich_with_explanations(String.t(), keyword()) :: String.t()
  def enrich_with_explanations(output, opts \\ []) when is_binary(output) do
    cwd = Keyword.get(opts, :cwd, ".")
    cfg = Config.resolve(cwd, opts)

    enriched =
      if cfg.auto_explain_errors do
        codes = output |> extract_error_codes() |> Enum.take(@max_explained_codes)

        explanations =
          codes
          |> Enum.flat_map(fn code ->
            case explain(code, opts) do
              {:ok, text} when text != "" -> ["[#{code}]\n#{String.trim(text)}"]
              _ -> []
            end
          end)

        case explanations do
          [] ->
            output

          blocks ->
            String.trim_trailing(output) <>
              "\n\n=== Cure Error Explanations ===\n" <> Enum.join(blocks, "\n\n")
        end
      else
        output
      end

    maybe_append_proof_assistant_hint(enriched)
  end

  defp maybe_append_proof_assistant_hint(output) do
    if Regex.match?(@proof_hole_regex, output) do
      String.trim_trailing(output) <>
        "\n\n[Tip: Use `mcp_cure_get_proof_state` to inspect open goals/hypotheses and `mcp_cure_try_tactic` to test candidate tactics interactively.]"
    else
      output
    end
  end

  @doc """
  Returns the path to the Cure project manifest in `cwd`, preferring `Cure.toml`
  and falling back to legacy `cure.json`, or `nil` if neither exists.
  """
  @spec manifest_path(String.t()) :: String.t() | nil
  def manifest_path(cwd \\ ".") do
    cond do
      File.regular?(Path.join(cwd, "Cure.toml")) -> Path.join(cwd, "Cure.toml")
      File.regular?(Path.join(cwd, "cure.json")) -> Path.join(cwd, "cure.json")
      true -> nil
    end
  end

  @doc """
  Returns `true` if `cwd` contains a Cure project manifest (`Cure.toml` or legacy `cure.json`).
  """
  @spec has_manifest?(String.t()) :: boolean()
  def has_manifest?(cwd \\ "."), do: is_binary(manifest_path(cwd))

  @doc """
  Reads Cure project manifest metadata from `Cure.toml` (primary) or legacy `cure.json`.

  Returns a normalized string-keyed map with keys such as `"name"`, `"version"`,
  `"edition"`, `"source_paths"`, `"proof_paths"`, `"entry_file"`, `"entry_module"`,
  and `"manifest_file"` (`"Cure.toml"` or `"cure.json"`), or `%{}` if absent.
  """
  @spec read_manifest(String.t()) :: map()
  def read_manifest(cwd \\ ".") do
    case manifest_path(cwd) do
      nil ->
        %{}

      path ->
        case File.read(path) do
          {:ok, content} ->
            parsed =
              if String.ends_with?(path, ".toml") do
                parse_cure_toml(content)
              else
                case Yoke.Json.decode(content) do
                  {:ok, map} when is_map(map) -> map
                  _ -> %{}
                end
              end

            Map.put(parsed, "manifest_file", Path.basename(path))

          _ ->
            %{}
        end
    end
  end

  @doc """
  Discovers `.cure` source files under `cwd`, skipping build/dependency/hidden directories.
  """
  @spec discover_cure_files(String.t()) :: [String.t()]
  def discover_cure_files(cwd \\ ".") do
    cwd
    |> Path.join("**/*.cure")
    |> Path.wildcard()
    |> Enum.map(&Path.relative_to(&1, cwd))
    |> Enum.reject(&ignored_path?/1)
    |> Enum.sort()
  end

  @doc """
  Discovers Cure module names defined under `cwd` (excluding test files), using
  `Yoke.Cure.AST.summarize/1` with a regex fallback.
  """
  @spec discover_modules(String.t()) :: [String.t()]
  def discover_modules(cwd \\ ".") do
    cwd
    |> discover_cure_files()
    |> Enum.reject(&test_path?/1)
    |> Enum.flat_map(&extract_modules_from_file(Path.join(cwd, &1)))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Executes `cure` with `args` in `cwd`. Enriches non-zero outputs with
  `cure explain <Eddd>` when applicable.
  """
  @spec run_cure([String.t()], keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def run_cure(args, opts \\ []) when is_list(args) do
    cwd = Keyword.get(opts, :cwd, ".")
    runner = Keyword.get(opts, :runner)
    bin = Keyword.get_lazy(opts, :cure_bin, &executable/0)

    cond do
      is_function(runner, 3) ->
        dispatch_runner(runner, bin || "cure", args, cwd, opts)

      is_binary(bin) and bin != "" ->
        dispatch_runner(&default_runner/3, bin, args, cwd, opts)

      true ->
        {:error, "Cure compiler (`cure`) not found in PATH or CURE_HOME."}
    end
  end

  defp dispatch_runner(runner, bin, args, cwd, opts) do
    case runner.(bin, args, cwd) do
      {output, 0} ->
        {:ok, String.trim_trailing(to_string(output))}

      {output, _code} ->
        enriched = enrich_with_explanations(to_string(output), opts)
        {:error, String.trim_trailing(enriched)}
    end
  rescue
    e -> {:error, "Failed executing `cure #{Enum.join(args, " ")}`: #{Exception.message(e)}"}
  end

  defp default_runner(bin, args, cwd) do
    resolved_bin = if String.contains?(bin, "/"), do: resolve_realpath(bin), else: bin
    System.cmd(resolved_bin, args, cd: cwd, env: Environment.build(cwd), stderr_to_stdout: true)
  end

  defp resolve_realpath(nil), do: nil

  defp resolve_realpath(path) when is_binary(path) do
    path
    |> Path.expand()
    |> do_resolve_realpath(0)
  end

  defp do_resolve_realpath(path, depth) when depth > 40, do: path

  defp do_resolve_realpath(path, depth) do
    case Path.split(path) do
      [root | segments] -> resolve_segments(root, segments, depth)
      [] -> path
    end
  end

  defp resolve_segments(acc, [], _depth), do: acc

  defp resolve_segments(acc, [seg | rest], depth) do
    candidate = Path.join(acc, seg)

    case File.read_link(candidate) do
      {:ok, target} ->
        expanded =
          if Path.type(target) == :absolute do
            target
          else
            Path.expand(target, acc)
          end

        next_path =
          case rest do
            [] -> expanded
            _ -> Path.join([expanded | rest])
          end

        do_resolve_realpath(next_path, depth + 1)

      {:error, _} ->
        resolve_segments(candidate, rest, depth)
    end
  end

  defp maybe_flag(flags, _flag, nil), do: flags
  defp maybe_flag(flags, _flag, ""), do: flags
  defp maybe_flag(flags, flag, value), do: flags ++ [flag, to_string(value)]

  defp maybe_bool_flag(flags, flag, true), do: flags ++ [flag]
  defp maybe_bool_flag(flags, _flag, _), do: flags

  defp format_opt(:json), do: "json"
  defp format_opt(:text), do: "text"
  defp format_opt(val) when is_binary(val), do: val
  defp format_opt(_), do: nil

  # Minimal, zero-dependency parser for the standard `[project]` and `[entry]`
  # tables in `Cure.toml` (string scalars and string arrays).
  defp parse_cure_toml(content) when is_binary(content) do
    {acc, _section} =
      content
      |> String.split(~r/\r?\n/)
      |> Enum.reduce({%{}, nil}, fn raw_line, {map, section} ->
        line = raw_line |> strip_toml_comment() |> String.trim()

        cond do
          line == "" ->
            {map, section}

          match = Regex.run(~r/^\[([A-Za-z0-9_.\-]+)\]$/, line) ->
            {map, Enum.at(match, 1)}

          match = Regex.run(~r/^([A-Za-z0-9_\-]+)\s*=\s*(.+)$/, line) ->
            key = Enum.at(match, 1)
            val = parse_toml_value(String.trim(Enum.at(match, 2)))
            {put_toml_field(map, section, key, val), section}

          true ->
            {map, section}
        end
      end)

    acc
  end

  defp strip_toml_comment(line) do
    # Strip `#` comments outside double-quoted strings.
    case Regex.run(~r/^((?:"(?:\\.|[^"])*"|[^#])*)/, line) do
      [_, head] -> head
      _ -> line
    end
  end

  defp parse_toml_value(raw) do
    cond do
      String.starts_with?(raw, "\"") and String.ends_with?(raw, "\"") ->
        String.slice(raw, 1..-2//1)

      String.starts_with?(raw, "[") and String.ends_with?(raw, "]") ->
        raw
        |> String.slice(1..-2//1)
        |> then(&Regex.scan(~r/"((?:\\.|[^"])*)"/, &1, capture: :all_but_first))
        |> List.flatten()

      raw == "true" ->
        true

      raw == "false" ->
        false

      true ->
        raw
    end
  end

  defp put_toml_field(map, "project", key, val)
       when key in ["name", "version", "edition", "source_paths", "proof_paths"] do
    Map.put(map, key, val)
  end

  defp put_toml_field(map, "entry", "file", val) when is_binary(val) do
    Map.put(map, "entry_file", val)
  end

  defp put_toml_field(map, "entry", "module", val) when is_binary(val) do
    Map.put(map, "entry_module", val)
  end

  defp put_toml_field(map, nil, key, val) when key in ["name", "version", "edition"] do
    Map.put(map, key, val)
  end

  defp put_toml_field(map, _section, _key, _val), do: map

  defp ignored_path?(rel_path) do
    rel_path
    |> Path.split()
    |> Enum.any?(fn seg ->
      String.starts_with?(seg, ".") or MapSet.member?(@ignored_dirs, seg)
    end)
  end

  defp test_path?(rel_path) do
    String.ends_with?(rel_path, "_test.cure") or
      String.starts_with?(rel_path, "test/") or
      String.contains?(rel_path, "/test/")
  end

  defp extract_modules_from_file(full_path) do
    case File.read(full_path) do
      {:ok, content} ->
        case AST.parse(content) do
          {:ok, ast} ->
            AST.summarize(ast).modules

          _ ->
            Regex.scan(~r/^\s*mod\s+([A-Z][A-Za-z0-9_\.]*)/m, content, capture: :all_but_first)
            |> List.flatten()
        end

      _ ->
        []
    end
  end
end
