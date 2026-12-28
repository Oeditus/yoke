defmodule Yoke.BrainSessionTest do
  use ExUnit.Case, async: false
  # Starts session actors under `Yoke.Brain.SessionSupervisor`, which only
  # exists once the application tree is up. See `test/test_helper.exs`.
  @moduletag :app
  @moduletag tmp_dir: true

  alias Yoke.Brain.Session
  alias Yoke.Brain.SessionSupervisor
  alias Yoke.Plugin.Loader, as: PluginLoader

  setup context do
    session_id = "test_session_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      SessionSupervisor.start_session(
        session_id: session_id,
        model: "deepseek-chat",
        cwd: context.tmp_dir
      )

    on_exit(fn ->
      Session.cancel_current_turn(pid)
      SessionSupervisor.stop_session(pid)
    end)

    %{session_id: session_id, pid: pid}
  end

  test "session actor initializes with default state", %{pid: pid, session_id: session_id} do
    info = Session.get_info(pid)
    assert info.session_id == session_id
    assert info.model == "deepseek-chat"
    assert info.hands_mode == :local
    assert info.tools_count > 0
  end

  test "model selection switching", %{pid: pid} do
    assert {:ok, "deepseek-reasoner"} = Session.set_model(pid, "deepseek-reasoner")
    info = Session.get_info(pid)
    assert info.model == "deepseek-reasoner"
  end

  test "session actor initializes with DEEPSEEK_MODEL when model opt omitted" do
    orig = System.get_env("DEEPSEEK_MODEL")
    System.put_env("DEEPSEEK_MODEL", "deepseek-v4-flash")

    try do
      sess_id = "test_env_sess_#{System.unique_integer([:positive])}"
      {:ok, sess_pid} = SessionSupervisor.start_session(session_id: sess_id)
      info = Session.get_info(sess_pid)
      assert info.model == "deepseek-v4-flash"
    after
      if orig,
        do: System.put_env("DEEPSEEK_MODEL", orig),
        else: System.delete_env("DEEPSEEK_MODEL")
    end
  end

  test "temporal state checkpoints and undo", %{pid: pid} do
    # Create manual checkpoint
    {:ok, cp1} = Session.checkpoint(pid, "Checkpoint 1")
    assert cp1.label == "Checkpoint 1"

    # Send a message to mutate history
    {:ok, _response} = Session.send_user_message(pid, "Hello world")
    info_after = Session.get_info(pid)
    assert info_after.message_count > 1

    # Rollback via undo
    assert {:ok, msg} = Session.undo(pid)
    assert msg =~ "Pre-turn #1"
  end

  test "hot code reloading updates tools live without dropping state", %{pid: pid} do
    initial_info = Session.get_info(pid)

    # Trigger hot-code reload broadcast
    {:ok, _tools} = PluginLoader.reload_all()

    # Verify session received broadcast and preserved its state/pid
    info_after = Session.get_info(pid)
    assert info_after.pid == initial_info.pid
    assert info_after.session_id == initial_info.session_id
  end

  test "configures hands execution mode", %{pid: pid} do
    assert {:ok, %{mode: :remote}} = Session.set_hands_mode(pid, :remote, "hands@127.0.0.1")
    info = Session.get_info(pid)
    assert info.hands_mode == :remote
    assert info.hands_target == "hands@127.0.0.1"
  end

  test "spawns subagent actor asynchronously and waits for cleanup", %{pid: pid} do
    # Force the child session into offline mode, regardless of local credentials.
    env_keys = ~w(DEEPSEEK_API_KEY DEEPSEEK_ENDPOINT)
    original_env = Map.new(env_keys, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(original_env, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    System.put_env("DEEPSEEK_API_KEY", "")
    System.put_env("DEEPSEEK_ENDPOINT", "https://api.deepseek.com/chat/completions")
    # Children now inherit the parent's resolved credentials, not ambient env.
    :sys.replace_state(pid, &%{&1 | api_key: ""})
    stats = Session.get_token_stats(pid)
    assert is_integer(stats.total_tokens)
    # Observe the real worker and completion message without changing the public API.
    :erlang.trace(pid, true, [:procs, :receive])
    assert {:ok, result} = Session.spawn_subagent(pid, "Research quantum computing", async: true)
    assert_receive {:trace, ^pid, :spawn, worker_pid, _mfa}, 1_000

    on_exit(fn ->
      ref = Process.monitor(worker_pid)
      Process.exit(worker_pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^worker_pid, _reason}, 1_000

      # Drain any start_child request issued before the worker was stopped.
      DynamicSupervisor.which_children(SessionSupervisor)

      case Regex.run(~r/Subagent '(sub_\d+)'/, result) do
        [_, sub_id] ->
          for {sub_pid, _} <- Registry.lookup(Yoke.Registry, "session_" <> sub_id) do
            Session.cancel_current_turn(sub_pid)
            SessionSupervisor.stop_session(sub_pid)
          end

        _ ->
          :ok
      end
    end)

    worker_ref = Process.monitor(worker_pid)
    assert [_, sub_id] = Regex.run(~r/Subagent '(sub_\d+)' spawned asynchronously\./, result)

    assert_receive {:trace, ^pid, :receive,
                    {:subagent_completed, ^sub_id, {:ok, %{content: content}}}},
                   5_000

    assert is_binary(content)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker_pid, reason}, 5_000
    assert reason in [:normal, :noproc]

    # The worker's `:DOWN` fires before `DynamicSupervisor` has finished
    # terminating the child session it started, so the registry entry can
    # still be present for a few milliseconds. Poll briefly rather than
    # asserting immediately -- an unconditional assert here is a race that
    # only shows up under full-suite load.
    assert eventually(fn -> Registry.lookup(Yoke.Registry, "session_" <> sub_id) == [] end),
           "subagent session #{sub_id} was still registered after the worker exited"

    refute Enum.any?(Yoke.TaskEngine.PackageTracker.list(), &(&1.id == sub_id))
    assert Session.pending_background_notice?(pid)
  end

  # Polls `fun` until it returns true or ~2s elapse.
  defp eventually(fun, attempts \\ 100) do
    cond do
      fun.() -> true
      attempts <= 0 -> false
      true -> Process.sleep(20) && eventually(fun, attempts - 1)
    end
  end

  test "compresses context via session actor", %{pid: pid} do
    assert {:ok, summary} = Session.compact_context(pid)
    assert is_binary(summary)
  end

  test "resets session state clearing messages, tokens, and checkpoints", %{pid: pid} do
    {:ok, _} = Session.checkpoint(pid, "Checkpoint to clear")
    {:ok, _} = Session.send_user_message(pid, "Test prompt")
    info_before = Session.get_info(pid)
    assert info_before.message_count > 1

    assert :ok = Session.reset(pid)
    info_after = Session.get_info(pid)
    assert info_after.message_count == 1
    assert info_after.snapshot_count == 0
  end

  test "retrieves latest assistant response", %{pid: pid} do
    assert match?({:ok, _}, Session.send_user_message(pid, "Hello agent"))
    assert {:ok, response} = Session.get_latest_response(pid)
    assert is_binary(response)
  end

  test "image attachment builds structured content array for vision model" do
    # Minimal valid 1x1 transparent PNG (base64-encoded)
    png =
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
      )

    img_path = Path.join(System.tmp_dir!(), "sess_img_#{System.unique_integer([:positive])}.png")
    File.write!(img_path, png)

    # Run the vision model in offline/mock mode (no API key) so the test is
    # deterministic and never hits the network. The multimodal `content` array
    # flows through ContextExpander -> Session -> DeepSeekAPI, which extracts
    # the text part for the mock reply.
    sess_id = "vision_test_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      SessionSupervisor.start_session(
        session_id: sess_id,
        model: "deepseek-v4-flash-vision-exp",
        api_key: ""
      )

    assert {:ok, %{content: resp}} = Session.send_user_message(pid, "Describe @#{img_path}")
    assert is_binary(resp)

    File.rm(img_path)
  end

  test "toggles sandbox bounds, retrieves stats dashboard, turn tokens, and exports session", %{
    pid: pid
  } do
    assert {:ok, true} = Session.set_sandbox_mode(pid, true)
    stats = Session.get_stats(pid)
    assert stats.sandbox_workspace == true
    assert is_map(stats)

    turns = Session.get_turn_tokens(pid)
    assert is_list(turns)

    assert {:ok, md_path} = Session.export_session(pid, :markdown)
    assert File.exists?(md_path)
    assert String.ends_with?(md_path, ".md")

    assert {:ok, json_path} = Session.export_session(pid, :json)
    assert File.exists?(json_path)
    assert String.ends_with?(json_path, ".json")

    File.rm(md_path)
    File.rm(json_path)
  end

  test "sanitizes message sequence to enforce tool_calls followed by tool responses" do
    invalid_messages = [
      %{"role" => "user", "content" => "Run tools"},
      %{
        "role" => "assistant",
        "content" => "",
        "tool_calls" => [%{"id" => "call_123", "function" => %{"name" => "bash"}}]
      },
      %{"role" => "user", "content" => "SYSTEM NOTICE: Duplicate tool call"}
    ]

    sanitized = Session.sanitize_messages(invalid_messages)
    assert length(sanitized) == 4

    [user1, assistant, tool, user2] = sanitized
    assert user1["role"] == "user"
    assert assistant["role"] == "assistant"
    assert tool["role"] == "tool"
    assert tool["tool_call_id"] == "call_123"
    assert user2["role"] == "user"
  end

  test "defaults max_tool_depth to 1000 and honors an explicit override", %{pid: pid} do
    stats = Session.get_stats(pid)
    assert stats.max_tool_depth == 1000

    sess_id = "depth_override_test_#{System.unique_integer([:positive])}"

    {:ok, override_pid} =
      SessionSupervisor.start_session(
        session_id: sess_id,
        model: "deepseek-chat",
        max_tool_depth: 7
      )

    assert Session.get_stats(override_pid).max_tool_depth == 7
  end

  test "initializes with loop_detection_enabled and max_cycle_period", %{pid: pid} do
    info = Session.get_info(pid)
    assert info.loop_detection_enabled == true
    assert info.max_cycle_period == 4

    stats = Session.get_stats(pid)
    assert stats.loop_detection_enabled == true
    assert stats.max_cycle_period == 4
  end

  test "estimated cost honors configurable per-million-token prices" do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "session_price_test_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)

    # Override pricing in the session's workspace config: prompt $1.00/1M,
    # completion $2.00/1M (well above the 0.14/0.28 defaults, so the test
    # clearly distinguishes the configured values from the fallbacks).
    Yoke.Config.save_config(
      %{
        "price_per_million_prompt_tokens" => 1.0,
        "price_per_million_completion_tokens" => 2.0
      },
      tmp_dir
    )

    sess_id = "price_override_test_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      SessionSupervisor.start_session(session_id: sess_id, model: "deepseek-chat", cwd: tmp_dir)

    assert {:ok, _} = Session.send_user_message(pid, "Hello")

    token_stats = Session.get_token_stats(pid)

    expected =
      (token_stats.tracked_prompt_tokens + 2 * token_stats.tracked_completion_tokens) / 1_000_000

    assert_in_delta token_stats.estimated_cost_usd, expected, 0.000001

    stats = Session.get_stats(pid)
    assert_in_delta stats.estimated_cost_usd, expected, 0.000001

    File.rm_rf!(tmp_dir)
  end

  test "estimated cost falls back to default rate (100M tokens per 1 USD) when pricing is unset" do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "session_price_default_test_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)

    sess_id = "price_default_test_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      SessionSupervisor.start_session(session_id: sess_id, model: "deepseek-chat", cwd: tmp_dir)

    assert {:ok, _} = Session.send_user_message(pid, "Hello")

    token_stats = Session.get_token_stats(pid)

    expected =
      (0.01 * token_stats.tracked_prompt_tokens + 0.01 * token_stats.tracked_completion_tokens) /
        1_000_000

    assert_in_delta token_stats.estimated_cost_usd, expected, 0.000001

    File.rm_rf!(tmp_dir)
  end

  test "cancel_current_turn/1 aborts an in-flight turn and replies to its original caller", %{
    pid: pid
  } do
    test_pid = self()

    # Fabricate an in-flight turn deterministically instead of racing a real
    # (near-instant, mocked) `send_user_message/2` call: a long-sleeping Task
    # standing in for a slow LLM round-trip / tool execution, plus a `from`
    # tag built exactly like `GenServer.call/3` builds one internally
    # (`GenServer.reply/2`'s only real contract is `send(pid, {tag, reply})`),
    # so `assert_receive` below can observe the same reply a real blocked
    # caller would receive.
    #
    # The Task must be created *from inside the session process* (hence
    # doing it inside this `:sys.replace_state/2` callback, which OTP runs
    # in the target process's own context) -- `Task.shutdown/2` requires the
    # calling process to be the task's original owner, exactly like
    # `start_agent_turn/2` and `cancel_current_turn/1`'s own handler always
    # run on the very same session process in production.
    :sys.replace_state(pid, fn state ->
      fake_task =
        Task.Supervisor.async_nolink(Yoke.TaskEngine.TaskSupervisor, fn ->
          Process.sleep(:infinity)
        end)

      tag = make_ref()
      send(test_pid, {:fake_turn, fake_task, tag})
      %{state | active_turn: %{task: fake_task, from: {test_pid, tag}}}
    end)

    assert_receive {:fake_turn, fake_task, tag}, 1_000

    assert :ok = Session.cancel_current_turn(pid)
    assert_receive {^tag, {:error, "Turn cancelled by user (Ctrl+Q)."}}, 1_000

    refute Process.alive?(fake_task.pid)

    # The session actor itself survives the cancellation and is immediately
    # usable again, back in its idle state.
    info = Session.get_info(pid)
    assert info.status == :idle
    assert info.pid == pid
  end

  test "cancel_current_turn/1 returns an error when no turn is in flight", %{pid: pid} do
    assert {:error, _reason} = Session.cancel_current_turn(pid)
  end

  describe "concurrent-turn guards" do
    # Both `apply_review_fixes/3` and `generate_code_review/3` start a turn.
    # `send_user_message/2` already refuses to start a second one; these two
    # must refuse too, otherwise the first turn's `%Task{}` reference in
    # `active_turn` is overwritten, its `handle_info({ref, result}, ...)`
    # clause stops matching, and its caller blocks forever on a
    # `GenServer.call(..., :infinity)` that is never answered.
    #
    # The guard is checked before any checkout verification, so the only
    # precondition is `active_turn != nil`. This mirrors the pattern used by
    # the `cancel_current_turn/1` test above: fabricate the in-flight turn
    # inside `:sys.replace_state/2` (so the `%Task{}` belongs to the session
    # process, exactly as in production) and cancel it explicitly before
    # teardown.
    setup %{pid: pid} do
      test_pid = self()

      :sys.replace_state(pid, fn state ->
        fake_task =
          Task.Supervisor.async_nolink(Yoke.TaskEngine.TaskSupervisor, fn ->
            Process.sleep(:infinity)
          end)

        tag = make_ref()
        send(test_pid, {:guarded_turn, fake_task, tag})
        %{state | active_turn: %{task: fake_task, from: {test_pid, tag}}}
      end)

      assert_receive {:guarded_turn, fake_task, _tag}, 1_000

      # Cancel the fabricated turn before teardown, exactly as the
      # `cancel_current_turn/1` test above does, so no stray task outlives
      # this test.
      on_exit(fn -> Session.cancel_current_turn(pid) end)

      %{fake_task: fake_task}
    end

    test "apply_review_fixes/3 refuses to start a turn while one is running", %{pid: pid} do
      context = %{cwd: "/nonexistent", head_sha: "deadbeef"}

      assert {:error, message} = Session.apply_review_fixes(pid, context, "fix it")
      assert message =~ "A turn is already running"
    end

    test "generate_code_review/3 refuses to start a review while a turn is running", %{
      pid: pid
    } do
      assert {:error, message} = Session.generate_code_review(pid, "main", "HEAD")
      assert message =~ "A turn is already running"
    end

    test "a refused second turn leaves the first turn's task reference intact", %{pid: pid} do
      %{active_turn: %{task: task_before}} = :sys.get_state(pid)

      context = %{cwd: "/nonexistent", head_sha: "deadbeef"}
      assert {:error, _} = Session.apply_review_fixes(pid, context, "fix it")
      assert {:error, _} = Session.generate_code_review(pid, "main", "HEAD")

      assert %{active_turn: %{task: ^task_before}} = :sys.get_state(pid)
    end
  end

  test "whitelists all ragex tools automatically without asking for user confirmation" do
    # Verify that ragex tool names starting with mcp_ragex_, ragex_, or ragex are permitted
    state = %{
      cwd: File.cwd!(),
      sandbox_workspace: false,
      permission_mode: :ask_confirm,
      session_tool_permissions: %{}
    }

    assert {:allow, _} = Session.tool_permitted?("mcp_ragex_search_code", %{}, state)
    assert {:allow, _} = Session.tool_permitted?("mcp_ragex_ast_search", %{}, state)
    assert {:allow, _} = Session.tool_permitted?("ragex_symbol_location", %{}, state)
    assert {:allow, _} = Session.tool_permitted?("ragex", %{}, state)
  end

  test "allows all Cure-specific tools by default in ask_confirm mode while honoring explicit deny" do
    state = %{
      cwd: File.cwd!(),
      sandbox_workspace: false,
      permission_mode: :ask_confirm,
      session_tool_permissions: %{}
    }

    for tool <- ~w(
          cure_eval
          cure
          cure_check
          mcp_cure_parse_cure
          mcp_cure_type_check_cure
          mcp_cure_compile_cure
          mcp_cure_validate_syntax
          mcp_cure_get_proof_state
          mcp_cure_try_tactic
          mcp_cure_get_syntax_help
          mcp_cure_get_stdlib_docs
        ) do
      assert Session.cure_tool?(tool)
      assert {:allow, _} = Session.tool_permitted?(tool, %{}, state)
      refute Yoke.Brain.AgentLoop.non_standard_tool?(tool)
    end

    refute Session.cure_tool?("write_file")
    refute Session.cure_tool?("bash")

    denied_state = %{state | session_tool_permissions: %{"cure_eval" => "deny"}}
    assert {:deny, _, _} = Session.tool_permitted?("cure_eval", %{}, denied_state)
  end

  test "permits read-only tools by default in ask_confirm mode" do
    state = %{
      cwd: File.cwd!(),
      sandbox_workspace: false,
      permission_mode: :ask_confirm,
      session_tool_permissions: %{}
    }

    assert Session.read_only_tool?("read_file")
    assert Session.read_only_tool?("read_files")
    assert Session.read_only_tool?("glob_search")
    assert Session.read_only_tool?("grep_search")
    assert Session.read_only_tool?("list_dir")
    assert Session.read_only_tool?("job_status")
    refute Session.read_only_tool?("write_file")
    refute Session.read_only_tool?("replace_file")
    refute Session.read_only_tool?("bash")

    assert {:allow, _} = Session.tool_permitted?("read_file", %{}, state)
    assert {:allow, _} = Session.tool_permitted?("read_files", %{}, state)
    assert {:allow, _} = Session.tool_permitted?("glob_search", %{}, state)
    assert {:allow, _} = Session.tool_permitted?("grep_search", %{}, state)
    assert {:allow, _} = Session.tool_permitted?("list_dir", %{}, state)
    assert {:allow, _} = Session.tool_permitted?("job_status", %{}, state)
  end

  test "repairs malformed tool sequences and converts orphaned tool messages to user role" do
    orphaned_msg = %{"role" => "tool", "tool_call_id" => "call_99", "content" => "output"}

    repaired =
      Session.repair_tool_messages([%{"role" => "user", "content" => "hi"}, orphaned_msg])

    assert length(repaired) == 2
    [user1, converted] = repaired
    assert user1["role"] == "user"
    assert converted["role"] == "user"
    assert converted["content"] =~ "[Tool Output call_99]: output"

    # Aggressive recovery conversion
    ast_with_tools = %{
      "role" => "assistant",
      "content" => "thinking",
      "tool_calls" => [%{"id" => "c1"}]
    }

    tool_resp = %{"role" => "tool", "tool_call_id" => "c1", "content" => "res"}

    converted_all = Session.convert_all_tool_roles_to_user_messages([ast_with_tools, tool_resp])
    assert Enum.all?(converted_all, fn m -> m["role"] in ["user", "assistant"] end)
    refute Map.has_key?(Enum.at(converted_all, 0), "tool_calls")
  end

  test "records harness error into messages and persists to .lmml file", %{
    pid: pid,
    session_id: session_id,
    tmp_dir: tmp_dir
  } do
    err_text = "** (ArgumentError) argument error in test\n  io.erl:205"
    assert :ok = Session.record_error(pid, err_text)

    {:ok, messages} = Session.get_messages(pid)
    error_msg = List.last(messages)
    assert error_msg["role"] == "system"
    assert error_msg["content"] =~ "[HARNESS ERROR]"
    assert error_msg["content"] =~ err_text

    # Verify on-disk .lmml persistence
    lmml_path = Path.join([tmp_dir, ".yoke/sessions", "#{session_id}.lmml"])
    assert File.exists?(lmml_path)
    lmml_content = File.read!(lmml_path)
    assert lmml_content =~ "[HARNESS ERROR]"
    assert lmml_content =~ "ArgumentError"
  end

  test "pending_background_notice? tracks background job and subagent completions", %{pid: pid} do
    refute Session.pending_background_notice?(pid)

    stats = Session.get_stats(pid)
    refute stats.pending_followup?

    # Simulate background job completion
    send(pid, {:job_completed, "job_test_1", "mix test", {:exited, 0}, "All passed"})
    _ = :sys.get_state(pid)

    assert Session.pending_background_notice?(pid)
    stats_after = Session.get_stats(pid)
    assert stats_after.pending_followup?

    # Simulate subagent completion
    send(pid, {:subagent_completed, "sub_test_1", {:ok, %{content: "Task completed"}}})
    _ = :sys.get_state(pid)
    assert Session.pending_background_notice?(pid)
  end
end
