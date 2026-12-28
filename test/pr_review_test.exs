defmodule Yoke.PRReviewTest do
  use ExUnit.Case, async: true

  alias Yoke.PRReview

  describe "automatic review decisions" do
    test "requests changes for every actionable severity" do
      for severity <- ["high", "medium", "low", "info"] do
        issue = review_finding(%{severity: severity, kind: "issue"})
        body = PRReview.build_pr_comment_body([issue])
        payload = PRReview.build_atomic_review_payload([issue], body)
        assert payload["event"] == "REQUEST_CHANGES"
        assert PRReview.review_event([issue]) == "REQUEST_CHANGES"
        assert PRReview.review_verdict([issue]) == "Changes requested"
        assert payload["body"] =~ "**Code review: Changes requested**"
        assert [%{"body" => comment}] = payload["comments"]
        assert comment =~ PRReview.Markdown.severity_marker(severity)
        refute payload["body"] =~ issue.title
        refute payload["body"] =~ issue.description
        refute payload["body"] =~ issue.fix_suggestion
      end
    end

    test "clean and endorsement-only verdicts are comments, not formal PR approvals" do
      endorsement = review_finding(%{kind: "endorsement", title: "Clean design"})

      for findings <- [[], [endorsement]] do
        body = PRReview.build_pr_comment_body(findings)
        payload = PRReview.build_atomic_review_payload(findings, body)
        assert PRReview.review_verdict(findings) == "Approved"
        assert PRReview.review_event(findings) == "COMMENT"
        assert payload["event"] == "COMMENT"
        assert payload["body"] =~ "**Code review: Approved**"
        assert payload["body"] =~ "No actionable issues found."
      end
    end

    test "keeps off-diff details and fixes once without duplicating inline comments" do
      inline = review_finding()
      off_diff = review_finding(%{file: "lib/deleted.ex", line: nil, title: "Missing cleanup"})
      findings = [inline, off_diff]
      body = PRReview.build_pr_comment_body(findings)
      valid_lines = MapSet.new([{inline.file, inline.line}])
      payload = PRReview.build_atomic_review_payload(findings, body, :derived, valid_lines)

      assert [_] = payload["comments"]
      refute payload["body"] =~ inline.title
      assert [_, _] = String.split(payload["body"], off_diff.title)
      assert payload["body"] =~ off_diff.fix_suggestion
      assert payload["event"] == "REQUEST_CHANGES"
    end

    test "explicit COMMENT or nil event retains COMMENT even with actionable issues" do
      issue = review_finding(%{severity: "high", kind: "issue"})
      body = PRReview.build_pr_comment_body([issue])

      for event <- ["COMMENT", nil] do
        payload = PRReview.build_atomic_review_payload([issue], body, event)
        assert payload["event"] == "COMMENT"
      end
    end

    test "renders code fix suggestions in regular code fences for off-diff sidenotes and suggestion fences for inline comments" do
      inline =
        review_finding(%{
          file: "lib/live.ex",
          line: 10,
          fix_suggestion: "def handle_call(:ping, _from, state), do: {:reply, :pong, state}"
        })

      off_diff =
        review_finding(%{
          file: "lib/deleted.ex",
          line: nil,
          title: "Missing cleanup",
          fix_suggestion: "def cleanup, do: :ok"
        })

      findings = [inline, off_diff]
      body = PRReview.build_pr_comment_body(findings)
      valid_lines = MapSet.new([{inline.file, inline.line}])
      payload = PRReview.build_atomic_review_payload(findings, body, :derived, valid_lines)

      assert [%{"body" => inline_body}] = payload["comments"]

      assert inline_body =~
               "```suggestion\ndef handle_call(:ping, _from, state), do: {:reply, :pong, state}\n```"

      refute payload["body"] =~ "```suggestion"
      assert payload["body"] =~ "```elixir\ndef cleanup, do: :ok\n```"
    end
  end

  describe "author-relative review decisions" do
    test "a change request on the reviewing account's own PR degrades to a comment" do
      issue = review_finding(%{severity: "high", kind: "issue"})
      own = own_pr_context("author")

      assert PRReview.Context.own_pr?(own)
      assert PRReview.Context.review_event(own, [issue]) == :comment
      assert PRReview.Context.review_event(own, [issue], :approve) == :comment
      assert PRReview.Context.review_event(own, [], :approve) == :comment
      assert PRReview.Context.ownership_notice(own) =~ "your own pull request"

      # The verdict itself never depends on the publishing permission.
      assert PRReview.review_event([issue]) == "REQUEST_CHANGES"
      assert PRReview.review_verdict([issue]) == "Changes requested"
    end

    test "someone else's PR keeps the formal change request" do
      issue = review_finding(%{severity: "high", kind: "issue"})
      foreign = own_pr_context("someone-else")

      refute PRReview.Context.own_pr?(foreign)
      assert PRReview.Context.review_event(foreign, [issue]) == :request_changes
      assert PRReview.Context.ownership_notice(foreign) == nil
    end

    test "clean reviews approve foreign PRs and stay comments on own PRs" do
      endorsement = review_finding(%{kind: "endorsement", title: "Clean design"})

      for {author, expected_approve} <- [{"author", :comment}, {"someone-else", :approve}] do
        context = own_pr_context(author)

        for findings <- [[], [endorsement]] do
          assert PRReview.Context.review_event(context, findings) == :comment
          assert PRReview.Context.review_event(context, findings, :approve) == expected_approve
        end
      end
    end

    test "unknown identities never silently drop a change request" do
      issue = review_finding(%{severity: "high", kind: "issue"})

      for {author, viewer} <- [{nil, "author"}, {"author", nil}, {nil, nil}] do
        context = own_pr_context(author, viewer)
        refute PRReview.Context.own_pr?(context)
        assert PRReview.Context.review_event(context, [issue]) == :request_changes
        assert PRReview.Context.ownership_notice(context) == nil
      end

      refute PRReview.Context.own_pr?(%{})
    end

    test "a downgraded review body explains why it is a comment" do
      issue = review_finding(%{severity: "high", kind: "issue"})
      notice = PRReview.Context.ownership_notice(own_pr_context("author"))
      body = PRReview.build_pr_comment_body([issue], "", ownership_notice: notice)

      assert body =~ "**Code review: Changes requested**"
      assert body =~ "> GitHub does not allow requesting changes on your own pull request"

      plain = PRReview.build_pr_comment_body([issue], "")
      refute plain =~ "your own pull request"
    end

    test "only ownership refusals are recognised" do
      assert PRReview.ownership_rejection?(
               ~s({"message":"Unprocessable Entity","errors":["Review Can not request changes on your own pull request"]})
             )

      refute PRReview.ownership_rejection?("Validation Failed: line must be part of the diff")
      refute PRReview.ownership_rejection?(nil)
    end
  end

  describe "prompt_instructions/0" do
    test "returns prompt instructions containing structured findings format" do
      instructions = PRReview.prompt_instructions()
      assert is_binary(instructions)
      assert String.contains?(instructions, "Structured Findings Payload")
      assert String.contains?(instructions, "```json findings")
      assert String.contains?(instructions, "fix_suggestion")
    end
  end

  describe "parse_findings/1" do
    test "parses findings from ```json findings``` block" do
      review_md = """
      # Executive Summary
      Great PR with minor issues.

      ```json findings
      [
        {
          "id": 1,
          "file": "lib/yoke/git.ex",
          "line": 42,
          "title": "Unhandled System.cmd error",
          "description": "System.cmd might raise if git is missing.",
          "severity": "medium",
          "fix_suggestion": "Wrap in try/rescue block."
        },
        {
          "id": 2,
          "file": "lib/yoke/cli/repl.ex",
          "line": 700,
          "title": "Missing nil check",
          "description": "Variable could be nil.",
          "severity": "high",
          "fix_suggestion": "Add guard clause."
        }
      ]
      ```
      """

      findings = PRReview.parse_findings(review_md)
      assert length(findings) == 2

      [f1, f2] = findings
      assert f1.id == 1
      assert f1.file == "lib/yoke/git.ex"
      assert f1.line == 42
      assert f1.title == "Unhandled System.cmd error"
      assert f1.severity == "medium"
      assert f1.fix_suggestion == "Wrap in try/rescue block."

      assert f2.id == 2
      assert f2.file == "lib/yoke/cli/repl.ex"
      assert f2.line == 700
      assert f2.severity == "high"
    end

    test "parses findings from <findings> tags" do
      review_md = """
      <findings>
      [
        {
          "id": 1,
          "file": "lib/foo.ex",
          "line": 10,
          "title": "Syntax warning",
          "description": "Deprecated function call.",
          "severity": "low",
          "fix_suggestion": "Use new_fn/0 instead."
        }
      ]
      </findings>
      """

      findings = PRReview.parse_findings(review_md)
      assert length(findings) == 1
      assert Enum.at(findings, 0).file == "lib/foo.ex"
    end

    test "unstructured bullets are never manufactured into actionable findings" do
      review_md = """
      # Risk & Edge Case Assessment
      - **`lib/yoke/git.ex:42`** Uncaught error: System.cmd might fail without rescue
      - **`lib/yoke/cli.ex:10`** Refactor recommendation: simplify pattern match
      """

      assert PRReview.parse_findings(review_md) == []
      assert {:error, _} = PRReview.Findings.parse(review_md)
    end
  end

  describe "build_fix_prompt/1" do
    test "constructs prompt with preamble and accepted findings list" do
      accepted = [
        %{
          id: 1,
          file: "lib/yoke/git.ex",
          line: 42,
          title: "Unhandled System.cmd error",
          description: "System.cmd might raise if git is missing.",
          severity: "medium",
          fix_suggestion: "Wrap in try/rescue block."
        }
      ]

      prompt = PRReview.build_fix_prompt(accepted)

      assert String.contains?(
               prompt,
               "There are some issues found by Yoke, please examine and apply when you see fit:"
             )

      assert String.contains?(prompt, "1. [Unhandled System.cmd error]")
      assert String.contains?(prompt, "File: lib/yoke/git.ex:42")
      assert String.contains?(prompt, "Suggested Fix: Wrap in try/rescue block.")
    end

    test "returns empty string when accepted findings list is empty" do
      assert PRReview.build_fix_prompt([]) == ""
    end

    test "includes both file name and line number for every finding" do
      accepted = [
        %{
          id: 1,
          file: "lib/yoke/git.ex",
          line: 42,
          title: "With line",
          description: "d",
          severity: "medium",
          fix_suggestion: ""
        },
        %{
          id: 2,
          file: "lib/yoke/cli.ex",
          line: nil,
          title: "Without line",
          description: "d",
          severity: "low",
          fix_suggestion: ""
        }
      ]

      prompt = PRReview.build_fix_prompt(accepted)

      assert String.contains?(prompt, "File: lib/yoke/git.ex:42")
      # A file with no line still names the file and flags the missing line.
      assert String.contains?(prompt, "File: lib/yoke/cli.ex")
      assert String.contains?(prompt, "line number unavailable")
    end

    test "never truncates finding titles, however long" do
      long_title =
        "This is an extremely long finding title that far exceeds any reasonable " <>
          "single-line width and must therefore be preserved verbatim in full"

      accepted = [
        %{
          id: 1,
          file: "lib/yoke/git.ex",
          line: 42,
          title: long_title,
          description: "d",
          severity: "medium",
          fix_suggestion: ""
        }
      ]

      prompt = PRReview.build_fix_prompt(accepted)

      assert String.contains?(prompt, "1. [#{long_title}]")
    end
  end

  describe "build_pr_comment_body/3" do
    test "constructs markdown PR review comment with assistant name" do
      accepted = [
        %{
          id: 1,
          file: "lib/yoke/git.ex",
          line: 42,
          title: "Unhandled System.cmd error",
          description: "System.cmd might raise if git is missing.",
          severity: "medium",
          fix_suggestion: "Wrap in try/rescue block."
        }
      ]

      fix_prompt = PRReview.build_fix_prompt(accepted)
      pr_body = PRReview.build_pr_comment_body(accepted, fix_prompt)

      assert String.contains?(pr_body, "## 🪢 Review from Robby Ott")
      assert pr_body =~ "There are some comments left."
      refute pr_body =~ "Unhandled"
      refute pr_body =~ "Recommended Fix Prompt"

      custom_body = PRReview.build_pr_comment_body(accepted, fix_prompt, assistant_name: "Alice")
      assert String.contains?(custom_body, "## 🪢 Review from Alice")
    end
  end

  describe "interactive_review/2" do
    test "returns empty lists when findings list is empty" do
      assert {:ok, [], []} = PRReview.interactive_review([])
    end

    test "auto-answers in non-interactive / god mode" do
      findings = [
        %{
          id: 1,
          file: "lib/test.ex",
          line: 1,
          title: "Test Issue",
          description: "Desc",
          severity: "high",
          fix_suggestion: "Fix"
        }
      ]

      assert {:ok, accepted, declined} = PRReview.interactive_review(findings)
      assert length(accepted) + length(declined) == 1
    end
  end

  describe "detect_pr/2" do
    test "runs gh pr view command safely" do
      res = PRReview.detect_pr("HEAD")
      assert match?({:ok, _}, res) or match?({:error, _}, res)
    end
  end

  describe "parse_diff_right_lines/1" do
    test "correctly parses right-side lines from unified diff" do
      diff =
        """
        diff --git a/lib/test.ex b/lib/test.ex
        index 1234567..89abcdef 100644
        --- a/lib/test.ex
        +++ b/lib/test.ex
        @@ -10,4 +10,5 @@ defmodule Test do
         context_line_10
        - deleted_line
        + added_line_11
        + added_line_12
         context_line_13
        """

      lines = PRReview.parse_diff_right_lines(diff)

      assert MapSet.member?(lines, {"lib/test.ex", 10})
      assert MapSet.member?(lines, {"lib/test.ex", 11})
      assert MapSet.member?(lines, {"lib/test.ex", 12})
      assert MapSet.member?(lines, {"lib/test.ex", 13})
      refute MapSet.member?(lines, {"lib/test.ex", 9})
      refute MapSet.member?(lines, {"lib/test.ex", 14})
    end
  end

  describe "build_atomic_review_payload/4" do
    test "constructs review JSON payload with inline comments on valid diff lines" do
      findings = [
        %{
          id: 1,
          file: "lib/test.ex",
          line: 11,
          title: "Style issue",
          description: "Use pattern matching",
          severity: "medium",
          fix_suggestion: "def foo(:bar), do: :ok"
        },
        %{
          id: 2,
          file: "lib/other.ex",
          line: 99,
          title: "Outside diff issue",
          description: "Old code has a bug",
          severity: "low",
          fix_suggestion: ""
        }
      ]

      valid_lines = MapSet.new([{"lib/test.ex", 11}])

      payload =
        PRReview.build_atomic_review_payload(
          findings,
          "## Summary",
          "APPROVE",
          valid_lines
        )

      assert payload["event"] == "APPROVE"
      assert length(payload["comments"]) == 1

      [c] = payload["comments"]
      assert c["path"] == "lib/test.ex"
      assert c["line"] == 11
      assert c["side"] == "RIGHT"
      assert String.contains?(c["body"], "```suggestion")
      assert String.contains?(c["body"], "def foo(:bar), do: :ok")

      # Finding 2 should be in body sidenotes
      assert String.contains?(payload["body"], "Outside diff issue")
    end

    test "omits the General Observations section when sidenotes duplicate the summary" do
      findings = [
        %{
          id: 1,
          file: "lib/other.ex",
          line: 99,
          title: "Outside diff issue",
          description: "Old code has a bug",
          severity: "low",
          fix_suggestion: ""
        }
      ]

      # The summary body already mentions this finding by title, so the
      # off-diff sidenotes section would be an exact duplicate and must be
      # suppressed entirely.
      review_body =
        "### Findings Summary & Accepted Issues\n" <>
          "- **1. [LOW]** `lib/other.ex`:99 - **Outside diff issue**: Old code has a bug"

      payload =
        PRReview.build_atomic_review_payload(
          findings,
          review_body,
          "COMMENT",
          MapSet.new()
        )

      refute String.contains?(payload["body"], "General Observations & Out-of-Diff Notes")
      assert payload["body"] == review_body
    end

    test "publishes the General Observations section only for novel sidenotes" do
      findings = [
        %{
          id: 1,
          file: "lib/other.ex",
          line: 99,
          title: "Outside diff issue",
          description: "Old code has a bug",
          severity: "low",
          fix_suggestion: ""
        }
      ]

      payload =
        PRReview.build_atomic_review_payload(
          findings,
          "## Summary with no findings listed",
          "COMMENT",
          MapSet.new()
        )

      assert String.contains?(payload["body"], "General Observations & Out-of-Diff Notes")
      assert String.contains?(payload["body"], "Outside diff issue")
    end
  end

  describe "prompt_instructions self-critique and tone" do
    test "contains self-critique rules, typography enforcement, and tone guidelines" do
      prompt = PRReview.prompt_instructions()
      assert String.contains?(prompt, "Self-Critique Checklist")
      assert String.contains?(prompt, "em dashes (—)")
      assert String.contains?(prompt, "typographic quotes (“ ” and ‘ ’)")
      assert String.contains?(prompt, "Ask rather than assert")
      assert String.contains?(prompt, "Tone & Comment Phrasing Rules")
      assert String.contains?(prompt, "Subtitles must match their content")
      assert String.contains?(prompt, "Markdown formatting for GitHub PR comments")
      assert String.contains?(prompt, "Backticks for code pieces")
      assert String.contains?(prompt, "Code fences for multiline snippets")
      assert String.contains?(prompt, "Praise outstanding code")
      assert String.contains?(prompt, "No emojis")
      assert String.contains?(prompt, ~s(kind: "endorsement"))
      assert String.contains?(prompt, "Never include them in any suggested AI prompt")
      refute String.contains?(prompt, "\u2764")
      refute String.contains?(prompt, ":+1:")
    end
  end

  describe "markdown formatting of inline comments and summaries" do
    test "formats short code pieces in backticks and multiline code in fences" do
      findings = [
        %{
          id: 1,
          file: "apps/api/lib/drawer.ex",
          line: 930,
          title: "Drawer sends itself a :comment_event message with no handle_info/2",
          description:
            "mark_read/2 calls send(self(), {:comment_event, %{event: :read, ...}}). self() inside a LiveComponent is the LiveView process, and Drawer defines no handle_info/2.",
          severity: "high",
          fix_suggestion: """
          @impl true
          def handle_info({:comment_event, event}, socket) do
            {:ok, handle_comment_event(socket, event)}
          end
          """
        }
      ]

      valid_lines = MapSet.new([{"apps/api/lib/drawer.ex", 930}])
      pr_body = PRReview.build_pr_comment_body(findings)
      payload = PRReview.build_atomic_review_payload(findings, pr_body, "COMMENT", valid_lines)

      # Details appear only inline, not duplicated in the top-level summary.
      refute pr_body =~ ":comment_event"
      refute pr_body =~ "handle_info/2"

      # Inline comment formatting
      [c] = payload["comments"]
      assert String.contains?(c["body"], "`:comment_event`")
      assert String.contains?(c["body"], "`handle_info/2`")
      assert String.contains?(c["body"], "`mark_read/2`")
      assert String.contains?(c["body"], "`LiveComponent`")
      assert String.contains?(c["body"], "`LiveView`")
      assert String.contains?(c["body"], "```")
      assert String.contains?(c["body"], "def handle_info")
    end
  end

  describe "endorsement separation" do
    test "normalizes explicit endorsements and clears spurious fix suggestions" do
      review = """
      ```json findings
      #{Yoke.Json.encode!([Map.merge(review_finding(), %{kind: "endorsement", title: "Clean design", fix_suggestion: "Keep this design."}), Map.merge(review_finding(), %{kind: "issue"})])}
      ```
      """

      assert [endorsement, issue] = PRReview.parse_findings(review)
      assert endorsement.kind == "endorsement"
      assert endorsement.fix_suggestion == ""
      assert issue.kind == "issue"
      assert PRReview.actionable_findings([endorsement, issue]) == [issue]
    end

    test "recognizes legacy informational praise but preserves explicit informational issues" do
      praise = review_finding(%{severity: " INFO ", fix_suggestion: "  "})
      explicit_issue = Map.put(praise, :kind, "issue")
      info_with_fix = Map.put(praise, :fix_suggestion, "Add a guard.")
      low_without_fix = review_finding(%{severity: "low", fix_suggestion: ""})

      assert PRReview.endorsement?(praise)
      refute PRReview.endorsement?(explicit_issue)
      refute PRReview.endorsement?(info_with_fix)
      refute PRReview.endorsement?(low_without_fix)
      assert PRReview.build_fix_prompt([praise]) == ""

      assert PRReview.actionable_findings([
               praise,
               explicit_issue,
               info_with_fix,
               low_without_fix
             ]) ==
               [explicit_issue, info_with_fix, low_without_fix]
    end

    test "empty structured payload is authoritative even when prose mentions tests or fixes" do
      for payload <- ["```json findings\n[]\n```", "<findings>[]</findings>", "```json\n[]\n```"] do
        assert PRReview.parse_findings("# Kudos\n- Great error handling and tests.\n" <> payload) ==
                 []
      end
    end

    test "praise and issue-like prose require a structured payload" do
      review = """
      ## Positive Highlights & Kudos
      ### Error handling
      - Excellent error handling and tests in lib/good.ex:10
      ## Risk & Edge Case Assessment
      - lib/bad.ex:12 Missing error handling
      """

      assert PRReview.parse_findings(review) == []
      assert {:error, _} = PRReview.Findings.parse(review)
    end

    test "fix prompts include only issues and renumber after filtering" do
      endorsement = review_finding(%{kind: "endorsement", title: "Clean design"})
      issue = review_finding()
      prompt = PRReview.build_fix_prompt([endorsement, issue])

      assert prompt =~ "1. [Unhandled error]"
      refute prompt =~ "Clean design"
      refute prompt =~ "2. ["
    end

    test "GitHub body does not duplicate issues, endorsements or stale fix prompts" do
      endorsement = review_finding(%{kind: "endorsement", title: "Clean design"})
      issue = review_finding()

      body =
        PRReview.build_pr_comment_body(
          [endorsement, issue],
          "Fix everything including Clean design"
        )

      assert body =~ "There are some comments left."
      refute body =~ "Unhandled error"
      refute body =~ "Clean design"
      refute body =~ "Recommended Fix Prompt"
    end

    test "endorsement-only GitHub reviews have no fix-prompt section" do
      endorsement = review_finding(%{kind: "endorsement", title: "Clean design"})
      body = PRReview.build_pr_comment_body([endorsement], "Stale prompt")

      assert body =~ "No actionable issues found."
      refute body =~ "Clean design"
      refute body =~ "Recommended Fix Prompt"
      refute body =~ "Stale prompt"
    end

    test "GitHub payload keeps branding and severity circles without decorative emojis" do
      issue =
        review_finding(%{
          title: "Unhandled error \u{1F680}",
          description: "Missing guard \u2764\uFE0F :warning:",
          fix_suggestion: "Add a guard. :+1:"
        })

      endorsement =
        review_finding(%{
          kind: "endorsement",
          title: "Clean design \u{1FAA2}",
          description: "Great tests \u{1F44D}\u{1F3FD}"
        })

      findings = [issue, endorsement]

      body =
        PRReview.build_pr_comment_body(findings, PRReview.build_fix_prompt(findings),
          assistant_name: "Reviewer \u{1F680}"
        )

      payload = PRReview.build_atomic_review_payload(findings, body)

      assert String.starts_with?(payload["body"], "## \u{1FAA2} Review from Reviewer")
      [_header | lines] = String.split(payload["body"], "\n")
      assert Yoke.PRReview.Markdown.strip_emojis(Enum.join(lines, "\n")) == Enum.join(lines, "\n")
      assert [_, _] = payload["comments"]

      for comment <- payload["comments"] do
        assert comment["body"] =~ "🟡"
        assert Yoke.PRReview.Markdown.sanitize_review_body(comment["body"]) == comment["body"]
        refute comment["body"] =~ "🚀"
        refute comment["body"] =~ "🪢"
        refute comment["body"] =~ ":warning:"
        refute comment["body"] =~ ":+1:"
      end
    end

    test "out-of-diff observations and arbitrary review bodies are sanitized" do
      finding = review_finding(%{title: "Unhandled error \u{1F680}"})

      payload =
        PRReview.build_atomic_review_payload(
          [finding],
          "## Summary :warning:",
          "COMMENT",
          MapSet.new()
        )

      assert payload["body"] =~ "General Observations & Out-of-Diff Notes"
      assert payload["body"] == Yoke.PRReview.Markdown.sanitize_review_body(payload["body"])
      assert payload["body"] =~ "🟡"
    end

    test "emoji removal does not duplicate out-of-diff endorsements in general notes" do
      endorsement = review_finding(%{kind: "endorsement", title: "Clean design \u{1F680}"})
      body = PRReview.build_pr_comment_body([endorsement])
      payload = PRReview.build_atomic_review_payload([endorsement], body, "COMMENT", MapSet.new())
      assert payload["body"] =~ "General Observations & Out-of-Diff Notes"
      assert [_, _] = String.split(payload["body"], "Clean design")
    end
  end

  describe "peer review comments filtering and silent drop" do
    test "format_peer_comments_for_prompt/1 returns formatted markdown section" do
      peer_comments = [
        %{
          type: :inline,
          author: "alice",
          file: "lib/yoke/git.ex",
          line: 42,
          body: "System.cmd might raise if git binary is not found on PATH."
        },
        %{
          type: :review,
          author: "bob",
          file: nil,
          line: nil,
          body: "Please verify that error handling is robust."
        }
      ]

      section = PRReview.format_peer_comments_for_prompt(peer_comments)

      assert String.contains?(section, "Existing Peer Review Comments on PR Page")
      assert String.contains?(section, "CRITICAL REQUIREMENT")
      assert String.contains?(section, "`lib/yoke/git.ex:42`")
      assert String.contains?(section, "@alice")
      assert String.contains?(section, "@bob")
      assert String.contains?(section, "System.cmd might raise")
    end

    test "format_peer_comments_for_prompt/1 returns empty string when peer comments are empty" do
      assert PRReview.format_peer_comments_for_prompt([]) == ""
      assert PRReview.format_peer_comments_for_prompt(nil) == ""
    end

    test "format_pr_conversation_for_prompt/1 formats full chronological conversation with replies" do
      conversation = [
        %{
          id: 10,
          in_reply_to_id: nil,
          type: :review,
          file: nil,
          line: nil,
          author: "yoke-bot",
          is_pr_author: false,
          state: "CHANGES_REQUESTED",
          body: "Please handle empty input."
        },
        %{
          id: 11,
          in_reply_to_id: nil,
          type: :inline,
          file: "lib/foo.ex",
          line: 12,
          author: "yoke-bot",
          is_pr_author: false,
          state: nil,
          body: "This can raise on nil."
        },
        %{
          id: 12,
          in_reply_to_id: 11,
          type: :inline,
          file: "lib/foo.ex",
          line: 12,
          author: "dev",
          is_pr_author: true,
          state: nil,
          body: "Fixed by adding pattern match."
        }
      ]

      section = PRReview.format_pr_conversation_for_prompt(conversation)
      assert section =~ "Prior Pull Request Conversation & Reviews"
      assert section =~ "[Review (CHANGES_REQUESTED) on General / PR Summary by @yoke-bot]"
      assert section =~ "[Inline on `lib/foo.ex:12` by @dev (PR author) (reply to #2)]"
      assert section =~ "Fixed by adding pattern match."
      assert PRReview.format_pr_conversation_for_prompt([]) == ""
      assert PRReview.format_pr_conversation_for_prompt(nil) == ""
    end

    test "silently drops finding matching inline comment on exact same line with shared code tokens" do
      peer_comments = [
        %{
          type: :inline,
          author: "alice",
          file: "lib/yoke/git.ex",
          line: 42,
          body: "System.cmd might raise ErlangError if git is missing."
        }
      ]

      finding = %{
        id: 1,
        file: "lib/yoke/git.ex",
        line: 42,
        title: "Unhandled System.cmd error",
        description: "System.cmd might raise if git is missing.",
        severity: "medium",
        fix_suggestion: "Wrap in try/rescue block."
      }

      assert PRReview.finding_already_reported?(finding, peer_comments)
      assert PRReview.drop_already_reported([finding], peer_comments) == []
    end

    test "silently drops finding matching inline comment with github suggestion on same line" do
      peer_comments = [
        %{
          type: :inline,
          author: "am-kantox",
          file: "install.sh",
          line: 19,
          body:
            "```suggestion\n    git clone https://github.com/Oeditus/dsh.git \"$INSTALL_DIR\"\n```"
        }
      ]

      finding = %{
        id: 1,
        file: "install.sh",
        line: 19,
        title: "Incorrect repository URL in install script",
        description: "The clone target should point to dsh instead of ragex.",
        severity: "high",
        fix_suggestion: "git clone https://github.com/Oeditus/dsh.git \"$INSTALL_DIR\""
      }

      assert PRReview.finding_already_reported?(finding, peer_comments)
      assert PRReview.drop_already_reported([finding], peer_comments) == []
    end

    test "silently drops finding matching comment on nearby line (within 5 lines) sharing code identifiers" do
      peer_comments = [
        %{
          type: :inline,
          author: "reviewer_1",
          file: "lib/yoke/pr_review.ex",
          line: 505,
          body: "Check build_atomic_review_payload when valid_diff_lines is empty."
        }
      ]

      finding = %{
        id: 1,
        file: "lib/yoke/pr_review.ex",
        line: 503,
        title: "build_atomic_review_payload handling",
        description: "Make sure build_atomic_review_payload handles nil gracefully.",
        severity: "medium",
        fix_suggestion: ""
      }

      assert PRReview.finding_already_reported?(finding, peer_comments)
      assert PRReview.drop_already_reported([finding], peer_comments) == []
    end

    test "silently drops finding when PR review summary mentions file and issue" do
      peer_comments = [
        %{
          type: :review,
          author: "reviewer_2",
          file: nil,
          line: nil,
          body: "In lib/yoke/git.ex, unhandled System.cmd call might crash the process."
        }
      ]

      finding = %{
        id: 1,
        file: "lib/yoke/git.ex",
        line: 42,
        title: "Unhandled System.cmd call",
        description: "Process might crash if git is absent.",
        severity: "high",
        fix_suggestion: ""
      }

      assert PRReview.finding_already_reported?(finding, peer_comments)
      assert PRReview.drop_already_reported([finding], peer_comments) == []
    end

    test "silently drops finding when comment mentions exact issue title" do
      peer_comments = [
        %{
          type: :issue,
          author: "reviewer_3",
          file: nil,
          line: nil,
          body: "We already know about: Missing validation check in token exchange."
        }
      ]

      finding = %{
        id: 1,
        file: "lib/auth.ex",
        line: 80,
        title: "Missing validation check in token exchange",
        description: "Token exchange should validate client id.",
        severity: "high",
        fix_suggestion: ""
      }

      assert PRReview.finding_already_reported?(finding, peer_comments)
      assert PRReview.drop_already_reported([finding], peer_comments) == []
    end

    test "keeps novel findings while silently dropping already reported ones" do
      peer_comments = [
        %{
          type: :inline,
          author: "reviewer_1",
          file: "lib/yoke/git.ex",
          line: 42,
          body: "System.cmd might raise if git is missing."
        }
      ]

      already_reported = %{
        id: 1,
        file: "lib/yoke/git.ex",
        line: 42,
        title: "Unhandled System.cmd error",
        description: "System.cmd might raise if git is missing.",
        severity: "medium",
        fix_suggestion: "Wrap in try/rescue block."
      }

      novel = %{
        id: 2,
        file: "lib/yoke/cli/repl.ex",
        line: 850,
        title: "Unchecked pattern match in command dispatcher",
        description: "Invalid input will trigger FunctionClauseError.",
        severity: "high",
        fix_suggestion: "Add catch-all clause."
      }

      result = PRReview.drop_already_reported([already_reported, novel], peer_comments)
      assert length(result) == 1
      assert hd(result).id == 2
      assert hd(result).file == "lib/yoke/cli/repl.ex"
    end

    test "does not drop finding when comment is on different file or unrelated line" do
      peer_comments = [
        %{
          type: :inline,
          author: "reviewer_1",
          file: "lib/other.ex",
          line: 10,
          body: "Typo in comment: fix spelling."
        }
      ]

      finding = %{
        id: 1,
        file: "lib/yoke/git.ex",
        line: 42,
        title: "Unhandled System.cmd error",
        description: "System.cmd might raise if git is missing.",
        severity: "medium",
        fix_suggestion: ""
      }

      refute PRReview.finding_already_reported?(finding, peer_comments)
      assert PRReview.drop_already_reported([finding], peer_comments) == [finding]
    end

    test "does not drop finding when comment is pure praise" do
      peer_comments = [
        %{
          type: :inline,
          author: "reviewer_1",
          file: "lib/yoke/git.ex",
          line: 42,
          body: "LGTM! Looks good to me."
        }
      ]

      finding = %{
        id: 1,
        file: "lib/yoke/git.ex",
        line: 42,
        title: "Unhandled System.cmd error",
        description: "System.cmd might raise if git is missing.",
        severity: "medium",
        fix_suggestion: ""
      }

      refute PRReview.finding_already_reported?(finding, peer_comments)
      assert PRReview.drop_already_reported([finding], peer_comments) == [finding]
    end

    test "returns findings unchanged when peer comments list is empty" do
      findings = [
        %{
          id: 1,
          file: "lib/test.ex",
          line: 1,
          title: "Issue",
          description: "Desc",
          severity: "low",
          fix_suggestion: ""
        }
      ]

      assert PRReview.drop_already_reported(findings, []) == findings
      assert PRReview.drop_already_reported(findings, nil) == findings
    end
  end

  describe "/review tuning options" do
    test "parse_review_args/2 merges config defaults with CLI flags" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "review_opts_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)

      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      assert :ok =
               Yoke.Config.save_config(
                 %{
                   "review_post_summary" => true,
                   "review_poster_name" => "Config Bot",
                   "review_poster_icon" => "🤖"
                 },
                 tmp_dir
               )

      assert {:ok, "142", opts} =
               PRReview.parse_review_args(
                 "142 --no-summary --no-endorsements --robot-instructions --no-inline --poster-name \"Flag Bot\" --poster-icon 🔍",
                 tmp_dir
               )

      assert opts[:post_summary] == false
      assert opts[:post_endorsements] == false
      assert opts[:robot_instructions] == true
      assert opts[:post_inline_comments] == false
      assert opts[:poster_name] == "Flag Bot"
      assert opts[:poster_icon] == "🔍"

      assert {:ok, "main HEAD", default_opts} = PRReview.parse_review_args("main HEAD", tmp_dir)
      assert default_opts[:post_summary] == true
      assert default_opts[:poster_name] == "Config Bot"
      assert default_opts[:poster_icon] == "🤖"

      assert {:error, msg} = PRReview.parse_review_args("142 --bogus", tmp_dir)
      assert msg =~ "--bogus"
    end

    test "post_summary: false omits summary when findings exist, but keeps summary when clean" do
      issue = review_finding()

      assert PRReview.build_pr_comment_body([issue], "", post_summary: false) == ""

      clean_body = PRReview.build_pr_comment_body([], "", post_summary: false)
      assert clean_body =~ "No actionable issues found."
    end

    test "post_endorsements: false drops endorsements without affecting review decision" do
      issue = review_finding(%{id: 1, title: "Bug", line: 10})
      endorsement = review_finding(%{id: 2, kind: "endorsement", title: "Great tests", line: 20})

      payload =
        PRReview.build_atomic_review_payload(
          [issue, endorsement],
          "",
          :derived,
          nil,
          post_endorsements: false
        )

      assert payload["event"] == "REQUEST_CHANGES"
      assert [%{"line" => 10, "body" => inline_body}] = payload["comments"]
      assert inline_body =~ "Bug"

      # Endorsement-only with post_endorsements: false posts clean summary
      clean_body =
        PRReview.build_pr_comment_body([endorsement], "",
          post_endorsements: false,
          post_summary: false
        )

      assert clean_body =~ "No actionable issues found."

      clean_payload =
        PRReview.build_atomic_review_payload(
          [endorsement],
          clean_body,
          :derived,
          nil,
          post_endorsements: false
        )

      assert clean_payload["event"] == "COMMENT"
      assert clean_payload["comments"] == []
    end

    test "robot_instructions: true includes Recommended Fix Prompt in summary when issues exist" do
      issue = review_finding(%{title: "Nil deref"})
      endorsement = review_finding(%{id: 2, kind: "endorsement", title: "Clean code"})

      body =
        PRReview.build_pr_comment_body([issue, endorsement], "",
          post_summary: true,
          robot_instructions: true
        )

      assert body =~ "### Recommended Fix Prompt"
      assert body =~ "Nil deref"
      refute body =~ "Clean code"

      endorsement_only =
        PRReview.build_pr_comment_body([endorsement], "",
          post_summary: true,
          robot_instructions: true
        )

      refute endorsement_only =~ "Recommended Fix Prompt"
    end

    test "post_inline_comments: false moves all findings into review body" do
      issue = review_finding(%{file: "lib/a.ex", line: 5, title: "Missing check"})
      valid_lines = MapSet.new([{"lib/a.ex", 5}])

      payload =
        PRReview.build_atomic_review_payload(
          [issue],
          "",
          :derived,
          valid_lines,
          post_inline_comments: false
        )

      assert payload["comments"] == []
      assert String.starts_with?(payload["body"], "### General Observations & Out-of-Diff Notes")
      assert payload["body"] =~ "Missing check"
    end

    test "poster_name and poster_icon customize the review header and survive sanitization" do
      body_with_icon =
        PRReview.build_pr_comment_body([], "",
          poster_name: "Security Bot",
          poster_icon: "🤖"
        )

      assert String.starts_with?(body_with_icon, "## 🤖 Review from Security Bot")
      assert PRReview.Markdown.sanitize_review_body(body_with_icon) == body_with_icon

      body_without_icon =
        PRReview.build_pr_comment_body([], "",
          poster_name: "Security Bot",
          poster_icon: ""
        )

      assert String.starts_with?(body_without_icon, "## Review from Security Bot")
    end
  end

  defp review_finding(overrides \\ %{}) do
    Map.merge(
      %{
        id: 1,
        file: "lib/example.ex",
        line: 10,
        title: "Unhandled error",
        description: "The caller crashes on an error tuple.",
        severity: "medium",
        fix_suggestion: "Add an error clause."
      },
      overrides
    )
  end

  defp own_pr_context(author, viewer \\ "author") do
    %{
      pr_number: "42",
      pr_url: "https://github.com/example/repo/pull/42",
      repository: "example/repo",
      pr_author: author,
      viewer: viewer
    }
  end
end
