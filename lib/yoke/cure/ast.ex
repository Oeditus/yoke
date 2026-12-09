defmodule Yoke.Cure.AST do
  @moduledoc """
  In-process bare-MetaAST interface for Cure source code.

  Cure's native AST is already bare MetaAST 3-tuples (`{type, meta, children}`),
  so Yoke can parse, traverse, summarize, validate, and transform `.cure` files
  directly inside the BEAM without shelling out to an external bridge.

  Always loads Cure compiler modules safely via `Ragex.Cure.Loader.ensure_loaded/0`
  before calling `Metastatic.Adapters.Cure` so embedded escript beams never
  shadow host modules.
  """

  alias Metastatic.Adapters.Cure, as: CureAdapter

  @type meta_node :: {atom(), keyword(), term()}

  @doc """
  Returns `true` when Cure's bare-MetaAST parser is available (in-process via
  `Ragex.Cure.Loader` or via `Metastatic.Adapters.Cure`).
  """
  @spec available?() :: boolean()
  def available? do
    ensure_loaded() == :ok or
      (Code.ensure_loaded?(CureAdapter) and CureAdapter.available?())
  end

  @doc """
  Safely loads Cure compiler modules from the installed `cure` escript (if not
  already loaded) without clobbering host modules.
  """
  @spec ensure_loaded() :: :ok | {:error, :cure_not_available}
  def ensure_loaded do
    if Code.ensure_loaded?(Ragex.Cure.Loader) and
         function_exported?(Ragex.Cure.Loader, :ensure_loaded, 0) do
      Ragex.Cure.Loader.ensure_loaded()
    else
      if Code.ensure_loaded?(Cure.Compiler.Lexer) and Code.ensure_loaded?(Cure.Compiler.Parser) do
        :ok
      else
        {:error, :cure_not_available}
      end
    end
  end

  @doc """
  Parses Cure source code into its bare MetaAST representation.
  """
  @spec parse(String.t()) :: {:ok, meta_node() | list()} | {:error, term()}
  def parse(source) when is_binary(source) do
    _ = ensure_loaded()

    if Code.ensure_loaded?(CureAdapter) do
      CureAdapter.parse(source)
    else
      {:error, :cure_not_available}
    end
  end

  @doc """
  Reads and parses a `.cure` file from disk into bare MetaAST.
  """
  @spec parse_file(String.t()) :: {:ok, meta_node() | list()} | {:error, term()}
  def parse_file(path) when is_binary(path) do
    case File.read(path) do
      {:ok, content} -> parse(content)
      {:error, reason} -> {:error, {:file_read_error, path, reason}}
    end
  end

  @doc """
  Unparses a bare MetaAST node (or list of nodes) back to Cure source code.
  """
  @spec unparse(meta_node() | list()) :: {:ok, String.t()} | {:error, term()}
  def unparse(ast) when is_tuple(ast) or is_list(ast) do
    if Code.ensure_loaded?(CureAdapter) do
      CureAdapter.unparse(ast)
    else
      {:error, :cure_not_available}
    end
  end

  @doc """
  Validates Cure syntax in-process. Returns `:ok` if valid, or `{:error, message}`
  with line/column details when syntax errors are detected.

  If the Cure compiler/parser is unavailable in the current environment, returns
  `:ok` (fail-open for write guards) unless `strict_availability: true` is passed.
  """
  @spec validate_syntax(String.t(), keyword()) :: :ok | {:error, String.t()}
  def validate_syntax(source, opts \\ []) when is_binary(source) do
    path = Keyword.get(opts, :path, "source.cure")
    strict? = Keyword.get(opts, :strict_availability, false)

    cond do
      not available?() ->
        if strict?, do: {:error, "Cure compiler not available for '#{path}'"}, else: :ok

      Code.ensure_loaded?(Ragex.Editor.Validators.Cure) ->
        case Ragex.Editor.Validators.Cure.validate(source, opts) do
          {:ok, :valid} ->
            :ok

          {:error, errors} when is_list(errors) ->
            if Enum.all?(errors, &(Map.get(&1, :severity) == :warning)) and not strict? do
              :ok
            else
              {:error, format_validation_errors(path, errors)}
            end
        end

      true ->
        case parse(source) do
          {:ok, _ast} -> :ok
          {:error, :cure_not_available} when not strict? -> :ok
          {:error, reason} -> {:error, "Cure syntax error in '#{path}': #{inspect(reason)}"}
        end
    end
  rescue
    e ->
      path = Keyword.get(opts, :path, "source.cure")
      {:error, "Cure syntax validation failed for '#{path}': #{Exception.message(e)}"}
  end

  @doc """
  Performs a pre-order traversal over a bare MetaAST tree, invoking `fun.(node, acc)`
  on every 3-tuple `{type, meta, children}` node.
  """
  @spec walk(term(), acc, (meta_node(), acc -> acc)) :: acc when acc: var
  def walk({type, meta, children} = node, acc, fun)
      when is_atom(type) and is_list(meta) and is_function(fun, 2) do
    acc = fun.(node, acc)

    if is_list(children) do
      Enum.reduce(children, acc, &walk(&1, &2, fun))
    else
      acc
    end
  end

  def walk(nodes, acc, fun) when is_list(nodes) and is_function(fun, 2) do
    Enum.reduce(nodes, acc, &walk(&1, &2, fun))
  end

  def walk(_other, acc, _fun), do: acc

  @doc """
  Transforms a bare MetaAST tree bottom-up (children transformed before parent),
  applying `fun.(node)` to every 3-tuple `{type, meta, children}` node.
  """
  @spec transform(term(), (meta_node() -> term())) :: term()
  def transform({type, meta, children}, fun)
      when is_atom(type) and is_list(meta) and is_function(fun, 1) do
    new_children =
      if is_list(children) do
        Enum.map(children, &transform(&1, fun))
      else
        children
      end

    fun.({type, meta, new_children})
  end

  def transform(nodes, fun) when is_list(nodes) and is_function(fun, 1) do
    Enum.map(nodes, &transform(&1, fun))
  end

  def transform(other, _fun), do: other

  @doc """
  Extracts the 1-based line number from a Cure MetaAST node, checking both
  `meta[:line]` and `meta[:cure_source_info].whole.start_line`.
  """
  @spec line_of(meta_node() | term()) :: pos_integer() | nil
  def line_of({_type, meta, _children}) when is_list(meta) do
    case Keyword.get(meta, :line) do
      line when is_integer(line) and line > 0 ->
        line

      _ ->
        case Keyword.get(meta, :cure_source_info) do
          %{whole: %{start_line: line}} when is_integer(line) and line > 0 -> line
          _ -> nil
        end
    end
  end

  def line_of(_), do: nil

  @doc """
  Extracts the 1-based column number from a Cure MetaAST node, checking both
  `meta[:col]` and `meta[:cure_source_info].whole.start_column`.
  """
  @spec column_of(meta_node() | term()) :: pos_integer() | nil
  def column_of({_type, meta, _children}) when is_list(meta) do
    case Keyword.get(meta, :col) || Keyword.get(meta, :column) do
      col when is_integer(col) and col > 0 ->
        col

      _ ->
        case Keyword.get(meta, :cure_source_info) do
          %{whole: %{start_column: col}} when is_integer(col) and col > 0 -> col
          _ -> nil
        end
    end
  end

  def column_of(_), do: nil

  @doc """
  Summarizes structural Cure constructs in a parsed MetaAST: module names,
  proof container names, FSM names, function definitions, pipe calls, and
  proof chains.
  """
  @spec summarize(term()) :: map()
  def summarize(ast) do
    initial = %{
      modules: [],
      proofs: [],
      inline_proofs: 0,
      fsms: [],
      protocols: [],
      functions: [],
      pipe_calls: 0,
      proof_chains: 0
    }

    ast
    |> walk(initial, &accumulate_summary/2)
    |> Map.update!(:modules, &Enum.reverse/1)
    |> Map.update!(:proofs, &Enum.reverse/1)
    |> Map.update!(:fsms, &Enum.reverse/1)
    |> Map.update!(:protocols, &Enum.reverse/1)
    |> Map.update!(:functions, &Enum.reverse/1)
  end

  defp accumulate_summary({:container, meta, _body}, acc) do
    name = Keyword.get(meta, :name)

    case Keyword.get(meta, :container_type) do
      :module when is_binary(name) -> Map.update!(acc, :modules, &[name | &1])
      :proof when is_binary(name) -> Map.update!(acc, :proofs, &[name | &1])
      :fsm when is_binary(name) -> Map.update!(acc, :fsms, &[name | &1])
      :protocol when is_binary(name) -> Map.update!(acc, :protocols, &[name | &1])
      _ -> acc
    end
  end

  defp accumulate_summary({:function_def, meta, _body} = node, acc) do
    entry = %{
      name: Keyword.get(meta, :name),
      arity: Keyword.get(meta, :arity, 0),
      visibility: Keyword.get(meta, :visibility, :public),
      line: line_of(node)
    }

    inline_proof? =
      case Keyword.get(meta, :return_type) do
        {:refinement_type, rmeta, _} -> Keyword.get(rmeta, :binder) == "_proof_x"
        _ -> false
      end

    acc = Map.update!(acc, :functions, &[entry | &1])
    if inline_proof?, do: Map.update!(acc, :inline_proofs, &(&1 + 1)), else: acc
  end

  defp accumulate_summary({:function_call, meta, _args}, acc) do
    if Keyword.get(meta, :pipe, false) do
      Map.update!(acc, :pipe_calls, &(&1 + 1))
    else
      acc
    end
  end

  defp accumulate_summary({:proof_chain, _meta, _steps}, acc) do
    Map.update!(acc, :proof_chains, &(&1 + 1))
  end

  defp accumulate_summary(_node, acc), do: acc

  defp format_validation_errors(path, errors) do
    details =
      Enum.map_join(errors, "; ", fn err ->
        loc =
          case {Map.get(err, :line), Map.get(err, :column)} do
            {l, c} when is_integer(l) and is_integer(c) -> "line #{l}:#{c}: "
            {l, _} when is_integer(l) -> "line #{l}: "
            _ -> ""
          end

        "#{loc}#{Map.get(err, :message, inspect(err))}"
      end)

    "Cure syntax error for '#{path}': #{details}"
  end
end
