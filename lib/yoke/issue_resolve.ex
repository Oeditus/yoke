defmodule Yoke.IssueResolve do
  @moduledoc """
  Implements the `/resolve` command workflow for GitHub issues:

    1. Parse a GitHub issue reference (full URL, `owner/repo#123`, `#123`, or `123`)
       and optional `--allow-ai` flag.
    2. Fetch the issue metadata and comments via the `gh` CLI.
    3. Analyze whether the issue was authored by an AI assistant. If so, proceed
       only when `--allow-ai` was passed or `allow_ai: true` is configured in
       either `.yoke/config.json` or `~/.yoke/config.json`; otherwise close the
       issue as "not planned" ("won't do") with a comment requesting a human
       rewrite.
    4. Run the agent session to investigate and either resolve the issue on a
       new Git branch or determine that it is not reproducible.
    5. Present the drafted GitHub comment to the user for confirmation and
       optional amendment through `Yoke.Interaction` (`:resolve_comment`).
    6. Post the confirmed/amended comment to the GitHub issue.
    7. If resolved, commit any pending changes, push the new branch to GitHub,
       and create a Pull Request referencing the original issue.
  """

  alias Yoke.AIAuthorship
  alias Yoke.Brain.Session
  alias Yoke.Brain.SessionSupervisor
  alias Yoke.CLI.Formatter
  alias Yoke.Client.DeepSeekAPI
  alias Yoke.Config
  alias Yoke.Git
  alias Yoke.Interaction
  alias Yoke.Json

  @type parsed_args :: %{
          repo: String.t() | nil,
          number: pos_integer(),
          allow_ai: boolean()
        }

  @type issue :: %{
          number: pos_integer(),
          repo: String.t() | nil,
          title: String.t(),
          body: String.t(),
          author: String.t(),
          author_is_bot: boolean(),
          state: String.t(),
          url: String.t(),
          labels: [String.t()],
          comments: [map()]
        }

  @type ai_verdict :: %{
          ai_generated: boolean(),
          confidence: String.t(),
          reason: String.t()
        }

  @type resolution :: %{
          status: :resolved | :not_reproducible,
          comment: String.t(),
          pr_title: String.t(),
          pr_body: String.t()
        }

  @ai_rejection_comment """
  This issue appears to have been created by an AI assistant and is being closed as not planned.

  Please rewrite or open a new issue in your own words as a human contributor, describing the problem directly along with concrete reproduction steps and observed behavior.
  """

  @doc "Usage string for `/resolve`."
  @spec usage() :: String.t()
  def usage do
    "Usage: /resolve <issue-url | owner/repo#number | #number | number> [--allow-ai]"
  end

  @doc "CLI usage text for `yoke resolve`."
  @spec cli_usage() :: String.t()
  def cli_usage do
    """
    Usage: yoke resolve <issue-url | owner/repo#number | #number | number> [--allow-ai] [--provider <name>]

    Fetches a GitHub issue, checks whether it was created by an AI assistant,
    and either closes it as "not planned" (unless --allow-ai is given or
    allow_ai: true is set in project or global config) or resolves it on a new
    branch, confirms the issue comment, posts it, and opens a PR.
    """
  end

  @doc """
  Top-level CLI entry point invoked by `Yoke.CLI.Main` for `yoke resolve`.
  Returns a POSIX exit code (`0` on success, `2` on usage error, `1` on failure).
  """
  @spec cli_resolve([String.t()]) :: non_neg_integer()
  def cli_resolve(args) when is_list(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args,
        strict: [allow_ai: :boolean, help: :boolean, provider: :string],
        aliases: [h: :help]
      )

    cond do
      opts[:help] ->
        IO.puts(cli_usage())
        0

      invalid != [] ->
        bad = Enum.map_join(invalid, ", ", fn {flag, _} -> flag end)
        IO.puts(Formatter.format_error("Unknown or malformed option(s): #{bad}"))
        IO.puts(cli_usage())
        2

      true ->
        raw =
          rest
          |> Kernel.++(if opts[:allow_ai], do: ["--allow-ai"], else: [])
          |> Enum.join(" ")

        case parse_args(raw) do
          {:error, reason} ->
            IO.puts(Formatter.format_error(reason))
            2

          {:ok, _parsed} ->
            run_cli_with_session(raw, opts)
        end
    end
  end

  defp run_cli_with_session(raw, opts) do
    cwd = File.cwd!()
    session_id = "resolve-#{System.unique_integer([:positive])}"

    session_opts =
      [id: session_id, cwd: cwd] ++ if(opts[:provider], do: [provider: opts[:provider]], else: [])

    case SessionSupervisor.start_session(session_opts) do
      {:ok, session_pid} ->
        try do
          case run(raw, session_pid, cwd: cwd) do
            {:ok, _} -> 0
            {:error, _} -> 1
          end
        after
          _ = SessionSupervisor.stop_session(session_pid)
        end

      {:error, reason} ->
        IO.puts(Formatter.format_error("Failed to start Yoke session: #{inspect(reason)}"))
        1
    end
  end

  @doc "Returns the standard GitHub comment posted when closing an AI-authored issue."
  @spec ai_rejection_comment() :: String.t()
  def ai_rejection_comment, do: String.trim(@ai_rejection_comment)

  # ---------------------------------------------------------------------
  # Argument & Issue Reference Parsing
  # ---------------------------------------------------------------------

  @doc """
  Parses `/resolve` arguments in any order.

  Accepts full GitHub/GHE issue URLs (with optional `#fragment` or `?query`),
  `owner/repo#123`, `#123`, or bare `123`, plus the optional `--allow-ai` flag.
  """
  @spec parse_args(String.t()) :: {:ok, parsed_args()} | {:error, String.t()}
  def parse_args(raw) when is_binary(raw) do
    tokens = String.split(String.trim(raw), ~r/\s+/, trim: true)

    {flags, positional} = Enum.split_with(tokens, &String.starts_with?(&1, "-"))

    with {:ok, allow_ai} <- parse_flags(flags),
         {:ok, target} <- extract_single_target(positional),
         {:ok, {repo, number}} <- parse_issue_ref(target) do
      {:ok, %{repo: repo, number: number, allow_ai: allow_ai}}
    end
  end

  defp parse_flags(flags) do
    Enum.reduce_while(flags, {:ok, false}, fn
      "--allow-ai", {:ok, _} -> {:cont, {:ok, true}}
      unknown, _ -> {:halt, {:error, "Unknown flag '#{unknown}'. #{usage()}"}}
    end)
  end

  defp extract_single_target([target]), do: {:ok, target}
  defp extract_single_target([]), do: {:error, usage()}

  defp extract_single_target(_many),
    do: {:error, "Expected a single issue reference. #{usage()}"}

  @doc """
  Parses a GitHub issue reference into `{repo | nil, number}`.
  """
  @spec parse_issue_ref(String.t()) ::
          {:ok, {String.t() | nil, pos_integer()}} | {:error, String.t()}
  def parse_issue_ref(ref) when is_binary(ref) do
    trimmed = String.trim(ref)

    cond do
      match =
          Regex.run(~r{^https?://[^/]+/([^/\s]+)/([^/\s]+)/issues/(\d+)(?:[/#?].*)?$}i, trimmed) ->
        [_, owner, repo_name, num_str] = match
        {:ok, {"#{owner}/#{repo_name}", String.to_integer(num_str)}}

      match = Regex.run(~r{^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#(\d+)$}, trimmed) ->
        [_, repo, num_str] = match
        {:ok, {repo, String.to_integer(num_str)}}

      match = Regex.run(~r{^#?(\d+)$}, trimmed) ->
        [_, num_str] = match
        number = String.to_integer(num_str)

        if number > 0 do
          {:ok, {nil, number}}
        else
          {:error, "Invalid issue number '#{trimmed}'. #{usage()}"}
        end

      true ->
        {:error, "Unrecognized GitHub issue reference '#{trimmed}'. #{usage()}"}
    end
  end

  # ---------------------------------------------------------------------
  # Main Entry Point
  # ---------------------------------------------------------------------

  @doc """
  Executes the full `/resolve` pipeline.

  Options (primarily for testing and customization):
    * `:cwd` - workspace directory (default: `"."`)
    * `:cmd_runner` - `(binary, [binary], keyword -> {binary, integer})` override for `System.cmd/3`
    * `:chat_fn` - `(messages, tools, opts -> {:ok, map} | {:error, term})` override for AI detection
    * `:resolve_fn` - `(session_pid, prompt -> {:ok, %{content: binary}} | {:error, term})` override
    * `:allow_ai` - explicit boolean override (defaults to `parsed.allow_ai or Config.allow_ai?(cwd)`)
    * `:io_puts` - output function (default: `&IO.puts/1`)
  """
  @spec run(String.t(), pid() | nil, keyword()) :: {:ok, map() | atom()} | {:error, String.t()}
  def run(raw_args, session_pid, opts \\ []) do
    cwd = Keyword.get(opts, :cwd, ".")
    io_puts = Keyword.get(opts, :io_puts, &IO.puts/1)

    with {:ok, parsed} <- parse_args(raw_args),
         :ok <- check_gh_available(opts),
         {:ok, issue} <- fetch_issue(parsed, opts) do
      io_puts.(Formatter.format_info("Fetched issue #{format_issue_id(issue)}: #{issue.title}"))

      provider_opts = AIAuthorship.provider_options_for(session_pid)
      verdict = detect_ai_issue(issue, provider_opts, opts)
      allow_ai? = Keyword.get(opts, :allow_ai, parsed.allow_ai or Config.allow_ai?(cwd))

      if verdict.ai_generated and not allow_ai? do
        handle_ai_rejection(issue, verdict, opts)
      else
        if verdict.ai_generated do
          io_puts.(
            Formatter.format_info(
              "Issue detected as AI-authored (#{verdict.reason}); proceeding because allow_ai is enabled."
            )
          )
        end

        resolve_and_publish(issue, session_pid, opts)
      end
    else
      {:error, reason} ->
        io_puts.(Formatter.format_error(reason))
        {:error, reason}
    end
  end

  defp handle_ai_rejection(issue, verdict, opts) do
    io_puts = Keyword.get(opts, :io_puts, &IO.puts/1)
    comment = ai_rejection_comment()

    io_puts.(
      Formatter.format_warning(
        "Issue #{format_issue_id(issue)} appears to be created by an AI assistant (#{verdict.reason}). " <>
          "Closing as \"not planned\" (pass --allow-ai or set allow_ai: true in config to override)."
      )
    )

    case close_as_wont_do(issue, comment, opts) do
      :ok ->
        io_puts.(
          Formatter.format_success(
            "Closed #{format_issue_id(issue)} as \"not planned\" and requested a human rewrite."
          )
        )

        {:ok, %{status: :closed_ai_issue, issue: issue, reason: verdict.reason}}

      {:error, reason} ->
        io_puts.(Formatter.format_error(reason))
        {:error, reason}
    end
  end

  defp resolve_and_publish(issue, session_pid, opts) do
    cwd = Keyword.get(opts, :cwd, ".")
    io_puts = Keyword.get(opts, :io_puts, &IO.puts/1)

    with :ok <- ensure_git_repo(cwd, opts),
         :ok <- ensure_clean_working_tree(cwd, opts),
         base_branch = default_base_branch(cwd, opts),
         original_branch = current_branch(cwd, opts),
         {:ok, branch} <- prepare_fix_branch(issue, cwd, opts),
         {:ok, response_content} <- run_resolution_turn(issue, branch, session_pid, opts) do
      resolution =
        parse_resolution_result(response_content, issue, branch, original_branch, cwd, opts)

      confirm_and_finalize(issue, resolution, branch, base_branch, original_branch, cwd, opts)
    else
      {:error, reason} ->
        io_puts.(Formatter.format_error(reason))
        {:error, reason}
    end
  end

  defp confirm_and_finalize(issue, resolution, branch, base_branch, original_branch, cwd, opts) do
    io_puts = Keyword.get(opts, :io_puts, &IO.puts/1)

    case confirm_comment(issue, resolution, cwd) do
      :deny ->
        io_puts.(
          Formatter.format_info(
            "Cancelled posting comment to #{format_issue_id(issue)}. Local branch '#{branch}' was left untouched."
          )
        )

        {:ok, %{status: :cancelled, branch: branch, resolution: resolution}}

      {:ok, final_comment} ->
        case post_issue_comment(issue, final_comment, opts) do
          :ok ->
            io_puts.(Formatter.format_success("Posted comment to #{format_issue_id(issue)}."))

            case resolution.status do
              :not_reproducible ->
                maybe_cleanup_empty_branch(branch, original_branch, cwd, opts)

                {:ok,
                 %{
                   status: :not_reproducible,
                   comment_posted: true,
                   comment: final_comment
                 }}

              :resolved ->
                publish_fix_and_pr(
                  issue,
                  resolution,
                  branch,
                  base_branch,
                  original_branch,
                  cwd,
                  final_comment,
                  opts
                )
            end

          {:error, reason} ->
            io_puts.(Formatter.format_error(reason))
            {:error, reason}
        end
    end
  end

  defp publish_fix_and_pr(
         issue,
         resolution,
         branch,
         base_branch,
         original_branch,
         cwd,
         final_comment,
         opts
       ) do
    io_puts = Keyword.get(opts, :io_puts, &IO.puts/1)

    with :ok <- ensure_committed(issue, resolution, cwd, opts),
         :ok <- ensure_commits_ahead(branch, original_branch, cwd, opts),
         :ok <- push_branch(branch, cwd, opts),
         {:ok, pr_url} <- create_pull_request(issue, resolution, branch, base_branch, cwd, opts) do
      io_puts.(Formatter.format_success("Pushed branch '#{branch}' and created PR: #{pr_url}"))

      {:ok,
       %{
         status: :resolved,
         comment_posted: true,
         comment: final_comment,
         branch: branch,
         pr_url: pr_url
       }}
    else
      {:error, reason} ->
        io_puts.(Formatter.format_error(reason))
        {:error, reason}
    end
  end

  # ---------------------------------------------------------------------
  # GitHub CLI Operations
  # ---------------------------------------------------------------------

  @doc "Fetches issue metadata and comments using `gh issue view`."
  @spec fetch_issue(parsed_args(), keyword()) :: {:ok, issue()} | {:error, String.t()}
  def fetch_issue(%{repo: repo, number: number}, opts \\ []) do
    args =
      ["issue", "view", Integer.to_string(number)] ++
        repo_flag(repo) ++
        ["--json", "number,title,body,author,state,url,labels,comments"]

    case run_cmd("gh", args, opts) do
      {out, 0} ->
        case Json.decode(out) do
          {:ok, data} when is_map(data) ->
            {:ok, normalize_issue(data, repo, number)}

          {:error, err} ->
            {:error, "Failed to parse GitHub issue JSON: #{inspect(err)}"}
        end

      {out, code} ->
        {:error, "Failed to fetch GitHub issue ##{number} (exit #{code}): #{String.trim(out)}"}
    end
  end

  @doc "Closes the GitHub issue as \"not planned\" (won't do) with the given comment."
  @spec close_as_wont_do(issue(), String.t(), keyword()) :: :ok | {:error, String.t()}
  def close_as_wont_do(issue, comment, opts \\ []) do
    args =
      [
        "issue",
        "close",
        Integer.to_string(issue.number),
        "--reason",
        "not planned",
        "--comment",
        comment
      ] ++ repo_flag(issue.repo)

    case run_cmd("gh", args, opts) do
      {_out, 0} ->
        :ok

      {out, code} ->
        {:error,
         "Failed to close issue #{format_issue_id(issue)} as not planned (exit #{code}): #{String.trim(out)}"}
    end
  end

  @doc "Posts a comment to the GitHub issue."
  @spec post_issue_comment(issue(), String.t(), keyword()) :: :ok | {:error, String.t()}
  def post_issue_comment(issue, comment, opts \\ []) do
    args =
      [
        "issue",
        "comment",
        Integer.to_string(issue.number),
        "--body",
        comment
      ] ++ repo_flag(issue.repo)

    case run_cmd("gh", args, opts) do
      {_out, 0} ->
        :ok

      {out, code} ->
        {:error,
         "Failed to post comment on #{format_issue_id(issue)} (exit #{code}): #{String.trim(out)}"}
    end
  end

  @doc "Creates a Pull Request referencing the original issue."
  @spec create_pull_request(issue(), resolution(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def create_pull_request(issue, resolution, branch, base_branch, cwd, opts \\ []) do
    pr_title = ensure_pr_title(resolution.pr_title, issue)
    pr_body = ensure_issue_reference(resolution.pr_body, issue)

    base_args =
      if base_branch != "" do
        clean_base = String.replace_prefix(base_branch, "origin/", "")
        ["--base", clean_base]
      else
        []
      end

    args =
      [
        "pr",
        "create",
        "--title",
        pr_title,
        "--body",
        pr_body,
        "--head",
        branch
      ] ++ base_args ++ repo_flag(issue.repo)

    case run_cmd("gh", args, Keyword.put(opts, :cwd, cwd)) do
      {out, 0} ->
        {:ok, String.trim(out)}

      {out, code} ->
        {:error,
         "Failed to create Pull Request for branch '#{branch}' (exit #{code}): #{String.trim(out)}"}
    end
  end

  # ---------------------------------------------------------------------
  # AI Issue Detection
  # ---------------------------------------------------------------------

  @doc """
  Analyzes whether `issue` was authored by an AI assistant.

  Uses deterministic bot/signature heuristics first, falling back to an LLM
  classification call using `provider_opts` (or `:chat_fn` in `opts`).
  """
  @spec detect_ai_issue(issue(), keyword(), keyword()) :: ai_verdict()
  def detect_ai_issue(issue, provider_opts \\ [], opts \\ []) do
    case heuristic_ai_check(issue) do
      {:ai, reason} ->
        %{ai_generated: true, confidence: "high", reason: reason}

      :unknown ->
        llm_ai_check(issue, provider_opts, opts)
    end
  end

  @doc false
  @spec heuristic_ai_check(issue()) :: {:ai, String.t()} | :unknown
  def heuristic_ai_check(issue) do
    text = "#{issue.title}\n#{issue.body}"
    AIAuthorship.heuristic_check(issue.author || "", issue.author_is_bot == true, text, "issue")
  end

  defp llm_ai_check(issue, provider_opts, opts) do
    chat_fn = Keyword.get(opts, :chat_fn, &DeepSeekAPI.chat_completion/3)

    messages = [
      %{
        "role" => "system",
        "content" => """
        You classify whether a GitHub issue was authored/generated by an AI assistant rather than written by a human developer.
        Evaluate signals such as explicit AI attribution, formulaic LLM report structure with exhaustive boilerplate sections, robotic phrasing, or synthetic/hallucinated details.
        Be conservative: normal well-structured human bug reports using issue templates are NOT AI-generated.
        Respond with ONLY a valid JSON object matching:
        {"ai_generated": true | false, "confidence": "high" | "medium" | "low", "reason": "one concise sentence"}
        """
      },
      %{
        "role" => "user",
        "content" => """
        Author: #{issue.author} (bot: #{issue.author_is_bot})
        Labels: #{Enum.join(issue.labels, ", ")}
        Title: #{issue.title}

        Body:
        #{issue.body}
        """
      }
    ]

    case chat_fn.(messages, [], provider_opts) do
      {:ok, %{content: content}} when is_binary(content) ->
        parse_ai_verdict(content)

      _ ->
        %{ai_generated: false, confidence: "low", reason: "AI authorship check unavailable"}
    end
  rescue
    _ ->
      %{ai_generated: false, confidence: "low", reason: "AI authorship check failed"}
  end

  @doc false
  @spec parse_ai_verdict(String.t()) :: ai_verdict()
  def parse_ai_verdict(content) when is_binary(content) do
    %{detected: detected, confidence: confidence, reason: reason} =
      AIAuthorship.parse_classification(content, "ai_generated")

    %{ai_generated: detected, confidence: confidence, reason: reason}
  end

  # ---------------------------------------------------------------------
  # Resolution Prompt & Parsing
  # ---------------------------------------------------------------------

  @doc "Builds the agent prompt used to investigate and resolve `issue` on `branch`."
  @spec build_resolution_prompt(issue(), String.t()) :: String.t()
  def build_resolution_prompt(issue, branch) do
    comments_block =
      case issue.comments do
        [] ->
          "(no comments)"

        comments ->
          Enum.map_join(comments, "\n\n", fn c ->
            "Comment by @#{c.author}:\n#{c.body}"
          end)
      end

    """
    Resolve GitHub issue #{format_issue_id(issue)} on branch `#{branch}`.

    ## Issue Details
    - URL: #{issue.url}
    - Author: @#{issue.author}
    - State: #{issue.state}
    - Labels: #{Enum.join(issue.labels, ", ")}
    - Title: #{issue.title}

    ### Description
    #{issue.body}

    ### Comments
    #{comments_block}

    ## Instructions
    1. Investigate the codebase and attempt to reproduce the issue (via tests or targeted verification).
    2. If the issue IS reproducible / valid:
       - Implement a clean, minimal fix on the current branch (`#{branch}`).
       - Add or update regression tests and run them to confirm everything passes.
       - Do NOT push the branch or create a GitHub PR yourself; Yoke will post the comment, push the branch, and open the PR after user confirmation.
    3. If the issue is NOT reproducible (or invalid / already fixed):
       - Do NOT leave speculative code modifications in the working tree.
       - Clearly explain what you checked and why the issue could not be reproduced.
    4. End your response with a fenced `yoke-resolve-result` JSON block using this exact schema:

    ```yoke-resolve-result
    {
      "status": "resolved",
      "comment": "Clear GitHub issue comment summarizing the fix or why the issue is not reproducible.",
      "pr_title": "Fix ##{issue.number}: #{issue.title}",
      "pr_body": "Summary of changes and verification.\\n\\nCloses ##{issue.number}"
    }
    ```

    Use `"status": "not_reproducible"` when rejecting the issue as not reproducible.
    """
  end

  @doc false
  @spec parse_resolution_result(
          String.t(),
          issue(),
          String.t(),
          String.t(),
          String.t(),
          keyword()
        ) :: resolution()
  def parse_resolution_result(content, issue, branch, original_branch, cwd, opts \\ []) do
    case extract_resolve_block(content) do
      {:ok, map} ->
        status = parse_status(Map.get(map, "status"))

        comment =
          map
          |> Map.get("comment")
          |> nonblank_or(strip_resolve_block(content))

        pr_title = ensure_pr_title(Map.get(map, "pr_title"), issue)
        pr_body = ensure_issue_reference(Map.get(map, "pr_body") || comment, issue)

        %{
          status: status,
          comment: comment,
          pr_title: pr_title,
          pr_body: pr_body
        }

      :error ->
        has_changes? =
          working_tree_dirty?(cwd, opts) or commits_ahead?(branch, original_branch, cwd, opts)

        status = if has_changes?, do: :resolved, else: :not_reproducible
        trimmed = String.trim(content)

        %{
          status: status,
          comment: trimmed,
          pr_title: ensure_pr_title(nil, issue),
          pr_body: ensure_issue_reference(trimmed, issue)
        }
    end
  end

  defp extract_resolve_block(content) when is_binary(content) do
    case Regex.run(~r/```yoke-resolve-result\s*\n(.*?)\n```/s, content) do
      [_, json_str] ->
        case Json.decode(String.trim(json_str)) do
          {:ok, map} when is_map(map) -> {:ok, map}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp strip_resolve_block(content) do
    content
    |> String.replace(~r/```yoke-resolve-result\s*\n.*?\n```/s, "")
    |> String.trim()
  end

  defp parse_status("resolved"), do: :resolved
  defp parse_status("fixed"), do: :resolved
  defp parse_status("not_reproducible"), do: :not_reproducible
  defp parse_status("not-reproducible"), do: :not_reproducible
  defp parse_status("rejected"), do: :not_reproducible
  defp parse_status(_), do: :not_reproducible

  # ---------------------------------------------------------------------
  # Confirmation ("Question from Robby Ott")
  # ---------------------------------------------------------------------

  defp confirm_comment(issue, resolution, cwd) do
    outcome_label =
      case resolution.status do
        :resolved -> "Resolved (will post comment, push branch, and create PR)"
        :not_reproducible -> "Not reproducible (will post comment only)"
      end

    question = """
    Confirm GitHub comment for #{format_issue_id(issue)}
    Outcome: #{outcome_label}

    Proposed comment:
    ---
    #{resolution.comment}
    ---
    How would you like to proceed?
    """

    case Interaction.ask(:resolve_comment, %{
           question: String.trim(question),
           comment: resolution.comment,
           issue: issue,
           status: resolution.status,
           cwd: cwd
         }) do
      :approve ->
        {:ok, resolution.comment}

      {:answer, amended} when is_binary(amended) ->
        trimmed = String.trim(amended)
        if trimmed == "", do: :deny, else: {:ok, trimmed}

      _ ->
        :deny
    end
  end

  # ---------------------------------------------------------------------
  # Git & Branch Helpers
  # ---------------------------------------------------------------------

  @doc "Builds a sanitized branch name for an issue."
  @spec branch_name_for_issue(issue()) :: String.t()
  def branch_name_for_issue(issue) do
    slug =
      (issue.title || "issue")
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 40)
      |> String.trim_trailing("-")

    if slug == "" do
      "fix/issue-#{issue.number}"
    else
      "fix/issue-#{issue.number}-#{slug}"
    end
  end

  defp prepare_fix_branch(issue, cwd, opts) do
    base_name = branch_name_for_issue(issue)

    branch =
      if branch_exists?(base_name, cwd, opts) do
        "#{base_name}-#{System.os_time(:second)}"
      else
        base_name
      end

    case run_cmd("git", ["checkout", "-b", branch], Keyword.put(opts, :cwd, cwd)) do
      {_out, 0} ->
        {:ok, branch}

      {out, code} ->
        {:error, "Failed to create branch '#{branch}' (exit #{code}): #{String.trim(out)}"}
    end
  end

  defp ensure_committed(issue, resolution, cwd, opts) do
    if working_tree_dirty?(cwd, opts) do
      commit_msg = ensure_pr_title(resolution.pr_title, issue)

      with {_, 0} <- run_cmd("git", ["add", "."], Keyword.put(opts, :cwd, cwd)),
           {_, 0} <- run_cmd("git", ["commit", "-m", commit_msg], Keyword.put(opts, :cwd, cwd)) do
        :ok
      else
        {out, code} ->
          {:error, "Failed to commit fix changes (exit #{code}): #{String.trim(out)}"}
      end
    else
      :ok
    end
  end

  defp ensure_commits_ahead(branch, original_branch, cwd, opts) do
    if commits_ahead?(branch, original_branch, cwd, opts) do
      :ok
    else
      {:error,
       "No commits were created on branch '#{branch}'; refusing to push an empty branch or open a PR."}
    end
  end

  defp push_branch(branch, cwd, opts) do
    case run_cmd("git", ["push", "-u", "origin", branch], Keyword.put(opts, :cwd, cwd)) do
      {_out, 0} ->
        :ok

      {out, code} ->
        {:error,
         "Failed to push branch '#{branch}' to origin (exit #{code}): #{String.trim(out)}"}
    end
  end

  defp maybe_cleanup_empty_branch(branch, original_branch, cwd, opts) do
    if original_branch != "" and original_branch != branch and
         not working_tree_dirty?(cwd, opts) and
         not commits_ahead?(branch, original_branch, cwd, opts) do
      _ = run_cmd("git", ["checkout", original_branch], Keyword.put(opts, :cwd, cwd))
      _ = run_cmd("git", ["branch", "-d", branch], Keyword.put(opts, :cwd, cwd))
      :ok
    else
      :ok
    end
  end

  defp ensure_clean_working_tree(cwd, opts) do
    if working_tree_dirty?(cwd, opts) do
      {:error,
       "Working tree has uncommitted changes. Commit or stash your local edits before running `/resolve` so they are not bundled into the fix PR."}
    else
      :ok
    end
  end

  defp ensure_git_repo(cwd, opts) do
    case run_cmd("git", ["rev-parse", "--is-inside-work-tree"], Keyword.put(opts, :cwd, cwd)) do
      {out, 0} ->
        if String.trim(out) == "true", do: :ok, else: {:error, "Not inside a Git working tree."}

      _ ->
        {:error, "Not inside a Git working tree."}
    end
  end

  defp current_branch(cwd, opts) do
    case run_cmd("git", ["branch", "--show-current"], Keyword.put(opts, :cwd, cwd)) do
      {out, 0} -> String.trim(out)
      _ -> ""
    end
  end

  defp default_base_branch(cwd, opts) do
    if Keyword.has_key?(opts, :cmd_runner) do
      Keyword.get(opts, :base_branch, "main")
    else
      Git.default_base_branch(cwd)
    end
  end

  defp branch_exists?(name, cwd, opts) do
    case run_cmd(
           "git",
           ["show-ref", "--verify", "--quiet", "refs/heads/#{name}"],
           Keyword.put(opts, :cwd, cwd)
         ) do
      {_, 0} -> true
      _ -> false
    end
  end

  defp working_tree_dirty?(cwd, opts) do
    case run_cmd("git", ["status", "--short"], Keyword.put(opts, :cwd, cwd)) do
      {out, 0} -> String.trim(out) != ""
      _ -> false
    end
  end

  defp commits_ahead?(branch, original_branch, cwd, opts) do
    range =
      if original_branch != "" and original_branch != branch do
        "#{original_branch}..#{branch}"
      else
        "HEAD~1..HEAD"
      end

    case run_cmd("git", ["rev-list", "--count", range], Keyword.put(opts, :cwd, cwd)) do
      {out, 0} ->
        case Integer.parse(String.trim(out)) do
          {n, ""} when n > 0 -> true
          _ -> false
        end

      _ ->
        false
    end
  end

  # ---------------------------------------------------------------------
  # Internal Helpers
  # ---------------------------------------------------------------------

  defp run_resolution_turn(issue, branch, session_pid, opts) do
    prompt = build_resolution_prompt(issue, branch)

    resolve_fn =
      Keyword.get(opts, :resolve_fn, fn pid, msg ->
        turn_fn = fn -> Session.send_user_message(pid, msg) end

        Yoke.CLI.Spinner.run(
          fn -> Yoke.CLI.Interrupt.run(pid, turn_fn) end,
          title: "Investigating & resolving #{format_issue_id(issue)}… (Ctrl+Q to interrupt)"
        )
      end)

    case resolve_fn.(session_pid, prompt) do
      {:ok, %{content: content}} when is_binary(content) ->
        {:ok, content}

      {:error, reason} ->
        {:error, "Issue resolution turn failed: #{reason}"}

      other ->
        {:error, "Unexpected issue resolution result: #{inspect(other)}"}
    end
  end

  defp check_gh_available(opts) do
    if Keyword.has_key?(opts, :cmd_runner) do
      :ok
    else
      case System.find_executable("gh") do
        nil ->
          {:error,
           "GitHub CLI (`gh`) is required for `/resolve` but was not found on PATH. Install it from https://cli.github.com/ and run `gh auth login`."}

        _ ->
          :ok
      end
    end
  end

  defp run_cmd(cmd, args, opts) do
    cwd = Keyword.get(opts, :cwd, ".")

    case Keyword.get(opts, :cmd_runner) do
      runner when is_function(runner, 3) ->
        runner.(cmd, args, cd: cwd)

      _ ->
        try do
          System.cmd(cmd, args, cd: cwd, stderr_to_stdout: true)
        rescue
          e -> {Exception.message(e), 127}
        end
    end
  end

  defp repo_flag(nil), do: []
  defp repo_flag(""), do: []
  defp repo_flag(repo) when is_binary(repo), do: ["--repo", repo]

  defp normalize_issue(data, fallback_repo, fallback_number) do
    url = Map.get(data, "url") || ""
    inferred_repo = fallback_repo || extract_repo_from_url(url)
    author_map = Map.get(data, "author") || %{}

    labels =
      data
      |> Map.get("labels", [])
      |> List.wrap()
      |> Enum.map(fn
        %{"name" => name} -> to_string(name)
        other -> to_string(other)
      end)

    comments =
      data
      |> Map.get("comments", [])
      |> List.wrap()
      |> Enum.map(fn c ->
        %{
          author: get_in(c, ["author", "login"]) || "unknown",
          body: Map.get(c, "body") || ""
        }
      end)

    %{
      number: Map.get(data, "number") || fallback_number,
      repo: inferred_repo,
      title: Map.get(data, "title") || "",
      body: Map.get(data, "body") || "",
      author: Map.get(author_map, "login") || "unknown",
      author_is_bot: Map.get(author_map, "is_bot") == true,
      state: Map.get(data, "state") || "OPEN",
      url: url,
      labels: labels,
      comments: comments
    }
  end

  defp extract_repo_from_url(url) when is_binary(url) do
    case Regex.run(~r{^https?://[^/]+/([^/\s]+)/([^/\s]+)/issues/\d+}i, url) do
      [_, owner, repo] -> "#{owner}/#{repo}"
      _ -> nil
    end
  end

  defp format_issue_id(%{repo: repo, number: number}) when is_binary(repo) and repo != "" do
    "#{repo}##{number}"
  end

  defp format_issue_id(%{number: number}), do: "##{number}"

  defp ensure_pr_title(title, issue) when is_binary(title) do
    trimmed = String.trim(title)
    if trimmed == "", do: "Fix ##{issue.number}: #{issue.title}", else: trimmed
  end

  defp ensure_pr_title(_, issue), do: "Fix ##{issue.number}: #{issue.title}"

  @doc false
  @spec ensure_issue_reference(String.t() | nil, issue()) :: String.t()
  def ensure_issue_reference(body, issue) do
    base = String.trim(to_string(body || ""))
    issue_num_str = "##{issue.number}"

    already_referenced? =
      String.contains?(base, issue_num_str) or
        (issue.url != "" and String.contains?(base, issue.url))

    if already_referenced? do
      base
    else
      ref =
        if is_binary(issue.repo) and issue.repo != "" do
          "Closes #{issue.repo}##{issue.number}"
        else
          "Closes ##{issue.number}"
        end

      if base == "", do: ref, else: "#{base}\n\n#{ref}"
    end
  end

  defp nonblank_or(val, fallback) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: fallback, else: trimmed
  end

  defp nonblank_or(_, fallback), do: fallback
end
