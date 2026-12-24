defmodule Yoke.CLI.CloudTUI.Renderer do
  @moduledoc """
  Pure ANSI screen renderer for `Yoke.CLI.CloudTUI`.

  Returns a printable string for the full terminal frame given `state` and
  `{cols, rows}`, keeping rendering deterministic and easy to unit-test.
  """

  alias Yoke.CLI.Output
  alias Yoke.Json

  @tabs [
    {:precision, "1 Precision"},
    {:runs, "2 Runs"},
    {:patterns, "3 Patterns"},
    {:policy, "4 Policy"},
    {:audit, "5 Audit"},
    {:settings, "6 Settings"}
  ]

  @reset "\e[0m"
  @bold "\e[1m"
  @dim "\e[2m"
  @cyan "\e[36m"
  @green "\e[32m"
  @red "\e[31m"
  @yellow "\e[33m"
  @magenta "\e[35m"
  @bg_active "\e[48;5;24;97m"
  @bg_sel "\e[48;5;238;97m"
  @bg_header "\e[48;5;235;97m"

  @doc "Renders the complete TUI frame for `{cols, rows}`."
  @spec render(map(), {pos_integer(), pos_integer()}) :: String.t()
  def render(state, {cols, rows}) do
    body_height = max(rows - 6, 5)

    lines =
      [
        render_header(state, cols),
        render_tabs(state, cols),
        String.duplicate("─", cols)
      ] ++
        pad_lines(render_body(state, cols, body_height), body_height, cols) ++
        [
          String.duplicate("─", cols),
          render_status_line(state, cols),
          render_keybar(state, cols)
        ]

    "\e[H\e[2J" <> Enum.join(lines, "\r\n")
  end

  @doc "Renders a plain non-TTY summary."
  @spec render_plain_summary(map()) :: String.t()
  def render_plain_summary(state) do
    me = state.me || %{}
    org = me["org"] || %{}
    prec = state.precision || %{}
    runs = state.runs || %{}
    pats = state.patterns || %{}

    """
    Yoke Cloud — #{org["name"] || "Unknown Org"} (#{me["role"] || "member"}, plan: #{org["plan"] || "free"})
    ============================================================
    Precision: #{format_pct(prec["overall_precision_pct"])} (#{prec["total_acted"] || 0} acted / #{prec["total_ignored"] || 0} ignored)
    Runs:      #{runs["total"] || 0}
    Patterns:  #{pats["total_entries"] || 0} total (#{prec["promoted_patterns"] || 0} promoted, #{prec["suppressed_patterns"] || 0} suppressed)
    Policy:    #{if org["policy_frozen"], do: "frozen", else: "editable"}
    """
  end

  # -------------------------------------------------------------------
  # Chrome
  # -------------------------------------------------------------------

  defp render_header(state, cols) do
    me = state.me || %{}
    org = me["org"] || %{}
    ent = me["entitlements"] || %{}

    org_label = org["name"] || state.client.base_url
    role_label = me["role"] || "…"

    plan_label =
      cond do
        ent["unlimited_access"] -> "unlimited"
        is_binary(org["plan"]) -> org["plan"]
        true -> "…"
      end

    repo_badge =
      if is_binary(state.repo_filter) and state.repo_filter != "" do
        "  [repo: #{state.repo_filter}]"
      else
        ""
      end

    loading_badge = if state.loading?, do: "  [loading…]", else: ""

    text =
      " YOKE CLOUD · #{org_label} (#{role_label} · #{plan_label})#{repo_badge}#{loading_badge} "

    @bg_header <> @bold <> pad_right(truncate(text, cols), cols) <> @reset
  end

  defp render_tabs(state, _cols) do
    Enum.map_join(@tabs, "  ", fn {tab_id, label} ->
      if state.tab == tab_id do
        @bg_active <> @bold <> " #{label} " <> @reset
      else
        @dim <> " #{label} " <> @reset
      end
    end)
  end

  defp render_status_line(state, cols) do
    cond do
      state.input_mode == :search ->
        @cyan <> " Search (/): " <> @reset <> state.search_draft <> "█"

      is_binary(state.error) and state.error != "" ->
        @red <> " ✖ " <> truncate(state.error, max(cols - 4, 10)) <> @reset

      is_binary(state.toast) and state.toast != "" ->
        @green <> " ✔ " <> truncate(state.toast, max(cols - 4, 10)) <> @reset

      true ->
        @dim <> " Endpoint: #{state.client.base_url}" <> @reset
    end
  end

  defp render_keybar(state, cols) do
    hint =
      cond do
        state.modal == :help ->
          " [Esc/q/?] Close help "

        state.modal == :remediation ->
          " [Tab] Mode (PR/Issue/Workflow) · [a] AI Draft · [e] $EDITOR · [Enter] Submit · [Esc] Back "

        state.modal == :pattern_detail ->
          " [j/k] Scroll · [p] Promote · [s] Suppress · [x] Reset · [R] Remediate · [o] Open · [Esc] Back "

        state.tab == :patterns ->
          " [j/k] Move · [Enter] Detail · [d] Decision · [/] Search · [g] Local Repo · [p/s/x] Override · [R] Remediate · [n/N] Page · [r] Refresh · [?] Help · [q] Quit "

        state.tab == :policy ->
          " [j/k] Scroll · [e] Edit in $EDITOR (owner) · [f] Freeze/Unfreeze (owner) · [r] Refresh · [?] Help · [q] Quit "

        state.tab == :runs ->
          " [j/k] Move · [f] Gate Filter · [g] Local Repo · [r] Refresh · [?] Help · [q] Quit "

        state.tab == :audit ->
          " [j/k] Move · [f] Event Filter · [r] Refresh · [?] Help · [q] Quit "

        state.tab == :settings ->
          " [j/k] Select Installation · [b] Backfill 50 PRs (owner) · [w] Setup Workflows PR (owner) · [r] Refresh · [?] Help · [q] Quit "

        true ->
          " [1-6] Tabs · [r] Refresh · [?] Help · [q] Quit "
      end

    @dim <> truncate(hint, cols) <> @reset
  end

  # -------------------------------------------------------------------
  # Body Dispatch
  # -------------------------------------------------------------------

  defp render_body(%{modal: :help}, cols, _height) do
    render_help_modal(cols)
  end

  defp render_body(%{modal: :remediation} = state, cols, height) do
    render_remediation_modal(state, cols, height)
  end

  defp render_body(%{modal: :pattern_detail} = state, cols, height) do
    render_pattern_detail(state, cols, height)
  end

  defp render_body(%{tab: :precision} = state, cols, height) do
    render_precision(state, cols, height)
  end

  defp render_body(%{tab: :runs} = state, cols, height) do
    render_runs(state, cols, height)
  end

  defp render_body(%{tab: :patterns} = state, cols, height) do
    render_patterns(state, cols, height)
  end

  defp render_body(%{tab: :policy} = state, cols, height) do
    render_policy(state, cols, height)
  end

  defp render_body(%{tab: :audit} = state, cols, height) do
    render_audit(state, cols, height)
  end

  defp render_body(%{tab: :settings} = state, cols, height) do
    render_settings(state, cols, height)
  end

  # -------------------------------------------------------------------
  # Tab 1: Precision
  # -------------------------------------------------------------------

  defp render_precision(%{precision: nil}, _cols, _height) do
    [@dim <> " Loading precision metrics…" <> @reset]
  end

  defp render_precision(%{precision: prec}, cols, height) do
    kpi =
      " " <>
        @bold <>
        "Overall: " <>
        @cyan <>
        format_pct(prec["overall_precision_pct"]) <>
        @reset <>
        "   Acted: " <>
        @green <>
        "#{prec["total_acted"] || 0}" <>
        @reset <>
        "   Ignored: " <>
        @yellow <>
        "#{prec["total_ignored"] || 0}" <>
        @reset <>
        "   Runs: #{prec["total_runs"] || 0}" <>
        "   Promoted: " <>
        @green <>
        "#{prec["promoted_patterns"] || 0}" <>
        @reset <>
        "   Suppressed: " <>
        @magenta <> "#{prec["suppressed_patterns"] || 0}" <> @reset

    rows = prec["by_repo"] || []

    header =
      @bold <>
        " " <>
        pad_right("REPOSITORY", 36) <>
        pad_right("PRECISION", 12) <>
        pad_right("ACTED", 9) <>
        pad_right("IGNORED", 9) <>
        pad_right("PROMOTED", 10) <>
        "SUPPRESSED" <> @reset

    table_lines =
      if rows == [] do
        [@dim <> " No scored patterns yet." <> @reset]
      else
        Enum.take(rows, max(height - 5, 1))
        |> Enum.map(fn r ->
          " " <>
            pad_right(truncate(r["repository"] || "-", 34), 36) <>
            pad_right(format_pct(r["precision_pct"]), 12) <>
            pad_right(to_string(r["acted_on"] || 0), 9) <>
            pad_right(to_string(r["ignored"] || 0), 9) <>
            pad_right(to_string(r["promoted_patterns"] || 0), 10) <>
            to_string(r["suppressed_patterns"] || 0)
        end)
      end

    [kpi, "", header, String.duplicate("─", min(cols, 90)) | table_lines]
  end

  # -------------------------------------------------------------------
  # Tab 2: Runs
  # -------------------------------------------------------------------

  defp render_runs(%{runs: nil}, _cols, _height) do
    [@dim <> " Loading review runs…" <> @reset]
  end

  defp render_runs(%{runs: runs_data} = state, cols, height) do
    runs = runs_data["runs"] || []
    total = runs_data["total"] || length(runs)
    gate_label = state.runs_gate_filter

    meta =
      " Gate: #{@cyan}#{gate_label}#{@reset} · Showing #{length(runs)} of #{total} run(s)" <>
        if(is_integer(runs_data["history_days"]),
          do: " (last #{runs_data["history_days"]} days)",
          else: ""
        )

    header =
      @bold <>
        " " <>
        pad_right("REPOSITORY", 28) <>
        pad_right("PR", 7) <>
        pad_right("BRANCH", 16) <>
        pad_right("GATE", 9) <>
        pad_right("FINDINGS", 10) <>
        pad_right("SUPP", 7) <>
        "WHEN (UTC)" <> @reset

    list_height = max(height - 6, 3)
    {slice, offset} = viewport_slice(runs, state.runs_cursor, list_height)

    rows =
      if slice == [] do
        [@dim <> " No runs match the active filter." <> @reset]
      else
        slice
        |> Enum.with_index(offset)
        |> Enum.map(fn {run, idx} ->
          gate =
            if run["failed"], do: @red <> "FAILED" <> @reset, else: @green <> "PASSED" <> @reset

          pr = if run["pr_number"], do: "##{run["pr_number"]}", else: "-"

          line =
            " " <>
              pad_right(truncate(run["repository"] || "-", 26), 28) <>
              pad_right(pr, 7) <>
              pad_right(truncate(run["branch"] || "-", 14), 16) <>
              pad_right(if(run["failed"], do: "FAILED", else: "PASSED"), 9) <>
              pad_right(to_string(run["findings_count"] || 0), 10) <>
              pad_right(to_string(run["suppressed_count"] || 0), 7) <>
              format_ts(run["inserted_at"])

          if idx == state.runs_cursor do
            @bg_sel <> pad_right(truncate(line, cols), cols) <> @reset
          else
            String.replace(line, if(run["failed"], do: "FAILED", else: "PASSED"), gate,
              global: false
            )
          end
        end)
      end

    detail =
      case Enum.at(runs, state.runs_cursor) do
        nil ->
          []

        sel ->
          [
            "",
            @dim <>
              " Selected: #{sel["repository"]} · base #{short_sha(sel["base_sha"])} → head #{short_sha(sel["head_sha"])} · model: #{sel["model"] || "-"}" <>
              @reset
          ]
      end

    [meta, "", header | rows] ++ detail
  end

  # -------------------------------------------------------------------
  # Tab 3: Patterns
  # -------------------------------------------------------------------

  defp render_patterns(%{patterns: nil}, _cols, _height) do
    [@dim <> " Loading learned patterns…" <> @reset]
  end

  defp render_patterns(%{patterns: data} = state, cols, height) do
    patterns = data["patterns"] || []
    page = data["page"] || 1
    total_pages = data["total_pages"] || 1
    total_entries = data["total_entries"] || length(patterns)

    filter_bar =
      " Decision: #{@cyan}#{state.pattern_decision}#{@reset}" <>
        " · Search: #{@yellow}#{if(state.pattern_query == "", do: "(none)", else: state.pattern_query)}#{@reset}" <>
        " · Page #{page}/#{total_pages} (#{total_entries} total)"

    header =
      @bold <>
        " " <>
        pad_right("STATUS", 13) <>
        pad_right("REPO", 22) <>
        pad_right("FILE:LINE", 26) <>
        pad_right("EVIDENCE", 14) <>
        "TITLE" <> @reset

    list_height = max(height - 4, 3)
    {slice, offset} = viewport_slice(patterns, state.patterns_cursor, list_height)

    rows =
      if slice == [] do
        [@dim <> " No patterns match the active filter. Press [d] or [g] to broaden." <> @reset]
      else
        slice
        |> Enum.with_index(offset)
        |> Enum.map(fn {p, idx} ->
          eff = p["effective_decision"] || p["decision"] || "observe"
          status_txt = if p["override_decision"], do: "#{eff}*", else: eff
          loc = format_file_line(p["file"], p["line"])

          ev =
            "✓#{p["acted_on_count"] || 0} ✗#{p["ignored_count"] || 0} ⏳#{p["pending_count"] || 0}"

          title_w = max(cols - 78, 16)
          title = truncate(p["sample_title"] || p["normalized_title"] || "", title_w)

          line =
            " " <>
              pad_right(status_txt, 13) <>
              pad_right(truncate(p["repository"] || "-", 20), 22) <>
              pad_right(truncate(loc, 24), 26) <>
              pad_right(ev, 14) <>
              title

          if idx == state.patterns_cursor do
            @bg_sel <> pad_right(truncate(line, cols), cols) <> @reset
          else
            colorize_status(truncate(line, cols), status_txt, eff)
          end
        end)
      end

    [filter_bar, "", header | rows]
  end

  defp render_pattern_detail(state, cols, height) do
    case state.selected_pattern do
      nil ->
        [@dim <> " Loading pattern detail…" <> @reset]

      %{"pattern" => p} = detail ->
        eff = p["effective_decision"] || p["decision"] || "observe"
        rems = detail["remediations"] || []

        header = [
          @bold <> " Pattern: #{p["sample_title"] || p["normalized_title"]}" <> @reset,
          " Repo: #{@cyan}#{p["repository"]}#{@reset} · File: #{format_file_line(p["file"], p["line"])} · Status: #{eff}#{if p["override_decision"], do: " (manual override)", else: ""}",
          " Evidence: ✓ #{p["acted_on_count"] || 0} acted · ✗ #{p["ignored_count"] || 0} ignored · ⏳ #{p["pending_count"] || 0} pending · Reason: #{p["reason"] || "-"}",
          String.duplicate("─", min(cols, 100))
        ]

        md_lines =
          (p["markdown"] || p["sample_title"] || "")
          |> render_markdown_lines()

        rem_lines =
          if rems == [] do
            []
          else
            ["", @bold <> " Remediations:" <> @reset] ++
              Enum.map(rems, fn r ->
                ref = r["pr_url"] || r["issue_url"] || r["workflow_id"] || r["id"]
                "  • [#{r["kind"]}] #{r["status"]} — #{ref}"
              end)
          end

        all_body = md_lines ++ rem_lines
        visible = Enum.slice(all_body, state.detail_scroll, max(height - length(header), 3))
        header ++ visible
    end
  end

  # -------------------------------------------------------------------
  # Tab 4: Policy
  # -------------------------------------------------------------------

  defp render_policy(%{policy: nil}, _cols, _height) do
    [@dim <> " Loading organisation policy…" <> @reset]
  end

  defp render_policy(%{policy: data} = state, _cols, height) do
    frozen? = data["frozen"] == true

    status =
      if frozen?,
        do: @yellow <> " [FROZEN — unfreeze with 'f' before editing]" <> @reset,
        else: @green <> " [EDITABLE — press 'e' to edit in $EDITOR]" <> @reset

    header = [" Organisation Policy (.yoke/policy.json)" <> status, ""]

    json_lines =
      data["policy"]
      |> Kernel.||(%{})
      |> Json.encode!(pretty: true)
      |> String.split("\n")
      |> Enum.map(&(" " <> &1))

    visible = Enum.slice(json_lines, state.policy_scroll, max(height - 2, 3))
    header ++ visible
  end

  # -------------------------------------------------------------------
  # Tab 5: Audit
  # -------------------------------------------------------------------

  defp render_audit(%{audit: nil}, _cols, _height) do
    [@dim <> " Loading audit trail…" <> @reset]
  end

  defp render_audit(%{audit: data} = state, cols, height) do
    events = data["events"] || []
    total = data["total"] || length(events)
    filter_label = if state.audit_event_type == "", do: "all", else: state.audit_event_type

    meta =
      " Event type: #{@cyan}#{filter_label}#{@reset} · Showing #{length(events)} of #{total} event(s) (retention: #{data["retention_days"] || 90}d)"

    header =
      @bold <>
        " " <>
        pad_right("WHEN (UTC)", 21) <>
        pad_right("TYPE", 20) <>
        pad_right("ACTION", 10) <>
        pad_right("ACTOR", 22) <>
        "REASON" <> @reset

    list_height = max(height - 4, 3)
    {slice, offset} = viewport_slice(events, state.audit_cursor, list_height)

    rows =
      if slice == [] do
        [@dim <> " No audit events recorded." <> @reset]
      else
        slice
        |> Enum.with_index(offset)
        |> Enum.map(fn {ev, idx} ->
          reason_w = max(cols - 76, 14)

          line =
            " " <>
              pad_right(format_ts(ev["inserted_at"]), 21) <>
              pad_right(truncate(ev["event_type"] || "-", 18), 20) <>
              pad_right(truncate(ev["action"] || "-", 8), 10) <>
              pad_right(truncate(ev["actor"] || "-", 20), 22) <>
              truncate(ev["reason"] || ev["repository"] || "-", reason_w)

          if idx == state.audit_cursor do
            @bg_sel <> pad_right(truncate(line, cols), cols) <> @reset
          else
            line
          end
        end)
      end

    [meta, "", header | rows]
  end

  # -------------------------------------------------------------------
  # Tab 6: Settings
  # -------------------------------------------------------------------

  defp render_settings(%{settings: nil}, _cols, _height) do
    [@dim <> " Loading organisation settings…" <> @reset]
  end

  defp render_settings(%{settings: data} = state, cols, _height) do
    org = data["org"] || %{}
    ent = data["entitlements"] || %{}
    usage = data["usage"] || %{}
    installs = data["installations"] || []
    cloud_keys = data["cloud_api_keys"] || []
    ai_keys = data["ai_api_keys"] || []

    plan_line =
      " Plan: #{@cyan}#{org["plan"] || "free"}#{@reset}" <>
        if(ent["unlimited_access"], do: " #{@green}[Unlimited Access]#{@reset}", else: "") <>
        " · Status: #{org["subscription_status"] || "active"} · Role: #{data["role"] || "member"}"

    usage_line =
      " Usage: #{usage["repos"] || 0}/#{ent["max_repos"]} repos · " <>
        "#{usage["runs_this_month"] || 0}/#{ent["max_runs_per_month"]} runs/mo · " <>
        "#{usage["members"] || 0}/#{ent["max_seats"]} seats · " <>
        "API Keys: #{length(cloud_keys)} cloud, #{length(ai_keys)} AI"

    inst_lines =
      if installs == [] do
        [@dim <> " No GitHub App installations linked. Install via web /settings." <> @reset]
      else
        installs
        |> Enum.with_index()
        |> Enum.map(fn {inst, idx} ->
          repos = Enum.join(inst["repositories"] || [], ", ")
          backfilled = format_ts(inst["last_backfilled_at"])

          line =
            " #{inst["account_login"] || "installation"} (##{inst["installation_id"]}) · " <>
              "repos: #{truncate(repos, max(cols - 52, 16))} · backfilled: #{backfilled}"

          if idx == state.settings_cursor do
            @bg_sel <> pad_right(truncate(line, cols), cols) <> @reset
          else
            line
          end
        end)
      end

    [
      plan_line,
      usage_line,
      "",
      @bold <> " GitHub App Installations" <> @reset,
      String.duplicate("─", min(cols, 90))
      | inst_lines
    ]
  end

  # -------------------------------------------------------------------
  # Remediation Modal (Phase 3)
  # -------------------------------------------------------------------

  defp render_remediation_modal(%{remediation: nil}, _cols, _height) do
    [@dim <> " Preparing remediation draft from GitHub…" <> @reset]
  end

  defp render_remediation_modal(%{remediation: rem}, cols, height) do
    draft = rem.draft

    mode_bar =
      Enum.map_join(
        [{:pr, "Create PR"}, {:issue, "Open GH Issue"}, {:workflow, "AI Fix Workflow"}],
        "  ",
        fn {m, label} ->
          if rem.mode == m,
            do: @bg_active <> @bold <> " #{label} " <> @reset,
            else: @dim <> " #{label} " <> @reset
        end
      )

    header = [
      @bold <> " Remediate: #{draft["repository"]} · #{draft["file"]}" <> @reset,
      " Mode: " <> mode_bar,
      String.duplicate("─", min(cols, 100))
    ]

    body =
      case rem.mode do
        :pr ->
          ai_note =
            if draft["ai_available"],
              do: "AI draft available (press 'a')",
              else: "AI draft not configured on server (use AI Fix Workflow tab)"

          diff_lines =
            case rem.diff do
              d when is_binary(d) and d != "" ->
                d |> String.split("\n") |> Enum.map(&colorize_diff_line/1)

              _ ->
                [
                  @dim <>
                    " (No changes yet — press 'e' to edit snippet in $EDITOR or 'a' to draft with AI)" <>
                    @reset
                ]
            end

          [
            " Branch: #{draft["base_branch"]} ← #{draft["head_branch"]}",
            " Title:  #{rem.pr_title}",
            " #{ai_note}",
            ""
          ] ++ Enum.take(diff_lines, max(height - 9, 4))

        :issue ->
          [
            " Issue Title: #{rem.issue_title}",
            " Labels:      #{Enum.join(draft["issue_labels"] || [], ", ")}",
            " Press 'e' to edit issue body in $EDITOR, or Enter to open Issue.",
            ""
          ] ++
            (rem.issue_body
             |> String.split("\n")
             |> Enum.take(max(height - 9, 4))
             |> Enum.map(&(" " <> &1)))

        :workflow ->
          [
            " Workflow: #{draft["workflow_id"]}",
            " Ref:      #{draft["base_branch"]}",
            " Press 'e' to edit extra instructions in $EDITOR, or Enter to dispatch workflow.",
            "",
            " Instructions: #{if rem.workflow_instructions == "", do: "(default)", else: rem.workflow_instructions}"
          ]
      end

    header ++ body
  end

  defp render_help_modal(_cols) do
    [
      @bold <> " Yoke Cloud TUI — Keyboard Shortcuts" <> @reset,
      "",
      " Global:",
      "   1..6        Switch tabs (Precision, Runs, Patterns, Policy, Audit, Settings)",
      "   Tab         Next tab",
      "   j / k, ↑/↓  Move cursor or scroll",
      "   r           Refresh current tab",
      "   g           Toggle current local git repo filter",
      "   ?           Toggle this help screen",
      "   q / Ctrl+C  Quit",
      "",
      " Patterns:",
      "   Enter       Open full pattern detail & Markdown body",
      "   d           Cycle decision filter (all → suppress → promote → observe)",
      "   /           Search patterns by title/file",
      "   n / N       Next / previous page",
      "   p / s / x   Promote / Suppress / Reset manual override",
      "   o           Open file:line in local $EDITOR (or GitHub in browser)",
      "   R           Open Remediation flow (Create PR / GH Issue / AI Workflow)",
      "",
      " Policy (owner-only mutations):",
      "   e           Edit .yoke/policy.json in $EDITOR and save",
      "   f           Freeze or unfreeze organisation policy"
    ]
  end

  # -------------------------------------------------------------------
  # Utilities
  # -------------------------------------------------------------------

  defp render_markdown_lines(text) do
    rendered =
      if Code.ensure_loaded?(Marcli) and function_exported?(Marcli, :render, 1) do
        try do
          Marcli.render(text)
        rescue
          _ -> text
        end
      else
        text
      end

    rendered
    |> String.split("\n")
    |> Enum.map(&(" " <> &1))
  end

  defp colorize_diff_line("+" <> _ = line), do: " " <> @green <> line <> @reset
  defp colorize_diff_line("-" <> _ = line), do: " " <> @red <> line <> @reset
  defp colorize_diff_line("@@" <> _ = line), do: " " <> @cyan <> line <> @reset
  defp colorize_diff_line(line), do: " " <> line

  defp colorize_status(line, status_txt, "promote"),
    do: String.replace(line, status_txt, @green <> status_txt <> @reset, global: false)

  defp colorize_status(line, status_txt, "suppress"),
    do: String.replace(line, status_txt, @magenta <> status_txt <> @reset, global: false)

  defp colorize_status(line, _status_txt, _), do: line

  defp viewport_slice(list, cursor, height) do
    total = length(list)

    if total <= height do
      {list, 0}
    else
      offset =
        cond do
          cursor < div(height, 2) -> 0
          cursor + div(height, 2) >= total -> max(total - height, 0)
          true -> cursor - div(height, 2)
        end

      {Enum.slice(list, offset, height), offset}
    end
  end

  defp pad_lines(lines, target_height, _cols) do
    len = length(lines)

    cond do
      len > target_height -> Enum.take(lines, target_height)
      len < target_height -> lines ++ List.duplicate("", target_height - len)
      true -> lines
    end
  end

  defp format_pct(nil), do: "—"
  defp format_pct(val), do: "#{val}%"

  defp format_file_line(nil, _), do: "-"
  defp format_file_line(file, line) when is_integer(line) and line > 0, do: "#{file}:#{line}"
  defp format_file_line(file, _), do: file

  defp format_ts(nil), do: "-"

  defp format_ts(ts) when is_binary(ts) do
    ts |> String.replace("T", " ") |> String.slice(0, 19)
  end

  defp short_sha(nil), do: "-"
  defp short_sha(sha) when is_binary(sha), do: String.slice(sha, 0, 7)

  defp truncate(str, max_width) when is_binary(str) and max_width > 1 do
    if Output.display_width(str) <= max_width do
      str
    else
      budget = max_width - 1

      {prefix, _w} =
        str
        |> String.graphemes()
        |> Enum.reduce_while({"", 0}, fn g, {acc, w} ->
          gw = Output.grapheme_width(g)

          if w + gw > budget do
            {:halt, {acc, w}}
          else
            {:cont, {acc <> g, w + gw}}
          end
        end)

      prefix <> "…"
    end
  end

  defp truncate(str, max_width) when is_binary(str) and max_width == 1 do
    if Output.display_width(str) <= 1, do: str, else: "…"
  end

  defp truncate(str, _), do: to_string(str)

  defp pad_right(str, width) do
    len = Output.display_width(str)
    if len >= width, do: str, else: str <> String.duplicate(" ", width - len)
  end
end
