defmodule Yoke.Practices.ValidatorTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Yoke.Brain.Session
  alias Yoke.Practices
  alias Yoke.Practices.Validator
  alias Yoke.Test.ReviewFixture, as: Fixture

  describe "Practices.build_preamble/2 always includes defaults" do
    test "emits default practices even when no global or local .lmml files exist", %{
      tmp_dir: tmp_dir
    } do
      workspace = Path.join(tmp_dir, "fresh_rust_app")
      empty_global = Path.join(tmp_dir, "empty_global")
      File.mkdir_p!(workspace)
      File.mkdir_p!(empty_global)
      File.write!(Path.join(workspace, "Cargo.toml"), "[package]\nname = \"demo\"\n")

      preamble = Practices.build_preamble(workspace, global_dir: empty_global)
      assert preamble =~ "=== Language Good Practices ==="
      assert preamble =~ "Good Practices for Rust"
      assert preamble =~ "thiserror"
      assert preamble =~ "cargo clippy"
    end
  end

  describe "Validator.validate_response/3" do
    test "returns :ok for prose without code blocks and for compliant code" do
      assert :ok ==
               Validator.validate_response("Everything looks good.", ".", languages: ["elixir"])

      clean_elixir = """
      Here is the safe lookup:

      ```elixir
      def lookup(map, key) when is_binary(key) do
        Map.get(map, key)
      end
      ```
      """

      assert :ok == Validator.validate_response(clean_elixir, ".", languages: ["elixir"])
    end

    test "flags high-precision practice violations across languages" do
      cases = [
        {"elixir", "String.to_atom(user_input)", "no_dynamic_to_atom"},
        {"python", "try:\n    run()\nexcept:\n    pass", "no_bare_except"},
        {"python", "def add(x, acc=[]):\n    acc.append(x)", "no_mutable_default"},
        {"rust", "let val = parse().unwrap();", "no_unwrap_in_code"},
        {"typescript", "function run(x: any) { return x; }", "no_explicit_any"},
        {"javascript", "var count = 0;", "no_var"},
        {"c", "strcpy(dst, src);", "no_unsafe_c_string_fn"},
        {"java", "import java.util.*;", "no_wildcard_import"},
        {"kotlin", "GlobalScope.launch { work() }", "no_global_scope"},
        {"ruby", "begin\n  work\nrescue Exception => e\nend", "no_rescue_exception"},
        {"php", "<?php\nfunction foo() {}", "require_strict_types"},
        {"csharp", "public async void Save() {}", "no_async_void"},
        {"swift", "let x = try! load()", "no_try_bang"},
        {"zig", "const x = parse() catch unreachable;", "no_catch_unreachable"}
      ]

      for {lang, snippet, expected_rule} <- cases do
        response = "```#{lang}\n#{snippet}\n```"

        assert {:violations, violations} =
                 Validator.validate_response(response, ".", languages: [lang]),
               "expected violation #{expected_rule} for #{lang}"

        assert Enum.any?(violations, &(&1.rule == expected_rule)),
               "expected rule #{expected_rule} in #{inspect(violations)}"
      end
    end

    test "format_repair_notice/2 cites both violations and active language practices", %{
      tmp_dir: tmp_dir
    } do
      violations = [
        %{language: "elixir", rule: "no_dynamic_to_atom", message: "Avoid String.to_atom/1."}
      ]

      notice = Validator.format_repair_notice(violations, tmp_dir)
      assert notice =~ "SYSTEM NOTICE"
      assert notice =~ "[elixir: no_dynamic_to_atom]"
      assert notice =~ "Good Practices for Elixir"
    end
  end

  describe "Brain.Session end-to-end final response practice check" do
    setup do
      {:ok, _} = Application.ensure_all_started(:req)

      for {name, keys} <- [
            {Yoke.Registry, :unique},
            {Yoke.PubSubRegistry, :duplicate},
            {Yoke.TaskEngine.TaskRegistry, :duplicate},
            {Yoke.TaskEngine.LockRegistry, :unique},
            {Yoke.PackageRegistry, :duplicate}
          ] do
        unless Process.whereis(name),
          do: start_supervised!({Registry, keys: keys, name: name}, id: name)
      end

      unless Process.whereis(Yoke.TaskEngine.TaskSupervisor),
        do: start_supervised!({Task.Supervisor, name: Yoke.TaskEngine.TaskSupervisor})

      unless Process.whereis(Yoke.Plugin.Loader), do: start_supervised!(Yoke.Plugin.Loader)
      :ok
    end

    test "nudges model once when response violates language practices and returns revised answer",
         %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "mix.exs"), "defmodule Demo.MixProject do end\n")

      responses = [
        Fixture.choice("```elixir\ndef parse(k), do: String.to_atom(k)\n```"),
        Fixture.choice("```elixir\ndef parse(k), do: String.to_existing_atom(k)\n```")
      ]

      {listen, server, endpoint} = Fixture.provider(self(), responses)

      on_exit(fn ->
        :gen_tcp.close(listen)
        if Process.alive?(server), do: Process.exit(server, :kill)
      end)

      pid =
        start_supervised!(
          {Session,
           [
             session_id: "practices-check-#{System.unique_integer([:positive])}",
             cwd: tmp_dir,
             api_key: "",
             model: "practices-test",
             endpoint: endpoint,
             permission_mode: :auto_approve,
             plan_gate_enabled: false,
             practices_validation_enabled: true,
             explicit_questions_enabled: false,
             narrate_continuation_enabled: false
           ]}
        )

      assert {:ok, %{content: final_content}} = Session.send_user_message(pid, "Write parse/1")
      assert final_content =~ "String.to_existing_atom"

      assert_receive {:review_request, req1}
      assert_receive {:review_request, req2}
      refute_receive {:review_request, _extra}, 100

      first_text = Enum.map_join(req1["messages"], "\n", &(&1["content"] || ""))
      assert first_text =~ "Good Practices for Elixir"

      second_text = Enum.map_join(req2["messages"], "\n", &(&1["content"] || ""))
      assert second_text =~ "no_dynamic_to_atom"
    end
  end
end
