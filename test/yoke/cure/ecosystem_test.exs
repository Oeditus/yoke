defmodule Yoke.Cure.EcosystemTest do
  use ExUnit.Case, async: true

  alias Yoke.Audit
  alias Yoke.Audit.Profiles
  alias Yoke.Cure.{AST, Compiler}
  alias Yoke.CurePlugins
  alias Yoke.MCP.ServerManager
  alias Yoke.Plugin.DefaultTools
  alias Yoke.Workflow.Steps.Lint, as: WorkflowLint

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

  describe "cure mcp & cure_eval tool" do
    test "maybe_auto_start_cure_mcp/2 skips when auto_mcp is false or not a Cure project", %{
      tmp: tmp
    } do
      assert :skipped == ServerManager.maybe_auto_start_cure_mcp(tmp)

      File.write!(Path.join(tmp, "cure.json"), ~s({"name": "demo"}))
      assert :skipped == ServerManager.maybe_auto_start_cure_mcp(tmp, auto_mcp: false)

      assert {:error, msg} = ServerManager.start_cure_mcp(target_dir: tmp, cure_bin: nil)
      assert msg =~ "Cure executable"
    end

    test "cure_eval tool is registered and checks a valid Cure snippet" do
      tool_names = Enum.map(DefaultTools.tools(), & &1.name)
      assert "cure_eval" in tool_names

      if Compiler.available?() do
        snippet = """
        mod EvalDemo
          fn id(x: Int) -> Int = x
        """

        assert {:ok, _out} = DefaultTools.evaluate_cure(%{"code" => snippet, "mode" => "check"})
      end
    end
  end

  describe "Cure v0.39.0 Cure.toml, proofs/, and trust/doctor wrappers" do
    test "reads Cure.toml manifest, detects proofs/ root, and updates Audit/Doctor", %{tmp: tmp} do
      File.mkdir_p!(Path.join(tmp, "lib"))
      File.mkdir_p!(Path.join(tmp, "proofs"))

      File.write!(
        Path.join(tmp, "Cure.toml"),
        """
        [project]
        name = "ml_kem"
        version = "0.2.0"
        edition = "2026"
        source_paths = ["lib"]
        proof_paths = ["proofs"]

        [entry]
        file = "lib/main.cure"
        """
      )

      manifest = Compiler.read_manifest(tmp)
      assert manifest["name"] == "ml_kem"
      assert manifest["version"] == "0.2.0"
      assert manifest["edition"] == "2026"
      assert manifest["source_paths"] == ["lib"]
      assert manifest["proof_paths"] == ["proofs"]
      assert manifest["entry_file"] == "lib/main.cure"
      assert manifest["manifest_file"] == "Cure.toml"

      assert CurePlugins.cure_project?(tmp)
      assert "cure" in Yoke.Practices.detect_languages(tmp)

      layout = Yoke.Practices.detect_cure_layout(tmp)
      assert layout.project_name == "ml_kem"
      assert layout.edition == "2026"
      assert "lib" in layout.source_roots
      assert "proofs" in layout.source_roots

      profile = Profiles.resolve(tmp, ["cure"])
      assert "proofs/**/*.cure" in profile.source_globs
      assert "Cure.lock" in profile.lockfiles
      gates = Profiles.detect_quality_gates(tmp, profile)
      assert "Cure.toml" in gates

      check =
        Yoke.CLI.Doctor.check_cure_toolchain(tmp,
          cure_bin: "/usr/bin/cure",
          cure_version: "Cure 0.39.0"
        )

      assert check.status == :ok
      assert check.details =~ "Cure.toml: true"
      assert check.details =~ "proofs/: true"
    end

    test "Compiler wraps v0.39.0 audit_trust flags, audit_trust_check, doctor, and fmt modes" do
      runner = fn _bin, args, _cwd -> {Enum.join(args, " "), 0} end

      assert {:ok, "audit trust MyMod --path proofs --format json --strict"} =
               Compiler.audit_trust("MyMod",
                 path: "proofs",
                 format: :json,
                 strict: true,
                 runner: runner
               )

      assert {:ok, "audit trust --check --format json"} =
               Compiler.audit_trust_check(format: :json, runner: runner)

      assert {:ok, "doctor"} = Compiler.doctor(runner: runner)

      assert {:ok, "fmt --check --safe lib/a.cure"} =
               Compiler.fmt_check("lib/a.cure", mode: :safe, runner: runner)
    end

    test "Compiler supports Cure v0.40.0 tips/hints flags, multi-file check, project-wide compile, and migrate_proofs" do
      runner = fn _bin, args, _cwd -> {Enum.join(args, " "), 0} end

      assert {:ok, "check --no-tips lib/a.cure lib/b.cure"} =
               Compiler.check(["lib/a.cure", "lib/b.cure"], tips: false, runner: runner)

      assert {:ok, "compile"} = Compiler.compile(nil, runner: runner)

      assert {:ok, "compile --hints"} = Compiler.compile(nil, hints: true, runner: runner)

      assert {:ok, "compile --hints lib/a.cure"} =
               Compiler.compile("lib/a.cure", hints: true, runner: runner)

      assert {:ok, "migrate --proofs --dry-run"} = Compiler.migrate_proofs(runner: runner)

      assert {:ok, "migrate --proofs"} = Compiler.migrate_proofs(dry_run: false, runner: runner)

      assert ["H001", "H019"] =
               Compiler.extract_tip_codes(
                 "lib/a.cure:4:2 [H001] Use binder pipe\nlib/a.cure:1:1 [H019] Group use imports\n[H001] dup"
               )
    end

    test "Practices include Cure v0.40.0 syntax, tips, and detect inline proof declarations", %{
      tmp: tmp
    } do
      items = Yoke.Practices.default_practices_for("cure")
      joined = Enum.join(items, "\n")

      assert joined =~ "H001"
      assert joined =~ "H019"
      assert joined =~ "@allow"
      assert joined =~ "^x"
      assert joined =~ "proof name : lhs == rhs"
      assert joined =~ "use Std.{Io, String, List, Map}"

      File.mkdir_p!(Path.join(tmp, "lib"))

      File.write!(
        Path.join(tmp, "lib/arith.cure"),
        """
        mod Arith
          proof seven_by_seven : 91 + 105 == 196
        """
      )

      layout = Yoke.Practices.detect_cure_layout(tmp)
      assert layout.proof_files == 1
    end

    test "CurePlugins batches multi-file cure check, runs Trusted.* contract check, and tracks inline proofs/tips",
         %{tmp: tmp} do
      File.mkdir_p!(Path.join(tmp, "lib/trusted"))
      File.write!(Path.join(tmp, "Cure.toml"), "[project]\nname = \"demo\"\n")
      File.write!(Path.join(tmp, "lib/a.cure"), "mod A\n  fn f(x: Int) -> Int = x\n")

      File.write!(
        Path.join(tmp, "lib/trusted/file.cure"),
        "mod Trusted.File\n  fn read(p: String) -> String = p\n"
      )

      test_pid = self()

      runner = fn _bin, args, _cwd ->
        send(test_pid, {:cure_cmd, args})
        {"", 0}
      end

      {:ok, report} =
        CurePlugins.run_on_diff(tmp,
          changed_files: ["lib/a.cure", "lib/trusted/file.cure"],
          plugins: ["cure_check", "cure_trust"],
          runner: runner
        )

      refute report.skipped
      assert_received {:cure_cmd, ["check", "lib/a.cure", "lib/trusted/file.cure"]}
      assert_received {:cure_cmd, ["audit", "trust", "--check"]}
      assert Map.has_key?(report.metrics, :inline_proofs)
      assert Map.has_key?(report.metrics, :tips)
      assert CurePlugins.format_for_prompt(report) =~ "inline_proofs="
      assert CurePlugins.format_for_prompt(report) =~ "tips="
    end

    test "bundled cure workflow materializes cleanly and gates Steps.Lint on cure checks", %{
      tmp: tmp
    } do
      assert "cure" in Yoke.Workflow.Definition.bundled_names()
      assert {:ok, defn} = Yoke.Workflow.Definition.load("cure", tmp)
      assert defn.name == "cure"
      assert defn.rules_scope == "cure_workflow"
      assert Enum.any?(defn.steps, &(&1["type"] == "lint" and &1["tools"] == "cure"))

      File.write!(Path.join(tmp, "Cure.toml"), "[project]\nname = \"wf_demo\"\n")
      run_id = Yoke.Workflow.Store.new_run_id("cure")
      Yoke.Workflow.Store.init_run!(run_id, defn, tmp)

      test_pid = self()

      runner = fn _bin, args, _cwd ->
        send(test_pid, {:wf_cure_cmd, args})
        {"ok", 0}
      end

      ctx = %{
        cwd: tmp,
        run_id: run_id,
        original_branch: "main",
        cure_opts: [runner: runner]
      }

      assert {:ok, _updated_ctx} = WorkflowLint.run(ctx, %{"tools" => "cure"})
      assert_received {:wf_cure_cmd, ["fmt", "--check", "."]}
      assert_received {:wf_cure_cmd, ["check", "."]}
      assert_received {:wf_cure_cmd, ["verify", "--strict"]}
    end
  end
end
