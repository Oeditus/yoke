defmodule Yoke.MCP.HTTPClientTest do
  use ExUnit.Case, async: false
  @moduletag :app

  alias Yoke.Hands.Executor
  alias Yoke.Integration.Credentials
  alias Yoke.Integration.Manager
  alias Yoke.Json
  alias Yoke.MCP.HTTPClient
  alias Yoke.Plugin.Loader, as: PluginLoader

  defp mcp_stub_plug(mode) do
    fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      req = Json.decode!(raw_body)
      auth = Plug.Conn.get_req_header(conn, "authorization")
      session_hdr = Plug.Conn.get_req_header(conn, "mcp-session-id")

      {status, resp_headers, body} =
        case req["method"] do
          "initialize" ->
            assert auth == ["Bearer mcp_secret_token_999"]

            {200, [{"mcp-session-id", "sess-abc-123"}],
             %{
               "jsonrpc" => "2.0",
               "id" => req["id"],
               "result" => %{
                 "protocolVersion" => "2025-03-26",
                 "serverInfo" => %{"name" => "StubRemoteMCP", "version" => "1.0.0"}
               }
             }}

          "notifications/initialized" ->
            {202, [], %{}}

          "tools/list" ->
            assert session_hdr == ["sess-abc-123"]

            {200, [],
             %{
               "jsonrpc" => "2.0",
               "id" => req["id"],
               "result" => %{
                 "tools" => [
                   %{
                     "name" => "search_issues",
                     "description" => "Search issues",
                     "annotations" => %{"readOnlyHint" => true},
                     "inputSchema" => %{
                       "type" => "object",
                       "properties" => %{"q" => %{"type" => "string"}},
                       "required" => ["q"]
                     }
                   },
                   %{
                     "name" => "create_issue",
                     "description" => "Create an issue",
                     "annotations" => %{"readOnlyHint" => false},
                     "inputSchema" => %{
                       "type" => "object",
                       "properties" => %{"title" => %{"type" => "string"}},
                       "required" => ["title"]
                     }
                   }
                 ]
               }
             }}

          "tools/call" ->
            assert session_hdr == ["sess-abc-123"]
            q = get_in(req, ["params", "arguments", "q"]) || "none"

            {200, [],
             %{
               "jsonrpc" => "2.0",
               "id" => req["id"],
               "result" => %{
                 "content" => [
                   %{"type" => "text", "text" => "found:#{q} tok=mcp_secret_token_999"}
                 ]
               }
             }}

          "ping" ->
            {200, [], %{"jsonrpc" => "2.0", "id" => req["id"], "result" => %{}}}
        end

      conn =
        Enum.reduce(resp_headers, conn, fn {k, v}, c ->
          Plug.Conn.put_resp_header(c, k, v)
        end)

      if mode == :sse and status == 200 do
        sse_body = "event: message\ndata: #{Json.encode!(body)}\n\n"

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(status, sse_body)
      else
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, Json.encode!(body))
      end
    end
  end

  setup do
    Credentials.clear_secrets()
    on_exit(fn -> Credentials.clear_secrets() end)
    :ok
  end

  test "connects, tracks mcp-session-id, lists tools, calls tools, and pings over JSON" do
    env_var = "YOKE_MCP_TEST_TOK_#{System.unique_integer([:positive])}"
    System.put_env(env_var, "mcp_secret_token_999")
    on_exit(fn -> System.delete_env(env_var) end)

    assert {:ok, client} =
             HTTPClient.connect("https://mcp.example.com/mcp",
               headers: %{"Authorization" => "Bearer ${env:#{env_var}}"},
               req_plug: mcp_stub_plug(:json)
             )

    assert client.session_id == "sess-abc-123"
    assert client.server_info["name"] == "StubRemoteMCP"

    assert {:ok, tools, client} = HTTPClient.list_tools(client)
    assert length(tools) == 2

    assert {:ok, text} = HTTPClient.call_tool(client, "search_issues", %{"q" => "bug"})
    assert text =~ "found:bug"

    assert {:ok, ping_msg} = HTTPClient.ping(client)
    assert ping_msg =~ "responded to ping"

    # Secret header token was registered for redaction
    assert Credentials.redact(text) == "found:bug tok=[REDACTED]"
  end

  test "parses Streamable HTTP text/event-stream (SSE) responses" do
    assert {:ok, client} =
             HTTPClient.connect("https://mcp.example.com/mcp",
               headers: %{"Authorization" => "Bearer mcp_secret_token_999"},
               req_plug: mcp_stub_plug(:sse)
             )

    assert {:ok, tools, client} = HTTPClient.list_tools(client)
    assert Enum.map(tools, & &1["name"]) == ["search_issues", "create_issue"]
    assert {:ok, text} = HTTPClient.call_tool(client, "search_issues", %{"q" => "sse"})
    assert text =~ "found:sse"
  end

  test "Manager registers mcp_http integration tools with readOnlyHint and redacts secrets" do
    tmp = Path.join(System.tmp_dir!(), "yoke_mcp_http_mgr_#{System.unique_integer([:positive])}")
    global_dir = Path.join(tmp, "home/.yoke")
    project_dir = Path.join(tmp, "project")
    File.mkdir_p!(Path.join(global_dir, "integrations"))
    File.mkdir_p!(project_dir)

    prev_cfg = Application.get_env(:yoke, :global_config_path)
    prev_creds = Application.get_env(:yoke, :global_credentials_path)
    prev_int_dir = Application.get_env(:yoke, :global_integrations_dir)
    prev_plug = Application.get_env(:yoke, :mcp_http_test_plug)

    Application.put_env(:yoke, :global_config_path, Path.join(global_dir, "config.json"))

    Application.put_env(
      :yoke,
      :global_credentials_path,
      Path.join(global_dir, "credentials.json")
    )

    Application.put_env(:yoke, :global_integrations_dir, Path.join(global_dir, "integrations"))
    Application.put_env(:yoke, :mcp_http_test_plug, mcp_stub_plug(:json))

    {:ok, mgr} = Manager.start_link(name: nil, cwd: project_dir, auto_load: false)

    on_exit(fn ->
      if Process.alive?(mgr), do: GenServer.stop(mgr)
      PluginLoader.unregister_tool_set("integration:linear")
      restore_env(:global_config_path, prev_cfg)
      restore_env(:global_credentials_path, prev_creds)
      restore_env(:global_integrations_dir, prev_int_dir)
      restore_env(:mcp_http_test_plug, prev_plug)
      File.rm_rf!(tmp)
    end)

    assert {:ok, entry} =
             Manager.add("linear", "https://mcp.linear.app/mcp",
               scope: :project,
               cwd: project_dir,
               credentials: %{"bearer_token" => "mcp_secret_token_999"},
               server: mgr
             )

    assert entry.status == :active
    assert "linear_search_issues" in entry.tools
    assert "linear_create_issue" in entry.tools

    assert {:ok, %{read_only: true, integration: "linear"}} =
             PluginLoader.tool_metadata("linear_search_issues")

    assert {:ok, %{read_only: false, integration: "linear"}} =
             PluginLoader.tool_metadata("linear_create_issue")

    assert {:ok, "found:login tok=[REDACTED]"} =
             Executor.execute(%Executor{mode: :local}, "linear_search_issues", %{"q" => "login"})

    assert {:ok, ping_msg} = Manager.test("linear", mgr)
    assert ping_msg =~ "responded to ping"
  end

  defp restore_env(key, nil), do: Application.delete_env(:yoke, key)
  defp restore_env(key, val), do: Application.put_env(:yoke, key, val)
end
