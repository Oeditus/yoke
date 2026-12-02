defmodule Yoke.Cure.EcosystemTest do
  use ExUnit.Case, async: true

  alias Yoke.Audit
  alias Yoke.Audit.Profiles
  alias Yoke.Cure.{AST, Compiler}
  alias Yoke.CurePlugins
  alias Yoke.MCP.ServerManager
  alias Yoke.Plugin.DefaultTools

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "yoke_cure_p5_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, tmp: tmp}
  end

  describe "Yoke.CurePlugins" do
    test "skips non-Cure workspaces and respects cure_plugins: false opt-out", %{tmp: tmp} do
      assert {:ok, %{skipped: true, reason: :not_cure}} = CurePlugins.run_on_diff(tmp)

      File.write!(Path.join(tmp, "cure.json"), ~s({"name": "demo"}))

      assert {:ok, %{skipped: true, reason: :opted_out}} =
               CurePlugins.run_on_diff(tmp, cure_plugins: false)
    end

    test "runs cure_ast + compiler plugins on changed .cure files and computes proof metrics", %{
      tmp: tmp
    } do
      File.write!(Path.join(tmp, "cure.json"), ~s({"name": "ledger"}))
      File.mkdir_p!(Path.join(tmp, "lib"))

      File.write!(
        Path.join(tmp, "lib/ledger.cure"),
        """
        mod Ledger
          fn double(x: Int) -> Int = x + x
          fn quad(x: Int) -> Int = double(double(x))

        proof LedgerProps
          fn id_refl(x: Int) -> Eq(Int, x, x) = refl
        """
      )

      runner = fn _bin, args, _cwd ->
        case args do
          ["check", _] -> {"ok", 0}
          ["fmt", "--check", _] -> {"", 0}
          ["audit", "trust", "Ledger"] -> {"", 0}
        end
      end

      assert {:ok, report} =
               CurePlugins.run_on_diff(tmp,
                 changed_files: ["lib/ledger.cure"],
                 runner: runner
               )

      assert report.skipped == false
      assert report.files == ["lib/ledger.cure"]

      if AST.available?() do
        assert report.metrics.modules == 1
        assert report.metrics.proofs == 1
        assert report.metrics.proof_to_module_ratio == 1.0
      end

      prompt_block = CurePlugins.format_for_prompt(report)
      assert prompt_block =~ "Proof metrics"
      assert prompt_block =~ "### Cure Plugin: cure_ast"

      summary = CurePlugins.format_summary(report)
      assert summary =~ "Cure plugins"
      assert summary =~ "Proofs:"
    end
  end

  describe "Yoke.Audit.Profiles & Yoke.Audit Cure support" do
    test "resolves Cure audit profile, sibling test mapping, and quality gates", %{tmp: tmp} do
      File.write!(Path.join(tmp, "cure.json"), ~s({"name": "demo"}))

      profile = Profiles.resolve(tmp, ["cure"])
      assert "lib/**/*.cure" in profile.source_globs
      assert "test/**/*_test.cure" in profile.test_globs
      assert "cure.lock" in profile.lockfiles
      assert :cure in profile.test_mappings

      assert Profiles.expected_test_path("lib/math.cure", :cure) == "test/math_test.cure"
      assert Profiles.expected_test_path("src/fsm.cure", :cure) == "test/fsm_test.cure"
      assert Profiles.expected_test_path("test/math_test.cure", :cure) == nil

      gates = Profiles.detect_quality_gates(tmp, profile)
      assert "cure.json" in gates
    end

    test "Audit.collect/2 collects cure_plugins and renders proof summary", %{tmp: tmp} do
      File.write!(Path.join(tmp, "cure.json"), ~s({"name": "demo"}))
      File.mkdir_p!(Path.join(tmp, "lib"))
      File.write!(Path.join(tmp, "lib/a.cure"), "mod A\n  fn id(x: Int) -> Int = x\n")

      runner = fn _bin, _args, _cwd -> {"", 0} end
      facts = Audit.collect(tmp, runner: runner, plugins: ["cure_ast"])

      assert "cure" in facts.shape.languages
      assert is_map(facts.cure_plugins)

      rendered = Audit.format_facts(facts)
      assert rendered =~ "Cure Language Plugins & Proof Metrics"
    end
  end

  describe "cure mcp & evaluate_cure tool" do
    test "maybe_auto_start_cure_mcp/2 skips when auto_mcp is false or not a Cure project", %{
      tmp: tmp
    } do
      assert :skipped == ServerManager.maybe_auto_start_cure_mcp(tmp)

      File.write!(Path.join(tmp, "cure.json"), ~s({"name": "demo"}))
      assert :skipped == ServerManager.maybe_auto_start_cure_mcp(tmp, auto_mcp: false)

      assert {:error, msg} = ServerManager.start_cure_mcp(target_dir: tmp, cure_bin: nil)
      assert msg =~ "Cure executable"
    end

    test "evaluate_cure tool is registered and checks a valid Cure snippet" do
      tool_names = Enum.map(DefaultTools.tools(), & &1.name)
      assert "evaluate_cure" in tool_names

      if Compiler.available?() do
        snippet = """
        mod EvalDemo
          fn id(x: Int) -> Int = x
        """

        assert {:ok, _out} = DefaultTools.evaluate_cure(%{"code" => snippet, "mode" => "check"})
      end
    end
  end
end
