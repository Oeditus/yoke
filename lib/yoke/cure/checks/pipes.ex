defmodule Yoke.Cure.Checks.Pipes do
  @moduledoc """
  Bare-MetaAST pipe `|>` enforcement checks and deterministic auto-fixer for Cure.

  In Cure's MetaAST, piped calls `x |> f() |> g()` are represented as nested
  `{:function_call, [name: "g", pipe: true], [{:function_call, [name: "f", pipe: true], [x]}]}`.
  Non-piped nested calls `g(f(x))` omit `pipe: true`.

  Rules:
    * `cure.pipe.nested_calls` — flags non-pipe nested function calls of depth >= `pipe_min_depth`
      (default 2), skipping uppercase type/data constructors (e.g. `Ok(Some(x))`).
    * `cure.pipe.nested_pipe_head` — flags pipe chains whose root input is itself a nested
      non-pipe function call (`f(g(x)) |> h()`).
    * `cure.pipe.single_use_bindings` — flags sequential single-use `let`/assignment chains
      (`let a = f(x); let b = g(a); h(b)`) that can be expressed as a `|>` pipeline.

  Also provides `rewrite_pipes/2`, a surgical byte-span rewriter powered by
  Cure's `Cure.MetaAST.SourceInfo` spans that converts nested call chains into
  idiomatic `|>` pipelines without disturbing surrounding comments or formatting.
  """

  alias Yoke.Cure.AST
  alias Yoke.Cure.Checks.Finding

  @doc """
  Runs Cure pipe checks against a parsed bare MetaAST.

  Options:
    * `:file` — file path for diagnostics
    * `:enforce_pipes` — boolean (default `true`)
    * `:pipe_min_depth` — minimum nested call depth to flag (default `2`)
  """
  @spec check(term(), keyword()) :: [Finding.t()]
  def check(ast, opts \\ []) do
    if Keyword.get(opts, :enforce_pipes, true) do
      file = Keyword.get(opts, :file)
      min_depth = Keyword.get(opts, :pipe_min_depth, 2)

      nested = check_nested_calls(ast, file, min_depth)
      pipe_heads = check_nested_pipe_heads(ast, file)
      bindings = check_single_use_bindings(ast, file)

      nested ++ pipe_heads ++ bindings
    else
      []
    end
  end

  @doc """
  Deterministically rewrites nested non-pipe function call chains in Cure `source`
  into idiomatic `|>` pipelines using exact `Cure.MetaAST.SourceInfo` byte spans.

  Returns `{:ok, rewritten_source, rewrite_count}` or `{:error, reason}`.
  """
  @spec rewrite_pipes(String.t(), keyword()) ::
          {:ok, String.t(), non_neg_integer()} | {:error, term()}
  def rewrite_pipes(source, opts \\ []) when is_binary(source) do
    min_depth = Keyword.get(opts, :pipe_min_depth, 2)

    case AST.parse(source) do
      {:ok, ast} ->
        candidates = collect_nested_call_roots(ast, min_depth)

        edits =
          candidates
          |> Enum.map(&build_pipe_edit(&1, source))
          |> Enum.reject(&is_nil/1)
          |> drop_overlapping_edits()

        rewritten = apply_byte_edits(source, edits)
        {:ok, rewritten, length(edits)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------
  # Nested call detection
  # ---------------------------------------------------------------------

  defp check_nested_calls(ast, file, min_depth) do
    ast
    |> collect_nested_call_roots(min_depth)
    |> Enum.map(fn {node, chain} ->
      suggestion = render_chain_preview(chain)

      %Finding{
        file: file,
        line: AST.line_of(node),
        column: AST.column_of(node),
        rule: "cure.pipe.nested_calls",
        category: :pipe,
        severity: :medium,
        message:
          "Nested function call chain (depth #{length(chain.steps)}) should use the pipe operator `|>`.",
        suggestion: "Rewrite as: `#{suggestion}`"
      }
    end)
  end

  defp collect_nested_call_roots(ast, min_depth) do
    collect_roots(ast, min_depth, [])
    |> Enum.reverse()
  end

  # Custom recursive walk so once we match an outermost nested call chain, we do
  # not re-report its inner calls as separate findings, while still descending
  # into non-chain arguments (extra args, root expr, etc.).
  defp collect_roots({:function_call, meta, args} = node, min_depth, acc)
       when is_list(meta) and is_list(args) do
    if not piped?(meta) and pipeable_call?(meta, args) do
      chain = extract_nested_chain(node)

      if length(chain.steps) >= min_depth do
        acc = [{node, chain} | acc]
        # Still inspect the root expression and any extra arguments for independent chains
        extra_nodes = [chain.root | Enum.flat_map(chain.steps, & &1.extra_args)]
        Enum.reduce(extra_nodes, acc, &collect_roots(&1, min_depth, &2))
      else
        Enum.reduce(args, acc, &collect_roots(&1, min_depth, &2))
      end
    else
      Enum.reduce(args, acc, &collect_roots(&1, min_depth, &2))
    end
  end

  defp collect_roots({_type, meta, children}, min_depth, acc)
       when is_list(meta) and is_list(children) do
    Enum.reduce(children, acc, &collect_roots(&1, min_depth, &2))
  end

  defp collect_roots(list, min_depth, acc) when is_list(list) do
    Enum.reduce(list, acc, &collect_roots(&1, min_depth, &2))
  end

  defp collect_roots(_other, _min_depth, acc), do: acc

  defp extract_nested_chain(node) do
    {root, steps} = unwrap_nested(node, [])
    %{root: root, steps: steps}
  end

  defp unwrap_nested({:function_call, meta, [first_arg | rest_args]}, steps)
       when is_list(meta) do
    if not piped?(meta) and pipeable_call?(meta, [first_arg | rest_args]) do
      step = %{name: Keyword.get(meta, :name), extra_args: rest_args}
      unwrap_nested(first_arg, [step | steps])
    else
      {{:function_call, meta, [first_arg | rest_args]}, steps}
    end
  end

  defp unwrap_nested(other, steps), do: {other, steps}

  # ---------------------------------------------------------------------
  # Pipe head check (`f(g(x)) |> h()`)
  # ---------------------------------------------------------------------

  defp check_nested_pipe_heads(ast, file) do
    ast
    |> AST.walk([], fn
      {:function_call, meta, [first_arg | _]} = node, acc ->
        if piped?(meta) and non_pipe_call?(first_arg) do
          {:function_call, inner_meta, _} = first_arg
          inner_name = Keyword.get(inner_meta, :name, "fn")

          finding = %Finding{
            file: file,
            line: AST.line_of(node),
            column: AST.column_of(node),
            rule: "cure.pipe.nested_pipe_head",
            category: :pipe,
            severity: :low,
            message:
              "Pipeline starts with a function call `#{inner_name}(...)` instead of piping from its raw input.",
            suggestion:
              "Start the pipeline with the raw value and pipe into `#{inner_name}()` using `|>`."
          }

          [finding | acc]
        else
          acc
        end

      _other, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  # ---------------------------------------------------------------------
  # Sequential single-use binding chains (`let a = f(x); let b = g(a); h(b)`)
  # ---------------------------------------------------------------------

  defp check_single_use_bindings(ast, file) do
    ast
    |> AST.walk([], fn
      {:block, _meta, stmts}, acc when is_list(stmts) and length(stmts) >= 3 ->
        block_findings = find_linear_binding_chains(stmts, file)
        Enum.reverse(block_findings) ++ acc

      {:function_def, _meta, stmts}, acc when is_list(stmts) and length(stmts) >= 3 ->
        block_findings = find_linear_binding_chains(stmts, file)
        Enum.reverse(block_findings) ++ acc

      _other, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  defp find_linear_binding_chains(stmts, file) do
    stmts
    |> Enum.chunk_every(3, 1, :discard)
    |> Enum.flat_map(fn [s1, s2, s3] ->
      with {:ok, var1} <- assigned_var(s1),
           {:ok, var2, rhs2} <- assigned_var_and_rhs(s2),
           true <- var_passed_to_call?(rhs2, var1),
           true <- var_passed_to_call?(s3, var2),
           1 <- count_var_occurrences(stmts, var1),
           1 <- count_var_occurrences(stmts, var2) do
        [
          %Finding{
            file: file,
            line: AST.line_of(s1),
            column: AST.column_of(s1),
            rule: "cure.pipe.single_use_bindings",
            category: :pipe,
            severity: :low,
            message:
              "Sequential single-use bindings (`#{var1}`, `#{var2}`) can be simplified into a `|>` pipeline.",
            suggestion:
              "Replace the intermediate `#{var1}` and `#{var2}` bindings with a chained `|>` pipeline."
          }
        ]
      else
        _ -> []
      end
    end)
  end

  defp assigned_var({:assignment, _meta, [{:variable, _, name}, _rhs]}) when is_binary(name),
    do: {:ok, name}

  defp assigned_var(_), do: :error

  defp assigned_var_and_rhs({:assignment, _meta, [{:variable, _, name}, rhs]})
       when is_binary(name),
       do: {:ok, name, rhs}

  defp assigned_var_and_rhs(_), do: :error

  defp var_passed_to_call?({:function_call, _meta, [{:variable, _, name} | _]}, name), do: true
  defp var_passed_to_call?(_, _), do: false

  defp count_var_occurrences(stmts, var_name) do
    # Subtract 1 for the LHS binding occurrence itself
    total =
      AST.walk(stmts, 0, fn
        {:variable, _, ^var_name}, count -> count + 1
        _, count -> count
      end)

    max(total - 1, 0)
  end

  # ---------------------------------------------------------------------
  # Helpers & surgical byte-span rewriter
  # ---------------------------------------------------------------------

  defp piped?(meta), do: Keyword.get(meta, :pipe, false) == true

  defp pipeable_call?(meta, args) when is_list(args) and args != [] do
    name = Keyword.get(meta, :name)
    is_binary(name) and lowercase_call?(name)
  end

  defp pipeable_call?(_, _), do: false

  defp non_pipe_call?({:function_call, meta, args}) when is_list(meta) and is_list(args) do
    not piped?(meta) and pipeable_call?(meta, args)
  end

  defp non_pipe_call?(_), do: false

  # Skip uppercase data/type constructors like `Ok(...)`, `Some(...)`, `Eq(...)`
  defp lowercase_call?(name) do
    last_segment = name |> String.split(".") |> List.last() || name
    Regex.match?(~r/^[a-z_]/, last_segment)
  end

  defp render_chain_preview(%{root: root, steps: steps}) do
    root_str = render_expr_preview(root)

    steps_str =
      Enum.map_join(steps, " |> ", fn %{name: name, extra_args: extra} ->
        args_str = Enum.map_join(extra, ", ", &render_expr_preview/1)
        "#{name}(#{args_str})"
      end)

    "#{root_str} |> #{steps_str}"
  end

  defp render_expr_preview({:variable, _, name}), do: to_string(name)
  defp render_expr_preview({:literal, _, val}), do: inspect(val)

  defp render_expr_preview(node) do
    case AST.unparse(node) do
      {:ok, str} -> String.trim(str)
      _ -> "..."
    end
  end

  defp build_pipe_edit({node, %{root: root, steps: steps}}, source) do
    with {start_byte, end_byte} <- byte_span(node),
         root_str when is_binary(root_str) <- slice_or_render(root, source) do
      steps_str =
        Enum.map_join(steps, " |> ", fn %{name: name, extra_args: extra} ->
          args_str = Enum.map_join(extra, ", ", &slice_or_render(&1, source))
          "#{name}(#{args_str})"
        end)

      {start_byte, end_byte, "#{root_str} |> #{steps_str}"}
    else
      _ -> nil
    end
  end

  defp byte_span({_type, meta, _children}) when is_list(meta) do
    case Keyword.get(meta, :cure_source_info) do
      %{whole: %{start_byte: s, end_byte: e}}
      when is_integer(s) and is_integer(e) and s >= 0 and e > s ->
        {s, e}

      _ ->
        nil
    end
  end

  defp byte_span(_), do: nil

  defp slice_or_render(node, source) do
    case byte_span(node) do
      {s, e} when e <= byte_size(source) ->
        binary_part(source, s, e - s)

      _ ->
        render_expr_preview(node)
    end
  end

  defp drop_overlapping_edits(edits) do
    edits
    |> Enum.sort_by(fn {s, e, _} -> {s, -e} end)
    |> Enum.reduce([], fn {s, _e, _} = edit, acc ->
      case acc do
        [] -> [edit]
        [{_ps, pe, _} | _] when s >= pe -> [edit | acc]
        _ -> acc
      end
    end)
  end

  # `edits` is already sorted descending by start_byte from drop_overlapping_edits
  defp apply_byte_edits(source, edits) do
    Enum.reduce(edits, source, fn {s, e, replacement}, acc ->
      prefix = binary_part(acc, 0, s)
      suffix = binary_part(acc, e, byte_size(acc) - e)
      prefix <> replacement <> suffix
    end)
  end
end
