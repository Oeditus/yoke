defmodule Yoke.IssueResolveTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Yoke.CLI.Help
  alias Yoke.Config
  alias Yoke.Interaction
  alias Yoke.Interaction.Policy
  alias Yoke.Interaction.TTY
  alias Yoke.IssueResolve

  defmodule TestInteraction do
    @behaviour Yoke.Interaction

    @impl true
    def ask(kind, context) do
      if pid = Process.get(:resolve_test_pid) do
        send(pid, {:interaction_ask, kind, context})
      end

      Process.get(:resolve_test_answer, :deny)
    end
  end

  setup %{tmp_dir: tmp_dir} do
    prior_interaction = Application.get_env(:yoke, :interaction)
    prior_global_cfg = Application.get_env(:yoke, :global_config_path)
    prior_allow_ai = Application.get_env(:yoke, :allow_ai)

    global_cfg_path = Path.join(tmp_dir, "global_config.json")
    workspace_dir = Path.join(tmp_dir, "workspace")
    File.mkdir_p!(workspace_dir)

    Application.put_env(:yoke, :interaction, TestInteraction)
    Application.put_env(:yoke, :global_config_path, global_cfg_path)
    Application.delete_env(:yoke, :allow_ai)

    Process.put(:resolve_test_pid, self())
    Process.put(:resolve_test_answer, :approve)

    on_exit(fn ->
      restore_env(:interaction, prior_interaction)
      restore_env(:global_config_path, prior_global_cfg)
      restore_env(:allow_ai, prior_allow_ai)
    end)

    {:ok, workspace: workspace_dir, global_cfg_path: global_cfg_path}
  end

  defp restore_env(key, nil), do: Application.delete_env(:yoke, key)
  defp restore_env(key, val), do: Application.put_env(:yoke, key, val)

  describe "parse_args/1 and parse_issue_ref/1" do
    test "parses full GitHub issue URLs including fragments and query params" do
      assert {:ok, %{repo: "Oeditus/yoke", number: 42, allow_ai: false}} =
               IssueResolve.parse_args("https://github.com/Oeditus/yoke/issues/42")

      assert {:ok, %{repo: "Oeditus/yoke", number: 42, allow_ai: true}} =
               IssueResolve.parse_args(
                 "https://github.com/Oeditus/yoke/issues/42#issuecomment-999 --allow-ai"
               )

      assert {:ok, %{repo: "org/repo", number: 7, allow_ai: true}} =
               IssueResolve.parse_args(
                 "--allow-ai https://git.corp.example/org/repo/issues/7?ref=abc"
               )
    end

    test "parses owner/repo#number, #number, and bare number formats" do
      assert {:ok, %{repo: "owner/repo", number: 123, allow_ai: false}} =
               IssueResolve.parse_args("owner/repo#123")

      assert {:ok, %{repo: nil, number: 55, allow_ai: false}} = IssueResolve.parse_args("#55")

      assert {:ok, %{repo: nil, number: 55, allow_ai: true}} =
               IssueResolve.parse_args("55 --allow-ai")

      assert {:ok, %{repo: nil, number: 9, allow_ai: true}} =
               IssueResolve.parse_args("--allow-ai #9")
    end

    test "rejects missing, malformed, or unknown flag inputs" do
      assert {:error, msg} = IssueResolve.parse_args("")
      assert msg =~ "Usage: /resolve"

      assert {:error, msg} = IssueResolve.parse_args("--unknown 12")
      assert msg =~ "Unknown flag '--unknown'"

      assert {:error, msg} = IssueResolve.parse_args("0")
      assert msg =~ "Invalid issue number"

      assert {:error, msg} = IssueResolve.parse_args("not-an-issue")
      assert msg =~ "Unrecognized GitHub issue reference"

      assert {:error, msg} = IssueResolve.parse_args("12 34")
      assert msg =~ "Expected a single issue reference"
    end
  end

  describe "Config.allow_ai?/1" do
    test "defaults to false and honors project or global config", %{
      workspace: workspace,
      global_cfg_path: global_cfg_path
    } do
      refute Config.allow_ai?(workspace)

      assert {:ok, _} = Config.put_local("allow_ai", true, workspace)
      assert Config.allow_ai?(workspace)

      assert {:ok, _} = Config.put_local("allow_ai", false, workspace)
      refute Config.allow_ai?(workspace)

      assert {:ok, _} = Config.write_json_atomic(global_cfg_path, %{"allow_ai" => true})
      assert Config.allow_ai?(workspace)
    end
  end

  describe "detect_ai_issue/3" do
    test "flags known AI bot accounts and explicit AI attributions heuristically" do
      bot_issue = sample_issue(author: "copilot[bot]", author_is_bot: true)

      verdict =
        IssueResolve.detect_ai_issue(bot_issue, [],
          chat_fn: fn _, _, _ -> flunk("heuristic should not call LLM") end
        )

      assert verdict.ai_generated == true
      assert verdict.confidence == "high"

      attributed_issue =
        sample_issue(body: "Crash in parser.\n\nGenerated with Claude Code")

      verdict2 =
        IssueResolve.detect_ai_issue(attributed_issue, [],
          chat_fn: fn _, _, _ -> flunk("heuristic should not call LLM") end
        )

      assert verdict2.ai_generated == true
    end

    test "consults LLM classifier for non-heuristic issues" do
      issue =
        sample_issue(body: "Detailed bug report written with suspiciously generic headings.")

      verdict =
        IssueResolve.detect_ai_issue(issue, [],
          chat_fn: fn _msgs, _tools, _opts ->
            {:ok,
             %{
               content:
                 ~s({"ai_generated": true, "confidence": "high", "reason": "generic LLM template"})
             }}
          end
        )

      assert verdict.ai_generated == true
      assert verdict.reason == "generic LLM template"

      low_conf =
        IssueResolve.detect_ai_issue(issue, [],
          chat_fn: fn _msgs, _tools, _opts ->
            {:ok, %{content: ~s({"ai_generated": true, "confidence": "low", "reason": "unsure"})}}
          end
        )

      assert low_conf.ai_generated == false
    end
  end

  describe "run/3 end-to-end workflows" do
    test "closes AI-authored issue as not planned when allow_ai is not enabled", %{
      workspace: workspace
    } do
      issue_json =
        encode_issue_json(
          number: 101,
          title: "AI generated issue",
          body: "Generated with Claude Code\nPlease refactor everything.",
          author: "someone"
        )

      {runner, log_agent} = recording_runner(%{"gh_issue_view" => {issue_json, 0}})

      result =
        IssueResolve.run("https://github.com/Oeditus/yoke/issues/101", nil,
          cwd: workspace,
          cmd_runner: runner,
          io_puts: fn _ -> :ok end,
          resolve_fn: fn _, _ -> flunk("should not resolve rejected AI issue") end
        )

      assert {:ok, %{status: :closed_ai_issue}} = result

      calls = Agent.get(log_agent, &Enum.reverse/1)

      assert Enum.any?(calls, fn {cmd, args} ->
               cmd == "gh" and
                 Enum.take(args, 3) == ["issue", "close", "101"] and
                 "--reason" in args and
                 "not planned" in args and
                 "--comment" in args and
                 Enum.any?(args, &String.contains?(&1, "human"))
             end)

      refute Enum.any?(calls, fn {cmd, args} -> cmd == "gh" and List.first(args) == "pr" end)
    end

    test "proceeds on AI-authored issue when --allow-ai flag is passed", %{workspace: workspace} do
      issue_json =
        encode_issue_json(
          number: 102,
          title: "Fix nil crash",
          body: "Generated with Claude Code\nFix nil crash in parser.",
          author: "someone"
        )

      {:ok, dirty_flag} = Agent.start_link(fn -> false end)

      {runner, log_agent} =
        recording_runner(%{
          "gh_issue_view" => {issue_json, 0},
          "git_dirty_fn" => fn ->
            if Agent.get(dirty_flag, & &1), do: {" M lib/foo.ex\n", 0}, else: {"", 0}
          end,
          "git_commits_ahead" => {"1\n", 0},
          "gh_pr_create" => {"https://github.com/Oeditus/yoke/pull/200\n", 0}
        })

      Process.put(:resolve_test_answer, :approve)

      resolve_fn = fn _pid, _prompt ->
        Agent.update(dirty_flag, fn _ -> true end)

        {:ok,
         %{
           content: """
           Fixed the nil crash.

           ```yoke-resolve-result
           {
             "status": "resolved",
             "comment": "Fixed the nil crash by guarding empty input.",
             "pr_title": "Fix #102: Guard nil input in parser",
             "pr_body": "Guards nil input and adds regression test."
           }
           ```
           """
         }}
      end

      result =
        IssueResolve.run("Oeditus/yoke#102 --allow-ai", nil,
          cwd: workspace,
          cmd_runner: runner,
          resolve_fn: resolve_fn,
          io_puts: fn _ -> :ok end
        )

      assert {:ok,
              %{
                status: :resolved,
                comment_posted: true,
                comment: "Fixed the nil crash by guarding empty input.",
                branch: "fix/issue-102-fix-nil-crash",
                pr_url: "https://github.com/Oeditus/yoke/pull/200"
              }} = result

      assert_receive {:interaction_ask, :resolve_comment, ctx}
      assert ctx.comment == "Fixed the nil crash by guarding empty input."

      calls = Agent.get(log_agent, &Enum.reverse/1)

      assert Enum.any?(calls, fn {cmd, args} ->
               cmd == "gh" and Enum.take(args, 3) == ["issue", "comment", "102"] and
                 "Fixed the nil crash by guarding empty input." in args
             end)

      assert Enum.any?(calls, fn {cmd, args} ->
               cmd == "git" and args == ["push", "-u", "origin", "fix/issue-102-fix-nil-crash"]
             end)

      assert Enum.any?(calls, fn {cmd, args} ->
               cmd == "gh" and Enum.take(args, 2) == ["pr", "create"] and
                 Enum.any?(args, &String.contains?(&1, "Closes Oeditus/yoke#102"))
             end)
    end

    test "proceeds on AI-authored issue when allow_ai: true is set in project or global config",
         %{
           workspace: workspace,
           global_cfg_path: global_cfg_path
         } do
      issue_json =
        encode_issue_json(
          number: 103,
          title: "AI issue allowed by config",
          body: "Generated with Claude Code",
          author: "someone"
        )

      resolve_fn = fn _pid, _prompt ->
        {:ok,
         %{
           content: """
           ```yoke-resolve-result
           {"status": "not_reproducible", "comment": "Could not reproduce on main."}
           ```
           """
         }}
      end

      # 1. Project config
      assert {:ok, _} = Config.put_local("allow_ai", true, workspace)
      {runner1, _} = recording_runner(%{"gh_issue_view" => {issue_json, 0}})

      assert {:ok, %{status: :not_reproducible, comment_posted: true}} =
               IssueResolve.run("103", nil,
                 cwd: workspace,
                 cmd_runner: runner1,
                 resolve_fn: resolve_fn,
                 io_puts: fn _ -> :ok end
               )

      # 2. Global config only
      assert {:ok, _} = Config.put_local("allow_ai", false, workspace)
      assert {:ok, _} = Config.write_json_atomic(global_cfg_path, %{"allow_ai" => true})
      {runner2, _} = recording_runner(%{"gh_issue_view" => {issue_json, 0}})

      assert {:ok, %{status: :not_reproducible, comment_posted: true}} =
               IssueResolve.run("103", nil,
                 cwd: workspace,
                 cmd_runner: runner2,
                 resolve_fn: resolve_fn,
                 io_puts: fn _ -> :ok end
               )
    end

    test "posts amended comment when user edits response during confirmation", %{
      workspace: workspace
    } do
      issue_json =
        encode_issue_json(
          number: 77,
          title: "Edge case in formatter",
          body: "When I run /diff on an empty repo it prints a warning.",
          author: "human-dev"
        )

      {runner, log_agent} =
        recording_runner(%{
          "gh_issue_view" => {issue_json, 0},
          "git_dirty" => {"", 0},
          "git_commits_ahead" => {"1\n", 0},
          "gh_pr_create" => {"https://github.com/Oeditus/yoke/pull/78\n", 0}
        })

      Process.put(
        :resolve_test_answer,
        {:answer, "Thanks for reporting! Fixed in the linked PR."}
      )

      resolve_fn = fn _pid, _prompt ->
        {:ok,
         %{
           content: """
           ```yoke-resolve-result
           {
             "status": "resolved",
             "comment": "Original draft comment.",
             "pr_title": "Fix #77: Handle empty repo in formatter",
             "pr_body": "Handles empty repo cleanly. Closes #77"
           }
           ```
           """
         }}
      end

      chat_fn = fn _msgs, _tools, _opts ->
        {:ok, %{content: ~s({"ai_generated": false, "confidence": "high", "reason": "human"})}}
      end

      result =
        IssueResolve.run("https://github.com/Oeditus/yoke/issues/77", nil,
          cwd: workspace,
          cmd_runner: runner,
          chat_fn: chat_fn,
          resolve_fn: resolve_fn,
          io_puts: fn _ -> :ok end
        )

      assert {:ok,
              %{
                status: :resolved,
                comment: "Thanks for reporting! Fixed in the linked PR.",
                pr_url: "https://github.com/Oeditus/yoke/pull/78"
              }} = result

      calls = Agent.get(log_agent, &Enum.reverse/1)

      assert Enum.any?(calls, fn {cmd, args} ->
               cmd == "gh" and Enum.take(args, 3) == ["issue", "comment", "77"] and
                 "Thanks for reporting! Fixed in the linked PR." in args
             end)
    end

    test "does not push branch or create PR when issue is not reproducible", %{
      workspace: workspace
    } do
      issue_json =
        encode_issue_json(
          number: 88,
          title: "Cannot start server",
          body: "It crashed once on my laptop.",
          author: "human-dev"
        )

      {runner, log_agent} =
        recording_runner(%{
          "gh_issue_view" => {issue_json, 0},
          "git_dirty" => {"", 0},
          "git_commits_ahead" => {"0\n", 0}
        })

      Process.put(:resolve_test_answer, :approve)

      resolve_fn = fn _pid, _prompt ->
        {:ok,
         %{
           content: """
           ```yoke-resolve-result
           {
             "status": "not_reproducible",
             "comment": "Unable to reproduce on current main with the provided steps."
           }
           ```
           """
         }}
      end

      chat_fn = fn _msgs, _tools, _opts ->
        {:ok, %{content: ~s({"ai_generated": false, "confidence": "high", "reason": "human"})}}
      end

      result =
        IssueResolve.run("#88", nil,
          cwd: workspace,
          cmd_runner: runner,
          chat_fn: chat_fn,
          resolve_fn: resolve_fn,
          io_puts: fn _ -> :ok end
        )

      assert {:ok, %{status: :not_reproducible, comment_posted: true}} = result

      calls = Agent.get(log_agent, &Enum.reverse/1)

      assert Enum.any?(calls, fn {cmd, args} ->
               cmd == "gh" and Enum.take(args, 3) == ["issue", "comment", "88"]
             end)

      refute Enum.any?(calls, fn {cmd, args} -> cmd == "git" and List.first(args) == "push" end)
      refute Enum.any?(calls, fn {cmd, args} -> cmd == "gh" and List.first(args) == "pr" end)

      assert Enum.any?(calls, fn {cmd, args} ->
               cmd == "git" and Enum.take(args, 2) == ["branch", "-d"]
             end)
    end

    test "aborts posting and PR creation when user denies confirmation", %{workspace: workspace} do
      issue_json =
        encode_issue_json(
          number: 99,
          title: "Typo in docs",
          body: "Fix typo in README.",
          author: "human-dev"
        )

      {runner, log_agent} = recording_runner(%{"gh_issue_view" => {issue_json, 0}})

      Process.put(:resolve_test_answer, :deny)

      resolve_fn = fn _pid, _prompt ->
        {:ok,
         %{
           content: """
           ```yoke-resolve-result
           {"status": "resolved", "comment": "Fixed typo."}
           ```
           """
         }}
      end

      chat_fn = fn _msgs, _tools, _opts ->
        {:ok, %{content: ~s({"ai_generated": false, "confidence": "high", "reason": "human"})}}
      end

      assert {:ok, %{status: :cancelled}} =
               IssueResolve.run("99", nil,
                 cwd: workspace,
                 cmd_runner: runner,
                 chat_fn: chat_fn,
                 resolve_fn: resolve_fn,
                 io_puts: fn _ -> :ok end
               )

      calls = Agent.get(log_agent, &Enum.reverse/1)

      refute Enum.any?(calls, fn {cmd, args} ->
               cmd == "gh" and Enum.take(args, 2) == ["issue", "comment"]
             end)

      refute Enum.any?(calls, fn {cmd, args} -> cmd == "git" and List.first(args) == "push" end)
      refute Enum.any?(calls, fn {cmd, args} -> cmd == "gh" and List.first(args) == "pr" end)
    end

    test "refuses to run when working tree already has uncommitted changes", %{
      workspace: workspace
    } do
      issue_json =
        encode_issue_json(
          number: 105,
          title: "Dirty tree test",
          body: "Reproducible bug.",
          author: "human-dev"
        )

      {runner, _} =
        recording_runner(%{
          "gh_issue_view" => {issue_json, 0},
          "git_dirty" => {" M unrelated.ex\n", 0}
        })

      chat_fn = fn _msgs, _tools, _opts ->
        {:ok, %{content: ~s({"ai_generated": false, "confidence": "high", "reason": "human"})}}
      end

      assert {:error, reason} =
               IssueResolve.run("105", nil,
                 cwd: workspace,
                 cmd_runner: runner,
                 chat_fn: chat_fn,
                 resolve_fn: fn _, _ -> flunk("should not start resolution on dirty tree") end,
                 io_puts: fn _ -> :ok end
               )

      assert reason =~ "uncommitted changes"
    end
  end

  describe "CLI subcommand integration" do
    test "Main.subcommands/0 exposes resolve as implemented" do
      spec = Yoke.CLI.Main.subcommands()["resolve"]
      assert spec == %{module: Yoke.IssueResolve, fun: :cli_resolve, status: :implemented}
    end

    test "cli_resolve/1 handles --help and usage errors" do
      help_out =
        ExUnit.CaptureIO.capture_io(fn -> assert IssueResolve.cli_resolve(["--help"]) == 0 end)

      assert help_out =~ "Usage: yoke resolve"

      err_out =
        ExUnit.CaptureIO.capture_io(fn -> assert IssueResolve.cli_resolve(["--bogus"]) == 2 end)

      assert err_out =~ "Unknown or malformed option"

      missing_out =
        ExUnit.CaptureIO.capture_io(fn -> assert IssueResolve.cli_resolve([]) == 2 end)

      assert missing_out =~ "Usage: /resolve"
    end
  end

  describe "Interaction and Help integration" do
    test "Interaction.kinds/0 includes :resolve_comment and Policy fails closed" do
      assert :resolve_comment in Interaction.kinds()
      assert Policy.ask(:resolve_comment, %{cwd: "/nonexistent"}) == :deny

      assert Policy.ask(:resolve_comment, %{policy: %{"resolve_comment" => "approve"}}) ==
               :approve
    end

    test "TTY.classify_resolve_comment_selection/2 classifies approve and cancel" do
      assert TTY.classify_resolve_comment_selection("Post comment as-is (Recommended)", "draft") ==
               :approve

      assert TTY.classify_resolve_comment_selection("Cancel (do not post)", "draft") == :deny
    end

    test "/help resolve documents the command and flags" do
      help_text = Help.text("/resolve")
      assert help_text =~ "/resolve"
      assert help_text =~ "--allow-ai"
      assert help_text =~ "allow_ai"
    end
  end

  # ---------------------------------------------------------------------
  # Test Helpers
  # ---------------------------------------------------------------------

  defp sample_issue(overrides) do
    Map.merge(
      %{
        number: 1,
        repo: "Oeditus/yoke",
        title: "Sample issue",
        body: "Steps to reproduce...",
        author: "alice",
        author_is_bot: false,
        state: "OPEN",
        url: "https://github.com/Oeditus/yoke/issues/1",
        labels: [],
        comments: []
      },
      Map.new(overrides)
    )
  end

  defp encode_issue_json(opts) do
    number = Keyword.fetch!(opts, :number)
    title = Keyword.fetch!(opts, :title)
    body = Keyword.fetch!(opts, :body)
    author = Keyword.get(opts, :author, "alice")
    is_bot = Keyword.get(opts, :is_bot, false)

    {:ok, json} =
      Yoke.Json.encode(%{
        "number" => number,
        "title" => title,
        "body" => body,
        "author" => %{"login" => author, "is_bot" => is_bot},
        "state" => "OPEN",
        "url" => "https://github.com/Oeditus/yoke/issues/#{number}",
        "labels" => [],
        "comments" => []
      })

    json
  end

  defp recording_runner(overrides) do
    {:ok, agent} = Agent.start_link(fn -> [] end)

    runner = fn cmd, args, _opts ->
      Agent.update(agent, fn acc -> [{cmd, args} | acc] end)

      case {cmd, args} do
        {"gh", ["issue", "view" | _]} ->
          Map.get(overrides, "gh_issue_view", {"{}", 0})

        {"gh", ["issue", "close" | _]} ->
          Map.get(overrides, "gh_issue_close", {"Closed\n", 0})

        {"gh", ["issue", "comment" | _]} ->
          Map.get(overrides, "gh_issue_comment", {"Commented\n", 0})

        {"gh", ["pr", "create" | _]} ->
          Map.get(overrides, "gh_pr_create", {"https://github.com/Oeditus/yoke/pull/1\n", 0})

        {"git", ["rev-parse", "--is-inside-work-tree"]} ->
          {"true\n", 0}

        {"git", ["branch", "--show-current"]} ->
          {"main\n", 0}

        {"git", ["show-ref", "--verify", "--quiet" | _]} ->
          {"", 1}

        {"git", ["checkout", "-b" | _]} ->
          {"Switched to a new branch\n", 0}

        {"git", ["checkout" | _]} ->
          {"Switched to branch\n", 0}

        {"git", ["branch", "-d" | _]} ->
          {"Deleted branch\n", 0}

        {"git", ["status", "--short"]} ->
          case Map.get(overrides, "git_dirty_fn") do
            fun when is_function(fun, 0) -> fun.()
            _ -> Map.get(overrides, "git_dirty", {"", 0})
          end

        {"git", ["add", "."]} ->
          {"", 0}

        {"git", ["commit", "-m" | _]} ->
          {"[fix 1234567] Fix\n", 0}

        {"git", ["rev-list", "--count" | _]} ->
          Map.get(overrides, "git_commits_ahead", {"1\n", 0})

        {"git", ["push", "-u", "origin" | _]} ->
          {"Branch pushed\n", 0}

        _ ->
          {"", 0}
      end
    end

    {runner, agent}
  end
end
