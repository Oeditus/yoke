defmodule Yoke.Integration.KeyringTest do
  use ExUnit.Case, async: true

  alias Yoke.Integration.Keyring

  test "Linux secret-tool backend stores, looks up, and deletes secrets" do
    {:ok, store} = Agent.start_link(fn -> %{} end)

    runner = fn "secret-tool", args, opts ->
      case args do
        ["store", _label, "service", "yoke", "integration", id, "key", k] ->
          Agent.update(store, &Map.put(&1, {id, k}, opts[:input]))
          {"", 0}

        ["lookup", "service", "yoke", "integration", id, "key", k] ->
          case Agent.get(store, &Map.get(&1, {id, k})) do
            nil -> {"", 1}
            val -> {val <> "\n", 0}
          end

        ["clear", "service", "yoke", "integration", id, "key", k] ->
          Agent.update(store, &Map.delete(&1, {id, k}))
          {"", 0}
      end
    end

    opts = [backend: :secret_tool, runner: runner]

    assert :ok = Keyring.put("figma", "access_token", "figd_linux_123", opts)
    assert {:ok, "figd_linux_123"} = Keyring.get("figma", "access_token", opts)
    assert :ok = Keyring.delete("figma", "access_token", opts)
    assert :error = Keyring.get("figma", "access_token", opts)
  end

  test "macOS Keychain backend stores, looks up, and deletes secrets" do
    {:ok, store} = Agent.start_link(fn -> %{} end)

    runner = fn "security", args, _opts ->
      case args do
        ["add-generic-password", "-U", "-s", svc, "-a", acct, "-w", val] ->
          Agent.update(store, &Map.put(&1, {svc, acct}, val))
          {"", 0}

        ["find-generic-password", "-s", svc, "-a", acct, "-w"] ->
          case Agent.get(store, &Map.get(&1, {svc, acct})) do
            nil -> {"The specified item could not be found", 44}
            val -> {val <> "\n", 0}
          end

        ["delete-generic-password", "-s", svc, "-a", acct] ->
          Agent.update(store, &Map.delete(&1, {svc, acct}))
          {"", 0}
      end
    end

    opts = [backend: :keychain, runner: runner]

    assert :ok = Keyring.put("gdrive", "client_secret", "gsec_mac_456", opts)
    assert {:ok, "gsec_mac_456"} = Keyring.get("gdrive", "client_secret", opts)
    assert :ok = Keyring.delete("gdrive", "client_secret", opts)
    assert :error = Keyring.get("gdrive", "client_secret", opts)
  end

  test "returns clear error when no keyring backend is available" do
    assert {:error, msg} = Keyring.put("figma", "tok", "val", backend: :none)
    assert msg =~ "No OS keyring backend available"
    assert :error = Keyring.get("figma", "tok", backend: :none)
    assert :ok = Keyring.delete("figma", "tok", backend: :none)
  end
end
