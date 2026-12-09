defmodule Yoke.Cure.CompilerAndLintTest do
  use ExUnit.Case, async: true

  alias Yoke.CI.Lint, as: CILint
  alias Yoke.CI.Lint.Parser, as: CILintParser
  alias Yoke.Cure.AST
  alias Yoke.Cure.Compiler
  alias Yoke.Linter
  alias Yoke.Linter.Parser, as: LinterParser

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "yoke_cure_p4_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, tmp: tmp}
  end

  describe "Yoke.Cure.Compiler" do
    test "extract_error_codes/1 finds unique Cure error codes" do
      output = """
      lib/math.cure:12:4 [E042] Refinement predicate could not be discharged
      lib/math.cure:18:2 [E105] Non-exhaustive match
      lib/math.cure:22:4 [E042] Duplicate code should be deduplicated
      """

      assert Compiler.extract_error_codes(output) == ["E042", "E105"]
    end

    test "check/2 automatically enriches compiler errors with `cure explain <Eddd>`" do
      runner = fn _bin, args, _cwd ->
        case args do
          ["check", "lib/bad.cure"] ->
            {"lib/bad.cure:5:1 [E042] Type mismatch in proof obligation", 1}

          ["explain", "E042"] ->
            {"E042: SMT solver could not discharge refinement predicate.", 0}
        end
      end

      assert {:error, msg} = Compiler.check("lib/bad.cure", runner: runner)
      assert msg =~ "Type mismatch in proof obligation"
      assert msg =~ "=== Cure Error Explanations ==="
      assert msg =~ "SMT solver could not discharge refinement predicate"
    end

    test "check/2 skips explanation enrichment when auto_explain_errors: false" do
      runner = fn _bin, ["check", _], _cwd ->
        {"lib/bad.cure:5:1 [E042] Type mismatch", 1}
      end

      assert {:error, msg} =
               Compiler.check("lib/bad.cure", runner: runner, auto_explain_errors: false)

      refute msg =~ "=== Cure Error Explanations ==="
    end

    test "discover_cure_files/1 and discover_modules/1 skip _build and test files", %{tmp: tmp} do
      File.mkdir_p!(Path.join(tmp, "lib"))
      File.mkdir_p!(Path.join(tmp, "test"))
      File.mkdir_p!(Path.join(tmp, "_build/cure"))

      File.write!(Path.join(tmp, "lib/calc.cure"), "mod Calc\n  fn id(x: Int) -> Int = x\n")
      File.write!(Path.join(tmp, "test/calc_test.cure"), "mod CalcTest\n  fn t() -> Int = 1\n")
      File.write!(Path.join(tmp, "_build/cure/gen.cure"), "mod Ignored\n")

      files = Compiler.discover_cure_files(tmp)
      assert "lib/calc.cure" in files
      assert "test/calc_test.cure" in files
      refute "_build/cure/gen.cure" in files

      assert Compiler.discover_modules(tmp) == ["Calc"]
    end
  end

  describe "Yoke.Linter & Yoke.Linter.Parser Cure support" do
    test "list_tools/0 advertises Cure tools" do
      names = Enum.map(Linter.list_tools(), & &1.name)
      assert "cure" in names
      assert "cure_ast" in names
      assert "cure_check" in names
      assert "cure_fmt" in names
      assert "cure_trust" in names
      assert "cure_verify" in names
      assert "cure_fix" in names
    end

    test "run(\"cure_ast\") analyzes Cure files in-process", %{tmp: tmp} do
      if AST.available?() do
        File.mkdir_p!(Path.join(tmp, "lib"))

        File.write!(
          Path.join(tmp, "lib/sample.cure"),
          """
          mod Sample
            fn double(x: Int) -> Int = x + x
            fn quad(x: Int) -> Int = double(double(x))
          """
        )

        assert {:ok, output} = Linter.run("cure_ast", tmp)
        assert output =~ "cure.pipe.nested_calls"
        assert output =~ "cure.proof.missing_companion_proof"
      end
    end

    test "Linter.Parser parses Cure MetaAST and compiler diagnostic lines" do
      raw = """
      lib/sample.cure:3:28 [MEDIUM] cure.pipe.nested_calls: Nested function call chain
      lib/sample.cure:8:4 [E042] Refinement predicate failed
      lib/sample.cure:12: Unbound variable `y`
      """

      findings = LinterParser.parse(raw, "cure")
      assert length(findings) == 3
      assert Enum.map(findings, & &1.line) == [3, 8, 12]
      assert Enum.at(findings, 0).check == "cure.pipe.nested_calls"
      assert Enum.at(findings, 1).check == "E042"
    end
  end

  describe "Yoke.CI.Lint & Parser Cure support" do
    test "default_tools_for/1 selects Cure CI tools for Cure projects", %{tmp: tmp} do
      File.write!(Path.join(tmp, "cure.json"), ~s({"name": "demo"}))
      assert CILint.default_tools_for(tmp) == CILint.cure_tools()
    end

    test "CI.Lint.run/1 executes cure_ast in-process and reports unified findings", %{tmp: tmp} do
      if AST.available?() do
        File.mkdir_p!(Path.join(tmp, "lib"))

        File.write!(
          Path.join(tmp, "lib/pipe_me.cure"),
          """
          mod PipeMe
            fn inc(x: Int) -> Int = x + 1
            fn bad(x: Int) -> Int = inc(inc(x))
          """
        )

        assert {:ok, report} = CILint.run(cwd: tmp, tools: ["cure_ast"], fail_on: "medium")
        assert report.findings != []
        assert Enum.any?(report.findings, &(&1.title == "cure.pipe.nested_calls"))
      end
    end

    test "CI.Lint.Parser parses cure_ast, cure_check, cure_fmt, and cure_trust outputs" do
      ast_findings =
        CILintParser.parse(
          "cure_ast",
          "lib/a.cure:4:10 [MEDIUM] cure.pipe.nested_calls: Use |>"
        )

      assert [%{file: "lib/a.cure", line: 4, title: "cure.pipe.nested_calls", severity: "medium"}] =
               ast_findings

      check_findings =
        CILintParser.parse("cure_check", "lib/a.cure:9:2 [E042] Proof failed")

      assert [%{file: "lib/a.cure", line: 9, title: "cure_check [E042]", severity: "high"}] =
               check_findings

      tip_findings =
        CILintParser.parse(
          "cure_check",
          "lib/a.cure:4:2 [H002] Nested calls can be rewritten with |>"
        )

      assert [%{file: "lib/a.cure", line: 4, title: "cure_check [H002]", severity: "low"}] =
               tip_findings

      fmt_findings = CILintParser.parse("cure_fmt", "lib/a.cure\n")
      assert [%{file: "lib/a.cure", title: "cure_fmt", severity: "low"}] = fmt_findings

      trust_findings =
        CILintParser.parse("cure_trust", "[Ledger] UNTRUSTED: assume/0 reachable")

      assert [%{title: "cure_trust", severity: "high"}] = trust_findings
    end
  end

  describe "symlink resolution for cure executable" do
    test "resolves symlinked parent directories before executing cure_bin", %{tmp: tmp} do
      real_dir = Path.join([tmp, "nested", "real_dir"])
      File.mkdir_p!(real_dir)

      script_path = Path.join(real_dir, "fake_cure")
      File.write!(script_path, "#!/bin/sh\necho \"$0\"\n")
      File.chmod!(script_path, 0o755)

      link_dir = Path.join(tmp, "dir_link")
      File.ln_s!("nested/real_dir/", link_dir)

      symlinked_bin = Path.join(link_dir, "fake_cure")

      assert {:ok, output} =
               Compiler.run_cure(["version"], cure_bin: symlinked_bin, cwd: tmp)

      assert output == Path.expand(script_path)
    end
  end

  describe "auto_check_on_write and Cure mechanical linter fixes" do
    test "maybe_auto_check_cure_write appends cure check tips/errors when enabled", %{tmp: tmp} do
      cure_file = Path.join(tmp, "lib/sample.cure")
      File.mkdir_p!(Path.dirname(cure_file))
      File.write!(cure_file, "mod Sample\n  fn id(x: Int) -> Int = x\n")

      # Disabled by default -> returns empty string
      assert "" == Yoke.Plugin.DefaultTools.maybe_auto_check_cure_write(cure_file, cwd: tmp)

      # Enabled with tips output -> appends [cure check]
      ok_runner = fn _bin, ["check", ^cure_file], _cwd ->
        {"lib/sample.cure:2:2 [H002] Use |>", 0}
      end

      assert result =
               Yoke.Plugin.DefaultTools.maybe_auto_check_cure_write(cure_file,
                 cwd: tmp,
                 auto_check_on_write: true,
                 runner: ok_runner
               )

      assert result =~ "[cure check]"
      assert result =~ "[H002]"

      # Enabled with error output -> appends [cure check errors]
      err_runner = fn _bin, ["check", ^cure_file], _cwd ->
        {"lib/sample.cure:2:2 [E001] Type mismatch", 1}
      end

      assert err_result =
               Yoke.Plugin.DefaultTools.maybe_auto_check_cure_write(cure_file,
                 cwd: tmp,
                 auto_check_on_write: true,
                 auto_explain_errors: false,
                 runner: err_runner
               )

      assert err_result =~ "[cure check errors]"
      assert err_result =~ "[E001]"
    end

    test "Linter.Parser parses bare cure fmt paths and Linter.Fixer mechanically fixes nested pipes",
         %{tmp: tmp} do
      [fmt_finding] = Yoke.Linter.Parser.parse("lib/sample.cure\n", "cure_fmt")
      assert fmt_finding.file == "lib/sample.cure"
      assert fmt_finding.check == "Cure.Format"
      assert fmt_finding.tool == "cure_fmt"

      if Yoke.Cure.AST.available?() do
        file = Path.join(tmp, "lib/pipe_fix.cure")
        File.mkdir_p!(Path.dirname(file))

        File.write!(
          file,
          """
          mod PipeFix
            fn inc(x: Int) -> Int = x + 1
            fn bad(x: Int) -> Int = inc(inc(x))
          """
        )

        finding = %Yoke.Linter.Parser.Finding{
          file: "lib/pipe_fix.cure",
          line: 3,
          column: 27,
          check: "cure.pipe.nested_calls",
          message: "Use |>",
          tool: "cure_ast"
        }

        assert {:ok, patch} = Yoke.Linter.Fixer.propose_fix(finding, tmp)
        assert patch.fix_type == :mechanical
        assert patch.replacement_text =~ "x |> inc() |> inc()"
      end
    end

    test "Compiler appends proof-assistant nudge on proof holes and Linter exposes cure_trust_check / cure_migrate_proofs" do
      enriched =
        Compiler.enrich_with_explanations("lib/p.cure:4:2: unsolved goal ?rhs",
          auto_explain_errors: false
        )

      assert enriched =~ "mcp_cure_get_proof_state"
      assert enriched =~ "mcp_cure_try_tactic"

      tool_names = Enum.map(Yoke.Linter.list_tools(), & &1.name)
      assert "cure_trust_check" in tool_names
      assert "cure_migrate_proofs" in tool_names

      cure_eval_tool =
        Enum.find(Yoke.Plugin.DefaultTools.tools(), &(&1.name == "cure_eval"))

      assert "explain" in cure_eval_tool.parameters.properties.mode.enum
    end
  end
end
