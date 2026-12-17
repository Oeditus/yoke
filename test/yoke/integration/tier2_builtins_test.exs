defmodule Yoke.Integration.Tier2BuiltinsTest do
  use ExUnit.Case, async: true

  alias Yoke.Integration.Builtins.Sentry
  alias Yoke.Integration.Builtins.Slack
  alias Yoke.Json

  defp json_plug(handler) do
    fn conn ->
      {status, body} = handler.(conn)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Json.encode!(body))
    end
  end

  defp tool(mod, state, name), do: Enum.find(mod.tools(state), &(&1.name == name))

  describe "Sentry" do
    test "health_check, list_issues, get_issue, latest_event, and resolve_issue" do
      plug =
        json_plug(fn conn ->
          case {conn.method, conn.request_path} do
            {"GET", "/api/0/organizations/acme/"} ->
              {200, %{"slug" => "acme"}}

            {"GET", "/api/0/projects/acme/web/issues/"} ->
              {200, [%{"id" => "5001", "title" => "FunctionClauseError"}]}

            {"GET", "/api/0/issues/5001/"} ->
              {200, %{"id" => "5001", "status" => "unresolved"}}

            {"GET", "/api/0/issues/5001/events/latest/"} ->
              {200, %{"eventID" => "ev-1", "entries" => [%{"type" => "exception"}]}}

            {"PUT", "/api/0/issues/5001/"} ->
              {200, %{"id" => "5001", "status" => "resolved"}}
          end
        end)

      {:ok, state} =
        Sentry.init(%{
          id: "sentry",
          credentials: %{"auth_token" => "sntrys_test_123"},
          options: %{"organization" => "acme", "project" => "web", "req_plug" => plug},
          cwd: "."
        })

      assert {:ok, "Authenticated to Sentry organization 'acme'"} = Sentry.health_check(state)
      assert {:ok, issues} = tool(Sentry, state, "sentry_list_issues").execute.(%{})
      assert issues =~ "FunctionClauseError"

      assert {:ok, issue} =
               tool(Sentry, state, "sentry_get_issue").execute.(%{"issue_id" => "5001"})

      assert issue =~ "unresolved"

      assert {:ok, ev} =
               tool(Sentry, state, "sentry_get_latest_event").execute.(%{"issue_id" => "5001"})

      assert ev =~ "ev-1"

      assert {:ok, resolved} =
               tool(Sentry, state, "sentry_resolve_issue").execute.(%{"issue_id" => "5001"})

      assert resolved =~ "resolved"
    end
  end

  describe "Slack" do
    test "health_check, list_channels, read_thread, search_messages, post_message, and error handling" do
      plug =
        json_plug(fn conn ->
          case conn.request_path do
            "/api/auth.test" ->
              {200, %{"ok" => true, "team" => "Acme", "user" => "yokebot"}}

            "/api/conversations.list" ->
              {200, %{"ok" => true, "channels" => [%{"id" => "C123", "name" => "engineering"}]}}

            "/api/conversations.replies" ->
              {200,
               %{"ok" => true, "messages" => [%{"text" => "Root msg"}, %{"text" => "Reply 1"}]}}

            "/api/search.messages" ->
              {200, %{"ok" => true, "messages" => %{"matches" => [%{"text" => "deploy failed"}]}}}

            "/api/chat.postMessage" ->
              {200, %{"ok" => true, "ts" => "1700000000.000100"}}

            "/api/conversations.history" ->
              {200, %{"ok" => false, "error" => "channel_not_found"}}
          end
        end)

      {:ok, state} =
        Slack.init(%{
          id: "slack",
          credentials: %{"bot_token" => "xoxb-test-123"},
          options: %{"default_channel" => "C123", "req_plug" => plug},
          cwd: "."
        })

      assert {:ok, "Authenticated to Slack workspace 'Acme' as @yokebot"} =
               Slack.health_check(state)

      assert {:ok, chs} = tool(Slack, state, "slack_list_channels").execute.(%{})
      assert chs =~ "engineering"

      assert {:ok, thread} =
               tool(Slack, state, "slack_read_thread").execute.(%{"thread_ts" => "1700.1"})

      assert thread =~ "Reply 1"

      assert {:ok, search} =
               tool(Slack, state, "slack_search_messages").execute.(%{"query" => "deploy"})

      assert search =~ "deploy failed"

      assert {:ok, posted} =
               tool(Slack, state, "slack_post_message").execute.(%{"text" => "PR merged!"})

      assert posted =~ "1700000000.000100"

      assert {:error, "Slack API error: channel_not_found"} =
               tool(Slack, state, "slack_read_thread").execute.(%{})
    end
  end
end
