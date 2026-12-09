defmodule Yoke.Cure.Checks.Tips do
  @moduledoc """
  In-process bridge to Cure v0.40.0's `Cure.Compiler.Tips` pass (`H001`–`H019`).

  Invokes `Cure.Compiler.Tips.analyze/2` directly inside the BEAM (via
  `Yoke.Cure.AST.ensure_loaded/0`) with zero subprocess overhead and converts
  emitted `Cure.Diagnostic` hints into `Yoke.Cure.Checks.Finding` structs.

  Fails open (returns `[]`) when the Cure compiler beams are unavailable or an
  older Cure escript without `Cure.Compiler.Tips` is installed.
  """

  alias Yoke.Cure.AST
  alias Yoke.Cure.Checks.Finding

  @doc """
  Returns `true` when `Cure.Compiler.Tips.analyze/2` is available in-process.
  """
  @spec available?() :: boolean()
  def available? do
    _ = AST.ensure_loaded()

    Code.ensure_loaded?(Cure.Compiler.Tips) and
      function_exported?(Cure.Compiler.Tips, :analyze, 2)
  end

  @doc """
  Runs Cure's in-process compiler tips pass (`H001`–`H019`) against a parsed
  bare MetaAST.

  Options:
    * `:file` — file path for diagnostics
    * `:enable_tips` — boolean (default `true`)
    * `:disabled` — list of rule atoms or codes to skip
    * `:skip_codes` — list of `H0xx` strings to omit (e.g. `["H002"]` when
      `Yoke.Cure.Checks.Pipes` already reported the same line)
  """
  @spec check(term(), keyword()) :: [Finding.t()]
  def check(ast, opts \\ []) do
    if Keyword.get(opts, :enable_tips, true) and is_tuple(ast) and available?() do
      file = Keyword.get(opts, :file)
      disabled = Keyword.get(opts, :disabled, [])
      skip_codes = opts |> Keyword.get(:skip_codes, []) |> MapSet.new()

      tips_opts = [file: file || "nofile", disabled: disabled]

      # credo:disable-for-lines:2
      Cure.Compiler.Tips
      |> apply(:analyze, [ast, tips_opts])
      |> Enum.reject(fn diag ->
        code = diag_code(diag)
        MapSet.member?(skip_codes, code)
      end)
      |> Enum.map(&diagnostic_to_finding(&1, file))
    else
      []
    end
  rescue
    _ -> []
  end

  @doc """
  Runs Cure's in-process compiler tips pass directly on Cure source text.
  """
  @spec check_source(String.t(), keyword()) :: [Finding.t()]
  def check_source(source, opts \\ []) when is_binary(source) do
    case AST.parse(source) do
      {:ok, ast} -> check(ast, opts)
      _ -> []
    end
  end

  defp diagnostic_to_finding(diag, file) do
    code = diag_code(diag)
    {line, col} = extract_location(diag)
    message = Map.get(diag, :message) || "Compiler tip #{code}"

    %Finding{
      file: file,
      line: line,
      column: col,
      rule: "cure.tip.#{code}",
      category: :tip,
      severity: :low,
      message: message,
      suggestion: "Run `cure explain #{code}` for rationale, or suppress with `@allow(:#{code})`."
    }
  end

  defp diag_code(diag) do
    case Map.get(diag, :code) do
      code when is_binary(code) and code != "" -> code
      _ -> "H000"
    end
  end

  defp extract_location(diag) do
    case Map.get(diag, :primary) do
      %{span: %{start_line: l, start_col: c}} when is_integer(l) and l > 0 ->
        {l, if(is_integer(c) and c > 0, do: c, else: nil)}

      %{span: %{start_line: l, start_column: c}} when is_integer(l) and l > 0 ->
        {l, if(is_integer(c) and c > 0, do: c, else: nil)}

      %{span: %{start_line: l}} when is_integer(l) and l > 0 ->
        {l, nil}

      _ ->
        {nil, nil}
    end
  end
end
