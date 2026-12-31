defmodule Yoke.ConfigTest do
  use ExUnit.Case, async: true

  alias Yoke.Config

  test "loads config with default values" do
    config = Config.load_config()
    assert is_map(config)
    assert Map.has_key?(config, "model")
  end

  test "defaults per-million-token prices to 100,000,000 tokens per 1 USD ($0.01/1M)" do
    assert Config.default_config_value("price_per_million_prompt_tokens") == 0.01
    assert Config.default_config_value("price_per_million_completion_tokens") == 0.01
  end

  test "defaults local token_budget to 100,000,000 and allows workspace override" do
    assert Config.default_config_value("token_budget") == 100_000_000

    tmp_dir =
      Path.join(System.tmp_dir!(), "config_budget_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    assert :ok = Config.save_config(%{"token_budget" => 5_000_000}, tmp_dir)
    assert Config.load_config(tmp_dir)["token_budget"] == 5_000_000
    File.rm_rf!(tmp_dir)
  end

  test "allows overriding per-million-token prices in config" do
    tmp_dir =
      Path.join(System.tmp_dir!(), "config_price_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)

    cfg = %{
      "price_per_million_prompt_tokens" => 1.0,
      "price_per_million_completion_tokens" => 2.0
    }

    assert :ok = Config.save_config(cfg, tmp_dir)
    loaded = Config.load_config(tmp_dir)
    assert loaded["price_per_million_prompt_tokens"] == 1.0
    assert loaded["price_per_million_completion_tokens"] == 2.0

    File.rm_rf!(tmp_dir)
  end

  test "defaults max_tool_depth to 1000 and allows workspace override" do
    assert Config.load_config()["max_tool_depth"] == 1000

    tmp_dir =
      Path.join(System.tmp_dir!(), "config_depth_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    assert :ok = Config.save_config(%{"max_tool_depth" => 250}, tmp_dir)
    assert Config.load_config(tmp_dir)["max_tool_depth"] == 250

    File.rm_rf!(tmp_dir)
  end

  test "defaults paste inline thresholds to 3 lines (4+ collapse) and 1000 chars and allows override" do
    config = Config.load_config()
    assert config["paste_inline_max_lines"] == 3
    assert config["paste_inline_max_chars"] == 1000

    tmp_dir =
      Path.join(System.tmp_dir!(), "config_paste_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    assert :ok =
             Config.save_config(
               %{"paste_inline_max_lines" => 8, "paste_inline_max_chars" => 2500},
               tmp_dir
             )

    loaded = Config.load_config(tmp_dir)
    assert loaded["paste_inline_max_lines"] == 8
    assert loaded["paste_inline_max_chars"] == 2500
  end

  test "defaults plan gate to enabled with threshold 2" do
    config = Config.load_config()
    assert config["plan_gate_enabled"] == true
    assert config["plan_gate_threshold"] == 2
  end

  test "allows overriding plan gate defaults in config" do
    tmp_dir =
      Path.join(System.tmp_dir!(), "config_plangate_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)

    cfg = %{"plan_gate_enabled" => false, "plan_gate_threshold" => 5}
    assert :ok = Config.save_config(cfg, tmp_dir)

    loaded = Config.load_config(tmp_dir)
    assert loaded["plan_gate_enabled"] == false
    assert loaded["plan_gate_threshold"] == 5

    File.rm_rf!(tmp_dir)
  end

  test "defaults explicit_questions_enabled to true and allows opting out" do
    tmp_dir =
      Path.join(System.tmp_dir!(), "config_explicit_q_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    assert Config.load_config(tmp_dir)["explicit_questions_enabled"] == true
    assert Config.explicit_questions_enabled?(tmp_dir) == true

    assert {:ok, _} = Config.put_local("explicit_questions_enabled", false, tmp_dir)
    assert Config.load_config(tmp_dir)["explicit_questions_enabled"] == false
    assert Config.explicit_questions_enabled?(tmp_dir) == false
  end

  test "defaults default_branch to nil and allows workspace override" do
    assert Config.load_config()["default_branch"] == nil
    assert Config.default_branch() == nil

    tmp_dir =
      Path.join(System.tmp_dir!(), "config_branch_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    assert :ok = Config.save_config(%{"default_branch" => "main"}, tmp_dir)
    assert Config.load_config(tmp_dir)["default_branch"] == "main"
    assert Config.default_branch(tmp_dir) == "main"

    File.rm_rf!(tmp_dir)
  end

  test "sets global default_branch via Application env" do
    prior = Application.get_env(:yoke, :default_branch)

    on_exit(fn ->
      if prior,
        do: Application.put_env(:yoke, :default_branch, prior),
        else: Application.delete_env(:yoke, :default_branch)
    end)

    Config.set_default_branch("trunk")
    assert Config.default_branch() == "trunk"
  end

  test "defaults max_tokens to nil and allows workspace override" do
    # By default no per-request max_tokens is set, so the provider's own
    # default (rather than a hardcoded value) applies for each request.
    assert Config.load_config()["max_tokens"] == nil

    tmp_dir =
      Path.join(System.tmp_dir!(), "config_maxtokens_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    assert :ok = Config.save_config(%{"max_tokens" => 64_000}, tmp_dir)
    assert Config.load_config(tmp_dir)["max_tokens"] == 64_000

    File.rm_rf!(tmp_dir)
  end

  test "discovers project rules if present or returns empty string" do
    rules = Config.discover_project_rules()
    assert is_binary(rules)
  end

  test "saves and reloads custom configuration" do
    tmp_dir = Path.join(System.tmp_dir!(), "config_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)

    cfg = %{"model" => "deepseek-reasoner", "prompt_format" => "custom> "}
    assert :ok = Config.save_config(cfg, tmp_dir)

    loaded = Config.load_config(tmp_dir)
    assert loaded["model"] == "deepseek-reasoner"
    assert loaded["prompt_format"] == "custom> "

    File.rm_rf!(tmp_dir)
  end

  test "migrates the legacy chat model on load without rewriting workspace config" do
    tmp_dir =
      Path.join(System.tmp_dir!(), "config_model_test_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    legacy_config = %{"model" => "deepseek-chat", "god_mode" => false}
    assert :ok = Config.save_config(legacy_config, tmp_dir)
    config_path = Path.join(tmp_dir, ".yoke/config.json")
    original_content = File.read!(config_path)

    loaded = Config.load_config(tmp_dir)
    assert loaded["model"] == "deepseek-flash"
    assert loaded["god_mode"] == false
    assert File.read!(config_path) == original_content
  end

  describe "project config persistence (issue: 'save to project config')" do
    setup do
      tmp_dir =
        Path.join(
          System.tmp_dir!(),
          "config_persist_test_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)
      {:ok, tmp_dir: tmp_dir}
    end

    test "put_local/3 writes the key immediately to .yoke/config.json", %{tmp_dir: dir} do
      assert {:ok, path} = Config.put_local("god_mode", true, dir)
      assert path == Path.join(Path.expand(dir), ".yoke/config.json")
      assert File.exists?(path)

      # Readable straight from disk -- no session state involved.
      on_disk = Config.read_json_file(path)
      assert on_disk["god_mode"] == true
    end

    test "put_local/3 survives a 'new session' (fresh load_config)", %{tmp_dir: dir} do
      assert {:ok, _} = Config.put_local("plan_gate_enabled", false, dir)
      assert {:ok, _} = Config.put_local("assistant_name", "Persisted", dir)

      # A new session only sees what load_config/1 reads back from disk.
      reloaded = Config.load_config(dir)
      assert reloaded["plan_gate_enabled"] == false
      assert reloaded["assistant_name"] == "Persisted"
    end

    test "put_local/3 does not copy global settings into the project file", %{tmp_dir: dir} do
      # Seed a project file with exactly one key.
      assert {:ok, _} = Config.put_local("model", "project-model", dir)

      # A second, unrelated write must not pull in every default/global key.
      assert {:ok, _} = Config.put_local("god_mode", true, dir)

      on_disk = Config.read_json_file(Config.local_config_path(dir))
      assert on_disk == %{"model" => "project-model", "god_mode" => true}
    end

    test "put_local/3 preserves keys written by a concurrent writer", %{tmp_dir: dir} do
      assert {:ok, _} = Config.put_local("model", "a", dir)
      assert {:ok, _} = Config.put_local("god_mode", true, dir)
      assert {:ok, _} = Config.put_local("plan_gate_enabled", false, dir)

      on_disk = Config.read_json_file(Config.local_config_path(dir))
      assert on_disk["model"] == "a"
      assert on_disk["god_mode"] == true
      assert on_disk["plan_gate_enabled"] == false
    end

    test "put_local/3 creates the .yoke directory on demand", %{tmp_dir: dir} do
      refute File.exists?(Path.join(dir, ".yoke"))
      assert {:ok, _} = Config.put_local("god_mode", true, dir)
      assert File.dir?(Path.join(dir, ".yoke"))
    end

    test "write_json_atomic/2 leaves no temp file behind", %{tmp_dir: dir} do
      path = Path.join(dir, ".yoke/config.json")
      assert {:ok, ^path} = Config.write_json_atomic(path, %{"a" => 1})

      leftovers = Path.wildcard(Path.join(dir, ".yoke/*.tmp"))
      assert leftovers == []
    end

    test "write_json_atomic/2 replaces an existing file completely", %{tmp_dir: dir} do
      path = Path.join(dir, ".yoke/config.json")
      assert {:ok, _} = Config.write_json_atomic(path, %{"a" => 1, "b" => 2})
      assert {:ok, _} = Config.write_json_atomic(path, %{"c" => 3})

      assert Config.read_json_file(path) == %{"c" => 3}
    end

    test "set_tool_permission/3 persists immediately and survives a reload", %{tmp_dir: dir} do
      assert :ok = Config.set_tool_permission("bash", "allow", dir)

      on_disk = Config.read_json_file(Config.local_config_path(dir))
      assert on_disk["tool_permissions"] == %{"bash" => "allow"}

      assert Config.load_config(dir)["tool_permissions"]["bash"] == "allow"
    end

    test "set_tool_permission/3 does not copy global settings into the project file",
         %{tmp_dir: dir} do
      assert :ok = Config.set_tool_permission("bash", "allow", dir)

      on_disk = Config.read_json_file(Config.local_config_path(dir))
      assert Map.keys(on_disk) == ["tool_permissions"]
    end

    test "set_tool_permission/3 keeps previously saved permissions", %{tmp_dir: dir} do
      assert :ok = Config.set_tool_permission("bash", "allow", dir)
      assert :ok = Config.set_tool_permission("write_file", "deny", dir)

      perms = Config.load_config(dir)["tool_permissions"]
      assert perms["bash"] == "allow"
      assert perms["write_file"] == "deny"
    end

    test "local_config_path/1 expands relative cwds", %{tmp_dir: dir} do
      assert Config.local_config_path(dir) == Path.join(Path.expand(dir), ".yoke/config.json")
      assert Path.type(Config.local_config_path(dir)) == :absolute
    end

    test "global_config_path/0 points at ~/.yoke/config.json" do
      assert Config.global_config_path() == Path.expand("~/.yoke/config.json")
    end
  end

  test "sets per-tool permission policy in config" do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "config_perm_test_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)

    assert :ok = Config.set_tool_permission("read_file", "allow", tmp_dir)

    loaded = Config.load_config(tmp_dir)
    assert loaded["tool_permissions"]["read_file"] == "allow"

    File.rm_rf!(tmp_dir)
  end

  test "saves and loads global tool permissions with local overrides" do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "config_global_perm_test_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)

    # `set_global_tool_permission/2` writes the *real* `~/.yoke/config.json`.
    # Snapshot it first and restore it afterwards, so this test can never leak
    # a `glob_tool_test` key into the developer's (or another test's) config.
    global_path = Config.global_config_path()
    original_global = if File.exists?(global_path), do: File.read!(global_path), else: nil

    on_exit(fn ->
      case original_global do
        nil -> File.rm(global_path)
        content -> File.write!(global_path, content)
      end
    end)

    # Save to global config
    assert {:ok, _} = Config.set_global_tool_permission("glob_tool_test", "allow")

    loaded = Config.load_config(tmp_dir)
    assert loaded["tool_permissions"]["glob_tool_test"] == "allow"

    # Local override wins
    assert :ok = Config.set_tool_permission("glob_tool_test", "deny", tmp_dir)
    loaded_override = Config.load_config(tmp_dir)
    assert loaded_override["tool_permissions"]["glob_tool_test"] == "deny"

    File.rm_rf!(tmp_dir)
  end

  describe "assistant_name setting" do
    test "defaults to 'Robby Ott' in config and helper" do
      config = Config.load_config()
      assert config["assistant_name"] == "Robby Ott"
      assert Config.assistant_name() == "Robby Ott"
    end

    test "allows Application environment override" do
      prior = Application.get_env(:yoke, :assistant_name)

      try do
        Config.set_assistant_name("Jarvis")
        assert Config.assistant_name() == "Jarvis"
      after
        if prior != nil do
          Application.put_env(:yoke, :assistant_name, prior)
        else
          Application.delete_env(:yoke, :assistant_name)
        end
      end
    end

    test "allows workspace config file override" do
      prior = Application.get_env(:yoke, :assistant_name)
      # Temporarily ensure application env matches default
      Application.put_env(:yoke, :assistant_name, "Robby Ott")

      tmp_dir =
        Path.join(
          System.tmp_dir!(),
          "config_assistant_name_test_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp_dir)

      try do
        assert :ok = Config.save_config(%{"assistant_name" => "CustomRobot"}, tmp_dir)
        loaded = Config.load_config(tmp_dir)
        assert loaded["assistant_name"] == "CustomRobot"
        assert Config.assistant_name(tmp_dir) == "CustomRobot"
      after
        File.rm_rf!(tmp_dir)

        if prior != nil do
          Application.put_env(:yoke, :assistant_name, prior)
        else
          Application.delete_env(:yoke, :assistant_name)
        end
      end
    end
  end

  describe "reasoning_color/1" do
    test "defaults to gray" do
      # `load_config/1` merges the developer's real `~/.yoke/config.json` over
      # the defaults, and that file may legitimately pin a different colour.
      # `~` resolves via `System.user_home!/0`, which reads the VM's `-home`
      # argument and is therefore fixed at boot -- so it cannot be redirected
      # from inside the test. Instead, assert the documented default directly
      # and separately prove that a workspace config overrides it.
      assert Config.default_config_value("reasoning_color") == "gray"

      tmp_dir =
        Path.join(
          System.tmp_dir!(),
          "config_reasoning_color_default_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp_dir)

      try do
        # With no workspace override the resolved value falls back to the
        # default whenever the global config does not pin a colour.
        global = Path.expand("~/.yoke/config.json")
        global_color = Config.read_json_file(global)["reasoning_color"]

        if is_nil(global_color) do
          assert Config.reasoning_color(tmp_dir) == "gray"
        end
      after
        File.rm_rf!(tmp_dir)
      end
    end

    test "allows workspace config file override" do
      tmp_dir =
        Path.join(
          System.tmp_dir!(),
          "config_reasoning_color_test_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp_dir)

      try do
        assert :ok = Config.save_config(%{"reasoning_color" => "magenta"}, tmp_dir)
        assert Config.load_config(tmp_dir)["reasoning_color"] == "magenta"
        assert Config.reasoning_color(tmp_dir) == "magenta"
      after
        File.rm_rf!(tmp_dir)
      end
    end
  end

  describe "god_mode?/1" do
    # A production module must not carry a `MIX_ENV=test` default that
    # auto-approves every permission decision: a test that forgets to disable
    # it would pass silently, which is the worst failure mode for a permission
    # gate. `test/test_helper.exs` sets the application env explicitly instead.
    setup do
      prior = Application.get_env(:yoke, :god_mode)
      Application.delete_env(:yoke, :god_mode)

      on_exit(fn ->
        if prior == nil,
          do: Application.delete_env(:yoke, :god_mode),
          else: Application.put_env(:yoke, :god_mode, prior)
      end)

      :ok
    end

    test "defaults to false with no application env and no config file" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "god_mode_default_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)

      try do
        refute Config.god_mode?(tmp_dir)
      after
        File.rm_rf!(tmp_dir)
      end
    end

    test "honours an explicit application env value" do
      Application.put_env(:yoke, :god_mode, true)
      assert Config.god_mode?()

      Application.put_env(:yoke, :god_mode, false)
      refute Config.god_mode?()
    end

    test "honours a workspace config file" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "god_mode_config_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)

      try do
        assert :ok = Config.save_config(%{"god_mode" => true}, tmp_dir)
        assert Config.god_mode?(tmp_dir)
      after
        File.rm_rf!(tmp_dir)
      end
    end
  end
end
