defmodule Yoke.DartSupportTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  alias Yoke.Audit.Profiles
  alias Yoke.Linter
  alias Yoke.Practices

  test "Practices detects Dart projects and ships default practices", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "pubspec.yaml"), "name: sample_app\n")
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/main.dart"), "void main() {}\n")

    assert "dart" in Practices.detect_languages(dir)
    assert [_ | _] = defaults = Practices.default_practices_for("dart")
    assert Enum.any?(defaults, &String.contains?(&1, "dart analyze"))
  end

  test "Audit.Profiles resolves Dart source/test globs and lockfile", %{tmp_dir: dir} do
    profile = Profiles.resolve(dir, ["dart"])
    assert "lib/**/*.dart" in profile.source_globs
    assert "test/**/*_test.dart" in profile.test_globs
    assert "pubspec.lock" in profile.lockfiles
  end

  test "Linter lists dart tool and reports missing pubspec.yaml cleanly", %{tmp_dir: dir} do
    tool_names = Enum.map(Linter.list_tools(), & &1.name)
    assert "dart" in tool_names

    assert {:error, msg} = Linter.run("dart", dir)
    assert msg =~ "No pubspec.yaml found"
  end
end
