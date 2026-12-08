defmodule Yoke.CLI.Btw do
  @moduledoc """
  Ephemeral `/btw` side-conversation overlay.

  Lets the user ask an unrelated question without polluting the active
  conversation history, session store, or token context. In an interactive
  terminal, it opens a temporary full-screen alternate-buffer two-column layout:

    * **Left column** — read-only view of the active main conversation.
    * **Right column** — isolated `/btw` side conversation (with optional
      follow-ups), animated progress while waiting, and one-key dismissal
      (`Esc` or `q`) back to the untouched main REPL.

  In non-TTY / plain mode (CI, piped output, tests without forced TTY), `/btw`
  runs the isolated request synchronously and prints the answer without
  mutating the main session.
  """

  alias Yoke.Brain.Session
  alias Yoke.CLI.Formatter
  alias Yoke.CLI.LineEditor
  alias Yoke.CLI.Output
  alias Yoke.CLI.TerminalOwner
  alias Yoke.Client.DeepSeekAPI

  @spinner_frames ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
  @min_split_width 72

  @btw_system_prompt """
  You are answering a quick, standalone side question (`/btw`) in a separate ephemeral conversation.
  Be concise, direct, and helpful. Do not reference or assume tools; answer directly in clean Markdown.
  """

  defstruct main_messages: [],
            btw_messages: [],
            provider_opts: [],
            model: "default",
            focus: :right,
            left_scroll: :bottom,
            right_scroll: :bottom,
            input_mode?: false,
            input_buffer: "",
            loading?: false,
            worker_pid: nil,
            worker_ref: nil,
            started_at: nil,
            spinner_idx: 0,
            error: nil,
            notice: nil,
            chat_fn: nil,
            dimensions_fn: nil,
            write_fn: nil

  @doc """
  Launches `/btw` for the given `session_pid` and optional `question`.

  Options (primarily for testing/embedding):
    * `:tty` - boolean override for TTY detection
    * `:chat_fn` - `fn(messages, tools, opts) -> {:ok, map()} | {:error, term()}`
    * `:read_key` - `fn(timeout_ms) -> key`
    * `:dimensions` - `fn() -> {cols, rows}` or `{cols, rows}`
    * `:write_fn` - `fn(iodata) -> any()`
    * `:main_messages` - explicit list of main-conversation messages (skips `Session.get_messages/1`)
    * `:provider_opts` - explicit provider opts (skips `Session.provider_options/1`)
  """
  @spec run(pid() | nil, String.t() | nil, keyword()) :: :ok
  def run(session_pid, question \\ nil, opts \\ []) do
    trimmed = normalize_question(question)

    main_messages =
      Keyword.get_lazy(opts, :main_messages, fn -> safe_get_messages(session_pid) end)

    provider_opts =
      opts
      |> Keyword.get_lazy(:provider_opts, fn -> safe_provider_options(session_pid) end)
      |> isolate_provider_opts()

    tty? = Keyword.get_lazy(opts, :tty, &Output.tty?/0)

    if tty? do
      run_tty(main_messages, provider_opts, trimmed, opts)
    else
      run_plain(provider_opts, trimmed, opts)
    end
  end

  @doc "Builds the isolated message list sent to the provider for a `/btw` turn."
  @spec build_ephemeral_messages([map()]) :: [map()]
  def build_ephemeral_messages(btw_messages) when is_list(btw_messages) do
    [%{"role" => "system", "content" => String.trim(@btw_system_prompt)} | btw_messages]
  end

  # ---------------------------------------------------------------------------
  # Non-TTY / plain fallback
  # ---------------------------------------------------------------------------

  defp run_plain(_provider_opts, nil, _opts) do
    IO.puts(
      Formatter.format_info(
        "Usage: /btw <question> — ask an unrelated question in a separate ephemeral conversation without polluting history."
      )
    )

    :ok
  end

  defp run_plain(provider_opts, question, opts) do
    chat_fn = Keyword.get(opts, :chat_fn, &DeepSeekAPI.chat_completion/3)
    messages = build_ephemeral_messages([%{"role" => "user", "content" => question}])

    case safe_chat(chat_fn, messages, provider_opts) do
      {:ok, %{content: content}} ->
        rendered = Formatter.format_markdown(content || "")
        IO.puts("\n[btw] #{question}\n\n#{rendered}\n")

      {:error, reason} ->
        IO.puts(Formatter.format_error("BTW request failed: #{format_error(reason)}"))
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Full-screen temporary two-column TTY overlay
  # ---------------------------------------------------------------------------

  defp run_tty(main_messages, provider_opts, initial_question, opts) do
    write_fn = Keyword.get(opts, :write_fn, fn data -> IO.write(:user, data) end)
    reader = Keyword.get(opts, :read_key, &read_key/1)
    manage_terminal? = Keyword.get(opts, :manage_terminal, not Keyword.has_key?(opts, :write_fn))

    dimensions_fn =
      case Keyword.get(opts, :dimensions) do
        {c, r} when is_integer(c) and is_integer(r) -> fn -> {c, r} end
        fun when is_function(fun, 0) -> fun
        _ -> &terminal_dimensions/0
      end

    state = %__MODULE__{
      main_messages: main_messages,
      btw_messages: [],
      provider_opts: provider_opts,
      model: to_string(provider_opts[:model] || Yoke.Config.load_config()["model"] || "default"),
      focus: :right,
      left_scroll: :bottom,
      right_scroll: :bottom,
      input_mode?: is_nil(initial_question),
      input_buffer: "",
      chat_fn: Keyword.get(opts, :chat_fn, &DeepSeekAPI.chat_completion/3),
      dimensions_fn: dimensions_fn,
      write_fn: write_fn
    }

    state =
      if is_binary(initial_question) do
        submit_question(state, initial_question)
      else
        state
      end

    if manage_terminal? do
      enter_alternate_screen(write_fn)
      set_raw_mode()
    end

    state_ref = make_ref()
    Process.put(state_ref, state)

    try do
      tui_loop(state, {state_ref, reader, manage_terminal?}, true)
    after
      cancel_worker(Process.delete(state_ref))

      if manage_terminal? do
        TerminalOwner.clear()
        restore_tty_mode()
        exit_alternate_screen(write_fn)
      end
    end

    :ok
  end

  defp tui_loop(state, {state_ref, reader, manage_terminal?} = ctx, force_render?) do
    {state, event_changed?} = drain_worker_events(state)
    should_render? = force_render? or event_changed?

    if should_render? do
      Process.put(state_ref, state)
      render_screen(state)

      if manage_terminal? do
        TerminalOwner.set(&erase_for_log/1, &redraw_for_log/1, state)
      end
    end

    timeout = if state.loading?, do: 80, else: 200

    key =
      try do
        cond do
          is_function(reader, 1) -> reader.(timeout)
          is_function(reader, 0) -> reader.()
          true -> :eof
        end
      rescue
        _ -> :eof
      catch
        _, _ -> :eof
      end

    case key do
      :timeout ->
        next_state =
          if state.loading? do
            %{state | spinner_idx: rem(state.spinner_idx + 1, length(@spinner_frames))}
          else
            state
          end

        tui_loop(next_state, ctx, state.loading?)

      :eof ->
        :ok

      other ->
        case apply_key(state, other) do
          :close ->
            :ok

          {:continue, next_state} ->
            tui_loop(next_state, ctx, true)
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Pure key handling (exposed for unit tests)
  # ---------------------------------------------------------------------------

  @doc false
  def apply_key(%__MODULE__{input_mode?: true} = state, key) do
    case key do
      :ctrl_c ->
        :close

      :ctrl_q ->
        :close

      :escape ->
        if state.btw_messages == [] and not state.loading? do
          :close
        else
          {:continue, %{state | input_mode?: false, input_buffer: "", notice: nil}}
        end

      :enter ->
        trimmed = String.trim(state.input_buffer)

        if trimmed == "" do
          {:continue, %{state | input_mode?: false, input_buffer: ""}}
        else
          next_state =
            state
            |> Map.merge(%{input_mode?: false, input_buffer: "", notice: nil, error: nil})
            |> submit_question(trimmed)

          {:continue, next_state}
        end

      :backspace ->
        {:continue, %{state | input_buffer: drop_last_grapheme(state.input_buffer)}}

      :space ->
        {:continue, %{state | input_buffer: state.input_buffer <> " "}}

      {:char, cp} when is_integer(cp) and cp >= 32 ->
        {:continue, %{state | input_buffer: state.input_buffer <> <<cp::utf8>>}}

      _ ->
        {:continue, state}
    end
  end

  def apply_key(%__MODULE__{input_mode?: false} = state, key) do
    case key do
      :escape ->
        :close

      {:char, ?q} ->
        :close

      {:char, ?Q} ->
        :close

      :ctrl_c ->
        :close

      :ctrl_q ->
        :close

      :ctrl_w ->
        :close

      :tab ->
        next_focus = if state.focus == :right, do: :left, else: :right
        {:continue, %{state | focus: next_focus, notice: nil}}

      :shift_tab ->
        next_focus = if state.focus == :right, do: :left, else: :right
        {:continue, %{state | focus: next_focus, notice: nil}}

      :left ->
        {:continue, %{state | focus: :left, notice: nil}}

      :right ->
        {:continue, %{state | focus: :right, notice: nil}}

      :up ->
        {:continue, scroll_active_pane(state, -1)}

      {:char, ?k} ->
        {:continue, scroll_active_pane(state, -1)}

      :down ->
        {:continue, scroll_active_pane(state, 1)}

      {:char, ?j} ->
        {:continue, scroll_active_pane(state, 1)}

      :page_up ->
        {:continue, scroll_active_pane(state, -10)}

      :page_down ->
        {:continue, scroll_active_pane(state, 10)}

      :home ->
        {:continue, set_active_scroll(state, 0)}

      :end ->
        {:continue, set_active_scroll(state, :bottom)}

      :enter ->
        if state.loading? do
          {:continue, state}
        else
          {:continue, %{state | focus: :right, input_mode?: true, input_buffer: "", notice: nil}}
        end

      {:char, ?a} ->
        if state.loading? do
          {:continue, state}
        else
          {:continue, %{state | focus: :right, input_mode?: true, input_buffer: "", notice: nil}}
        end

      {:char, ?c} ->
        {:continue, copy_latest_answer(state)}

      _ ->
        {:continue, state}
    end
  end

  # ---------------------------------------------------------------------------
  # Async ephemeral LLM worker
  # ---------------------------------------------------------------------------

  defp submit_question(state, question) do
    cancel_worker(state)
    btw_messages = state.btw_messages ++ [%{"role" => "user", "content" => question}]
    payload = build_ephemeral_messages(btw_messages)
    parent = self()
    chat_fn = state.chat_fn || (&DeepSeekAPI.chat_completion/3)
    provider_opts = state.provider_opts
    req_ref = make_ref()

    {pid, monitor_ref} =
      spawn_monitor(fn ->
        result = safe_chat(chat_fn, payload, provider_opts)
        send(parent, {:btw_result, req_ref, result})
      end)

    %{
      state
      | btw_messages: btw_messages,
        loading?: true,
        worker_pid: pid,
        worker_ref: {req_ref, monitor_ref},
        started_at: System.monotonic_time(:millisecond),
        spinner_idx: 0,
        error: nil,
        notice: nil,
        right_scroll: :bottom
    }
  end

  defp drain_worker_events(state, changed? \\ false) do
    receive do
      {:btw_result, req_ref, result} ->
        case state.worker_ref do
          {^req_ref, monitor_ref} ->
            Process.demonitor(monitor_ref, [:flush])
            updated = apply_worker_result(state, result)
            drain_worker_events(updated, true)

          _ ->
            drain_worker_events(state, changed?)
        end

      {:DOWN, monitor_ref, :process, _pid, reason} ->
        case state.worker_ref do
          {_req_ref, ^monitor_ref} ->
            updated =
              if state.loading? do
                %{
                  state
                  | loading?: false,
                    worker_pid: nil,
                    worker_ref: nil,
                    error: "Worker exited unexpectedly: #{inspect(reason)}"
                }
              else
                %{state | worker_pid: nil, worker_ref: nil}
              end

            drain_worker_events(updated, true)

          _ ->
            drain_worker_events(state, changed?)
        end
    after
      0 ->
        {state, changed?}
    end
  end

  defp apply_worker_result(state, {:ok, %{content: content}}) do
    answer =
      case content do
        c when is_binary(c) and c != "" -> c
        _ -> "(empty response)"
      end

    %{
      state
      | btw_messages: state.btw_messages ++ [%{"role" => "assistant", "content" => answer}],
        loading?: false,
        worker_pid: nil,
        worker_ref: nil,
        error: nil,
        right_scroll: :bottom
    }
  end

  defp apply_worker_result(state, {:error, reason}) do
    %{
      state
      | loading?: false,
        worker_pid: nil,
        worker_ref: nil,
        error: format_error(reason),
        right_scroll: :bottom
    }
  end

  defp apply_worker_result(state, other) do
    %{
      state
      | loading?: false,
        worker_pid: nil,
        worker_ref: nil,
        error: "Unexpected response: #{inspect(other)}"
    }
  end

  defp cancel_worker(%__MODULE__{worker_pid: pid, worker_ref: ref}) when is_pid(pid) do
    case ref do
      {_, monitor_ref} -> Process.demonitor(monitor_ref, [:flush])
      _ -> :ok
    end

    if Process.alive?(pid), do: Process.exit(pid, :kill)
    :ok
  rescue
    _ -> :ok
  end

  defp cancel_worker(_), do: :ok

  # ---------------------------------------------------------------------------
  # Rendering: Temporary Two-Column Layout
  # ---------------------------------------------------------------------------

  defp render_screen(state) do
    frame = render_frame(state)
    write_fn = state.write_fn || fn data -> IO.write(:user, data) end
    write_fn.("\e[H" <> frame)
  end

  @doc false
  def render_frame(%__MODULE__{} = state) do
    {cols, rows} =
      case state.dimensions_fn do
        fun when is_function(fun, 0) -> fun.()
        _ -> terminal_dimensions()
      end

    cols = max(cols, 40)
    rows = max(rows, 10)

    header = render_header(state, cols)
    footer = render_footer(state, cols)
    body_height = max(4, rows - 2)

    body_lines =
      if cols >= @min_split_width do
        render_two_columns(state, cols, body_height)
      else
        render_stacked_panes(state, cols, body_height)
      end

    Enum.join([header | body_lines] ++ [footer], "\r\n")
  end

  defp render_header(state, cols) do
    title =
      " #{Formatter.bold()}#{Formatter.magenta()}/btw#{Formatter.reset()} " <>
        "#{Formatter.bold()}Side Conversation#{Formatter.reset()} " <>
        "#{Formatter.dim()}(ephemeral · main history untouched)#{Formatter.reset()}"

    model_badge = "#{Formatter.dim()}[#{state.model}]#{Formatter.reset()} "
    title_w = Formatter.display_width(title)
    badge_w = Formatter.display_width(model_badge)

    gap = max(1, cols - title_w - badge_w)

    line =
      if title_w + badge_w + 1 <= cols do
        title <> String.duplicate(" ", gap) <> model_badge
      else
        LineEditor.truncate_to_width(title, cols)
      end

    pad_to_width(line, cols)
  end

  defp render_footer(state, cols) do
    hints =
      cond do
        is_binary(state.notice) ->
          " #{Formatter.green()}#{state.notice}#{Formatter.reset()}  " <>
            "#{Formatter.dim()}Esc/q Close · Enter Follow-up · Tab Switch pane#{Formatter.reset()}"

        state.input_mode? ->
          " #{Formatter.cyan()}Enter#{Formatter.reset()} Send  " <>
            "#{Formatter.cyan()}Esc#{Formatter.reset()} Cancel  " <>
            "#{Formatter.cyan()}Backspace#{Formatter.reset()} Delete"

        state.loading? ->
          " #{Formatter.cyan()}Esc/q#{Formatter.reset()} Cancel & Close  " <>
            "#{Formatter.cyan()}Tab#{Formatter.reset()} Switch pane  " <>
            "#{Formatter.cyan()}↑/↓#{Formatter.reset()} Scroll"

        true ->
          " #{Formatter.cyan()}Esc/q#{Formatter.reset()} Close  " <>
            "#{Formatter.cyan()}Enter/a#{Formatter.reset()} Follow-up  " <>
            "#{Formatter.cyan()}Tab#{Formatter.reset()} Switch pane  " <>
            "#{Formatter.cyan()}↑/↓/PgUp/PgDn#{Formatter.reset()} Scroll  " <>
            "#{Formatter.cyan()}c#{Formatter.reset()} Copy answer"
      end

    pad_to_width(LineEditor.truncate_to_width(hints, cols), cols)
  end

  defp render_two_columns(state, cols, height) do
    left_w = div(cols, 2)
    right_w = cols - left_w

    left_pane = render_main_pane(state, left_w, height)
    right_pane = render_btw_pane(state, right_w, height)

    Enum.zip(left_pane, right_pane)
    |> Enum.map(fn {l, r} -> l <> r end)
  end

  defp render_stacked_panes(state, cols, height) do
    top_h = max(3, div(height * 2, 5))
    bottom_h = max(3, height - top_h)

    render_main_pane(state, cols, top_h) ++ render_btw_pane(state, cols, bottom_h)
  end

  defp render_main_pane(state, width, height) do
    inner_w = max(4, width - 4)
    inner_h = max(1, height - 2)
    focused? = state.focus == :left

    all_lines = format_main_lines(state.main_messages, inner_w)
    {visible, scroll_hint} = slice_viewport(all_lines, inner_h, state.left_scroll)

    title =
      if scroll_hint != "" do
        "Main Conversation (read-only) #{scroll_hint}"
      else
        "Main Conversation (read-only)"
      end

    render_box(title, visible, width, height, focused?, Formatter.blue())
  end

  defp render_btw_pane(state, width, height) do
    inner_w = max(4, width - 4)
    focused? = state.focus == :right
    input_rows = if state.input_mode?, do: 2, else: 0
    inner_h = max(1, height - 2 - input_rows)

    all_lines = format_btw_lines(state, inner_w)
    {visible, scroll_hint} = slice_viewport(all_lines, inner_h, state.right_scroll)

    status_tag =
      cond do
        state.loading? ->
          elapsed = format_elapsed(state.started_at)
          "thinking #{elapsed}"

        state.input_mode? ->
          "typing"

        true ->
          scroll_hint
      end

    title =
      if status_tag != "" do
        "BTW · Side Question (#{status_tag})"
      else
        "BTW · Side Question"
      end

    body_lines =
      if state.input_mode? do
        divider = Formatter.dim() <> String.duplicate("─", inner_w) <> Formatter.reset()
        prompt_text = "> " <> state.input_buffer <> "█"
        prompt_line = Formatter.cyan() <> tail_to_width(prompt_text, inner_w) <> Formatter.reset()
        visible ++ [divider, prompt_line]
      else
        visible
      end

    render_box(title, body_lines, width, height, focused?, Formatter.magenta())
  end

  defp render_box(title, content_lines, width, height, focused?, accent_color) do
    border = if focused?, do: accent_color, else: Formatter.dim()
    reset = Formatter.reset()
    inner_w = max(4, width - 4)
    inner_h = max(1, height - 2)

    title_str = LineEditor.truncate_to_width(" #{title} ", max(1, width - 4))
    title_w = Formatter.display_width(title_str)
    fill_w = max(0, width - 3 - title_w)

    top =
      "#{border}╭─#{reset}#{if focused?, do: Formatter.bold() <> accent_color, else: Formatter.dim()}#{title_str}#{reset}" <>
        "#{border}#{String.duplicate("─", fill_w)}╮#{reset}"

    bottom = "#{border}╰#{String.duplicate("─", max(0, width - 2))}╯#{reset}"

    padded_content =
      content_lines
      |> Enum.take(inner_h)
      |> then(fn list -> list ++ List.duplicate("", max(0, inner_h - length(list))) end)

    middle =
      Enum.map(padded_content, fn line ->
        truncated = LineEditor.truncate_to_width(line, inner_w)
        pad = String.duplicate(" ", max(0, inner_w - Formatter.display_width(truncated)))
        "#{border}│#{reset} #{truncated}#{pad} #{border}│#{reset}"
      end)

    [top | middle] ++ [bottom]
  end

  # ---------------------------------------------------------------------------
  # Message formatting & ANSI-aware wrapping
  # ---------------------------------------------------------------------------

  defp format_main_lines([], _width) do
    [
      "",
      "#{Formatter.dim()}No messages in the main conversation yet.#{Formatter.reset()}",
      "#{Formatter.dim()}Your main session stays completely untouched while you use /btw.#{Formatter.reset()}"
    ]
  end

  defp format_main_lines(messages, width) do
    messages
    |> Enum.filter(fn msg ->
      role = Map.get(msg, "role") || Map.get(msg, :role)
      content = Map.get(msg, "content") || Map.get(msg, :content)
      role in ["user", "assistant"] and is_binary(content) and String.trim(content) != ""
    end)
    |> Enum.flat_map(fn msg ->
      role = Map.get(msg, "role") || Map.get(msg, :role)
      content = Map.get(msg, "content") || Map.get(msg, :content) || ""
      format_message_block(role, content, width, Formatter.blue())
    end)
    |> case do
      [] -> ["#{Formatter.dim()}No visible conversation messages yet.#{Formatter.reset()}"]
      lines -> lines
    end
  end

  defp format_btw_lines(state, width) do
    msg_lines =
      Enum.flat_map(state.btw_messages, fn msg ->
        role = Map.get(msg, "role") || Map.get(msg, :role)
        content = Map.get(msg, "content") || Map.get(msg, :content) || ""
        format_message_block(role, content, width, Formatter.magenta())
      end)

    spinner_lines =
      if state.loading? do
        frame = Enum.at(@spinner_frames, state.spinner_idx, "⠋")
        elapsed = format_elapsed(state.started_at)

        [
          "#{Formatter.magenta()}#{frame} Thinking… #{Formatter.dim()}(#{elapsed})#{Formatter.reset()}",
          ""
        ]
      else
        []
      end

    error_lines =
      if is_binary(state.error) do
        wrapped =
          wrap_ansi_lines("#{Formatter.red()}Error: #{state.error}#{Formatter.reset()}", width)

        wrapped ++ [""]
      else
        []
      end

    empty_hint =
      if msg_lines == [] and not state.loading? and is_nil(state.error) do
        [
          "#{Formatter.dim()}Ask a quick side question below.#{Formatter.reset()}",
          "#{Formatter.dim()}It runs in an isolated conversation and won't pollute your main history.#{Formatter.reset()}",
          ""
        ]
      else
        []
      end

    empty_hint ++ msg_lines ++ spinner_lines ++ error_lines
  end

  defp format_message_block("user", content, width, _accent) do
    header = "#{Formatter.bold()}#{Formatter.cyan()}You:#{Formatter.reset()}"
    body = wrap_ansi_lines(content, width)
    [header | body] ++ [""]
  end

  defp format_message_block("assistant", content, width, accent) do
    name = Yoke.Config.assistant_name()
    header = "#{Formatter.bold()}#{accent}#{name}:#{Formatter.reset()}"
    rendered = Formatter.format_markdown(content)
    body = wrap_ansi_lines(rendered, width)
    [header | body] ++ [""]
  end

  defp format_message_block(_other, _content, _width, _accent), do: []

  @doc false
  def wrap_ansi_lines(text, max_width)
      when is_binary(text) and is_integer(max_width) and max_width > 0 do
    text
    |> String.replace("\r\n", "\n")
    |> String.split("\n")
    |> Enum.flat_map(&wrap_single_line(&1, max_width))
  end

  def wrap_ansi_lines(_, _), do: [""]

  defp wrap_single_line("", _max_width), do: [""]

  defp wrap_single_line(line, max_width) do
    if Formatter.display_width(line) <= max_width do
      [line]
    else
      do_wrap_line(line, max_width, [])
    end
  end

  defp do_wrap_line(line, max_width, acc) do
    if Formatter.display_width(line) <= max_width do
      Enum.reverse([line | acc])
    else
      {head, rest} = split_at_width(line, max_width)

      if rest == "" or rest == line do
        Enum.reverse([head | acc])
      else
        do_wrap_line(rest, max_width, [head | acc])
      end
    end
  end

  defp split_at_width(line, max_width) do
    tokens = Regex.split(~r/(\e\[[0-9;?]*[a-zA-Z~])/, line, include_captures: true, trim: true)
    split_tokens(tokens, max_width, 0, [], [])
  end

  defp split_tokens([], _max, _w, head_acc, _ansi_stack) do
    {IO.iodata_to_binary(Enum.reverse(head_acc)), ""}
  end

  defp split_tokens([tok | rest], max_w, cur_w, head_acc, ansi_stack) do
    if String.starts_with?(tok, "\e[") do
      new_stack = if tok == "\e[0m" or tok == "\e[m", do: [], else: [tok | ansi_stack]
      split_tokens(rest, max_w, cur_w, [tok | head_acc], new_stack)
    else
      {taken, leftover, new_w} = take_graphemes_fit(String.graphemes(tok), max_w - cur_w, [], 0)

      if leftover == [] do
        split_tokens(rest, max_w, cur_w + new_w, [taken | head_acc], ansi_stack)
      else
        active_ansi = ansi_stack |> Enum.reverse() |> IO.iodata_to_binary()
        reset_suffix = if ansi_stack == [], do: "", else: "\e[0m"
        head = IO.iodata_to_binary(Enum.reverse([reset_suffix, taken | head_acc]))
        tail = active_ansi <> Enum.join(leftover) <> IO.iodata_to_binary(rest)
        {head, tail}
      end
    end
  end

  defp take_graphemes_fit([], _rem, acc, used), do: {Enum.reverse(acc), [], used}

  defp take_graphemes_fit([g | rest] = all, rem, acc, used) do
    gw = Output.grapheme_width(g)

    cond do
      gw <= rem ->
        take_graphemes_fit(rest, rem - gw, [g | acc], used + gw)

      acc == [] ->
        # Always advance at least one grapheme to guarantee termination.
        {[g], rest, gw}

      true ->
        {Enum.reverse(acc), all, used}
    end
  end

  # ---------------------------------------------------------------------------
  # Viewport scrolling
  # ---------------------------------------------------------------------------

  defp slice_viewport(lines, height, scroll_pos) do
    total = length(lines)
    max_offset = max(0, total - height)

    offset =
      case scroll_pos do
        :bottom -> max_offset
        n when is_integer(n) -> min(max(0, n), max_offset)
        _ -> max_offset
      end

    visible = Enum.slice(lines, offset, height)

    hint =
      cond do
        max_offset == 0 -> ""
        offset == 0 -> "top"
        offset == max_offset -> "end"
        true -> "#{offset + 1}/#{max_offset + 1}"
      end

    {visible, hint}
  end

  defp scroll_active_pane(state, delta) do
    {cols, rows} =
      case state.dimensions_fn do
        fun when is_function(fun, 0) -> fun.()
        _ -> terminal_dimensions()
      end

    body_height = max(4, rows - 2)

    {pane_w, pane_h, lines, current_scroll} =
      if state.focus == :left do
        w = if cols >= @min_split_width, do: div(cols, 2), else: cols
        h = if cols >= @min_split_width, do: body_height, else: max(3, div(body_height * 2, 5))
        inner_w = max(4, w - 4)
        inner_h = max(1, h - 2)
        {inner_w, inner_h, format_main_lines(state.main_messages, inner_w), state.left_scroll}
      else
        w = if cols >= @min_split_width, do: cols - div(cols, 2), else: cols

        h =
          if cols >= @min_split_width,
            do: body_height,
            else: max(3, body_height - max(3, div(body_height * 2, 5)))

        inner_w = max(4, w - 4)
        inner_h = max(1, h - 2 - if(state.input_mode?, do: 2, else: 0))
        {inner_w, inner_h, format_btw_lines(state, inner_w), state.right_scroll}
      end

    _ = pane_w
    max_offset = max(0, length(lines) - pane_h)

    cur =
      case current_scroll do
        :bottom -> max_offset
        n when is_integer(n) -> min(max(0, n), max_offset)
        _ -> max_offset
      end

    next = min(max(0, cur + delta), max_offset)
    next_val = if next == max_offset, do: :bottom, else: next
    set_active_scroll(state, next_val)
  end

  defp set_active_scroll(state, value) do
    if state.focus == :left do
      %{state | left_scroll: value}
    else
      %{state | right_scroll: value}
    end
  end

  # ---------------------------------------------------------------------------
  # Clipboard & helpers
  # ---------------------------------------------------------------------------

  defp copy_latest_answer(state) do
    latest =
      state.btw_messages
      |> Enum.reverse()
      |> Enum.find(fn m -> (m["role"] || m[:role]) == "assistant" end)

    case latest do
      %{"content" => text} when is_binary(text) and text != "" ->
        case copy_text_to_clipboard(text) do
          :ok -> %{state | notice: "Copied BTW answer to clipboard"}
          {:error, reason} -> %{state | notice: "Clipboard unavailable: #{reason}"}
        end

      _ ->
        %{state | notice: "No BTW answer to copy yet"}
    end
  end

  defp copy_text_to_clipboard(text) do
    cond do
      exec = System.find_executable("wl-copy") ->
        pipe_to_cmd(exec, [], text)

      exec = System.find_executable("xclip") ->
        pipe_to_cmd(exec, ["-selection", "clipboard"], text)

      exec = System.find_executable("pbcopy") ->
        pipe_to_cmd(exec, [], text)

      true ->
        {:error, "no clipboard tool found"}
    end
  end

  defp pipe_to_cmd(exec, args, text) do
    port = Port.open({:spawn_executable, exec}, [:binary, :exit_status, args: args])
    Port.command(port, text)
    send(port, {self(), :close})
    :ok
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp safe_get_messages(pid) when is_pid(pid) do
    case Session.get_messages(pid) do
      {:ok, msgs} when is_list(msgs) -> msgs
      msgs when is_list(msgs) -> msgs
      _ -> []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  defp safe_get_messages(_), do: []

  defp safe_provider_options(pid) when is_pid(pid) do
    case Session.provider_options(pid) do
      opts when is_list(opts) -> opts
      _ -> []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  defp safe_provider_options(_), do: []

  defp isolate_provider_opts(opts) when is_list(opts) do
    opts
    |> Keyword.delete(:session_id)
    |> Keyword.put(:session_id, "btw-" <> Yoke.UUID.v4())
  end

  defp isolate_provider_opts(_), do: []

  defp safe_chat(chat_fn, messages, provider_opts) do
    chat_fn.(messages, [], provider_opts)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, "#{kind}: #{inspect(reason)}"}
  end

  defp normalize_question(nil), do: nil

  defp normalize_question(q) when is_binary(q) do
    case String.trim(q) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_question(_), do: nil

  defp format_elapsed(nil), do: "0.0s"

  defp format_elapsed(started_at) do
    ms = max(0, System.monotonic_time(:millisecond) - started_at)
    :io_lib.format("~.1fs", [ms / 1000.0]) |> IO.iodata_to_binary()
  end

  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  defp drop_last_grapheme(""), do: ""

  defp drop_last_grapheme(str) do
    graphemes = String.graphemes(str)
    graphemes |> Enum.drop(-1) |> Enum.join()
  end

  defp pad_to_width(line, width) do
    pad = max(0, width - Formatter.display_width(line))
    line <> String.duplicate(" ", pad)
  end

  defp tail_to_width(str, max_width) do
    if Formatter.display_width(str) <= max_width do
      str
    else
      graphemes = String.graphemes(str)

      graphemes
      |> Enum.reverse()
      |> Enum.reduce_while({[], 0}, fn g, {acc, w} ->
        gw = Output.grapheme_width(g)
        if w + gw <= max_width, do: {:cont, {[g | acc], w + gw}}, else: {:halt, {acc, w}}
      end)
      |> elem(0)
      |> Enum.join()
    end
  end

  # ---------------------------------------------------------------------------
  # Terminal / raw-input helpers (mirroring Yoke.CLI.ConfigExplorer)
  # ---------------------------------------------------------------------------

  defp enter_alternate_screen(write_fn), do: write_fn.("\e[?1049h\e[H\e[2J")
  defp exit_alternate_screen(write_fn), do: write_fn.("\e[?1049l")

  defp erase_for_log(_state), do: IO.write(:user, "\e[H\e[2J")
  defp redraw_for_log(state), do: render_screen(state)

  defp set_raw_mode do
    case :shell.start_interactive({:noshell, :raw}) do
      :ok -> :ok
      {:error, :already_started} -> :ok
    end
  rescue
    _ -> :error
  end

  defp restore_tty_mode do
    case :shell.start_interactive({:noshell, :cooked}) do
      :ok -> :ok
      {:error, :already_started} -> :ok
    end
  rescue
    _ -> :ok
  end

  defp terminal_dimensions do
    cols =
      case :io.columns(:user) do
        {:ok, c} when is_integer(c) and c > 20 ->
          c

        _ ->
          case :io.columns() do
            {:ok, c} when is_integer(c) and c > 20 -> c
            _ -> 120
          end
      end

    rows =
      case :io.rows(:user) do
        {:ok, r} when is_integer(r) and r > 5 ->
          r

        _ ->
          case :io.rows() do
            {:ok, r} when is_integer(r) and r > 5 -> r
            _ -> 35
          end
      end

    {cols, rows}
  end

  defp read_key(timeout_ms) do
    case get_raw_input_chunk(timeout_ms) do
      :eof -> :eof
      nil -> :timeout
      other -> match_key(other)
    end
  end

  defp match_key("\e[A"), do: :up
  defp match_key("\e[B"), do: :down
  defp match_key("\e[C"), do: :right
  defp match_key("\e[D"), do: :left
  defp match_key("\eOA"), do: :up
  defp match_key("\eOB"), do: :down
  defp match_key("\eOC"), do: :right
  defp match_key("\eOD"), do: :left
  defp match_key("\e[Z"), do: :shift_tab
  defp match_key("\e[5~"), do: :page_up
  defp match_key("\e[6~"), do: :page_down
  defp match_key("\e[H"), do: :home
  defp match_key("\e[F"), do: :end
  defp match_key("\r"), do: :enter
  defp match_key("\n"), do: :enter
  defp match_key("\t"), do: :tab
  defp match_key(" "), do: :space
  defp match_key("\x7f"), do: :backspace
  defp match_key("\b"), do: :backspace
  defp match_key("\e"), do: :escape
  defp match_key("\x03"), do: :ctrl_c
  defp match_key("\x11"), do: :ctrl_q
  defp match_key("\x17"), do: :ctrl_w

  defp match_key(other) when is_binary(other) do
    case other do
      <<c::utf8, _rest::binary>> -> {:char, c}
      _ -> :other
    end
  end

  defp get_raw_input_chunk(timeout_ms) do
    case LineEditor.read_char_with_timeout(timeout_ms, :user) do
      "\e" ->
        seq = read_available_escape_bytes("", 6)
        "\e" <> seq

      :eof ->
        :eof

      nil ->
        nil

      char when is_binary(char) ->
        char
    end
  end

  defp read_available_escape_bytes(acc, count) when count > 0 do
    case LineEditor.read_char_with_timeout(25, :user) do
      char when is_binary(char) and char != "" ->
        new_acc = acc <> char

        if char in ["A", "B", "C", "D", "H", "F", "~"] do
          new_acc
        else
          read_available_escape_bytes(new_acc, count - 1)
        end

      _ ->
        acc
    end
  end

  defp read_available_escape_bytes(acc, _count), do: acc
end
