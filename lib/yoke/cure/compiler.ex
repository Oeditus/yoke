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

  @doc "Runs `cure check <target>` (type-check + refinement/proof check without codegen)."
  @spec check(String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def check(target \\ ".", opts \\ []) do
    run_cure(["check", target], opts)
  end

  @doc "Runs `cure compile <target>`."
  @spec compile(String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def compile(target \\ ".", opts \\ []) do
    run_cure(["compile", target], opts)
  end

  @doc "Runs `cure fmt --check <target>`."
  @spec fmt_check(String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def fmt_check(target \\ ".", opts \\ []) do
    run_cure(["fmt", "--check", target], opts)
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

  @doc "Runs `cure audit trust <Module>` to print unproved assumptions reachable from a module."
  @spec audit_trust(String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def audit_trust(module_name, opts \\ []) when is_binary(module_name) do
    run_cure(["audit", "trust", module_name], opts)
  end

  @doc "Runs `cure fix` (`--dry-run` by default)."
  @spec fix(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def fix(opts \\ []) do
    args = if Keyword.get(opts, :dry_run, true), do: ["fix", "--dry-run"], else: ["fix"]
    run_cure(args, opts)
  end

  @doc "Runs `cure explain <Eddd>` for a specific Cure compiler error code."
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
  Appends `cure explain <Eddd>` explanations to compiler output when Cure error
  codes are present and `auto_explain_errors` is enabled.
  """
  @spec enrich_with_explanations(String.t(), keyword()) :: String.t()
  def enrich_with_explanations(output, opts \\ []) when is_binary(output) do
    cwd = Keyword.get(opts, :cwd, ".")
    cfg = Config.resolve(cwd, opts)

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
