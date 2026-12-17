defmodule Yoke.Integration.Keyring do
  @moduledoc """
  OS keyring backend for integration secrets.

  Supports:

    * **Linux** via `secret-tool` (`libsecret` / GNOME Keyring / KWallet)
    * **macOS** via `security` (macOS Keychain)

  All functions accept an optional `:backend` (`:secret_tool | :keychain | :none`)
  and `:runner` (`(cmd, args, opts) -> {output, exit_code}`) so tests can exercise
  both OS backends deterministically without touching the host keyring.
  """

  @type backend :: :secret_tool | :keychain | :none

  @doc "Detects the available OS keyring backend on the current machine."
  @spec detect_backend() :: backend()
  def detect_backend do
    case Application.get_env(:yoke, :keyring_backend) do
      b when b in [:secret_tool, :keychain, :none] ->
        b

      _ ->
        cond do
          match?({:unix, :darwin}, :os.type()) and is_binary(System.find_executable("security")) ->
            :keychain

          match?({:unix, _}, :os.type()) and is_binary(System.find_executable("secret-tool")) ->
            :secret_tool

          true ->
            :none
        end
    end
  end

  @doc "Returns true when a supported OS keyring backend is available."
  @spec available?() :: boolean()
  def available?, do: detect_backend() != :none

  @doc "Stores `value` in the OS keyring under `(integration_id, key)`."
  @spec put(String.t(), String.t(), String.t(), keyword()) :: :ok | {:error, String.t()}
  def put(integration_id, key, value, opts \\ [])
      when is_binary(integration_id) and is_binary(key) and is_binary(value) do
    backend = Keyword.get_lazy(opts, :backend, &detect_backend/0)
    runner = Keyword.get(opts, :runner, &default_runner/3)

    case backend do
      :secret_tool ->
        args = [
          "store",
          "--label=Yoke: #{integration_id}.#{key}",
          "service",
          "yoke",
          "integration",
          integration_id,
          "key",
          key
        ]

        # Pass secret on stdin via a port/temp-free helper or runner
        case run_with_stdin(runner, "secret-tool", args, value) do
          {_out, 0} -> :ok
          {out, code} -> {:error, "secret-tool store failed (exit #{code}): #{String.trim(out)}"}
        end

      :keychain ->
        args = [
          "add-generic-password",
          "-U",
          "-s",
          "yoke:#{integration_id}",
          "-a",
          key,
          "-w",
          value
        ]

        case runner.("security", args, stderr_to_stdout: true) do
          {_out, 0} ->
            :ok

          {out, code} ->
            {:error, "macOS Keychain store failed (exit #{code}): #{String.trim(out)}"}
        end

      :none ->
        {:error,
         "No OS keyring backend available (install `secret-tool` on Linux or use macOS Keychain)"}
    end
  end

  @doc "Looks up `(integration_id, key)` from the OS keyring."
  @spec get(String.t(), String.t(), keyword()) :: {:ok, String.t()} | :error
  def get(integration_id, key, opts \\ [])
      when is_binary(integration_id) and is_binary(key) do
    backend = Keyword.get_lazy(opts, :backend, &detect_backend/0)
    runner = Keyword.get(opts, :runner, &default_runner/3)

    case backend do
      :secret_tool ->
        args = ["lookup", "service", "yoke", "integration", integration_id, "key", key]

        case runner.("secret-tool", args, stderr_to_stdout: true) do
          {out, 0} ->
            trimmed = String.trim(out)
            if trimmed == "", do: :error, else: {:ok, trimmed}

          _ ->
            :error
        end

      :keychain ->
        args = ["find-generic-password", "-s", "yoke:#{integration_id}", "-a", key, "-w"]

        case runner.("security", args, stderr_to_stdout: true) do
          {out, 0} ->
            trimmed = String.trim(out)
            if trimmed == "", do: :error, else: {:ok, trimmed}

          _ ->
            :error
        end

      :none ->
        :error
    end
  rescue
    _ -> :error
  end

  @doc "Deletes `(integration_id, key)` from the OS keyring."
  @spec delete(String.t(), String.t(), keyword()) :: :ok | {:error, String.t()}
  def delete(integration_id, key, opts \\ [])
      when is_binary(integration_id) and is_binary(key) do
    backend = Keyword.get_lazy(opts, :backend, &detect_backend/0)
    runner = Keyword.get(opts, :runner, &default_runner/3)

    case backend do
      :secret_tool ->
        args = ["clear", "service", "yoke", "integration", integration_id, "key", key]

        case runner.("secret-tool", args, stderr_to_stdout: true) do
          {_out, 0} -> :ok
          {out, code} -> {:error, "secret-tool clear failed (exit #{code}): #{String.trim(out)}"}
        end

      :keychain ->
        args = ["delete-generic-password", "-s", "yoke:#{integration_id}", "-a", key]

        case runner.("security", args, stderr_to_stdout: true) do
          {_out, 0} ->
            :ok

          {out, code} ->
            {:error, "macOS Keychain delete failed (exit #{code}): #{String.trim(out)}"}
        end

      :none ->
        :ok
    end
  end

  # ---------------------------------------------------------------------
  # Internals
  # ---------------------------------------------------------------------

  defp default_runner(cmd, args, opts) do
    System.cmd(cmd, args, opts)
  end

  defp run_with_stdin(runner, cmd, args, stdin_data) do
    if runner == (&default_runner/3) do
      # Use Port to stream secret directly to stdin without touching disk or shell
      exec = System.find_executable(cmd)

      if exec do
        port =
          Port.open({:spawn_executable, exec}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: args
          ])

        Port.command(port, stdin_data)
        Port.close(port)
        collect_port_output(port, [])
      else
        {"#{cmd} not found in PATH", 127}
      end
    else
      runner.(cmd, args, input: stdin_data, stderr_to_stdout: true)
    end
  end

  defp collect_port_output(port, acc) do
    receive do
      {^port, {:data, chunk}} -> collect_port_output(port, [chunk | acc])
      {^port, {:exit_status, code}} -> {acc |> Enum.reverse() |> IO.iodata_to_binary(), code}
    after
      5_000 -> {acc |> Enum.reverse() |> IO.iodata_to_binary(), 0}
    end
  end
end
