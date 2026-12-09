defmodule Yoke.Cure.Checks.Proofs do
  @moduledoc """
  Bare-MetaAST proof enforcement checks for Cure source files.

  Rules:
    * `cure.proof.unproved_assumption` — flags proof-escape hatches
      (`assume`, `sorry`, `admit`, `trust_me`, `axiom`) in non-test code.
    * `cure.proof.unguarded_partial_op` — flags partial operations
      (division/modulo, list `head`/`tail`/`at`/`nth`) inside functions whose
      parameters use bare unrefined types (`Int`, `Float`, `List`) with no
      refinement type or proof witness.
    * `cure.proof.missing_companion_proof` — advises adding a companion `proof`
      container when a non-test module defines public functions with zero
      `proof` containers, `proof chain`s, or `with ... proof ...` witnesses.
  """

  alias Yoke.Cure.AST
  alias Yoke.Cure.Checks.Finding

  @escape_hatch_names MapSet.new(["assume", "sorry", "admit", "trust_me", "axiom"])
  @partial_binary_ops MapSet.new([:/, :%, :div, :rem])
  @partial_call_names MapSet.new(["head", "tail", "hd", "tl", "at", "nth", "get!"])
  @bare_unrefined_types MapSet.new(["Int", "Float", "List", "String", "Any"])

  @doc """
  Runs Cure proof checks against a parsed bare MetaAST.

  Options:
    * `:file` — file path used in findings and to detect test files
    * `:enforce_proofs` — `:strict | :warn | :off` (default `:warn`)
    * `:forbid_assumptions` — boolean (default `true`)
  """
  @spec check(term(), keyword()) :: [Finding.t()]
  def check(ast, opts \\ []) do
    mode = Keyword.get(opts, :enforce_proofs, :warn)
    forbid_assumptions? = Keyword.get(opts, :forbid_assumptions, true)
    file = Keyword.get(opts, :file)
    test_file? = test_file?(file)

    if mode == :off and not forbid_assumptions? do
      []
    else
      assumptions =
        if forbid_assumptions? and not test_file?,
          do: check_unproved_assumptions(ast, file),
          else: []

      partial_ops =
        if mode != :off and not test_file?,
          do: check_unguarded_partial_ops(ast, file, mode),
          else: []

      companion =
        if mode != :off and not test_file?,
          do: check_companion_proofs(ast, file, mode),
          else: []

      assumptions ++ partial_ops ++ companion
    end
  end

  defp check_unproved_assumptions(ast, file) do
    ast
    |> AST.walk([], fn
      {:function_call, meta, _args} = node, acc ->
        name = Keyword.get(meta, :name)

        if is_binary(name) and MapSet.member?(@escape_hatch_names, name) do
          [assumption_finding(file, node, name) | acc]
        else
          acc
        end

      {:variable, _meta, name} = node, acc when is_binary(name) ->
        if MapSet.member?(@escape_hatch_names, name) do
          [assumption_finding(file, node, name) | acc]
        else
          acc
        end

      _other, acc ->
        acc
    end)
    |> Enum.reverse()
    |> Enum.uniq_by(&{&1.line, &1.column, &1.message})
  end

  defp assumption_finding(file, node, name) do
    %Finding{
      file: file,
      line: AST.line_of(node),
      column: AST.column_of(node),
      rule: "cure.proof.unproved_assumption",
      category: :proof,
      severity: :high,
      message: "Unproved assumption `#{name}` found in production Cure code.",
      suggestion:
        "Replace `#{name}` with a verified `proof` / `proof chain` derivation and verify zero-trust compliance with `cure audit trust <Module>`."
    }
  end

  defp check_unguarded_partial_ops(ast, file, mode) do
    severity = if mode == :strict, do: :high, else: :medium

    ast
    |> AST.walk([], fn
      {:container, meta, body}, acc ->
        if Keyword.get(meta, :container_type) == :module do
          mod_findings =
            body
            |> Enum.filter(&match?({:function_def, _, _}, &1))
            |> Enum.flat_map(&inspect_function_partial_ops(&1, file, severity))

          Enum.reverse(mod_findings) ++ acc
        else
          acc
        end

      _other, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  defp inspect_function_partial_ops({:function_def, meta, body} = fn_node, file, severity) do
    params = Keyword.get(meta, :params, [])
    fn_name = Keyword.get(meta, :name, "anonymous")

    if has_refined_or_proof_param?(params) or has_proof_witness_in_body?(body) do
      []
    else
      partial_sites = find_partial_ops(body)

      case partial_sites do
        [] ->
          []

        [{op_label, site_node} | _] ->
          [
            %Finding{
              file: file,
              line: AST.line_of(site_node) || AST.line_of(fn_node),
              column: AST.column_of(site_node) || AST.column_of(fn_node),
              rule: "cure.proof.unguarded_partial_op",
              category: :proof,
              severity: severity,
              message:
                "Function `#{fn_name}` performs partial operation `#{op_label}` on unrefined parameters.",
              suggestion:
                "Refine the input parameter type (e.g. non-zero divisor / non-empty collection) or pass a `proof` witness so totality is checked statically."
            }
          ]
      end
    end
  end

  defp has_refined_or_proof_param?(params) when is_list(params) do
    Enum.any?(params, fn
      {:param, meta, _name} ->
        case Keyword.get(meta, :type) do
          nil ->
            false

          {:variable, _, type_name} when is_binary(type_name) ->
            not MapSet.member?(@bare_unrefined_types, type_name)

          # Any compound/refinement/dependent/indexed type counts as refined
          {_type_tag, _, _} ->
            true

          _ ->
            false
        end

      _ ->
        false
    end)
  end

  defp has_refined_or_proof_param?(_), do: false

  defp has_proof_witness_in_body?(body) do
    AST.walk(body, false, fn
      {:with_abs, meta, _}, _acc ->
        Keyword.has_key?(meta, :proof)

      {:proof_chain, _, _}, _acc ->
        true

      {:proof_application, _, _}, _acc ->
        true

      {:function_def, meta, _}, acc ->
        case Keyword.get(meta, :return_type) do
          {:refinement_type, rmeta, _} ->
            Keyword.get(rmeta, :binder) == "_proof_x" or acc

          _ ->
            acc
        end

      _, acc ->
        acc
    end)
  end

  defp find_partial_ops(body) do
    body
    |> AST.walk([], fn
      {:binary_op, meta, _children} = node, acc ->
        op = Keyword.get(meta, :operator)

        if MapSet.member?(@partial_binary_ops, op) do
          [{Atom.to_string(op), node} | acc]
        else
          acc
        end

      {:function_call, meta, _args} = node, acc ->
        name = Keyword.get(meta, :name)

        if is_binary(name) and MapSet.member?(@partial_call_names, name) do
          [{name, node} | acc]
        else
          acc
        end

      _other, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  defp check_companion_proofs(ast, file, mode) do
    summary = AST.summarize(ast)

    public_fns =
      Enum.filter(summary.functions, fn f -> f.visibility == :public end)

    has_proof_witness? =
      summary.proofs != [] or summary.proof_chains > 0 or has_proof_witness_in_body?(ast)

    if summary.modules != [] and public_fns != [] and not has_proof_witness? do
      mod_name = List.first(summary.modules)
      first_fn = List.first(public_fns)
      severity = if mode == :strict, do: :medium, else: :low

      [
        %Finding{
          file: file,
          line: first_fn.line || 1,
          column: nil,
          rule: "cure.proof.missing_companion_proof",
          category: :proof,
          severity: severity,
          message:
            "Module `#{mod_name}` defines #{length(public_fns)} public function(s) with no companion `proof` container or proof witness.",
          suggestion:
            "Add a `proof #{mod_name}Props` container or `proof chain` proving key algebraic invariants for `#{mod_name}`."
        }
      ]
    else
      []
    end
  end

  defp test_file?(nil), do: false

  defp test_file?(path) when is_binary(path) do
    String.ends_with?(path, "_test.cure") or
      String.contains?(path, "/test/") or
      String.starts_with?(path, "test/")
  end
end
