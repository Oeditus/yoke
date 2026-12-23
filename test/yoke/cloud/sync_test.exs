defmodule Yoke.Cloud.SyncTest do
  use ExUnit.Case, async: false

  alias Yoke.Cloud.{Client, Patterns, Policy}
  alias Yoke.Interaction.Policy, as: InteractionPolicy

  setup do
    prior_endpoint = System.get_env("YOKE_CLOUD_ENDPOINT")
    prior_token = System.get_env("YOKE_CLOUD_TOKEN")

    on_exit(fn ->
      Policy.put_cached(nil)
      Patterns.put_cached([])
      restore_env("YOKE_CLOUD_ENDPOINT", prior_endpoint)
      restore_env("YOKE_CLOUD_TOKEN", prior_token)
    end)

    :ok
  end

  describe "Yoke.Cloud.Client base_url & fail-open uploads" do
    test "base_url strips /v1/runs suffix" do
      assert Client.base_url(endpoint: "https://cloud.yoke.dev/v1/runs") ==
               "https://cloud.yoke.dev"

      assert Client.base_url(endpoint: "https://cloud.yoke.dev/") ==
               "https://cloud.yoke.dev"
    end

    test "upload_audit, upload_feedback, and report_remediation skip cleanly when unconfigured" do
      System.delete_env("YOKE_CLOUD_ENDPOINT")
      System.delete_env("YOKE_CLOUD_TOKEN")

      assert {:ok, :skipped} = Client.upload_audit([%{"action" => "block"}])
      assert {:ok, :skipped} = Client.upload_feedback([%{"verdict" => "acted_on"}])
      assert {:ok, :skipped} = Client.report_remediation("rem-1", %{"status" => "open"})
    end

    test "upload_audit, upload_feedback, and report_remediation fail open on unreachable host" do
      opts = [endpoint: "http://127.0.0.1:1", token: "yk_live_secret", timeout: 100]

      assert {:ok, :skipped} = Client.upload_audit([%{"action" => "block"}], opts)
      assert {:ok, :skipped} = Client.upload_feedback([%{"verdict" => "acted_on"}], opts)
      assert {:ok, :skipped} = Client.report_remediation("rem-1", %{"status" => "open"}, opts)
    end
  end

  describe "Yoke.Cloud.Policy" do
    test "merge respects frozen vs unfrozen org policies" do
      local = %{"fail_on" => "low", "max_cost_usd" => 1.0}
      cloud = %{"fail_on" => "high", "allow_writes" => false}

      # Unfrozen: local overrides cloud defaults
      merged_unfrozen = Policy.merge(local, %{policy: cloud, frozen: false})
      assert merged_unfrozen["fail_on"] == "low"
      assert merged_unfrozen["allow_writes"] == false
      assert merged_unfrozen["max_cost_usd"] == 1.0

      # Frozen: cloud overrides local
      merged_frozen = Policy.merge(local, %{policy: cloud, frozen: true})
      assert merged_frozen["fail_on"] == "high"
      assert merged_frozen["max_cost_usd"] == 1.0
    end

    test "Interaction.Policy.load/1 honors cached frozen cloud policy" do
      Policy.put_cached(%{policy: %{"fail_on" => "medium", "max_tool_calls" => 42}, frozen: true})
      loaded = InteractionPolicy.load(".")
      assert loaded["fail_on"] == "medium"
      assert loaded["max_tool_calls"] == 42
    end

    test "fetch/1 fails open when unconfigured or unreachable" do
      System.delete_env("YOKE_CLOUD_ENDPOINT")
      assert {:ok, nil} = Policy.fetch(endpoint: nil)
      assert {:ok, nil} = Policy.fetch(endpoint: "http://127.0.0.1:1", timeout: 100)
    end
  end

  describe "Yoke.Cloud.Patterns" do
    test "formats promoted patterns and injects them into PRReview.Patterns.format_patterns_for_prompt/1" do
      entries = [
        %{
          file: "lib/auth.ex",
          title: "Validate OIDC email_verified",
          severity: "high",
          acted_on_count: 4,
          reason: "manually promoted by organisation"
        }
      ]

      Patterns.put_cached(entries)
      rendered = Yoke.PRReview.Patterns.format_patterns_for_prompt(System.tmp_dir!())
      assert rendered =~ "Organisation Mandatory Patterns (Yoke Cloud)"
      assert rendered =~ "[ORG MANDATORY CHECK] [high] Validate OIDC email_verified"
      assert rendered =~ "`lib/auth.ex`"
    end

    test "fetch_promoted/3 fails open when unconfigured or unreachable" do
      System.delete_env("YOKE_CLOUD_ENDPOINT")
      assert {:ok, []} = Patterns.fetch_promoted("Oeditus/yoke", "main", endpoint: nil)

      assert {:ok, []} =
               Patterns.fetch_promoted("Oeditus/yoke", "main",
                 endpoint: "http://127.0.0.1:1",
                 timeout: 100
               )
    end
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
