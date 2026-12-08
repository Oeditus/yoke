defmodule Yoke.CLI.BtwTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Yoke.CLI.Btw
  alias Yoke.CLI.Help
  alias Yoke.CLI.Output

  describe "build_ephemeral_messages/1" do
    test "prepends an isolated system prompt without any main conversation history" do
      turns = [%{"role" => "user", "content" => "What is a monad?"}]
      [system | rest] = Btw.build_ephemeral_messages(turns)

      assert system["role"] == "system"
      assert system["content"] =~ "/btw"
      assert rest == turns
    end
  end

  describe "plain (non-TTY) mode" do
    test "prints usage when invoked with no question" do
      output =
        capture_io(fn ->
          assert :ok == Btw.run(nil, nil, tty: false)
        end)

      assert output =~ "Usage: /btw <question>"
    end

    test "runs question in an isolated conversation and never mutates session" do
      parent = self()

      chat_fn = fn messages, tools, opts ->
        send(parent, {:chat_called, messages, tools, opts})
        {:ok, %{content: "42 is the answer."}}
      end

      output =
        capture_io(fn ->
          assert :ok ==
                   Btw.run(nil, "What is the answer?",
                     tty: false,
                     main_messages: [%{"role" => "user", "content" => "secret main context"}],
                     provider_opts: [model: "deepseek-chat", session_id: "main-session-1"],
                     chat_fn: chat_fn
                   )
        end)

      assert_received {:chat_called, messages, [], opts}
      # Main conversation content must NOT leak into the /btw request.
      refute Enum.any?(messages, fn m ->
               String.contains?(m["content"] || "", "secret main context")
             end)

      assert List.last(messages) == %{"role" => "user", "content" => "What is the answer?"}
      # Provider session_id must be isolated from the main session.
      assert is_binary(opts[:session_id])
      assert String.starts_with?(opts[:session_id], "btw-")
      refute opts[:session_id] == "main-session-1"

      assert output =~ "[btw] What is the answer?"
      assert output =~ "42 is the answer."
    end

    test "reports errors cleanly without raising" do
      output =
        capture_io(fn ->
          assert :ok ==
                   Btw.run(nil, "Will this fail?",
                     tty: false,
                     chat_fn: fn _, _, _ -> {:error, "network down"} end
                   )
        end)

      assert output =~ "BTW request failed: network down"
    end
  end

  describe "render_frame/1 two-column layout" do
    test "renders side-by-side main and btw columns on wide terminals" do
      state = %Btw{
        main_messages: [
          %{"role" => "user", "content" => "Refactor the parser"},
          %{"role" => "assistant", "content" => "Sure, looking at parser.ex."}
        ],
        btw_messages: [
          %{"role" => "user", "content" => "What port does Postgres use?"},
          %{"role" => "assistant", "content" => "Port 5432 by default."}
        ],
        model: "deepseek-chat",
        focus: :right,
        dimensions_fn: fn -> {120, 24} end
      }

      frame = state |> Btw.render_frame() |> Output.strip_ansi()
      lines = String.split(frame, "\r\n")

      # Header + body + footer = 24 rows
      assert length(lines) == 24
      assert hd(lines) =~ "/btw"
      assert hd(lines) =~ "deepseek-chat"

      # Both panes appear on the same top border line (side-by-side)
      pane_header = Enum.at(lines, 1)
      assert pane_header =~ "Main Conversation (read-only)"
      assert pane_header =~ "BTW · Side Question"

      assert frame =~ "Refactor the parser"
      assert frame =~ "Port 5432 by default."
      assert List.last(lines) =~ "Esc/q"
    end

    test "stacks panes vertically on narrow terminals" do
      state = %Btw{
        main_messages: [%{"role" => "user", "content" => "Main msg"}],
        btw_messages: [%{"role" => "user", "content" => "Side msg"}],
        model: "test-model",
        dimensions_fn: fn -> {60, 20} end
      }

      frame = state |> Btw.render_frame() |> Output.strip_ansi()
      lines = String.split(frame, "\r\n")

      # On narrow screens, Main Conversation and BTW headers are on different rows
      main_row = Enum.find_index(lines, &String.contains?(&1, "Main Conversation"))
      btw_row = Enum.find_index(lines, &String.contains?(&1, "BTW · Side Question"))
      assert is_integer(main_row)
      assert is_integer(btw_row)
      assert main_row < btw_row
    end
  end

  describe "interactive TUI loop & keybindings" do
    test "receives async answer, allows follow-up, and closes cleanly on Esc" do
      parent = self()
      {:ok, key_agent} = Agent.start_link(fn -> [:timeout, :timeout, :escape] end)
      {:ok, frame_agent} = Agent.start_link(fn -> [] end)

      chat_fn = fn messages, _tools, _opts ->
        send(parent, {:btw_query, messages})
        {:ok, %{content: "Isolated side answer"}}
      end

      read_key = fn _timeout ->
        Agent.get_and_update(key_agent, fn
          [k | rest] -> {k, rest}
          [] -> {:escape, []}
        end)
      end

      write_fn = fn data ->
        Agent.update(frame_agent, fn acc -> [IO.iodata_to_binary(data) | acc] end)
      end

      assert :ok ==
               Btw.run(nil, "Quick question",
                 tty: true,
                 manage_terminal: false,
                 dimensions: {110, 22},
                 main_messages: [%{"role" => "user", "content" => "Main thread"}],
                 provider_opts: [model: "test-model"],
                 chat_fn: chat_fn,
                 read_key: read_key,
                 write_fn: write_fn
               )

      assert_received {:btw_query, messages}
      assert List.last(messages) == %{"role" => "user", "content" => "Quick question"}

      frames = Agent.get(frame_agent, &Enum.reverse/1)
      joined = frames |> Enum.join("\n") |> Output.strip_ansi()
      assert joined =~ "Main thread"
      assert joined =~ "Quick question"
      assert joined =~ "Isolated side answer"
    end

    test "apply_key supports closing, focus switching, scrolling, and follow-up input" do
      state = %Btw{
        main_messages: [%{"role" => "user", "content" => "Hello"}],
        btw_messages: [%{"role" => "user", "content" => "Side Q"}],
        focus: :right,
        dimensions_fn: fn -> {100, 20} end
      }

      assert :close == Btw.apply_key(state, :escape)
      assert :close == Btw.apply_key(state, {:char, ?q})
      assert :close == Btw.apply_key(state, :ctrl_w)

      {:continue, left_focused} = Btw.apply_key(state, :tab)
      assert left_focused.focus == :left

      {:continue, right_focused} = Btw.apply_key(left_focused, :tab)
      assert right_focused.focus == :right

      {:continue, typing} = Btw.apply_key(state, :enter)
      assert typing.input_mode? == true

      {:continue, typed} = Btw.apply_key(typing, {:char, ?h})
      {:continue, typed} = Btw.apply_key(typed, {:char, ?i})
      assert typed.input_buffer == "hi"

      {:continue, backspaced} = Btw.apply_key(typed, :backspace)
      assert backspaced.input_buffer == "h"

      {:continue, cancelled} = Btw.apply_key(backspaced, :escape)
      assert cancelled.input_mode? == false
      assert cancelled.input_buffer == ""
    end

    test "cancels in-flight worker cleanly when closed while loading" do
      parent = self()

      chat_fn = fn _messages, _tools, _opts ->
        send(parent, {:worker_started, self()})
        Process.sleep(60_000)
        {:ok, %{content: "too late"}}
      end

      read_key = fn _timeout ->
        receive do
          {:worker_started, pid} ->
            send(parent, {:captured_worker, pid})
            :escape
        after
          500 -> :escape
        end
      end

      assert :ok ==
               Btw.run(nil, "Slow question",
                 tty: true,
                 manage_terminal: false,
                 dimensions: {100, 20},
                 chat_fn: chat_fn,
                 read_key: read_key,
                 write_fn: fn _ -> :ok end
               )

      assert_received {:captured_worker, worker_pid}
      # Give the BEAM a moment to process the :kill exit signal
      Process.sleep(20)
      refute Process.alive?(worker_pid)
    end
  end

  describe "help integration" do
    test "/help btw documents the command" do
      text = Help.text("btw")
      assert text =~ "/btw"
      assert text =~ "ephemeral"
    end
  end
end
