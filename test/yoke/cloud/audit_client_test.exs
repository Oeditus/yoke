defmodule Yoke.Cloud.AuditClientTest do
  use ExUnit.Case, async: true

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

  test "project audit endpoints send expected HTTP methods, paths, and JSON bodies" do
    test_pid = self()

    client =
      stub_client(fn method, url, body, _headers ->
        send(test_pid, {:http_call, method, url, body})
        {:ok, %{status: 200, body: %{"ok" => true}}}
      end)

    assert {:ok, %{"ok" => true}} =
             DashboardClient.project_audits(client, %{"repo" => "acme/api"})

    assert_receive {:http_call, :get,
                    "https://cloud.example.com/v1/client/audits?repo=acme%2Fapi", nil}

    assert {:ok, %{"ok" => true}} =
             DashboardClient.create_project_audit(client, %{
               "mode" => "dispatch",
               "repository" => "acme/api"
             })

    assert_receive {:http_call, :post, "https://cloud.example.com/v1/client/audits",
                    %{"mode" => "dispatch", "repository" => "acme/api"}}

    assert {:ok, %{"ok" => true}} = DashboardClient.project_audit(client, "audit-1")
    assert_receive {:http_call, :get, "https://cloud.example.com/v1/client/audits/audit-1", nil}

    assert {:ok, %{"ok" => true}} = DashboardClient.split_project_audit(client, "audit-1", %{})

    assert_receive {:http_call, :post, "https://cloud.example.com/v1/client/audits/audit-1/split",
                    %{}}

    assert {:ok, %{"ok" => true}} =
             DashboardClient.update_audit_finding(client, "audit-1", "find-1", %{
               "status" => "resolved"
             })

    assert_receive {:http_call, :patch,
                    "https://cloud.example.com/v1/client/audits/audit-1/findings/find-1",
                    %{"status" => "resolved"}}

    assert {:ok, %{"ok" => true}} =
             DashboardClient.plan_audit_phases(client, "audit-1", %{"instruction" => "Fix high"})

    assert_receive {:http_call, :post,
                    "https://cloud.example.com/v1/client/audits/audit-1/phases/plan",
                    %{"instruction" => "Fix high"}}

    assert {:ok, %{"ok" => true}} =
             DashboardClient.execute_audit_phase(client, "audit-1", "phase-1", %{
               "kind" => "issue"
             })

    assert_receive {:http_call, :post,
                    "https://cloud.example.com/v1/client/audits/audit-1/phases/phase-1/execute",
                    %{"kind" => "issue"}}
  end
end
