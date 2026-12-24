defmodule Yoke.CLI.CloudTUI do
  @moduledoc """
  Full-screen interactive Elixir TUI for Yoke Cloud, embedded in the `yoke` CLI
  (`yoke cloud` / `yoke cloud tui`).

  Pure-Elixir ANSI alternate-screen UI (zero NIFs, escript-compatible) with:
  - Precision overview, Review Runs, Learned Patterns (filter/search/paginate/detail/override),
    Organisation Policy (`$EDITOR` editing & owner freeze/unfreeze), and Audit Trail
  - Remediation modal (Create PR with `$EDITOR` & AI draft, Open GitHub Issue, AI Fix Workflow)
  - Local git repo auto-detection (`g` to scope to current repo, `o` to open `file:line` locally)
  """

  alias Yoke.CLI.CloudTUI.{GitContext, Renderer}
  alias Yoke.CLI.{Editor, Formatter, LineEditor, TerminalOwner}
  alias Yoke.Cloud.{DashboardClient, DeviceAuth}
  alias Yoke.{Git, Json}

  @tabs [:precision, :runs, :patterns, :policy, :audit, :settings]
  @auto_refresh_ms 30_000
  @decisions ["all", "suppress", "promote", "observe"]
  @gate_filters ["all", "failed", "passed"]
  @audit_filters [
    "",
    "ai_guard.block",
    "ai_guard.allow",
    "policy.frozen",
    "policy.unfrozen",
    "api_key.created",
    "api_key.revoked",
    "device.approved",
    "sso.login"
  ]

  @doc "Launches the Yoke Cloud TUI (or prints a plain summary when non-TTY)."
  @spec run(keyword()) :: :ok
  def run(opts \\ []) do
    state = new_state(opts)

    if Keyword.get(opts, :force_tty, false) or tty?() do
      run_tty(state, opts)
    else
      state = load_initial_data(state)
      IO.puts(Renderer.render_plain_summary(state))
      :ok
    end
  end

  @doc "Builds initial TUI state (exported for unit tests)."
  @spec new_state(keyword()) :: map()
  def new_state(opts \\ []) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())

    {local_repo, local_branch} =
      Keyword.get_lazy(opts, :git_context, fn -> GitContext.detect(cwd) end)

    initial_repo = Keyword.get(opts, :repo) || ""

    %{
      client: Keyword.fetch!(opts, :client),
      cwd: cwd,
      local_repo: local_repo,
      local_branch: local_branch,
      repo_filter: initial_repo,
      tab: :patterns,
      modal: nil,
      input_mode: nil,
      search_draft: "",
      loading?: false,
      loading_label: nil,
      error: nil,
      toast: nil,
      me: nil,
      precision: nil,
      runs: nil,
      runs_cursor: 0,
      runs_gate_filter: "all",
      patterns: nil,
      patterns_cursor: 0,
      pattern_decision: "all",
      pattern_query: "",
      pattern_page: 1,
      selected_pattern: nil,
      detail_scroll: 0,
      policy: nil,
      policy_scroll: 0,
      audit: nil,
      audit_cursor: 0,
      audit_event_type: "",
      settings: nil,
      settings_cursor: 0,
      remediation: nil,
      last_refresh_ms: System.monotonic_time(:millisecond),
      auto_refresh_ms: Keyword.get(opts, :auto_refresh_ms, @auto_refresh_ms),
      editor_fn: Keyword.get(opts, :editor_fn, &default_edit_text/2),
      open_file_fn: Keyword.get(opts, :open_file_fn, &default_open_local_file/2),
      open_url_fn: Keyword.get(opts, :open_url_fn, &DeviceAuth.open_browser/1),
      local_fix_fn: Keyword.get(opts, :local_fix_fn, &default_local_ai_fix/3),
      render_fn: Keyword.get(opts, :render_fn, fn _ -> :ok end)
    }
  end

  @doc "Loads `/v1/client/me` and the active tab."
  @spec load_initial_data(map()) :: map()
  def load_initial_data(state) do
    state =
      with_loading(state, "Connecting to Yoke Cloud…", fn ->
        case DashboardClient.me(state.client) do
          {:ok, me} -> %{state | me: me, error: nil}
          {:error, :unauthorized} -> %{state | error: "Session expired. Run `yoke cloud login`."}
          {:error, reason} -> %{state | error: reason}
        end
      end)

    load_tab(state, state.tab)
  end

  @doc "Loads data for a specific tab."
  @spec load_tab(map(), atom()) :: map()
  def load_tab(state, :precision) do
    with_loading(state, "Loading precision…", fn ->
      case DashboardClient.precision(state.client) do
        {:ok, data} -> %{state | precision: data, error: nil}
        {:error, reason} -> set_error(state, reason)
      end
    end)
  end

  def load_tab(state, :runs) do
    params = %{
      "repo" => state.repo_filter,
      "gate" => state.runs_gate_filter
    }

    with_loading(state, "Loading runs…", fn ->
      case DashboardClient.runs(state.client, params) do
        {:ok, data} ->
          max_idx = max(length(data["runs"] || []) - 1, 0)
          %{state | runs: data, runs_cursor: min(state.runs_cursor, max_idx), error: nil}

        {:error, reason} ->
          set_error(state, reason)
      end
    end)
  end

  def load_tab(state, :patterns) do
    params = %{
      "decision" => state.pattern_decision,
      "repo" => state.repo_filter,
      "q" => state.pattern_query,
      "page" => state.pattern_page,
      "per_page" => 25
    }

    with_loading(state, "Loading patterns…", fn ->
      case DashboardClient.patterns(state.client, params) do
        {:ok, data} ->
          max_idx = max(length(data["patterns"] || []) - 1, 0)

          %{
            state
            | patterns: data,
              patterns_cursor: min(state.patterns_cursor, max_idx),
              error: nil
          }

        {:error, reason} ->
          set_error(state, reason)
      end
    end)
  end

  def load_tab(state, :policy) do
    with_loading(state, "Loading policy…", fn ->
      case DashboardClient.policy(state.client) do
        {:ok, data} -> %{state | policy: data, error: nil}
        {:error, reason} -> set_error(state, reason)
      end
    end)
  end

  def load_tab(state, :audit) do
    params = %{"event_type" => state.audit_event_type}

    with_loading(state, "Loading audit trail…", fn ->
      case DashboardClient.audit(state.client, params) do
        {:ok, data} ->
          max_idx = max(length(data["events"] || []) - 1, 0)

          %{
            state
            | audit: data,
              audit_cursor: min(state.audit_cursor, max_idx),
              error: nil,
              last_refresh_ms: now_ms()
          }

        {:error, reason} ->
          set_error(state, reason)
      end
    end)
  end

  def load_tab(state, :settings) do
    with_loading(state, "Loading settings…", fn ->
      case DashboardClient.settings(state.client) do
        {:ok, data} ->
          max_idx = max(length(data["installations"] || []) - 1, 0)

          %{
            state
            | settings: data,
              settings_cursor: min(state.settings_cursor, max_idx),
              error: nil,
              last_refresh_ms: now_ms()
          }

        {:error, reason} ->
          set_error(state, reason)
      end
    end)
  end

  @doc "Refreshes the active tab if `auto_refresh_ms` has elapsed while idle."
  @spec maybe_auto_refresh(map(), integer()) :: {map(), boolean()}
  def maybe_auto_refresh(state, current_ms \\ now_ms()) do
    idle? = is_nil(state.modal) and is_nil(state.input_mode)

    due? =
      is_integer(state.auto_refresh_ms) and state.auto_refresh_ms > 0 and
        current_ms - state.last_refresh_ms >= state.auto_refresh_ms

    if idle? and due? do
      refreshed = state |> load_tab(state.tab) |> Map.put(:last_refresh_ms, current_ms)
      {refreshed, true}
    else
      {state, false}
    end
  end

  # -------------------------------------------------------------------
  # Pure Key Handler (returns {:continue, state} | :quit)
  # -------------------------------------------------------------------

  @doc "Processes a single key event and returns `{:continue, new_state}` or `:quit`."
  @spec handle_key(map(), term()) :: {:continue, map()} | :quit
  def handle_key(_state, :ctrl_c), do: :quit
  def handle_key(_state, :ctrl_q), do: :quit
  def handle_key(_state, :eof), do: :quit

  def handle_key(%{input_mode: :search} = state, key) do
    handle_search_input(state, key)
  end

  def handle_key(%{modal: :help} = state, key) do
    if key in [:escape, {:char, ?q}, {:char, ??}] do
      {:continue, %{state | modal: nil}}
    else
      {:continue, state}
    end
  end

  def handle_key(%{modal: :remediation} = state, key) do
    handle_remediation_key(state, key)
  end

  def handle_key(%{modal: :pattern_detail} = state, key) do
    handle_pattern_detail_key(state, key)
  end

  def handle_key(_state, {:char, ?q}), do: :quit
  def handle_key(state, {:char, ??}), do: {:continue, %{state | modal: :help}}

  def handle_key(state, {:char, ?1}), do: switch_tab(state, :precision)
  def handle_key(state, {:char, ?2}), do: switch_tab(state, :runs)
  def handle_key(state, {:char, ?3}), do: switch_tab(state, :patterns)
  def handle_key(state, {:char, ?4}), do: switch_tab(state, :policy)
  def handle_key(state, {:char, ?5}), do: switch_tab(state, :audit)
  def handle_key(state, {:char, ?6}), do: switch_tab(state, :settings)

  def handle_key(state, :tab) do
    idx = Enum.find_index(@tabs, &(&1 == state.tab)) || 0
    next = Enum.at(@tabs, rem(idx + 1, length(@tabs)))
    switch_tab(state, next)
  end

  def handle_key(state, {:char, ?r}) do
    {:continue, state |> clear_notices() |> load_tab(state.tab) |> put_toast("Refreshed.")}
  end

  def handle_key(state, {:char, ?g}) do
    cond do
      is_nil(state.local_repo) ->
        {:continue, set_error(state, "No git origin remote detected in #{state.cwd}.")}

      state.repo_filter == state.local_repo ->
        state = %{state | repo_filter: "", pattern_page: 1}
        {:continue, state |> load_tab(state.tab) |> put_toast("Showing all repositories.")}

      true ->
        state = %{state | repo_filter: state.local_repo, pattern_page: 1}
        {:continue, state |> load_tab(state.tab) |> put_toast("Scoped to #{state.local_repo}.")}
    end
  end

  def handle_key(%{tab: :runs} = state, key), do: handle_runs_key(state, key)
  def handle_key(%{tab: :patterns} = state, key), do: handle_patterns_key(state, key)
  def handle_key(%{tab: :policy} = state, key), do: handle_policy_key(state, key)
  def handle_key(%{tab: :audit} = state, key), do: handle_audit_key(state, key)
  def handle_key(%{tab: :settings} = state, key), do: handle_settings_key(state, key)
  def handle_key(state, _key), do: {:continue, state}

  # -------------------------------------------------------------------
  # Tab-Specific Handlers
  # -------------------------------------------------------------------

  defp handle_runs_key(state, key) do
    runs = get_in(state, [:runs, "runs"]) || []
    max_idx = max(length(runs) - 1, 0)

    case key do
      k when k in [:down, {:char, ?j}] ->
        {:continue, %{state | runs_cursor: min(state.runs_cursor + 1, max_idx)}}

      k when k in [:up, {:char, ?k}] ->
        {:continue, %{state | runs_cursor: max(state.runs_cursor - 1, 0)}}

      {:char, ?f} ->
        next = cycle(@gate_filters, state.runs_gate_filter)
        {:continue, %{state | runs_gate_filter: next, runs_cursor: 0} |> load_tab(:runs)}

      _ ->
        {:continue, state}
    end
  end

  defp handle_patterns_key(state, key) do
    patterns = get_in(state, [:patterns, "patterns"]) || []
    max_idx = max(length(patterns) - 1, 0)

    case key do
      k when k in [:down, {:char, ?j}] ->
        {:continue, %{state | patterns_cursor: min(state.patterns_cursor + 1, max_idx)}}

      k when k in [:up, {:char, ?k}] ->
        {:continue, %{state | patterns_cursor: max(state.patterns_cursor - 1, 0)}}

      :enter ->
        open_pattern_detail(state, Enum.at(patterns, state.patterns_cursor))

      {:char, ?d} ->
        next = cycle(@decisions, state.pattern_decision)

        {:continue,
         %{state | pattern_decision: next, pattern_page: 1, patterns_cursor: 0}
         |> load_tab(:patterns)}

      {:char, ?/} ->
        {:continue, %{state | input_mode: :search, search_draft: state.pattern_query}}

      {:char, ?n} ->
        total_pages = get_in(state, [:patterns, "total_pages"]) || 1

        if state.pattern_page < total_pages do
          {:continue,
           %{state | pattern_page: state.pattern_page + 1, patterns_cursor: 0}
           |> load_tab(:patterns)}
        else
          {:continue, state}
        end

      {:char, ?N} ->
        if state.pattern_page > 1 do
          {:continue,
           %{state | pattern_page: state.pattern_page - 1, patterns_cursor: 0}
           |> load_tab(:patterns)}
        else
          {:continue, state}
        end

      {:char, ?p} ->
        apply_pattern_override(state, Enum.at(patterns, state.patterns_cursor), "promote")

      {:char, ?s} ->
        apply_pattern_override(state, Enum.at(patterns, state.patterns_cursor), "suppress")

      {:char, ?x} ->
        apply_pattern_override(state, Enum.at(patterns, state.patterns_cursor), "reset")

      {:char, ?o} ->
        open_pattern_source(state, Enum.at(patterns, state.patterns_cursor))

      {:char, ?R} ->
        open_remediation_modal(state, Enum.at(patterns, state.patterns_cursor))

      _ ->
        {:continue, state}
    end
  end

  defp handle_pattern_detail_key(state, key) do
    pattern = get_in(state, [:selected_pattern, "pattern"])

    case key do
      k when k in [:escape, {:char, ?q}] ->
        {:continue, %{state | modal: nil, selected_pattern: nil, detail_scroll: 0}}

      k when k in [:down, {:char, ?j}] ->
        {:continue, %{state | detail_scroll: state.detail_scroll + 1}}

      k when k in [:up, {:char, ?k}] ->
        {:continue, %{state | detail_scroll: max(state.detail_scroll - 1, 0)}}

      {:char, ?p} ->
        apply_pattern_override(state, pattern, "promote")

      {:char, ?s} ->
        apply_pattern_override(state, pattern, "suppress")

      {:char, ?x} ->
        apply_pattern_override(state, pattern, "reset")

      {:char, ?o} ->
        open_pattern_source(state, pattern)

      {:char, ?R} ->
        open_remediation_modal(state, pattern)

      _ ->
        {:continue, state}
    end
  end

  defp handle_policy_key(state, key) do
    case key do
      k when k in [:down, {:char, ?j}] ->
        {:continue, %{state | policy_scroll: state.policy_scroll + 1}}

      k when k in [:up, {:char, ?k}] ->
        {:continue, %{state | policy_scroll: max(state.policy_scroll - 1, 0)}}

      {:char, ?e} ->
        edit_policy_in_editor(state)

      {:char, ?f} ->
        toggle_policy_freeze(state)

      _ ->
        {:continue, state}
    end
  end

  defp handle_audit_key(state, key) do
    events = get_in(state, [:audit, "events"]) || []
    max_idx = max(length(events) - 1, 0)

    case key do
      k when k in [:down, {:char, ?j}] ->
        {:continue, %{state | audit_cursor: min(state.audit_cursor + 1, max_idx)}}

      k when k in [:up, {:char, ?k}] ->
        {:continue, %{state | audit_cursor: max(state.audit_cursor - 1, 0)}}

      {:char, ?f} ->
        next = cycle(@audit_filters, state.audit_event_type)
        {:continue, %{state | audit_event_type: next, audit_cursor: 0} |> load_tab(:audit)}

      _ ->
        {:continue, state}
    end
  end

  defp handle_settings_key(state, key) do
    installs = get_in(state, [:settings, "installations"]) || []
    max_idx = max(length(installs) - 1, 0)

    case key do
      k when k in [:down, {:char, ?j}] ->
        {:continue, %{state | settings_cursor: min(state.settings_cursor + 1, max_idx)}}

      k when k in [:up, {:char, ?k}] ->
        {:continue, %{state | settings_cursor: max(state.settings_cursor - 1, 0)}}

      {:char, ?b} ->
        trigger_backfill(state, Enum.at(installs, state.settings_cursor))

      {:char, ?w} ->
        trigger_bootstrap(state, Enum.at(installs, state.settings_cursor))

      _ ->
        {:continue, state}
    end
  end

  defp trigger_backfill(state, nil),
    do: {:continue, set_error(state, "No GitHub installation selected.")}

  defp trigger_backfill(state, %{"id" => inst_id}) do
    with_loading(state, "Backfilling merged PRs…", fn ->
      case DashboardClient.github_backfill(state.client, inst_id) do
        {:ok, resp} ->
          msg =
            "Backfilled #{resp["prs_scanned"]} merged PRs (#{resp["observations_seeded"]} observations)."

          {:continue, state |> load_tab(:settings) |> put_toast(msg)}

        {:error, reason} ->
          {:continue, set_error(state, reason)}
      end
    end)
  end

  defp trigger_bootstrap(state, nil),
    do: {:continue, set_error(state, "No GitHub installation selected.")}

  defp trigger_bootstrap(state, %{"repositories" => repos}) do
    repo =
      cond do
        is_binary(state.local_repo) and state.local_repo in (repos || []) -> state.local_repo
        is_list(repos) and repos != [] -> List.first(repos)
        true -> nil
      end

    case repo do
      nil ->
        {:continue, set_error(state, "Selected installation has no connected repositories.")}

      target_repo ->
        with_loading(state, "Opening Setup Workflows PR…", fn ->
          case DashboardClient.github_bootstrap(state.client, target_repo) do
            {:ok, resp} ->
              {:continue,
               put_toast(
                 state,
                 "Opened Setup Workflows PR ##{resp["pr_number"]}: #{resp["pr_url"]}"
               )}

            {:error, reason} ->
              {:continue, set_error(state, reason)}
          end
        end)
    end
  end

  defp handle_search_input(state, :escape) do
    {:continue, %{state | input_mode: nil, search_draft: ""}}
  end

  defp handle_search_input(state, :enter) do
    q = String.trim(state.search_draft)

    state =
      %{state | input_mode: nil, pattern_query: q, pattern_page: 1, patterns_cursor: 0}
      |> load_tab(:patterns)

    {:continue, state}
  end

  defp handle_search_input(state, :backspace) do
    draft = state.search_draft
    trimmed = String.slice(draft, 0, max(String.length(draft) - 1, 0))
    {:continue, %{state | search_draft: trimmed}}
  end

  defp handle_search_input(state, {:char, c}) when c >= 32 and c != 127 do
    {:continue, %{state | search_draft: state.search_draft <> <<c::utf8>>}}
  end

  defp handle_search_input(state, _), do: {:continue, state}

  # -------------------------------------------------------------------
  # Phase 2 & 3 Actions
  # -------------------------------------------------------------------

  defp open_pattern_detail(state, nil), do: {:continue, state}

  defp open_pattern_detail(state, %{"id" => id}) do
    with_loading(state, "Loading pattern detail…", fn ->
      case DashboardClient.pattern(state.client, id) do
        {:ok, detail} ->
          {:continue,
           %{
             state
             | modal: :pattern_detail,
               selected_pattern: detail,
               detail_scroll: 0,
               error: nil
           }}

        {:error, reason} ->
          {:continue, set_error(state, reason)}
      end
    end)
  end

  defp apply_pattern_override(state, nil, _decision), do: {:continue, state}

  defp apply_pattern_override(state, %{"id" => id}, decision) do
    with_loading(state, "Updating pattern (#{decision})…", fn ->
      case DashboardClient.override_pattern(state.client, id, decision) do
        {:ok, %{"pattern" => updated}} ->
          selected =
            case state.selected_pattern do
              %{"pattern" => %{"id" => ^id}} = det -> Map.put(det, "pattern", updated)
              other -> other
            end

          state =
            %{state | selected_pattern: selected}
            |> load_tab(:patterns)
            |> put_toast("Pattern set to #{decision}.")

          {:continue, state}

        {:error, reason} ->
          {:continue, set_error(state, reason)}
      end
    end)
  end

  defp open_pattern_source(state, nil), do: {:continue, state}

  defp open_pattern_source(state, pattern) do
    case GitContext.resolve_open_target(pattern, state.cwd, state.local_repo) do
      {:local, abs_path, line} ->
        _ = state.open_file_fn.(abs_path, line)

        {:continue,
         put_toast(
           state,
           "Opened #{Path.basename(abs_path)}#{if line, do: ":#{line}", else: ""}."
         )}

      {:url, url} ->
        _ = state.open_url_fn.(url)
        {:continue, put_toast(state, "Opened #{url} in browser.")}

      :error ->
        {:continue, set_error(state, "Pattern has no file path to open.")}
    end
  end

  defp edit_policy_in_editor(%{policy: nil} = state), do: {:continue, state}

  defp edit_policy_in_editor(%{policy: %{"frozen" => true}} = state) do
    {:continue, set_error(state, "Policy is frozen. Press 'f' to unfreeze first (owner only).")}
  end

  defp edit_policy_in_editor(%{policy: %{"policy" => policy_map}} = state) do
    initial = Json.encode!(policy_map || %{}, pretty: true) <> "\n"

    case state.editor_fn.(initial, ext: ".json") do
      {:ok, edited} ->
        save_edited_policy(state, edited)

      {:fallback, _} ->
        {:continue, set_error(state, "No $EDITOR configured. Set $EDITOR to edit policy.")}

      {:error, reason} ->
        {:continue, set_error(state, to_string(reason))}
    end
  end

  defp save_edited_policy(state, raw_json) do
    case Json.decode(raw_json) do
      {:ok, %{} = decoded} ->
        with_loading(state, "Saving policy…", fn ->
          case DashboardClient.update_policy(state.client, decoded) do
            {:ok, updated} ->
              dropped = updated["dropped_keys"] || []

              msg =
                if dropped == [],
                  do: "Organisation policy saved.",
                  else: "Policy saved. Dropped unknown keys: #{Enum.join(dropped, ", ")}"

              {:continue, %{state | policy: Map.merge(state.policy, updated)} |> put_toast(msg)}

            {:error, reason} ->
              {:continue, set_error(state, reason)}
          end
        end)

      _ ->
        {:continue, set_error(state, "Invalid JSON: policy must be a JSON object.")}
    end
  end

  defp toggle_policy_freeze(%{policy: nil} = state), do: {:continue, state}

  defp toggle_policy_freeze(%{policy: %{"frozen" => frozen?}} = state) do
    next = not (frozen? == true)

    with_loading(state, if(next, do: "Freezing policy…", else: "Unfreezing policy…"), fn ->
      case DashboardClient.freeze_policy(state.client, next) do
        {:ok, updated} ->
          msg = if updated["frozen"], do: "Policy frozen.", else: "Policy unfrozen."
          {:continue, %{state | policy: Map.merge(state.policy, updated)} |> put_toast(msg)}

        {:error, reason} ->
          {:continue, set_error(state, reason)}
      end
    end)
  end

  # -------------------------------------------------------------------
  # Phase 3: Remediation Modal
  # -------------------------------------------------------------------

  defp open_remediation_modal(state, nil), do: {:continue, state}

  defp open_remediation_modal(state, %{"id" => pattern_id}) do
    with_loading(state, "Preparing remediation draft…", fn ->
      case DashboardClient.remediation_draft(state.client, pattern_id) do
        {:ok, draft} ->
          head_branch = ensure_fix_branch(draft, pattern_id)
          draft = Map.put(draft, "head_branch", head_branch)

          rem_state = %{
            pattern_id: pattern_id,
            mode: :pr,
            draft: draft,
            head_branch: head_branch,
            edited_snippet: draft["edited_snippet"] || "",
            diff: draft["diff"] || "",
            pr_title: draft["pr_title"] || "",
            pr_body: draft["pr_body"] || "",
            issue_title: draft["issue_title"] || "",
            issue_body: draft["issue_body"] || "",
            workflow_instructions: ""
          }

          {:continue, %{state | modal: :remediation, remediation: rem_state, error: nil}}

        {:error, reason} ->
          {:continue, set_error(state, reason)}
      end
    end)
  end

  defp handle_remediation_key(state, key) when key in [:escape, {:char, ?q}] do
    {:continue, %{state | modal: nil, remediation: nil}}
  end

  defp handle_remediation_key(%{remediation: rem} = state, :tab) do
    next_mode = cycle([:pr, :issue, :workflow, :local_ai], rem.mode)
    {:continue, %{state | remediation: %{rem | mode: next_mode}, error: nil}}
  end

  defp handle_remediation_key(%{remediation: %{mode: :pr} = rem} = state, {:char, ?a}) do
    win = rem.draft["window"]

    if is_map(win) and rem.draft["ai_available"] do
      params = %{
        "pattern_id" => rem.pattern_id,
        "snippet" => rem.edited_snippet,
        "start_line" => win["start_line"],
        "end_line" => win["end_line"]
      }

      with_loading(state, "Generating AI fix draft…", fn ->
        case DashboardClient.remediation_ai_draft(state.client, params) do
          {:ok, %{"snippet" => snippet} = resp} ->
            diff = simple_diff(rem.draft["edited_snippet"] || "", snippet)
            updated = %{rem | edited_snippet: snippet, diff: diff}

            {:continue,
             %{state | remediation: updated} |> put_toast(resp["summary"] || "AI draft applied.")}

          {:error, reason} ->
            {:continue, set_error(state, reason)}
        end
      end)
    else
      {:continue,
       set_error(
         state,
         "Server AI drafting is unavailable (set YOKE_AI_API_KEY, use AI Fix Workflow, or Fix Now Locally)."
       )}
    end
  end

  defp handle_remediation_key(%{remediation: rem} = state, {:char, ?e}) do
    case rem.mode do
      :pr ->
        ext = Path.extname(rem.draft["file"] || ".txt")

        case state.editor_fn.(rem.edited_snippet, ext: if(ext == "", do: ".txt", else: ext)) do
          {:ok, edited} ->
            diff = simple_diff(rem.draft["edited_snippet"] || "", edited)

            {:continue,
             %{state | remediation: %{rem | edited_snippet: edited, diff: diff}}
             |> put_toast("Snippet updated.")}

          {:fallback, _} ->
            {:continue, set_error(state, "Set $EDITOR to edit the code snippet.")}

          {:error, reason} ->
            {:continue, set_error(state, to_string(reason))}
        end

      :issue ->
        case state.editor_fn.(rem.issue_body, ext: ".md") do
          {:ok, edited} ->
            {:continue,
             %{state | remediation: %{rem | issue_body: edited}}
             |> put_toast("Issue body updated.")}

          {:fallback, _} ->
            {:continue, set_error(state, "Set $EDITOR to edit the issue body.")}

          {:error, reason} ->
            {:continue, set_error(state, to_string(reason))}
        end

      mode when mode in [:workflow, :local_ai] ->
        case state.editor_fn.(rem.workflow_instructions, ext: ".md") do
          {:ok, edited} ->
            {:continue,
             %{state | remediation: %{rem | workflow_instructions: edited}}
             |> put_toast("Instructions updated.")}

          {:fallback, _} ->
            {:continue, set_error(state, "Set $EDITOR to edit instructions.")}

          {:error, reason} ->
            {:continue, set_error(state, to_string(reason))}
        end
    end
  end

  defp handle_remediation_key(%{remediation: rem} = state, :enter) do
    submit_remediation(state, rem)
  end

  defp handle_remediation_key(state, _key), do: {:continue, state}

  defp submit_remediation(state, %{mode: :pr, draft: draft} = rem) do
    win = draft["window"]

    if is_map(win) and is_binary(draft["original_content"]) do
      head_branch = ensure_fix_branch(draft, rem.pattern_id)

      params = %{
        "pattern_id" => rem.pattern_id,
        "original_content" => draft["original_content"],
        "start_line" => win["start_line"],
        "end_line" => win["end_line"],
        "edited_snippet" => rem.edited_snippet,
        "base_branch" => draft["base_branch"],
        "head_branch" => head_branch,
        "title" => rem.pr_title,
        "body" => rem.pr_body,
        "commit_message" => draft["commit_message"]
      }

      with_loading(state, "Creating branch #{head_branch} & opening PR…", fn ->
        case DashboardClient.remediation_pr(state.client, params) do
          {:ok, %{"remediation" => created}} ->
            {:continue,
             %{state | modal: nil, remediation: nil}
             |> put_toast(
               "Opened PR ##{created["pr_number"]} on #{head_branch}: #{created["pr_url"]}"
             )}

          {:error, reason} ->
            {:continue, set_error(state, reason)}
        end
      end)
    else
      {:continue,
       set_error(
         state,
         "Target file could not be loaded; use AI Fix Workflow or Fix Now Locally."
       )}
    end
  end

  defp submit_remediation(state, %{mode: :issue, draft: draft} = rem) do
    params = %{
      "pattern_id" => rem.pattern_id,
      "title" => rem.issue_title,
      "body" => rem.issue_body,
      "labels" => draft["issue_labels"]
    }

    with_loading(state, "Opening GitHub Issue…", fn ->
      case DashboardClient.remediation_issue(state.client, params) do
        {:ok, %{"remediation" => created}} ->
          {:continue,
           %{state | modal: nil, remediation: nil}
           |> put_toast("Opened Issue ##{created["issue_number"]}: #{created["issue_url"]}")}

        {:error, reason} ->
          {:continue, set_error(state, reason)}
      end
    end)
  end

  defp submit_remediation(state, %{mode: :workflow, draft: draft} = rem) do
    head_branch = ensure_fix_branch(draft, rem.pattern_id, "yoke/ai-fix")

    params = %{
      "pattern_id" => rem.pattern_id,
      "workflow_id" => draft["workflow_id"],
      "ref" => draft["base_branch"],
      "head_branch" => head_branch,
      "instructions" => rem.workflow_instructions,
      "title" => rem.pr_title
    }

    with_loading(state, "Dispatching AI Fix Workflow…", fn ->
      case DashboardClient.remediation_workflow(state.client, params) do
        {:ok, _resp} ->
          {:continue,
           %{state | modal: nil, remediation: nil}
           |> put_toast("Dispatched AI Fix Workflow (#{draft["workflow_id"]}) → #{head_branch}.")}

        {:error, reason} ->
          {:continue, set_error(state, reason)}
      end
    end)
  end

  defp submit_remediation(state, %{mode: :local_ai, draft: draft} = rem) do
    target_repo = draft["repository"]

    cond do
      is_nil(state.local_repo) ->
        {:continue,
         set_error(state, "Not inside a git checkout; use AI Fix Workflow or Create PR instead.")}

      is_binary(target_repo) and target_repo != "" and state.local_repo != target_repo ->
        {:continue,
         set_error(
           state,
           "Local repo is #{state.local_repo}, but pattern belongs to #{target_repo}."
         )}

      true ->
        branch = unique_local_branch(ensure_fix_branch(draft, rem.pattern_id), state.cwd)

        with_loading(state, "Creating branch #{branch} & running AI fix…", fn ->
          case Git.create_branch(branch, state.cwd) do
            {:ok, _} ->
              prompt = build_local_fix_prompt(rem, branch)

              case state.local_fix_fn.(branch, prompt, state.cwd) do
                :ok ->
                  {:continue,
                   %{state | modal: nil, remediation: nil, local_branch: branch}
                   |> put_toast("Created branch #{branch} and produced AI fix.")}

                {:ok, msg} when is_binary(msg) ->
                  {:continue,
                   %{state | modal: nil, remediation: nil, local_branch: branch}
                   |> put_toast("Branch #{branch}: #{msg}")}

                {:error, reason} ->
                  {:continue,
                   %{state | local_branch: branch}
                   |> set_error("Branch #{branch} created, but AI fix failed: #{reason}")}
              end

            {:error, reason} ->
              {:continue, set_error(state, "Could not create fix branch #{branch}: #{reason}")}
          end
        end)
    end
  end

  # -------------------------------------------------------------------
  # TTY Loop & Terminal Control
  # -------------------------------------------------------------------

  defp run_tty(state, opts) do
    enter_alternate_screen()
    set_raw_mode()
    reader = Keyword.get(opts, :read_key, &read_key/1)
    state = %{state | render_fn: &render_frame/1}

    try do
      render_frame(state)
      state = load_initial_data(state)
      render_frame(state)
      loop(state, reader)
    after
      TerminalOwner.clear()
      restore_tty_mode()
      exit_alternate_screen()
    end
  end

  defp loop(state, reader) do
    TerminalOwner.set(fn _ -> :ok end, &render_frame/1, state)

    key =
      try do
        reader.(200)
      rescue
        _ -> :eof
      catch
        _, _ -> :eof
      end

    case key do
      :timeout ->
        {next_state, refreshed?} = maybe_auto_refresh(state)
        if refreshed?, do: render_frame(next_state)
        loop(next_state, reader)

      _ ->
        case handle_key(state, key) do
          :quit ->
            :ok

          {:continue, next_state} ->
            render_frame(next_state)
            loop(next_state, reader)
        end
    end
  end

  defp render_frame(state) do
    dims = terminal_dimensions()
    IO.write(:user, Renderer.render(state, dims))
  end

  defp with_loading(state, label, fun) when is_function(fun, 0) do
    loading_state = %{state | loading?: true, loading_label: label}
    safe_render(loading_state)

    case fun.() do
      {:continue, next_state} ->
        {:continue, %{next_state | loading?: false, loading_label: nil}}

      %{} = next_state ->
        %{next_state | loading?: false, loading_label: nil}
    end
  end

  defp safe_render(%{render_fn: render_fn} = state) when is_function(render_fn, 1) do
    render_fn.(state)
  rescue
    _ -> :ok
  end

  defp safe_render(_), do: :ok

  @doc false
  def ensure_fix_branch(draft, pattern_id, prefix \\ "yoke/fix") when is_map(draft) do
    base = draft["base_branch"]
    candidate = draft["head_branch"]

    if is_binary(candidate) and String.trim(candidate) != "" and candidate != base do
      String.trim(candidate)
    else
      short_id =
        pattern_id
        |> to_string()
        |> String.replace(~r/[^a-zA-Z0-9_-]/, "")
        |> String.slice(0, 8)
        |> case do
          "" -> Integer.to_string(System.os_time(:second))
          s -> s
        end

      "#{prefix}-#{short_id}"
    end
  end

  defp unique_local_branch(branch, cwd) do
    if Git.branch_exists?(branch, cwd) do
      "#{branch}-#{System.os_time(:second)}"
    else
      branch
    end
  end

  defp build_local_fix_prompt(rem, branch) do
    draft = rem.draft || %{}
    file = draft["file"]
    title = rem.pr_title || draft["pr_title"] || "Remediate Yoke Cloud pattern"
    extra = String.trim(rem.workflow_instructions || "")

    lines =
      [
        "You are on a new fix branch `#{branch}`.",
        "Fix the following recurring code review finding" <>
          if(is_binary(file) and file != "", do: " in `#{file}`", else: "") <> ": #{title}.",
        if(extra != "", do: "Additional instructions: #{extra}", else: nil),
        "Produce the fix directly in the working tree on branch `#{branch}`."
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(lines, "\n\n")
  end

  defp default_local_ai_fix(branch, prompt, cwd) do
    restore_tty_mode()
    exit_alternate_screen()

    try do
      IO.puts(Formatter.format_info("Branch #{branch} created. Running Yoke AI fix…"))
      session_id = Yoke.CLI.Main.generate_uuid()

      case Yoke.Brain.SessionSupervisor.start_session(session_id: session_id, cwd: cwd) do
        {:ok, pid} ->
          try do
            case Yoke.Brain.Session.send_user_message(pid, prompt) do
              {:ok, %{content: content}} ->
                IO.puts("\n" <> Formatter.format_agent_response(content) <> "\n")
                :ok

              {:error, reason} ->
                {:error, to_string(reason)}
            end
          after
            _ = Yoke.Brain.SessionSupervisor.stop_session(pid)
          end

        {:error, reason} ->
          {:error, inspect(reason)}
      end
    rescue
      e -> {:error, Exception.message(e)}
    catch
      :exit, reason -> {:error, inspect(reason)}
    after
      enter_alternate_screen()
      set_raw_mode()
    end
  end

  defp switch_tab(state, tab) do
    next = %{state | tab: tab, error: nil}
    next = if tab_loaded?(next, tab), do: next, else: load_tab(next, tab)
    {:continue, next}
  end

  defp tab_loaded?(state, tab), do: Map.get(state, tab) != nil
  defp now_ms, do: System.monotonic_time(:millisecond)

  defp clear_notices(state), do: %{state | error: nil, toast: nil}
  defp put_toast(state, msg), do: %{state | toast: msg, error: nil}

  defp set_error(state, :unauthorized),
    do: %{state | error: "Session expired. Run `yoke cloud login`.", toast: nil}

  defp set_error(state, msg), do: %{state | error: to_string(msg), toast: nil}

  defp cycle(list, current) do
    idx = Enum.find_index(list, &(&1 == current)) || 0
    Enum.at(list, rem(idx + 1, length(list)))
  end

  defp simple_diff(before_text, after_text) when before_text == after_text, do: ""

  defp simple_diff(before_text, after_text) do
    old_lines = String.split(before_text, "\n")
    new_lines = String.split(after_text, "\n")

    List.myers_difference(old_lines, new_lines)
    |> Enum.flat_map(fn
      {:eq, lines} -> Enum.map(lines, &(" " <> &1))
      {:del, lines} -> Enum.map(lines, &("-" <> &1))
      {:ins, lines} -> Enum.map(lines, &("+" <> &1))
    end)
    |> Enum.join("\n")
  end

  defp default_edit_text(text, opts) do
    Editor.edit_text(
      text,
      Keyword.merge(opts,
        on_before: fn ->
          restore_tty_mode()
          exit_alternate_screen()
        end,
        on_after: fn ->
          enter_alternate_screen()
          set_raw_mode()
        end
      )
    )
  end

  defp default_open_local_file(abs_path, _line) do
    Editor.edit_file(abs_path,
      on_before: fn ->
        restore_tty_mode()
        exit_alternate_screen()
      end,
      on_after: fn ->
        enter_alternate_screen()
        set_raw_mode()
      end
    )
  end

  defp enter_alternate_screen, do: IO.write(:user, "\e[?1049h\e[H\e[2J")
  defp exit_alternate_screen, do: IO.write(:user, "\e[?1049l")

  defp set_raw_mode do
    case :shell.start_interactive({:noshell, :raw}) do
      :ok -> :ok
      {:error, :already_started} -> :ok
    end
  rescue
    _ -> :error
  end

  defp restore_tty_mode do
    case :shell.start_interactive({:noshell, :cooked}) do
      :ok -> :ok
      {:error, :already_started} -> :ok
    end
  rescue
    _ -> :ok
  end

  defp tty? do
    if (function_exported?(Mix, :env, 0) and Mix.env() == :test) or
         System.get_env("CI") != nil or
         Application.get_env(:yoke, :non_interactive, false) do
      false
    else
      match?({:ok, _}, :io.columns(:user)) or match?({:ok, _}, :io.columns())
    end
  end

  defp terminal_dimensions do
    cols =
      case :io.columns(:user) do
        {:ok, c} when is_integer(c) and c > 20 -> c
        _ -> 120
      end

    rows =
      case :io.rows(:user) do
        {:ok, r} when is_integer(r) and r > 5 -> r
        _ -> 35
      end

    {cols, rows}
  end

  defp read_key(timeout_ms) do
    case LineEditor.read_char_with_timeout(timeout_ms, :user) do
      :eof -> :eof
      nil -> :timeout
      "\e" -> match_key("\e" <> read_escape_tail("", 6))
      other when is_binary(other) -> match_key(other)
    end
  end

  defp read_escape_tail(acc, n) when n > 0 do
    case LineEditor.read_char_with_timeout(25, :user) do
      ch when is_binary(ch) and ch != "" ->
        next = acc <> ch

        if ch in ["A", "B", "C", "D", "H", "F", "~"],
          do: next,
          else: read_escape_tail(next, n - 1)

      _ ->
        acc
    end
  end

  defp read_escape_tail(acc, _), do: acc

  defp match_key("\e[A"), do: :up
  defp match_key("\e[B"), do: :down
  defp match_key("\e[C"), do: :right
  defp match_key("\e[D"), do: :left
  defp match_key("\r"), do: :enter
  defp match_key("\n"), do: :enter
  defp match_key("\t"), do: :tab
  defp match_key("\e"), do: :escape
  defp match_key("\x7f"), do: :backspace
  defp match_key("\x08"), do: :backspace
  defp match_key("\x03"), do: :ctrl_c
  defp match_key("\x11"), do: :ctrl_q
  defp match_key(<<c::utf8, _::binary>>), do: {:char, c}
  defp match_key(_), do: :other
end
