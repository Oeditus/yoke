defmodule Yoke.PRReview do
  @moduledoc """
  Semi-automated Pull Request code review module.
  Handles structured finding extraction, interactive accept/edit/decline workflows,
  posting atomic reviews with inline comments to GitHub PRs via the `gh` CLI,
  managing living review patterns memory, and constructing fix prompts.
  """

  alias Yoke.CLI.Formatter
  alias Yoke.CLI.QuestionPrompt
  alias Yoke.Json
  alias Yoke.PRReview.Markdown
  alias Yoke.PRReview.Patterns
  alias Yoke.PRReview.ReviewDismissal

  @doc "Builds a review request solely from pinned evidence and explicit review guidance."
  def review_prompt(context, peer_comments \\ [], opts \\ []) do
    plugin_section = elixir_plugins_section(context, opts) <> cure_plugins_section(context, opts)

    pr_conversation =
      Keyword.get(opts, :pr_conversation) || Map.get(context, :pr_conversation, [])

    conversation_section =
      if is_list(pr_conversation) and pr_conversation != [] do
        format_pr_conversation_for_prompt(pr_conversation)
      else
        format_peer_comments_for_prompt(peer_comments)
      end

    """
    Review the committed diff below. Base: #{context.base} (#{context.base_sha}).
    Head: #{context.head} (#{context.head_sha}). Merge base: #{context.merge_base}.
    Working-tree edits are NOT included. Supporting reads default to the head commit;
    read_file/read_files can use revision: "base" to inspect the comparison merge-base,
    including deleted code. No reads inspect the mutable checkout.

    Summarize the actual changes briefly, then report only verified, actionable
    regressions introduced here. Do not report pre-existing issues or speculate.
    Anchor each issue to a changed file and a RIGHT-side diff line, or use a null
    line for a deleted file. Use the read-only tools to verify callers and tests
    when needed. An empty findings array is a valid, complete review.

    <review_commits>
    #{context.log}
    </review_commits>
    <review_stat>
    #{context.stat}
    </review_stat>
    <review_diff>
    #{context.raw_diff}
    </review_diff>
    #{plugin_section}#{conversation_section}
    #{prompt_instructions(cwd: context.cwd)}
    ### Current Project Guidance
    #{Yoke.Config.discover_project_rules(context.cwd)}
    #{Yoke.Rules.build_preamble("cr", context.cwd)}
    """
  end

  defp elixir_plugins_section(context, opts) do
    report =
      case Keyword.get(opts, :elixir_plugin_report) do
        %{} = precomputed ->
          precomputed

        nil ->
          {:ok, res} =
            Yoke.ElixirPlugins.run_on_diff(context.cwd,
              base_ref: context.merge_base,
              head_ref: context.head_sha,
              changed_files: MapSet.to_list(context.changed_paths),
              elixir_plugins: Keyword.get(opts, :elixir_plugins),
              headless: Yoke.Config.CI.ci?()
            )

          res
      end

    case Yoke.ElixirPlugins.format_for_prompt(report) do
      "" -> ""
      formatted -> "<elixir_plugins>\n#{formatted}\n</elixir_plugins>\n"
    end
  end

  defp cure_plugins_section(context, opts) do
    report =
      case Keyword.get(opts, :cure_plugin_report) do
        %{} = precomputed ->
          precomputed

        nil ->
          {:ok, res} =
            Yoke.CurePlugins.run_on_diff(context.cwd,
              base_ref: context.merge_base,
              changed_files: MapSet.to_list(context.changed_paths),
              cure_plugins: Keyword.get(opts, :cure_plugins)
            )

          res
      end

    case Yoke.CurePlugins.format_for_prompt(report) do
      "" -> ""
      formatted -> "<cure_plugins>\n#{formatted}\n</cure_plugins>\n"
    end
  end

  @doc """
  Parses `/review` command arguments into positional target args and merged tuning options.
  """
  def parse_review_args(args, cwd \\ ".") when is_binary(args) do
    argv = OptionParser.split(args)

    strict = [
      endorsements: :boolean,
      summary: :boolean,
      robot_instructions: :boolean,
      inline: :boolean,
      elixir_plugins: :boolean,
      poster_name: :string,
      poster_icon: :string
    ]

    case OptionParser.parse(argv, strict: strict) do
      {parsed, positional, []} ->
        base_opts = Yoke.Config.review_options(cwd)
        overrides = map_parsed_review_opts(parsed)
        {:ok, Enum.join(positional, " "), Keyword.merge(base_opts, overrides)}

      {_parsed, _positional, invalid} ->
        bad = Enum.map_join(invalid, ", ", fn {opt, _val} -> opt end)
        {:error, "Unknown or invalid /review option(s): #{bad}"}
    end
  end

  defp map_parsed_review_opts(parsed) do
    Enum.flat_map(parsed, fn
      {:endorsements, val} -> [post_endorsements: val]
      {:summary, val} -> [post_summary: val]
      {:robot_instructions, val} -> [robot_instructions: val]
      {:inline, val} -> [post_inline_comments: val]
      {:elixir_plugins, val} -> [elixir_plugins: val]
      {:poster_name, val} -> [poster_name: String.trim(val)]
      {:poster_icon, val} -> [poster_icon: String.trim(val)]
    end)
  end

  @doc "Posts findings to the exact PR and commit whose diff was reviewed."
  def post_context_review(context, findings, body, event \\ :derived, opts \\ []) do
    with :ok <- Yoke.PRReview.Context.verify_current(context),
         :ok <- Yoke.PRReview.Context.validate_findings(findings, context) do
      requested_event = requested_review_event(findings, event)
      published_event = published_review_event(context, findings, event)

      payload =
        findings
        |> build_atomic_review_payload(
          body,
          published_event,
          context.valid_lines,
          opts
        )
        |> Map.put("commit_id", context.head_sha)
        |> record_downgrade(requested_event)

      with {:ok, result, final_payload} <-
             post_derived_or_explicit_review(context, payload, event),
           :ok <- maybe_dismiss_change_requests(context, findings, final_payload, result) do
        {:ok, result}
      end
    end
  end

  defp post_derived_or_explicit_review(context, payload, event) do
    case post_atomic_review(context.pr_number, payload, context.cwd) do
      {:ok, result} ->
        {:ok, result, payload}

      {:error, err} when event == :derived ->
        if payload["event"] == "APPROVE" and approval_rejection?(err) do
          fallback_payload = Map.put(payload, "event", "COMMENT")

          case post_atomic_review(context.pr_number, fallback_payload, context.cwd) do
            {:ok, result} -> {:ok, result, fallback_payload}
            {:error, _} = error -> error
          end
        else
          {:error, err}
        end

      {:error, _} = error ->
        error
    end
  end

  # The verdict the findings themselves call for, independent of who authored the PR.
  defp requested_review_event(findings, :derived), do: review_event(findings)

  defp requested_review_event(_findings, event), do: normalize_review_event(event)

  # A change request or approval on a PR authored by the reviewing account is
  # rejected by GitHub, so the author-relative event is resolved from the pinned
  # context. When all green, prefer APPROVE so any earlier CHANGES_REQUESTED is
  # turned into Approved; if GitHub refuses approval permissions, the derived
  # path falls back to COMMENT and dismisses earlier change requests.
  defp published_review_event(context, findings, :derived),
    do: Yoke.PRReview.Context.review_event(context, findings, :approve)

  defp published_review_event(context, findings, event) do
    case normalize_review_event(event) do
      "REQUEST_CHANGES" -> Yoke.PRReview.Context.review_event(context, findings, :approve)
      other -> other
    end
  end

  defp record_downgrade(payload, requested_event) do
    if requested_event == "REQUEST_CHANGES" and payload["event"] == "COMMENT",
      do: Map.put(payload, "downgraded_from", requested_event),
      else: payload
  end

  # A downgraded change request is not a clean pass, so it must never dismiss an
  # earlier one. The guard lives in `ReviewDismissal`; this keeps the call site
  # honest about reaching it.
  defp maybe_dismiss_change_requests(context, findings, payload, result) do
    if payload["event"] in ["COMMENT", "APPROVE"] and
         (actionable_findings(findings) == [] or downgraded?(payload)) do
      ReviewDismissal.dismiss(context, result)
    else
      :ok
    end
  end

  defp downgraded?(payload), do: Map.has_key?(payload, "downgraded_from")

  @type finding :: %{
          id: integer(),
          file: String.t() | nil,
          line: integer() | nil,
          title: String.t(),
          description: String.t(),
          kind: String.t(),
          severity: String.t(),
          fix_suggestion: String.t()
        }

  @doc """
  Appends structured findings format instructions and self-critique rules to the Code Review prompt.
  Optionally includes historical patterns from `.yoke/review_patterns.md`.
  """
  def prompt_instructions(opts \\ []) do
    cwd = Keyword.get(opts, :cwd, ".")
    patterns_section = Patterns.format_patterns_for_prompt(cwd)

    """

    ### 7. Recording & Structured Findings Payload
    Preferred workflow: as you verify each finding, call `record_finding` immediately.
    `record_finding` validates schema and RIGHT-side diff line anchoring on the spot,
    and `withdraw_finding` lets you drop a finding cleanly if later evidence disproves it.
    Use `list_findings` to review what you have recorded before finishing.
    When you have recorded findings with `record_finding`, simply end with a concise
    review summary — you do NOT need to repeat the JSON array (and do NOT emit an empty
    `<findings>[]</findings>` if you recorded findings).

    Alternatively (or if tools are disabled), output at the end of your response exactly
    one <findings>JSON array</findings> payload. Do not wrap it in a Markdown fence. A
    legacy ```json findings block is supported for compatibility, but the <findings>
    envelope is preferred.
    Each object in the array MUST have the following structure:
    <findings>
    [
      {
        "id": 1,
        "file": "path/to/file.ex",
        "line": 42,
        "title": "Short title with `inline_code` in backticks",
        "description": "Clear explanation of the problem with `short_code_pieces` in backticks and multiline code snippets in code fences.",
        "kind": "issue",
        "severity": "high",
        "fix_suggestion": "Proposed code fix or recommendation (can be committable code or fenced block)."
      }
    ]
    </findings>
    Severity can be "high", "medium", "low", or "info". Set `kind` to "issue" for actionable problems.
    Praise may be included separately with `kind: "endorsement"`, severity "info", and an empty `fix_suggestion`.
    Endorsements are observations, NEVER issues or requests for changes. Never include them in any suggested AI prompt, fix prompt, actionable recommendations, or issue count.
    If there are no issues or endorsements, output an empty array `[]`.

    ### 8. Self-Critique Checklist (Drop the suggestion if any apply):
    1. Another PR in the branch stack already addresses it.
    2. A feature flag or supervisor already gates the risk.
    3. It is speculative about an unconfirmed future or consumers that do not exist.
    4. It is naming/formatting bikeshedding on clear code.
    5. It is latent: it only bites if a currently-guaranteed condition changes with no concrete reason to expect that change.
    6. It flags duplication in tests or UI code; reserve DRY comments strictly for business logic.
    7. Another reviewer or existing PR comment already raised it.
    8. A blocking CI check (compiler, credo, dialyzer, formatter) already flags it — **except** verified findings from `<elixir_plugins>` (`oeditus_credo` security/anti-pattern checks and `propwise` property-test candidates), which should be surfaced.
    9. It claims the code contradicts a ticket without quoting the verbatim ticket text.
    10. It flags code as unused when a subsequent part of the system consumes it.
    11. **Your own reasoning refutes it.** If, while verifying a finding, you conclude that the
        concern does not hold ("this is fine", "not a new regression", "withdrawn", "no action
        needed"), the finding MUST be dropped entirely. Never publish a finding whose text retracts
        itself: a comment that says "withdrawn" is a false positive that wastes the author's time and
        trains them to ignore the reviewer. Reason privately; publish only conclusions you still
        stand behind. If you are unsure, drop it — a missed finding is cheaper than a retracted one.
    ### 9. Tone & Comment Phrasing Rules:
    - **Actual test improvements for `propwise`**: Whenever `<elixir_plugins>` includes `propwise` candidates that apply to changed code, present them as actual, concrete test improvements (ready-to-use `ExUnit` / `ExUnitProperties` `property` tests in `fix_suggestion`, tailored to the function's real types, invariants, and corresponding `*_test.exs` file—not as abstract advice).
    - **Technical issues only**: Never raise process, organizational, or interpersonal concerns.
    - **Praise outstanding code**: Highlight outstanding craftsmanship in a separate Endorsements section, using plain text and `kind: "endorsement"`.
    - **No emojis**: Do not use Unicode emojis or GitHub emoji shortcodes in review text, findings, endorsements, or suggested prompts. The application alone adds its branding marker and severity circles.
    - **Markdown formatting for GitHub PR comments**:
      - Findings payload fields (`title`, `description`, `fix_suggestion`) are posted directly as GitHub Pull Request inline review comments and summary items. They MUST be formatted in rich GitHub-flavored Markdown, NEVER plain text.
      - **Backticks for code pieces**: Enclose all short code pieces—function/macro calls and arities (e.g. `mark_read/2`), expressions (e.g. `send(self(), ...)`), module/type names (e.g. `LiveView`), atoms/keys (e.g. `:comment_event`), variables/assigns (e.g. `socket.assigns.view`), and file paths (e.g. `config/dev.exs`)—in single backticks (`...`).
      - **Code fences for multiline snippets**: Enclose all multiline code blocks in fenced code blocks with language identifiers (e.g. ```elixir ... ```) or ```suggestion ... ``` for direct replacement code. Never emit raw unfenced multiline code.
    - **Enforce proper typography**:
      - Use real em dashes (—) for parenthetical clauses or abrupt breaks—never double hyphens (--) or loose hyphens.
      - Use proper curly typographic quotes (“ ” and ‘ ’) in prose explanations and commentary instead of plain straight quotes (" '). Straight quotes and backticks must still be used inside code snippets and JSON.
    - **No rhetorical fillers**: Strip AI filler phrases (“it’s worth noting”, “this is a classic”, “let’s dive into”).
    - **Subtitles must match their content**: Every section heading and sub-label (e.g. “File: Scanner.scan”, “Risk: …”, “Recommendation: …”) MUST accurately describe the content that follows it. Never emit a subtitle that names a file, symbol, or topic the section does not actually discuss. Triple-check each subtitle against its body before finalizing; if they do not correspond, fix the subtitle (or move the content) so they do.
    - **Ask rather than assert** when a difference could be deliberate (e.g., “The ticket specifies X, but the code does Y. Is this intentional?”).
    - **Actionable & Committable**: Provide concrete replacement code in `fix_suggestion` whenever possible.
    #{patterns_section}
    """
  end

  @doc """
  Parses a completed review, treating an absent findings payload as no issues.
  Invalid output returns no findings; use `Yoke.PRReview.Findings.parse_review/1`
  when a diagnostic is required.
  """
  def parse_findings(review_md) when is_binary(review_md) do
    case Yoke.PRReview.Findings.parse_review(review_md) do
      {:ok, findings} -> findings
      {:error, _reason} -> []
    end
  end

  def parse_findings(_), do: []

  @doc """
  Identifies explicit endorsements and legacy informational praise with no fix.
  An explicit issue remains actionable even with informational severity or no suggested fix.
  """
  def endorsement?(finding) when is_map(finding) do
    kind = Map.get(finding, :kind) || Map.get(finding, "kind")
    severity = Map.get(finding, :severity) || Map.get(finding, "severity") || ""
    fix = Map.get(finding, :fix_suggestion) || Map.get(finding, "fix_suggestion") || ""

    case kind |> to_string() |> String.downcase() |> String.trim() do
      kind when kind in ["endorsement", "praise", "kudos"] ->
        true

      "issue" ->
        false

      _ ->
        String.downcase(String.trim(to_string(severity))) == "info" and
          String.trim(to_string(fix)) == ""
    end
  end

  @doc """
  Returns only issues eligible for fix prompts and review-pattern memory.
  """
  def actionable_findings(findings), do: Enum.reject(findings, &endorsement?/1)

  @doc "Returns the code-review verdict independently of GitHub approval permissions."
  def review_verdict(findings) do
    if actionable_findings(findings) == [], do: "Approved", else: "Changes requested"
  end

  @doc """
  Selects the GitHub event from actionable findings. A clean code review is
  published as a COMMENT, not a formal PR approval that can satisfy merge rules.

  This is the permission-independent decision. When the reviewing account also
  authored the PR, use `Yoke.PRReview.Context.review_event/3`, which degrades a
  change request to a comment that GitHub accepts.
  """
  def review_event(findings) do
    if actionable_findings(findings) == [], do: "COMMENT", else: "REQUEST_CHANGES"
  end

  defp parse_int(str) do
    case Integer.parse(str) do
      {i, _} -> i
      :error -> nil
    end
  end

  @doc """
  Runs an interactive session allowing the user to review findings one by one.
  Supports Accept [i], Edit [e], Decline [d], Accept ALL, and Decline ALL.
  """
  def interactive_review(findings, _opts \\ []) when is_list(findings) do
    if findings == [] do
      {:ok, [], []}
    else
      total = length(findings)

      IO.puts(
        "\n" <>
          Formatter.format_info(
            "Found #{total} code review item(s), including issues and endorsements. Reviewing interactively…"
          ) <> "\n"
      )

      review_loop(findings, 1, total, [], [])
    end
  end

  defp review_loop([], _idx, _total, accepted, declined) do
    {:ok, Enum.reverse(accepted), Enum.reverse(declined)}
  end

  defp review_loop([f | rest], idx, total, accepted, declined) do
    print_finding_card(f, idx, total)

    question = "Review Finding #{idx}/#{total}: \"#{f.title}\""

    options = [
      "Accept finding (Recommended)",
      "Edit finding",
      "Decline finding",
      "Accept ALL remaining findings",
      "Decline ALL remaining findings"
    ]

    res =
      QuestionPrompt.ask_single_question(question, options, false, true, progress: {idx, total})

    case res do
      %{cancelled: true} ->
        {:ok, Enum.reverse(accepted), Enum.reverse(declined) ++ [f | rest]}

      _ ->
        selected =
          case res do
            %{selected: [choice | _]} -> choice
            %{custom: custom} when is_binary(custom) -> custom
            _ -> "Decline"
          end

        cond do
          String.contains?(selected, "Accept ALL") or String.contains?(selected, "Accept All") ->
            all_remaining_accepted = [f | rest]
            {:ok, Enum.reverse(accepted) ++ all_remaining_accepted, Enum.reverse(declined)}

          String.contains?(selected, "Decline ALL") or String.contains?(selected, "Decline All") ->
            all_remaining_declined = [f | rest]
            {:ok, Enum.reverse(accepted), Enum.reverse(declined) ++ all_remaining_declined}

          String.contains?(selected, "Edit") ->
            edited_f = edit_finding_interactively(f)
            review_loop(rest, idx + 1, total, [edited_f | accepted], declined)

          String.starts_with?(selected, "Accept") or String.contains?(selected, "Accept") ->
            review_loop(rest, idx + 1, total, [f | accepted], declined)

          true ->
            review_loop(rest, idx + 1, total, accepted, [f | declined])
        end
    end
  end

  defp edit_finding_interactively(f) do
    IO.puts("\n" <> Formatter.cyan() <> "✎ Editing finding ##{f.id}:" <> Formatter.reset())

    IO.puts(Formatter.dim() <> "Current title: " <> f.title <> Formatter.reset())
    new_title = prompt_line("New title (press Enter to keep): ", f.title)

    IO.puts(Formatter.dim() <> "Current description: " <> f.description <> Formatter.reset())
    new_desc = prompt_line("New description (press Enter to keep): ", f.description)

    IO.puts(
      Formatter.dim() <> "Current fix suggestion: " <> f.fix_suggestion <> Formatter.reset()
    )

    new_fix = prompt_line("New fix suggestion (press Enter to keep): ", f.fix_suggestion)

    %{
      f
      | title: new_title,
        description: new_desc,
        fix_suggestion: new_fix
    }
  end

  defp prompt_line(prompt_text, default_val) do
    case IO.gets(prompt_text) do
      :eof ->
        default_val

      {:error, _} ->
        default_val

      input ->
        trimmed = String.trim(input)
        if trimmed == "", do: default_val, else: trimmed
    end
  end

  defp print_finding_card(f, idx, total) do
    severity_colored =
      case String.downcase(to_string(f.severity)) do
        "high" -> Formatter.red() <> "HIGH" <> Formatter.reset()
        "medium" -> Formatter.yellow() <> "MEDIUM" <> Formatter.reset()
        "low" -> Formatter.cyan() <> "LOW" <> Formatter.reset()
        _ -> Formatter.gray() <> String.upcase(to_string(f.severity)) <> Formatter.reset()
      end

    kind_label =
      if endorsement?(f) do
        Formatter.green() <> "ENDORSEMENT (observation only)" <> Formatter.reset()
      else
        Formatter.bold() <> "ISSUE" <> Formatter.reset()
      end

    location =
      cond do
        f.file && f.line -> "#{f.file}:#{f.line}"
        f.file -> f.file
        true -> "General / Architectural"
      end

    fix_block =
      if is_binary(f.fix_suggestion) and String.trim(f.fix_suggestion) != "" do
        "\n│ " <>
          Formatter.bold() <> "Fix Suggestion:" <> Formatter.reset() <> " " <> f.fix_suggestion
      else
        ""
      end

    card = """
    #{Formatter.cyan()}╭─ 󰋗 Finding #{idx}/#{total} ───────────────────────────────────────────╮#{Formatter.reset()}
    │ #{Formatter.bold()}Title:#{Formatter.reset()} #{f.title}
    │ #{Formatter.bold()}Location:#{Formatter.reset()} #{location}  [Kind: #{kind_label}]  [Severity: #{severity_colored}]
    │ #{Formatter.bold()}Description:#{Formatter.reset()} #{f.description}#{fix_block}
    #{Formatter.cyan()}╰─────────────────────────────────────────────────────────────╯#{Formatter.reset()}
    """

    IO.puts(card)
  end

  @doc """
  Builds the fix prompt to be sent back to the LLM agent model.
  """
  def build_fix_prompt(accepted_findings) when is_list(accepted_findings) do
    accepted_findings = actionable_findings(accepted_findings)

    if accepted_findings == [] do
      ""
    else
      findings_text =
        accepted_findings
        |> Enum.with_index(1)
        |> Enum.map_join("\n\n", fn {f, idx} ->
          loc = fix_prompt_location(f)

          fix =
            if is_binary(f.fix_suggestion) and f.fix_suggestion != "",
              do: "\n   Suggested Fix: " <> f.fix_suggestion,
              else: ""

          # The title is emitted verbatim on the first line (in square brackets)
          # and MUST NOT be truncated, regardless of its length.
          """
          #{idx}. [#{f.title}]
             #{loc}
             Severity: #{f.severity}
             Description: #{f.description}#{fix}
          """
        end)

      """
      There are some issues found by Yoke, please examine and apply when you see fit:

      #{findings_text}
      """
    end
  end

  # Renders the location line for a finding in the fix prompt.
  #
  # Every finding MUST carry both a file name and a line number so the model
  # can apply the fix precisely. When a line number is unavailable we still
  # emit the file name plus an explicit placeholder, and when the file itself
  # is unknown we emit a clearly-scoped general marker.
  defp fix_prompt_location(f) do
    file = if is_binary(f.file) and f.file != "", do: f.file, else: nil

    cond do
      file && f.line -> "File: #{file}:#{f.line}"
      file -> "File: #{file} (line number unavailable — locate the relevant site in this file)"
      true -> "Scope: General (no specific file or line number was identified)"
    end
  end

  @doc """
  Builds the Markdown body for the GitHub PR comment/review.

  Pass `:ownership_notice` to explain a downgraded change request, for example when
  the reviewing account authored the pull request.
  """
  def build_pr_comment_body(accepted_findings, _fix_prompt \\ "", opts \\ []) do
    post_endorsements = Keyword.get(opts, :post_endorsements, true)

    posted_findings =
      if post_endorsements,
        do: accepted_findings,
        else: actionable_findings(accepted_findings)

    post_summary = Keyword.get(opts, :post_summary, true)

    if not post_summary and posted_findings != [] do
      ""
    else
      issues = actionable_findings(accepted_findings)

      summary =
        cond do
          posted_findings == [] ->
            "No actionable issues found."

          issues == [] ->
            "No actionable issues found. There are some comments left with observations."

          true ->
            "There are some comments left. Please address the reported issues."
        end

      cwd = Keyword.get(opts, :cwd, ".")

      poster_name =
        Keyword.get(opts, :poster_name) ||
          Keyword.get(opts, :assistant_name) ||
          Yoke.Config.assistant_name(cwd)

      poster_icon = Keyword.get(opts, :poster_icon, "\u{1FAA2}") |> to_string() |> String.trim()

      header =
        if poster_icon == "",
          do: "## Review from #{poster_name}",
          else: "## #{poster_icon} Review from #{poster_name}"

      robot_block =
        if Keyword.get(opts, :robot_instructions, false) and issues != [] do
          robot_prompt = issues |> build_fix_prompt() |> String.trim_trailing()

          """

          ---

          ### Recommended Fix Prompt
          ```
          #{robot_prompt}
          ```
          """
        else
          ""
        end

      notice =
        case Keyword.get(opts, :ownership_notice) do
          notice when is_binary(notice) and notice != "" -> "\n> #{notice}\n"
          _ -> ""
        end

      """
      #{header}

      **Code review: #{review_verdict(accepted_findings)}**

      #{summary}
      #{notice}#{robot_block}
      #{ReviewDismissal.marker()}
      """
      |> Markdown.sanitize_review_body()
    end
  end

  @doc """
  Parses git unified diff text and extracts the MapSet of `{file_path, line_number}`
  locations present on the RIGHT (added/context) side of hunks.
  """
  def parse_diff_right_lines(diff_text) when is_binary(diff_text) do
    lines = String.split(diff_text, "\n")

    {set, _cur_file, _cur_line} =
      Enum.reduce(lines, {MapSet.new(), nil, nil}, fn line, {set_acc, cur_file, cur_line} ->
        cond do
          String.starts_with?(line, "diff --git ") ->
            {set_acc, nil, nil}

          String.starts_with?(line, "+++ ") and is_nil(cur_line) ->
            file = line |> String.replace_prefix("+++ ", "") |> diff_file_path()
            {set_acc, file, nil}

          String.starts_with?(line, "@@ ") ->
            case Regex.run(~r/@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@/, line) do
              [_, start_line_str] ->
                start_line = String.to_integer(start_line_str)
                {set_acc, cur_file, start_line}

              _ ->
                {set_acc, cur_file, nil}
            end

          is_binary(cur_file) and is_integer(cur_line) ->
            cond do
              String.starts_with?(line, "+") ->
                new_set = MapSet.put(set_acc, {cur_file, cur_line})
                {new_set, cur_file, cur_line + 1}

              String.starts_with?(line, " ") ->
                new_set = MapSet.put(set_acc, {cur_file, cur_line})
                {new_set, cur_file, cur_line + 1}

              String.starts_with?(line, "-") ->
                # Deletions do not advance right-side line number
                {set_acc, cur_file, cur_line}

              true ->
                {set_acc, cur_file, cur_line}
            end

          true ->
            {set_acc, cur_file, cur_line}
        end
      end)

    set
  end

  defp diff_file_path("b/" <> path), do: String.trim_trailing(path, "\t")

  defp diff_file_path("\"" <> quoted) do
    if String.ends_with?(quoted, "\"") do
      quoted
      |> binary_part(0, byte_size(quoted) - 1)
      |> then(fn path ->
        Regex.replace(~r/\\([0-7]{1,3}|.)/s, path, fn _, escaped ->
          case escaped do
            "n" ->
              "\n"

            "t" ->
              "\t"

            "r" ->
              "\r"

            "a" ->
              <<7>>

            "b" ->
              <<8>>

            "f" ->
              <<12>>

            "v" ->
              <<11>>

            value ->
              if Regex.match?(~r/^[0-7]+$/, value),
                do: <<String.to_integer(value, 8)>>,
                else: value
          end
        end)
      end)
      |> then(fn
        "b/" <> path -> path
        _ -> nil
      end)
    end
  end

  defp diff_file_path(_path), do: nil

  @doc """
  Builds an atomic GitHub review payload.
  Sorts findings into valid inline comments (lines on the right side of diff)
  and top-level body sidenotes (lines outside diff or general architectural findings).
  `event` can be "APPROVE", "COMMENT", "REQUEST_CHANGES", or `:derived`.
  """
  def build_atomic_review_payload(
        accepted_findings,
        review_body,
        event \\ :derived,
        valid_diff_lines \\ nil,
        opts \\ []
      ) do
    event_str =
      normalize_review_event(
        if event == :derived, do: review_event(accepted_findings), else: event
      )

    post_endorsements = Keyword.get(opts, :post_endorsements, true)
    post_inline_comments = Keyword.get(opts, :post_inline_comments, true)

    posted_findings =
      if post_endorsements,
        do: accepted_findings,
        else: actionable_findings(accepted_findings)

    {inline_comments, body_sidenotes} =
      if post_inline_comments do
        Enum.split_with(posted_findings, fn f ->
          if f.file && f.line do
            if is_nil(valid_diff_lines) do
              true
            else
              MapSet.member?(valid_diff_lines, {f.file, f.line})
            end
          else
            false
          end
        end)
      else
        {[], posted_findings}
      end

    comments_payload =
      Enum.map(inline_comments, fn f ->
        %{
          "path" => f.file,
          "line" => f.line,
          "side" => "RIGHT",
          "body" => format_inline_comment_body(f)
        }
      end)

    # Inline details belong only in inline comments. Off-diff observations
    # must remain in the body; tolerate legacy callers that already list them.
    novel_sidenotes =
      Enum.reject(body_sidenotes, fn f ->
        title = to_string(f.title)
        formatted_title = Markdown.format_inline_code(title)
        sanitized_title = Markdown.strip_emojis(title)

        title != "" and
          Enum.any?([title, formatted_title, sanitized_title], fn candidate ->
            String.trim(candidate) != "" and String.contains?(review_body, candidate)
          end)
      end)

    full_body =
      case novel_sidenotes do
        [] ->
          review_body

        [_ | _] ->
          sidenotes_text =
            Enum.map_join(novel_sidenotes, "\n", fn f ->
              loc = if f.file, do: "`#{f.file}`#{if f.line, do: ":#{f.line}"}", else: "General"
              "#### #{loc}\n\n" <> format_sidenote_body(f)
            end)

          if String.trim(review_body) == "" do
            "### General Observations & Out-of-Diff Notes\n" <> sidenotes_text
          else
            review_body <> "\n\n### General Observations & Out-of-Diff Notes\n" <> sidenotes_text
          end
      end

    %{
      "event" => event_str,
      "body" => Markdown.sanitize_review_body(full_body),
      "comments" => comments_payload
    }
  end

  defp normalize_review_event(event) do
    case String.upcase(to_string(event)) do
      "APPROVE" -> "APPROVE"
      "REQUEST_CHANGES" -> "REQUEST_CHANGES"
      "CHANGES_REQUESTED" -> "REQUEST_CHANGES"
      _ -> "COMMENT"
    end
  end

  defp format_inline_comment_body(f) do
    Markdown.format_inline_comment_body(f)
  end

  defp format_sidenote_body(f) do
    Markdown.format_sidenote_body(f)
  end

  @doc """
  Posts an atomic review (body + inline comments) to a GitHub PR using `gh api`.
  Falls back to standard PR comment if the API call fails or inline comments are rejected.
  """
  def post_atomic_review(target_or_head, payload, cwd \\ ".") do
    payload =
      payload
      |> Map.update!("body", &Markdown.sanitize_review_body/1)
      |> Map.update("comments", [], fn comments ->
        Enum.map(
          comments,
          &Map.update!(&1, "body", fn body -> Markdown.sanitize_review_body(body) end)
        )
      end)

    case System.find_executable("gh") do
      nil ->
        {:error, "GitHub CLI ('gh') is not installed or not found in PATH."}

      _gh_path ->
        with {:ok, pr_info} <- detect_pr(target_or_head, cwd),
             {:ok, repo_name} <- get_repo_name(cwd) do
          pr_num = to_string(pr_info.number)

          temp_file =
            Path.join(
              System.tmp_dir!(),
              "yoke_review_#{pr_num}_#{System.unique_integer([:positive])}.json"
            )

          File.write!(temp_file, Json.encode!(payload))

          api_path = "repos/#{repo_name}/pulls/#{pr_num}/reviews"
          args = ["api", "-X", "POST", api_path, "--input", temp_file]

          case System.cmd("gh", args, cd: cwd, stderr_to_stdout: true) do
            {out, 0} ->
              File.rm(temp_file)

              identity =
                case Json.decode(out) do
                  {:ok, %{"id" => id, "user" => %{"id" => reviewer_id}}} ->
                    %{review_id: id, reviewer_id: reviewer_id}

                  _ ->
                    %{}
                end

              result =
                Map.merge(
                  %{number: pr_num, url: pr_info.url, event: payload["event"]},
                  identity
                )

              {:ok, mark_downgrade(result, payload)}

            {err, _code} ->
              File.rm(temp_file)

              # If atomic reviews fail (e.g. invalid line number rejection), fall back to top-level PR comment.
              # A review GitHub refuses on ownership grounds may be retried once as a
              # plain comment, because no other event can carry the same findings.
              cond do
                payload["event"] != "COMMENT" and not ownership_rejection?(err) ->
                  {:error,
                   "GitHub rejected the review: #{String.trim(err)}. No fallback comment was posted."}

                payload["commit_id"] != nil and not ownership_rejection?(err) ->
                  {:error,
                   "GitHub rejected the review: #{String.trim(err)}. No fallback comment was posted."}

                true ->
                  case post_to_github_pr(target_or_head, payload["body"], cwd) do
                    {:ok, res} ->
                      {:ok,
                       res
                       |> Map.put(:fallback_comment, true)
                       |> Map.put_new(:event, "COMMENT")
                       |> mark_downgrade(payload)
                       |> mark_ownership_downgrade(payload, err)}

                    {:error, fallback_err} ->
                      {:error,
                       "Atomic review failed: #{String.trim(err)}; fallback comment failed: #{fallback_err}"}
                  end
              end
          end
        end
    end
  end

  # Records that a change request was published as a comment, so downstream
  # consumers never mistake a downgraded verdict for a clean review.
  defp mark_downgrade(result, %{"event" => "COMMENT", "downgraded_from" => from})
       when is_binary(from),
       do: Map.put(result, :downgraded_from, from)

  defp mark_downgrade(result, _payload), do: result

  # GitHub refused the change request because the reviewing account authored the
  # PR. The published comment is still a change request in substance, so record it
  # as downgraded and never let it dismiss an earlier one.
  defp mark_ownership_downgrade(result, payload, err) do
    if payload["event"] == "REQUEST_CHANGES" and ownership_rejection?(err) do
      Map.put(result, :downgraded_from, "REQUEST_CHANGES")
    else
      result
    end
  end

  @doc """
  Determines the GitHub repository (`owner/repo`) using `gh repo view`.
  """
  def get_repo_name(cwd \\ ".") do
    case System.cmd("gh", ["repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"],
           cd: cwd,
           stderr_to_stdout: true
         ) do
      {out, 0} -> {:ok, String.trim(out)}
      {err, _} -> {:error, "Could not determine GitHub repository: #{String.trim(err)}"}
    end
  end

  @doc """
  Fetches the raw diff for a PR using `gh pr diff <n>`.
  """
  def fetch_pr_diff(pr_num, cwd \\ ".") do
    case System.cmd("gh", ["pr", "diff", to_string(pr_num)], cd: cwd, stderr_to_stdout: true) do
      {diff, 0} -> {:ok, diff}
      {err, _} -> {:error, "Failed to fetch PR diff: #{String.trim(err)}"}
    end
  end

  @doc """
  Posts accepted findings and review summary to GitHub PR using `gh` CLI.
  """
  def post_to_github_pr(target_or_head, pr_body, cwd \\ ".") do
    pr_body = Markdown.sanitize_review_body(pr_body)

    case System.find_executable("gh") do
      nil ->
        {:error, "GitHub CLI ('gh') is not installed or not found in PATH."}

      _gh_path ->
        case detect_pr(target_or_head, cwd) do
          {:ok, pr_info} ->
            pr_num = to_string(pr_info.number)

            case System.cmd("gh", ["pr", "comment", pr_num, "--body", pr_body],
                   cd: cwd,
                   stderr_to_stdout: true
                 ) do
              {_out, 0} ->
                {:ok, %{number: pr_num, url: pr_info.url}}

              {out, _code} ->
                case System.cmd("gh", ["pr", "review", pr_num, "--comment", "--body", pr_body],
                       cd: cwd,
                       stderr_to_stdout: true
                     ) do
                  {_out2, 0} ->
                    {:ok, %{number: pr_num, url: pr_info.url}}

                  {out2, _code2} ->
                    {:error, "Failed to post PR comment via gh: #{out} / #{out2}"}
                end
            end

          {:error, err} ->
            {:error, err}
        end
    end
  end

  @doc """
  Returns true when GitHub refused a review because the reviewing account also
  authored the pull request.
  """
  def ownership_rejection?(message) when is_binary(message) do
    String.contains?(String.downcase(message), "your own pull request")
  end

  def ownership_rejection?(_message), do: false

  @doc """
  Returns true when GitHub refused an APPROVE review because the token or
  reviewing account is not permitted to approve pull requests.
  """
  def approval_rejection?(message) when is_binary(message) do
    down = String.downcase(message)

    ownership_rejection?(down) or
      String.contains?(down, "not permitted to approve pull requests") or
      String.contains?(down, "can not approve") or
      String.contains?(down, "cannot approve")
  end

  def approval_rejection?(_message), do: false

  @doc """
  Returns the login of the authenticated GitHub account, or `nil` when it cannot
  be determined. Installation tokens do not support this endpoint, so a failure is
  never fatal; callers must treat `nil` as an unknown identity.
  """
  def current_user(cwd \\ ".") do
    case System.cmd("gh", ["api", "user", "--jq", ".login"], cd: cwd, stderr_to_stdout: true) do
      {out, 0} ->
        case String.trim(out) do
          "" -> nil
          login -> login
        end

      {_out, _code} ->
        nil
    end
  end

  @doc """
  Detects PR info (number, url, head, base, author) using `gh` CLI.
  `target` can be a numeric string ("123"), integer (123), branch name ("feature-x"), or nil (current branch).
  """
  def detect_pr(target \\ nil, cwd \\ ".") do
    target_str =
      cond do
        is_integer(target) -> to_string(target)
        is_binary(target) -> String.trim(target)
        true -> ""
      end

    args =
      cond do
        Regex.match?(~r/^\d+$/, target_str) ->
          [
            "pr",
            "view",
            target_str,
            "--json",
            "number,url,title,body,headRefName,baseRefName,headRefOid,baseRefOid,author"
          ]

        target_str != "" and target_str != "HEAD" ->
          [
            "pr",
            "view",
            target_str,
            "--json",
            "number,url,title,body,headRefName,baseRefName,author"
          ]

        true ->
          [
            "pr",
            "view",
            "--json",
            "number,url,title,body,headRefName,baseRefName,headRefOid,baseRefOid,author"
          ]
      end

    case System.cmd("gh", args, cd: cwd, stderr_to_stdout: true) do
      {out, 0} ->
        case Json.decode(out) do
          {:ok, %{"number" => num, "url" => url} = map} ->
            author_login =
              case Map.get(map, "author") do
                %{"login" => l} when is_binary(l) -> l
                l when is_binary(l) -> l
                _ -> nil
              end

            author_is_bot =
              case Map.get(map, "author") do
                %{"is_bot" => true} -> true
                _ -> false
              end

            {:ok,
             %{
               number: num,
               url: url,
               title: Map.get(map, "title"),
               body: Map.get(map, "body"),
               head: Map.get(map, "headRefName"),
               base: Map.get(map, "baseRefName"),
               base_sha: Map.get(map, "baseRefOid"),
               head_sha: Map.get(map, "headRefOid"),
               author: author_login,
               author_is_bot: author_is_bot
             }}

          _ ->
            {:error, "Could not parse gh pr view JSON output."}
        end

      {out, _code} ->
        {:error, "gh pr view failed: #{String.trim(out)}"}
    end
  end

  @doc """
  Fetches the full conversation history on the GitHub Pull Request page:
  inline review comments (including reply threads), review summaries (with state),
  and general conversation comments — from ALL participants including previous
  Robby Ott reviews, peer reviewers, and PR author replies.
  Returns `{:ok, conversation_list}` sorted chronologically, or `{:error, reason}`.
  """
  def fetch_pr_conversation(target_or_pr_num, opts \\ []) do
    cwd = Keyword.get(opts, :cwd, ".")
    explicit_author = Keyword.get(opts, :pr_author)

    with {:ok, pr_info} <- resolve_pr_info(target_or_pr_num, cwd),
         {:ok, repo_name} <- get_repo_name(cwd) do
      pr_num = to_string(pr_info.number)
      pr_author = explicit_author || pr_info.author

      inline_comments = fetch_inline_review_comments(repo_name, pr_num, cwd)
      pr_view_comments = fetch_pr_view_comments(pr_num, cwd)

      conversation =
        (inline_comments ++ pr_view_comments)
        |> Enum.reject(fn c -> String.trim(c.body) == "" end)
        |> Enum.map(fn c -> Map.put(c, :is_pr_author, pr_author?(c, pr_author)) end)
        |> deduplicate_comments()
        |> Enum.sort_by(&conversation_sort_key/1)

      {:ok, conversation}
    else
      {:error, err} -> {:error, err}
    end
  end

  @doc """
  Fetches all peer review comments (inline review comments, review summaries, and conversation comments)
  on the GitHub Pull Request page, excluding comments made by the PR author.
  Returns `{:ok, comments_list}` on success or `{:error, reason}` on failure.
  """
  def fetch_peer_comments(target_or_pr_num, opts \\ []) do
    with {:ok, conversation} <- fetch_pr_conversation(target_or_pr_num, opts) do
      {:ok, Enum.reject(conversation, &Map.get(&1, :is_pr_author, false))}
    end
  end

  defp resolve_pr_info(pr_num, cwd) when is_integer(pr_num) do
    detect_pr(to_string(pr_num), cwd)
  end

  defp resolve_pr_info(target, cwd) do
    detect_pr(target, cwd)
  end

  defp fetch_inline_review_comments(repo_name, pr_num, cwd) do
    case System.cmd(
           "gh",
           [
             "api",
             "repos/#{repo_name}/pulls/#{pr_num}/comments?per_page=100",
             "--paginate",
             "--slurp"
           ],
           cd: cwd,
           stderr_to_stdout: true
         ) do
      {out, 0} ->
        case Json.decode(out) do
          {:ok, list} when is_list(list) ->
            list
            |> unwrap_json_pages()
            |> Enum.filter(&is_map/1)
            |> Enum.map(fn item ->
              line =
                Map.get(item, "line") ||
                  Map.get(item, "original_line") ||
                  Map.get(item, "start_line") ||
                  Map.get(item, "original_start_line")

              line_int =
                cond do
                  is_integer(line) -> line
                  is_binary(line) -> parse_int(line)
                  true -> nil
                end

              %{
                id: Map.get(item, "id"),
                in_reply_to_id: Map.get(item, "in_reply_to_id"),
                type: :inline,
                file: Map.get(item, "path"),
                line: line_int,
                author: get_in(item, ["user", "login"]) || "unknown",
                body: Map.get(item, "body") || "",
                diff_hunk: Map.get(item, "diff_hunk"),
                state: nil,
                created_at: Map.get(item, "created_at")
              }
            end)

          _ ->
            []
        end

      _ ->
        []
    end
  end

  defp unwrap_json_pages(list) when is_list(list) do
    if Enum.all?(list, &is_list/1), do: Enum.concat(list), else: list
  end

  defp fetch_pr_view_comments(pr_num, cwd) do
    case System.cmd("gh", ["pr", "view", pr_num, "--json", "comments,reviews"],
           cd: cwd,
           stderr_to_stdout: true
         ) do
      {out, 0} ->
        case Json.decode(out) do
          {:ok, map} when is_map(map) ->
            raw_reviews = Map.get(map, "reviews") || []
            raw_comments = Map.get(map, "comments") || []

            reviews =
              Enum.map(raw_reviews, fn r ->
                %{
                  id: Map.get(r, "id"),
                  in_reply_to_id: nil,
                  type: :review,
                  file: nil,
                  line: nil,
                  author: get_in(r, ["author", "login"]) || "unknown",
                  body: Map.get(r, "body") || "",
                  diff_hunk: nil,
                  state: Map.get(r, "state"),
                  created_at: Map.get(r, "submittedAt") || Map.get(r, "createdAt")
                }
              end)

            comments =
              Enum.map(raw_comments, fn c ->
                %{
                  id: Map.get(c, "id"),
                  in_reply_to_id: nil,
                  type: :issue,
                  file: nil,
                  line: nil,
                  author: get_in(c, ["author", "login"]) || "unknown",
                  body: Map.get(c, "body") || "",
                  diff_hunk: nil,
                  state: nil,
                  created_at: Map.get(c, "createdAt")
                }
              end)

            reviews ++ comments

          _ ->
            []
        end

      _ ->
        []
    end
  end

  defp conversation_sort_key(comment) do
    created_at = Map.get(comment, :created_at)
    {if(is_binary(created_at) and created_at != "", do: 0, else: 1), created_at || ""}
  end

  defp pr_author?(_comment, nil), do: false

  defp pr_author?(comment, pr_author) when is_binary(pr_author) do
    author = to_string(comment.author || "")
    String.downcase(author) == String.downcase(pr_author)
  end

  defp deduplicate_comments(comments) do
    Enum.uniq_by(comments, fn c ->
      {c.author, c.file, c.line, String.trim(c.body)}
    end)
  end

  @doc """
  Formats the full PR conversation (previous reviews, peer comments, and PR
  author replies) for inclusion in the code review LLM prompt so subsequent
  reviews take the entire conversation into consideration.
  """
  def format_pr_conversation_for_prompt(conversation) when is_list(conversation) do
    meaningful =
      conversation
      |> Enum.reject(&(String.trim(to_string(Map.get(&1, :body, ""))) == ""))

    if meaningful == [] do
      ""
    else
      id_to_index =
        meaningful
        |> Enum.with_index(1)
        |> Enum.reduce(%{}, fn {c, idx}, acc ->
          case Map.get(c, :id) do
            nil -> acc
            id -> Map.put(acc, id, idx)
          end
        end)

      formatted =
        meaningful
        |> Enum.with_index(1)
        |> Enum.map_join("\n\n", fn {c, idx} ->
          loc =
            cond do
              c[:file] && c[:line] -> "`#{c[:file]}:#{c[:line]}`"
              c[:file] -> "`#{c[:file]}`"
              true -> "General / PR Summary"
            end

          author_label =
            case c[:author] do
              a when is_binary(a) and a != "" and a != "unknown" ->
                role = if Map.get(c, :is_pr_author, false), do: " (PR author)", else: ""
                " by @#{a}#{role}"

              _ ->
                ""
            end

          state_label =
            case Map.get(c, :state) do
              s when is_binary(s) and s != "" -> " (#{s})"
              _ -> ""
            end

          reply_label =
            case Map.get(c, :in_reply_to_id) do
              nil ->
                ""

              parent_id ->
                case Map.get(id_to_index, parent_id) do
                  nil -> " (reply)"
                  parent_idx -> " (reply to ##{parent_idx})"
                end
            end

          type_label =
            c
            |> Map.get(:type, :comment)
            |> Atom.to_string()
            |> String.capitalize()

          """
          #{idx}. [#{type_label}#{state_label} on #{loc}#{author_label}#{reply_label}]
             #{indent_text(c.body, 3)}
          """
        end)

      """

      ### 6.1 Prior Pull Request Conversation & Reviews
      The following is the full conversation and review history that has already occurred on this PR (including earlier reviews from Robby Ott, other reviewers, and replies from the PR author).
      CRITICAL REQUIREMENTS:
      1. Take the ENTIRE conversation into consideration before reporting findings.
      2. Verify whether previously requested changes have been addressed in the current diff.
      3. Respect explanations, intentional design decisions, and clarifications already provided by the PR author or reviewers — do NOT re-litigate resolved points or duplicate issues already raised by other reviewers.
      4. Only report unresolved regressions or genuinely new issues introduced in the current diff.

      #{formatted}
      """
    end
  end

  def format_pr_conversation_for_prompt(_), do: ""

  @doc """
  Formats peer comments for inclusion in the code review LLM prompt so the model
  is aware of issues already raised on the PR page.
  """
  def format_peer_comments_for_prompt(peer_comments) when is_list(peer_comments) do
    meaningful_comments =
      peer_comments
      |> Enum.reject(&(String.trim(&1.body) == ""))

    if meaningful_comments == [] do
      ""
    else
      formatted =
        meaningful_comments
        |> Enum.with_index(1)
        |> Enum.map_join("\n\n", fn {c, idx} ->
          loc =
            cond do
              c.file && c.line -> "`#{c.file}:#{c.line}`"
              c.file -> "`#{c.file}`"
              true -> "General / PR Summary"
            end

          author_label = if c.author && c.author != "unknown", do: " by @#{c.author}", else: ""
          type_label = Atom.to_string(c.type) |> String.capitalize()

          """
          #{idx}. [#{type_label} on #{loc}#{author_label}]
             #{indent_text(c.body, 3)}
          """
        end)

      """

      ### 6.1 Existing Peer Review Comments on PR Page (Already Reported — Do NOT Re-report)
      The following findings and observations have ALREADY been reported by other peer reviewers on the PR page.
      CRITICAL REQUIREMENT: Do NOT duplicate, repeat, or re-report any issue already presented below. You must SILENTLY DROP them from your review and your structured findings JSON array. Focus strictly on fresh, unreported problems:

      #{formatted}
      """
    end
  end

  def format_peer_comments_for_prompt(_), do: ""

  defp indent_text(text, spaces) do
    padding = String.duplicate(" ", spaces)
    text |> String.split("\n") |> Enum.map_join("\n", &"#{padding}#{&1}")
  end

  @doc """
  Filters findings, silently dropping those already reported by peer reviewers on the PR page.
  """
  def drop_already_reported(findings, peer_comments)
      when is_list(findings) and is_list(peer_comments) do
    if peer_comments == [] do
      findings
    else
      Enum.reject(findings, fn finding ->
        finding_already_reported?(finding, peer_comments)
      end)
    end
  end

  def drop_already_reported(findings, _), do: findings

  @doc """
  Checks if a discrete finding has already been reported by any of the peer comments on the PR page.
  """
  def finding_already_reported?(finding, peer_comments)
      when is_map(finding) and is_list(peer_comments) do
    Enum.any?(peer_comments, fn comment ->
      comment_reports_finding?(comment, finding)
    end)
  end

  def finding_already_reported?(_, _), do: false

  @common_stop_words MapSet.new([
                       "a",
                       "about",
                       "above",
                       "after",
                       "again",
                       "against",
                       "all",
                       "also",
                       "an",
                       "and",
                       "any",
                       "are",
                       "aren't",
                       "as",
                       "at",
                       "be",
                       "because",
                       "been",
                       "before",
                       "being",
                       "below",
                       "between",
                       "both",
                       "but",
                       "by",
                       "can",
                       "cannot",
                       "could",
                       "couldn't",
                       "did",
                       "didn't",
                       "do",
                       "does",
                       "doesn't",
                       "doing",
                       "don't",
                       "down",
                       "during",
                       "each",
                       "else",
                       "few",
                       "for",
                       "from",
                       "further",
                       "had",
                       "hadn't",
                       "has",
                       "hasn't",
                       "have",
                       "haven't",
                       "having",
                       "he",
                       "her",
                       "here",
                       "hers",
                       "herself",
                       "him",
                       "himself",
                       "his",
                       "how",
                       "if",
                       "in",
                       "into",
                       "is",
                       "isn't",
                       "it",
                       "it's",
                       "its",
                       "itself",
                       "just",
                       "me",
                       "more",
                       "most",
                       "must",
                       "my",
                       "myself",
                       "no",
                       "nor",
                       "not",
                       "of",
                       "off",
                       "on",
                       "once",
                       "only",
                       "or",
                       "other",
                       "ought",
                       "our",
                       "ours",
                       "ourselves",
                       "out",
                       "over",
                       "own",
                       "please",
                       "same",
                       "should",
                       "shouldn't",
                       "so",
                       "some",
                       "such",
                       "than",
                       "that",
                       "the",
                       "their",
                       "theirs",
                       "them",
                       "themselves",
                       "then",
                       "there",
                       "these",
                       "they",
                       "this",
                       "those",
                       "through",
                       "to",
                       "too",
                       "under",
                       "until",
                       "up",
                       "very",
                       "was",
                       "wasn't",
                       "we",
                       "were",
                       "weren't",
                       "what",
                       "when",
                       "where",
                       "which",
                       "while",
                       "who",
                       "whom",
                       "why",
                       "with",
                       "won't",
                       "would",
                       "wouldn't",
                       "you",
                       "your",
                       "yours",
                       "yourself",
                       "yourselves"
                     ])

  defp normalize_path(nil), do: nil

  defp normalize_path(path) when is_binary(path) do
    path
    |> String.trim()
    |> String.replace_prefix("./", "")
    |> String.downcase()
  end

  defp same_file?(path_a, path_b) do
    a = normalize_path(path_a)
    b = normalize_path(path_b)
    is_binary(a) and is_binary(b) and a != "" and a == b
  end

  defp extract_code_identifiers(text) when is_binary(text) do
    backticked =
      Regex.scan(~r/`([^`]+)`/, text)
      |> Enum.map(fn [_, m] -> String.trim(m) |> String.downcase() end)
      |> Enum.reject(&(&1 == "" or String.length(&1) < 3))

    snake_case =
      Regex.scan(~r/\b[a-z0-9]+_[a-z0-9_]+\b/i, text)
      |> Enum.map(fn [m] -> String.trim(m) |> String.downcase() end)
      |> Enum.reject(&(String.length(&1) < 4))

    camel_case =
      Regex.scan(~r/\b[A-Z][a-zA-Z0-9]{2,}\b/, text)
      |> Enum.map(fn [m] -> String.trim(m) |> String.downcase() end)

    dotted =
      Regex.scan(~r/\b[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)+\b/, text)
      |> Enum.map(fn [m] -> String.trim(m) |> String.downcase() end)

    (backticked ++ snake_case ++ camel_case ++ dotted)
    |> MapSet.new()
  end

  defp extract_significant_words(text) when is_binary(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_]/, " ")
    |> String.split(~r/\s+/, trim: true)
    |> Enum.reject(fn w ->
      String.length(w) < 4 or
        MapSet.member?(@common_stop_words, w) or
        Regex.match?(~r/^\d+$/, w)
    end)
    |> MapSet.new()
  end

  defp extract_significant_words(_), do: MapSet.new()

  defp extract_suggestion_code(body) when is_binary(body) do
    case Regex.run(~r/```suggestion\s*\n(.*?)```/s, body) do
      [_, code] -> String.trim(code)
      _ -> nil
    end
  end

  defp comment_reports_finding?(comment, finding) do
    c_body = comment.body || ""
    c_body_trimmed = String.trim(c_body)

    if c_body_trimmed == "" or praise_only?(c_body_trimmed) do
      false
    else
      f_text = "#{finding.title} #{finding.description} #{finding.fix_suggestion}"
      f_id_tokens = extract_code_identifiers(f_text)
      c_id_tokens = extract_code_identifiers(c_body)
      shared_id_tokens = MapSet.intersection(f_id_tokens, c_id_tokens)

      f_words = extract_significant_words("#{finding.title} #{finding.description}")
      c_words = extract_significant_words(c_body)
      shared_words = MapSet.intersection(f_words, c_words)

      c_suggestion = extract_suggestion_code(c_body)

      cond do
        # 1. Exact or near line in the same file
        same_file?(comment.file, finding.file) and is_integer(comment.line) and
          is_integer(finding.line) and abs(comment.line - finding.line) <= 5 ->
          line_diff = abs(comment.line - finding.line)

          cond do
            c_suggestion != nil ->
              true

            line_diff == 0 ->
              MapSet.size(shared_id_tokens) > 0 or MapSet.size(shared_words) > 0

            true ->
              MapSet.size(shared_id_tokens) > 0 or MapSet.size(shared_words) >= 2
          end

        # 2. Same file with shared code identifiers or high word overlap
        same_file?(comment.file, finding.file) ->
          cond do
            c_suggestion != nil and is_binary(finding.fix_suggestion) and
              finding.fix_suggestion != "" and
                suggestion_matches?(c_suggestion, finding.fix_suggestion) ->
              true

            MapSet.size(shared_id_tokens) >= 1 and MapSet.size(shared_words) >= 1 ->
              true

            MapSet.size(shared_id_tokens) >= 2 ->
              true

            MapSet.size(shared_words) >= 3 ->
              true

            jaccard_similarity(f_words, c_words) >= 0.25 and MapSet.size(shared_words) >= 2 ->
              true

            true ->
              false
          end

        # 3. Comment mentions the file (e.g. top-level review or issue comment)
        comment_mentions_file?(c_body, finding.file) ->
          cond do
            MapSet.size(shared_id_tokens) >= 1 ->
              true

            MapSet.size(shared_words) >= 2 ->
              true

            true ->
              false
          end

        # 4. Across files or general finding: title or strong identifiers match
        true ->
          title_clean =
            finding.title
            |> String.downcase()
            |> String.replace("`", "")
            |> String.trim()

          cond do
            title_clean != "" and String.length(title_clean) >= 12 and
                String.contains?(String.downcase(c_body), title_clean) ->
              true

            MapSet.size(shared_id_tokens) >= 2 and MapSet.size(shared_words) >= 2 ->
              true

            MapSet.size(shared_words) >= 4 and jaccard_similarity(f_words, c_words) >= 0.35 ->
              true

            true ->
              false
          end
      end
    end
  end

  @praise_words MapSet.new([
                  "lgtm",
                  "looks",
                  "good",
                  "nice",
                  "great",
                  "thanks",
                  "thank",
                  "you",
                  "approved",
                  "perfect",
                  "awesome",
                  "cool",
                  "fine",
                  "plus",
                  "one",
                  "to",
                  "me"
                ])

  defp praise_only?(body) do
    words =
      body
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]/, " ")
      |> String.split(~r/\s+/, trim: true)

    words != [] and Enum.all?(words, &MapSet.member?(@praise_words, &1))
  end

  defp comment_mentions_file?(_body, nil), do: false

  defp comment_mentions_file?(body, file) when is_binary(body) and is_binary(file) do
    file_norm = normalize_path(file)
    base = Path.basename(file_norm)
    body_down = String.downcase(body)

    (file_norm != "" and String.contains?(body_down, file_norm)) or
      (String.length(base) >= 5 and String.contains?(body_down, base))
  end

  defp suggestion_matches?(suggestion, fix) do
    s_words = extract_significant_words(suggestion)
    f_words = extract_significant_words(fix)
    shared = MapSet.intersection(s_words, f_words)
    MapSet.size(shared) >= 2 or jaccard_similarity(s_words, f_words) >= 0.3
  end

  defp jaccard_similarity(set_a, set_b) do
    union = MapSet.union(set_a, set_b)
    union_size = MapSet.size(union)

    if union_size == 0 do
      0.0
    else
      intersection = MapSet.intersection(set_a, set_b)
      MapSet.size(intersection) / union_size
    end
  end
end
