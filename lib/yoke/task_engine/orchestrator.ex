defmodule Yoke.TaskEngine.Orchestrator do
  @moduledoc """
  Main orchestrator process for executing tool call batches concurrently.
  Spawns worker subprocesses under TaskEngine.TaskSupervisor, manages resource locking
  via TaskEngine.LockRegistry, handles timeouts, and aggregates results.
  """
  alias Yoke.Hands.Executor, as: HandsExecutor
  alias Yoke.TaskEngine.TaskSupervisor

  @doc """
  Executes a list of tool call structs concurrently in separate processes.
  Returns a list of tuples `{tool_call, execution_result}` in original order.
  """
  def execute_batch(tool_calls, session_state, opts \\ []) when is_list(tool_calls) do
    timeout = opts[:timeout] || 60_000

    # Pair each tool call with an index to preserve original order
    indexed_calls = Enum.with_index(tool_calls)

    tasks =
      Enum.map(indexed_calls, fn {tc, idx} ->
        task =
          Task.Supervisor.async_nolink(TaskSupervisor, fn ->
            result = run_single_tool(tc, session_state)
            {idx, tc, result}
          end)

        {task, idx, tc}
      end)

    # Interactive tools (currently just `ask_question`) block on a live
    # human answering a TTY modal, which can legitimately take far longer
    # than the batch's tool-execution timeout -- there is no "too slow"
    # for a person reading and deciding. Cutting them off with the same
    # timeout as `bash`/`read_file`/etc. would silently discard the
    # question and fabricate a timeout error the model never asked for.
    # Splitting them out and awaiting them with `:infinity` guarantees the
    # *only* way such a call ever resolves is the user's own answer (or an
    # explicit in-modal cancel via Ctrl+C) -- never a wall-clock expiry.
    {interactive, timed} =
      Enum.split_with(tasks, fn {_task, _idx, tc} -> interactive_tool?(tc.name) end)

    # Tools that legitimately outlive the batch's wall-clock budget (server
    # processes, watch modes, REPLs) are awaited with `:infinity` as well,
    # but only when the caller explicitly asked for it. Every other tool
    # keeps the hard timeout so a hung `bash` or file operation is still
    # reported instead of stalling the turn forever.
    {long_running, timed} =
      Enum.split_with(timed, fn {_task, _idx, tc} ->
        opts[:allow_long_running] && long_running_tool?(tc)
      end)

    timed_structs = Enum.map(timed, fn {task, _idx, _tc} -> task end)

    yielded_map =
      timed_structs
      |> Task.yield_many(timeout)
      |> Enum.into(%{})

    timed_results =
      Enum.map(timed, fn {task, idx, tc} ->
        res =
          case Map.get(yielded_map, task) do
            {:ok, {_idx, _tc, exec_result}} ->
              exec_result

            nil ->
              Task.shutdown(task, :brutal_kill)
              notify_timeout(tc, timeout)

              {:error,
               "Tool execution timed out after #{timeout}ms. " <>
                 timeout_guidance(tc)}

            {:exit, reason} ->
              {:error, "Tool process crashed: #{inspect(reason)}"}
          end

        {idx, tc, res}
      end)

    long_running_results =
      Enum.map(long_running, fn {task, idx, tc} ->
        res =
          case Task.yield(task, :infinity) || Task.shutdown(task, :brutal_kill) do
            {:ok, {_idx, _tc, exec_result}} -> exec_result
            {:exit, reason} -> {:error, "Tool process crashed: #{inspect(reason)}"}
            nil -> {:error, "Tool execution failed unexpectedly"}
          end

        {idx, tc, res}
      end)

    interactive_results =
      Enum.map(interactive, fn {task, idx, tc} ->
        res =
          case Task.yield(task, :infinity) || Task.shutdown(task, :brutal_kill) do
            {:ok, {_idx, _tc, exec_result}} -> exec_result
            {:exit, reason} -> {:error, "Tool process crashed: #{inspect(reason)}"}
            nil -> {:error, "Tool execution failed unexpectedly"}
          end

        {idx, tc, res}
      end)

    (timed_results ++ long_running_results ++ interactive_results)
    |> Enum.sort_by(fn {idx, _tc, _res} -> idx end)
    |> Enum.map(fn {_idx, tc, res} -> {tc, res} end)
  end

  @doc false
  def interactive_tool?("ask_question"), do: true
  def interactive_tool?("run_workflow"), do: true
  # `spawn_subagent(async: false)` blocks on a full nested agentic turn
  # (its own multi-step tool-calling loop), which can easily run past the
  # standard tool-execution timeout -- give it the same unbounded await as
  # the other long-running tools rather than risk `Task.shutdown/2`
  # brutally killing a subagent that is still legitimately working.
  # `spawn_subagent(async: true)` (the default) returns almost immediately
  # regardless, so this is harmless in that case.
  def interactive_tool?("spawn_subagent"), do: true
  def interactive_tool?(_), do: false

  # Shell-executing tools, whether registered by `Yoke.Plugin.DefaultTools`
  # ("bash") or exposed under an alias by another plugin or MCP server.
  @shell_exec_tool_names ~w(bash cmd run_command shell exec)

  # Commands that start a long-lived server, watcher, or REPL and therefore
  # never return on their own. Blocking on them until the batch timeout
  # produces a fabricated "timed out" error for a command that is actually
  # working exactly as intended; the correct answer is to run them in the
  # background (`async: true`) instead.
  @long_running_command_patterns [
    ~r/\bquarkus:dev\b/,
    ~r/\bspring-boot:run\b/,
    ~r/\bmicronaut:run\b/,
    ~r/\bgradlew?\s+run\b/,
    ~r/\bmvnw?\s+["']?run\b/,
    ~r/\b(?:npm|pnpm|yarn|bun)\s+(?:run\s+)?(?:dev|start|serve)\b/,
    ~r/\b(?:mix\s+phx\.server|mix\s+run\s+--no-halt)\b/,
    ~r/\b(?:docker\s+compose|docker-compose)\s+up\b/,
    ~r/\b(?:rails\s+(?:server|s)|cargo\s+run\b\s+--\s*serve)/,
    ~r/\b(?:iex|irb|python3?\s+-i|node\s*$)/,
    ~r/\b(?:tail|journalctl)\s+-f\b/,
    ~r/\bwatch\s+/
  ]

  @doc """
  Returns true when a tool call is expected to run indefinitely (a server,
  watcher, or REPL) rather than terminate on its own.

  Only meaningful together with the `:allow_long_running` batch option: the
  caller decides whether such a call should be awaited without a deadline
  instead of being reported as a timeout.
  """
  def long_running_tool?(%{name: name, arguments: args}) when name in @shell_exec_tool_names do
    case args do
      %{"command" => cmd} when is_binary(cmd) -> long_running_command?(cmd)
      _ -> false
    end
  end

  def long_running_tool?(_), do: false

  @doc "Returns true when a shell command starts a long-lived server, watcher, or REPL."
  def long_running_command?(cmd) when is_binary(cmd) do
    Enum.any?(@long_running_command_patterns, &Regex.match?(&1, cmd))
  end

  def long_running_command?(_), do: false

  # Actionable follow-up for a timed-out tool call, so the model can correct
  # course instead of retrying the same blocking command.
  defp timeout_guidance(%{name: name, arguments: args}) when name in @shell_exec_tool_names do
    cmd = if is_map(args), do: Map.get(args, "command"), else: nil

    if is_binary(cmd) and long_running_command?(cmd) do
      "This command starts a long-lived process (server, watcher, or REPL). " <>
        "Re-run it with `async: true` (it will notify this session automatically " <>
        "when it finishes), or use a one-shot build/test command instead."
    else
      "Re-run it with `async: true` if it legitimately needs more time."
    end
  end

  defp timeout_guidance(_), do: "Re-run it with `async: true` if it legitimately needs more time."

  # A tool timeout otherwise surfaces only as the model narrating a retry: the
  # spinner stops, nothing is said, and a 60-second stall has no visible cause.
  # Report it once through the terminal seam the subagent/job notices already
  # use. Best-effort: a non-TTY surface simply drops it.
  defp notify_timeout(tc, timeout) do
    if Yoke.CLI.TerminalOwner.active?() do
      message =
        Yoke.CLI.Formatter.format_warning(
          "Tool '#{tc.name}' exceeded its #{div(timeout, 1000)}s budget and was stopped."
        )

      Yoke.CLI.TerminalOwner.interject(message <> "\r\n")
      Yoke.CLI.TerminalOwner.redraw()
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp run_single_tool(tc, session_state) do
    summary = format_short_summary(tc.name, tc.arguments)

    task_info = %{
      id: tc.id,
      name: tc.name,
      summary: summary,
      started_at: System.system_time(:second)
    }

    # Register task for real-time tracking while process is alive
    Registry.register(Yoke.TaskEngine.TaskRegistry, "active_task", task_info)

    lock_key = get_lock_resource(tc.name, tc.arguments)

    case with_lock(lock_key, fn -> run_tool(tc, session_state) end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_tool(%{name: "search_ragex", arguments: args}, %{grepex: %{available: [_ | _] = tools}}) do
    Yoke.Brain.Grepex.search(tools, args)
  end

  defp run_tool(tc, session_state) do
    case Map.get(session_state, :review_context) do
      nil ->
        HandsExecutor.execute(
          session_state.hands,
          tc.name,
          effective_arguments(tc, session_state)
        )

      context ->
        Yoke.PRReview.Tools.execute(tc.name, tc.arguments, context)
    end
  end

  # `spawn_subagent` needs to identify and report back to the session it
  # was invoked from, without the model ever having to know or supply that
  # PID/id itself (it isn't declared in the tool's own parameter schema in
  # `DefaultTools.tools/0`). Inject it here, server-side, as underscore-
  # prefixed "private" arguments -- `HandsExecutor.format_tool_call/2`
  # hides any such key from the tool-call summary line so this never leaks
  # into what the user sees echoed for the call.
  defp effective_arguments(%{name: "spawn_subagent", arguments: args}, session_state) do
    args
    |> put_if_present("_session_id", Map.get(session_state, :session_id))
    |> put_if_present("_session_model", Map.get(session_state, :model))
    |> put_if_present("_session_cwd", Map.get(session_state, :cwd))
  end

  defp effective_arguments(%{arguments: args}, session_state) do
    args
    |> put_if_present("_session_id", Map.get(session_state, :session_id))
    |> put_if_present("_session_cwd", Map.get(session_state, :cwd))
  end

  defp put_if_present(args, _key, nil), do: args
  defp put_if_present(args, key, value), do: Map.put(args, key, value)

  @doc "Formats a short human-readable summary of a tool call for real-time status display."
  def format_short_summary(tool_name, args) when is_map(args) do
    target =
      Map.get(args, "target_file") ||
        Map.get(args, "path") ||
        Map.get(args, "TargetFile") ||
        Map.get(args, "query") ||
        Map.get(args, "command") ||
        ""

    # `read_files` or `edit_files` take lists of paths/files; summarize gracefully.
    target =
      cond do
        target == "" and is_list(args["paths"]) ->
          case args["paths"] do
            [] -> ""
            [single] -> single
            [first | rest] -> "#{first} (+#{length(rest)})"
          end

        target == "" and is_list(args["files"]) ->
          case args["files"] do
            [] -> ""
            [%{"path" => p}] -> p
            [%{"path" => p} | rest] -> "#{p} (+#{length(rest)})"
            _ -> "#{length(args["files"])} files"
          end

        true ->
          target
      end

    cleaned_target =
      target
      |> safe_to_string()
      |> String.replace(~r/[\r\n\t]+/, " ")
      |> String.trim()

    truncated =
      if String.length(cleaned_target) > 25 do
        String.slice(cleaned_target, 0, 22) <> "..."
      else
        cleaned_target
      end

    if truncated != "" do
      "#{tool_name}(\"#{truncated}\")"
    else
      tool_name
    end
  end

  def format_short_summary(tool_name, _), do: tool_name

  # The model can emit more than one `ask_question` tool call in a single
  # turn (e.g. one per question, instead of batching them into a single
  # call's `questions` list). Since `Yoke.CLI.QuestionPrompt`
  # reads raw keystrokes directly from `:user`, running two of its modals
  # concurrently would let a keystroke intended for one resolve the other
  # instead. A fixed lock key -- shared across every `ask_question` call
  # regardless of arguments -- guarantees only one such modal ever holds
  # the terminal at a time; additional calls simply wait (before ever
  # touching the TTY) until the current one fully returns.
  @doc false
  def get_lock_resource("ask_question", _args), do: "tty_interactive"

  # `run_workflow` runs a full multi-step workflow, which can itself pause
  # for interactive `ask_question`-style confirmations (branch warnings,
  # split-plan approval) -- give it the same exclusive TTY lock as
  # `ask_question` so it can never race a concurrently-dispatched
  # `ask_question` tool call for the terminal.
  def get_lock_resource("run_workflow", _args), do: "tty_interactive"

  def get_lock_resource(tool_name, args) when is_map(args) do
    if tool_name in ["write_file", "replace_file", "write_to_file", "replace_file_content"] do
      path = Map.get(args, "target_file") || Map.get(args, "path") || Map.get(args, "TargetFile")
      if is_binary(path), do: "file_lock:" <> Path.expand(path)
    else
      nil
    end
  end

  @doc false
  def get_lock_resource(_, _), do: nil

  # How long a worker waits for a contended lock before giving up. A lock is
  # only held for the duration of one tool call, but a live holder can stall
  # indefinitely (for example, while awaiting a modal answer). Registry
  # automatically removes a dead owner's entries, even after :brutal_kill.
  # Bound the wait on a live owner so the model can see the failure and retry.
  @lock_timeout_ms 60_000

  @doc false
  @spec lock_timeout_ms() :: pos_integer()
  def lock_timeout_ms, do: @lock_timeout_ms

  # Runs `fun` while holding `resource_key`, or directly when there is no
  # lock key. Returns `{:ok, fun_result}` or `{:error, reason}` when the lock
  # could not be acquired before the deadline.
  defp with_lock(nil, fun), do: {:ok, fun.()}

  defp with_lock(resource_key, fun) when is_binary(resource_key) do
    case acquire_lock(resource_key, deadline()) do
      :ok ->
        try do
          {:ok, fun.()}
        after
          release_lock(resource_key)
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp deadline, do: System.monotonic_time(:millisecond) + @lock_timeout_ms

  # Subscribe to lock-release notifications before attempting registration so no
  # release between a failed `Registry.register/3` and waiting can be missed,
  # and monitor the current holder so a crashed owner wakes waiters immediately
  # without polling.
  defp acquire_lock(resource_key, deadline) do
    pubsub? = Process.whereis(Yoke.PubSubRegistry) != nil

    if pubsub? do
      Registry.register(Yoke.PubSubRegistry, {:lock_waiter, resource_key}, :waiting)
    end

    try do
      do_acquire_lock(resource_key, deadline)
    after
      if pubsub? do
        Registry.unregister(Yoke.PubSubRegistry, {:lock_waiter, resource_key})
      end

      flush_lock_released(resource_key)
    end
  end

  defp do_acquire_lock(resource_key, deadline) do
    case Registry.register(Yoke.TaskEngine.LockRegistry, resource_key, :locked) do
      {:ok, _owner} ->
        :ok

      {:error, {:already_registered, owner_pid}} ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          lock_timeout_error(resource_key)
        else
          ref = Process.monitor(owner_pid)

          case Registry.lookup(Yoke.TaskEngine.LockRegistry, resource_key) do
            [{^owner_pid, _}] ->
              receive do
                {:lock_released, ^resource_key} ->
                  Process.demonitor(ref, [:flush])
                  do_acquire_lock(resource_key, deadline)

                {:DOWN, ^ref, :process, ^owner_pid, _reason} ->
                  do_acquire_lock(resource_key, deadline)
              after
                remaining ->
                  Process.demonitor(ref, [:flush])
                  lock_timeout_error(resource_key)
              end

            _ ->
              Process.demonitor(ref, [:flush])
              do_acquire_lock(resource_key, deadline)
          end
        end
    end
  end

  defp lock_timeout_error(resource_key) do
    {:error,
     "Timed out after #{@lock_timeout_ms}ms waiting for lock '#{resource_key}'. " <>
       "Another tool call is still holding it; retry once it finishes."}
  end

  defp release_lock(resource_key) when is_binary(resource_key) do
    Registry.unregister(Yoke.TaskEngine.LockRegistry, resource_key)
    notify_lock_released(resource_key)
    :ok
  rescue
    _ -> :ok
  end

  defp notify_lock_released(resource_key) do
    if Process.whereis(Yoke.PubSubRegistry) do
      Registry.dispatch(Yoke.PubSubRegistry, {:lock_waiter, resource_key}, fn entries ->
        for {pid, _} <- entries, do: send(pid, {:lock_released, resource_key})
      end)
    end
  end

  defp flush_lock_released(resource_key) do
    receive do
      {:lock_released, ^resource_key} -> flush_lock_released(resource_key)
    after
      0 -> :ok
    end
  end

  defp safe_to_string(nil), do: ""
  defp safe_to_string(val) when is_binary(val), do: val
  defp safe_to_string(val) when is_atom(val), do: Atom.to_string(val)
  defp safe_to_string(val) when is_number(val), do: to_string(val)

  defp safe_to_string(val) when is_list(val) do
    if List.ascii_printable?(val), do: to_string(val), else: inspect(val)
  end

  defp safe_to_string(val), do: inspect(val)
end
