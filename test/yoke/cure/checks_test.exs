defmodule Yoke.Cure.ChecksTest do
  use ExUnit.Case, async: true

  alias Yoke.Cure.AST
  alias Yoke.Cure.Checks
  alias Yoke.Cure.Checks.{Pipes, Proofs}
  alias Yoke.Cure.Config

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "yoke_cure_p3_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, tmp: tmp}
  end

  describe "Yoke.Cure.Config" do
    test "resolves defaults, .yoke/config.json overrides, and explicit opts", %{tmp: tmp} do
      assert Config.defaults().enforce_pipes == true
      assert Config.defaults().pipe_min_depth == 2
      assert Config.defaults().enforce_proofs == :warn

      yoke_dir = Path.join(tmp, ".yoke")
      File.mkdir_p!(yoke_dir)

      File.write!(
        Path.join(yoke_dir, "config.json"),
        ~s({"cure": {"pipe_min_depth": 3, "enforce_proofs": "strict", "auto_mcp": false}})
      )

      cfg = Config.resolve(tmp)
      assert cfg.pipe_min_depth == 3
      assert cfg.enforce_proofs == :strict
      assert cfg.auto_mcp == false
      assert cfg.enforce_pipes == true

      overridden = Config.resolve(tmp, enforce_pipes: false, enforce_proofs: :off)
      assert overridden.enforce_pipes == false
      assert overridden.enforce_proofs == :off
    end
  end

  describe "Proofs check (pure MetaAST)" do
    test "flags unproved assumptions in production files but ignores test files" do
      ast =
        {:container, [container_type: :module, name: "Ledger", line: 1],
         [
           {:function_def, [name: "hack", arity: 1, visibility: :public, line: 2],
            [{:function_call, [name: "assume", line: 2, col: 20], []}]}
         ]}

      prod_findings = Proofs.check(ast, file: "lib/ledger.cure")

      assert Enum.any?(
               prod_findings,
               &(&1.rule == "cure.proof.unproved_assumption" and &1.severity == :high)
             )

      test_findings = Proofs.check(ast, file: "test/ledger_test.cure")
      assert test_findings == []
    end

    test "flags unguarded partial operations on unrefined params and clears when refined" do
      unrefined_ast =
        {:container, [container_type: :module, name: "Calc", line: 1],
         [
           {:function_def,
            [
              name: "divide",
              arity: 2,
              visibility: :public,
              line: 2,
              params: [
                {:param, [type: {:variable, [], "Int"}], "a"},
                {:param, [type: {:variable, [], "Int"}], "b"}
              ]
            ],
            [
              {:binary_op, [operator: :/, line: 2, col: 30],
               [{:variable, [], "a"}, {:variable, [], "b"}]}
            ]}
         ]}

      findings = Proofs.check(unrefined_ast, file: "lib/calc.cure")
      assert Enum.any?(findings, &(&1.rule == "cure.proof.unguarded_partial_op"))

      refined_ast =
        {:container, [container_type: :module, name: "Calc", line: 1],
         [
           {:function_def,
            [
              name: "divide",
              arity: 2,
              visibility: :public,
              line: 2,
              params: [
                {:param, [type: {:variable, [], "Int"}], "a"},
                {:param, [type: {:variable, [], "NonZeroInt"}], "b"}
              ]
            ],
            [
              {:binary_op, [operator: :/, line: 2, col: 30],
               [{:variable, [], "a"}, {:variable, [], "b"}]}
            ]}
         ]}

      refined_findings = Proofs.check(refined_ast, file: "lib/calc.cure")
      refute Enum.any?(refined_findings, &(&1.rule == "cure.proof.unguarded_partial_op"))
    end

    test "advises companion proof when missing and stays silent when proof container is present" do
      no_proof_ast =
        {:container, [container_type: :module, name: "Math", line: 1],
         [{:function_def, [name: "inc", arity: 1, visibility: :public, line: 2], []}]}

      findings = Proofs.check(no_proof_ast, file: "lib/math.cure")
      assert Enum.any?(findings, &(&1.rule == "cure.proof.missing_companion_proof"))

      with_proof_ast =
        {:block, [line: 1],
         [
           no_proof_ast,
           {:container, [container_type: :proof, name: "MathProps", line: 5], []}
         ]}

      clean = Proofs.check(with_proof_ast, file: "lib/math.cure")
      refute Enum.any?(clean, &(&1.rule == "cure.proof.missing_companion_proof"))
    end
  end

  describe "Pipes check (pure MetaAST)" do
    test "flags nested non-pipe call chains once at root, skips constructors and pipes" do
      ast =
        {:block, [line: 1],
         [
           # Should flag once (depth 3)
           {:function_call, [name: "c", line: 2, col: 5],
            [
              {:function_call, [name: "b", line: 2, col: 7],
               [
                 {:function_call, [name: "a", line: 2, col: 9],
                  [{:variable, [line: 2, col: 11], "x"}]}
               ]}
            ]},
           # Already piped: should NOT flag
           {:function_call, [name: "b", pipe: true, line: 3],
            [
              {:function_call, [name: "a", pipe: true, line: 3], [{:variable, [line: 3], "x"}]}
            ]},
           # Uppercase constructors: should NOT flag
           {:function_call, [name: "Ok", line: 4],
            [{:function_call, [name: "Some", line: 4], [{:variable, [line: 4], "x"}]}]}
         ]}

      findings = Pipes.check(ast, file: "lib/demo.cure")
      nested = Enum.filter(findings, &(&1.rule == "cure.pipe.nested_calls"))

      assert length(nested) == 1
      assert hd(nested).line == 2
      assert hd(nested).suggestion =~ "x |> a() |> b() |> c()"
    end

    test "flags pipe chain starting with a nested non-pipe call" do
      ast =
        {:function_call, [name: "g", pipe: true, line: 5, col: 10],
         [
           {:function_call, [name: "f", line: 5, col: 3], [{:variable, [line: 5], "x"}]}
         ]}

      findings = Pipes.check(ast, file: "lib/demo.cure")
      assert Enum.any?(findings, &(&1.rule == "cure.pipe.nested_pipe_head"))
    end

    test "flags sequential single-use intermediate bindings" do
      ast =
        {:block, [line: 1],
         [
           {:assignment, [line: 2],
            [
              {:variable, [line: 2], "a"},
              {:function_call, [name: "f", line: 2], [{:variable, [line: 2], "x"}]}
            ]},
           {:assignment, [line: 3],
            [
              {:variable, [line: 3], "b"},
              {:function_call, [name: "g", line: 3], [{:variable, [line: 3], "a"}]}
            ]},
           {:function_call, [name: "h", line: 4], [{:variable, [line: 4], "b"}]}
         ]}

      findings = Pipes.check(ast, file: "lib/demo.cure")
      assert Enum.any?(findings, &(&1.rule == "cure.pipe.single_use_bindings"))
    end

    test "recognizes inline proof declarations (v0.40.0) as companion proof witnesses" do
      ast =
        {:container, [container_type: :module, name: "InlineProofMod", line: 1],
         [
           {:function_def, [name: "add", arity: 2, visibility: :public, line: 2],
            [{:variable, [line: 2], "x"}]},
           {:function_def,
            [
              name: "sum_ok",
              arity: 0,
              visibility: :public,
              return_type: {:refinement_type, [binder: "_proof_x"], []},
              line: 3
            ], [{:literal, [line: 3], 196}]}
         ]}

      findings = Proofs.check(ast, file: "lib/inline_proof_mod.cure")
      refute Enum.any?(findings, &(&1.rule == "cure.proof.missing_companion_proof"))
    end
  end

  describe "End-to-end Cure source checks & deterministic pipe auto-fixer" do
    test "detects nested calls and rewrites them cleanly to |> pipelines" do
      if AST.available?() do
        source = """
        mod PipelineDemo
          fn double(x: Int) -> Int = x + x
          fn inc(x: Int) -> Int = x + 1
          fn run(x: Int) -> Int = inc(double(x))

        proof PipelineDemoProps
          fn id_refl(x: Int) -> Eq(Int, x, x) = refl
        """

        assert {:ok, findings} = Checks.check_source(source, file: "lib/pipeline_demo.cure")
        assert Enum.any?(findings, &(&1.rule == "cure.pipe.nested_calls"))
        refute Enum.any?(findings, &(&1.rule == "cure.proof.missing_companion_proof"))

        assert {:ok, rewritten, 1} = Pipes.rewrite_pipes(source)
        assert rewritten =~ "x |> double() |> inc()"
        assert rewritten =~ "proof PipelineDemoProps"

        # Rewritten source must parse cleanly and have zero nested-call findings
        assert {:ok, post_findings} =
                 Checks.check_source(rewritten, file: "lib/pipeline_demo.cure")

        refute Enum.any?(post_findings, &(&1.rule == "cure.pipe.nested_calls"))
      end
    end

    test "runs in-process Cure.Compiler.Tips (H001-H019) and respects enable_tips: false" do
      if Yoke.Cure.Checks.Tips.available?() do
        source = """
        mod TipDemo
          use Std.Io
          use Std.List
          fn neg(x: Int) -> Int = 0 - x
        """

        assert {:ok, findings} = Checks.check_source(source, file: "lib/tip_demo.cure")
        tip_rules = findings |> Enum.filter(&(&1.category == :tip)) |> Enum.map(& &1.rule)
        assert "cure.tip.H012" in tip_rules or "cure.tip.H019" in tip_rules

        assert {:ok, disabled_findings} =
                 Checks.check_source(source, file: "lib/tip_demo.cure", enable_tips: false)

        assert Enum.filter(disabled_findings, &(&1.category == :tip)) == []
      end
    end
  end
end
