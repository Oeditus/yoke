defmodule Yoke.Integration.OAuthTest do
  use ExUnit.Case, async: false

  alias Yoke.Integration.Credentials
  alias Yoke.Integration.OAuth
  alias Yoke.Json

  setup do
    tmp = Path.join(System.tmp_dir!(), "yoke_oauth_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    prev_dir = Application.get_env(:yoke, :tokens_dir)
    Application.put_env(:yoke, :tokens_dir, tmp)
    Credentials.clear_secrets()

    on_exit(fn ->
      if prev_dir,
        do: Application.put_env(:yoke, :tokens_dir, prev_dir),
        else: Application.delete_env(:yoke, :tokens_dir)

      Credentials.clear_secrets()
      File.rm_rf!(tmp)
    end)

    {:ok, tmp: tmp}
  end

  test "saves tokens with 0600 permissions, detects expiry, and auto-refreshes" do
    past = System.system_time(:second) - 300

    assert {:ok, path} =
             OAuth.save_tokens("gdrive", %{
               "access_token" => "old_expired_token_123",
               "refresh_token" => "refresh_tok_abc",
               "expires_at" => past
             })

    {:ok, %{mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o600
    assert OAuth.expired?(%{"access_token" => "old", "expires_at" => past})

    plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)
      assert params["grant_type"] == "refresh_token"
      assert params["refresh_token"] == "refresh_tok_abc"
      assert params["client_id"] == "cid_123"

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Json.encode!(%{"access_token" => "fresh_access_token_789", "expires_in" => 3600})
      )
    end

    assert {:ok, "fresh_access_token_789"} =
             OAuth.get_valid_access_token("gdrive",
               token_url: "https://oauth2.googleapis.com/token",
               client_id: "cid_123",
               client_secret: "csec_456",
               req_plug: plug
             )

    # Subsequent call uses cached token without hitting the network
    assert {:ok, "fresh_access_token_789"} = OAuth.get_valid_access_token("gdrive", [])
    assert Credentials.redact("Bearer fresh_access_token_789") == "Bearer [REDACTED]"
  end

  test "authorize_loopback validates CSRF state, exchanges code, and persists tokens" do
    token_plug = fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(body)
      assert params["grant_type"] == "authorization_code"
      assert params["code"] == "auth_code_xyz"

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Json.encode!(%{
          "access_token" => "loopback_access_token_555",
          "refresh_token" => "loopback_refresh_555",
          "expires_in" => 3600
        })
      )
    end

    # Simulate the browser following the redirect_uri back to our loopback server
    on_url = fn url ->
      uri = URI.parse(url)
      query = URI.decode_query(uri.query)
      callback_url = "#{query["redirect_uri"]}?code=auth_code_xyz&state=#{query["state"]}"
      {:ok, resp} = Req.get(callback_url, retry: false)
      assert resp.status == 200
    end

    assert {:ok, tokens} =
             OAuth.authorize_loopback("gdrive",
               authorize_url: "https://accounts.google.com/o/oauth2/v2/auth",
               token_url: "https://oauth2.googleapis.com/token",
               client_id: "cid_loop",
               client_secret: "csec_loop",
               scopes: ["https://www.googleapis.com/auth/drive"],
               open_browser: false,
               io_fn: fn _ -> :ok end,
               on_url: on_url,
               req_plug: token_plug,
               timeout_ms: 5_000
             )

    assert tokens["access_token"] == "loopback_access_token_555"
    assert tokens["refresh_token"] == "loopback_refresh_555"
    assert {:ok, loaded} = OAuth.load_tokens("gdrive")
    assert loaded["access_token"] == "loopback_access_token_555"
  end
end
