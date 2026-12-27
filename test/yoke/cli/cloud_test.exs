defmodule Yoke.CLI.CloudTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Yoke.CLI.Cloud
  alias Yoke.Cloud.DashboardClient

  defp stub_client(handler) do
    {:ok, client} =
      DashboardClient.new(
        url: "https://cloud.example.com",
        token: "yk_cli_test_token",
        http: handler
      )

    client
  end

  defp create_temp_repo(owner_repo) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "yoke_cloud_cli_test_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    {_, 0} = System.cmd("git", ["init", "-q"], cd: dir)

    {_, 0} =
      System.cmd("git", ["remote", "add", "origin", "git@github.com:#{owner_repo}.git"], cd: dir)

    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  describe "audit bootstrap" do
    test "opens a Setup Workflows PR for the given repo" do
      test_pid = self()

      client =
        stub_client(fn method, url, body, _headers ->
          send(test_pid, {:http_call, method, URI.parse(url).path, body})

          {:ok,
           %{
             status: 201,
             body: %{
               "repository" => "Oeditus/propwise",
               "pr_number" => 17,
               "pr_url" => "https://github.com/Oeditus/propwise/pull/17",
               "branch" => "yoke/setup-workflows-abc123"
             }
           }}
        end)

      {exit_code, output} =
        with_io(fn ->
          Cloud.dispatch_audit(["bootstrap"], client, repo: "Oeditus/propwise")
        end)

      assert exit_code == 0

      assert_receive {:http_call, :post, "/v1/client/github/bootstrap",
                      %{"repo" => "Oeditus/propwise"}}

      assert output =~ "Opened Setup Workflows PR #17 for Oeditus/propwise"
      assert output =~ "https://github.com/Oeditus/propwise/pull/17"
      assert output =~ "yoke-audit.yml"
    end

    test "auto-detects local repo from git remote when --repo is omitted" do
      dir = create_temp_repo("Oeditus/propwise")
      test_pid = self()

      client =
        stub_client(fn method, url, body, _headers ->
          send(test_pid, {:http_call, method, URI.parse(url).path, body})

          {:ok,
           %{
             status: 201,
             body: %{
               "repository" => "Oeditus/propwise",
               "pr_number" => 18,
               "pr_url" => "https://github.com/Oeditus/propwise/pull/18",
               "branch" => "yoke/setup-workflows-def456"
             }
           }}
        end)

      {exit_code, output} =
        with_io(fn ->
          Cloud.dispatch_audit(["bootstrap"], client, cwd: dir)
        end)

      assert exit_code == 0

      assert_receive {:http_call, :post, "/v1/client/github/bootstrap",
                      %{"repo" => "Oeditus/propwise"}}

      assert output =~ "PR #18"
    end

    test "returns exit code 2 when no repo is given or detected" do
      dir = Path.join(System.tmp_dir!(), "yoke_no_git_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      client = stub_client(fn _, _, _, _ -> flunk("unexpected HTTP call") end)

      {exit_code, output} =
        with_io(fn ->
          Cloud.dispatch_audit(["bootstrap"], client, cwd: dir)
        end)

      assert exit_code == 2
      assert output =~ "Repository is required"
    end

    test "prints clean error message without quotes when bootstrap fails" do
      client =
        stub_client(fn :post, _, _, _ ->
          {:ok,
           %{status: 422, body: %{"error" => "Only organisation owners can perform this action."}}}
        end)

      {exit_code, output} =
        with_io(fn ->
          Cloud.dispatch_audit(["bootstrap"], client, repo: "Oeditus/propwise")
        end)

      assert exit_code == 1

      assert output =~
               "Could not open bootstrap PR: Only organisation owners can perform this action."

      refute output =~ ~s("Only organisation owners)
    end
  end

  describe "audit run missing-workflow handling" do
    test "suggests `yoke cloud audit bootstrap` without dispatching when local workflow is missing (non-interactive)" do
      dir = create_temp_repo("Oeditus/propwise")

      client =
        stub_client(fn _, _, _, _ ->
          flunk("should not dispatch when local workflow is missing")
        end)

      {exit_code, output} =
        with_io(fn ->
          Cloud.dispatch_audit(["run"], client, cwd: dir, interactive?: false)
        end)

      assert exit_code == 1
      assert output =~ ".github/workflows/yoke-audit.yml"
      assert output =~ "yoke cloud audit bootstrap --repo Oeditus/propwise"
      assert output =~ "yoke cloud audit run --file <audit.md>"
    end

    test "prompts to open bootstrap PR in interactive mode and opens it on default Enter" do
      dir = create_temp_repo("Oeditus/propwise")
      test_pid = self()

      client =
        stub_client(fn method, url, body, _headers ->
          send(test_pid, {:http_call, method, URI.parse(url).path, body})

          {:ok,
           %{
             status: 201,
             body: %{
               "repository" => "Oeditus/propwise",
               "pr_number" => 21,
               "pr_url" => "https://github.com/Oeditus/propwise/pull/21",
               "branch" => "yoke/setup-workflows-xyz"
             }
           }}
        end)

      {exit_code, output} =
        with_io(fn ->
          Cloud.dispatch_audit(["run"], client,
            cwd: dir,
            interactive?: true,
            prompt_fn: fn prompt ->
              send(test_pid, {:prompt, prompt})
              "\n"
            end
          )
        end)

      assert exit_code == 0
      assert_receive {:prompt, prompt}
      assert prompt =~ "Open a Setup Workflows PR for Oeditus/propwise now? [Y/n]"

      assert_receive {:http_call, :post, "/v1/client/github/bootstrap",
                      %{"repo" => "Oeditus/propwise"}}

      assert output =~ "Opened Setup Workflows PR #21"
    end

    test "respects 'n' answer in interactive mode and prints suggestion without opening PR" do
      dir = create_temp_repo("Oeditus/propwise")

      client =
        stub_client(fn _, _, _, _ -> flunk("should not call bootstrap when user declines") end)

      {exit_code, output} =
        with_io(fn ->
          Cloud.dispatch_audit(["run"], client,
            cwd: dir,
            interactive?: true,
            prompt_fn: fn _prompt -> "n\n" end
          )
        end)

      assert exit_code == 1
      assert output =~ "yoke cloud audit bootstrap --repo Oeditus/propwise"
    end

    test "auto-opens bootstrap PR when --yes is passed even non-interactively" do
      dir = create_temp_repo("Oeditus/propwise")
      test_pid = self()

      client =
        stub_client(fn method, url, body, _headers ->
          send(test_pid, {:http_call, method, URI.parse(url).path, body})

          {:ok,
           %{
             status: 201,
             body: %{
               "repository" => "Oeditus/propwise",
               "pr_number" => 22,
               "pr_url" => "https://github.com/Oeditus/propwise/pull/22",
               "branch" => "yoke/setup-workflows-yes"
             }
           }}
        end)

      {exit_code, output} =
        with_io(fn ->
          Cloud.dispatch_audit(["run"], client, cwd: dir, interactive?: false, yes: true)
        end)

      assert exit_code == 0

      assert_receive {:http_call, :post, "/v1/client/github/bootstrap",
                      %{"repo" => "Oeditus/propwise"}}

      assert output =~ "Opened Setup Workflows PR #22"
    end

    test "handles 404 from remote dispatch by offering/running bootstrap" do
      dir = create_temp_repo("Oeditus/other")
      test_pid = self()

      client =
        stub_client(fn method, url, body, _headers ->
          path = URI.parse(url).path
          send(test_pid, {:http_call, method, path, body})

          case {method, path} do
            {:post, "/v1/client/audits"} ->
              {:ok,
               %{
                 status: 422,
                 body: %{
                   "error" =>
                     "Target repository, file, or workflow was not found on GitHub (404): Not Found."
                 }
               }}

            {:post, "/v1/client/github/bootstrap"} ->
              {:ok,
               %{
                 status: 201,
                 body: %{
                   "repository" => "Oeditus/propwise",
                   "pr_number" => 23,
                   "pr_url" => "https://github.com/Oeditus/propwise/pull/23",
                   "branch" => "yoke/setup-workflows-404"
                 }
               }}
          end
        end)

      {exit_code, output} =
        with_io(fn ->
          Cloud.dispatch_audit(["run"], client,
            cwd: dir,
            repo: "Oeditus/propwise",
            interactive?: false,
            yes: true
          )
        end)

      assert exit_code == 0

      assert_receive {:http_call, :post, "/v1/client/audits",
                      %{"mode" => "dispatch", "repository" => "Oeditus/propwise"}}

      assert_receive {:http_call, :post, "/v1/client/github/bootstrap",
                      %{"repo" => "Oeditus/propwise"}}

      assert output =~ "Opened Setup Workflows PR #23"
    end
  end

  describe "audit list" do
    test "shows bootstrap tip when a failed audit is listed and local workflow is missing" do
      dir = create_temp_repo("Oeditus/propwise")

      client =
        stub_client(fn :get, _, _, _ ->
          {:ok,
           %{
             status: 200,
             body: %{
               "audits" => [
                 %{
                   "id" => "audit-1",
                   "status" => "failed",
                   "repository" => "Oeditus/propwise",
                   "findings_count" => 0,
                   "completed_phases_count" => 0,
                   "phases_count" => 0
                 }
               ]
             }
           }}
        end)

      {exit_code, output} =
        with_io(fn ->
          Cloud.dispatch_audit([], client, cwd: dir)
        end)

      assert exit_code == 0
      assert output =~ "Cloud Project Audits (1):"
      assert output =~ "yoke cloud audit bootstrap"
    end
  end
end
