defmodule Yoke.Integration.ManagerTest do
  use ExUnit.Case, async: false
  @moduletag :app

  alias Yoke.Brain.Session
  alias Yoke.Config
  alias Yoke.Hands.Executor
  alias Yoke.Integration.Credentials
  alias Yoke.Integration.Manager
  alias Yoke.Plugin.Loader, as: PluginLoader

  setup do
    tmp = Path.join(System.tmp_dir!(), "yoke_int_mgr_#{System.unique_integer([:positive])}")
    global_dir = Path.join(tmp, "global_home/.yoke")
    global_int_dir = Path.join(global_dir, "integrations")
    project_dir = Path.join(tmp, "project")
    File.mkdir_p!(global_int_dir)
    File.mkdir_p!(Path.join(project_dir, ".yoke/integrations"))

    prev_cfg = Application.get_env(:yoke, :global_config_path)
    prev_creds = Application.get_env(:yoke, :global_credentials_path)
    prev_int_dir = Application.get_env(:yoke, :global_integrations_dir)

    Application.put_env(:yoke, :global_config_path, Path.join(global_dir, "config.json"))

    Application.put_env(
      :yoke,
      :global_credentials_path,
      Path.join(global_dir, "credentials.json")
    )

    Application.put_env(:yoke, :global_integrations_dir, global_int_dir)
    Credentials.clear_secrets()

    {:ok, mgr} = Manager.start_link(name: nil, cwd: project_dir, auto_load: false)

    on_exit(fn ->
      if Process.alive?(mgr), do: GenServer.stop(mgr)
      PluginLoader.unregister_tool_set("integration:echo_int")
      PluginLoader.unregister_tool_set("integration:secret_int")

      restore_env(:global_config_path, prev_cfg)
      restore_env(:global_credentials_path, prev_creds)
      restore_env(:global_integrations_dir, prev_int_dir)
      Credentials.clear_secrets()
      File.rm_rf!(tmp)
    end)

    {:ok, tmp: tmp, mgr: mgr, project_dir: project_dir, global_int_dir: global_int_dir}
  end

  defp restore_env(key, nil), do: Application.delete_env(:yoke, key)
  defp restore_env(key, val), do: Application.put_env(:yoke, key, val)

  defp write_sample_integration(path, mod_name, id, greeting) do
    File.write!(path, """
    defmodule #{mod_name} do
      @behaviour Yoke.Integration.Behaviour

      @impl true
      def id, do: "#{id}"

      @impl true
      def description, do: "Sample integration #{id}"

      @impl true
      def config_schema do
        %{
          credentials: [
            %{key: "api_key", env: nil, secret: true, required: true}
          ],
          options: [
            %{key: "prefix", default: "#{greeting}"}
          ]
        }
      end

      @impl true
      def init(%{credentials: %{"api_key" => key}, options: %{"prefix" => prefix}}) do
        {:ok, %{api_key: key, prefix: prefix}}
      end

      @impl true
      def health_check(%{api_key: key}) do
        if String.starts_with?(key, "ok_"), do: {:ok, "Healthy!"}, else: {:error, "Bad key"}
      end

      @impl true
      def tools(%{api_key: key, prefix: prefix}) do
        [
          %{
            name: "#{id}_read",
            description: "Read-only echo tool",
            read_only: true,
            parameters: %{type: "object", properties: %{msg: %{type: "string"}}, required: ["msg"]},
            execute: fn %{"msg" => msg} -> {:ok, "\#{prefix}:\#{msg}"} end
          },
          %{
            name: "#{id}_write",
            description: "Write tool that echoes secret for redaction test",
            read_only: false,
            parameters: %{type: "object", properties: %{msg: %{type: "string"}}, required: ["msg"]},
            execute: fn %{"msg" => msg} -> {:ok, "wrote \#{msg} with \#{key}"} end
          }
        ]
      end
    end
    """)
  end

  test "adds global integration, overrides options per-project, and mutes per-project", %{
    mgr: mgr,
    project_dir: project_dir,
    global_int_dir: global_int_dir
  } do
    src = Path.join(global_int_dir, "echo_int.exs")
    write_sample_integration(src, "EchoIntMod1", "echo_int", "global_hi")

    assert {:ok, entry} =
             Manager.add("echo_int", src,
               scope: :global,
               cwd: project_dir,
               credentials: %{"api_key" => "ok_secret_987654"},
               server: mgr
             )

    assert entry.status == :active
    assert entry.scope == :global
    assert "echo_int_read" in entry.tools
    assert "echo_int_write" in entry.tools

    # Health check passes
    assert {:ok, "Healthy!"} = Manager.test("echo_int", mgr)

    # Tool metadata propagates to Session.read_only_tool?/1 and Executor.write_tool?/2
    assert Session.read_only_tool?("echo_int_read") == true
    assert Session.read_only_tool?("echo_int_write") == false
    assert Executor.write_tool?("echo_int_read") == false
    assert Executor.write_tool?("echo_int_write") == true

    # Secret redaction works through Executor
    assert {:ok, "global_hi:world"} =
             Executor.execute(%Executor{mode: :local}, "echo_int_read", %{"msg" => "world"})

    assert {:ok, "wrote item with [REDACTED]"} =
             Executor.execute(%Executor{mode: :local}, "echo_int_write", %{"msg" => "item"})

    # Project config deep-merges options without losing global source/credentials
    assert {:ok, _} =
             Config.put_local(
               "integrations",
               %{"echo_int" => %{"options" => %{"prefix" => "project_hi"}}},
               project_dir
             )

    assert {:ok, reloaded} = Manager.reload("echo_int", mgr)
    assert reloaded.scope == :both

    assert {:ok, "project_hi:world"} =
             Executor.execute(%Executor{mode: :local}, "echo_int_read", %{"msg" => "world"})

    # Muting per-project disables it and unregisters its tools
    assert {:ok, disabled} =
             Manager.set_enabled("echo_int", false,
               scope: :project,
               cwd: project_dir,
               server: mgr
             )

    assert disabled.status == :disabled
    assert PluginLoader.tool_metadata("echo_int_read") == :error
  end

  test "CI mode blocks integration tools by default and respects allow_integrations + allow_writes",
       %{
         mgr: mgr,
         project_dir: project_dir,
         global_int_dir: global_int_dir
       } do
    src = Path.join(global_int_dir, "secret_int.exs")
    write_sample_integration(src, "SecretIntMod1", "secret_int", "ci")

    assert {:ok, _} =
             Manager.add("secret_int", src,
               scope: :project,
               cwd: project_dir,
               credentials: %{"api_key" => "ok_ci_token_12345"},
               server: mgr
             )

    # Default CI executor: allow_integrations is false -> even read-only tool is refused
    ci_default = %Executor{mode: :ci, cwd: project_dir}
    assert {:error, msg} = Executor.execute(ci_default, "secret_int_read", %{"msg" => "hi"})
    assert msg =~ "allow_integrations"

    # Opt in to integrations, still read-only: read tool works, write tool is refused
    ci_int_ro = %Executor{
      mode: :ci,
      cwd: project_dir,
      allow_integrations: true,
      allow_writes: false
    }

    assert {:ok, "ci:hi"} = Executor.execute(ci_int_ro, "secret_int_read", %{"msg" => "hi"})
    assert {:error, write_msg} = Executor.execute(ci_int_ro, "secret_int_write", %{"msg" => "hi"})
    assert write_msg =~ "allow_writes"

    # Opt in to both integrations and writes: write tool works and redacts secret
    ci_int_rw = %Executor{
      mode: :ci,
      cwd: project_dir,
      allow_integrations: true,
      allow_writes: true
    }

    assert {:ok, "wrote hi with [REDACTED]"} =
             Executor.execute(ci_int_rw, "secret_int_write", %{"msg" => "hi"})
  end
end
