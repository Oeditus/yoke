defmodule Yoke.CLI.Interrupt do
  @moduledoc """
  Lets the user break out of an in-flight "AI is responding" turn by
  pressing Ctrl+Q, instead of only Ctrl+C -- which raises SIGINT and tears
  down the whole Erlang VM (losing the entire session, not just the one
  long/misbehaving turn).

  `run/2` executes `turn_fun` (a blocking call into
  `Yoke.Brain.Session`, e.g. `Session.send_user_message/2` or
  `Session.generate_code_review/3`) in its own Task while concurrently
  watching raw keystrokes for Ctrl+Q. On Ctrl+Q, `Session.cancel_current_turn/1`
  is called against `session_pid`, which aborts the session's own in-flight
  agent-loop Task and makes the still-pending `turn_fun` call return
  `{:error, "Turn cancelled by user (Ctrl+Q)."}` almost immediately -- the
  session process itself is never killed, so conversation history up to
  (but not including) the interrupted turn is preserved intact.

  Known limitation: while a permission-confirmation or `ask_question`
  modal is on-screen (i.e. `Yoke.CLI.Spinner` is paused -- see
  `Yoke.CLI.Spinner.with_paused/1`), the keystroke watcher is paused
  and killed by `pause/0` rather than competing with that modal for
  keystrokes, and is respawned by `resume/0` when the modal closes.
  Ctrl+Q is only recognized while the spinner itself is actively showing
  ("AI is responding"), not while the AI is waiting on a modal answer --
  use the modal's own Ctrl+C ("deny"/"cancelled") in that case.
  """
  alias Yoke.Brain.Session

  use Agent

  @ctrl_q "\x11"
  @ctrl_o "\x0f"

  @doc "Starts the (named, singleton) Interrupt agent."
  def start_link(_opts \\ []) do
    Agent.start_link(fn -> nil end, name: __MODULE__)
  end

  @doc """
  Pauses the Ctrl+Q keystroke watcher if running, killing its process so it
  releases any pending I/O read requests on stdin while a modal is open.
  """
  def pause do
    ensure_started()

    Agent.get_and_update(__MODULE__, fn
      %{watcher: watcher, session_pid: session_pid} = state ->
        stop_watcher(watcher)
        paused_state = state |> Map.delete(:watcher) |> Map.put(:paused, true)
        {:ok, %{paused_state | session_pid: session_pid}}

      state ->
        {:ok, state}
    end)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc """
  Resumes the Ctrl+Q keystroke watcher if it was previously paused for a modal.
  """
  def resume do
    ensure_started()

    Agent.get_and_update(__MODULE__, fn
      %{session_pid: session_pid, paused: true} = state ->
        watcher_fn = Map.get(state, :watcher_fn, &watch_for_interrupt/1)
        watcher = spawn(fn -> watcher_fn.(session_pid) end)
        resumed_state = state |> Map.delete(:paused) |> Map.put(:watcher, watcher)
        {:ok, resumed_state}

      state ->
        {:ok, state}
    end)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp ensure_started do
    case Process.whereis(__MODULE__) do
      nil ->
        case start_link() do
          {:ok, _pid} -> :ok
          {:error, {:already_started, _pid}} -> :ok
          _ -> :ok
        end

      _ ->
        :ok
    end
  end

  @doc """
  Runs `turn_fun` (a zero-arity function) to completion, or until the user
  presses Ctrl+Q while it's running -- in which case
  `Session.cancel_current_turn/1` is called against `session_pid` and this
  returns as soon as `turn_fun` itself then returns (almost immediately
  after cancellation).

  Falls back to running `turn_fun.()` directly, without any keystroke
  watching, when stdin isn't a real interactive terminal (tests, CI,
  piped input) -- there would be no keyboard to watch for Ctrl+Q anyway.
  """
  def run(session_pid, turn_fun) when is_function(turn_fun, 0) do
    if tty?() do
      run_interruptible(session_pid, turn_fun)
    else
      turn_fun.()
    end
  end

  defp run_interruptible(session_pid, turn_fun) do
    ensure_started()
    Yoke.CLI.LineEditor.disable_flow_control()
    task = Task.async(turn_fun)

    watcher = spawn(fn -> watch_for_interrupt(session_pid) end)

    Agent.update(__MODULE__, fn
      %{watcher: old_watcher} ->
        stop_watcher(old_watcher)
        %{watcher: watcher, session_pid: session_pid}

      _ ->
        %{watcher: watcher, session_pid: session_pid}
    end)

    try do
      Task.await(task, :infinity)
    after
      stop()
      Yoke.CLI.LineEditor.purge_dead_io_requests()
      restore_tty_mode()
      Yoke.CLI.Formatter.flush()
    end
  end

  defp stop do
    Agent.get_and_update(__MODULE__, fn
      %{watcher: watcher} ->
        stop_watcher(watcher)
        {:ok, nil}

      _ ->
        {:ok, nil}
    end)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # Kills the watcher and waits (bounded) for its `:DOWN` before returning,
  # so no in-flight `set_raw_mode/0` can race the caller's `restore_tty_mode/0`,
  # then purges the killed watcher's orphaned `:get_chars` request from `:group`.
  # Creates a fresh monitor in the calling process so `pause/0` invoked from a
  # different process (e.g. a modal inside the turn task) receives `:DOWN`
  # immediately instead of waiting out the 500ms timeout.
  defp stop_watcher(watcher) when is_pid(watcher) do
    ref = Process.monitor(watcher)
    Process.exit(watcher, :kill)

    receive do
      {:DOWN, ^ref, :process, ^watcher, _reason} -> :ok
    after
      500 ->
        Process.demonitor(ref, [:flush])
        :ok
    end

    Yoke.CLI.LineEditor.purge_dead_io_requests()
  end

  defp watch_for_interrupt(session_pid) do
    # Re-assert raw mode on every iteration: a modal that just finished
    # (`Yoke.CLI.QuestionPrompt`) unconditionally restores
    # cooked mode when *it* exits, since it has no idea this outer
    # "AI is responding" phase still wants raw mode for the rest of the
    # turn. Cooked mode would otherwise silently break Ctrl+Q detection
    # (many terminals treat it as XON software flow control, consuming
    # it before it ever reaches this program) for whatever remains of
    # the turn. Idempotent/cheap when already raw.
    set_raw_mode()

    case read_char() do
      @ctrl_q ->
        Session.cancel_current_turn(session_pid)

      @ctrl_o ->
        Yoke.CLI.LineEditor.toggle_expand_tool_calls(%{})
        watch_for_interrupt(session_pid)

      :eof ->
        :ok

      _other ->
        watch_for_interrupt(session_pid)
    end
  end

  defp read_char do
    case :io.get_chars("", 1) do
      :eof -> :eof
      {:error, _reason} -> :eof
      char when is_binary(char) -> char
      char when is_list(char) -> IO.iodata_to_binary(char)
    end
  end

  defp set_raw_mode do
    Yoke.CLI.LineEditor.disable_flow_control()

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

  defp tty? do
    if (function_exported?(Mix, :env, 0) and Mix.env() == :test) or
         System.get_env("CI") != nil or
         Application.get_env(:yoke, :non_interactive, false) do
      false
    else
      case :io.columns() do
        {:ok, _} -> true
        _ -> false
      end
    end
  end
end
