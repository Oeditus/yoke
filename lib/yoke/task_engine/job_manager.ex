defmodule Yoke.TaskEngine.JobManager do
  @moduledoc """
  Manages asynchronous background jobs started via `bash(command: "...", async: true)`.

  Executes background shell processes without blocking the agent turn loop,
  captures stdout/stderr to disk (`.yoke/jobs/<id>.log`), surfaces active jobs in
  `PackageTracker` (status bar & spinner), and allows `job_status` / `job_kill`
  tool calls to check output logs, exit codes, and terminate running jobs.
  """
  use Agent

  alias Yoke.TaskEngine.PackageTracker

  @doc "Starts the singleton JobManager agent."
  def start_link(_opts \\ []) do
    Agent.start_link(fn -> %{} end, name: __MODULE__)
  end

  @doc "Ensures the JobManager process is running."
  def ensure_started do
    case Process.whereis(__MODULE__) do
      nil ->
        case start_link() do
          {:ok, pid} -> pid
          {:error, {:already_started, pid}} -> pid
          _ -> nil
        end

      pid ->
        pid
    end
  end

  @doc """
  Starts a bash command in the background, logging stdout/stderr to `.yoke/jobs/<id>.log`.
  """
  def start_job(command, opts \\ []) when is_binary(command) do
    ensure_started()
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    id = "job_#{System.unique_integer([:positive])}"
    jobs_dir = Path.join(cwd, ".yoke/jobs")
    File.mkdir_p!(jobs_dir)
    log_file = Path.join(jobs_dir, "#{id}.log")

    # Clear previous log file if exists
    File.write!(log_file, "")

    started_at = System.system_time(:second)
    label = PackageTracker.derive_label(command)

    {env, exec_cmd} = prepare_environment(command)

    # Monitor task completion asynchronously to record exit status.
    # Spawning Task.Supervisor.async_nolink INSIDE the Task.start process ensures
    # the monitor process is the owner of `task`, avoiding Task ownership ArgumentErrors
    # when calling Task.yield/2.
    caller = self()

    {:ok, monitor_pid} =
      Task.start(fn ->
        task =
          Task.Supervisor.async_nolink(
            Yoke.TaskEngine.TaskSupervisor,
            fn ->
              # Register in PackageTracker under worker task
              PackageTracker.register("[job] #{label}", :job, id: id)
              send(caller, {:job_worker_ready, id, self()})

              try do
                case System.cmd("sh", ["-c", exec_cmd],
                       cd: cwd,
                       env: env,
                       stderr_to_stdout: true,
                       into: File.stream!(log_file, [:append])
                     ) do
                  {_, 0} -> :ok
                  {_, code} -> {:error, code}
                end
              rescue
                e -> {:error, Exception.message(e)}
              after
                PackageTracker.unregister()
              end
            end
          )

        # Update job entry with worker pid and task
        Agent.update(__MODULE__, fn state ->
          case Map.get(state, id) do
            nil -> state
            info -> Map.put(state, id, %{info | task: task, worker_pid: task.pid})
          end
        end)

        res =
          case Task.yield(task, :infinity) do
            {:ok, :ok} -> {:exited, 0}
            {:ok, {:error, code}} when is_integer(code) -> {:exited, code}
            {:ok, {:error, msg}} -> {:failed, msg}
            {:exit, _reason} -> {:exited, -1}
            nil -> {:exited, -1}
          end

        finished_at = System.system_time(:second)

        Agent.update(__MODULE__, fn state ->
          case Map.get(state, id) do
            nil ->
              state

            info ->
              if info.status == :running do
                updated =
                  case res do
                    {:exited, code} ->
                      %{info | status: :finished, exit_code: code, finished_at: finished_at}

                    {:failed, msg} ->
                      %{info | status: :failed, exit_code: msg, finished_at: finished_at}
                  end

                Map.put(state, id, updated)
              else
                state
              end
          end
        end)

        notify_session(command, id, res, opts)
      end)

    worker_pid =
      receive do
        {:job_worker_ready, ^id, pid} -> pid
      after
        1_000 -> nil
      end

    job_info = %{
      id: id,
      command: command,
      started_at: started_at,
      finished_at: nil,
      status: :running,
      exit_code: nil,
      log_file: log_file,
      task: nil,
      worker_pid: worker_pid,
      monitor_pid: monitor_pid
    }

    Agent.update(__MODULE__, &Map.put(&1, id, job_info))

    {:ok, id, log_file}
  end

  @doc "Retrieves job info and recent log output for a given job ID."
  def get_job_status(job_id, opts \\ []) when is_binary(job_id) do
    ensure_started()
    tail = Keyword.get(opts, :tail, 30)

    case Agent.get(__MODULE__, &Map.get(&1, job_id)) do
      nil ->
        {:error, "No job found with ID '#{job_id}'."}

      info ->
        now = System.system_time(:second)

        elapsed =
          if info.finished_at do
            info.finished_at - info.started_at
          else
            now - info.started_at
          end

        status_str =
          case info.status do
            :running -> "RUNNING (#{elapsed}s elapsed)"
            :finished when info.exit_code == 0 -> "FINISHED (exit code 0, took #{elapsed}s)"
            :finished -> "FAILED (exit code #{info.exit_code}, took #{elapsed}s)"
            :failed -> "FAILED (#{info.exit_code}, took #{elapsed}s)"
            :killed -> "KILLED (took #{elapsed}s)"
          end

        log_lines =
          case File.read(info.log_file) do
            {:ok, content} ->
              content
              |> String.split(~r/\r?\n/)
              |> Enum.reject(&(&1 == ""))
              |> Enum.take(-tail)
              |> Enum.join("\n")

            {:error, _} ->
              "(no output yet)"
          end

        output = """
        === Background Job '#{job_id}' [#{status_str}] ===
        Command: #{info.command}
        Log file: #{info.log_file}

        Recent log output (last #{tail} lines):
        #{if log_lines == "", do: "(empty)", else: log_lines}
        """

        {:ok, output}
    end
  end

  @doc "Kills a running background job."
  def kill_job(job_id) when is_binary(job_id) do
    ensure_started()

    case Agent.get(__MODULE__, &Map.get(&1, job_id)) do
      nil ->
        {:error, "No job found with ID '#{job_id}'."}

      %{status: :running} = info ->
        if info.worker_pid do
          Task.Supervisor.terminate_child(Yoke.TaskEngine.TaskSupervisor, info.worker_pid)
        end

        if info.monitor_pid && Process.alive?(info.monitor_pid) do
          Process.exit(info.monitor_pid, :kill)
        end

        now = System.system_time(:second)

        Agent.update(__MODULE__, fn state ->
          Map.put(state, job_id, %{info | status: :killed, finished_at: now})
        end)

        if Yoke.CLI.TerminalOwner.active?() do
          Yoke.CLI.TerminalOwner.redraw()
        end

        {:ok, "Killed background job '#{job_id}'."}

      _ ->
        {:ok, "Job '#{job_id}' is not currently running."}
    end
  end

  @doc "Lists all tracked background jobs."
  def list_jobs do
    ensure_started()
    Agent.get(__MODULE__, &Map.values/1)
  end

  @doc "Lists only currently `:running` background jobs."
  def running_jobs do
    list_jobs() |> Enum.filter(&(&1.status == :running))
  end

  @doc "Kills all currently running background jobs."
  def kill_all_jobs do
    ensure_started()
    running = running_jobs()

    Enum.each(running, fn job ->
      kill_job(job.id)
    end)

    {:ok, length(running)}
  end

  @doc """
  Waits up to `timeout_ms` (default 5000ms) for all currently running jobs to
  finish on their own by monitoring their processes, then force-kills (via
  `kill_job/1`) any that are still running once the deadline passes.

  Intended to be called right before the REPL halts (see `Yoke.CLI.Repl`), so
  quitting mid-turn doesn't silently orphan long-lived `mix test`/`mix compile`
  child OS processes spawned by `start_job/2` -- those are direct children of
  this BEAM VM (via `System.cmd/3`), so once the VM halts they'd otherwise be
  abandoned rather than terminated.
  """
  def await_all(timeout_ms \\ 5_000) do
    ensure_started()
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    refs =
      running_jobs()
      |> Enum.reduce(%{}, fn job, acc ->
        pid = job.monitor_pid || job.worker_pid

        if is_pid(pid) do
          Map.put(acc, Process.monitor(pid), true)
        else
          acc
        end
      end)

    await_monitors(refs, deadline)
    running_jobs() |> Enum.each(&kill_job(&1.id))
    :ok
  end

  defp await_monitors(refs, _deadline) when map_size(refs) == 0, do: :ok

  defp await_monitors(refs, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      Enum.each(Map.keys(refs), &Process.demonitor(&1, [:flush]))
      :ok
    else
      receive do
        {:DOWN, ref, :process, _pid, _reason} when is_map_key(refs, ref) ->
          await_monitors(Map.delete(refs, ref), deadline)
      after
        remaining ->
          Enum.each(Map.keys(refs), &Process.demonitor(&1, [:flush]))
          :ok
      end
    end
  end

  # Automatically injects user toolchain paths into PATH / env if present
  def prepare_environment(command) do
    user_home = Yoke.Hands.Environment.user_home()

    asdf_shims = Path.join(user_home, ".asdf/shims")
    asdf_bin = Path.join(user_home, ".asdf/bin")
    cargo_bin = Path.join(user_home, ".cargo/bin")
    local_bin = Path.join(user_home, ".local/bin")

    current_path = Yoke.Hands.Environment.clean_path()
    current_entries = String.split(current_path, ":", trim: true)

    extra_paths =
      [asdf_shims, asdf_bin, cargo_bin, local_bin]
      |> Enum.filter(&(File.dir?(&1) and &1 not in current_entries))

    updated_path = Enum.join(current_entries ++ extra_paths, ":")

    extra_env = %{
      "PATH" => updated_path,
      "VIPS_UNBLOCK" => "svgload,svgload_buffer,svgload_stream"
    }

    extra_env =
      if System.get_env("ERL_HOME") == nil do
        erl_dir = Path.join(user_home, ".asdf/installs/erlang")

        case File.ls(erl_dir) do
          {:ok, versions} when is_list(versions) and versions != [] ->
            first = Enum.sort(versions) |> List.last()
            Map.put(extra_env, "ERL_HOME", Path.join(erl_dir, first))

          _ ->
            extra_env
        end
      else
        extra_env
      end

    scrubbed_env = Yoke.Hands.Environment.build(File.cwd!(), extra_env)

    {scrubbed_env, command}
  end

  defp notify_session(command, id, res, opts) do
    target_pid =
      cond do
        pid = Keyword.get(opts, :notify_pid) ->
          if is_pid(pid) and Process.alive?(pid), do: pid, else: nil

        sid = Keyword.get(opts, :session_id) ->
          case Registry.lookup(Yoke.Registry, "session_" <> sid) do
            [{pid, _}] when is_pid(pid) -> pid
            _ -> nil
          end

        true ->
          nil
      end

    if target_pid do
      log_tail =
        case get_job_status(id, tail: 15) do
          {:ok, output} -> output
          _ -> ""
        end

      msg = {:job_completed, id, command, res, log_tail}

      try do
        send(target_pid, msg)
      rescue
        _ -> :ok
      catch
        :exit, _ -> :ok
      end
    end

    if Yoke.CLI.TerminalOwner.active?() do
      status_msg =
        case res do
          {:exited, 0} -> "Finished background job '#{id}' successfully."
          {:exited, code} -> "Background job '#{id}' failed with exit code #{code}."
          {:failed, msg} -> "Background job '#{id}' failed: #{msg}."
        end

      Yoke.CLI.TerminalOwner.interject(Yoke.CLI.Formatter.format_info(status_msg) <> "\r\n")

      Yoke.CLI.TerminalOwner.redraw()
    end
  end
end
