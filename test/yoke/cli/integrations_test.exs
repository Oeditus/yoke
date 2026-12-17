defmodule Yoke.CLI.IntegrationsTest do
  use ExUnit.Case, async: false
  @moduletag :app

  alias Yoke.CLI.Integrations
  alias Yoke.Integration.Credentials
  alias Yoke.Integration.Manager
  alias Yoke.Plugin.Loader, as: PluginLoader

  setup do
    tmp = Path.join(System.tmp_dir!(), "yoke_cli_int_#{System.unique_integer([:positive])}")
    global_dir = Path.join(tmp, "global_home/.yoke")
    project_dir = Path.join(tmp, "project")
    File.mkdir_p!(Path.join(global_dir, "integrations"))
    File.mkdir_p!(project_dir)

    prev_cfg = Application.get_env(:yoke, :global_config_path)
    prev_creds = Application.get_env(:yoke, :global_credentials_path)
    prev_int_dir = Application.get_env(:yoke, :global_integrations_dir)

    Application.put_env(:yoke, :global_config_path, Path.join(global_dir, "config.json"))

    Application.put_env(
      :yoke,
      :global_credentials_path,
      Path.join(global_dir, "credentials.json")
    )

    Application.put_env(:yoke, :global_integrations_dir, Path.join(global_dir, "integrations"))
    Credentials.clear_secrets()

    {:ok, mgr} = Manager.start_link(name: nil, cwd: project_dir, auto_load: false)

    on_exit(fn ->
      if Process.alive?(mgr), do: GenServer.stop(mgr)
      PluginLoader.unregister_tool_set("integration:cli_demo")
      restore_env(:global_config_path, prev_cfg)
      restore_env(:global_credentials_path, prev_creds)
      restore_env(:global_integrations_dir, prev_int_dir)
      Credentials.clear_secrets()
      File.rm_rf!(tmp)
    end)

    {:ok, tmp: tmp, mgr: mgr, project_dir: project_dir}
  end

  defp restore_env(key, nil), do: Application.delete_env(:yoke, key)
  defp restore_env(key, val), do: Application.put_env(:yoke, key, val)

  test "full /integrations lifecycle: list, add (with prompt), test, disable, enable, remove", %{
    tmp: tmp,
    mgr: mgr,
    project_dir: project_dir
  } do
    mod_path = Path.join(tmp, "cli_demo.exs")

    File.write!(mod_path, """
    defmodule CliDemoIntegration do
      @behaviour Yoke.Integration.Behaviour
      def id, do: "cli_demo"
      def description, do: "CLI demo integration"
      def config_schema, do: %{credentials: [%{key: "token", env: nil, secret: true, required: true}]}
      def init(%{credentials: %{"token" => t}}), do: {:ok, %{token: t}}
      def health_check(_), do: {:ok, "CLI Demo OK"}
      def tools(_), do: [
        %{name: "cli_demo_ping", description: "Ping", read_only: true, parameters: %{type: "object", properties: %{}, required: []}, execute: fn _ -> {:ok, "pong"} end}
      ]
    end
    """)

    {:ok, log_agent} = Agent.start_link(fn -> [] end)
    io_fn = fn line -> Agent.update(log_agent, &[line | &1]) end
    prompt_fn = fn _prompt -> "demo_token_xyz123\n" end

    opts = [cwd: project_dir, server: mgr, io_fn: io_fn, prompt_fn: prompt_fn]

    assert :ok = Integrations.handle("list", opts)
    assert :ok = Integrations.handle("add cli_demo #{mod_path} --project", opts)
    assert :ok = Integrations.handle("test cli_demo", opts)
    assert :ok = Integrations.handle("disable cli_demo --project", opts)
    assert :ok = Integrations.handle("enable cli_demo --project", opts)
    assert :ok = Integrations.handle("reload cli_demo", opts)
    assert :ok = Integrations.handle("remove cli_demo --project --delete-credentials", opts)

    output = Agent.get(log_agent, &Enum.reverse/1) |> Enum.join("\n")
    assert output =~ "cli_demo_ping"
    assert output =~ "CLI Demo OK"
    assert output =~ "Disabled integration 'cli_demo'"
    assert output =~ "Enabled integration 'cli_demo'"
    assert output =~ "Removed integration 'cli_demo'"
  end
end
