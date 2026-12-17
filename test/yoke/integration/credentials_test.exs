defmodule Yoke.Integration.CredentialsTest do
  use ExUnit.Case, async: false

  alias Yoke.Integration.Credentials

  setup do
    tmp = Path.join(System.tmp_dir!(), "yoke_creds_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    global_creds = Path.join(tmp, "global_credentials.json")
    project_dir = Path.join(tmp, "project")
    File.mkdir_p!(project_dir)

    prev_global = Application.get_env(:yoke, :global_credentials_path)
    Application.put_env(:yoke, :global_credentials_path, global_creds)
    Credentials.clear_secrets()

    on_exit(fn ->
      if prev_global do
        Application.put_env(:yoke, :global_credentials_path, prev_global)
      else
        Application.delete_env(:yoke, :global_credentials_path)
      end

      Credentials.clear_secrets()
      File.rm_rf!(tmp)
    end)

    {:ok, tmp: tmp, project_dir: project_dir, global_creds: global_creds}
  end

  test "stores secrets with 0600 permissions and prefers project over global", %{
    project_dir: project_dir,
    global_creds: global_creds
  } do
    assert {:ok, ^global_creds} =
             Credentials.put("figma", "access_token", "global_secret_123", scope: :global)

    {:ok, %{mode: mode}} = File.stat(global_creds)
    assert Bitwise.band(mode, 0o777) == 0o600

    assert {:ok, "global_secret_123"} =
             Credentials.fetch_secret("figma", "access_token", project_dir)

    assert {:ok, local_path} =
             Credentials.put("figma", "access_token", "project_secret_456",
               scope: :project,
               cwd: project_dir
             )

    {:ok, %{mode: local_mode}} = File.stat(local_path)
    assert Bitwise.band(local_mode, 0o777) == 0o600

    assert {:ok, "project_secret_456"} =
             Credentials.fetch_secret("figma", "access_token", project_dir)

    assert :ok = Credentials.delete("figma", "access_token", scope: :project, cwd: project_dir)

    assert {:ok, "global_secret_123"} =
             Credentials.fetch_secret("figma", "access_token", project_dir)
  end

  test "resolves env:, secret:, file:, and inline interpolations", %{
    tmp: tmp,
    project_dir: project_dir
  } do
    env_key = "YOKE_TEST_TOKEN_#{System.unique_integer([:positive])}"
    System.put_env(env_key, "env_secret_abc")
    on_exit(fn -> System.delete_env(env_key) end)

    assert {:ok, "env_secret_abc"} = Credentials.resolve_value("env:#{env_key}", project_dir)

    assert {:ok, _} = Credentials.put("svc", "tok", "stored_tok_xyz", scope: :global)
    assert {:ok, "stored_tok_xyz"} = Credentials.resolve_value("secret:svc.tok", project_dir)

    secret_file = Path.join(tmp, "sa.key")
    File.write!(secret_file, "  file_secret_999\n")

    assert {:ok, "file_secret_999"} =
             Credentials.resolve_value("file:#{secret_file}", project_dir)

    assert {:ok, "Bearer env_secret_abc / stored_tok_xyz"} =
             Credentials.resolve_value(
               "Bearer ${env:#{env_key}} / ${secret:svc.tok}",
               project_dir
             )
  end

  test "resolves schema with env fallback, option defaults, and registers secrets for redaction",
       %{
         project_dir: project_dir
       } do
    env_key = "YOKE_SCHEMA_TOKEN_#{System.unique_integer([:positive])}"
    System.put_env(env_key, "super_secret_token_value")
    on_exit(fn -> System.delete_env(env_key) end)

    schema = %{
      credentials: [
        %{key: "access_token", env: env_key, secret: true, required: true}
      ],
      options: [
        %{key: "base_url", default: "https://api.example.com"}
      ]
    }

    assert {:ok, %{credentials: creds, options: opts}} =
             Credentials.resolve_for_schema("demo", schema, %{}, project_dir)

    assert creds["access_token"] == "super_secret_token_value"
    assert opts["base_url"] == "https://api.example.com"

    assert Credentials.redact("Header had super_secret_token_value inside") ==
             "Header had [REDACTED] inside"
  end

  test "reports missing required credentials clearly", %{project_dir: project_dir} do
    schema = %{
      credentials: [
        %{key: "api_key", env: "NONEXISTENT_YOKE_ENV_KEY_XYZ", secret: true, required: true}
      ]
    }

    assert {:error, [msg]} = Credentials.resolve_for_schema("demo", schema, %{}, project_dir)
    assert msg =~ "Missing required credential 'api_key'"
    assert msg =~ "NONEXISTENT_YOKE_ENV_KEY_XYZ"
  end
end
