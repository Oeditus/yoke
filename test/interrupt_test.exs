defmodule Yoke.CLI.InterruptTest do
  use ExUnit.Case, async: false

  alias Yoke.CLI.Interrupt

  setup do
    case Interrupt.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    on_exit(fn ->
      case Process.whereis(Interrupt) do
        pid when is_pid(pid) ->
          try do
            Agent.update(Interrupt, fn
              %{watcher: watcher} when is_pid(watcher) ->
                Process.exit(watcher, :kill)
                nil

              _ ->
                nil
            end)
          catch
            :exit, _ -> :ok
          end

        _ ->
          :ok
      end
    end)

    :ok
  end

  test "resume/0 is idempotent and does not spawn a second watcher" do
    test_pid = self()

    watcher_fn = fn _session_pid ->
      send(test_pid, {:watcher_started, self()})
      Process.sleep(:infinity)
    end

    Agent.update(Interrupt, fn _ ->
      %{session_pid: self(), paused: true, watcher_fn: watcher_fn}
    end)

    assert :ok = Interrupt.resume()
    assert_receive {:watcher_started, watcher_pid}, 500
    assert Process.alive?(watcher_pid)

    # Calling resume/0 again while already active must not spawn a second watcher.
    assert :ok = Interrupt.resume()
    refute_receive {:watcher_started, _}, 50
    assert Agent.get(Interrupt, & &1).watcher == watcher_pid
  end

  test "concurrent resume/0 calls spawn only a single watcher" do
    test_pid = self()

    watcher_fn = fn _session_pid ->
      send(test_pid, {:watcher_started, self()})
      Process.sleep(:infinity)
    end

    Agent.update(Interrupt, fn _ ->
      %{session_pid: self(), paused: true, watcher_fn: watcher_fn}
    end)

    tasks = for _ <- 1..8, do: Task.async(fn -> Interrupt.resume() end)
    Enum.each(tasks, &Task.await/1)

    assert_receive {:watcher_started, watcher_pid}, 500
    refute_receive {:watcher_started, _}, 50
    assert Process.alive?(watcher_pid)
  end

  test "pause/0 from a different process kills the watcher immediately without waiting 500ms" do
    watcher = spawn(fn -> Process.sleep(:infinity) end)

    Agent.update(Interrupt, fn _ ->
      %{watcher: watcher, session_pid: self()}
    end)

    {elapsed_us, result} =
      :timer.tc(fn ->
        Task.async(fn -> Interrupt.pause() end) |> Task.await()
      end)

    assert result == :ok
    refute Process.alive?(watcher)
    assert elapsed_us < 250_000
    assert %{paused: true} = Agent.get(Interrupt, & &1)
  end

  test "pause/0 returns immediately even when Interrupt has a non-:group group_leader" do
    # Simulate `Interrupt` having been started by a supervised process whose
    # group_leader is `:application_master` (which ignores `:sys` messages).
    non_sys_gl = spawn(fn -> Process.sleep(:infinity) end)
    interrupt_pid = Process.whereis(Interrupt)
    original_gl = Process.info(interrupt_pid, :group_leader) |> elem(1)
    Process.group_leader(interrupt_pid, non_sys_gl)

    on_exit(fn ->
      if Process.alive?(interrupt_pid), do: Process.group_leader(interrupt_pid, original_gl)
      Process.exit(non_sys_gl, :kill)
    end)

    watcher = spawn(fn -> Process.sleep(:infinity) end)

    Agent.update(Interrupt, fn _ ->
      %{watcher: watcher, session_pid: self()}
    end)

    {elapsed_us, result} =
      :timer.tc(fn ->
        Task.async(fn -> Interrupt.pause() end) |> Task.await()
      end)

    assert result == :ok
    refute Process.alive?(watcher)
    assert elapsed_us < 250_000
    assert %{paused: true} = Agent.get(Interrupt, & &1)
  end
end
