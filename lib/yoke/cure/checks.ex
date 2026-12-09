defmodule Yoke.Cure.Checks do
  @moduledoc """
  Unified runner for Cure bare-MetaAST static analysis checks (`Proofs` + `Pipes` + in-process `Tips`).

  Parses each `.cure` file once into bare MetaAST via `Yoke.Cure.AST` and runs
  all enabled checks according to `Yoke.Cure.Config`.
  """

  alias Yoke.Cure.AST
  alias Yoke.Cure.Checks.{Finding, Pipes, Proofs, Tips}
  alias Yoke.Cure.Config

  @doc """
  Checks a Cure source string and returns `{:ok, findings}` or `{:error, reason}`.
  """
  @spec check_source(String.t(), keyword()) :: {:ok, [Finding.t()]} | {:error, term()}
  def check_source(source, opts \\ []) when is_binary(source) do
    cwd = Keyword.get(opts, :cwd, ".")
    cfg = Config.resolve(cwd, opts)
    file = Keyword.get(opts, :file)

    case AST.parse(source) do
      {:ok, ast} ->
        check_opts = [
          file: file,
          enforce_pipes: cfg.enforce_pipes,
          pipe_min_depth: cfg.pipe_min_depth,
          enforce_proofs: cfg.enforce_proofs,
          forbid_assumptions: cfg.forbid_assumptions,
          enable_tips: cfg.enable_tips
        ]

        proof_findings = Proofs.check(ast, check_opts)
        pipe_findings = Pipes.check(ast, check_opts)

        pipe_lines =
          pipe_findings
          |> Enum.map(& &1.line)
          |> MapSet.new()

        tip_findings =
          ast
          |> Tips.check(check_opts)
          |> Enum.reject(fn f ->
            f.rule == "cure.tip.H002" and MapSet.member?(pipe_lines, f.line)
          end)

        findings =
          (proof_findings ++ pipe_findings ++ tip_findings)
          |> Enum.sort_by(fn f -> {f.line || 0, f.column || 0, f.rule} end)

        {:ok, findings}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Checks a single `.cure` file on disk.
  """
  @spec check_file(String.t(), keyword()) :: {:ok, [Finding.t()]} | {:error, term()}
  def check_file(path, opts \\ []) when is_binary(path) do
    case File.read(path) do
      {:ok, content} ->
        check_source(content, Keyword.put_new(opts, :file, path))

      {:error, reason} ->
        {:error, {:file_read_error, path, reason}}
    end
  end

  @doc """
  Checks a list of `.cure` files and returns `{findings, errors}`.
  """
  @spec check_files([String.t()], keyword()) :: {[Finding.t()], [{String.t(), term()}]}
  def check_files(paths, opts \\ []) when is_list(paths) do
    Enum.reduce(paths, {[], []}, fn path, {findings_acc, errors_acc} ->
      case check_file(path, opts) do
        {:ok, file_findings} -> {findings_acc ++ file_findings, errors_acc}
        {:error, reason} -> {findings_acc, [{path, reason} | errors_acc]}
      end
    end)
  end

  @doc """
  Formats a list of findings as human-readable lines for CLI/linter output.
  """
  @spec format_findings([Finding.t()]) :: String.t()
  def format_findings([]), do: "No Cure MetaAST issues found."

  def format_findings(findings) when is_list(findings) do
    Enum.map_join(findings, "\n", fn f ->
      base = Finding.format_line(f)

      if is_binary(f.suggestion) and f.suggestion != "" do
        base <> "\n  -> " <> f.suggestion
      else
        base
      end
    end)
  end
end
