defmodule Yoke.Integration.Tier1BuiltinsTest do
  use ExUnit.Case, async: true

  alias Yoke.Integration.Builtins.Confluence
  alias Yoke.Integration.Builtins.GitHub
  alias Yoke.Integration.Builtins.GitLab
  alias Yoke.Integration.Builtins.Jira
  alias Yoke.Integration.Builtins.Obsidian
  alias Yoke.Integration.Manager
  alias Yoke.Json

  defp json_plug(handler) do
    fn conn ->
      {status, body} = handler.(conn)
      encoded = if is_binary(body), do: body, else: Json.encode!(body)
      ctype = if is_binary(body), do: "text/plain", else: "application/json"

      conn
      |> Plug.Conn.put_resp_content_type(ctype)
      |> Plug.Conn.send_resp(status, encoded)
    end
  end

  defp tool(mod, state, name), do: Enum.find(mod.tools(state), &(&1.name == name))

  describe "Obsidian" do
    setup do
      vault = Path.join(System.tmp_dir!(), "yoke_obs_vault_#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(vault, "Architecture"))
      File.mkdir_p!(Path.join(vault, "Daily"))
      on_exit(fn -> File.rm_rf!(vault) end)

      File.write!(
        Path.join(vault, "Architecture/ADR-001.md"),
        """
        ---
        tags: [architecture, elixir]
        ---
        # ADR-001: OTP Supervision

        Uses #otp and links to [[Session Lifecycle]].
        """
      )

      File.write!(
        Path.join(vault, "Session Lifecycle.md"),
        """
        # Session Lifecycle

        See [[ADR-001|the supervision ADR]] for details. #otp
        """
      )

      File.write!(Path.join(vault, "Daily/2026-12-17.md"), "- Shipped integrations")

      {:ok, state} =
        Obsidian.init(%{
          id: "obsidian",
          credentials: %{},
          options: %{"vault_path" => vault, "daily_notes_folder" => "Daily"},
          cwd: "."
        })

      {:ok, vault: vault, state: state}
    end

    test "health_check, search, read by wikilink, backlinks, tags, and daily note", %{
      state: state
    } do
      assert {:ok, msg} = Obsidian.health_check(state)
      assert msg =~ "3 markdown note(s)"

      assert {:ok, search_json} =
               tool(Obsidian, state, "obsidian_search").execute.(%{"query" => "Supervision"})

      assert search_json =~ "ADR-001.md"

      assert {:ok, note} =
               tool(Obsidian, state, "obsidian_read_note").execute.(%{"note" => "ADR-001"})

      assert note =~ "OTP Supervision"

      assert {:ok, backlinks} =
               tool(Obsidian, state, "obsidian_backlinks").execute.(%{"note" => "ADR-001"})

      assert backlinks =~ "Session Lifecycle.md"

      assert {:ok, tags} = tool(Obsidian, state, "obsidian_list_tags").execute.(%{})
      assert tags =~ "architecture"
      assert tags =~ "otp"

      assert {:ok, daily} =
               tool(Obsidian, state, "obsidian_daily_note").execute.(%{"date" => "2026-12-17"})

      assert daily =~ "Shipped integrations"
    end

    test "write/append work inside vault and block path traversal", %{state: state} do
      assert {:ok, _} =
               tool(Obsidian, state, "obsidian_write_note").execute.(%{
                 "path" => "Notes/New.md",
                 "content" => "Line 1"
               })

      assert {:ok, _} =
               tool(Obsidian, state, "obsidian_append_note").execute.(%{
                 "path" => "Notes/New.md",
                 "content" => "Line 2"
               })

      assert {:ok, content} =
               tool(Obsidian, state, "obsidian_read_note").execute.(%{"note" => "Notes/New.md"})

      assert content =~ "Line 1\nLine 2"

      assert {:error, err} =
               tool(Obsidian, state, "obsidian_write_note").execute.(%{
                 "path" => "../../escape.md",
                 "content" => "nope"
               })

      assert err =~ "escapes the Obsidian vault boundary"
    end
  end

  describe "GitHub" do
    test "health_check, get_issue, get_ci_logs, and add_comment" do
      plug =
        json_plug(fn conn ->
          case {conn.method, conn.request_path} do
            {"GET", "/user"} ->
              {200, %{"login" => "octocat"}}

            {"GET", "/repos/org/app/issues/42"} ->
              {200, %{"number" => 42, "title" => "Fix bug"}}

            {"GET", "/repos/org/app/issues/42/comments"} ->
              {200, [%{"body" => "Repro steps"}]}

            {"GET", "/repos/org/app/actions/runs"} ->
              {200, %{"workflow_runs" => [%{"id" => 101, "conclusion" => "failure"}]}}

            {"POST", "/repos/org/app/issues/42/comments"} ->
              {201, %{"id" => 999}}
          end
        end)

      {:ok, state} =
        GitHub.init(%{
          id: "github",
          credentials: %{"token" => "ghp_test_123"},
          options: %{"default_repo" => "org/app", "req_plug" => plug},
          cwd: "."
        })

      assert {:ok, "Authenticated to GitHub as @octocat"} = GitHub.health_check(state)
      assert {:ok, issue} = tool(GitHub, state, "github_get_issue").execute.(%{"number" => 42})
      assert issue =~ "Fix bug"
      assert issue =~ "Repro steps"

      assert {:ok, ci} = tool(GitHub, state, "github_get_ci_logs").execute.(%{"branch" => "main"})
      assert ci =~ "failure"

      assert {:ok, posted} =
               tool(GitHub, state, "github_add_comment").execute.(%{
                 "number" => 42,
                 "body" => "On it"
               })

      assert posted =~ "999"
    end
  end

  describe "GitLab" do
    test "health_check, get_mr, pipeline trace, and add_mr_note" do
      plug =
        json_plug(fn conn ->
          case {conn.method, conn.request_path} do
            {"GET", "/api/v4/user"} ->
              {200, %{"username" => "tanuki"}}

            {"GET", "/api/v4/projects/grp%2Fapp/merge_requests/7"} ->
              {200, %{"iid" => 7, "title" => "Add auth"}}

            {"GET", "/api/v4/projects/grp%2Fapp/merge_requests/7/notes"} ->
              {200, [%{"body" => "LGTM"}]}

            {"GET", "/api/v4/projects/grp%2Fapp/jobs/55/trace"} ->
              {200, "FAIL: test_login"}

            {"POST", "/api/v4/projects/grp%2Fapp/merge_requests/7/notes"} ->
              {201, %{"id" => 12}}
          end
        end)

      {:ok, state} =
        GitLab.init(%{
          id: "gitlab",
          credentials: %{"token" => "glpat_test_123"},
          options: %{"default_project" => "grp/app", "req_plug" => plug},
          cwd: "."
        })

      assert {:ok, "Authenticated to GitLab as @tanuki"} = GitLab.health_check(state)
      assert {:ok, mr} = tool(GitLab, state, "gitlab_get_mr").execute.(%{"iid" => 7})
      assert mr =~ "Add auth"

      assert {:ok, trace} =
               tool(GitLab, state, "gitlab_get_pipeline_logs").execute.(%{"job_id" => 55})

      assert trace == "FAIL: test_login"

      assert {:ok, note} =
               tool(GitLab, state, "gitlab_add_mr_note").execute.(%{
                 "iid" => 7,
                 "body" => "Reviewed"
               })

      assert note =~ "12"
    end
  end

  describe "Jira & Confluence" do
    test "Jira health_check, get_issue, search_jql, add_comment, and transition by status_name" do
      plug =
        json_plug(fn conn ->
          case {conn.method, conn.request_path} do
            {"GET", "/rest/api/3/myself"} ->
              {200, %{"displayName" => "Jane", "emailAddress" => "jane@example.com"}}

            {"GET", "/rest/api/3/issue/ENG-1"} ->
              {200, %{"key" => "ENG-1", "fields" => %{"summary" => "Ship v2"}}}

            {"GET", "/rest/api/3/search/jql"} ->
              {200, %{"issues" => [%{"key" => "ENG-1"}]}}

            {"POST", "/rest/api/3/issue/ENG-1/comment"} ->
              {201, %{"id" => "c-1"}}

            {"GET", "/rest/api/3/issue/ENG-1/transitions"} ->
              {200, %{"transitions" => [%{"id" => "31", "name" => "Done"}]}}

            {"POST", "/rest/api/3/issue/ENG-1/transitions"} ->
              {204, %{}}
          end
        end)

      {:ok, state} =
        Jira.init(%{
          id: "jira",
          credentials: %{
            "base_url" => "https://acme.atlassian.net",
            "email" => "jane@example.com",
            "api_token" => "jira_tok_123"
          },
          options: %{"req_plug" => plug},
          cwd: "."
        })

      assert {:ok, msg} = Jira.health_check(state)
      assert msg =~ "Jane"
      assert {:ok, issue} = tool(Jira, state, "jira_get_issue").execute.(%{"key" => "ENG-1"})
      assert issue =~ "Ship v2"

      assert {:ok, res} =
               tool(Jira, state, "jira_search_jql").execute.(%{"jql" => "project = ENG"})

      assert res =~ "ENG-1"

      assert {:ok, _} =
               tool(Jira, state, "jira_add_comment").execute.(%{
                 "key" => "ENG-1",
                 "body" => "Done!"
               })

      assert {:ok, trans} =
               tool(Jira, state, "jira_transition_issue").execute.(%{
                 "key" => "ENG-1",
                 "status_name" => "Done"
               })

      assert trans =~ "transition 31"
    end

    test "Confluence health_check, search, read_page strips HTML, and create_page" do
      plug =
        json_plug(fn conn ->
          case {conn.method, conn.request_path} do
            {"GET", "/wiki/rest/api/user/current"} ->
              {200, %{"displayName" => "Jane"}}

            {"GET", "/wiki/rest/api/content/search"} ->
              {200, %{"results" => [%{"id" => "100", "title" => "Auth RFC"}]}}

            {"GET", "/wiki/rest/api/content/100"} ->
              {200,
               %{
                 "id" => "100",
                 "title" => "Auth RFC",
                 "body" => %{"storage" => %{"value" => "<h2>Overview</h2><p>Use OAuth2.</p>"}}
               }}

            {"POST", "/wiki/rest/api/content"} ->
              {200, %{"id" => "101", "title" => "New Spec"}}
          end
        end)

      {:ok, state} =
        Confluence.init(%{
          id: "confluence",
          credentials: %{
            "base_url" => "https://acme.atlassian.net",
            "email" => "jane@example.com",
            "api_token" => "conf_tok_123"
          },
          options: %{"default_space" => "ENG", "req_plug" => plug},
          cwd: "."
        })

      assert {:ok, "Authenticated to Confluence as Jane"} = Confluence.health_check(state)

      assert {:ok, search} =
               tool(Confluence, state, "confluence_search").execute.(%{"query" => "Auth"})

      assert search =~ "Auth RFC"

      assert {:ok, page} =
               tool(Confluence, state, "confluence_read_page").execute.(%{"page_id" => "100"})

      assert page =~ "# Auth RFC"
      assert page =~ "Use OAuth2."
      refute page =~ "<p>"

      assert {:ok, created} =
               tool(Confluence, state, "confluence_create_page").execute.(%{
                 "title" => "New Spec",
                 "body_html" => "<p>Hello</p>"
               })

      assert created =~ "101"
    end
  end

  test "Manager exposes all 11 built-ins and 4 MCP presets" do
    builtins = Manager.builtins()
    assert Map.has_key?(builtins, "obsidian")
    assert Map.has_key?(builtins, "github")
    assert Map.has_key?(builtins, "gitlab")
    assert Map.has_key?(builtins, "jira")
    assert Map.has_key?(builtins, "confluence")
    assert Map.has_key?(builtins, "sentry")
    assert Map.has_key?(builtins, "slack")
    assert Map.has_key?(builtins, "db")
    assert Map.has_key?(builtins, "hex")

    presets = Manager.mcp_presets()
    assert presets["linear"].url == "https://mcp.linear.app/mcp"
    assert presets["notion"].url == "https://mcp.notion.com/mcp"
  end
end
