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

  # Yoke Cloud warm orange/amber/gold palette (mirrors the web app theme)
  @reset "\e[0m"
  @bold "\e[1m"

  @orange "\e[38;5;208m"
  @amber "\e[38;5;214m"
  @gold "\e[38;5;178m"
  @gold_bright "\e[38;5;221m"
  @peach "\e[38;5;215m"
  @border "\e[38;5;136m"

  @fg "\e[38;5;230m"
  @muted "\e[38;5;246m"
  @green "\e[38;5;84m"
  @red "\e[38;5;203m"
  @sky "\e[38;5;117m"

  @bg_brand "\e[48;5;208;38;5;16m"
  @bg_active "\e[48;5;214;38;5;16m"
  @bg_sel "\e[48;5;94;38;5;230m"
  @bg_header "\e[48;5;234;38;5;230m"

  @doc "Renders the complete TUI frame for `{cols, rows}`."
  @spec render(map(), {pos_integer(), pos_integer()}) :: String.t()
  def render(state, {cols, rows}) do
    body_height = max(rows - 6, 5)
    divider = @border <> String.duplicate("─", cols) <> @reset

    lines =
      [
        render_header(state, cols),
        render_tabs(state, cols),
        divider
      ] ++
        pad_lines(render_body(state, cols, body_height), body_height, cols) ++
        [
          divider,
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

    loading_badge =
      if state.loading? do
        label = state[:loading_label] || "Loading…"
        "  ⌛ #{label}"
      else
        ""
      end

    brand_plain = " ◆ YOKE CLOUD "
    brand_w = Output.display_width(brand_plain)

    meta_plain =
      "  #{org_label} (#{role_label} · #{plan_label})#{repo_badge}#{loading_badge} "

    if cols <= brand_w do
      @bg_brand <> @bold <> pad_right(truncate(brand_plain, cols), cols) <> @reset
    else
      rest_w = cols - brand_w
      rest_trimmed = truncate(meta_plain, rest_w)
      pad = String.duplicate(" ", max(rest_w - Output.display_width(rest_trimmed), 0))

      styled_rest =
        if rest_trimmed == meta_plain do
          "  " <>
            @bold <>
            @gold_bright <>
            org_label <>
            @reset <>
            @bg_header <>
            " " <>
            @muted <>
            "(#{role_label} · " <>
            @amber <>
            plan_label <>
            @muted <>
            ")" <>
            if(repo_badge != "", do: @orange <> repo_badge, else: "") <>
            if(loading_badge != "", do: @gold_bright <> loading_badge, else: "") <>
            " "
        else
          @gold_bright <> rest_trimmed
        end

      @bg_brand <>
        @bold <>
        brand_plain <>
        @reset <>
        @bg_header <>
        styled_rest <>
        pad <>
        @reset
    end
  end

  defp render_tabs(state, _cols) do
    Enum.map_join(@tabs, " ", fn {tab_id, label} ->
      if state.tab == tab_id do
        @bg_active <> @bold <> " #{label} " <> @reset
      else
        case String.split(label, " ", parts: 2) do
          [num, name] ->
            " " <> @border <> num <> " " <> @muted <> name <> " " <> @reset

          _ ->
            @muted <> " #{label} " <> @reset
        end
      end
    end)
  end

  defp render_status_line(state, cols) do
    cond do
      state.loading? ->
        label = state[:loading_label] || "Contacting Yoke Cloud…"
        @bold <> @amber <> " ⌛ " <> @gold_bright <> truncate(label, max(cols - 5, 10)) <> @reset

      state.input_mode == :search ->
        @orange <>
          @bold <>
          " Search (/): " <>
          @reset <> @fg <> state.search_draft <> @amber <> "█" <> @reset

      is_binary(state.error) and state.error != "" ->
        @red <>
          @bold <> " ✖ " <> @reset <> @red <> truncate(state.error, max(cols - 4, 10)) <> @reset

      is_binary(state.toast) and state.toast != "" ->
        @green <>
          @bold <>
          " ✔ " <> @reset <> @green <> truncate(state.toast, max(cols - 4, 10)) <> @reset

      true ->
        @border <>
          " Endpoint: " <>
          @muted <> truncate(to_string(state.client.base_url), max(cols - 12, 10)) <> @reset
    end
  end

  defp render_keybar(state, cols) do
    hint =
      cond do
        state.modal == :help ->
          " [Esc/q/?] Close help "

        state.modal == :remediation ->
          " [Tab] Mode (PR/Issue/Workflow/Local AI) · [a] AI Draft · [e] $EDITOR · [Enter] Submit · [Esc] Back "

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

    hint
    |> truncate(cols)
    |> colorize_keybar()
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
    [@amber <> " Loading precision metrics…" <> @reset]
  end

  defp render_precision(%{precision: prec}, cols, height) do
    kpi =
      " " <>
        @muted <>
        "Overall: " <>
        @bold <>
        @gold_bright <>
        format_pct(prec["overall_precision_pct"]) <>
        @reset <>
        @muted <>
        "  Acted: " <>
        @bold <>
        @green <>
        "#{prec["total_acted"] || 0}" <>
        @reset <>
        @muted <>
        "  Ignored: " <>
        @bold <>
        @red <>
        "#{prec["total_ignored"] || 0}" <>
        @reset <>
        @muted <>
        "  Runs: " <>
        @bold <>
        @orange <>
        "#{prec["total_runs"] || 0}" <>
        @reset <>
        @muted <>
        "  Promoted: " <>
        @bold <>
        @green <>
        "#{prec["promoted_patterns"] || 0}" <>
        @reset <>
        @muted <>
        "  Suppressed: " <>
        @bold <> @red <> "#{prec["suppressed_patterns"] || 0}" <> @reset

    rows = prec["by_repo"] || []

    header =
      @bold <>
        @gold <>
        " " <>
        pad_right("REPOSITORY", 36) <>
        pad_right("PRECISION", 12) <>
        pad_right("ACTED", 9) <>
        pad_right("IGNORED", 9) <>
        pad_right("PROMOTED", 10) <>
        "SUPPRESSED" <> @reset

    table_lines =
      if rows == [] do
        [@muted <> " No scored patterns yet." <> @reset]
      else
        Enum.take(rows, max(height - 5, 1))
        |> Enum.map(fn r ->
          " " <>
            @peach <>
            pad_right(truncate(r["repository"] || "-", 34), 36) <>
            @bold <>
            @gold_bright <>
            pad_right(format_pct(r["precision_pct"]), 12) <>
            @reset <>
            @green <>
            pad_right(to_string(r["acted_on"] || 0), 9) <>
            @red <>
            pad_right(to_string(r["ignored"] || 0), 9) <>
            @green <>
            pad_right(to_string(r["promoted_patterns"] || 0), 10) <>
            @red <>
            to_string(r["suppressed_patterns"] || 0) <>
            @reset
        end)
      end

    [kpi, "", header, @border <> String.duplicate("─", min(cols, 90)) <> @reset | table_lines]
  end

  # -------------------------------------------------------------------
  # Tab 2: Runs
  # -------------------------------------------------------------------

  defp render_runs(%{runs: nil}, _cols, _height) do
    [@amber <> " Loading review runs…" <> @reset]
  end

  defp render_runs(%{runs: runs_data} = state, cols, height) do
    runs = runs_data["runs"] || []
    total = runs_data["total"] || length(runs)
    gate_label = state.runs_gate_filter

    meta =
      " " <>
        @muted <>
        "Gate: " <>
        @bold <>
        @orange <>
        gate_label <>
        @reset <>
        @border <>
        " · " <>
        @muted <>
        "Showing #{@gold_bright}#{length(runs)}#{@muted} of #{@gold_bright}#{total}#{@muted} run(s)" <>
        if(is_integer(runs_data["history_days"]),
          do: " (last #{runs_data["history_days"]} days)",
          else: ""
        ) <> @reset

    header =
      @bold <>
        @gold <>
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
        [@muted <> " No runs match the active filter." <> @reset]
      else
        slice
        |> Enum.with_index(offset)
        |> Enum.map(fn {run, idx} ->
          gate_txt = if run["failed"], do: "FAILED", else: "PASSED"
          pr = if run["pr_number"], do: "##{run["pr_number"]}", else: "-"
          repo_cell = pad_right(truncate(run["repository"] || "-", 26), 28)
          pr_cell = pad_right(pr, 7)
          branch_cell = pad_right(truncate(run["branch"] || "-", 14), 16)
          gate_cell = pad_right(gate_txt, 9)
          findings_cell = pad_right(to_string(run["findings_count"] || 0), 10)
          supp_cell = pad_right(to_string(run["suppressed_count"] || 0), 7)
          when_cell = format_ts(run["inserted_at"])

          line =
            " " <>
              repo_cell <>
              pr_cell <>
              branch_cell <>
              gate_cell <>
              findings_cell <>
              supp_cell <>
              when_cell

          cond do
            idx == state.runs_cursor ->
              @bg_sel <> @bold <> pad_right(truncate(line, cols), cols) <> @reset

            Output.display_width(line) <= cols ->
              gate_color = if run["failed"], do: @red, else: @green

              " " <>
                @peach <>
                repo_cell <>
                @gold_bright <>
                pr_cell <>
                @muted <>
                branch_cell <>
                @bold <>
                gate_color <>
                gate_cell <>
                @reset <>
                @amber <>
                findings_cell <>
                @muted <>
                supp_cell <>
                when_cell <>
                @reset

            true ->
              gate =
                if run["failed"],
                  do: @bold <> @red <> "FAILED" <> @reset,
                  else: @bold <> @green <> "PASSED" <> @reset

              String.replace(truncate(line, cols), gate_txt, gate, global: false)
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
            @muted <>
              " Selected: " <>
              @peach <>
              "#{sel["repository"]}" <>
              @border <>
              " · " <>
              @muted <>
              "base " <>
              @gold <>
              short_sha(sel["base_sha"]) <>
              @orange <>
              " → " <>
              @muted <>
              "head " <>
              @gold_bright <>
              short_sha(sel["head_sha"]) <>
              @border <>
              " · " <>
              @muted <> "model: " <> @amber <> "#{sel["model"] || "-"}" <> @reset
          ]
      end

    [meta, "", header | rows] ++ detail
  end

  # -------------------------------------------------------------------
  # Tab 3: Patterns
  # -------------------------------------------------------------------

  defp render_patterns(%{patterns: nil}, _cols, _height) do
    [@amber <> " Loading learned patterns…" <> @reset]
  end

  defp render_patterns(%{patterns: data} = state, cols, height) do
    patterns = data["patterns"] || []
    page = data["page"] || 1
    total_pages = data["total_pages"] || 1
    total_entries = data["total_entries"] || length(patterns)

    filter_bar =
      " " <>
        @muted <>
        "Decision: " <>
        @bold <>
        @orange <>
        state.pattern_decision <>
        @reset <>
        @border <>
        " · " <>
        @muted <>
        "Search: " <>
        @gold_bright <>
        if(state.pattern_query == "", do: "(none)", else: state.pattern_query) <>
        @reset <>
        @border <>
        " · " <>
        @muted <>
        "Page #{@gold_bright}#{page}#{@muted}/#{total_pages} (#{@amber}#{total_entries}#{@muted} total)" <>
        @reset

    header =
      @bold <>
        @gold <>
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
        [@muted <> " No patterns match the active filter. Press [d] or [g] to broaden." <> @reset]
      else
        slice
        |> Enum.with_index(offset)
        |> Enum.map(fn {p, idx} ->
          eff = p["effective_decision"] || p["decision"] || "observe"
          status_txt = if p["override_decision"], do: "#{eff}*", else: eff
          loc = format_file_line(p["file"], p["line"])

          acted = p["acted_on_count"] || 0
          ignored = p["ignored_count"] || 0
          pending = p["pending_count"] || 0
          ev = "✓#{acted} ✗#{ignored} ⏳#{pending}"

          title_w = max(cols - 78, 16)
          title = truncate(p["sample_title"] || p["normalized_title"] || "", title_w)

          status_cell = pad_right(status_txt, 13)
          repo_cell = pad_right(truncate(p["repository"] || "-", 20), 22)
          loc_cell = pad_right(truncate(loc, 24), 26)
          ev_cell = pad_right(ev, 14)

          line = " " <> status_cell <> repo_cell <> loc_cell <> ev_cell <> title

          cond do
            idx == state.patterns_cursor ->
              @bg_sel <> @bold <> pad_right(truncate(line, cols), cols) <> @reset

            Output.display_width(line) <= cols ->
              ev_pad = String.duplicate(" ", max(14 - Output.display_width(ev), 0))

              " " <>
                colorize_status_cell(status_cell, eff) <>
                @peach <>
                repo_cell <>
                @muted <>
                loc_cell <>
                @green <>
                "✓#{acted}" <>
                " " <>
                @red <>
                "✗#{ignored}" <>
                " " <>
                @amber <>
                "⏳#{pending}" <>
                ev_pad <>
                @fg <>
                title <>
                @reset

            true ->
              colorize_status(truncate(line, cols), status_txt, eff)
          end
        end)
      end

    [filter_bar, "", header | rows]
  end

  defp render_pattern_detail(state, cols, height) do
    case state.selected_pattern do
      nil ->
        [@amber <> " Loading pattern detail…" <> @reset]

      %{"pattern" => p} = detail ->
        eff = p["effective_decision"] || p["decision"] || "observe"
        rems = detail["remediations"] || []

        header = [
          @bold <>
            @gold_bright <> " Pattern: #{p["sample_title"] || p["normalized_title"]}" <> @reset,
          " " <>
            @muted <>
            "Repo: " <>
            @peach <>
            "#{p["repository"]}" <>
            @border <>
            " · " <>
            @muted <>
            "File: " <>
            @fg <>
            "#{format_file_line(p["file"], p["line"])}" <>
            @border <>
            " · " <>
            @muted <>
            "Status: " <>
            colorize_status_cell(eff, eff) <>
            if(p["override_decision"], do: @orange <> " (manual override)" <> @reset, else: ""),
          " " <>
            @muted <>
            "Evidence: " <>
            @green <>
            "✓ #{p["acted_on_count"] || 0} acted" <>
            @border <>
            " · " <>
            @red <>
            "✗ #{p["ignored_count"] || 0} ignored" <>
            @border <>
            " · " <>
            @amber <>
            "⏳ #{p["pending_count"] || 0} pending" <>
            @border <>
            " · " <>
            @muted <> "Reason: " <> @gold <> "#{p["reason"] || "-"}" <> @reset,
          @border <> String.duplicate("─", min(cols, 100)) <> @reset
        ]

        md_lines =
          (p["markdown"] || p["sample_title"] || "")
          |> render_markdown_lines()

        rem_lines =
          if rems == [] do
            []
          else
            ["", @bold <> @gold <> " Remediations:" <> @reset] ++
              Enum.map(rems, fn r ->
                ref = r["pr_url"] || r["issue_url"] || r["workflow_id"] || r["id"]

                "  " <>
                  @orange <>
                  "• [#{r["kind"]}] " <>
                  @gold_bright <>
                  "#{r["status"]} " <>
                  @border <> "— " <> @fg <> "#{ref}" <> @reset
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
    [@amber <> " Loading organisation policy…" <> @reset]
  end

  defp render_policy(%{policy: data} = state, _cols, height) do
    frozen? = data["frozen"] == true

    status =
      if frozen?,
        do: @bold <> @orange <> " [FROZEN — unfreeze with 'f' before editing]" <> @reset,
        else: @bold <> @green <> " [EDITABLE — press 'e' to edit in $EDITOR]" <> @reset

    header = [
      @bold <> @gold_bright <> " Organisation Policy (.yoke/policy.json)" <> @reset <> status,
      ""
    ]

    json_lines =
      data["policy"]
      |> Kernel.||(%{})
      |> Json.encode!(pretty: true)
      |> String.split("\n")
      |> Enum.map(&colorize_json_line(" " <> &1))

    visible = Enum.slice(json_lines, state.policy_scroll, max(height - 2, 3))
    header ++ visible
  end

  # -------------------------------------------------------------------
  # Tab 5: Audit
  # -------------------------------------------------------------------

  defp render_audit(%{audit: nil}, _cols, _height) do
    [@amber <> " Loading audit trail…" <> @reset]
  end

  defp render_audit(%{audit: data} = state, cols, height) do
    events = data["events"] || []
    total = data["total"] || length(events)
    filter_label = if state.audit_event_type == "", do: "all", else: state.audit_event_type

    meta =
      " " <>
        @muted <>
        "Event type: " <>
        @bold <>
        @orange <>
        filter_label <>
        @reset <>
        @border <>
        " · " <>
        @muted <>
        "Showing #{@gold_bright}#{length(events)}#{@muted} of #{@gold_bright}#{total}#{@muted} event(s) (retention: #{@amber}#{data["retention_days"] || 90}d#{@muted})" <>
        @reset

    header =
      @bold <>
        @gold <>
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
        [@muted <> " No audit events recorded." <> @reset]
      else
        slice
        |> Enum.with_index(offset)
        |> Enum.map(fn {ev, idx} ->
          reason_w = max(cols - 76, 14)

          when_cell = pad_right(format_ts(ev["inserted_at"]), 21)
          type_cell = pad_right(truncate(ev["event_type"] || "-", 18), 20)
          action_cell = pad_right(truncate(ev["action"] || "-", 8), 10)
          actor_cell = pad_right(truncate(ev["actor"] || "-", 20), 22)
          reason_cell = truncate(ev["reason"] || ev["repository"] || "-", reason_w)

          line = " " <> when_cell <> type_cell <> action_cell <> actor_cell <> reason_cell

          cond do
            idx == state.audit_cursor ->
              @bg_sel <> @bold <> pad_right(truncate(line, cols), cols) <> @reset

            Output.display_width(line) <= cols ->
              " " <>
                @muted <>
                when_cell <>
                @orange <>
                type_cell <>
                @gold_bright <>
                action_cell <>
                @peach <>
                actor_cell <>
                @fg <>
                reason_cell <>
                @reset

            true ->
              truncate(line, cols)
          end
        end)
      end

    [meta, "", header | rows]
  end

  # -------------------------------------------------------------------
  # Tab 6: Settings
  # -------------------------------------------------------------------

  defp render_settings(%{settings: nil}, _cols, _height) do
    [@amber <> " Loading organisation settings…" <> @reset]
  end

  defp render_settings(%{settings: data} = state, cols, _height) do
    org = data["org"] || %{}
    ent = data["entitlements"] || %{}
    usage = data["usage"] || %{}
    installs = data["installations"] || []
    cloud_keys = data["cloud_api_keys"] || []
    ai_keys = data["ai_api_keys"] || []

    plan_line =
      " " <>
        @muted <>
        "Plan: " <>
        @bold <>
        @orange <>
        "#{org["plan"] || "free"}" <>
        @reset <>
        if(ent["unlimited_access"],
          do: " " <> @bold <> @green <> "[Unlimited Access]" <> @reset,
          else: ""
        ) <>
        @border <>
        " · " <>
        @muted <>
        "Status: " <>
        @gold_bright <>
        "#{org["subscription_status"] || "active"}" <>
        @border <>
        " · " <>
        @muted <> "Role: " <> @amber <> "#{data["role"] || "member"}" <> @reset

    usage_line =
      " " <>
        @muted <>
        "Usage: " <>
        @gold_bright <>
        "#{usage["repos"] || 0}/#{ent["max_repos"]}" <>
        @muted <>
        " repos" <>
        @border <>
        " · " <>
        @gold_bright <>
        "#{usage["runs_this_month"] || 0}/#{ent["max_runs_per_month"]}" <>
        @muted <>
        " runs/mo" <>
        @border <>
        " · " <>
        @gold_bright <>
        "#{usage["members"] || 0}/#{ent["max_seats"]}" <>
        @muted <>
        " seats" <>
        @border <>
        " · " <>
        @muted <>
        "API Keys: " <>
        @amber <>
        "#{length(cloud_keys)}" <>
        @muted <>
        " cloud, " <> @amber <> "#{length(ai_keys)}" <> @muted <> " AI" <> @reset

    inst_lines =
      if installs == [] do
        [@muted <> " No GitHub App installations linked. Install via web /settings." <> @reset]
      else
        installs
        |> Enum.with_index()
        |> Enum.map(fn {inst, idx} ->
          repos = Enum.join(inst["repositories"] || [], ", ")
          backfilled = format_ts(inst["last_backfilled_at"])
          acct = "#{inst["account_login"] || "installation"} (##{inst["installation_id"]})"
          repos_trunc = truncate(repos, max(cols - 52, 16))

          line = " #{acct} · repos: #{repos_trunc} · backfilled: #{backfilled}"

          cond do
            idx == state.settings_cursor ->
              @bg_sel <> @bold <> pad_right(truncate(line, cols), cols) <> @reset

            Output.display_width(line) <= cols ->
              " " <>
                @peach <>
                acct <>
                @border <>
                " · " <>
                @muted <>
                "repos: " <>
                @gold_bright <>
                repos_trunc <>
                @border <>
                " · " <>
                @muted <> "backfilled: " <> @amber <> backfilled <> @reset

            true ->
              truncate(line, cols)
          end
        end)
      end

    [
      plan_line,
      usage_line,
      "",
      @bold <> @gold <> " GitHub App Installations" <> @reset,
      @border <> String.duplicate("─", min(cols, 90)) <> @reset
      | inst_lines
    ]
  end

  # -------------------------------------------------------------------
  # Remediation Modal (Phase 3)
  # -------------------------------------------------------------------

  defp render_remediation_modal(%{remediation: nil}, _cols, _height) do
    [@amber <> " Preparing remediation draft from GitHub…" <> @reset]
  end

  defp render_remediation_modal(%{remediation: rem}, cols, height) do
    draft = rem.draft

    mode_bar =
      Enum.map_join(
        [
          {:pr, "Create PR"},
          {:issue, "Open GH Issue"},
          {:workflow, "AI Fix Workflow"},
          {:local_ai, "Fix Now (Local AI)"}
        ],
        "  ",
        fn {m, label} ->
          if rem.mode == m,
            do: @bg_active <> @bold <> " #{label} " <> @reset,
            else: @muted <> " #{label} " <> @reset
        end
      )

    header = [
      @bold <>
        @gold_bright <>
        " Remediate: " <>
        @peach <>
        "#{draft["repository"]}" <> @border <> " · " <> @fg <> "#{draft["file"]}" <> @reset,
      " " <> @muted <> "Mode: " <> @reset <> mode_bar,
      @border <> String.duplicate("─", min(cols, 100)) <> @reset
    ]

    body =
      case rem.mode do
        :pr ->
          ai_note =
            if draft["ai_available"],
              do: @green <> "AI draft available (press 'a')" <> @reset,
              else:
                @muted <> "AI draft not configured on server (use AI Fix Workflow tab)" <> @reset

          diff_lines =
            case rem.diff do
              d when is_binary(d) and d != "" ->
                d |> String.split("\n") |> Enum.map(&colorize_diff_line/1)

              _ ->
                [
                  @muted <>
                    " (No changes yet — press 'e' to edit snippet in $EDITOR or 'a' to draft with AI)" <>
                    @reset
                ]
            end

          [
            " " <>
              @muted <>
              "Branch: " <>
              @gold <>
              "#{draft["base_branch"]}" <>
              @orange <> " ← " <> @gold_bright <> "#{draft["head_branch"]}" <> @reset,
            " " <> @muted <> "Title:  " <> @fg <> "#{rem.pr_title}" <> @reset,
            " #{ai_note}",
            ""
          ] ++ Enum.take(diff_lines, max(height - 9, 4))

        :issue ->
          [
            " " <> @muted <> "Issue Title: " <> @fg <> "#{rem.issue_title}" <> @reset,
            " " <>
              @muted <>
              "Labels:      " <>
              @amber <> "#{Enum.join(draft["issue_labels"] || [], ", ")}" <> @reset,
            " " <>
              @muted <>
              "Press 'e' to edit issue body in $EDITOR, or Enter to open Issue." <> @reset,
            ""
          ] ++
            (rem.issue_body
             |> String.split("\n")
             |> Enum.take(max(height - 9, 4))
             |> Enum.map(&(" " <> @fg <> &1 <> @reset)))

        :workflow ->
          [
            " " <> @muted <> "Workflow: " <> @orange <> "#{draft["workflow_id"]}" <> @reset,
            " " <>
              @muted <>
              "Branch:   " <>
              @gold <>
              "#{draft["base_branch"]}" <>
              @orange <>
              " ← " <>
              @gold_bright <> "#{rem[:head_branch] || draft["head_branch"]}" <> @reset,
            " " <>
              @muted <>
              "Press 'e' to edit extra instructions in $EDITOR, or Enter to dispatch workflow." <>
              @reset,
            "",
            " " <>
              @muted <>
              "Instructions: " <>
              @fg <>
              "#{if rem.workflow_instructions == "", do: "(default)", else: rem.workflow_instructions}" <>
              @reset
          ]

        :local_ai ->
          [
            " " <>
              @muted <>
              "New Branch: " <>
              @bold <>
              @gold_bright <>
              "#{rem[:head_branch] || draft["head_branch"]}" <> @reset,
            " " <> @muted <> "Title:      " <> @fg <> "#{rem.pr_title}" <> @reset,
            " " <>
              @muted <>
              "Creates a new local git branch and runs Yoke AI to produce the fix there." <>
              @reset,
            " " <>
              @muted <>
              "Press 'e' to edit extra instructions in $EDITOR, or Enter to branch & fix now." <>
              @reset,
            "",
            " " <>
              @muted <>
              "Instructions: " <>
              @fg <>
              "#{if rem.workflow_instructions == "", do: "(default)", else: rem.workflow_instructions}" <>
              @reset
          ]
      end

    header ++ body
  end

  defp render_help_modal(_cols) do
    [
      @bold <> @gold_bright <> " Yoke Cloud TUI — Keyboard Shortcuts" <> @reset,
      "",
      @bold <> @orange <> " Global:" <> @reset,
      help_row("1..6", "Switch tabs (Precision, Runs, Patterns, Policy, Audit, Settings)"),
      help_row("Tab", "Next tab"),
      help_row("j / k, ↑/↓", "Move cursor or scroll"),
      help_row("r", "Refresh current tab"),
      help_row("g", "Toggle current local git repo filter"),
      help_row("?", "Toggle this help screen"),
      help_row("q / Ctrl+C", "Quit"),
      "",
      @bold <> @orange <> " Patterns:" <> @reset,
      help_row("Enter", "Open full pattern detail & Markdown body"),
      help_row("d", "Cycle decision filter (all → suppress → promote → observe)"),
      help_row("/", "Search patterns by title/file"),
      help_row("n / N", "Next / previous page"),
      help_row("p / s / x", "Promote / Suppress / Reset manual override"),
      help_row("o", "Open file:line in local $EDITOR (or GitHub in browser)"),
      help_row("R", "Open Remediation flow (Create PR / GH Issue / AI Workflow)"),
      "",
      @bold <> @orange <> " Policy (owner-only mutations):" <> @reset,
      help_row("e", "Edit .yoke/policy.json in $EDITOR and save"),
      help_row("f", "Freeze or unfreeze organisation policy")
    ]
  end

  defp help_row(keys, desc) do
    "   " <> @bold <> @amber <> pad_right(keys, 12) <> @reset <> @fg <> desc <> @reset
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
  defp colorize_diff_line("@@" <> _ = line), do: " " <> @sky <> line <> @reset
  defp colorize_diff_line(line), do: " " <> @fg <> line <> @reset

  defp colorize_status_cell(cell, "promote"), do: @bold <> @green <> cell <> @reset
  defp colorize_status_cell(cell, "suppress"), do: @bold <> @red <> cell <> @reset
  defp colorize_status_cell(cell, _), do: @gold_bright <> cell <> @reset

  defp colorize_status(line, status_txt, "promote"),
    do: String.replace(line, status_txt, @bold <> @green <> status_txt <> @reset, global: false)

  defp colorize_status(line, status_txt, "suppress"),
    do: String.replace(line, status_txt, @bold <> @red <> status_txt <> @reset, global: false)

  defp colorize_status(line, status_txt, _),
    do: String.replace(line, status_txt, @gold_bright <> status_txt <> @reset, global: false)

  defp colorize_keybar(hint) do
    @muted <>
      Regex.replace(~r/(\[[^\]]+\])/, hint, fn _, key ->
        @bold <> @amber <> key <> @reset <> @muted
      end) <>
      @reset
  end

  defp colorize_json_line(line) do
    line
    |> String.replace(~r/^(\s*)("[^"]+")(:)/, "\\1#{@gold}\\2#{@border}\\3#{@fg}")
    |> String.replace(~r/:\s+(true|false|null)\b/, ": #{@orange}\\1#{@fg}")
    |> Kernel.<>(@reset)
  end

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

  defp pad_lines(lines, target_height, cols) do
    clipped = Enum.map(lines, &truncate_ansi(&1, cols))
    len = length(clipped)

    cond do
      len > target_height -> Enum.take(clipped, target_height)
      len < target_height -> clipped ++ List.duplicate("", target_height - len)
      true -> clipped
    end
  end

  defp truncate_ansi(str, max_width) when is_binary(str) and max_width > 1 do
    if Output.display_width(str) <= max_width do
      str
    else
      budget = max_width - 1
      ansi_re = ~r/(\e\][^\e\a]*(?:\e\\|\a)|\e\[[0-9;?]*[a-zA-Z~])/

      {prefix, _w, had_ansi?} =
        str
        |> String.split(ansi_re, include_captures: true)
        |> Enum.reduce_while({"", 0, false}, fn part, {acc, w, ansi?} ->
          cond do
            part == "" ->
              {:cont, {acc, w, ansi?}}

            String.starts_with?(part, "\e") ->
              {:cont, {acc <> part, w, true}}

            true ->
              {next_acc, next_w, halted?} =
                part
                |> String.graphemes()
                |> Enum.reduce_while({acc, w, false}, fn g, {a, cur_w, _} ->
                  gw = Output.grapheme_width(g)

                  if cur_w + gw > budget do
                    {:halt, {a, cur_w, true}}
                  else
                    {:cont, {a <> g, cur_w + gw, false}}
                  end
                end)

              if halted? do
                {:halt, {next_acc, next_w, ansi?}}
              else
                {:cont, {next_acc, next_w, ansi?}}
              end
          end
        end)

      if had_ansi?, do: prefix <> "…" <> @reset, else: prefix <> "…"
    end
  end

  defp truncate_ansi(str, _), do: str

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
