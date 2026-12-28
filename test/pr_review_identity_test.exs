defmodule Yoke.PRReview.IdentityTest do
  use ExUnit.Case, async: false
  @moduletag :tmp_dir
  alias Yoke.Json
  alias Yoke.PRReview
  alias Yoke.PRReview.Context
  alias Yoke.PRReview.ReviewDismissal
  alias Yoke.Test.ReviewFixture, as: Fixture

  setup %{tmp_dir: dir} do
    upstream = Fixture.repository(Path.join(dir, "upstream"))
    repo = Path.join(dir, "checkout")
    Fixture.git(dir, ["clone", "-q", "--no-local", "--branch", "main", upstream.repo, repo])
    Fixture.git(repo, ["branch", "feature", upstream.base])
    File.write!(Path.join(upstream.repo, "sample.ex"), "new_pr_value\n")
    Fixture.commit(upstream.repo, "new PR head")
    head = Fixture.git(upstream.repo, ["rev-parse", "HEAD"])

    Fixture.git(repo, [
      "config",
      "url.file://#{upstream.repo}.insteadOf",
      "https://github.com/example/repo.git"
    ])

    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "reviews.json"), "[[]]")
    File.write!(Path.join(bin, "response.json"), Json.encode!(%{id: 1000, user: %{id: 7}}))
    # No `viewer` file by default: the authenticated login is unknown, which must
    # never be mistaken for the PR author.
    File.rm(Path.join(bin, "viewer"))

    File.write!(
      Path.join(bin, "pr.json"),
      Json.encode!(%{
        number: 42,
        url: "https://github.com/example/repo/pull/42",
        baseRefName: "main",
        headRefName: "feature",
        baseRefOid: upstream.base,
        headRefOid: head,
        author: %{login: "author"}
      })
    )

    File.write!(Path.join(bin, "gh"), """
    #!/bin/sh
    root="${0%/*}"
    printf '%s\\n' "$*" >> "$root/calls"
    case "$1 $2" in
      "pr view")
        if [ "$3" != "42" ] || [ -f "$root/missing" ]; then exit 1; fi
        /bin/cat "$root/pr.json"
        ;;
      "repo view") printf '%s\\n' 'example/repo' ;;
      "api user")
        if [ -f "$root/viewer" ]; then /bin/cat "$root/viewer"; else exit 1; fi
        ;;
      "api -X")
        if [ "$3" = PUT ]; then
          if [ -f "$root/fail-dismiss" ]; then
            printf '%s\\n' 'Review dismissal forbidden' >&2
            exit 1
          fi
          exit 0
        fi
        while [ "$#" -gt 0 ]; do
          if [ "$1" = "--input" ]; then /bin/cp "$2" "$root/posted.json"; break; fi
          shift
        done
        if [ ! -f "$root/allow-approve" ] && /bin/grep -Eq '"event"[[:space:]]*:[[:space:]]*"APPROVE"' "$root/posted.json"; then
          printf '%s\\n' 'GitHub Actions is not permitted to approve pull requests.' >&2
          exit 1
        fi
        if /bin/grep -Eq '"event"[[:space:]]*:[[:space:]]*"REQUEST_CHANGES"' "$root/posted.json"; then
          if [ -f "$root/reject-own" ]; then
            printf '%s\\n' '{"message":"Unprocessable Entity","errors":["Review Can not request changes on your own pull request"],"status":"422"}' >&2
            exit 1
          fi
        fi
        if [ -f "$root/fail-post" ]; then exit 1; fi
        if [ -f "$root/move-after-post.json" ]; then
          /bin/cp "$root/move-after-post.json" "$root/pr.json"
        fi
        /bin/cat "$root/response.json"
        ;;
      "pr comment")
        while [ "$#" -gt 0 ]; do
          if [ "$1" = "--body" ]; then printf '%s' "$2" > "$root/comment.md"; break; fi
          shift
        done
        ;;
      "pr review")
        while [ "$#" -gt 0 ]; do
          if [ "$1" = "--body" ]; then printf '%s' "$2" > "$root/comment.md"; break; fi
          shift
        done
        ;;
      "api "*)
        case "$2" in
          */reviews\\?*)
            if [ -f "$root/fail-list" ]; then
              printf '%s\\n' 'Review listing forbidden' >&2
              exit 1
            fi
            /bin/cat "$root/reviews.json"
            ;;
          */comments\\?*)
            if [ -f "$root/inline-comments.json" ]; then
              /bin/cat "$root/inline-comments.json"
            else
              printf '%s\\n' '[]'
            fi
            ;;
          *) printf '%s\\n' '[]' ;;
        esac
        ;;
      *) exit 1 ;;
    esac
    """)

    File.chmod!(Path.join(bin, "gh"), 0o755)
    original = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> (original || ""))

    on_exit(fn ->
      if original, do: System.put_env("PATH", original), else: System.delete_env("PATH")
    end)

    %{repo: repo, bin: bin, head: head, base: upstream.base, upstream: upstream.repo}
  end

  test "a completed review without a payload posts no issues and dismisses its previous request",
       %{
         repo: repo,
         bin: bin,
         head: head
       } do
    assert {:ok, context} = Context.resolve("42", repo)
    File.write!(Path.join(bin, "reviews.json"), Json.encode!([[previous_review(1)]]))

    assert {:ok, [] = findings} =
             PRReview.Findings.parse_review(
               "I have enough verified context. Here is the review. **Summary:** No issues."
             )

    body = PRReview.build_pr_comment_body(findings, "", cwd: repo)
    assert {:ok, %{event: "COMMENT"}} = PRReview.post_context_review(context, findings, body)
    posted = bin |> Path.join("posted.json") |> File.read!() |> Json.decode!()
    assert posted["commit_id"] == head
    assert posted["comments"] == []
    assert posted["body"] =~ "No actionable issues found."

    assert File.read!(Path.join(bin, "calls")) =~
             "api -X PUT repos/example/repo/pulls/42/reviews/1/dismissals"
  end

  test "a clean review approves the PR and dismisses previous change requests when approval is permitted",
       %{
         repo: repo,
         bin: bin,
         head: head
       } do
    File.write!(Path.join(bin, "allow-approve"), "")
    assert {:ok, context} = Context.resolve("42", repo)
    File.write!(Path.join(bin, "reviews.json"), Json.encode!([[previous_review(1)]]))

    body = PRReview.build_pr_comment_body([], "", cwd: repo)
    assert {:ok, %{event: "APPROVE"}} = PRReview.post_context_review(context, [], body)
    posted = bin |> Path.join("posted.json") |> File.read!() |> Json.decode!()
    assert posted["event"] == "APPROVE"
    assert posted["commit_id"] == head

    assert File.read!(Path.join(bin, "calls")) =~
             "api -X PUT repos/example/repo/pulls/42/reviews/1/dismissals"
  end

  test "subsequent PR review context includes full conversation with PR author replies", %{
    repo: repo,
    bin: bin
  } do
    pr_path = Path.join(bin, "pr.json")

    pr_data =
      pr_path
      |> File.read!()
      |> Json.decode!()
      |> Map.merge(%{
        "reviews" => [
          %{
            "id" => "rev-1",
            "author" => %{"login" => "yoke-bot"},
            "state" => "CHANGES_REQUESTED",
            "body" => "Please guard against nil inputs.",
            "submittedAt" => "2026-12-28T07:00:00Z"
          }
        ],
        "comments" => [
          %{
            "id" => "ic-1",
            "author" => %{"login" => "author"},
            "body" => "Good catch, fixed in the latest commit!",
            "createdAt" => "2026-12-28T07:10:00Z"
          }
        ]
      })

    File.write!(pr_path, Json.encode!(pr_data))

    File.write!(
      Path.join(bin, "inline-comments.json"),
      Json.encode!([
        [
          %{
            "id" => 101,
            "path" => "sample.ex",
            "line" => 1,
            "user" => %{"login" => "yoke-bot"},
            "body" => "Missing nil guard here.",
            "created_at" => "2026-12-28T07:01:00Z"
          },
          %{
            "id" => 102,
            "in_reply_to_id" => 101,
            "path" => "sample.ex",
            "line" => 1,
            "user" => %{"login" => "author"},
            "body" => "Added guard clause on line 1.",
            "created_at" => "2026-12-28T07:05:00Z"
          }
        ]
      ])
    )

    assert {:ok, context} = Context.resolve("42", repo)
    assert length(context.pr_conversation) == 4
    assert Enum.any?(context.pr_conversation, &(&1.author == "author" and &1.is_pr_author))
    assert Enum.all?(context.peer_comments, &(not &1.is_pr_author))

    prompt = PRReview.review_prompt(context, context.peer_comments)
    assert prompt =~ "Prior Pull Request Conversation & Reviews"
    assert prompt =~ "Please guard against nil inputs."
    assert prompt =~ "CHANGES_REQUESTED"
    assert prompt =~ "by @author (PR author)"
    assert prompt =~ "Added guard clause on line 1."
    assert prompt =~ "reply to #2"
    assert prompt =~ "Good catch, fixed in the latest commit!"
  end

  test "clean pinned CR verdicts publish when GitHub Actions cannot approve PRs", %{
    repo: repo,
    bin: bin,
    head: head
  } do
    assert {:ok, context} = Context.resolve("42", repo)
    body = PRReview.build_pr_comment_body([], "", cwd: repo)

    assert {:error, message} = PRReview.post_context_review(context, [], body, "APPROVE")
    assert message =~ "GitHub Actions is not permitted to approve pull requests."
    assert message =~ "No fallback comment was posted."

    endorsement = %{
      id: 1,
      file: "sample.ex",
      line: 1,
      title: "Clear contract",
      description: "The implementation is easy to follow.",
      kind: "endorsement",
      severity: "info",
      fix_suggestion: ""
    }

    for findings <- [[], [endorsement]] do
      body = PRReview.build_pr_comment_body(findings, "", cwd: repo)
      assert {:ok, %{event: "COMMENT"}} = PRReview.post_context_review(context, findings, body)
      posted = bin |> Path.join("posted.json") |> File.read!() |> Json.decode!()
      assert posted["event"] == "COMMENT"
      assert posted["body"] =~ "**Code review: Approved**"
      assert posted["commit_id"] == head
      assert posted["body"] =~ "No actionable issues found."
      assert posted["body"] =~ "<!-- yoke:code-review:v1 -->"
    end
  end

  test "PR review fetches exact remote commits instead of stale local branches", %{
    repo: repo,
    head: head,
    base: base
  } do
    assert {:ok, context} = Context.resolve("42", repo)
    assert context.pr_number == "42"
    assert context.repository == "example/repo"
    assert context.head_sha == head
    assert context.base_sha == base
    assert context.raw_diff =~ "+new_pr_value"
    assert {:ok, ^base} = Yoke.Git.resolve_revision("feature", repo)
    assert File.read!(Path.join(repo, "sample.ex")) == "old_value\n"
    assert Fixture.git(repo, ["branch", "--show-current"]) == "main"
  end

  test "failed numeric lookup never substitutes the checkout HEAD", %{repo: repo, bin: bin} do
    File.write!(Path.join(bin, "missing"), "")
    assert {:error, reason} = Context.resolve("42", repo)
    assert reason =~ "gh pr view failed"
    refute File.exists?(Path.join(bin, "posted.json"))
  end

  test "posting preserves numeric PR identity and the exact reviewed head", %{
    repo: repo,
    bin: bin,
    head: head
  } do
    assert {:ok, context} = Context.resolve("42", repo)

    finding = %{
      id: 1,
      file: "sample.ex",
      line: 1,
      title: "A regression",
      description: "The changed behavior breaks a caller.",
      kind: "issue",
      severity: "high",
      fix_suggestion: "Restore the contract."
    }

    body = PRReview.build_pr_comment_body([finding], "", cwd: repo)
    assert {:ok, %{number: "42"}} = PRReview.post_context_review(context, [finding], body)
    posted = bin |> Path.join("posted.json") |> File.read!() |> Json.decode!()
    assert posted["commit_id"] == head
    assert posted["event"] == "REQUEST_CHANGES"
    assert [%{"path" => "sample.ex", "line" => 1, "side" => "RIGHT"}] = posted["comments"]
    calls = File.read!(Path.join(bin, "calls"))
    assert calls =~ "repos/example/repo/pulls/42/reviews"
    refute calls =~ "pr view feature"
    refute calls =~ "pr diff"
    refute calls =~ "pulls/42/reviews?per_page=100"
  end

  test "a moved PR head blocks posting before any external write", %{repo: repo, bin: bin} do
    assert {:ok, context} = Context.resolve("42", repo)
    path = Path.join(bin, "pr.json")

    metadata =
      path |> File.read!() |> Json.decode!() |> Map.put("headRefOid", String.duplicate("a", 40))

    File.write!(path, Json.encode!(metadata))
    assert {:error, reason} = PRReview.post_context_review(context, [], "Review")
    assert reason =~ "changed since review"
    refute File.exists?(Path.join(bin, "posted.json"))
  end

  test "changing PR host or identity blocks posting even for identical commits", %{
    repo: repo,
    bin: bin
  } do
    assert {:ok, context} = Context.resolve("42", repo)
    path = Path.join(bin, "pr.json")

    metadata =
      path
      |> File.read!()
      |> Json.decode!()
      |> Map.put("url", "https://other.example.invalid/example/repo/pull/42")

    File.write!(path, Json.encode!(metadata))
    assert {:error, _} = PRReview.post_context_review(context, [], "Review")
    refute File.exists?(Path.join(bin, "posted.json"))
  end

  test "enterprise PR fetches preserve a matching SSH origin", %{
    repo: repo,
    bin: bin,
    upstream: upstream,
    head: head
  } do
    Fixture.git(repo, [
      "remote",
      "set-url",
      "origin",
      "git@github.enterprise.test:example/repo.git"
    ])

    path = Path.join(bin, "pr.json")

    metadata =
      path
      |> File.read!()
      |> Json.decode!()
      |> Map.put("url", "https://github.enterprise.test/example/repo/pull/42")

    File.write!(path, Json.encode!(metadata))
    ssh = Path.join(bin, "test-ssh")
    File.write!(ssh, "#!/bin/sh\nexec git upload-pack '#{upstream}'\n")
    File.chmod!(ssh, 0o755)
    original = Map.new(~w(GIT_SSH_COMMAND GIT_SSH_VARIANT), &{&1, System.get_env(&1)})
    System.put_env("GIT_SSH_COMMAND", ssh)
    System.put_env("GIT_SSH_VARIANT", "ssh")

    on_exit(fn ->
      Enum.each(original, fn
        {key, nil} -> System.delete_env(key)
        {key, value} -> System.put_env(key, value)
      end)
    end)

    assert {:ok, context} = Context.resolve("42", repo)
    assert context.head_sha == head
    assert context.raw_diff =~ "new_pr_value"
  end

  test "clean reviews dismiss only older Yoke change requests by the same identity", %{
    repo: repo,
    bin: bin
  } do
    assert {:ok, context} = Context.resolve("42", repo)

    legacy_body =
      "## \u{1FAA2} Review from Custom assistant\n\n" <>
        "**Code review: Changes requested**\n\n" <>
        "There are some comments left. Please address the reported issues.\n"

    pages = [
      [
        previous_review(1),
        previous_review(2, %{"body" => legacy_body}),
        previous_review(3, %{"user" => %{"id" => 8}}),
        previous_review(4, %{"body" => "Human review requesting changes"})
      ],
      [
        previous_review(5),
        previous_review(6, %{"state" => "DISMISSED"}),
        previous_review(7, %{"state" => "COMMENT"}),
        previous_review(1001),
        previous_review(1000)
      ]
    ]

    File.write!(Path.join(bin, "reviews.json"), Json.encode!(pages))
    body = PRReview.build_pr_comment_body([], "", cwd: repo)
    assert {:ok, %{event: "COMMENT"}} = PRReview.post_context_review(context, [], body)
    calls = bin |> Path.join("calls") |> File.read!() |> String.split("\n")
    dismissals = Enum.filter(calls, &String.starts_with?(&1, "api -X PUT "))
    assert [first, second, third] = dismissals
    assert first =~ "/reviews/1/dismissals"
    assert second =~ "/reviews/2/dismissals"
    assert third =~ "/reviews/5/dismissals"
    assert Enum.any?(calls, &String.contains?(&1, "--paginate --slurp"))
  end

  test "listing errors fail loudly after a clean review", %{repo: repo, bin: bin} do
    assert {:ok, context} = Context.resolve("42", repo)
    File.write!(Path.join(bin, "fail-list"), "")
    body = PRReview.build_pr_comment_body([], "", cwd: repo)
    assert {:error, reason} = PRReview.post_context_review(context, [], body)
    assert reason =~ "Could not list previous Yoke reviews"
    refute File.read!(Path.join(bin, "calls")) =~ "api -X PUT"
  end

  test "malformed review pages never silently clear change requests", %{repo: repo, bin: bin} do
    assert {:ok, context} = Context.resolve("42", repo)
    body = PRReview.build_pr_comment_body([], "", cwd: repo)

    for response <- ["not json", "{}", "[{}]", "[[null]]"] do
      File.write!(Path.join(bin, "reviews.json"), response)
      assert {:error, reason} = PRReview.post_context_review(context, [], body)
      assert reason =~ "Could not parse GitHub review pages"
    end

    refute File.read!(Path.join(bin, "calls")) =~ "api -X PUT"
  end

  test "dismissal permission errors are reported", %{repo: repo, bin: bin} do
    assert {:ok, context} = Context.resolve("42", repo)
    File.write!(Path.join(bin, "reviews.json"), Json.encode!([[previous_review(1)]]))
    File.write!(Path.join(bin, "fail-dismiss"), "")
    body = PRReview.build_pr_comment_body([], "", cwd: repo)
    assert {:error, reason} = PRReview.post_context_review(context, [], body)
    assert reason =~ "Could not dismiss Yoke review 1"
    assert reason =~ "forbidden"
  end

  test "a PR authored by the reviewing account is never posted as a change request", %{
    repo: repo,
    bin: bin
  } do
    File.write!(Path.join(bin, "viewer"), "author\n")
    assert {:ok, context} = Context.resolve("42", repo)
    assert context.pr_author == "author"
    assert context.viewer == "author"

    issue = finding()
    body = PRReview.build_pr_comment_body([issue], "", cwd: repo)

    assert {:ok, %{event: "COMMENT", downgraded_from: "REQUEST_CHANGES"}} =
             PRReview.post_context_review(context, [issue], body)

    posted = bin |> Path.join("posted.json") |> File.read!() |> Json.decode!()
    assert posted["event"] == "COMMENT"
    assert posted["commit_id"] == context.head_sha
    assert [%{"body" => comment}] = posted["comments"]
    assert comment =~ issue.title
  end

  test "someone else's PR still receives a formal change request", %{repo: repo, bin: bin} do
    File.write!(Path.join(bin, "viewer"), "reviewer\n")
    assert {:ok, context} = Context.resolve("42", repo)

    issue = finding()
    body = PRReview.build_pr_comment_body([issue], "", cwd: repo)

    assert {:ok, %{event: "REQUEST_CHANGES"} = result} =
             PRReview.post_context_review(context, [issue], body)

    refute Map.has_key?(result, :downgraded_from)
    posted = bin |> Path.join("posted.json") |> File.read!() |> Json.decode!()
    assert posted["event"] == "REQUEST_CHANGES"
  end

  test "an unknown reviewing identity keeps the formal change request", %{repo: repo, bin: bin} do
    File.write!(Path.join(bin, "viewer"), "")
    assert {:ok, context} = Context.resolve("42", repo)
    assert context.viewer == nil

    issue = finding()
    body = PRReview.build_pr_comment_body([issue], "", cwd: repo)

    assert {:ok, %{event: "REQUEST_CHANGES"}} =
             PRReview.post_context_review(context, [issue], body)
  end

  test "a change request GitHub refuses on ownership grounds degrades to a comment", %{
    repo: repo,
    bin: bin
  } do
    assert {:ok, context} = Context.resolve("42", repo)
    File.write!(Path.join(bin, "reject-own"), "")

    issue = finding()
    body = PRReview.build_pr_comment_body([issue], "", cwd: repo)

    assert {:ok, %{event: "COMMENT", fallback_comment: true} = result} =
             PRReview.post_context_review(context, [issue], body)

    assert result[:downgraded_from] == "REQUEST_CHANGES"
    # The fallback posts the review body; inline findings stay in the review body
    # section rather than being silently dropped.
    assert File.read!(Path.join(bin, "comment.md")) =~ "Code review: Changes requested"
  end

  test "a downgraded review never dismisses an earlier change request", %{repo: repo, bin: bin} do
    File.write!(Path.join(bin, "viewer"), "author\n")
    assert {:ok, context} = Context.resolve("42", repo)
    File.write!(Path.join(bin, "reviews.json"), Json.encode!([[previous_review(1)]]))

    issue = finding()
    body = PRReview.build_pr_comment_body([issue], "", cwd: repo)

    assert {:error, reason} = PRReview.post_context_review(context, [issue], body)
    assert reason =~ "was not dismissed"
    refute File.read!(Path.join(bin, "calls")) =~ "api -X PUT"
  end

  test "a PR whose author changed since review blocks posting", %{repo: repo, bin: bin} do
    assert {:ok, context} = Context.resolve("42", repo)
    assert context.pr_author == "author"

    # The author is part of the reviewed identity: it decides whether a change
    # request may be published at all.
    metadata =
      bin
      |> Path.join("pr.json")
      |> File.read!()
      |> Json.decode!()
      |> Map.put("author", %{"login" => "someone-else"})

    File.write!(Path.join(bin, "pr.json"), Json.encode!(metadata))
    File.write!(Path.join(bin, "reviews.json"), Json.encode!([[previous_review(1)]]))

    issue = finding()
    body = PRReview.build_pr_comment_body([issue], "", cwd: repo)

    assert {:error, reason} = PRReview.post_context_review(context, [issue], body)
    assert reason =~ "author changed since review"
    refute File.read!(Path.join(bin, "calls")) =~ "api -X"
  end

  test "failed review posting never attempts dismissal", %{repo: repo, bin: bin} do
    assert {:ok, context} = Context.resolve("42", repo)
    File.write!(Path.join(bin, "fail-post"), "")
    body = PRReview.build_pr_comment_body([], "", cwd: repo)
    assert {:error, reason} = PRReview.post_context_review(context, [], body)
    assert reason =~ "GitHub rejected the review"
    calls = File.read!(Path.join(bin, "calls"))
    refute calls =~ "pulls/42/reviews?per_page=100"
    refute calls =~ "api -X PUT"
  end

  test "missing review identity never guesses the bot account", %{repo: repo, bin: bin} do
    assert {:ok, context} = Context.resolve("42", repo)
    File.write!(Path.join(bin, "response.json"), "{}")
    body = PRReview.build_pr_comment_body([], "", cwd: repo)
    assert {:error, reason} = PRReview.post_context_review(context, [], body)
    assert reason =~ "no review identity"
    refute File.read!(Path.join(bin, "calls")) =~ "api -X PUT"
  end

  test "a head moved after posting prevents dismissal", %{repo: repo, bin: bin} do
    assert {:ok, context} = Context.resolve("42", repo)
    File.write!(Path.join(bin, "reviews.json"), Json.encode!([[previous_review(1)]]))

    metadata =
      bin
      |> Path.join("pr.json")
      |> File.read!()
      |> Json.decode!()
      |> Map.put("headRefOid", String.duplicate("a", 40))

    File.write!(Path.join(bin, "move-after-post.json"), Json.encode!(metadata))
    body = PRReview.build_pr_comment_body([], "", cwd: repo)
    assert {:error, reason} = PRReview.post_context_review(context, [], body)
    assert reason =~ "changed since review"
    refute File.read!(Path.join(bin, "calls")) =~ "api -X PUT"
  end

  test "a local review never acquires another PR identity", %{repo: repo} do
    assert {:ok, context} = Context.resolve("HEAD~1 HEAD", repo <> "/../upstream")
    assert context.pr_number == nil
    assert context.repository == nil
  end

  test "a review context without PR identity skips review dismissal" do
    assert ReviewDismissal.dismiss(%{pr_number: nil, repository: "example/repo"}, %{
             review_id: 1,
             reviewer_id: 2
           }) == :ok

    assert ReviewDismissal.dismiss(%{pr_number: "42", repository: nil}, %{
             review_id: 1,
             reviewer_id: 2
           }) == :ok

    assert ReviewDismissal.dismiss(%{pr_number: nil, repository: nil}, %{
             review_id: 1,
             reviewer_id: 2
           }) == :ok

    assert ReviewDismissal.dismiss(%{pr_number: nil, repository: nil}, %{}) == :ok
  end

  defp finding(overrides \\ %{}) do
    Map.merge(
      %{
        id: 1,
        file: "sample.ex",
        line: 1,
        title: "Unguarded call",
        description: "The caller crashes on an error tuple.",
        kind: "issue",
        severity: "high",
        fix_suggestion: "Handle the error tuple."
      },
      overrides
    )
  end

  defp previous_review(id, overrides \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "user" => %{"id" => 7},
        "state" => "CHANGES_REQUESTED",
        "body" => "<!-- yoke:code-review:v1 -->"
      },
      overrides
    )
  end
end
