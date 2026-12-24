defmodule Yoke.CLI.CloudTUITest do
  use ExUnit.Case, async: true

  alias Yoke.CLI.CloudTUI
  alias Yoke.CLI.CloudTUI.{GitContext, Renderer}
  alias Yoke.Cloud.DashboardClient

  defp fake_http do
    fn method, url, body, headers ->
      assert {"authorization", "Bearer yk_cli_test"} in headers
      uri = URI.parse(url)

      case {method, uri.path} do
        {:get, "/v1/client/me"} ->
          {:ok,
           %{
             status: 200,
             body: %{
               "user" => %{"id" => "u1", "email" => "owner@acme.io"},
               "org" => %{
                 "id" => "o1",
                 "name" => "Acme",
                 "slug" => "acme",
                 "plan" => "team",
                 "policy_frozen" => false
               },
               "role" => "owner",
               "entitlements" => %{"unlimited_access" => false, "history_days" => "unlimited"},
               "usage" => %{"repos" => 2, "runs_this_month" => 12, "members" => 3}
             }
           }}

        {:get, "/v1/client/precision"} ->
          {:ok,
           %{
             status: 200,
             body: %{
               "overall_precision_pct" => 84.5,
               "total_acted" => 17,
               "total_ignored" => 3,
               "total_runs" => 12,
               "promoted_patterns" => 4,
               "suppressed_patterns" => 2,
               "by_repo" => [
                 %{
                   "repository" => "acme/api",
                   "precision_pct" => 85.0,
                   "acted_on" => 17,
                   "ignored" => 3,
                   "promoted_patterns" => 4,
                   "suppressed_patterns" => 2
                 }
               ]
             }
           }}

        {:get, "/v1/client/runs"} ->
          {:ok,
           %{
             status: 200,
             body: %{
               "total" => 1,
               "history_days" => "unlimited",
               "repos" => ["acme/api"],
               "runs" => [
                 %{
                   "id" => "r1",
                   "repository" => "acme/api",
                   "branch" => "main",
                   "pr_number" => 42,
                   "base_sha" => "aaa1111",
                   "head_sha" => "bbb2222",
                   "findings_count" => 3,
                   "suppressed_count" => 1,
                   "failed" => true,
                   "inserted_at" => "2026-12-24T10:00:00Z"
                 }
               ]
             }
           }}

        {:get, "/v1/client/patterns"} ->
          {:ok,
           %{
             status: 200,
             body: %{
               "page" => 1,
               "per_page" => 25,
               "total_entries" => 1,
               "total_pages" => 1,
               "available_repos" => ["acme/api"],
               "patterns" => [
                 %{
                   "id" => "p1",
                   "repository" => "acme/api",
                   "branch" => "main",
                   "file" => "lib/auth.ex",
                   "line" => 12,
                   "sample_title" => "Avoid raw SQL interpolation",
                   "markdown" => "### Avoid raw SQL interpolation\nUse parameterized queries.",
                   "acted_on_count" => 5,
                   "ignored_count" => 0,
                   "pending_count" => 1,
                   "decision" => "promote",
                   "override_decision" => nil,
                   "effective_decision" => "promote",
                   "reason" => "promoted"
                 }
               ]
             }
           }}

        {:get, "/v1/client/patterns/p1"} ->
          {:ok,
           %{
             status: 200,
             body: %{
               "pattern" => %{
                 "id" => "p1",
                 "repository" => "acme/api",
                 "branch" => "main",
                 "file" => "lib/auth.ex",
                 "line" => 12,
                 "sample_title" => "Avoid raw SQL interpolation",
                 "markdown" => "### Avoid raw SQL interpolation\nUse parameterized queries.",
                 "acted_on_count" => 5,
                 "ignored_count" => 0,
                 "pending_count" => 1,
                 "decision" => "promote",
                 "override_decision" => nil,
                 "effective_decision" => "promote",
                 "reason" => "promoted"
               },
               "remediations" => []
             }
           }}

        {:patch, "/v1/client/patterns/p1/override"} ->
          dec = body["decision"]
          override = if dec == "reset", do: nil, else: dec

          {:ok,
           %{
             status: 200,
             body: %{
               "pattern" => %{
                 "id" => "p1",
                 "override_decision" => override,
                 "effective_decision" => override || "promote"
               }
             }
           }}

        {:get, "/v1/client/policy"} ->
          {:ok,
           %{
             status: 200,
             body: %{
               "org" => "acme",
               "frozen" => false,
               "policy" => %{"fail_on" => "high"},
               "supported_keys" => ["fail_on"]
             }
           }}

        {:put, "/v1/client/policy"} ->
          {:ok,
           %{
             status: 200,
             body: %{
               "org" => "acme",
               "frozen" => false,
               "policy" => %{"fail_on" => body["policy"]["fail_on"] || "high"},
               "dropped_keys" => Map.keys(body["policy"]) -- ["fail_on"]
             }
           }}

        {:post, "/v1/client/policy/freeze"} ->
          {:ok,
           %{
             status: 200,
             body: %{
               "org" => "acme",
               "frozen" => body["frozen"],
               "policy" => %{"fail_on" => "high"}
             }
           }}

        {:get, "/v1/client/audit"} ->
          {:ok,
           %{
             status: 200,
             body: %{
               "retention_days" => 90,
               "total" => 1,
               "events" => [
                 %{
                   "event_type" => "policy.frozen",
                   "action" => "freeze",
                   "actor" => "owner@acme.io",
                   "reason" => "Release freeze",
                   "inserted_at" => "2026-12-24T10:00:00Z"
                 }
               ]
             }
           }}

        {:post, "/v1/client/remediations/draft"} ->
          {:ok,
           %{
             status: 200,
             body: %{
               "repository" => "acme/api",
               "base_branch" => "main",
               "head_branch" => "yoke/fix-p1",
               "file" => "lib/auth.ex",
               "file_loaded" => true,
               "original_content" => "defmodule Auth do\n  def q(x), do: x\nend\n",
               "window" => %{
                 "start_line" => 1,
                 "end_line" => 3,
                 "total_lines" => 3,
                 "snippet" => "def q(x), do: x"
               },
               "edited_snippet" => "def q(x), do: x",
               "diff" => "",
               "pr_title" => "fix: Avoid raw SQL interpolation",
               "pr_body" => "Automated fix",
               "commit_message" => "fix: parameterize SQL",
               "issue_title" => "Avoid raw SQL interpolation",
               "issue_body" => "Details",
               "issue_labels" => ["yoke"],
               "workflow_id" => "yoke-remediate.yml",
               "ai_available" => true
             }
           }}

        {:post, "/v1/client/remediations/ai-draft"} ->
          {:ok,
           %{
             status: 200,
             body: %{"snippet" => "def q(x), do: safe(x)", "summary" => "Parameterized query."}
           }}

        {:post, "/v1/client/remediations/pr"} ->
          {:ok,
           %{
             status: 201,
             body: %{
               "remediation" => %{
                 "id" => "rem-1",
                 "kind" => "pr",
                 "pr_number" => 101,
                 "pr_url" => "https://github.com/acme/api/pull/101"
               }
             }
           }}

        {:post, "/v1/client/remediations/issue"} ->
          {:ok,
           %{
             status: 201,
             body: %{
               "remediation" => %{
                 "id" => "rem-2",
                 "kind" => "issue",
                 "issue_number" => 55,
                 "issue_url" => "https://github.com/acme/api/issues/55"
               }
             }
           }}

        {:post, "/v1/client/remediations/workflow"} ->
          {:ok,
           %{
             status: 201,
             body: %{"remediation" => %{"id" => "rem-3", "kind" => "workflow_dispatch"}}
           }}

        {:get, "/v1/client/settings"} ->
          {:ok,
           %{
             status: 200,
             body: %{
               "org" => %{"name" => "Acme", "plan" => "team", "subscription_status" => "active"},
               "role" => "owner",
               "entitlements" => %{
                 "max_repos" => "unlimited",
                 "max_runs_per_month" => "unlimited",
                 "max_seats" => 5,
                 "unlimited_access" => false
               },
               "usage" => %{"repos" => 1, "runs_this_month" => 12, "members" => 3},
               "installations" => [
                 %{
                   "id" => "inst-1",
                   "installation_id" => 99_202,
                   "account_login" => "acme",
                   "repositories" => ["acme/api"],
                   "last_backfilled_at" => "2026-12-24T10:00:00Z"
                 }
               ],
               "cloud_api_keys" => [%{"id" => "k1", "name" => "CI"}],
               "ai_api_keys" => []
             }
           }}

        {:post, "/v1/client/github/backfill"} ->
          {:ok, %{status: 200, body: %{"prs_scanned" => 12, "observations_seeded" => 30}}}

        {:post, "/v1/client/github/bootstrap"} ->
          {:ok,
           %{
             status: 201,
             body: %{
               "repository" => "acme/api",
               "pr_number" => 77,
               "pr_url" => "https://github.com/acme/api/pull/77"
             }
           }}
      end
    end
  end

  defp build_state(extra_opts \\ []) do
    {:ok, client} =
      DashboardClient.new(url: "https://cloud.test", token: "yk_cli_test", http: fake_http())

    opts =
      Keyword.merge(
        [
          client: client,
          git_context: {"acme/api", "main"},
          editor_fn: fn text, _opts -> {:ok, text} end,
          open_file_fn: fn _path, _line -> :ok end,
          open_url_fn: fn _url -> :ok end
        ],
        extra_opts
      )

    opts |> CloudTUI.new_state() |> CloudTUI.load_initial_data()
  end

  describe "GitContext" do
    test "parses SSH and HTTPS remotes" do
      assert GitContext.parse_remote_repo("git@github.com:acme/api.git") == "acme/api"
      assert GitContext.parse_remote_repo("https://github.com/acme/api.git") == "acme/api"
      assert GitContext.parse_remote_repo("https://github.com/acme/api/") == "acme/api"
      assert GitContext.parse_remote_repo("not-a-remote") == nil
    end

    test "falls back to GitHub URL when file is not present locally" do
      pattern = %{
        "repository" => "acme/api",
        "file" => "lib/missing.ex",
        "line" => 42,
        "branch" => "main"
      }

      assert {:url, "https://github.com/acme/api/blob/main/lib/missing.ex#L42"} =
               GitContext.resolve_open_target(pattern, System.tmp_dir!(), "acme/api")
    end
  end

  describe "CloudTUI navigation, triage, policy editing, and remediations" do
    test "switches across all 5 tabs and renders cleanly" do
      state = build_state()

      for {key, expected_tab, snippet} <- [
            {{:char, ?1}, :precision, "84.5%"},
            {{:char, ?2}, :runs, "#42"},
            {{:char, ?3}, :patterns, "Avoid raw SQL"},
            {{:char, ?4}, :policy, "fail_on"},
            {{:char, ?5}, :audit, "policy.frozen"}
          ] do
        {:continue, next} = CloudTUI.handle_key(state, key)
        assert next.tab == expected_tab
        frame = Renderer.render(next, {120, 35})
        assert frame =~ snippet
      end
    end

    test "opens pattern detail, applies override, and toggles local repo filter" do
      state = build_state()

      {:continue, state} = CloudTUI.handle_key(state, :enter)
      assert state.modal == :pattern_detail
      assert Renderer.render(state, {120, 35}) =~ "Use parameterized queries"

      {:continue, state} = CloudTUI.handle_key(state, {:char, ?s})
      assert state.toast =~ "suppress"

      {:continue, state} = CloudTUI.handle_key(state, :escape)
      assert state.modal == nil

      {:continue, state} = CloudTUI.handle_key(state, {:char, ?g})
      assert state.repo_filter == "acme/api"

      {:continue, state} = CloudTUI.handle_key(state, {:char, ?g})
      assert state.repo_filter == ""
    end

    test "edits policy via $EDITOR (reporting dropped keys) and toggles freeze" do
      state =
        build_state(
          editor_fn: fn _initial, _opts ->
            {:ok, ~s({"fail_on": "critical", "extra_unknown": 1})}
          end
        )

      {:continue, state} = CloudTUI.handle_key(state, {:char, ?4})
      {:continue, state} = CloudTUI.handle_key(state, {:char, ?e})
      assert state.policy["policy"]["fail_on"] == "critical"
      assert state.toast =~ "extra_unknown"

      {:continue, state} = CloudTUI.handle_key(state, {:char, ?f})
      assert state.policy["frozen"] == true
      assert state.toast =~ "Policy frozen"

      # Editing while frozen shows error
      {:continue, state} = CloudTUI.handle_key(state, {:char, ?e})
      assert state.error =~ "frozen"
    end

    test "remediation flow supports AI draft + PR submit, Issue, and AI Workflow" do
      state = build_state()

      # Open remediation modal (PR mode)
      {:continue, state} = CloudTUI.handle_key(state, {:char, ?R})
      assert state.modal == :remediation
      assert state.remediation.mode == :pr

      # Draft with AI and submit PR
      {:continue, state} = CloudTUI.handle_key(state, {:char, ?a})
      assert state.remediation.edited_snippet == "def q(x), do: safe(x)"
      assert Renderer.render(state, {120, 35}) =~ "safe(x)"

      {:continue, state} = CloudTUI.handle_key(state, :enter)
      assert state.modal == nil
      assert state.toast =~ "PR #101"

      # Open remediation again -> Tab to Issue -> Submit
      {:continue, state} = CloudTUI.handle_key(state, {:char, ?R})
      {:continue, state} = CloudTUI.handle_key(state, :tab)
      assert state.remediation.mode == :issue
      {:continue, state} = CloudTUI.handle_key(state, :enter)
      assert state.toast =~ "Issue #55"

      # Open remediation again -> Tab twice to Workflow -> Submit
      {:continue, state} = CloudTUI.handle_key(state, {:char, ?R})
      {:continue, state} = CloudTUI.handle_key(state, :tab)
      {:continue, state} = CloudTUI.handle_key(state, :tab)
      assert state.remediation.mode == :workflow
      {:continue, state} = CloudTUI.handle_key(state, :enter)
      assert state.toast =~ "Dispatched AI Fix Workflow"
    end

    test "settings tab supports backfill, workflow bootstrap, and auto-refresh" do
      state = build_state(auto_refresh_ms: 100)

      {:continue, state} = CloudTUI.handle_key(state, {:char, ?6})
      assert state.tab == :settings
      assert Renderer.render(state, {120, 35}) =~ "acme (#99202)"

      {:continue, state} = CloudTUI.handle_key(state, {:char, ?b})
      assert state.toast =~ "Backfilled 12 merged PRs"

      {:continue, state} = CloudTUI.handle_key(state, {:char, ?w})
      assert state.toast =~ "Setup Workflows PR #77"

      # Auto-refresh triggers when elapsed >= auto_refresh_ms while idle
      {_same, false} = CloudTUI.maybe_auto_refresh(state, state.last_refresh_ms + 50)
      {refreshed, true} = CloudTUI.maybe_auto_refresh(state, state.last_refresh_ms + 150)
      assert refreshed.last_refresh_ms == state.last_refresh_ms + 150

      # CLI subcommand dispatch recognizes `cloud`
      assert {"cloud", ["status"]} = Yoke.CLI.Main.split_subcommand(["cloud", "status"])
    end

    test "patterns rows with wide emoji never exceed terminal width" do
      state = build_state()

      wide_pattern = %{
        "id" => "p_wide",
        "repository" => "Oeditus/metastatic",
        "branch" => "main",
        "file" => "lib/metastatic/adapters/cpp/to_meta.ex",
        "line" => 42,
        "sample_title" =>
          "🟡 `available?/0` returns `true` whenever `make` exists, so the C++ tests fail rather than skip on machines without libclang",
        "acted_on_count" => 1,
        "ignored_count" => 0,
        "pending_count" => 0,
        "decision" => "observe",
        "override_decision" => nil,
        "effective_decision" => "observe"
      }

      vs16_pattern = %{
        "id" => "p_vs16",
        "repository" => "Oeditus/metastatic",
        "branch" => "main",
        "file" => "lib/metastatic/adapters/cpp/to_meta.ex",
        "line" => 88,
        "sample_title" =>
          "⚠️ `access_specifier` hint is never produced by `ToMeta`, so `public:` / `private:` become an unrenderable node in C++",
        "acted_on_count" => 1,
        "ignored_count" => 0,
        "pending_count" => 0,
        "decision" => "suppress",
        "override_decision" => nil,
        "effective_decision" => "suppress"
      }

      state = %{
        state
        | tab: :patterns,
          patterns: %{
            "page" => 1,
            "total_pages" => 1,
            "total_entries" => 2,
            "patterns" => [wide_pattern, vs16_pattern]
          },
          patterns_cursor: 0
      }

      cols = 198
      frame = Renderer.render(state, {cols, 24})
      # Strip clear-home prefix and check every rendered line's visual width
      lines =
        frame
        |> String.replace_prefix("\e[H\e[2J", "")
        |> String.split("\r\n")

      for line <- lines do
        assert Yoke.CLI.Output.display_width(line) <= cols,
               "Line overflowed #{cols} cols (width=#{Yoke.CLI.Output.display_width(line)}): #{inspect(line)}"
      end

      selected_line = Enum.find(lines, &String.contains?(&1, "available?/0"))
      assert selected_line != nil
      assert Yoke.CLI.Output.display_width(selected_line) == cols

      # `🟡` is 2 cols wide, so at cols=198 (title_w=120) truncation stops at `lib…` (2+117+1=120), not `libc…`
      assert String.contains?(selected_line, "without lib…")
      refute String.contains?(selected_line, "without libc…")
    end

    test "renders warm orange/amber palette without overflowing across all tabs" do
      state = build_state()

      for {key, _tab} <- [
            {{:char, ?1}, :precision},
            {{:char, ?2}, :runs},
            {{:char, ?3}, :patterns},
            {{:char, ?4}, :policy},
            {{:char, ?5}, :audit},
            {{:char, ?6}, :settings}
          ],
          cols <- [80, 120] do
        {:continue, next} = CloudTUI.handle_key(state, key)
        frame = Renderer.render(next, {cols, 24})

        # Warm orange/amber brand header and active tab pill
        assert frame =~ "\e[48;5;208;38;5;16m"
        assert frame =~ "\e[48;5;214;38;5;16m"

        lines =
          frame
          |> String.replace_prefix("\e[H\e[2J", "")
          |> String.split("\r\n")

        for line <- lines do
          assert Yoke.CLI.Output.display_width(line) <= cols,
                 "Tab #{next.tab} overflowed #{cols} cols (width=#{Yoke.CLI.Output.display_width(line)}): #{inspect(line)}"
        end
      end
    end

    test "shows ⌛ loading indicator during remote calls and clears it afterwards" do
      parent = self()

      state =
        build_state(
          render_fn: fn s ->
            send(
              parent,
              {:rendered_loading, s.loading?, s.loading_label, Renderer.render(s, {120, 24})}
            )
          end
        )

      # Initial load emitted ⌛ for connecting and loading patterns
      assert_receive {:rendered_loading, true, "Connecting to Yoke Cloud…", init_frame}
      assert init_frame =~ "⌛"
      assert_receive {:rendered_loading, true, "Loading patterns…", _}

      {:continue, state} = CloudTUI.handle_key(state, {:char, ?R})
      refute state.loading?

      assert_receive {:rendered_loading, true, label, frame}
      assert label =~ "Preparing remediation draft"
      assert frame =~ "⌛"

      # Verify ⌛ frame never overflows terminal width
      for line <- frame |> String.replace_prefix("\e[H\e[2J", "") |> String.split("\r\n") do
        assert Yoke.CLI.Output.display_width(line) <= 120
      end

      # AI draft also triggers ⌛
      {:continue, state} = CloudTUI.handle_key(state, {:char, ?a})
      refute state.loading?
      assert_receive {:rendered_loading, true, ai_label, ai_frame}
      assert ai_label =~ "AI fix draft"
      assert ai_frame =~ "⌛"
    end

    @tag :tmp_dir
    test "Fix Now (Local AI) creates a new local git branch and runs the fix there", %{
      tmp_dir: dir
    } do
      repo = Path.join(dir, "repo")
      File.mkdir_p!(repo)
      {_, 0} = System.cmd("git", ["init", "-b", "main"], cd: repo, stderr_to_stdout: true)
      {_, 0} = System.cmd("git", ["config", "user.email", "test@example.com"], cd: repo)
      {_, 0} = System.cmd("git", ["config", "user.name", "Test"], cd: repo)
      File.write!(Path.join(repo, "README.md"), "hello\n")
      {_, 0} = System.cmd("git", ["add", "."], cd: repo)
      {_, 0} = System.cmd("git", ["commit", "-m", "init"], cd: repo)

      parent = self()

      state =
        build_state(
          cwd: repo,
          git_context: {"acme/api", "main"},
          local_fix_fn: fn branch, prompt, cwd ->
            send(parent, {:local_fix_ran, branch, prompt, cwd})
            :ok
          end
        )

      # Open remediation -> Tab 3 times to :local_ai ("Fix Now (Local AI)")
      {:continue, state} = CloudTUI.handle_key(state, {:char, ?R})
      {:continue, state} = CloudTUI.handle_key(state, :tab)
      {:continue, state} = CloudTUI.handle_key(state, :tab)
      {:continue, state} = CloudTUI.handle_key(state, :tab)
      assert state.remediation.mode == :local_ai
      assert Renderer.render(state, {120, 35}) =~ "Fix Now (Local AI)"

      {:continue, state} = CloudTUI.handle_key(state, :enter)
      assert state.modal == nil
      assert state.local_branch =~ "yoke/fix"
      assert state.toast =~ state.local_branch

      assert_receive {:local_fix_ran, branch, prompt, ^repo}
      assert branch == state.local_branch
      assert prompt =~ branch

      {current_branch, 0} = System.cmd("git", ["rev-parse", "--abbrev-ref", "HEAD"], cd: repo)
      assert String.trim(current_branch) == branch
      refute String.trim(current_branch) == "main"
    end

    test "ensure_fix_branch/3 always yields a fresh branch distinct from base_branch" do
      assert CloudTUI.ensure_fix_branch(
               %{"base_branch" => "main", "head_branch" => "main"},
               "pat_12345678"
             ) ==
               "yoke/fix-pat_1234"

      assert CloudTUI.ensure_fix_branch(%{"base_branch" => "main"}, "pat_12345678") ==
               "yoke/fix-pat_1234"

      assert CloudTUI.ensure_fix_branch(
               %{"base_branch" => "main", "head_branch" => "yoke/fix-custom"},
               "pat_12345678"
             ) == "yoke/fix-custom"
    end
  end
end
