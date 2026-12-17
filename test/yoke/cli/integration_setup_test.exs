defmodule Yoke.CLI.IntegrationSetupTest do
  use ExUnit.Case, async: false
  @moduletag :app

  alias Yoke.CLI.Integrations
  alias Yoke.Config
  alias Yoke.Integration.Credentials
  alias Yoke.Integration.Manager
  alias Yoke.Plugin.Loader, as: PluginLoader

  setup do
    tmp = Path.join(System.tmp_dir!(), "yoke_int_setup_#{System.unique_integer([:positive])}")
    global_dir = Path.join(tmp, "global_home/.yoke")
    project_dir = Path.join(tmp, "project")
    File.mkdir_p!(Path.join(global_dir, "integrations"))
    File.mkdir_p!(project_dir)

    prev_cfg = Application.get_env(:yoke, :global_config_path)
    prev_creds = Application.get_env(:yoke, :global_credentials_path)
    prev_int_dir = Application.get_env(:yoke, :global_integrations_dir)
    prev_mcp_plug = Application.get_env(:yoke, :mcp_http_test_plug)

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

      for id <- ["setup_demo", "obsidian", "gdrive", "linear", "custom_mcp"] do
        PluginLoader.unregister_tool_set("integration:" <> id)
      end

      restore_env(:global_config_path, prev_cfg)
      restore_env(:global_credentials_path, prev_creds)
      restore_env(:global_integrations_dir, prev_int_dir)
      restore_env(:mcp_http_test_plug, prev_mcp_plug)
      Credentials.clear_secrets()
      File.rm_rf!(tmp)
    end)

    {:ok, tmp: tmp, mgr: mgr, project_dir: project_dir, global_dir: global_dir}
  end

  defp restore_env(key, nil), do: Application.delete_env(:yoke, key)
  defp restore_env(key, val), do: Application.put_env(:yoke, key, val)

  defp scripted_prompt(answers) do
    {:ok, agent} = Agent.start_link(fn -> {answers, []} end)

    prompt_fn = fn prompt ->
      Agent.get_and_update(agent, fn
        {[next | rest], seen} -> {next, {rest, [prompt | seen]}}
        {[], seen} -> {:eof, {[], [prompt | seen]}}
      end)
    end

    get_prompts = fn -> Agent.get(agent, fn {_, seen} -> Enum.reverse(seen) end) end
    {prompt_fn, get_prompts}
  end

  defp capture_io do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    io_fn = fn line -> Agent.update(agent, &[line | &1]) end
    get_output = fn -> Agent.get(agent, &Enum.reverse/1) |> Enum.join("\n") end
    {io_fn, get_output}
  end

  test "guides user through custom module setup with scope, credentials, typed options, and health check",
       %{tmp: tmp, mgr: mgr, project_dir: project_dir} do
    mod_path = Path.join(tmp, "setup_demo.exs")

    File.write!(mod_path, """
    defmodule SetupDemoIntegration do
      @behaviour Yoke.Integration.Behaviour
      def id, do: "setup_demo"
      def description, do: "Setup wizard demo integration"
      def config_schema do
        %{
          credentials: [
            %{key: "api_token", env: "SETUP_DEMO_TOKEN", secret: true, required: true, doc: "Demo API token"}
          ],
          options: [
            %{key: "max_items", default: 25, doc: "Maximum items"},
            %{key: "verbose", default: false, doc: "Verbose output"},
            %{key: "tags", default: ["default"], doc: "Comma-separated tags"}
          ]
        }
      end
      def init(%{credentials: %{"api_token" => tok}, options: opts}) do
        {:ok, %{token: tok, opts: opts}}
      end
      def health_check(%{opts: opts}) do
        {:ok, "Demo healthy (max_items=\#{opts["max_items"]}, verbose=\#{opts["verbose"]})"}
      end
      def tools(_) do
        [
          %{
            name: "setup_demo_status",
            description: "Status",
            read_only: true,
            parameters: %{type: "object", properties: %{}, required: []},
            execute: fn _ -> {:ok, "ok"} end
          }
        ]
      end
    end
    """)

    {io_fn, get_output} = capture_io()

    {prompt_fn, get_prompts} =
      scripted_prompt([
        "project\n",
        "super_secret_token_999\n",
        "50\n",
        "true\n",
        "alpha, beta\n",
        "y\n"
      ])

    opts = [cwd: project_dir, server: mgr, io_fn: io_fn, prompt_fn: prompt_fn]
    assert :ok = Integrations.handle("setup #{mod_path}", opts)

    output = get_output.()
    assert output =~ "setup_demo_status"
    assert output =~ "Demo healthy (max_items=50, verbose=true)"
    refute output =~ "super_secret_token_999"

    prompts = get_prompts.()
    assert Enum.any?(prompts, &(&1 =~ "Scope"))
    assert Enum.any?(prompts, &(&1 =~ "api_token"))
    assert Enum.any?(prompts, &(&1 =~ "max_items"))
    assert Enum.any?(prompts, &(&1 =~ "health check"))

    local_cfg = Config.read_json_file(Config.local_config_path(project_dir))
    entry = get_in(local_cfg, ["integrations", "setup_demo"])
    assert entry["enabled"] == true
    assert entry["credentials"]["api_token"] == "secret:setup_demo.api_token"
    assert entry["options"]["max_items"] == 50
    assert entry["options"]["verbose"] == true
    assert entry["options"]["tags"] == ["alpha", "beta"]
  end

  test "re-running setup preserves existing secret on blank Enter without echoing it",
       %{tmp: tmp, mgr: mgr, project_dir: project_dir} do
    mod_path = Path.join(tmp, "setup_demo2.exs")

    File.write!(mod_path, """
    defmodule SetupDemoKeepIntegration do
      @behaviour Yoke.Integration.Behaviour
      def id, do: "setup_demo"
      def description, do: "Keep secret demo"
      def config_schema do
        %{
          credentials: [
            %{key: "api_token", env: nil, secret: true, required: true, doc: "Secret token"}
          ],
          options: [
            %{key: "region", default: "us-east", doc: "Region"}
          ]
        }
      end
      def init(%{credentials: %{"api_token" => tok}, options: opts}) do
        {:ok, %{token: tok, region: opts["region"]}}
      end
      def tools(_), do: []
    end
    """)

    {io1, _} = capture_io()

    {p1, _} =
      scripted_prompt([
        "initial_secret_value_abc\n",
        "eu-west\n",
        "n\n"
      ])

    assert :ok =
             Integrations.handle("setup #{mod_path} --project",
               cwd: project_dir,
               server: mgr,
               io_fn: io1,
               prompt_fn: p1
             )

    {io2, get_out2} = capture_io()

    {p2, get_prompts2} =
      scripted_prompt([
        "\n",
        "ap-south\n",
        "n\n"
      ])

    assert :ok =
             Integrations.handle("setup #{mod_path} --project",
               cwd: project_dir,
               server: mgr,
               io_fn: io2,
               prompt_fn: p2
             )

    prompts2 = get_prompts2.()
    assert Enum.any?(prompts2, &(&1 =~ "already configured; Enter to keep"))
    assert Enum.any?(prompts2, &(&1 =~ "[eu-west]"))
    refute Enum.join(prompts2, "\n") =~ "initial_secret_value_abc"
    refute get_out2.() =~ "initial_secret_value_abc"

    local_cfg = Config.read_json_file(Config.local_config_path(project_dir))
    assert get_in(local_cfg, ["integrations", "setup_demo", "options", "region"]) == "ap-south"
  end

  test "builtin obsidian setup deduplicates vault_path and skips scope prompt with --project",
       %{tmp: tmp, mgr: mgr, project_dir: project_dir} do
    vault = Path.join(tmp, "my_vault")
    File.mkdir_p!(vault)

    {io_fn, get_output} = capture_io()

    {prompt_fn, get_prompts} =
      scripted_prompt([
        vault <> "\n",
        "Daily Notes\n",
        "y\n"
      ])

    assert :ok =
             Integrations.handle("setup obsidian --project",
               cwd: project_dir,
               server: mgr,
               io_fn: io_fn,
               prompt_fn: prompt_fn
             )

    prompts = get_prompts.()
    refute Enum.any?(prompts, &(&1 =~ "Scope"))
    assert Enum.count(prompts, &(&1 =~ "vault_path")) == 1
    assert Enum.any?(prompts, &(&1 =~ "daily_notes_folder"))

    output = get_output.()
    assert output =~ "obsidian_search"
    assert output =~ "Obsidian vault ready at"
  end

  test "builtin gdrive setup supports OAuth2 auth method selection and triggers authorize_fn",
       %{mgr: mgr, project_dir: project_dir} do
    {io_fn, get_output} = capture_io()

    {prompt_fn, get_prompts} =
      scripted_prompt([
        "1\n",
        "my-client-id\n",
        "my-client-secret\n",
        "\n",
        "\n",
        "\n",
        "\n",
        "y\n",
        "n\n"
      ])

    test_pid = self()

    authorize_fn = fn mod, cwd, _opts ->
      send(test_pid, {:authorized, mod, cwd})
      {:ok, "Mock OAuth succeeded"}
    end

    assert :ok =
             Integrations.handle("setup gdrive --project",
               cwd: project_dir,
               server: mgr,
               io_fn: io_fn,
               prompt_fn: prompt_fn,
               authorize_fn: authorize_fn
             )

    assert_received {:authorized, Yoke.Integration.Builtins.GoogleDrive, ^project_dir}

    prompts = get_prompts.()
    assert Enum.any?(prompts, &(&1 =~ "Choose auth method"))
    assert Enum.any?(prompts, &(&1 =~ "client_id"))
    assert Enum.any?(prompts, &(&1 =~ "client_secret"))
    refute Enum.any?(prompts, &(&1 =~ "service_account_json"))

    assert get_output.() =~ "Mock OAuth succeeded"
  end

  test "setup with no arguments displays catalog and allows cancelling or selecting by number",
       %{tmp: tmp, mgr: mgr, project_dir: project_dir} do
    # Cancel on blank
    {io1, get_out1} = capture_io()
    {p1, _} = scripted_prompt(["\n"])

    assert :ok =
             Integrations.handle("setup",
               cwd: project_dir,
               server: mgr,
               io_fn: io1,
               prompt_fn: p1
             )

    out1 = get_out1.()
    assert out1 =~ "Integration Setup"
    assert out1 =~ "obsidian"
    assert out1 =~ "linear"
    assert out1 =~ "cancelled"

    # Select obsidian by name from catalog
    vault = Path.join(tmp, "catalog_vault")
    File.mkdir_p!(vault)

    {io2, get_out2} = capture_io()

    {p2, _} =
      scripted_prompt([
        "obsidian\n",
        "project\n",
        vault <> "\n",
        "\n",
        "n\n"
      ])

    assert :ok =
             Integrations.handle("setup",
               cwd: project_dir,
               server: mgr,
               io_fn: io2,
               prompt_fn: p2
             )

    assert get_out2.() =~ "Integration 'obsidian' (project) activated"
  end

  test "setup works for remote HTTP MCP presets with mocked plug",
       %{mgr: mgr, project_dir: project_dir} do
    Application.put_env(:yoke, :mcp_http_test_plug, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      req = Yoke.Json.decode!(body)

      resp =
        case req["method"] do
          "initialize" ->
            %{
              "jsonrpc" => "2.0",
              "id" => req["id"],
              "result" => %{
                "protocolVersion" => "2025-03-26",
                "serverInfo" => %{"name" => "Linear Mock"}
              }
            }

          "tools/list" ->
            %{
              "jsonrpc" => "2.0",
              "id" => req["id"],
              "result" => %{
                "tools" => [
                  %{
                    "name" => "list_issues",
                    "description" => "List issues",
                    "inputSchema" => %{"type" => "object", "properties" => %{}},
                    "annotations" => %{"readOnlyHint" => true}
                  }
                ]
              }
            }

          "ping" ->
            %{"jsonrpc" => "2.0", "id" => req["id"], "result" => %{}}

          _ ->
            %{"jsonrpc" => "2.0", "id" => req["id"], "result" => %{}}
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Yoke.Json.encode!(resp))
    end)

    {io_fn, get_output} = capture_io()

    {prompt_fn, _} =
      scripted_prompt([
        "lin_api_secret_token\n",
        "X-Workspace: acme\n",
        "15000\n",
        "y\n"
      ])

    assert :ok =
             Integrations.handle("setup linear --project",
               cwd: project_dir,
               server: mgr,
               io_fn: io_fn,
               prompt_fn: prompt_fn
             )

    output = get_output.()
    assert output =~ "Remote MCP integration 'linear' (project) connected"
    assert output =~ "linear_list_issues"

    local_cfg = Config.read_json_file(Config.local_config_path(project_dir))
    entry = get_in(local_cfg, ["integrations", "linear"])
    assert entry["type"] == "mcp_http"
    assert entry["headers"]["Authorization"] == "Bearer ${secret:linear.bearer_token}"
    assert entry["headers"]["X-Workspace"] == "acme"
    assert entry["options"]["timeout"] == 15_000
  end
end
