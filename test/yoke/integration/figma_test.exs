defmodule Yoke.Integration.FigmaTest do
  use ExUnit.Case, async: true

  alias Yoke.Integration.Builtins.Figma

  defp stub_plug(handler) do
    fn conn ->
      {status, body} = handler.(conn)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Yoke.Json.encode!(body))
    end
  end

  defp init_figma(handler, extra_opts \\ %{}) do
    opts = Map.merge(%{"req_plug" => stub_plug(handler)}, extra_opts)

    Figma.init(%{
      id: "figma",
      credentials: %{"access_token" => "figd_test_token_123456"},
      options: opts,
      cwd: "."
    })
  end

  test "normalize_file_key extracts keys from raw keys and Figma URLs" do
    assert Figma.normalize_file_key("abc123XYZ") == "abc123XYZ"

    assert Figma.normalize_file_key("https://www.figma.com/design/abc123XYZ/My-App?node-id=1-2") ==
             "abc123XYZ"

    assert Figma.normalize_file_key("https://www.figma.com/file/def456/Legacy") == "def456"
    assert Figma.normalize_file_key("https://www.figma.com/board/ghi789/FigJam") == "ghi789"
    assert Figma.normalize_file_key("") == nil
    assert Figma.normalize_file_key(nil) == nil
  end

  test "health_check authenticates with X-Figma-Token header" do
    {:ok, state} =
      init_figma(fn conn ->
        assert conn.request_path == "/v1/me"
        assert Plug.Conn.get_req_header(conn, "x-figma-token") == ["figd_test_token_123456"]
        {200, %{"handle" => "alice", "email" => "alice@example.com"}}
      end)

    assert {:ok, "Authenticated to Figma as alice (alice@example.com)"} =
             Figma.health_check(state)
  end

  test "exposes 4 read-only tools and 1 write tool with proper metadata" do
    {:ok, state} = init_figma(fn _ -> {200, %{}} end)
    tools = Figma.tools(state)
    by_name = Map.new(tools, &{&1.name, &1})

    assert by_name["figma_get_file"].read_only == true
    assert by_name["figma_get_nodes"].read_only == true
    assert by_name["figma_get_images"].read_only == true
    assert by_name["figma_get_comments"].read_only == true
    assert by_name["figma_post_comment"].read_only == false
  end

  test "figma_get_file uses default_file_key and parses URLs" do
    {:ok, state} =
      init_figma(
        fn conn ->
          assert conn.request_path == "/v1/files/KEY999"
          assert conn.query_string == "depth=2"
          {200, %{"name" => "Design System", "document" => %{"id" => "0:0"}}}
        end,
        %{"default_file_key" => "https://www.figma.com/design/KEY999/Design-System"}
      )

    tool = Enum.find(Figma.tools(state), &(&1.name == "figma_get_file"))
    assert {:ok, json} = tool.execute.(%{"depth" => 2})
    assert json =~ "Design System"
  end

  test "figma_post_comment sends POST payload and surfaces API errors cleanly" do
    {:ok, state} =
      init_figma(fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/v1/files/F123/comments"
        {403, %{"err" => "Invalid token"}}
      end)

    tool = Enum.find(Figma.tools(state), &(&1.name == "figma_post_comment"))
    assert {:error, msg} = tool.execute.(%{"file_key" => "F123", "message" => "Looks great!"})
    assert msg =~ "HTTP 403"
    assert msg =~ "Invalid token"
  end
end
