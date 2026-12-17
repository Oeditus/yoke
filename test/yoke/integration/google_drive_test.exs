defmodule Yoke.Integration.GoogleDriveTest do
  use ExUnit.Case, async: true

  alias Yoke.Integration.Builtins.GoogleDrive
  alias Yoke.Json

  defp stub_plug(handler) do
    fn conn ->
      {status, content_type, body} = handler.(conn)
      encoded = if is_binary(body), do: body, else: Json.encode!(body)

      conn
      |> Plug.Conn.put_resp_content_type(content_type)
      |> Plug.Conn.send_resp(status, encoded)
    end
  end

  defp init_gdrive(handler, extra_creds \\ %{}, extra_opts \\ %{}) do
    creds = Map.merge(%{"access_token" => "ya29.test_drive_token_123"}, extra_creds)
    opts = Map.merge(%{"req_plug" => stub_plug(handler)}, extra_opts)

    GoogleDrive.init(%{
      id: "gdrive",
      credentials: creds,
      options: opts,
      cwd: "."
    })
  end

  test "exposes 4 read-only tools and 1 write tool with proper metadata" do
    {:ok, state} = init_gdrive(fn _ -> {200, "application/json", %{}} end)
    by_name = Map.new(GoogleDrive.tools(state), &{&1.name, &1})

    assert by_name["gdrive_search"].read_only == true
    assert by_name["gdrive_list_folder"].read_only == true
    assert by_name["gdrive_get_file_metadata"].read_only == true
    assert by_name["gdrive_read_file"].read_only == true
    assert by_name["gdrive_upload_file"].read_only == false
  end

  test "health_check authenticates with Bearer token and formats user info" do
    {:ok, state} =
      init_gdrive(fn conn ->
        assert conn.request_path == "/drive/v3/about"

        assert Plug.Conn.get_req_header(conn, "authorization") == [
                 "Bearer ya29.test_drive_token_123"
               ]

        {200, "application/json",
         %{"user" => %{"displayName" => "Ada Lovelace", "emailAddress" => "ada@example.com"}}}
      end)

    assert {:ok, "Authenticated to Google Drive as Ada Lovelace (ada@example.com)"} =
             GoogleDrive.health_check(state)
  end

  test "gdrive_search and gdrive_list_folder query Drive API v3" do
    {:ok, state} =
      init_gdrive(fn conn ->
        assert conn.request_path == "/drive/v3/files"
        params = URI.decode_query(conn.query_string)
        assert params["q"] =~ "Spec"

        {200, "application/json",
         %{
           "files" => [
             %{
               "id" => "file_1",
               "name" => "Design Spec",
               "mimeType" => "application/vnd.google-apps.document"
             }
           ]
         }}
      end)

    tool = Enum.find(GoogleDrive.tools(state), &(&1.name == "gdrive_search"))
    assert {:ok, json} = tool.execute.(%{"name" => "Spec"})
    assert json =~ "Design Spec"
  end

  test "gdrive_read_file auto-exports Google Docs and downloads regular files" do
    {:ok, state} =
      init_gdrive(fn conn ->
        case {conn.request_path, conn.query_string} do
          {"/drive/v3/files/doc_1", "fields=id%2Cname%2CmimeType"} ->
            {200, "application/json",
             %{
               "id" => "doc_1",
               "name" => "PRD",
               "mimeType" => "application/vnd.google-apps.document"
             }}

          {"/drive/v3/files/doc_1/export", "mimeType=text%2Fplain"} ->
            {200, "text/plain", "Exported Google Doc contents"}

          {"/drive/v3/files/txt_1", "fields=id%2Cname%2CmimeType"} ->
            {200, "application/json",
             %{"id" => "txt_1", "name" => "notes.md", "mimeType" => "text/markdown"}}

          {"/drive/v3/files/txt_1", "alt=media"} ->
            {200, "text/markdown", "# Raw markdown file"}
        end
      end)

    read_tool = Enum.find(GoogleDrive.tools(state), &(&1.name == "gdrive_read_file"))
    assert {:ok, "Exported Google Doc contents"} = read_tool.execute.(%{"file_id" => "doc_1"})
    assert {:ok, "# Raw markdown file"} = read_tool.execute.(%{"file_id" => "txt_1"})
  end

  test "gdrive_upload_file posts multipart metadata + content" do
    {:ok, state} =
      init_gdrive(fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/upload/drive/v3/files"
        {:ok, body, _conn} = Plug.Conn.read_body(conn)
        assert body =~ "report.md"
        assert body =~ "Hello Drive"

        {200, "application/json", %{"id" => "new_file_99", "name" => "report.md"}}
      end)

    upload_tool = Enum.find(GoogleDrive.tools(state), &(&1.name == "gdrive_upload_file"))

    assert {:ok, json} =
             upload_tool.execute.(%{"name" => "report.md", "content" => "Hello Drive"})

    assert json =~ "new_file_99"
  end

  test "service account JSON signs RS256 JWT and exchanges for access token" do
    # Generate an ephemeral RSA private key in memory using Erlang :public_key
    rsa_key = :public_key.generate_key({:rsa, 2048, 65_537})
    pem_entry = :public_key.pem_entry_encode(:RSAPrivateKey, rsa_key)
    pem_str = :public_key.pem_encode([pem_entry])

    sa_json =
      Json.encode!(%{
        "client_email" => "yoke-bot@test-proj.iam.gserviceaccount.com",
        "private_key" => pem_str
      })

    handler = fn conn ->
      case conn.request_path do
        "/token" ->
          {:ok, body, _} = Plug.Conn.read_body(conn)
          params = URI.decode_query(body)
          assert params["grant_type"] == "urn:ietf:params:oauth:grant-type:jwt-bearer"
          assert length(String.split(params["assertion"], ".")) == 3
          {200, "application/json", %{"access_token" => "sa_exchanged_token_777"}}

        "/drive/v3/about" ->
          assert Plug.Conn.get_req_header(conn, "authorization") == [
                   "Bearer sa_exchanged_token_777"
                 ]

          {200, "application/json",
           %{"user" => %{"emailAddress" => "yoke-bot@test-proj.iam.gserviceaccount.com"}}}
      end
    end

    assert {:ok, state} =
             GoogleDrive.init(%{
               id: "gdrive",
               credentials: %{"service_account_json" => sa_json},
               options: %{
                 "token_url" => "https://oauth2.googleapis.com/token",
                 "req_plug" => stub_plug(handler)
               },
               cwd: "."
             })

    assert {:ok, msg} = GoogleDrive.health_check(state)
    assert msg =~ "yoke-bot@test-proj.iam.gserviceaccount.com"
  end
end
