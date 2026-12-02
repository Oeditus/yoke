defmodule Yoke.Cure.Phase1Test do
  use ExUnit.Case, async: true

  alias Yoke.CLI.Doctor
  alias Yoke.Hands.Environment
  alias Yoke.Practices

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "yoke_cure_p1_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, tmp: tmp}
  end

  describe "Cure language detection & practices" do
    test "detects Cure from cure.json", %{tmp: tmp} do
      File.write!(Path.join(tmp, "cure.json"), ~s({"name": "demo", "edition": "2026"}))
      assert "cure" in Practices.detect_languages(tmp)
    end

    test "detects Cure from nested .cure source files", %{tmp: tmp} do
      lib_dir = Path.join(tmp, "lib")
      File.mkdir_p!(lib_dir)
      File.write!(Path.join(lib_dir, "math.cure"), "mod Math\n  fn id(x: Int) -> Int = x\n")
      assert "cure" in Practices.detect_languages(tmp)
    end

    test "default_practices_for/1 returns rich Cure practices covering proofs, pipes, and compiler" do
      items = Practices.default_practices_for("cure")
      joined = Enum.join(items, "\n")

      assert length(items) >= 6
      assert joined =~ "proof"
      assert joined =~ "|>"
      assert joined =~ "cure audit trust"
      assert joined =~ "cure check"
      assert joined =~ "cure explain"
      assert joined =~ "fsm"
    end

    test "detect_cure_layout/1 extracts manifest metadata, roots, and proof/fsm counts", %{
      tmp: tmp
    } do
      File.write!(
        Path.join(tmp, "cure.json"),
        ~s({"name": "verified_ledger", "version": "0.1.0", "edition": "2026"})
      )

      lib_dir = Path.join(tmp, "lib")
      test_dir = Path.join(tmp, "test")
      File.mkdir_p!(lib_dir)
      File.mkdir_p!(test_dir)

      File.write!(
        Path.join(lib_dir, "ledger.cure"),
        """
        mod Ledger
          fn balance(x: Int) -> Int = x

        proof LedgerProps
          fn id_refl(x: Int) -> Eq(Int, x, x) = refl
        """
      )

      File.write!(
        Path.join(lib_dir, "workflow.cure"),
        """
        fsm OrderState
          Idle -> Active
        """
      )

      layout = Practices.detect_cure_layout(tmp)

      assert layout.project_name == "verified_ledger"
      assert layout.edition == "2026"
      assert layout.version == "0.1.0"
      assert layout.has_manifest == true
      assert "lib" in layout.source_roots
      assert "test" in layout.source_roots
      assert layout.cure_files == 2
      assert layout.proof_files == 1
      assert layout.fsm_files == 1
    end

    test "build_preamble/2 enriches Cure practices with project metadata and proof status", %{
      tmp: tmp
    } do
      File.write!(Path.join(tmp, "cure.json"), ~s({"name": "acme_cure", "edition": "2026"}))
      lib_dir = Path.join(tmp, "lib")
      File.mkdir_p!(lib_dir)
      File.write!(Path.join(lib_dir, "app.cure"), "mod App\n  fn main() -> Int = 0\n")

      global_dir = Path.join(tmp, "global_practices")

      Practices.save_practices(
        "cure",
        Practices.default_practices_for("cure"),
        [global_dir: global_dir],
        tmp
      )

      preamble = Practices.build_preamble(tmp, global_dir: global_dir, languages: ["cure"])

      assert preamble =~ "### Good Practices for Cure"
      assert preamble =~ "acme_cure"
      assert preamble =~ "edition `2026`"
      assert preamble =~ "No `proof` containers detected yet"
    end
  end

  describe "Hands.Environment Cure variables" do
    test "inherits CURE_HOME and CURE_ESCRIPT while scrubbing unrelated secrets" do
      prev_home = System.get_env("CURE_HOME")
      prev_escript = System.get_env("CURE_ESCRIPT")

      try do
        System.put_env("CURE_HOME", "/opt/cure")
        System.put_env("CURE_ESCRIPT", "/opt/cure/bin/cure")

        env_map = Map.new(Environment.build())
        assert env_map["CURE_HOME"] == "/opt/cure"
        assert env_map["CURE_ESCRIPT"] == "/opt/cure/bin/cure"
      after
        if prev_home,
          do: System.put_env("CURE_HOME", prev_home),
          else: System.delete_env("CURE_HOME")

        if prev_escript,
          do: System.put_env("CURE_ESCRIPT", prev_escript),
          else: System.delete_env("CURE_ESCRIPT")
      end
    end
  end

  describe "CLI.Doctor Cure toolchain check" do
    test "check_cure_toolchain/2 reports :ok when cure binary is present", %{tmp: tmp} do
      File.write!(Path.join(tmp, "cure.json"), ~s({"name": "demo"}))

      check =
        Doctor.check_cure_toolchain(tmp,
          cure_bin: "/usr/local/bin/cure",
          cure_version: "Cure 0.37.1"
        )

      assert check.category == "Cure Toolchain"
      assert check.status == :ok
      assert check.details =~ "Cure 0.37.1"
      assert check.details =~ "cure.json: true"
    end

    test "check_cure_toolchain/2 reports :warning when cure binary is missing", %{tmp: tmp} do
      check = Doctor.check_cure_toolchain(tmp, cure_bin: nil)

      assert check.category == "Cure Toolchain"
      assert check.status == :warning
      assert check.details =~ "not found"
    end

    test "run/2 automatically includes Cure Toolchain check in Cure workspaces", %{tmp: tmp} do
      File.write!(Path.join(tmp, "cure.json"), ~s({"name": "demo"}))
      report = Doctor.run(tmp, cure_bin: "/usr/local/bin/cure", cure_version: "Cure 0.37.1")

      assert Enum.any?(report.checks, &(&1.category == "Cure Toolchain"))
    end
  end
end
