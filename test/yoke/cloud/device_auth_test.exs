defmodule Yoke.Cloud.DeviceAuthTest do
  use ExUnit.Case, async: true

  alias Yoke.Cloud.{Credentials, DeviceAuth}

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "yoke_creds_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    creds_path = Path.join(tmp_dir, "cloud_credentials.json")
    on_exit(fn -> File.rm_rf!(tmp_dir) end)
    {:ok, creds_path: creds_path}
  end

  describe "Credentials" do
    test "stores and retrieves tokens per normalized endpoint with 0600 perms", %{
      creds_path: creds_path
    } do
      assert :error = Credentials.get("https://cloud.example.com", credentials_path: creds_path)

      assert :ok =
               Credentials.put(
                 "https://cloud.example.com/v1/runs/",
                 %{"access_token" => "yk_cli_abc123", "role" => "owner"},
                 credentials_path: creds_path
               )

      assert {:ok, entry} =
               Credentials.get("https://cloud.example.com", credentials_path: creds_path)

      assert entry["access_token"] == "yk_cli_abc123"
      assert entry["endpoint"] == "https://cloud.example.com"

      {:ok, stat} = File.stat(creds_path)
      assert Bitwise.band(stat.mode, 0o777) == 0o600

      assert :ok = Credentials.delete("https://cloud.example.com", credentials_path: creds_path)
      assert :error = Credentials.get("https://cloud.example.com", credentials_path: creds_path)
    end
  end

  describe "DeviceAuth.login/1 and logout/1" do
    test "polls through authorization_pending and slow_down before saving token", %{
      creds_path: creds_path
    } do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      http = fn
        :post, "https://cloud.test/v1/auth/device/code", _body, _headers ->
          {:ok,
           %{
             status: 200,
             body: %{
               "device_code" => "dev-123",
               "user_code" => "ABCD-EFGH",
               "verification_uri" => "https://cloud.test/device",
               "verification_uri_complete" => "https://cloud.test/device?user_code=ABCD-EFGH",
               "expires_in" => 600,
               "interval" => 1
             }
           }}

        :post,
        "https://cloud.test/v1/auth/device/token",
        %{"device_code" => "dev-123"},
        _headers ->
          attempt = Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end)

          case attempt do
            1 ->
              {:ok, %{status: 400, body: %{"error" => "authorization_pending"}}}

            2 ->
              {:ok, %{status: 400, body: %{"error" => "slow_down", "interval" => 2}}}

            _ ->
              {:ok,
               %{
                 status: 200,
                 body: %{
                   "access_token" => "yk_cli_final_token",
                   "token_type" => "Bearer",
                   "user" => %{"id" => "u1", "email" => "dev@acme.io"},
                   "org" => %{"id" => "o1", "name" => "Acme", "slug" => "acme"},
                   "role" => "owner"
                 }
               }}
          end

        :post, "https://cloud.test/v1/auth/device/logout", _body, headers ->
          assert {"authorization", "Bearer yk_cli_final_token"} in headers
          {:ok, %{status: 200, body: %{"status" => "ok"}}}
      end

      assert {:ok, payload} =
               DeviceAuth.login(
                 url: "https://cloud.test",
                 credentials_path: creds_path,
                 open_browser: false,
                 on_prompt: fn _ -> :ok end,
                 sleep: fn _ -> :ok end,
                 http: http
               )

      assert payload["access_token"] == "yk_cli_final_token"
      assert {:ok, saved} = Credentials.get("https://cloud.test", credentials_path: creds_path)
      assert saved["access_token"] == "yk_cli_final_token"

      assert :ok =
               DeviceAuth.logout(
                 url: "https://cloud.test",
                 credentials_path: creds_path,
                 http: http
               )

      assert :error = Credentials.get("https://cloud.test", credentials_path: creds_path)
    end

    test "returns error when browser denies authorization", %{creds_path: creds_path} do
      http = fn
        :post, "https://cloud.test/v1/auth/device/code", _body, _headers ->
          {:ok,
           %{
             status: 200,
             body: %{
               "device_code" => "dev-deny",
               "user_code" => "WXYZ-2345",
               "verification_uri" => "https://cloud.test/device",
               "expires_in" => 600,
               "interval" => 1
             }
           }}

        :post, "https://cloud.test/v1/auth/device/token", _body, _headers ->
          {:ok, %{status: 400, body: %{"error" => "access_denied"}}}
      end

      assert {:error, msg} =
               DeviceAuth.login(
                 url: "https://cloud.test",
                 credentials_path: creds_path,
                 open_browser: false,
                 on_prompt: fn _ -> :ok end,
                 sleep: fn _ -> :ok end,
                 http: http
               )

      assert msg =~ "denied"
    end
  end
end
