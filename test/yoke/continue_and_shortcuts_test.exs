defmodule Yoke.ContinueAndShortcutsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Yoke.Brain.Session
  alias Yoke.Brain.SessionStore
  alias Yoke.Brain.SessionSupervisor
  alias Yoke.CLI.Help
  alias Yoke.CLI.LineEditor
  alias Yoke.CLI.Repl

  describe "Session.continuation_state/2" do
    test "returns :empty when there are no non-system messages" do
      assert :empty = Session.continuation_state([])
      assert :empty = Session.continuation_state([%{"role" => "system", "content" => "sys"}])
    end

    test "returns :unfinished for trailing user message" do
      messages = [
        %{"role" => "system", "content" => "sys"},
        %{"role" => "user", "content" => "Please refactor foo"}
      ]

      assert :unfinished = Session.continuation_state(messages)
    end

    test "returns :unfinished for trailing tool result message" do
      messages = [
        %{"role" => "system", "content" => "sys"},
        %{"role" => "user", "content" => "Check tests"},
        %{
          "role" => "assistant",
          "content" => "",
          "tool_calls" => [
            %{"id" => "tc_1", "function" => %{"name" => "bash", "arguments" => "{}"}}
          ]
        },
        %{"role" => "tool", "tool_call_id" => "tc_1", "content" => "ok"}
      ]

      assert :unfinished = Session.continuation_state(messages)
    end

    test "returns :unfinished for unanswered assistant tool_calls" do
      messages = [
        %{"role" => "system", "content" => "sys"},
        %{"role" => "user", "content" => "Run check"},
        %{
          "role" => "assistant",
          "content" => "",
          "tool_calls" => [
            %{"id" => "tc_1", "function" => %{"name" => "bash", "arguments" => "{}"}}
          ]
        }
      ]

      assert :unfinished = Session.continuation_state(messages)
    end

    test "returns :unfinished when the last message is a [HARNESS ERROR] notice" do
      messages = [
        %{"role" => "system", "content" => "sys"},
        %{"role" => "user", "content" => "Do work"},
        %{"role" => "assistant", "content" => "Starting"},
        %{"role" => "system", "content" => "[HARNESS ERROR]\nAgent turn crashed unexpectedly"}
      ]

      assert :unfinished = Session.continuation_state(messages)
    end

    test "returns :pending_background when assistant replied but background results are pending" do
      messages = [
        %{"role" => "system", "content" => "sys"},
        %{"role" => "user", "content" => "Start async job"},
        %{"role" => "assistant", "content" => "Started."}
      ]

      assert :pending_background = Session.continuation_state(messages, true)
    end

    test "returns :finished when conversation ended with a plain assistant reply" do
      messages = [
        %{"role" => "system", "content" => "sys"},
        %{"role" => "user", "content" => "Hello"},
        %{"role" => "assistant", "content" => "Hi there!"}
      ]

      assert :finished = Session.continuation_state(messages, false)
    end
  end

  describe "Session.continue_turn/2 and REPL /continue" do
    @describetag :app
    @describetag tmp_dir: true

    test "returns error on an empty session", %{tmp_dir: tmp_dir} do
      session_id = "continue_empty_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        SessionSupervisor.start_session(
          session_id: session_id,
          model: "deepseek-chat",
          cwd: tmp_dir
        )

      on_exit(fn -> SessionSupervisor.stop_session(pid) end)

      assert {:error, "No conversation history to continue."} = Session.continue_turn(pid)
    end

    test "returns :noop on a finished session unless --force or guidance is provided", %{
      tmp_dir: tmp_dir
    } do
      session_id = "continue_finished_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        SessionSupervisor.start_session(
          session_id: session_id,
          model: "deepseek-chat",
          cwd: tmp_dir
        )

      on_exit(fn -> SessionSupervisor.stop_session(pid) end)

      assert {:ok, _resp} = Session.send_user_message(pid, "Hello world")
      assert {:noop, msg} = Session.continue_turn(pid)
      assert msg =~ "nothing to continue"

      # REPL /continue reports the noop cleanly without crashing
      output =
        capture_io(fn ->
          assert :continue = Repl.handle_input("/continue", pid, session_id)
        end)

      assert output =~ "nothing to continue"

      # --force continues even after a finished assistant response
      assert {:ok, %{content: content}} = Session.continue_turn(pid, force: true)
      assert is_binary(content)
    end

    test "resumes an unfinished persisted session ending in a user message", %{tmp_dir: tmp_dir} do
      session_id = "continue_unfinished_#{System.unique_integer([:positive])}"

      SessionStore.save_session(
        %{
          session_id: session_id,
          model: "deepseek-chat",
          messages: [
            %{"role" => "system", "content" => "You are a test assistant."},
            %{"role" => "user", "content" => "Finish my interrupted task"}
          ]
        },
        tmp_dir
      )

      {:ok, pid} =
        SessionSupervisor.start_session(
          session_id: session_id,
          model: "deepseek-chat",
          cwd: tmp_dir
        )

      on_exit(fn -> SessionSupervisor.stop_session(pid) end)

      assert {:ok, %{content: content}} = Session.continue_turn(pid)
      assert is_binary(content)

      {:ok, messages} = Session.get_messages(pid)
      assert %{"role" => "assistant"} = List.last(messages)
    end

    test "resumes a session after a recorded [HARNESS ERROR]", %{tmp_dir: tmp_dir} do
      session_id = "continue_error_#{System.unique_integer([:positive])}"

      {:ok, pid} =
        SessionSupervisor.start_session(
          session_id: session_id,
          model: "deepseek-chat",
          cwd: tmp_dir
        )

      on_exit(fn -> SessionSupervisor.stop_session(pid) end)

      assert {:ok, _} = Session.send_user_message(pid, "Start work")
      assert :ok = Session.record_error(pid, "Unexpected crash")

      assert {:ok, %{content: content}} = Session.continue_turn(pid)
      assert is_binary(content)
    end
  end

  describe "LineEditor keyboard shortcuts and /continue documentation" do
    test "Ctrl+N maps to /continue and Ctrl+X maps to /compact" do
      assert :ctrl_n = LineEditor.decode_key("\x0e")
      assert :ctrl_x = LineEditor.decode_key("\x18")
      assert "/continue" = LineEditor.shortcut_command(:ctrl_n)
      assert "/compact" = LineEditor.shortcut_command(:ctrl_x)
      assert nil == LineEditor.shortcut_command(:ctrl_a)
    end

    test "tab completion includes /continue" do
      chars = String.graphemes("/contin")
      state = %{LineEditor.new_state("> ") | buffer: chars, cursor: length(chars)}
      assert {:ok, completed} = LineEditor.tab_complete_state(state)
      assert Enum.join(completed.buffer) == "/continue"
    end

    test "help documents /continue and keyboard shortcuts" do
      assert Help.text("continue") =~ "/continue"
      assert Help.text("continue") =~ "Ctrl+N"
      assert Help.text("compact") =~ "Ctrl+X"
      assert Help.text() =~ "/continue"
      assert Help.text() =~ "Ctrl+N"
      assert Help.text() =~ "Ctrl+X"
    end
  end
end
