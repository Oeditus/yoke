defmodule Yoke.CLI.Repl do
  @moduledoc """
  Interactive REPL loop and slash-command handler for Yoke.
  Includes resilience against actor crashes, slash command validation, and Marcli rendering.
  """
  alias Yoke.Brain.Session
  alias Yoke.Brain.SessionSupervisor
  alias Yoke.CLI.Editor
  alias Yoke.CLI.Formatter
  alias Yoke.Client.DeepSeekAPI
  alias Yoke.Distribution.NodeManager
  alias Yoke.Git
  alias Yoke.MCP.ServerManager, as: MCPServerManager
  alias Yoke.Plugin.Loader, as: PluginLoader
  alias Yoke.Skill.Manager, as: SkillManager

  alias Yoke.CLI.LineEditor
  alias Yoke.TaskEngine.JobManager

  require Logger

  def start(opts \\ []) do
    LineEditor.disable_flow_control()
    MCPServerManager.await_ragex()
    IO.puts(Formatter.banner())

    Yoke.AutoUpdate.maybe_check_and_prompt(opts)

    Yoke.Practices.ensure_practices_for_workspace(".", opts)

    session_id =
      opts[:conversation] || opts[:resume] || opts[:session_id] ||
        Yoke.CLI.Main.generate_uuid()

    session_opts = [
      interactive: true,
      session_id: session_id,
      provider: opts[:provider]
    ]

    session_opts =
      if opts[:model] do
        Keyword.put(session_opts, :model, opts[:model])
      else
        session_opts
      end

    session_opts =
      if opts[:endpoint] do
        Keyword.put(session_opts, :endpoint, opts[:endpoint])
      else
        session_opts
      end

    {:ok, session_pid} = SessionSupervisor.start_session(session_opts)
    IO.puts(Formatter.format_info(Yoke.Provider.describe(Session.provider_options(session_pid))))

    IO.puts(Formatter.format_info("Brain actor initialized for session '#{session_id}'"))
    IO.puts(Formatter.format_success(Yoke.report_serving_processes()))

    IO.puts(
      Formatter.format_info(
        "Type /help for command menu, /alias for session aliases (e.g. /finish, /pr), !command for direct shell execution, or !! for pure console mode."
      )
    )

    IO.puts(
      Formatter.format_info(
        "Hotkeys: Ctrl+P permissions • Ctrl+G sandbox • Ctrl+B status bar • Ctrl+N /continue • Ctrl+X /compact • Ctrl+J newline • Ctrl+Q interrupt turn\n"
      )
    )

    if not is_nil(opts[:conversation] || opts[:resume]) do
      print_conversation_tail(session_pid, session_id)
    end

    history = LineEditor.load_history()
    loop(session_pid, session_id, history)
  end

  def loop(session_pid, session_id, history \\ [], console_mode? \\ false)

  # "Pure console" mode: entered/exited via the `!!` flip-flop command.
  # While active, Yoke steps completely out of the way -- no Brain/Hands
  # actor calls, no LLM turns, no slash-command dispatch -- and behaves
  # like a bare shell wrapper for quick terminal work, so the user never
  # has to spawn a separate terminal tab just to run a couple of plain
  # commands. Typing `!!` again flips back to the normal harness REPL.
  def loop(session_pid, session_id, history, true) do
    console_loop(session_pid, session_id, history)
  end

  def loop(session_pid, session_id, history, false) do
    # Ensure session actor process is alive before turn
    session_pid = ensure_session_alive(session_pid, session_id)

    # A single get_stats/1 call covers everything the prompt and the idle
    # status bar need (model, hands mode, permission mode, sandbox state,
    # tool/MCP counts, cumulative tokens & cost) -- avoids extra round trips
    # to the session actor per input line.
    stats = Session.get_stats(session_pid)

    prompt_builder = fn ->
      LineEditor.build_prompt(
        session_id,
        stats.model,
        stats.hands_mode,
        ".",
        stats.sandbox_workspace,
        pending_followup?: pending_background_notice?(session_pid)
      )
    end

    provider_label = Yoke.Provider.location(stats.endpoint)
    original_builder = prompt_builder
    prompt_builder = fn -> "[#{provider_label}] " <> original_builder.() end
    prompt_str = prompt_builder.()

    compact_status_bar? =
      Map.get(Yoke.Config.load_config(), "compact_status_bar", false)

    render_context =
      stats
      |> Map.put(:session_pid, session_pid)
      |> Map.put(:last_turn_tokens, latest_turn_delta(session_pid))
      |> Map.put(:git_dirty?, Git.dirty?())
      |> Map.put(:compact_status_bar?, compact_status_bar?)
      |> Map.put(:prompt_builder, prompt_builder)
      |> Map.put(:pending_followup?, pending_background_notice?(session_pid))

    case LineEditor.get_line(prompt_str, history, render_context) do
      :eof ->
        graceful_shutdown()
        print_resume_banner(session_id)

      {:error, reason} ->
        IO.puts(Formatter.format_error("Input error: #{inspect(reason)}"))

      line when is_binary(line) ->
        trimmed = String.trim(line)
        updated_history = if trimmed != "", do: [trimmed | history], else: history

        try do
          case handle_input(trimmed, session_pid, session_id) do
            :continue ->
              loop(session_pid, session_id, updated_history, false)

            :toggle_console ->
              Formatter.safe_puts(
                Formatter.format_success(
                  "Flipped into pure console mode -- plain shell passthrough, no #{Yoke.Config.assistant_name()}/tooling in between. Type !! again to return to Yoke."
                )
              )

              loop(session_pid, session_id, updated_history, true)

            {:switch_session, new_id, new_pid} ->
              loop(new_pid, new_id, updated_history, false)

            :exit ->
              graceful_shutdown()
              print_resume_banner(session_id)
              :ok
          end
        rescue
          exception ->
            handle_repl_error(
              :error,
              exception,
              __STACKTRACE__,
              session_pid,
              session_id,
              updated_history
            )
        catch
          kind, reason ->
            handle_repl_error(
              kind,
              reason,
              __STACKTRACE__,
              session_pid,
              session_id,
              updated_history
            )
        end
    end
  end

  def handle_repl_error(kind, reason, stacktrace, session_pid, session_id, history) do
    formatted_err = Exception.format(kind, reason, stacktrace)

    Formatter.safe_puts(Formatter.format_error("REPL error caught by harness:\n#{formatted_err}"))

    session_pid = ensure_session_alive(session_pid, session_id)

    case Session.record_error(session_pid, formatted_err) do
      :ok ->
        :ok

      _ ->
        case Yoke.Brain.SessionStore.load_session(session_id) do
          {:ok, state} ->
            error_msg = %{
              "role" => "system",
              "content" => "[HARNESS ERROR]\n" <> String.replace_invalid(formatted_err)
            }

            updated_state =
              Map.update(state, :messages, [error_msg], fn msgs -> msgs ++ [error_msg] end)

            Yoke.Brain.SessionStore.save_session(updated_state)

          _ ->
            :ok
        end
    end

    loop(session_pid, session_id, history, false)
  end

  # Stops any externally spawned processes (e.g. the per-project Ragex/dllb
  # instance) before the VM halts. `System.halt/1` (called by the escript
  # runtime once `main/1` returns) skips normal port cleanup, so without
  # this the per-project `dllb-server` OS process is left running as an
  # orphan, and the next launch can't reliably reuse its on-disk cache --
  # forcing a full re-index every time instead of an instant cache hit.
  #
  # Also briefly waits on (then force-kills) any still-running background
  # jobs started via `bash(..., async: true)` -- see
  # `Yoke.TaskEngine.JobManager.await_all/1`. Those jobs' shell commands are
  # direct OS children of this same BEAM VM, so exiting (whether via `/exit`
  # or an EOF on stdin, e.g. the terminal pane closing) without this step
  # would otherwise abandon them as orphaned processes instead of letting
  # them finish or terminating them cleanly.
  defp graceful_shutdown do
    await_running_jobs()
    MCPServerManager.stop_ragex()
  catch
    _, _ -> :ok
  end

  defp await_running_jobs do
    case Yoke.TaskEngine.JobManager.running_jobs() do
      [] ->
        :ok

      jobs ->
        IO.puts(
          Formatter.format_info(
            "Waiting up to 5s for #{length(jobs)} background job(s) to finish before exiting…"
          )
        )

        Yoke.TaskEngine.JobManager.await_all(5_000)
    end
  catch
    _, _ -> :ok
  end

  def handle_input("", session_pid, session_id) do
    if pending_background_notice?(session_pid) do
      handle_input(
        "Continue with the completed background task results.",
        session_pid,
        session_id
      )
    else
      :continue
    end
  end

  def handle_input("/exit", _pid, _id) do
    Task.start(fn -> Yoke.SelfImprove.Consolidator.consolidate() end)
    :exit
  end

  def handle_input("/quit", _pid, _id) do
    Task.start(fn -> Yoke.SelfImprove.Consolidator.consolidate() end)
    :exit
  end

  # Flip-flop into/out of "pure console" mode. Must be matched before the
  # generic `"!" <> cmd` shell shortcut below, since that clause would
  # otherwise swallow "!!" as the shell command "!".
  def handle_input("!!", _session_pid, _session_id), do: :toggle_console

  # Shell execution shortcut: !command
  def handle_input("!" <> cmd, _session_pid, session_id) do
    cmd = String.trim(cmd)
    Yoke.BashTracker.record(cmd, session_id: session_id, source: :repl_shortcut)
    IO.puts(Formatter.format_info("Executing shell command: #{cmd}"))

    case System.cmd("sh", ["-c", cmd], stderr_to_stdout: true) do
      {out, 0} -> IO.puts("\n#{out}\n")
      {out, code} -> IO.puts(Formatter.format_error("Exit status #{code}:\n#{out}"))
    end

    :continue
  end

  def handle_input("/help", _session_pid, _session_id) do
    IO.puts(Yoke.CLI.Help.text())
    :continue
  end

  def handle_input("/help " <> topic, _session_pid, _session_id) do
    IO.puts(Yoke.CLI.Help.text(topic))
    :continue
  end

  def handle_input("/btw " <> question, session_pid, _session_id) do
    Yoke.CLI.Btw.run(session_pid, question)
    :continue
  end

  def handle_input("/btw", session_pid, _session_id) do
    Yoke.CLI.Btw.run(session_pid, nil)
    :continue
  end

  def handle_input("/doctor", _session_pid, _session_id) do
    Yoke.CLI.Doctor.print_report()
    :continue
  end

  def handle_input("/guide", _session_pid, _session_id) do
    IO.puts(Formatter.getting_started_guide())
    :continue
  end

  def handle_input("/docs", _session_pid, _session_id) do
    IO.puts(Formatter.getting_started_guide())
    :continue
  end

  def handle_input("/getting-started", _session_pid, _session_id) do
    IO.puts(Formatter.getting_started_guide())
    :continue
  end

  def handle_input("/clear", _session_pid, _session_id) do
    IO.write("\e[H\e[2J")
    :continue
  end

  def handle_input("/reset", session_pid, _session_id) do
    case Session.reset(session_pid) do
      :ok ->
        IO.write("\e[H\e[2J")

        IO.puts(
          Formatter.format_success(
            "Session reset! Conversation history, context tokens, checkpoints, and screen cleared."
          )
        )

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/compact", session_pid, _session_id) do
    before_tokens = Session.get_token_stats(session_pid).context_tokens
    IO.puts(Formatter.format_info("Compressing conversation context…"))

    case Session.compact_context(session_pid) do
      {:ok, summary} ->
        after_tokens = Session.get_token_stats(session_pid).context_tokens

        change =
          if before_tokens == 0,
            do: 0.0,
            else: (after_tokens - before_tokens) / before_tokens * 100

        percentage = :erlang.float_to_binary(change, decimals: 1)
        percentage = if change >= 0, do: "+" <> percentage, else: percentage

        IO.puts(Formatter.format_success("Context successfully compressed!"))

        IO.puts(
          Formatter.format_info(
            "Estimated current context tokens: #{before_tokens} -> #{after_tokens} (#{percentage}%)."
          )
        )

        md = "### Compressed Context Summary\n" <> summary
        IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/continue", session_pid, _session_id) do
    run_continue(session_pid, [])
  end

  def handle_input("/continue " <> args, session_pid, _session_id) do
    opts = parse_continue_args(args)
    run_continue(session_pid, opts)
  end

  def handle_input("/diff " <> target, _session_pid, _session_id) do
    t = String.trim(target)

    case Git.diff(t) do
      {:ok, diff_out} ->
        IO.puts("\n#{Formatter.bold()}Git Diff (#{t}):#{Formatter.reset()}\n#{diff_out}\n")

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/diff", _session_pid, _session_id) do
    case Git.diff() do
      {:ok, diff_out} ->
        IO.puts("\n#{Formatter.bold()}Workspace Git Diff:#{Formatter.reset()}\n#{diff_out}\n")

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/cr " <> args, session_pid, session_id),
    do: handle_input("/review " <> args, session_pid, session_id)

  def handle_input("/cr", session_pid, session_id) do
    handle_input("/review", session_pid, session_id)
  end

  def handle_input("/git " <> args, _session_pid, _session_id) do
    args = String.trim(args)

    case Git.run(args) do
      {:ok, out} ->
        IO.puts("\n#{Formatter.bold()}$ git #{args}#{Formatter.reset()}\n#{out}\n")

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/git", _session_pid, _session_id) do
    IO.puts(
      Formatter.format_info(
        "Usage: /git <subcommand> [args...]  (e.g. /git status, /git log --oneline -5, /git branch -a)"
      )
    )

    :continue
  end

  def handle_input("/sweep " <> args, _session_pid, _session_id) do
    tokens = String.trim(args)

    if tokens == "" do
      IO.puts(
        Formatter.format_info("Usage: /sweep <token1> [token2...] (e.g. /sweep auth jwt session)")
      )
    else
      result = Yoke.Sweep.run(tokens)
      IO.puts("\n" <> Yoke.Sweep.format_result(result) <> "\n")
    end

    :continue
  end

  def handle_input("/sweep", _session_pid, _session_id) do
    IO.puts(
      Formatter.format_info("Usage: /sweep <token1> [token2...] (e.g. /sweep auth jwt session)")
    )

    :continue
  end

  def handle_input("/scrap clear", _session_pid, _session_id) do
    Yoke.Scrap.clear_scrap()
    IO.puts(Formatter.format_success("Scrap notes cleared!"))
    :continue
  end

  def handle_input("/scrap add " <> note, _session_pid, _session_id) do
    {:ok, path} = Yoke.Scrap.append_note(note)
    IO.puts(Formatter.format_success("Scrap note saved to #{path}!"))
    :continue
  end

  def handle_input("/scrap " <> note, session_pid, session_id) do
    n = String.trim(note)

    if n == "" do
      handle_input("/scrap", session_pid, session_id)
    else
      {:ok, path} = Yoke.Scrap.append_note(n)
      IO.puts(Formatter.format_success("Scrap note saved to #{path}!"))
      :continue
    end
  end

  def handle_input("/scrap", _session_pid, _session_id) do
    {:ok, content, path} = Yoke.Scrap.read_scrap()
    IO.puts("\n" <> Yoke.Scrap.format_scrap(content, path) <> "\n")
    :continue
  end

  def handle_input("/lessons add " <> lesson, _session_pid, _session_id) do
    {:ok, path} = Yoke.Lessons.append_lesson(lesson)
    IO.puts(Formatter.format_success("Lesson saved to #{path}!"))
    :continue
  end

  def handle_input("/lessons " <> lesson, session_pid, session_id) do
    l = String.trim(lesson)

    if l == "" do
      handle_input("/lessons", session_pid, session_id)
    else
      {:ok, path} = Yoke.Lessons.append_lesson(l)
      IO.puts(Formatter.format_success("Lesson saved to #{path}!"))
      :continue
    end
  end

  def handle_input("/lessons", _session_pid, _session_id) do
    {:ok, content, path} = Yoke.Lessons.load_lessons()
    IO.puts("\n" <> Yoke.Lessons.format_lessons(content, path) <> "\n")
    :continue
  end

  def handle_input("/thought " <> input, _session_pid, _session_id) do
    {title, summary} =
      case String.split(input, "|", parts: 2) do
        [t, s] -> {String.trim(t), String.trim(s)}
        [t] -> {String.trim(t), "Raw thought captured via /thought command."}
      end

    {:ok, path, slug} = Yoke.WorkflowIndex.create_thought(title, summary)
    IO.puts(Formatter.format_success("Thought created: `#{slug}` -> #{path}"))

    :continue
  end

  def handle_input("/thought", _session_pid, _session_id) do
    IO.puts(
      Formatter.format_info(
        "Usage: /thought <Title> [| Summary] (e.g. /thought JWT Refresh Token | Implement auto-refresh token flow)"
      )
    )

    :continue
  end

  def handle_input("/backlog", _session_pid, _session_id) do
    items = Yoke.WorkflowIndex.scan_items()

    if Enum.empty?(items) do
      IO.puts(
        Formatter.format_info(
          "No pipeline items found. Create your first thought with `/thought <Title>`."
        )
      )
    else
      {:ok, map_path, _deps_path} = Yoke.WorkflowIndex.generate_indexes()
      content = File.read!(map_path)

      IO.puts(
        "\n#{Formatter.bold()}=== Idea Pipeline Map (#{map_path}) ===#{Formatter.reset()}\n\n" <>
          content
      )
    end

    :continue
  end

  def handle_input("/promote " <> args, _session_pid, _session_id) do
    parts = String.split(args, ~r/\s+/, trim: true)

    case parts do
      [slug | rest] ->
        type = Enum.find(rest, &(&1 in ["code", "initiative"])) || "code"
        priority = Enum.reject(rest, &(&1 in ["code", "initiative"])) |> Enum.join(" ")
        priority = if priority == "", do: "Should Have", else: priority

        case Yoke.WorkflowIndex.promote_item(slug, "backlog",
               type: type,
               priority: priority
             ) do
          {:ok, path} ->
            IO.puts(
              Formatter.format_success("Promoted `#{slug}` to backlog (#{priority}) -> #{path}")
            )

          {:error, err} ->
            IO.puts(Formatter.format_error(err))
        end

      _ ->
        IO.puts(
          Formatter.format_info(
            "Usage: /promote <slug> [code|initiative] [Must Have|Should Have|Nice to Have]"
          )
        )
    end

    :continue
  end

  def handle_input("/promote", _session_pid, _session_id) do
    IO.puts(
      Formatter.format_info(
        "Usage: /promote <slug> [code|initiative] [Must Have|Should Have|Nice to Have]"
      )
    )

    :continue
  end

  def handle_input("/what-next", _session_pid, _session_id) do
    items = Yoke.WorkflowIndex.scan_items()
    backlog = Enum.filter(items, &(&1.stage == "backlog"))
    thoughts = Enum.filter(items, &(&1.stage == "thoughts"))

    msg =
      cond do
        not Enum.empty?(backlog) ->
          must_haves = Enum.filter(backlog, &(Map.get(&1.frontmatter, "priority") == "Must Have"))
          top = if Enum.empty?(must_haves), do: hd(backlog), else: hd(must_haves)

          "Top recommendation to work on next: `#{top.slug}` (#{Map.get(top.frontmatter, "priority", "backlog")})\nFile: #{top.path}"

        not Enum.empty?(thoughts) ->
          top = hd(thoughts)
          "No backlog items found. Ready to refine thought `#{top.slug}`?\nFile: #{top.path}"

        true ->
          "No items in backlog or thoughts. Capture a new idea with `/thought <Title>`!"
      end

    IO.puts("\n" <> Formatter.format_info(msg) <> "\n")
    :continue
  end

  def handle_input("/audit " <> args, session_pid, _session_id) do
    {focus_atom, audit_opts} = parse_audit_args(args)
    run_project_audit(session_pid, focus_atom, audit_opts)
  end

  def handle_input("/audit", session_pid, _session_id) do
    run_project_audit(session_pid, :all, [])
  end

  def handle_input("/audit-thoughts", _session_pid, _session_id) do
    case Yoke.WorkflowIndex.check_items() do
      {:ok, items} ->
        IO.puts(
          Formatter.format_success(
            "Audit passed! All #{length(items)} pipeline items have valid frontmatter & dependencies."
          )
        )

      {:error, errs} ->
        err_text = Enum.map_join(errs, "\n", &"  - #{&1}")
        IO.puts(Formatter.format_error("Audit found integrity issues:\n" <> err_text))
    end

    :continue
  end

  def handle_input("/process-scrap", _session_pid, _session_id) do
    case Yoke.Scrap.read_scrap() do
      {:ok, content, path} ->
        IO.puts(
          Formatter.format_info(
            "Scrap Triage (#{path}):\n" <>
              content <>
              "\n\nUse `/thought <Title> | <Summary>` to turn scrap items into raw thoughts, or `/scrap clear` when done."
          )
        )

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/prune-lessons", _session_pid, _session_id) do
    case Yoke.Lessons.load_lessons() do
      {:ok, content, path} ->
        IO.puts(
          Formatter.format_info(
            "Lessons Triage (#{path}):\n\n" <>
              content <>
              "\n\nSynthesize clusters of lessons into project/reference/ docs or module docstrings."
          )
        )

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/prune-completed", _session_pid, _session_id) do
    items = Yoke.WorkflowIndex.scan_items()
    completed = Enum.filter(items, &(&1.stage == "completed"))

    if Enum.empty?(completed) do
      IO.puts(Formatter.format_info("No completed items in project/workflow/completed/."))
    else
      list = Enum.map_join(completed, "\n", &"  - #{&1.slug} (#{&1.path})")

      checklist = """
      === Prune Completed Checklist ===
      1. Verify test coverage exists for each completed item.
      2. Extract rationale into module docstrings or inline comments.
      3. Move cross-cutting gotchas into project/lessons.md.
      4. Move durable topical knowledge into project/reference/.

      Completed items ready for pruning check:
      #{list}
      """

      IO.puts(Formatter.format_info(checklist))
    end

    :continue
  end

  def handle_input("/spar adversarial " <> topic, session_pid, _session_id) do
    t = String.trim(topic)
    {:ok, sweep_fmt, prompt} = Yoke.Sparring.prepare_sparring(t, mode: :adversarial)

    IO.puts("\n" <> Yoke.Sparring.format_spar_start(t, :adversarial, sweep_fmt) <> "\n")

    case Session.send_user_message(session_pid, prompt) do
      {:ok, response} ->
        IO.puts(Formatter.format_agent_response(response.content))

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/spar socratic " <> topic, session_pid, _session_id) do
    t = String.trim(topic)
    {:ok, sweep_fmt, prompt} = Yoke.Sparring.prepare_sparring(t, mode: :socratic)
    IO.puts("\n" <> Yoke.Sparring.format_spar_start(t, :socratic, sweep_fmt) <> "\n")

    case Session.send_user_message(session_pid, prompt) do
      {:ok, response} ->
        IO.puts(Formatter.format_agent_response(response.content))

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/spar " <> topic, session_pid, session_id) do
    t = String.trim(topic)

    if String.starts_with?(t, "adversarial") or String.starts_with?(t, "socratic") do
      handle_input("/spar " <> t, session_pid, session_id)
    else
      {:ok, sweep_fmt, prompt} = Yoke.Sparring.prepare_sparring(t, mode: :socratic)
      IO.puts("\n" <> Yoke.Sparring.format_spar_start(t, :socratic, sweep_fmt) <> "\n")

      case Session.send_user_message(session_pid, prompt) do
        {:ok, response} ->
          IO.puts(Formatter.format_agent_response(response.content))

        {:error, err} ->
          IO.puts(Formatter.format_error(err))
      end

      :continue
    end
  end

  def handle_input("/spar", _session_pid, _session_id) do
    IO.puts(
      Formatter.format_info(
        "Usage: /spar [socratic|adversarial] <topic | slug> (e.g. /spar JWT Refresh Token)"
      )
    )

    :continue
  end

  def handle_input("/linter " <> args, session_pid, _session_id) do
    args = String.trim(args)

    IO.puts(Formatter.format_info("Running linter tool: #{args}…"))

    case Yoke.Linter.run(args, ".", Session.provider_options(session_pid)) do
      {:ok, out} ->
        IO.puts("\n#{out}\n")

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/linter", _session_pid, _session_id) do
    IO.puts(Yoke.Linter.help_text())
    :continue
  end

  def handle_input("/lint " <> args, session_pid, session_id) do
    handle_input("/linter " <> args, session_pid, session_id)
  end

  def handle_input("/lint", session_pid, session_id) do
    handle_input("/linter", session_pid, session_id)
  end

  def handle_input("/review conversation " <> target, session_pid, session_id) do
    handle_review_conversation(target, session_pid, session_id)
  end

  def handle_input("/review conversation", session_pid, session_id) do
    handle_review_conversation(nil, session_pid, session_id)
  end

  def handle_input("/review_conversation " <> target, session_pid, session_id) do
    handle_review_conversation(target, session_pid, session_id)
  end

  def handle_input("/review_conversation", session_pid, session_id) do
    handle_review_conversation(nil, session_pid, session_id)
  end

  def handle_input("/review-conversation " <> target, session_pid, session_id) do
    handle_review_conversation(target, session_pid, session_id)
  end

  def handle_input("/review-conversation", session_pid, session_id) do
    handle_review_conversation(nil, session_pid, session_id)
  end

  def handle_input("/conversation " <> target, session_pid, session_id) do
    target = String.trim(target)

    if String.starts_with?(target, "review") do
      id = target |> String.replace_prefix("review", "") |> String.trim()
      handle_review_conversation(id, session_pid, session_id)
    else
      handle_review_conversation(target, session_pid, session_id)
    end
  end

  def handle_input("/conversation", session_pid, session_id) do
    handle_review_conversation(nil, session_pid, session_id)
  end

  def handle_input("/prboard help", _session_pid, _session_id) do
    IO.puts(Formatter.review_help())
    :continue
  end

  def handle_input("/review help", _session_pid, _session_id) do
    IO.puts(Formatter.review_help())
    :continue
  end

  def handle_input("/prboard", session_pid, session_id) do
    handle_pr_queue(session_pid, session_id)
  end

  def handle_input("/review queue", session_pid, session_id) do
    handle_pr_queue(session_pid, session_id)
  end

  def handle_input("/review next", session_pid, session_id) do
    handle_review_next(session_pid, session_id)
  end

  def handle_input("/review skip " <> pr_str, _session_pid, _session_id) do
    handle_skip_pr(String.trim(pr_str))
  end

  def handle_input("/review unskip " <> pr_str, _session_pid, _session_id) do
    handle_unskip_pr(String.trim(pr_str))
  end

  def handle_input("/review patterns", _session_pid, _session_id) do
    handle_review_patterns()
  end

  def handle_input("/review " <> args, session_pid, _session_id) do
    cwd = Session.get_info(session_pid).cwd

    with {:ok, target_args, review_opts} <- Yoke.PRReview.parse_review_args(args, cwd),
         {:ok, ctx} <- Yoke.PRReview.Context.resolve(target_args, cwd),
         :continue <- Yoke.PRReview.AIDescription.check_before_review(ctx, session_pid) do
      IO.puts(
        Formatter.format_info(
          "Reviewing committed changes '#{ctx.base}' vs '#{ctx.head}' at #{String.slice(ctx.head_sha, 0, 12)} (working-tree edits excluded)…"
        )
      )

      review_fn = fn ->
        gen_opts =
          [peer_comments: ctx.peer_comments, review_context: ctx] ++
            Keyword.take(review_opts, [:elixir_plugins])

        Session.generate_code_review(session_pid, ctx.base, ctx.head, gen_opts)
      end

      res =
        Yoke.CLI.Spinner.run(
          fn -> Yoke.CLI.Interrupt.run(session_pid, review_fn) end,
          title: "Generating Code Review… (Ctrl+Q to interrupt)"
        )

      case res do
        {:ok, %{content: review_md} = review_res} ->
          Formatter.safe_puts("\n" <> Formatter.format_agent_response(review_md) <> "\n")
          Formatter.flush()

          raw_findings =
            case Map.fetch(review_res, :findings) do
              {:ok, list} when is_list(list) -> list
              _ -> Yoke.PRReview.parse_findings(review_md)
            end

          findings_after_peers =
            Yoke.PRReview.drop_already_reported(raw_findings, ctx.peer_comments)

          dropped_peers = length(raw_findings) - length(findings_after_peers)

          if dropped_peers > 0 do
            IO.puts(
              Formatter.format_info(
                "Filtered #{dropped_peers} finding(s) already reported by peer comments."
              )
            )
          end

          post_endorsements = Keyword.get(review_opts, :post_endorsements, true)

          findings =
            if post_endorsements do
              findings_after_peers
            else
              kept = Yoke.PRReview.actionable_findings(findings_after_peers)
              skipped = length(findings_after_peers) - length(kept)

              if skipped > 0 do
                IO.puts(
                  Formatter.format_info(
                    "Skipped #{skipped} endorsement(s) because review_post_endorsements is disabled."
                  )
                )
              end

              kept
            end

          if findings == [] do
            IO.puts(Formatter.format_info("Review completed: no new findings to triage."))

            body =
              Yoke.PRReview.build_pr_comment_body([], "", [{:cwd, ctx.cwd} | review_opts])

            maybe_post_review_to_github([], body, ctx, review_opts)
          else
            {:ok, accepted_findings, _declined} = Yoke.PRReview.interactive_review(findings)

            if accepted_findings != [] do
              posted_findings =
                if post_endorsements,
                  do: accepted_findings,
                  else: Yoke.PRReview.actionable_findings(accepted_findings)

              fix_prompt = Yoke.PRReview.build_fix_prompt(accepted_findings)

              if posted_findings == [] do
                IO.puts(
                  Formatter.format_info(
                    "No postable findings selected (endorsements posting is disabled); skipping GitHub submission."
                  )
                )
              else
                pr_body =
                  Yoke.PRReview.build_pr_comment_body(
                    accepted_findings,
                    fix_prompt,
                    [{:cwd, ctx.cwd} | review_opts]
                  )

                maybe_post_review_to_github(
                  accepted_findings,
                  pr_body,
                  ctx,
                  review_opts
                )
              end

              accepted_issues = Yoke.PRReview.actionable_findings(accepted_findings)

              if accepted_issues != [] do
                Yoke.PRReview.CLI.handle_review_fixes(session_pid, ctx, fix_prompt)
                Yoke.PRReview.CLI.maybe_record_review_patterns(accepted_issues, ctx)
              else
                IO.puts(
                  Formatter.format_info(
                    "Only endorsements accepted; no fixes to apply or patterns to record."
                  )
                )
              end
            else
              IO.puts(Formatter.format_info("No findings were accepted by user."))
            end
          end

        {:error, err} ->
          IO.puts(Formatter.format_error(err))
          Formatter.flush()
      end
    else
      {:stop, _reason} ->
        Formatter.flush()

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
        Formatter.flush()
    end

    :continue
  end

  def handle_input("/review", session_pid, session_id) do
    handle_input("/review ", session_pid, session_id)
  end

  def handle_input("/resolve " <> args, session_pid, _session_id) do
    Yoke.IssueResolve.run(args, session_pid)
    :continue
  end

  def handle_input("/resolve", _session_pid, _session_id) do
    IO.puts(Formatter.format_error(Yoke.IssueResolve.usage()))
    :continue
  end

  def handle_input("/commit " <> msg, _session_pid, _session_id) do
    msg = String.trim(msg)

    case Git.commit(msg) do
      {:ok, out} ->
        IO.puts(Formatter.format_success("Git commit created:\n#{out}"))

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/import " <> args, _session_pid, _session_id) do
    case String.split(String.trim(args), ~r/\s+/, trim: true) do
      [path] ->
        handle_import_session(path, nil)

      [path, session_id | _] ->
        handle_import_session(path, session_id)

      [] ->
        IO.puts(
          Formatter.format_error("Usage: /import <path/to/session.lmml|.json> [session_id]")
        )
    end

    :continue
  end

  def handle_input("/import", _session_pid, _session_id) do
    IO.puts(Formatter.format_error("Usage: /import <path/to/session.lmml|.json> [session_id]"))
    :continue
  end

  def handle_input("/cb", session_pid, session_id),
    do: handle_copy_clipboard(session_pid, session_id)

  def handle_input("/clipboard image", session_pid, session_id),
    do: handle_paste_clipboard_image(session_pid, session_id)

  def handle_input("/clipboard paste", session_pid, session_id),
    do: handle_paste_clipboard_image(session_pid, session_id)

  def handle_input("/clipboard", session_pid, session_id),
    do: handle_copy_clipboard(session_pid, session_id)

  def handle_input("/paste image", session_pid, session_id),
    do: handle_paste_clipboard_image(session_pid, session_id)

  def handle_input("/paste", session_pid, session_id),
    do: handle_paste_clipboard_image(session_pid, session_id)

  def handle_input("/cost", session_pid, _session_id) do
    stats = Session.get_token_stats(session_pid)
    prompt_tokens = stats[:tracked_prompt_tokens] || stats[:estimated_prompt_tokens] || 0

    retry_line =
      case Map.get(stats, :retry_budget) do
        %{summary: summary} ->
          "\n- **Provider Retry Budget**: `#{summary}`"

        _ ->
          ""
      end

    md = """
    ### Session Token & Cost Statistics
    - **Estimated Context Tokens**: `#{prompt_tokens}`
    - **Completion Tokens**: `#{stats.tracked_completion_tokens}`
    - **Total Session Tokens**: `#{stats.total_tokens}`
    - **Estimated Cost (USD)**: `$#{:erlang.float_to_binary(stats.estimated_cost_usd, [{:decimals, 6}])}`#{retry_line}
    """

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/stats", session_pid, _session_id) do
    stats = Session.get_stats(session_pid)

    md = """
    ### Session Analytics & Statistics Dashboard
    - **Session ID**: `#{stats.session_id}`
    - **Model**: `#{stats.model}`
    - **Permission Safety**: `#{stats.permission_mode}`
    - **Sandbox Bounds**: `#{if stats.sandbox_workspace, do: "enabled", else: "disabled"}`
    - **Messages Count**: `#{stats.message_count}`
    - **Snapshots**: `#{stats.snapshot_count}`
    - **Execution Mode**: `#{stats.hands_mode}`
    - **Total Prompt Tokens**: `#{stats.tracked_prompt_tokens}`
    - **Total Completion Tokens**: `#{stats.tracked_completion_tokens}`
    - **Total Tokens**: `#{stats.total_tokens}`
    - **Estimated Cost (USD)**: `$#{:erlang.float_to_binary(stats.estimated_cost_usd, [{:decimals, 6}])}`
    - **Registered Tools**: `#{stats.tools_count}`
    - **Connected MCP Servers**: `#{stats.mcp_servers_count}`
    - **Max Tool Iteration Depth**: `#{stats.max_tool_depth}`
    - **Tracked Bash Calls**: `#{Map.get(stats, :bash_calls_count, 0)}` (#{Map.get(stats, :ineffective_bash_calls_count, 0)} ineffective / #{Map.get(stats, :ineffective_bash_percentage, 0.0)}% with tool analogs)
    """

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/tokens", session_pid, _session_id) do
    turns = Session.get_turn_tokens(session_pid)
    stats = Session.get_token_stats(session_pid)

    rows =
      if Enum.empty?(turns) do
        "| Turn #1 | 0 | 0 | 0 |"
      else
        Enum.map_join(turns, "\n", fn t ->
          "| Turn ##{t.turn} | #{t.prompt_tokens} | #{t.completion_tokens} | #{t.total_tokens} |"
        end)
      end

    md = """
    ### Per-Turn Token Breakdown
    | Turn | Prompt Tokens | Completion Tokens | Total Tokens |
    |---|---|---|---|
    #{rows}

    **Session Cumulative Total**: `#{stats.total_tokens}` tokens (`$#{:erlang.float_to_binary(stats.estimated_cost_usd, [{:decimals, 6}])}`)
    """

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  @export_formats ~w(markdown md json lmml lmmlz)

  def handle_input("/sandbox " <> mode, session_pid, _session_id) do
    case String.trim(mode) do
      m when m in ["on", "true", "enable"] ->
        set_sandbox(session_pid, true)

      m when m in ["off", "false", "disable"] ->
        set_sandbox(session_pid, false)

      other ->
        IO.puts(
          Formatter.format_error(
            "Unknown /sandbox argument '#{other}'. Usage: /sandbox [on | off]"
          )
        )

        :continue
    end
  end

  def handle_input("/sandbox", session_pid, _session_id) do
    enabled = Session.get_info(session_pid).sandbox_workspace

    IO.puts(
      Formatter.format_info(
        "Workspace sandbox bounds are currently #{if enabled, do: "ENABLED", else: "DISABLED"}. " <>
          "Usage: /sandbox [on | off]"
      )
    )

    :continue
  end

  def handle_input("/export " <> format, session_pid, _session_id) do
    case String.trim(format) do
      "json" ->
        do_export(session_pid, :json)

      "lmml" ->
        do_export(session_pid, :lmml)

      "lmmlz" ->
        do_export(session_pid, :lmmlz)

      f when f in ["markdown", "md"] ->
        do_export(session_pid, :markdown)

      other ->
        IO.puts(
          Formatter.format_error(
            "Unknown export format '#{other}'. Use one of: #{Enum.join(@export_formats, ", ")}."
          )
        )

        :continue
    end
  end

  def handle_input("/export", session_pid, session_id) do
    handle_input("/export lmml", session_pid, session_id)
  end

  def handle_input("/permissions " <> mode, session_pid, _session_id) do
    case String.trim(mode) do
      m when m in ["auto", "yolo", "auto_approve"] ->
        set_permission(session_pid, :auto_approve)

      m when m in ["ask", "confirm", "ask_confirm"] ->
        set_permission(session_pid, :ask_confirm)

      other ->
        IO.puts(
          Formatter.format_error(
            "Unknown /permissions argument '#{other}'. Usage: /permissions [auto | ask]"
          )
        )

        :continue
    end
  end

  def handle_input("/permissions", session_pid, _session_id) do
    current = Session.get_info(session_pid).permission_mode

    IO.puts(
      Formatter.format_info(
        "Permission safety mode is currently '#{current}'. Usage: /permissions [auto | ask]"
      )
    )

    :continue
  end

  # ---------------------------------------------------------------------
  # /skills -- unified skill command surface
  #
  #   /skills                     list discovered skills
  #   /skills <name> [args]       execute a skill (args substituted into body)
  #   /skills show <name>         print the raw SKILL.md body
  #   /skills path <name>         print the resolved SKILL.md path
  #   /skills edit <name>         open the SKILL.md in $EDITOR
  #   /skills new <name>          scaffold a new skill in .yoke/skills
  #   /skills --global <name>     force the global (~/.yoke/skills) source
  #
  # `/skill <name>` is retained as a back-compat alias.
  # ---------------------------------------------------------------------

  def handle_input("/skills", _session_pid, _session_id) do
    print_skills_list(SkillManager.discover_skills())
    :continue
  end

  def handle_input("/skills show " <> name, _session_pid, _session_id) do
    with_skill(name, fn skill ->
      md = "### `#{skill.name}` (#{skill.scope})\n\n#{skill.content}"
      IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    end)

    :continue
  end

  def handle_input("/skills path " <> name, _session_pid, _session_id) do
    with_skill(name, fn skill ->
      IO.puts(Formatter.format_info("#{skill.name} → #{skill.path}"))
    end)

    :continue
  end

  def handle_input("/skills edit " <> name, _session_pid, _session_id) do
    with_skill(name, fn skill ->
      Editor.edit_file(skill.path)
    end)

    :continue
  end

  def handle_input("/skills new " <> name, _session_pid, _session_id) do
    name = String.trim(name)
    root = Path.join(File.cwd!(), ".yoke/skills")

    case SkillManager.scaffold(name, root) do
      {:ok, path} ->
        SkillManager.invalidate_cache()
        IO.puts(Formatter.format_success("Scaffolded skill '#{name}' at #{path}"))

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/skills --global " <> name, session_pid, session_id) do
    execute_skill(String.trim(name), "",
      global: true,
      session_pid: session_pid,
      session_id: session_id
    )

    :continue
  end

  def handle_input("/skills " <> rest, session_pid, session_id) do
    {name, args} = split_skill_invocation(rest)

    if name in ["show", "path", "edit", "new"] do
      IO.puts(Formatter.format_error("Usage: /skills #{name} <skill-name>"))
    else
      execute_skill(name, args, session_pid: session_pid, session_id: session_id)
    end

    :continue
  end

  # Back-compat alias for the singular form.
  def handle_input("/skill " <> rest, session_pid, session_id) do
    {name, args} = split_skill_invocation(rest)
    execute_skill(name, args, session_pid: session_pid, session_id: session_id)
    :continue
  end

  def handle_input("/subagent " <> prompt, session_pid, _session_id) do
    prompt = String.trim(prompt)
    IO.puts(Formatter.format_info("Spawning background subagent for task: \"#{prompt}\"…"))

    case Session.spawn_subagent(session_pid, prompt) do
      {:ok, result} ->
        md = "### Subagent Completed Result\n" <> result
        IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")

      {:error, err} ->
        IO.puts(Formatter.format_error("Subagent failed: #{err}"))
    end

    :continue
  end

  def handle_input("/plugins", _session_pid, _session_id) do
    tools = PluginLoader.list_tools()

    tools_rows =
      Enum.map_join(tools, "\n", fn t -> "- **`#{t.name}`**: #{t.description}" end)

    md = "### Registered Tools (#{length(tools)})\n\n#{tools_rows}"
    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/plugins reload", _session_pid, _session_id) do
    case PluginLoader.reload_all() do
      {:ok, tools_list} ->
        IO.puts(
          Formatter.format_success(
            "Hot-reloaded plugins and updated active Brain actors! Total tools: #{length(tools_list)}"
          )
        )

      {:error, err} ->
        IO.puts(Formatter.format_error("Plugin reload failed: #{err}"))
    end

    :continue
  end

  def handle_input("/integration", _session_pid, _session_id) do
    Yoke.CLI.Integrations.handle("")
    :continue
  end

  def handle_input("/integration " <> args, _session_pid, _session_id) do
    Yoke.CLI.Integrations.handle(args)
    :continue
  end

  def handle_input("/integrations", _session_pid, _session_id) do
    Yoke.CLI.Integrations.handle("")
    :continue
  end

  def handle_input("/integrations " <> args, _session_pid, _session_id) do
    Yoke.CLI.Integrations.handle(args)
    :continue
  end

  # Handle all variations of /mcp list, /mcp ls, /mcp
  def handle_input("/mcp list", session_pid, session_id),
    do: handle_mcp_list(session_pid, session_id)

  def handle_input("/mcp ls", session_pid, session_id),
    do: handle_mcp_list(session_pid, session_id)

  def handle_input("/mcp", session_pid, session_id), do: handle_mcp_list(session_pid, session_id)

  def handle_input("/mcp load", _session_pid, _session_id) do
    IO.puts(Formatter.format_info("Loading MCP servers configured in config.json…"))

    case MCPServerManager.load_from_config() do
      {:ok, results} ->
        IO.puts(Formatter.format_success("MCP servers loaded: #{inspect(results)}"))

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/mcp add " <> args, _session_pid, _session_id) do
    parts = String.split(args, " ", trim: true)

    case parts do
      [name, cmd | cmd_args] ->
        IO.puts(Formatter.format_info("Connecting to MCP server '#{name}' via '#{cmd}'…"))

        case MCPServerManager.add_server(name, cmd, cmd_args) do
          {:ok, tools} ->
            IO.puts(
              Formatter.format_success(
                "Connected MCP server '#{name}'! Registered #{length(tools)} tools."
              )
            )

          {:error, err} ->
            IO.puts(Formatter.format_error(err))
        end

      _ ->
        IO.puts(Formatter.format_error("Usage: /mcp add <name> <command> [args...]"))
    end

    :continue
  end

  def handle_input("/ragex", _session_pid, _session_id) do
    target_dir = File.cwd!()

    IO.puts(
      Formatter.format_info("Mounting Ragex MCP server targeting workspace '#{target_dir}'…")
    )

    case MCPServerManager.start_ragex(target_dir: target_dir) do
      {:ok, dir, tools} ->
        IO.puts(
          Formatter.format_success(
            "Mounted Ragex MCP server targeting '#{dir}'! Registered #{length(tools)} code analysis & refactoring tools."
          )
        )

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/provider", session_pid, _session_id) do
    IO.puts(Formatter.format_info(Yoke.Provider.describe(Session.provider_options(session_pid))))
    IO.puts("Switch with /provider local | local-qwen | deepseek (generation, not /mode Hands).")
    :continue
  end

  def handle_input("/provider " <> name, session_pid, _session_id) do
    name = String.trim(name)

    case Session.set_provider(session_pid, name) do
      {:ok, description} ->
        IO.puts(Formatter.format_success(description))

        if name == "deepseek" do
          IO.puts(
            Formatter.format_warning(
              "REMOTE selected: subsequent requests send this conversation history to DeepSeek. Use /reset for a fresh conversation."
            )
          )
        end

      {:error, reason} ->
        IO.puts(Formatter.format_error(reason))
    end

    :continue
  end

  def handle_input("/models", session_pid, session_id) do
    handle_input("/model", session_pid, session_id)
  end

  def handle_input("/model", session_pid, _session_id) do
    {:ok, current_model} = Session.get_model(session_pid)
    {:ok, endpoint} = Session.get_endpoint(session_pid)

    IO.puts(Formatter.format_info("Fetching available models from API endpoint (#{endpoint})…"))

    case DeepSeekAPI.list_models(Session.provider_options(session_pid)) do
      {:ok, models} ->
        IO.puts(
          Formatter.format_success(
            "Available models from #{Yoke.Provider.location(endpoint)} provider:"
          )
        )

        Enum.each(models, fn m ->
          if m == current_model do
            IO.puts("  #{Formatter.green()}● #{m} (active)#{Formatter.reset()}")
          else
            IO.puts("  #{Formatter.cyan()}• #{m}#{Formatter.reset()}")
          end
        end)

        IO.puts(Formatter.format_info("\nUse '/model <model_id>' to switch active model."))

      {:error, err} ->
        IO.puts(Formatter.format_error("Failed to fetch models from API: #{err}"))
        IO.puts(Formatter.format_info("Current active model: '#{current_model}'"))
    end

    :continue
  end

  def handle_input("/model " <> target, session_pid, session_id) do
    clean_target = String.trim(target)

    if clean_target in ["", "list", "ls"] do
      handle_input("/model", session_pid, session_id)
    else
      target_model =
        case clean_target do
          "flash" -> "deepseek-flash"
          "pro" -> "deepseek-v4-pro"
          "v4-pro" -> "deepseek-v4-pro"
          "reasoner" -> "deepseek-reasoner"
          "r1" -> "deepseek-reasoner"
          "chat" -> "deepseek-flash"
          "v3" -> "deepseek-flash"
          "deepseek-chat" -> "deepseek-flash"
          "coder" -> "deepseek-coder"
          "v2.5" -> "deepseek-coder"
          "vision" -> "deepseek-v4-flash-vision-exp"
          "v4" -> "deepseek-v4-flash-vision-exp"
          other -> other
        end

      # An unrecognised id used to be stored verbatim, so `/model deepseek-flsh`
      # printed "Switched model to 'deepseek-flsh'" and only failed at the next
      # HTTP 400. Validate against the provider's own list first.
      case validate_model_id(session_pid, target_model) do
        :ok ->
          switch_model(session_pid, target_model)

        {:error, message} ->
          IO.puts(Formatter.format_error(message))
          :continue
      end
    end
  end

  def handle_input("/edit", session_pid, _session_id) do
    case Editor.edit_text("") do
      {:ok, text} when byte_size(text) > 0 ->
        IO.puts(Formatter.format_info("Sending prompt written via $EDITOR…"))
        Session.send_user_message(session_pid, text)

      {:ok, _} ->
        IO.puts(Formatter.format_info("Prompt edit cancelled (empty text)."))

      {:fallback, _} ->
        IO.puts(
          Formatter.format_error(
            "No $EDITOR or $VISUAL environment variable is set. Please export $EDITOR (e.g. export EDITOR=vim) to compose prompts in editor."
          )
        )

      {:error, err} ->
        IO.puts(Formatter.format_error("Editor error: #{err}"))
    end

    :continue
  end

  def handle_input("/edit " <> target, session_pid, _session_id) do
    path = String.trim(target)

    if File.exists?(path) do
      Editor.edit_file(path)
    else
      case Editor.edit_text(target) do
        {:ok, text} when byte_size(text) > 0 ->
          IO.puts(Formatter.format_info("Sending prompt written via $EDITOR…"))
          Session.send_user_message(session_pid, text)

        _ ->
          :ok
      end
    end

    :continue
  end

  def handle_input("/endpoint " <> target, session_pid, _session_id) do
    target_endpoint =
      case String.trim(target) do
        "default" -> "https://api.deepseek.com/chat/completions"
        "deepseek" -> "https://api.deepseek.com/chat/completions"
        "openrouter" -> "https://openrouter.ai/api/v1/chat/completions"
        "opencode" -> "https://opencode.ai/zen/go/v1/chat/completions"
        "ollama" -> "http://localhost:11434/v1/chat/completions"
        "lmstudio" -> "http://localhost:1234/v1/chat/completions"
        "vllm" -> "http://localhost:8000/v1/chat/completions"
        other -> other
      end

    {:ok, current} = Session.set_endpoint(session_pid, target_endpoint)
    {:ok, model} = Session.get_model(session_pid)
    Yoke.CLI.Main.configure_ragex_ai(model, current)
    IO.puts(Formatter.format_success("Switched endpoint to '#{current}'"))

    # Credentials are resolved when the endpoint changes, so tell the user
    # right away when the new endpoint has none. Discovering it on the next
    # turn costs a round trip and produces a 401 instead of a hint.
    session_opts = Session.provider_options(session_pid)

    case DeepSeekAPI.credential_state(session_opts) do
      {:configured, source} ->
        IO.puts(Formatter.format_info("Session credential: configured (#{source})."))

      :missing ->
        IO.puts(
          Formatter.format_warning(
            "Session credential: missing for this endpoint. Export OPENAI_API_KEY " <>
              "(or YOKE_API_KEY) and run /endpoint again, or start a new session."
          )
        )
    end

    :continue
  end

  def handle_input("/endpoint", _session_pid, _session_id) do
    IO.puts(
      Formatter.format_error(
        "Usage: /endpoint <url|default|deepseek|openrouter|opencode|ollama|lmstudio|vllm>"
      )
    )

    :continue
  end

  def handle_input("/config style " <> style, _session_pid, _session_id) do
    s = String.trim(style)
    persist_local("prompt_style", s, "Prompt style set to '#{s}'")
    :continue
  end

  def handle_input("/config style", _session_pid, _session_id) do
    IO.puts(Formatter.format_error("Usage: /config style <starship|extended|compact|minimal>"))

    :continue
  end

  def handle_input("/config prompt " <> format_str, _session_pid, _session_id) do
    fmt = String.trim(format_str)

    case Yoke.Config.put_local("prompt_format", fmt, ".") do
      {:ok, _} ->
        persist_local("prompt_style", "custom", "Custom prompt format set to '#{fmt}'")

      {:error, reason} ->
        IO.puts(Formatter.format_error(reason))
    end

    :continue
  end

  def handle_input("/config prompt", _session_pid, _session_id) do
    IO.puts(
      Formatter.format_error(
        "Usage: /config prompt <template> (placeholders: {session}, {model}, {mode}, {tasks})"
      )
    )

    :continue
  end

  def handle_input("/config toggle " <> key, session_pid, _session_id) do
    k = String.trim(key)
    defaults = Yoke.Config.defaults()

    toggleable_keys =
      defaults
      |> Enum.filter(fn {_k, v} -> is_boolean(v) end)
      |> Enum.map(fn {name, _} -> name end)
      |> Enum.sort()

    case Map.fetch(defaults, k) do
      {:ok, default_val} when is_boolean(default_val) ->
        cfg = Yoke.Config.load_config()
        current = if is_boolean(Map.get(cfg, k)), do: Map.get(cfg, k), else: default_val
        new_val = not current

        if k == "grepex_enabled" do
          case Yoke.Config.put_global(k, new_val) do
            {:ok, _} ->
              IO.puts(
                Formatter.format_success("Global Grepex discovery: #{new_val} (next session)")
              )

            {:error, reason} ->
              IO.puts(Formatter.format_error(reason))
          end
        else
          persist_local(k, new_val, "Toggled config setting '#{k}' to #{new_val}")
        end

        if k == "explicit_questions_enabled" and is_pid(session_pid) do
          Yoke.Brain.Session.set_explicit_questions(session_pid, new_val)
        end

      {:ok, _non_boolean} ->
        IO.puts(
          Formatter.format_error(
            "Config setting '#{k}' is not a boolean toggle. Valid toggleable keys: #{Enum.join(toggleable_keys, ", ")}"
          )
        )

      :error ->
        IO.puts(
          Formatter.format_error(
            "Unknown config setting '#{k}'. Valid toggleable keys: #{Enum.join(toggleable_keys, ", ")}"
          )
        )
    end

    :continue
  end

  def handle_input("/explorer", _session_pid, _session_id) do
    Yoke.CLI.ConfigExplorer.run()
    :continue
  end

  def handle_input("/config explorer", _session_pid, _session_id) do
    Yoke.CLI.ConfigExplorer.run()
    :continue
  end

  def handle_input("/config assistant_name " <> name, _session_pid, _session_id) do
    n = String.trim(name)
    persist_local("assistant_name", n, "Assistant name set to '#{n}'")
    Application.put_env(:yoke, :assistant_name, n)
    :continue
  end

  def handle_input("/config assistant_name", _session_pid, _session_id) do
    IO.puts(Formatter.format_error("Usage: /config assistant_name <name>"))
    :continue
  end

  def handle_input("/config assistant " <> name, session_pid, session_id) do
    handle_input("/config assistant_name " <> name, session_pid, session_id)
  end

  def handle_input("/config assistant", session_pid, session_id) do
    handle_input("/config assistant_name", session_pid, session_id)
  end

  def handle_input("/config review_poster_name default", _session_pid, _session_id) do
    persist_local("review_poster_name", nil, "Review poster name reset to assistant_name")
    :continue
  end

  def handle_input("/config review_poster_name " <> name, _session_pid, _session_id) do
    n = String.trim(name)
    persist_local("review_poster_name", n, "Review poster name set to '#{n}'")
    :continue
  end

  def handle_input("/config review_poster_name", _session_pid, _session_id) do
    IO.puts(Formatter.format_error("Usage: /config review_poster_name <name|default>"))
    :continue
  end

  def handle_input("/config review_poster_icon default", _session_pid, _session_id) do
    persist_local("review_poster_icon", "\u{1FAA2}", "Review poster icon reset to '\u{1FAA2}'")
    :continue
  end

  def handle_input("/config review_poster_icon none", _session_pid, _session_id) do
    persist_local("review_poster_icon", "", "Review poster icon disabled")
    :continue
  end

  def handle_input("/config review_poster_icon " <> icon, _session_pid, _session_id) do
    i = String.trim(icon)
    persist_local("review_poster_icon", i, "Review poster icon set to '#{i}'")
    :continue
  end

  def handle_input("/config review_poster_icon", _session_pid, _session_id) do
    IO.puts(Formatter.format_error("Usage: /config review_poster_icon <icon|none|default>"))
    :continue
  end

  def handle_input("/config default_branch auto", _session_pid, _session_id) do
    persist_local("default_branch", nil, nil)
    Application.delete_env(:yoke, :default_branch)
    auto_resolved = Git.default_base_branch()

    IO.puts(
      Formatter.format_success(
        "Reset default branch to auto-detection (currently '#{auto_resolved}': main then master)"
      )
    )

    :continue
  end

  def handle_input("/config default_branch default", session_pid, session_id) do
    handle_input("/config default_branch auto", session_pid, session_id)
  end

  def handle_input("/config default_branch " <> branch, _session_pid, _session_id) do
    b = String.trim(branch)

    if b == "" do
      IO.puts(
        Formatter.format_error(
          "Usage: /config default_branch <branch> (e.g. main, master, develop) or /config default_branch auto"
        )
      )
    else
      persist_local("default_branch", b, "Configured default base branch to '#{b}'")
      Yoke.Config.set_default_branch(b)
    end

    :continue
  end

  def handle_input("/config default_branch", _session_pid, _session_id) do
    cfg = Yoke.Config.load_config()
    configured = Map.get(cfg, "default_branch")
    resolved = Git.default_base_branch()

    case configured do
      nil ->
        IO.puts(
          Formatter.format_info(
            "Default branch (auto-detected): '#{resolved}' (probes 'main' first, then 'master')\nTo override, run `/config default_branch <branch>` or `/config default_branch auto`"
          )
        )

      b ->
        IO.puts(
          Formatter.format_info(
            "Default branch (configured): '#{b}' (active: '#{resolved}')\nTo reset to auto-detection, run `/config default_branch auto`"
          )
        )
    end

    :continue
  end

  def handle_input("/config branch " <> branch, session_pid, session_id) do
    handle_input("/config default_branch " <> branch, session_pid, session_id)
  end

  def handle_input("/config branch", session_pid, session_id) do
    handle_input("/config default_branch", session_pid, session_id)
  end

  def handle_input("/config languages auto", _session_pid, _session_id) do
    persist_local("languages", nil, nil)
    detected = Yoke.Practices.detect_languages()

    IO.puts(
      Formatter.format_success("Reset project languages to auto-detection: #{inspect(detected)}")
    )

    :continue
  end

  def handle_input("/config languages " <> langs_str, _session_pid, _session_id) do
    langs =
      langs_str
      |> String.split(~r/[,;\s]+/, trim: true)
      |> Enum.map(&Yoke.Practices.sanitize_language/1)
      |> Enum.reject(&(&1 == ""))

    if langs == [] do
      IO.puts(
        Formatter.format_error(
          "Usage: /config languages <lang1,lang2...> or /config languages auto"
        )
      )
    else
      persist_local("languages", langs, "Configured project languages: #{inspect(langs)}")
    end

    :continue
  end

  def handle_input("/config languages", _session_pid, _session_id) do
    cfg = Yoke.Config.load_config()

    case Map.get(cfg, "languages") do
      nil ->
        detected = Yoke.Practices.detect_languages()

        IO.puts(
          Formatter.format_info(
            "Languages (auto-detected): #{inspect(detected)}\nTo override, run `/config languages <lang1,lang2...>` or `/config languages auto`"
          )
        )

      langs ->
        IO.puts(
          Formatter.format_info(
            "Languages (configured): #{inspect(langs)}\nTo reset to auto-detection, run `/config languages auto`"
          )
        )
    end

    :continue
  end

  def handle_input("/config paste_inline_max_lines " <> val, _session_pid, _session_id) do
    configure_non_neg_int("paste_inline_max_lines", val, "paste inline max lines")
  end

  def handle_input("/config paste_inline_max_chars " <> val, _session_pid, _session_id) do
    configure_non_neg_int("paste_inline_max_chars", val, "paste inline max chars")
  end

  def handle_input("/config toggle", _session_pid, _session_id) do
    IO.puts(
      Formatter.format_error(
        "Usage: /config toggle <setting_key> (e.g. enable_autosuggestions, enable_syntax_highlighting)"
      )
    )

    :continue
  end

  def handle_input("/config", _session_pid, _session_id) do
    cfg = Yoke.Config.load_config()

    rows =
      cfg
      |> Enum.sort()
      |> Enum.map_join("\n", fn {k, v} -> "- **`#{k}`**: `#{inspect(v)}`" end)

    md = """
    ### Yoke CLI Configuration & UI Preferences
    #{rows}

    **Usage:**
    - `/config assistant_name <name>` — Set assistant name (default: "Robby Ott")
    - `/config default_branch <branch>` — Set default branch for comparisons and code reviews (default: auto "main" then "master")
    - `/config languages <lang1,lang2...>` — Explicitly specify languages used in project (or `auto` to auto-detect)
    - `/config style <starship|extended|compact|minimal>` — Switch prompt visual layout style
    - `/config prompt <template>` — Set custom prompt template (placeholders: `{session}`, `{model}`, `{mode}`, `{tasks}`)
    - `/config paste_inline_max_lines <n>` — Max lines pasted inline before collapsing into a `📋 [N lines]` chip (default: `3`, so 4+ lines collapse)
    - `/config paste_inline_max_chars <n>` — Max chars pasted inline before collapsing into a `📋 [N chars]` chip (default: `1000`)
    - `/config toggle <setting_key>` — Toggle feature on/off (e.g. `enable_autosuggestions`, `enable_syntax_highlighting`, `enable_context_gauge`, `compact_status_bar`)

    **Status Bar:** The ruler line above the prompt shows, in priority order:
    1. An active parallel task badge whenever the OTP TaskEngine is running
       background tool calls.
    2. Otherwise, an ambient segment (permission mode, sandbox bounds,
       connected MCP server count, registered tool count, and a `●` dot when
       the workspace has uncommitted git changes) plus a toggleable segment:
       either the token/cost gauge with per-turn `(+N)` delta and `/compact`
       warnings as usage climbs, or a compact `id + message count` line.
    3. A plain divider when disabled entirely via `/config toggle enable_context_gauge`.

    Override the assumed context window size by adding `"max_context_tokens": <n>`
    to `.yoke/config.json`. While the agent is "thinking", the spinner also shows
    elapsed turn time and the live OTP parallel task count.

    Cap how many tokens each API request may generate by adding
    `"max_tokens": <n>` to `.yoke/config.json` (or `~/.yoke/config.json`). The
    value is sent as the `max_tokens` field on every DeepSeek chat-completions
    request. Omit it (or set `null`) to let the provider apply its own default;
    tune it per model/provider (e.g. `deepseek-reasoner`) as needed.

    Set the local session token budget (default: `#{Yoke.Config.default_config_value("token_budget")}`,
    or `null` for unlimited) by adding `"token_budget": <n>` to `~/.yoke/config.json`
    or `.yoke/config.json`, or by setting `YOKE_TOKEN_BUDGET=<n|unlimited>`.

    Set the model's per-million-token prices (used for the status bar cost
    gauge, `/cost`, and `/stats`) by adding `"price_per_million_prompt_tokens": <n>`
    and `"price_per_million_completion_tokens": <n>` to `~/.yoke/config.json`
    (USD per 1M tokens; defaults: prompt #{Yoke.Config.default_config_value("price_per_million_prompt_tokens")},
    completion #{Yoke.Config.default_config_value("price_per_million_completion_tokens")}).
    Set them globally when you use a model/provider with different rates so the
    reported cost reflects your actual rate.

    Override how many consecutive tool-calling turns a single agent loop
    runs before pausing to ask whether to continue by adding
    `"max_tool_depth": <n>` to `.yoke/config.json` (default: `#{Yoke.Config.default_config_value("max_tool_depth")}`).

    **Hotkeys:** `Ctrl+P` toggles permission mode, `Ctrl+G` toggles sandbox
    bounds, `Ctrl+B` toggles the idle status bar between gauge and compact mode
    (same as `/config toggle compact_status_bar`).
    """

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/update", _session_pid, _session_id) do
    Yoke.AutoUpdate.manual_update()
    :continue
  end

  def handle_input("/rules add " <> rest, _session_pid, _session_id) do
    case Yoke.Rules.add_rule(rest) do
      {:ok, rule} ->
        IO.puts(
          Formatter.format_success(
            "Added rule ##{rule["id"]} [#{rule["scope"]}]: \"#{rule["text"]}\""
          )
        )

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/rules delete", _session_pid, _session_id), do: handle_rules_delete()
  def handle_input("/rules rm", _session_pid, _session_id), do: handle_rules_delete()

  def handle_input("/rules toggle " <> id_str, _session_pid, _session_id) do
    case Yoke.Rules.toggle_rule(id_str) do
      {:ok, _rules} ->
        IO.puts(Formatter.format_success("Toggled rule ##{id_str} status."))

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/rules", _session_pid, _session_id) do
    rules = Yoke.Rules.load_rules()

    rows =
      if Enum.empty?(rules) do
        "*No rules currently defined.*"
      else
        rules
        |> Enum.map_join("\n", fn r ->
          status = if r["enabled"], do: "enabled", else: "disabled"
          "| ##{r["id"]} | `#{r["scope"]}` | #{status} | #{r["text"]} |"
        end)
      end

    md = """
    ### Active Prompt & Execution Rules (#{length(rules)})
    | ID | Scope | Status | Rule Text |
    |---|---|---|---|
    #{rows}

    **Commands:**
    - `/rules add <scope: text>` — Add a new rule (e.g. `/rules add all: ...`, `/rules add cr: ...`)
    - `/rules delete` or `/rules rm` — Interactively select rules to delete
    - `/rules toggle <id>` — Toggle rule enabled/disabled
    """

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/memory consolidate", _session_pid, _session_id) do
    {:ok, report} = Yoke.SelfImprove.Consolidator.consolidate()

    IO.puts(
      Formatter.format_success(
        "Consolidated memory: #{report.promoted_count} promoted, #{report.expired_count} expired, #{report.pruned_episodes} stale episodes pruned."
      )
    )

    :continue
  end

  def handle_input("/memory promote " <> id, _session_pid, _session_id) do
    case Yoke.SelfImprove.Guardrails.promote(String.trim(id)) do
      {:ok, item} ->
        IO.puts(Formatter.format_success("Promoted #{item["id"]} (#{item["kind"]})."))

      {:error, :not_found} ->
        IO.puts(Formatter.format_error("Staged item '#{id}' not found."))
    end

    :continue
  end

  def handle_input("/memory reject " <> id, _session_pid, _session_id) do
    case Yoke.SelfImprove.Guardrails.reject(String.trim(id)) do
      {:ok, item} -> IO.puts(Formatter.format_info("Rejected #{item["id"]}."))
      {:error, :not_found} -> IO.puts(Formatter.format_error("Staged item '#{id}' not found."))
    end

    :continue
  end

  def handle_input("/memory diff", _session_pid, _session_id) do
    staged = Yoke.SelfImprove.Guardrails.list_staged(".", "proposed")

    if staged == [] do
      IO.puts(Formatter.format_info("No proposed memory items in staging."))
    else
      rows =
        Enum.map_join(staged, "\n", fn item ->
          "| `#{item["id"]}` | `#{item["kind"]}` | #{item["observations"]}x | #{item["content"]} |"
        end)

      md = """
      ### Staged Self-Improvement Proposals (#{length(staged)})
      | ID | Kind | Observations | Content |
      |---|---|---|---|
      #{rows}

      Use `/memory promote <id>` or `/memory reject <id>`.
      """

      IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    end

    :continue
  end

  def handle_input("/memory stats", _session_pid, _session_id) do
    summary = Yoke.SelfImprove.Telemetry.summary()
    IO.puts(Formatter.format_info("Self-Improvement Telemetry: #{inspect(summary)}"))
    :continue
  end

  def handle_input("/memory", _session_pid, _session_id) do
    briefing = Yoke.SelfImprove.Consolidator.read_briefing()
    staged_count = length(Yoke.SelfImprove.Guardrails.list_staged(".", "proposed"))

    if briefing do
      IO.puts("\n" <> Formatter.format_markdown(briefing) <> "\n")
    else
      IO.puts(Formatter.format_info("No consolidation briefing yet. Run `/memory consolidate`."))
    end

    IO.puts(
      Formatter.format_info(
        "Staged proposals pending: #{staged_count} (`/memory diff` to inspect)."
      )
    )

    :continue
  end

  def handle_input("/practices add " <> rest, _session_pid, _session_id) do
    langs = Yoke.Practices.project_languages()
    lang = Enum.at(langs, 0) || "elixir"

    case Yoke.Practices.add_practice(lang, rest) do
      {:ok, item} ->
        IO.puts(
          Formatter.format_success(
            "Added practice for '#{lang}' globally (~/.yoke) & locally (.yoke):\n  \"#{item}\""
          )
        )

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/practices learn " <> args, session_pid, _session_id),
    do: handle_practices_learn(args, Session.provider_options(session_pid))

  def handle_input("/practices squeeze " <> args, session_pid, _session_id),
    do: handle_practices_learn(args, Session.provider_options(session_pid))

  def handle_input("/practices delete", _session_pid, _session_id),
    do: handle_practices_delete()

  def handle_input("/practices rm", _session_pid, _session_id),
    do: handle_practices_delete()

  def handle_input("/practices edit", _session_pid, _session_id) do
    langs = Yoke.Practices.project_languages()
    lang = Enum.at(langs, 0) || "elixir"
    path = Yoke.Practices.local_practice_path(lang)
    g_path = Yoke.Practices.global_practice_path(lang)

    IO.puts(Formatter.format_info("Practice files:\n  - Local: #{path}\n  - Global: #{g_path}"))

    Editor.edit_file(path)
    :continue
  end

  def handle_input("/practices", _session_pid, _session_id) do
    langs = Yoke.Practices.project_languages()

    if Enum.empty?(langs) do
      IO.puts(
        Formatter.format_info("No specific programming language detected in workspace root.")
      )
    else
      Enum.each(langs, fn lang ->
        p = Yoke.Practices.load_practices(lang)
        g_path = Yoke.Practices.global_practice_path(lang)
        l_path = Yoke.Practices.local_practice_path(lang)

        items_str =
          if Enum.empty?(p.items) do
            "*No practices defined yet.*"
          else
            p.items
            |> Enum.with_index(1)
            |> Enum.map_join("\n", fn {item, idx} -> "#{idx}. #{item}" end)
          end

        md = """
        ### Good Practices for #{String.capitalize(lang)} (.lmml format)
        - **Global (~/.yoke):** `#{g_path}`
        - **Local (.yoke):** `#{l_path}`

        #{items_str}

        **Commands:**
        - `/practices add <text>` — Add a new practice
        - `/practices delete` or `/practices rm` — Delete practice items
        - `/practices learn <paths...>` — Squeeze practices from exemplary project directories
        - `/practices edit` — Open practice file in $EDITOR
        """

        IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
      end)
    end

    :continue
  end

  def handle_input("/plan on", _session_pid, _session_id) do
    cfg = Yoke.Config.load_config()

    persist_local(
      "plan_gate_enabled",
      true,
      "Plan gate ENABLED (threshold: #{cfg["plan_gate_threshold"]} modifying tool calls)"
    )

    :continue
  end

  def handle_input("/plan off", _session_pid, _session_id) do
    persist_local("plan_gate_enabled", false, "Plan gate DISABLED")
    :continue
  end

  def handle_input("/plan status", _session_pid, _session_id) do
    cfg = Yoke.Config.load_config()
    plan_gate_status(cfg)
    :continue
  end

  def handle_input("/plan", _session_pid, _session_id) do
    cfg = Yoke.Config.load_config()
    plan_gate_status(cfg)
    :continue
  end

  def handle_input("/plan " <> other, _session_pid, _session_id) do
    other = String.trim(other)

    IO.puts(
      Formatter.format_error("Unknown /plan option '#{other}'. Usage: /plan [on | off | status]")
    )

    :continue
  end

  def handle_input("/god on", _session_pid, _session_id) do
    persist_local(
      "god_mode",
      true,
      "God mode ENABLED (all model questions and confirmations will be auto-answered without user input)"
    )

    Application.put_env(:yoke, :god_mode, true)
    :continue
  end

  def handle_input("/god off", _session_pid, _session_id) do
    persist_local("god_mode", false, "God mode DISABLED")
    Application.put_env(:yoke, :god_mode, false)
    :continue
  end

  def handle_input("/god status", _session_pid, _session_id) do
    cfg = Yoke.Config.load_config()
    god_mode_status(cfg)
    :continue
  end

  def handle_input("/god toggle", _session_pid, _session_id) do
    cfg = Yoke.Config.load_config()
    current = Map.get(cfg, "god_mode", false)
    new_mode = not current

    status_str =
      if new_mode, do: "ENABLED (all questions & confirmations auto-answered)", else: "DISABLED"

    persist_local("god_mode", new_mode, "God mode #{status_str}")
    Application.put_env(:yoke, :god_mode, new_mode)
    :continue
  end

  def handle_input("/god", session_pid, session_id) do
    handle_input("/god toggle", session_pid, session_id)
  end

  def handle_input("/god " <> other, _session_pid, _session_id) do
    other = String.trim(other)

    IO.puts(
      Formatter.format_error(
        "Unknown /god option '#{other}'. Usage: /god [on | off | status | toggle]"
      )
    )

    :continue
  end

  def handle_input("/mode " <> args, session_pid, _session_id) do
    parts = String.split(args, " ", trim: true)

    case parts do
      ["remote", node_str] ->
        Session.set_hands_mode(session_pid, :remote, node_str)
        IO.puts(Formatter.format_success("Hands target set to remote node: #{node_str}"))

      ["docker", container] ->
        Session.set_hands_mode(session_pid, :docker, container)
        IO.puts(Formatter.format_success("Hands target set to docker container: #{container}"))

      ["local"] ->
        Session.set_hands_mode(session_pid, :local)
        IO.puts(Formatter.format_success("Hands target set to local sandbox"))

      _ ->
        IO.puts(
          Formatter.format_error(
            "Usage: /mode [local | remote <node_name> | docker <container_id>]"
          )
        )
    end

    :continue
  end

  def handle_input("/checkpoint", session_pid, _session_id) do
    case Session.list_checkpoints(session_pid) do
      [] ->
        IO.puts(
          Formatter.format_info("No checkpoints saved. Use /checkpoint <label> to save one.")
        )

      checkpoints when is_list(checkpoints) ->
        IO.puts(Formatter.format_info("Saved checkpoints (newest first):"))

        Enum.each(checkpoints, fn cp ->
          IO.puts(
            "  ID: #{cp.id} | label: #{cp.label} | turn: #{cp.turn} | at: #{format_checkpoint_time(cp)}"
          )
        end)

      {:error, error} ->
        IO.puts(Formatter.format_error("Could not list checkpoints: #{inspect(error)}"))

      other ->
        IO.puts(Formatter.format_error("Unexpected checkpoint list reply: #{inspect(other)}"))
    end

    :continue
  end

  def handle_input("/checkpoint " <> rest, session_pid, session_id) do
    case String.trim(rest) do
      "" ->
        handle_input("/checkpoint", session_pid, session_id)

      label ->
        case Session.checkpoint(session_pid, label) do
          {:ok, %{id: id, label: saved_label, turn: turn}} ->
            IO.puts(
              Formatter.format_success(
                "Saved snapshot: '#{saved_label}' (ID: #{id}, turn: #{turn})"
              )
            )

          {:error, error} ->
            IO.puts(Formatter.format_error("Could not save checkpoint: #{inspect(error)}"))

          other ->
            IO.puts(Formatter.format_error("Unexpected checkpoint reply: #{inspect(other)}"))
        end
    end

    :continue
  end

  def handle_input("/undo", session_pid, _session_id) do
    case Session.undo(session_pid) do
      {:ok, msg} ->
        IO.puts(Formatter.format_success(msg))

      {:error, err} ->
        IO.puts(Formatter.format_error(err))

      other ->
        IO.puts(Formatter.format_error("Unexpected undo reply: #{inspect(other)}"))
    end

    :continue
  end

  def handle_input("/session review " <> target_id, session_pid, session_id) do
    handle_review_conversation(target_id, session_pid, session_id)
  end

  def handle_input("/session review", session_pid, session_id) do
    handle_review_conversation(nil, session_pid, session_id)
  end

  @resume_page_size 20

  def handle_input("/session list " <> arg, _session_pid, _session_id) do
    case String.trim(arg) do
      all when all in ["all", "--all", "-a"] ->
        do_session_list(:all)

      num_str ->
        case Integer.parse(num_str) do
          {limit, ""} when limit > 0 ->
            do_session_list(limit)

          _ ->
            IO.puts(
              Formatter.format_warning(
                "Invalid /session list argument '#{num_str}'. Use a positive count or all; showing the recent #{@resume_page_size} sessions."
              )
            )

            do_session_list(@resume_page_size)
        end
    end
  end

  def handle_input("/session list", _session_pid, _session_id) do
    do_session_list(@resume_page_size)
  end

  def handle_input("/session resume " <> target_id, session_pid, session_id) do
    handle_input("/session switch " <> target_id, session_pid, session_id)
  end

  def handle_input("/session resume", session_pid, session_id) do
    handle_input("/resume", session_pid, session_id)
  end

  def handle_input("/resume " <> target_id, session_pid, session_id) do
    clean_id =
      target_id
      |> String.trim()
      |> String.replace(~r/^--conversation=|^ -c |^-c=/, "")

    handle_input("/session switch " <> clean_id, session_pid, session_id)
  end

  def handle_input("/resume", session_pid, session_id) do
    total_count = Yoke.Brain.SessionStore.count_sessions()

    if total_count == 0 do
      IO.puts(Formatter.format_info("No saved sessions available to resume."))
      :continue
    else
      prompt_resume_page(session_pid, session_id, 0, total_count)
    end
  end

  def handle_input("/session switch", session_pid, session_id) do
    handle_input("/resume", session_pid, session_id)
  end

  def handle_input("/session switch " <> target_id, _session_pid, _session_id) do
    id = String.trim(target_id)

    new_pid =
      case Yoke.Brain.SessionSupervisor.start_session(session_id: id) do
        {:ok, pid} -> pid
        {:error, {:already_started, pid}} -> pid
      end

    IO.puts(Formatter.format_success("Switched active REPL session to '#{id}'"))
    print_conversation_tail(new_pid, id)
    {:switch_session, id, new_pid}
  end

  def handle_input("/session cleanup", _session_pid, _session_id) do
    metas = Yoke.Brain.SessionStore.list_session_metadata()

    stale =
      Enum.filter(metas, fn m -> not Map.has_key?(m, :metadata_error) and m.message_count <= 1 end)

    removed_count =
      Enum.count(stale, fn m ->
        match?({:ok, _}, Yoke.Brain.SessionStore.delete_session(m.session_id))
      end)

    IO.puts(Formatter.format_success("Cleaned up #{removed_count} stale/empty session(s)."))
    :continue
  end

  def handle_input("/jobs kill all", _session_pid, _session_id) do
    case JobManager.kill_all_jobs() do
      {:ok, 0} ->
        IO.puts(Formatter.format_info("No background jobs currently running."))

      {:ok, count} ->
        IO.puts(Formatter.format_success("Killed #{count} background job(s)."))
    end

    :continue
  end

  def handle_input("/jobs kill " <> target, _session_pid, _session_id) do
    target = String.trim(target)

    cond do
      target == "" ->
        IO.puts(Formatter.format_error("Usage: /jobs kill <id> | /jobs kill all"))

      target == "all" ->
        handle_input("/jobs kill all", nil, nil)

      true ->
        case JobManager.kill_job(target) do
          {:ok, msg} ->
            if String.contains?(msg, "not currently running") do
              IO.puts(Formatter.format_info(msg))
            else
              IO.puts(Formatter.format_success(msg))
            end

          {:error, err} ->
            IO.puts(Formatter.format_error(err))
        end
    end

    :continue
  end

  def handle_input("/jobs kill", _session_pid, _session_id) do
    IO.puts(Formatter.format_error("Usage: /jobs kill <id> | /jobs kill all"))
    :continue
  end

  def handle_input("/jobs status " <> target, _session_pid, _session_id) do
    target = String.trim(target)

    case JobManager.get_job_status(target) do
      {:ok, out} ->
        IO.puts("\n" <> out <> "\n")

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/jobs list", session_pid, session_id) do
    handle_input("/jobs", session_pid, session_id)
  end

  def handle_input("/jobs", _session_pid, _session_id) do
    running = JobManager.running_jobs()

    if Enum.empty?(running) do
      IO.puts(Formatter.format_info("No background jobs currently running."))
    else
      now = System.system_time(:second)

      rows =
        Enum.map_join(running, "\n", fn job ->
          elapsed = max(0, now - job.started_at)
          "- `#{job.id}`: `#{job.command}` (#{elapsed}s elapsed) — log: `#{job.log_file}`"
        end)

      md = """
      ### Running Background Jobs (#{length(running)})

      #{rows}

      *Tip: Use `/jobs kill <id>` to kill a job, or `/jobs kill all` to kill all.*
      """

      IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    end

    :continue
  end

  def handle_input("/jobs " <> other, session_pid, session_id) do
    case String.trim(other) do
      "" ->
        handle_input("/jobs", session_pid, session_id)

      "kill" ->
        handle_input("/jobs kill", session_pid, session_id)

      "kill " <> target ->
        handle_input("/jobs kill " <> target, session_pid, session_id)

      "status " <> target ->
        handle_input("/jobs status " <> target, session_pid, session_id)

      _ ->
        IO.puts(
          Formatter.format_error(
            "Unknown jobs subcommand. Usage: /jobs | /jobs kill <id> | /jobs kill all"
          )
        )
    end

    :continue
  end

  def handle_input("/status", session_pid, session_id) do
    handle_input("/session", session_pid, session_id)
  end

  def handle_input("/session", session_pid, _session_id) do
    info = Session.get_info(session_pid)

    md = """
    ### Active Session & System Status
    - **Session ID**: `#{info.session_id}`
    - **Actor PID**: `#{inspect(info.pid)}`
    - **Model**: `#{info.model}`
    - **Generation Provider**: `#{Yoke.Provider.location(info.endpoint)} #{info.provider || "custom"}`
    - **Generation Endpoint**: `#{info.endpoint}`
    - **Permission Mode**: `#{info.permission_mode}`
    - **History Length**: `#{info.message_count}` messages
    - **Checkpoints**: `#{info.snapshot_count}` snapshots
    - **Hands Execution Target**: `#{info.hands_mode}` (`#{info.hands_target}`)
    - **Active Tools Count**: `#{info.tools_count}` registered
    - **Active Task Workers**: `#{info.active_task_workers}`
    - **Session Actors**: `#{info.active_sessions}`
    - **System Process Status**: `#{info.serving_report}`
    """

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/history search " <> query, _session_pid, _session_id) do
    q = String.downcase(String.trim(query))
    history = Yoke.CLI.LineEditor.load_history()
    matches = Enum.filter(history, fn line -> String.contains?(String.downcase(line), q) end)

    md =
      if Enum.empty?(matches) do
        "No history entries matching '#{query}'."
      else
        rows = Enum.map_join(matches, "\n", fn m -> "- `#{m}`" end)
        "### History Search Results for '#{query}' (#{length(matches)})\n\n#{rows}"
      end

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/history", _session_pid, _session_id) do
    history = Yoke.CLI.LineEditor.load_history()
    recent = Enum.take(Enum.reverse(history), 15)

    rows =
      if Enum.empty?(recent) do
        "*No REPL input history found.*"
      else
        recent
        |> Enum.with_index(1)
        |> Enum.map_join("\n", fn {line, idx} -> "  #{idx}. `#{line}`" end)
      end

    md = "### Recent Input History (Last 15)\n\n#{rows}"
    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/env", session_pid, _session_id) do
    session_opts = Session.provider_options(session_pid)
    provider = Yoke.Provider.describe(session_opts)

    active_model =
      session_opts[:model] || System.get_env("DEEPSEEK_MODEL") || "deepseek-flash (default)"

    active_endpoint = session_opts[:endpoint] || "default"

    credential_status =
      case DeepSeekAPI.credential_state(session_opts) do
        {:configured, source} -> "Configured (#{source})"
        :missing -> "Missing (no credential for this endpoint)"
      end

    yoke_env = System.get_env("YOKE_ENV") || "prod"
    cwd = File.cwd!()

    md = """
    ### Environment & Runtime Configuration
    - **Active Generation Provider**: `#{provider}`
    - **Active Endpoint**: `#{active_endpoint}`
    - **Active Model**: `#{active_model}`
    - **Session Credential**: `#{credential_status}`
    - **Operating System**: `#{:os.type() |> inspect()}`
    - **Elixir Version**: `#{System.version()}`
    - **OTP Release**: `#{System.otp_release()}`
    - **Current Workspace CWD**: `#{cwd}`
    - **Node Name**: `#{node()}`
    - **Environment**: `#{yoke_env}`
    """

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/plugins info", _session_pid, _session_id) do
    tools = PluginLoader.list_tools()
    rows = Enum.map_join(tools, "\n", fn t -> "- **`#{t.name}`**: #{t.description}" end)
    md = "### Registered Plugin Tools Info (#{length(tools)})\n\n#{rows}"
    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/ragex stats", _session_pid, _session_id) do
    case MCPServerManager.execute_ragex_tool("graph_stats", %{}) do
      {:ok, out} ->
        IO.puts(
          "\n" <> Formatter.format_markdown("### Ragex Knowledge Graph Stats\n\n#{out}") <> "\n"
        )

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/ragex reindex", _session_pid, _session_id) do
    IO.puts(Formatter.format_info("Re-indexing project codebase into Ragex Knowledge Graph…"))

    case MCPServerManager.start_ragex(target_dir: File.cwd!(), force_refresh: true) do
      {:ok, _dir, _tools} ->
        IO.puts(Formatter.format_success("Knowledge Graph re-indexing triggered successfully!"))

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/ragex url " <> url_str, _session_pid, _session_id) do
    target_url = String.trim(url_str)

    IO.puts(
      Formatter.format_info("Analyzing URL with Ragex URL Analyzer Engine: '#{target_url}'…")
    )

    case MCPServerManager.execute_ragex_tool("analyze_url", %{"url" => target_url}) do
      {:ok, out} ->
        IO.puts(
          "\n" <> Formatter.format_markdown("### Ragex URL Analysis Report\n\n#{out}") <> "\n"
        )

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/ragex audit", _session_pid, _session_id) do
    IO.puts(Formatter.format_info("Running Ragex Security Audit against codebase…"))

    case MCPServerManager.execute_ragex_tool("security_audit", %{}) do
      {:ok, out} ->
        IO.puts(
          "\n" <> Formatter.format_markdown("### Ragex Security Audit Report\n\n#{out}") <> "\n"
        )

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/ragex quality", _session_pid, _session_id) do
    IO.puts(Formatter.format_info("Running Ragex Code Quality Analysis against codebase…"))

    case MCPServerManager.execute_ragex_tool("analyze_quality", %{
           "path" => ".",
           "store_results" => true,
           "recursive" => true
         }) do
      {:ok, _} ->
        case MCPServerManager.execute_ragex_tool("quality_report", %{}) do
          {:ok, out} ->
            IO.puts(
              "\n" <> Formatter.format_markdown("### Ragex Code Quality Report\n\n#{out}") <> "\n"
            )

          {:error, err} ->
            IO.puts(Formatter.format_error(err))
        end

      {:error, err} ->
        IO.puts(Formatter.format_error("Ragex quality analysis failed: #{err}"))
    end

    :continue
  end

  def handle_input("/ragex help", _session_pid, _session_id) do
    md = """
    ### Ragex 0.30 Code Intelligence Commands
    - `/ragex` — Mount Ragex MCP server for local workspace
    - `/ragex stats` — View Knowledge Graph statistics (nodes, edges, top PageRank modules)
    - `/ragex url <url>` — Analyze external repository (GitHub/GitLab), web page, or API spec
    - `/ragex audit` — Run automated Security Audit scanning
    - `/ragex quality` — Run Code Quality and complexity report
    - `/ragex reindex` — Re-index workspace codebase into Knowledge Graph
    - `/ragex export [mermaid|dot|d3]` — Export Knowledge Graph visual structure
    """

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/ragex export " <> fmt, _session_pid, _session_id) do
    format = String.trim(fmt)

    case MCPServerManager.execute_ragex_tool("export_graph", %{"format" => format}) do
      {:ok, out} ->
        IO.puts(
          "\n" <>
            Formatter.format_markdown(
              "### Knowledge Graph Export (#{format})\n\n```\n#{out}\n```"
            ) <> "\n"
        )

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/ragex export", session_pid, session_id) do
    handle_input("/ragex export mermaid", session_pid, session_id)
  end

  def handle_input("/bash export", _session_pid, _session_id) do
    case Yoke.BashTracker.export_analytics() do
      {:ok, path} ->
        IO.puts(Formatter.format_success("Exported bash command analytics to #{path}"))

      {:error, err} ->
        IO.puts(Formatter.format_error("Failed to export bash analytics: #{inspect(err)}"))
    end

    :continue
  end

  def handle_input("/bash clear", _session_pid, _session_id) do
    Yoke.BashTracker.clear()
    IO.puts(Formatter.format_success("Cleared bash command analytics."))
    :continue
  end

  def handle_input("/bash stats", _session_pid, _session_id) do
    IO.puts(Yoke.BashTracker.format_summary())
    :continue
  end

  def handle_input("/bash help", _session_pid, _session_id) do
    md = """
    ### Bash Commands Tracker & Tool Analogs
    - `/bash` or `/bash stats` — View invocation counts, frequencies, and Ragex tool analogs
    - `/bash export` — Export full analytics JSON report to `.yoke/exports/bash_calls_<timestamp>.json`
    - `/bash clear` — Reset bash analytics data
    """

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/bash", session_pid, session_id) do
    handle_input("/bash stats", session_pid, session_id)
  end

  def handle_input("/nodes", _session_pid, _session_id) do
    data = NodeManager.list_nodes()

    md = """
    ### Distributed Erlang Node Cluster
    - **Local Node**: `#{data.self}`
    - **Node Alive?**: `#{data.alive?}`
    - **Connected Nodes**: `#{inspect(data.connected)}`
    """

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/workflow list", _session_pid, _session_id) do
    metas = Yoke.Workflow.Definition.list()

    rows =
      if Enum.empty?(metas) do
        "*No workflows discovered.*"
      else
        Enum.map_join(metas, "\n", fn m ->
          "- **`#{m.name}`** (#{m.source}): #{m.description}"
        end)
      end

    md = """
    ### Available Workflows (#{length(metas)})

    #{rows}

    Run one with `/workflow run <name> <task description>`. Scaffold a custom
    one with `/workflow init <name> [--from <template>]`.
    """

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/workflow init " <> rest, _session_pid, _session_id) do
    case String.split(String.trim(rest), " ", trim: true) do
      [name, "--from", template] -> do_workflow_init(name, template)
      [name] -> do_workflow_init(name, "elixir")
      _ -> IO.puts(Formatter.format_error("Usage: /workflow init <name> [--from <template>]"))
    end

    :continue
  end

  def handle_input("/workflow run " <> rest, session_pid, _session_id) do
    provider_opts = Session.provider_options(session_pid)

    case String.split(String.trim(rest), " ", parts: 2) do
      [name, description] -> do_workflow_run(name, description, provider_opts)
      [name] -> do_workflow_run(name, "", provider_opts)
      _ -> IO.puts(Formatter.format_error("Usage: /workflow run <name> <task description>"))
    end

    :continue
  end

  def handle_input("/workflow status " <> run_id, _session_pid, _session_id) do
    do_workflow_status(String.trim(run_id))
    :continue
  end

  def handle_input("/workflow status", _session_pid, _session_id) do
    metas = Yoke.Workflow.Store.list_runs()

    rows =
      if Enum.empty?(metas) do
        "*No workflow runs found in this workspace.*"
      else
        Enum.map_join(metas, "\n", fn m ->
          "- `#{m.run_id}` [#{m.workflow}] — **#{m.status}** (step #{m.step_index}, branch `#{m.branch}`, updated #{m.updated_at})"
        end)
      end

    md =
      "### Workflow Runs (#{length(metas)})\n\n#{rows}\n\nInspect one with `/workflow status <run-id>`."

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  def handle_input("/workflow resume " <> run_id, _session_pid, _session_id) do
    do_workflow_resume(String.trim(run_id))
    :continue
  end

  def handle_input("/workflow abort " <> run_id, _session_pid, _session_id) do
    id = String.trim(run_id)

    case Yoke.Workflow.Engine.abort(id) do
      {:ok, _state} ->
        IO.puts(Formatter.format_success("Marked workflow run '#{id}' as aborted."))

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  def handle_input("/workflow", _session_pid, _session_id) do
    IO.puts(
      Formatter.format_info(
        "Usage: /workflow [list | run <name> <description> | status [run-id] | resume <run-id> | abort <run-id> | init <name> [--from <template>]]"
      )
    )

    :continue
  end

  def handle_input("/alias " <> args, session_pid, session_id) do
    handle_alias_command(String.trim(args), session_pid, session_id)
  end

  def handle_input("/alias", session_pid, session_id) do
    handle_alias_command("list", session_pid, session_id)
  end

  def handle_input("/aliases " <> args, session_pid, session_id) do
    handle_alias_command(String.trim(args), session_pid, session_id)
  end

  def handle_input("/aliases", session_pid, session_id) do
    handle_alias_command("list", session_pid, session_id)
  end

  # Catch any unknown slash command to check if it matches a declared alias,
  # or warn to avoid sending accidental mistyped commands to LLM
  def handle_input("/" <> command, session_pid, session_id) do
    case check_and_run_alias(command, session_pid, session_id) do
      {:ok, result} ->
        result

      :not_found ->
        IO.puts(
          Formatter.format_error(
            "Unknown command '/#{command}'. Type /help for available slash commands."
          )
        )

        :continue
    end
  end

  def handle_input(user_prompt, session_pid, _session_id) do
    turn_fn = fn -> try_send_message(session_pid, user_prompt) end

    res =
      Yoke.CLI.Spinner.run(
        fn -> Yoke.CLI.Interrupt.run(session_pid, turn_fn) end,
        title: "Thinking & coordinating with Hands… (Ctrl+Q to interrupt)"
      )

    case res do
      {:ok, %{content: content}} ->
        Formatter.safe_puts("\n" <> Formatter.format_agent_response(content) <> "\n")
        # Flush so the response is guaranteed on the terminal before the
        # LineEditor re-enters raw mode to redraw the prompt -- otherwise a
        # buffered response can be swallowed/corrupted by the next raw-mode
        # render, leaving an "empty screen" where the response should be.
        Formatter.flush()
        Yoke.Notify.notify_run_done(:ok, content)

      {:error, reason} ->
        IO.puts(Formatter.format_error("Turn failed: #{reason}"))
        Formatter.flush()
        Yoke.Notify.notify_run_done(:error, to_string(reason))
    end

    :continue
  end

  # ---------------------------------------------------------------------
  # Private helpers for the slash commands above.
  # ---------------------------------------------------------------------

  defp set_sandbox(session_pid, enabled) do
    {:ok, val} = Session.set_sandbox_mode(session_pid, enabled)

    status_str =
      if val, do: "ENABLED (file refs & tools restricted to workspace)", else: "DISABLED"

    IO.puts(Formatter.format_success("Workspace sandbox bounds set to: #{status_str}"))
    :continue
  end

  defp do_export(session_pid, fmt) do
    case Session.export_session(session_pid, fmt) do
      {:ok, path} ->
        resumable? = fmt in [:lmml, :lmmlz]

        note =
          if resumable?,
            do: " Resumable with /import #{path}.",
            else: " Markdown is for reading only; use /export lmml for a resumable file."

        IO.puts(Formatter.format_success("Session history exported to: #{path}.#{note}"))

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  defp set_permission(session_pid, perm) do
    {:ok, mode_set} = Session.set_permission_mode(session_pid, perm)
    IO.puts(Formatter.format_success("Permission safety mode set to: #{mode_set}"))
    :continue
  end

  defp switch_model(session_pid, target_model) do
    case Session.set_model(session_pid, target_model) do
      {:ok, current} ->
        {:ok, endpoint} = Session.get_endpoint(session_pid)
        Yoke.CLI.Main.configure_ragex_ai(current, endpoint)
        IO.puts(Formatter.format_success("Switched model to '#{current}'"))

      {:error, reason} ->
        IO.puts(Formatter.format_error(reason))
    end

    :continue
  end

  # Accepts any id the provider advertises. When the provider cannot be
  # reached, the switch is allowed through with a warning rather than blocked:
  # a transient network failure must not make the model unchangeable.
  defp validate_model_id(session_pid, target_model) do
    case DeepSeekAPI.list_models(Session.provider_options(session_pid)) do
      {:ok, models} ->
        if target_model in models do
          :ok
        else
          {:error,
           "Unknown model '#{target_model}'. Available: #{Enum.join(models, ", ")}. " <>
             "Use /model to list them."}
        end

      {:error, _reason} ->
        :ok
    end
  end

  defp format_checkpoint_time(%{timestamp: %DateTime{} = ts}) do
    Calendar.strftime(ts, "%Y-%m-%d %H:%M")
  end

  defp format_checkpoint_time(%{timestamp: %NaiveDateTime{} = ts}) do
    Calendar.strftime(ts, "%Y-%m-%d %H:%M")
  end

  defp format_checkpoint_time(_), do: "unknown"

  # Helper to safely send message and handle potential actor exits gracefully
  defp try_send_message(session_pid, user_prompt) do
    Session.send_user_message(session_pid, user_prompt)
  catch
    :exit, reason ->
      {:error, "Session process crashed or stopped: #{inspect(reason)}"}
  end

  defp try_continue_turn(session_pid, opts) do
    Session.continue_turn(session_pid, opts)
  catch
    :exit, reason ->
      {:error, "Session process crashed or stopped: #{inspect(reason)}"}
  end

  defp parse_continue_args(args) when is_binary(args) do
    trimmed = String.trim(args)

    cond do
      trimmed in ["--force", "-f"] ->
        [force: true]

      String.starts_with?(trimmed, "--force ") ->
        [force: true, guidance: trimmed |> String.replace_prefix("--force ", "") |> String.trim()]

      String.starts_with?(trimmed, "-f ") ->
        [force: true, guidance: trimmed |> String.replace_prefix("-f ", "") |> String.trim()]

      trimmed != "" ->
        [guidance: trimmed]

      true ->
        []
    end
  end

  defp run_continue(session_pid, opts) do
    turn_fn = fn -> try_continue_turn(session_pid, opts) end

    res =
      Yoke.CLI.Spinner.run(
        fn -> Yoke.CLI.Interrupt.run(session_pid, turn_fn) end,
        title: "Continuing conversation… (Ctrl+Q to interrupt)"
      )

    case res do
      {:ok, %{content: content}} ->
        Formatter.safe_puts("\n" <> Formatter.format_agent_response(content) <> "\n")
        Formatter.flush()
        Yoke.Notify.notify_run_done(:ok, content)

      {:noop, message} ->
        IO.puts(Formatter.format_info(message))
        Formatter.flush()

      {:error, reason} ->
        IO.puts(Formatter.format_error("Continue failed: #{reason}"))
        Formatter.flush()
        Yoke.Notify.notify_run_done(:error, to_string(reason))
    end

    :continue
  end

  def pending_background_notice?(session_pid) when is_pid(session_pid) do
    Session.pending_background_notice?(session_pid)
  end

  def pending_background_notice?(_), do: false

  defp handle_pr_queue(_session_pid, _session_id) do
    IO.puts(Formatter.format_info("Fetching Pull Request queue from GitHub…"))

    case Yoke.PRReview.Queue.fetch_queue() do
      {:ok, queue} ->
        print_pr_board(queue)

      {:error, err} ->
        IO.puts(Formatter.format_error("Failed to fetch PR queue: #{err}"))
    end

    :continue
  end

  defp print_pr_board(queue) do
    visible = queue.visible
    hidden = queue.hidden
    repo = queue.repo

    IO.puts(
      "\n" <>
        Formatter.cyan() <>
        "╭─ 󰋗 Pull Request Review Queue (#{repo}) ───────────────────────────────────╮" <>
        Formatter.reset()
    )

    IO.puts(
      "│ " <>
        Formatter.bold() <>
        "#{length(visible)} Visible · #{length(hidden)} Hidden" <>
        Formatter.reset()
    )

    IO.puts("│")

    if visible == [] do
      IO.puts(
        "│ " <>
          Formatter.dim() <>
          "No reviewable PRs currently waiting. Great job!" <>
          Formatter.reset()
      )
    else
      Enum.each(visible, fn pr ->
        ci_badge =
          case pr.ci do
            "SUCCESS" -> Formatter.green() <> "✓" <> Formatter.reset()
            "FAILURE" -> Formatter.red() <> "✗" <> Formatter.reset()
            "ERROR" -> Formatter.red() <> "✗" <> Formatter.reset()
            "PENDING" -> Formatter.yellow() <> "…" <> Formatter.reset()
            _ -> Formatter.gray() <> "·" <> Formatter.reset()
          end

        state_badge =
          case pr.my_state do
            "re-review" -> Formatter.yellow() <> "re-review" <> Formatter.reset()
            "new" -> Formatter.cyan() <> "new" <> Formatter.reset()
            other -> Formatter.dim() <> other <> Formatter.reset()
          end

        appr_count = length(pr.approvers)
        title_trunc = String.slice(pr.title, 0, 36) |> String.pad_trailing(36)
        author_trunc = String.slice(pr.author, 0, 12) |> String.pad_trailing(12)
        diff_stat = "+#{pr.additions}/-#{pr.deletions}" |> String.pad_leading(10)

        IO.puts(
          "│  #{Formatter.bold()}##{pr.number}#{Formatter.reset()}  #{title_trunc}  ✓#{appr_count}/2  #{ci_badge}  #{author_trunc}  #{diff_stat}  [#{state_badge}]"
        )
      end)
    end

    IO.puts("│")
    next = Yoke.PRReview.Queue.pick_next(visible)

    if next do
      IO.puts(
        "│ " <>
          Formatter.cyan() <>
          "▶ Next: " <>
          Formatter.bold() <>
          "##{next.number} \"#{next.title}\"" <>
          Formatter.reset() <>
          Formatter.dim() <>
          " (use /review next)" <>
          Formatter.reset()
      )
    else
      IO.puts("│ " <> Formatter.dim() <> "▶ Next: None" <> Formatter.reset())
    end

    if hidden != [] do
      hidden_summary =
        hidden
        |> Enum.group_by(fn {_pr, reason} -> reason end)
        |> Enum.map_join(", ", fn {reason, list} -> "#{length(list)} #{reason}" end)

      IO.puts("│ " <> Formatter.dim() <> "Hidden: #{hidden_summary}" <> Formatter.reset())
    end

    IO.puts(
      Formatter.cyan() <>
        "╰──────────────────────────────────────────────────────────────────────────────╯" <>
        Formatter.reset() <> "\n"
    )
  end

  defp handle_review_next(session_pid, session_id) do
    case Yoke.PRReview.Queue.fetch_queue() do
      {:ok, queue} ->
        case Yoke.PRReview.Queue.pick_next(queue.visible) do
          nil ->
            IO.puts(Formatter.format_info("No reviewable PRs currently waiting in the queue."))
            :continue

          next_pr ->
            IO.puts(
              Formatter.format_info(
                "Reviewing next queued PR ##{next_pr.number}: #{next_pr.title}…"
              )
            )

            handle_input("/review #{next_pr.number}", session_pid, session_id)
        end

      {:error, err} ->
        IO.puts(Formatter.format_error("Failed to fetch PR queue: #{err}"))
        :continue
    end
  end

  defp handle_skip_pr(pr_str) do
    case Yoke.PRReview.Queue.skip_pr(pr_str) do
      {:ok, sha} ->
        IO.puts(
          Formatter.format_success(
            "Skipped PR ##{pr_str} at commit #{String.slice(sha, 0, 7)}. Hidden until author pushes new commits."
          )
        )

      {:error, err} ->
        IO.puts(Formatter.format_error("Failed to skip PR ##{pr_str}: #{err}"))
    end

    :continue
  end

  defp handle_unskip_pr(pr_str) do
    Yoke.PRReview.Queue.unskip_pr(pr_str)
    IO.puts(Formatter.format_success("Unskipped PR ##{pr_str}. Restored to review queue."))
    :continue
  end

  defp handle_review_patterns do
    patterns = Yoke.PRReview.Patterns.load_patterns()

    if patterns == [] do
      IO.puts(
        Formatter.format_info(
          "No review patterns found. A template will be created upon first review."
        )
      )
    else
      IO.puts(
        "\n" <>
          Formatter.cyan() <>
          "╭─ 󰋗 Living Review Patterns (.yoke/review_patterns.md) ─────────────────────────╮" <>
          Formatter.reset()
      )

      patterns
      |> Enum.group_by(& &1.category)
      |> Enum.each(fn {cat, list} ->
        IO.puts("│ " <> Formatter.bold() <> cat <> Formatter.reset())

        Enum.each(list, fn p ->
          seen_badge =
            if p.seen >= 3 do
              Formatter.red() <> "[MANDATORY Seen: #{p.seen}x]" <> Formatter.reset()
            else
              Formatter.dim() <> "[Seen: #{p.seen}x]" <> Formatter.reset()
            end

          IO.puts(
            "│   • #{Formatter.bold()}#{p.name}#{Formatter.reset()} #{seen_badge}: #{p.what}"
          )
        end)

        IO.puts("│")
      end)

      IO.puts(
        Formatter.cyan() <>
          "╰──────────────────────────────────────────────────────────────────────────────╯" <>
          Formatter.reset() <> "\n"
      )
    end

    :continue
  end

  defp maybe_post_review_to_github(_findings, _body, %{pr_number: nil}, _review_opts) do
    IO.puts(
      Formatter.format_info(
        "Local branch review only. Use /review <pr_number> to submit a pinned GitHub review."
      )
    )
  end

  defp maybe_post_review_to_github(accepted_findings, pr_body, ctx, review_opts) do
    post_endorsements = Keyword.get(review_opts, :post_endorsements, true)
    post_inline_comments = Keyword.get(review_opts, :post_inline_comments, true)

    posted_findings =
      if post_endorsements,
        do: accepted_findings,
        else: Yoke.PRReview.actionable_findings(accepted_findings)

    inline_count =
      if post_inline_comments do
        Enum.count(
          posted_findings,
          &(&1.file && &1.line && MapSet.member?(ctx.valid_lines, {&1.file, &1.line}))
        )
      else
        0
      end

    sidenote_count = length(posted_findings) - inline_count

    count_summary =
      cond do
        posted_findings == [] ->
          "no findings"

        inline_count > 0 and sidenote_count > 0 ->
          "#{inline_count} inline comment(s), #{sidenote_count} general note(s)"

        inline_count > 0 ->
          "#{inline_count} inline comment(s)"

        true ->
          "#{sidenote_count} general note(s)"
      end

    event = Yoke.PRReview.Context.review_event(ctx, accepted_findings, :approve)
    verdict = Yoke.PRReview.review_verdict(accepted_findings)
    ownership_notice = Yoke.PRReview.Context.ownership_notice(ctx)
    review_label = if event == :comment, do: "#{verdict} (comment only)", else: verdict
    post_question = "Submit code review: #{review_label} — #{count_summary}?"
    submit_option = "Submit code review: #{review_label} (#{count_summary})"

    if ownership_notice, do: IO.puts(Formatter.format_info(ownership_notice))

    post_options = [
      "Skip posting to GitHub (Recommended)",
      submit_option
    ]

    post_choice = Yoke.CLI.QuestionPrompt.ask_single_question(post_question, post_options)

    selected_post =
      case post_choice do
        %{selected: [c | _]} -> c
        %{custom: c} when is_binary(c) -> c
        _ -> "Skip posting to GitHub"
      end

    if selected_post == submit_option do
      case Yoke.PRReview.post_context_review(
             ctx,
             accepted_findings,
             pr_body,
             :derived,
             review_opts
           ) do
        {:ok, pr_info} ->
          outcome =
            case pr_info do
              %{downgraded_from: "REQUEST_CHANGES"} ->
                "#{verdict} (posted as a comment: GitHub refuses change requests on your own PR)"

              _ ->
                review_label
            end

          IO.puts(
            Formatter.format_success(
              "Successfully posted code review: #{outcome}, with #{inline_count} inline comment(s) to GitHub PR ##{pr_info.number} (#{pr_info.url})"
            )
          )

        {:error, err} ->
          IO.puts(Formatter.format_warning("Could not post to GitHub PR: #{err}"))
      end
    end
  end

  # Returns the token count consumed by the most recently completed turn, or
  # 0 before any turn has run. Used to show a "(+N)" delta on the status
  # bar's context gauge instead of only the cumulative running total.
  defp latest_turn_delta(session_pid) do
    case Session.get_turn_tokens(session_pid) do
      [] -> 0
      turns -> turns |> List.last() |> Map.get(:total_tokens, 0)
    end
  end

  defp ensure_session_alive(pid, session_id) do
    if is_pid(pid) and Process.alive?(pid) do
      pid
    else
      via = Session.via_tuple(session_id)

      case GenServer.whereis(via) do
        nil ->
          IO.puts(Formatter.format_info("Restarting agent session actor '#{session_id}'…"))
          {:ok, new_pid} = SessionSupervisor.start_session(session_id: session_id)
          new_pid

        new_pid ->
          new_pid
      end
    end
  end

  defp handle_mcp_list(_session_pid, _session_id) do
    servers = MCPServerManager.list_servers()

    md =
      if Enum.empty?(servers) do
        "### Connected MCP Servers (0)\n*No MCP servers connected. Use `/mcp add <name> <cmd> [args...]`, `/mcp load`, or `/ragex`.*"
      else
        server_blocks = Enum.map_join(servers, "\n\n", &format_server_block/1)
        "### Connected MCP Servers (#{length(servers)})\n\n" <> server_blocks
      end

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  defp format_server_block(s) do
    tools_list = Enum.map_join(s.tools, "\n", fn t -> "  - `#{t}`" end)

    "#### #{s.name} (`#{s.command} #{Enum.join(s.args, " ")}`)\n**Registered Tools (#{s.tools_count}):**\n#{tools_list}"
  end

  defp handle_import_session(path, session_id) do
    opts = [session_id: session_id, overwrite: false]

    case Yoke.Brain.SessionStore.import_session(path, opts) do
      {:ok, imported_id, file_path} ->
        IO.puts(
          Formatter.format_success(
            "Imported session '#{imported_id}' -> #{file_path}. Resume with /session resume #{imported_id} or /resume #{imported_id}."
          )
        )

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end
  end

  defp do_workflow_init(name, template) do
    case Yoke.Workflow.Definition.init(name, template) do
      {:ok, path} ->
        IO.puts(
          Formatter.format_success(
            "Scaffolded workflow '#{name}' from template '#{template}' -> #{path}. Edit it, then run with /workflow run #{name}."
          )
        )

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end
  end

  defp do_workflow_run(name, description, provider_opts) do
    IO.puts(Formatter.format_info("Starting workflow '#{name}'…"))

    case Yoke.Workflow.Engine.run(name, seed_prompt: description, provider_options: provider_opts) do
      {:ok, context} ->
        IO.puts(
          Formatter.format_success("Workflow '#{name}' completed (run '#{context.run_id}').")
        )

      {:halt, reason} ->
        IO.puts(Formatter.format_info("Workflow halted: #{reason}"))

      {:error, reason} ->
        IO.puts(Formatter.format_error("Workflow failed: #{inspect(reason)}"))
    end
  end

  defp do_workflow_resume(run_id) do
    IO.puts(Formatter.format_info("Resuming workflow run '#{run_id}'…"))

    case Yoke.Workflow.Engine.resume(run_id) do
      {:ok, _context} ->
        IO.puts(Formatter.format_success("Workflow run '#{run_id}' completed."))

      {:halt, reason} ->
        IO.puts(Formatter.format_info("Workflow halted: #{reason}"))

      {:error, reason} ->
        IO.puts(
          Formatter.format_error("Failed to resume workflow run '#{run_id}': #{inspect(reason)}")
        )
    end
  end

  defp do_workflow_status(run_id) do
    case Yoke.Workflow.Engine.status(run_id) do
      {:ok, state} ->
        reason_line = if state["reason"], do: "- **Reason**: #{state["reason"]}\n", else: ""

        md = """
        ### Workflow Run `#{run_id}`
        - **Workflow**: `#{state["workflow"]}`
        - **Status**: `#{state["status"]}`
        - **Step**: `#{state["step_index"]}`
        - **Branch**: `#{state["branch"]}`
        - **Base Branch**: `#{state["base_branch"]}`
        - **Updated**: `#{state["updated_at"]}`
        #{reason_line}
        """

        IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end
  end

  # `/audit` — whole-project audit. Deterministic facts are gathered locally
  # (fast, no network), rendered for the user, and then handed to the Brain
  # actor as a grounded prompt so the narrative audit cites real evidence.
  defp parse_audit_args(args) do
    argv = OptionParser.split(args)

    {parsed, positional, _invalid} =
      OptionParser.parse(argv, strict: [elixir_plugins: :boolean, root: :string])

    focus_atom =
      case List.first(positional) do
        "code" -> :code
        "ux" -> :ux
        _ -> :all
      end

    audit_opts =
      case Keyword.get(parsed, :root) do
        root when is_binary(root) and root != "" -> [root: root]
        _ -> []
      end

    {focus_atom, audit_opts ++ Keyword.take(parsed, [:elixir_plugins])}
  end

  defp run_project_audit(session_pid, focus, audit_opts) do
    facts = Yoke.Audit.collect(".", audit_opts)

    IO.puts("\n" <> Yoke.Audit.format_header(facts) <> "\n")
    IO.puts(Formatter.format_markdown(Yoke.Audit.format_facts(facts)) <> "\n")

    if facts.shape.source_file_count == 0 do
      IO.puts(Formatter.format_warning(empty_scan_warning(facts)) <> "\n")
    end

    prompt = Yoke.Audit.build_prompt(facts, focus: focus)

    res =
      Yoke.CLI.Spinner.run(
        fn ->
          Yoke.CLI.Interrupt.run(session_pid, fn -> try_send_message(session_pid, prompt) end)
        end,
        title: "Auditing the project… (Ctrl+Q to interrupt)"
      )

    case res do
      {:ok, %{content: content}} ->
        Formatter.safe_puts("\n" <> Formatter.format_agent_response(content) <> "\n")
        Formatter.flush()

      {:error, reason} ->
        IO.puts(Formatter.format_error("Audit turn failed: #{reason}"))
        Formatter.flush()
    end

    :continue
  end

  # A zero-file scan is scope information, not a clean project assessment.
  # Say so before the model's narrative can read it as a clean bill of health,
  # and name the concrete way to point the audit at the real project root.
  defp empty_scan_warning(facts) do
    base = "No source files were found under #{facts.cwd}."

    case facts.scope do
      %{nested_roots: [_ | _] = roots} ->
        base <>
          " Nested projects were found at " <>
          Enum.map_join(Enum.take(roots, 10), ", ", &"#{&1}") <>
          ". Re-run with /audit --root <dir> to audit one of them."

      _ ->
        base <>
          " This is scope information, not a clean-project assessment. " <>
          "Re-run with /audit --root <dir> if the project lives in a subdirectory."
    end
  end

  defp handle_copy_clipboard(session_pid, _session_id) do
    case Session.get_latest_response(session_pid) do
      {:ok, content} ->
        case Formatter.copy_to_clipboard(content) do
          :ok ->
            IO.puts(
              Formatter.format_success(
                "Copied latest #{Yoke.Config.assistant_name()} response to clipboard (#{String.length(content)} characters)!"
              )
            )

          {:error, err} ->
            IO.puts(Formatter.format_error(err))
        end

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
    end

    :continue
  end

  # Persists a single setting to the workspace config (`.yoke/config.json`)
  # and reports the outcome.
  #
  # Every `/config`, `/plan` and `/god` handler used to do
  # `load_config() |> Map.put(...) |> save_config()`, which writes the *merged*
  # global+local snapshot back into the project file. That is the root cause
  # of settings appearing to "get lost between sessions": the project file
  # gained a stale copy of every global key, so a later global change was
  # silently shadowed, and a partial/failed write was never reported at all.
  # `Config.put_local/3` patches only the one key in the on-disk file, writes
  # atomically, and returns a result we surface here.
  defp configure_non_neg_int(key, raw_val, label) do
    case Integer.parse(String.trim(raw_val)) do
      {n, ""} when n >= 0 ->
        persist_local(key, n, "Set #{label} (`#{key}`) to #{n}")

      _ ->
        IO.puts(
          Formatter.format_error(
            "Usage: /config #{key} <non-negative integer> (got #{inspect(String.trim(raw_val))})"
          )
        )
    end

    :continue
  end

  defp persist_local(key, value, success_message) do
    case Yoke.Config.put_local(key, value, ".") do
      {:ok, path} ->
        if success_message, do: IO.puts(Formatter.format_success(success_message))
        Logger.debug("[CLI.Repl] Persisted '#{key}' to #{path}")
        :ok

      {:error, reason} ->
        IO.puts(Formatter.format_error(reason))
        :error
    end
  end

  defp plan_gate_status(cfg) do
    enabled = Map.get(cfg, "plan_gate_enabled", true)
    threshold = Map.get(cfg, "plan_gate_threshold", 2)

    state =
      if enabled do
        "enabled"
      else
        "disabled"
      end

    IO.puts(
      Formatter.format_info("Plan gate: #{state} (threshold: #{threshold} modifying tool calls)")
    )
  end

  defp god_mode_status(cfg) do
    enabled? = Map.get(cfg, "god_mode", false)

    state =
      if enabled? do
        "enabled (auto-answering all model questions & confirmations)"
      else
        "disabled"
      end

    IO.puts(Formatter.format_info("God mode: #{state}"))
  end

  # ---------------------------------------------------------------------
  # /skills helpers
  # ---------------------------------------------------------------------

  defp split_skill_invocation(rest) do
    case String.split(String.trim(rest), " ", parts: 2) do
      [name, args] -> {name, args}
      [name] -> {name, ""}
      _ -> {"", ""}
    end
  end

  defp print_skills_list(skills) do
    skill_rows =
      if Enum.empty?(skills) do
        "*No skills discovered in `.yoke/skills`, `~/.yoke/skills`, or the builtin skills dir.*"
      else
        Enum.map_join(skills, "\n", &format_skill_row/1)
      end

    shadow_warning =
      case SkillManager.shadowed(skills) do
        [] ->
          ""

        shadowed ->
          names =
            Enum.map_join(shadowed, ", ", fn {n, win, lose} ->
              "`#{n}` (#{lose} shadowed by #{win})"
            end)

          "\n\n> ⚠ Shadowed skills: #{names}"
      end

    md = """
    ### Discovered Skills (#{length(skills)})

    #{skill_rows}#{shadow_warning}

    Execute one with `/skills <name>`, inspect with `/skills show <name>`, or
    scaffold a new one with `/skills new <name>`.
    """

    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
  end

  defp format_skill_row(%SkillManager{error: error} = s) when is_binary(error) do
    "- ⚠ **`#{s.name}`** (#{s.scope}): #{error} — *skipped*"
  end

  defp format_skill_row(%SkillManager{} = s) do
    shadow = if s.shadowed_by, do: " _(shadows #{s.shadowed_by})_", else: ""
    "- **`#{s.name}`** (#{s.scope}): #{s.description}#{shadow}\n  `#{s.path}`"
  end

  defp with_skill(name, fun) do
    name = String.trim(name)
    skills = SkillManager.discover_skills()

    case SkillManager.find_skill(skills, name) do
      {:ok, skill} ->
        fun.(skill)

      {:error, :not_found} ->
        IO.puts(Formatter.format_error(skill_not_found_message(skills, name)))
    end
  end

  defp execute_skill(name, args, opts) do
    skills = SkillManager.discover_skills()

    skills =
      if Keyword.get(opts, :global, false) do
        Enum.filter(skills, &(&1.scope == :global))
      else
        skills
      end

    case SkillManager.find_skill(skills, name) do
      {:ok, %SkillManager{error: error}} when is_binary(error) ->
        IO.puts(Formatter.format_error("Skill '#{name}' is invalid: #{error}"))

      {:ok, skill} ->
        run_skill(skill, args, opts)

      {:error, :not_found} ->
        IO.puts(Formatter.format_error(skill_not_found_message(skills, name)))
    end
  end

  defp run_skill(skill, args, opts) do
    session_pid = Keyword.fetch!(opts, :session_pid)
    body = SkillManager.render(skill, args)

    prompt =
      if args == "" do
        "Execute skill '#{skill.name}':\n\n#{body}"
      else
        "Execute skill '#{skill.name}' with arguments '#{args}':\n\n#{body}"
      end

    IO.puts(Formatter.format_info("Loading and executing skill '#{skill.name}'…"))

    case Session.send_user_message(session_pid, prompt) do
      {:ok, %{content: out}} ->
        IO.puts("\n" <> Formatter.format_agent_response(out) <> "\n")
        Formatter.flush()

      {:error, err} ->
        IO.puts(Formatter.format_error(err))
        Formatter.flush()
    end
  end

  defp skill_not_found_message(skills, name) do
    case SkillManager.suggestions(skills, name) do
      [] ->
        "Skill '#{name}' not found. Use /skills to view available skills."

      [_ | _] = suggestions ->
        "Skill '#{name}' not found. Did you mean: #{Enum.join(suggestions, ", ")}?"
    end
  end

  defp handle_rules_delete do
    rules = Yoke.Rules.load_rules()

    if Enum.empty?(rules) do
      IO.puts(Formatter.format_info("No rules available to delete."))
    else
      opts =
        Enum.map(rules, fn r ->
          "[##{r["id"]}] (#{r["scope"]}): #{r["text"]}"
        end)

      ans =
        Yoke.CLI.Spinner.with_paused(fn ->
          Yoke.CLI.QuestionPrompt.ask_single_question(
            "Select rules to delete:",
            opts,
            true,
            false
          )
        end)

      case ans do
        %{selected: selected_items} when is_list(selected_items) and selected_items != [] ->
          ids =
            Enum.map(selected_items, fn item ->
              case Regex.run(~r/\[#(\d+)\]/, item) do
                [_, id_str] -> String.to_integer(id_str)
                _ -> nil
              end
            end)
            |> Enum.reject(&is_nil/1)

          Yoke.Rules.delete_rules(ids)
          IO.puts(Formatter.format_success("Deleted #{length(ids)} rule(s)."))

        _ ->
          IO.puts(Formatter.format_info("No rules deleted."))
      end
    end

    :continue
  end

  defp handle_practices_learn(args, provider_opts) do
    paths = String.split(args, ~r/[,;\s]+/, trim: true)

    if paths == [] do
      IO.puts(
        Formatter.format_error("Usage: /practices learn <path_to_exemplary_project1> [path2...]")
      )
    else
      langs = Yoke.Practices.project_languages()
      lang = Enum.at(langs, 0) || "elixir"
      Yoke.Practices.squeeze_practices(lang, paths, provider_opts)

      IO.puts(
        Formatter.format_success(
          "Squeezed good practices for '#{lang}' from exemplary project(s)!"
        )
      )
    end

    :continue
  end

  defp handle_practices_delete do
    langs = Yoke.Practices.project_languages()
    lang = Enum.at(langs, 0) || "elixir"
    p = Yoke.Practices.load_practices(lang)

    if Enum.empty?(p.items) do
      IO.puts(Formatter.format_info("No practice items available to delete for '#{lang}'."))
    else
      options =
        p.items
        |> Enum.with_index(1)
        |> Enum.map(fn {item, idx} -> "#{idx}. #{item}" end)

      ans =
        Yoke.CLI.Spinner.with_paused(fn ->
          Yoke.CLI.QuestionPrompt.ask_single_question(
            "Select practice items to delete for '#{lang}':",
            options,
            true,
            true
          )
        end)

      selected = Map.get(ans, :selected, [])

      if selected != [] do
        indices =
          Enum.map(selected, fn s ->
            case Regex.run(~r/^\d+/, s) do
              [num] -> String.to_integer(num)
              _ -> s
            end
          end)

        Yoke.Practices.delete_practices(lang, indices)
        IO.puts(Formatter.format_success("Deleted selected practice items for '#{lang}'."))
      else
        IO.puts(Formatter.format_info("No practice items deleted."))
      end
    end

    :continue
  end

  defp do_session_list(limit) do
    total_count = Yoke.Brain.SessionStore.count_sessions()

    metas =
      if limit == :all do
        Yoke.Brain.SessionStore.list_session_metadata()
      else
        Yoke.Brain.SessionStore.list_session_metadata(".", limit: limit)
      end

    rows =
      if Enum.empty?(metas) do
        "*No persisted sessions found in workspace.*"
      else
        Enum.map_join(metas, "\n", fn m ->
          dt = m.updated_at |> NaiveDateTime.to_iso8601() |> String.slice(0, 19)
          title_prefix = if m[:title], do: "**\"#{m.title}\"** ", else: ""

          "- #{title_prefix}`#{m.session_id}` [#{m.model}]: #{m.message_count} msgs, step #{m.step_count} (Updated: `#{dt}`)"
        end)
      end

    footer =
      if limit != :all and total_count > length(metas) do
        "\n\n_Showing #{length(metas)} most recent sessions of #{total_count}. Use `/session list all` to see all._"
      else
        ""
      end

    md = "### Persisted Workspace Sessions (#{total_count})\n\n#{rows}#{footer}"
    IO.puts("\n" <> Formatter.format_markdown(md) <> "\n")
    :continue
  end

  defp prompt_resume_page(session_pid, session_id, offset, total_count) do
    metas =
      Yoke.Brain.SessionStore.list_session_metadata(".",
        limit: @resume_page_size,
        offset: offset
      )

    if Enum.empty?(metas) do
      IO.puts(Formatter.format_info("No more saved sessions available."))
      :continue
    else
      has_deeper? = offset + length(metas) < total_count
      has_newer? = offset > 0

      meta_map =
        Enum.into(metas, %{}, fn m ->
          {format_session_picker_label(m), m.session_id}
        end)

      opts = Enum.map(metas, &format_session_picker_label/1)

      opts =
        if has_deeper? do
          opts ++ ["▶ Go deeper (load older sessions)..."]
        else
          opts
        end

      opts =
        if has_newer? do
          opts ++ ["◀ Previous page (newer sessions)..."]
        else
          opts
        end

      question_title =
        if total_count > @resume_page_size do
          from_idx = offset + 1
          to_idx = offset + length(metas)
          "Select conversation to resume (#{from_idx}-#{to_idx} of #{total_count}):"
        else
          "Select conversation to resume:"
        end

      ans =
        Yoke.CLI.Spinner.with_paused(fn ->
          Yoke.CLI.QuestionPrompt.ask_single_question(
            question_title,
            opts,
            false,
            false,
            allow_custom: false,
            mark_recommended: false,
            clear_on_done: true,
            pager: %{has_prev?: has_newer?, has_next?: has_deeper?}
          )
        end)

      case ans do
        %{pager: :next} when has_deeper? ->
          prompt_resume_page(session_pid, session_id, offset + @resume_page_size, total_count)

        %{pager: :prev} when has_newer? ->
          prompt_resume_page(
            session_pid,
            session_id,
            max(0, offset - @resume_page_size),
            total_count
          )

        %{selected: [raw_sel]} when is_binary(raw_sel) ->
          sel =
            raw_sel
            |> String.replace(~r/\s+\(Recommended\)$/, "")
            |> String.trim()

          cond do
            String.contains?(sel, "Go deeper") ->
              prompt_resume_page(session_pid, session_id, offset + @resume_page_size, total_count)

            String.contains?(sel, "Previous page") ->
              prompt_resume_page(
                session_pid,
                session_id,
                max(0, offset - @resume_page_size),
                total_count
              )

            target_id = Map.get(meta_map, sel) ->
              handle_input("/session switch " <> target_id, session_pid, session_id)

            true ->
              extracted_id =
                case Regex.run(~r/\(([a-zA-Z0-9_\-\.]+)\)\s*\[/, sel) do
                  [_, id] -> id
                  _ -> sel |> String.split(" ", parts: 2) |> List.first()
                end

              handle_input("/session switch " <> extracted_id, session_pid, session_id)
          end

        _ ->
          :continue
      end
    end
  end

  defp format_session_picker_label(m) do
    dt = m.updated_at |> NaiveDateTime.to_iso8601() |> String.slice(0, 19)
    name = if m[:title], do: "\"#{m.title}\"", else: "Untitled Session"
    "#{name} (#{m.session_id}) [#{m.model}, #{m.message_count} msgs, updated #{dt}]"
  end

  def print_resume_banner(session_id) do
    IO.puts("\nResume with -c (or command below):")

    IO.puts("#{Formatter.cyan()}yoke --conversation=#{session_id}#{Formatter.reset()}\n")
  end

  # ---------------------------------------------------------------------
  # Pure console mode (`!!` flip-flop)
  #
  # A stripped-down read/execute loop that never touches the Brain
  # session actor, the LLM client, or slash-command dispatch. It exists
  # so `!!` can turn `yoke` into a bare passthrough shell for a burst of
  # quick terminal commands, without the user needing to open a second
  # terminal tab/window. `!!` (typed alone) flips back to the harness
  # REPL loop, carrying the same in-memory input history forward.
  # ---------------------------------------------------------------------

  defp console_loop(session_pid, session_id, history) do
    case LineEditor.get_line(build_console_prompt(), history, %{}) do
      :eof ->
        IO.puts(Formatter.format_info("\nLeaving pure console mode -- back to Yoke."))
        loop(session_pid, session_id, history, false)

      {:error, reason} ->
        IO.puts(Formatter.format_error("Input error: #{inspect(reason)}"))
        console_loop(session_pid, session_id, history)

      line when is_binary(line) ->
        trimmed = String.trim(line)
        updated_history = if trimmed != "", do: [trimmed | history], else: history

        case trimmed do
          "" ->
            console_loop(session_pid, session_id, updated_history)

          "!!" ->
            IO.puts(Formatter.format_success("Back to Yoke -- pure console mode OFF."))
            loop(session_pid, session_id, updated_history, false)

          cmd ->
            run_console_command(cmd)
            console_loop(session_pid, session_id, updated_history)
        end
    end
  end

  @default_resume_tail_messages 6

  @doc """
  Prints the tail of the active/resumed conversation to the terminal so the user
  has immediate context before the next prompt appears.
  """
  def print_conversation_tail(session_pid, session_id, opts \\ []) do
    messages =
      case safe_get_session_messages(session_pid) do
        {:ok, msgs} when is_list(msgs) and msgs != [] ->
          msgs

        _ ->
          {msgs, _meta} = load_session_from_store(session_id)
          msgs
      end

    case format_conversation_tail(messages, opts) do
      nil ->
        :ok

      rendered ->
        Formatter.safe_puts("\n" <> rendered <> "\n")
        Formatter.flush()
        :ok
    end
  end

  @doc """
  Formats the tail of a conversation's user/assistant messages for display on
  session resume. Returns `nil` when there are no conversational messages.
  """
  def format_conversation_tail(messages, opts \\ [])

  def format_conversation_tail(messages, opts) when is_list(messages) do
    limit = Keyword.get(opts, :limit, @default_resume_tail_messages)

    conversational =
      messages
      |> Enum.filter(&conversational_message?/1)
      |> Enum.map(fn msg ->
        {message_role(msg), extract_message_text(msg)}
      end)
      |> Enum.reject(fn {_role, text} -> String.trim(text) == "" end)

    if conversational == [] do
      nil
    else
      total = length(conversational)
      tail_msgs = Enum.take(conversational, -limit)
      shown = length(tail_msgs)
      omitted = total - shown

      dim = Formatter.dim()
      reset = Formatter.reset()
      green = Formatter.green()
      cyan = Formatter.cyan()
      bold = Formatter.bold()
      assistant_name = Yoke.Config.assistant_name()

      header_label =
        if omitted > 0 do
          "── Conversation tail (last #{shown} of #{total} messages; #{omitted} earlier omitted • /review_conversation for full) ──"
        else
          noun = if total == 1, do: "message", else: "messages"
          "── Conversation tail (#{total} #{noun}) ──"
        end

      body =
        tail_msgs
        |> Enum.with_index()
        |> Enum.map_join("\n\n", fn {{role, text}, idx} ->
          is_last? = idx == shown - 1
          max_lines = if is_last?, do: 30, else: 10
          max_chars = if is_last?, do: 2_000, else: 600
          trimmed_text = truncate_tail_message(text, max_lines, max_chars)

          case role do
            "user" ->
              if String.contains?(trimmed_text, "\n") do
                "#{green}#{bold}You:#{reset}\n#{trimmed_text}"
              else
                "#{green}#{bold}You:#{reset} #{trimmed_text}"
              end

            "assistant" ->
              rendered_md =
                trimmed_text
                |> Formatter.format_markdown()
                |> String.trim_trailing()

              "#{cyan}#{bold}#{assistant_name}:#{reset}\n#{rendered_md}"

            other ->
              "#{bold}#{other}:#{reset} #{trimmed_text}"
          end
        end)

      footer = String.duplicate("─", 76)

      """
      #{dim}#{header_label}#{reset}

      #{body}

      #{dim}#{footer}#{reset}
      """
      |> String.trim_trailing()
    end
  end

  def format_conversation_tail(_, _), do: nil

  defp safe_get_session_messages(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      Session.get_messages(pid)
    else
      :error
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp safe_get_session_messages(_), do: :error

  defp conversational_message?(msg) when is_map(msg) do
    message_role(msg) in ["user", "assistant"]
  end

  defp conversational_message?(_), do: false

  defp message_role(msg) do
    role = Map.get(msg, "role") || Map.get(msg, :role)
    if is_atom(role) and not is_nil(role), do: Atom.to_string(role), else: role
  end

  defp extract_message_text(msg) do
    content = Map.get(msg, "content") || Map.get(msg, :content) || ""

    cond do
      is_binary(content) ->
        String.trim(content)

      is_list(content) ->
        content
        |> Enum.map_join("\n", fn
          %{"text" => t} when is_binary(t) -> t
          %{text: t} when is_binary(t) -> t
          other when is_binary(other) -> other
          _ -> ""
        end)
        |> String.trim()

      true ->
        ""
    end
  end

  defp truncate_tail_message(text, max_lines, max_chars) do
    lines = String.split(text, ~r/\r?\n/)

    {text_by_lines, lines_truncated?} =
      if length(lines) > max_lines do
        {lines |> Enum.take(max_lines) |> Enum.join("\n"), true}
      else
        {text, false}
      end

    {final_text, chars_truncated?} =
      if String.length(text_by_lines) > max_chars do
        {String.slice(text_by_lines, 0, max_chars), true}
      else
        {text_by_lines, false}
      end

    if lines_truncated? or chars_truncated? do
      String.trim_trailing(final_text) <>
        "\n#{Formatter.dim()}… (truncated; run /review_conversation for full message)#{Formatter.reset()}"
    else
      final_text
    end
  end

  def handle_review_conversation(target_id, session_pid, current_session_id) do
    clean_id =
      case target_id do
        nil ->
          current_session_id

        str when is_binary(str) ->
          s = String.trim(str)
          if s == "" or s == "current", do: current_session_id, else: s
      end

    {messages, meta} =
      if clean_id == current_session_id do
        case Session.get_messages(session_pid) do
          {:ok, msgs} ->
            stats = Session.get_stats(session_pid)
            {msgs, stats}

          _ ->
            load_session_from_store(clean_id)
        end
      else
        load_session_from_store(clean_id)
      end

    case messages do
      msgs when is_list(msgs) and msgs != [] ->
        rendered = render_conversation_review(clean_id, msgs, meta)
        IO.puts("\n" <> Formatter.format_markdown(rendered) <> "\n")

      _ ->
        IO.puts(
          Formatter.format_error(
            "Could not review conversation '#{clean_id}': conversation not found or empty."
          )
        )
    end

    :continue
  end

  defp load_session_from_store(session_id) do
    case Yoke.Brain.SessionStore.load_session(session_id) do
      {:ok, data} ->
        msgs = Map.get(data, "messages", [])
        {msgs, data}

      _ ->
        {[], %{}}
    end
  end

  defp render_conversation_review(session_id, messages, meta) do
    model = Map.get(meta, :model) || Map.get(meta, "model") || "unknown"
    msg_count = length(messages)
    step_count = Map.get(meta, :step_count) || Map.get(meta, "step_count") || 0

    header = """
    ### 󰋗 Conversation Review: `#{session_id}`
    - **Model**: `#{model}`
    - **Messages**: `#{msg_count}`
    - **Step Count**: `#{step_count}`
    """

    body =
      messages
      |> Enum.reject(fn m -> Map.get(m, "role") == "system" or Map.get(m, :role) == "system" end)
      |> Enum.with_index(1)
      |> Enum.map_join("\n\n---\n\n", fn {msg, idx} ->
        role = Map.get(msg, "role") || Map.get(msg, :role) || "unknown"
        content = Map.get(msg, "content") || Map.get(msg, :content) || ""
        tool_calls = Map.get(msg, "tool_calls") || Map.get(msg, :tool_calls)

        content_str =
          cond do
            is_binary(content) ->
              content

            is_list(content) ->
              Enum.map_join(content, "\n", fn
                %{"text" => t} -> t
                %{text: t} -> t
                other -> inspect(other)
              end)

            true ->
              inspect(content)
          end

        role_header =
          case role do
            "user" -> "#### Turn ##{idx} — 󰍩 User"
            "assistant" -> "#### Turn ##{idx} — 󰚩 #{Yoke.Config.assistant_name()}"
            "tool" -> "#### Turn ##{idx} — 🛠 Tool Result"
            other -> "#### Turn ##{idx} — #{other}"
          end

        tc_block =
          if is_list(tool_calls) and tool_calls != [] do
            tc_items =
              Enum.map_join(tool_calls, "\n", fn tc ->
                fn_map = Map.get(tc, "function", tc)
                name = Map.get(fn_map, "name", "tool")
                args = Map.get(fn_map, "arguments", "{}")
                "- `#{name}(#{args})`"
              end)

            "\n\n**Tool Calls Executed:**\n" <> tc_items
          else
            ""
          end

        "#{role_header}\n#{content_str}#{tc_block}"
      end)

    header <> "\n\n" <> body
  end

  defp build_console_prompt do
    cwd = File.cwd!() |> Path.basename()

    "#{Formatter.yellow()}#{Formatter.bold()} console#{Formatter.reset()} " <>
      "#{Formatter.cyan()}#{cwd}#{Formatter.reset()} #{Formatter.yellow()}$#{Formatter.reset()} "
  end

  # `cd` is special-cased and applied to the running `yoke` OS process
  # itself (via `File.cd/1`), exactly like a real shell builtin -- a
  # subprocess (`sh -c "cd ..."`) can never change its parent's working
  # directory, so without this every other command would silently ignore
  # a preceding `cd`. Everything else is hosted out to `sh -c` verbatim,
  # with output streamed live to stdout as it's produced rather than
  # buffered until the command exits.
  defp run_console_command(cmd) do
    case String.split(cmd, ~r/\s+/, parts: 2) do
      ["cd"] -> console_cd(System.get_env("HOME") || "/")
      ["cd", target] -> console_cd(target)
      _ -> run_console_passthrough(cmd)
    end
  end

  defp console_cd(target) do
    expanded = Path.expand(target, File.cwd!())

    case File.cd(expanded) do
      :ok ->
        :ok

      {:error, reason} ->
        IO.puts(Formatter.format_error("cd: #{expanded}: #{:file.format_error(reason)}"))
    end
  end

  defp run_console_passthrough(cmd) do
    case System.cmd("sh", ["-c", cmd],
           stderr_to_stdout: true,
           into: IO.stream(:stdio, :line)
         ) do
      {_stream, 0} ->
        :ok

      {_stream, code} ->
        IO.puts(Formatter.format_error("[exit code #{code}]"))
    end
  rescue
    e -> IO.puts(Formatter.format_error("Command failed: #{Exception.message(e)}"))
  end

  defp handle_paste_clipboard_image(session_pid, session_id) do
    case Yoke.Clipboard.fetch_image() do
      {:ok, mime, bytes} ->
        ext =
          case mime do
            "image/jpeg" -> ".jpg"
            "image/webp" -> ".webp"
            "image/gif" -> ".gif"
            _ -> ".png"
          end

        dir = Path.join(File.cwd!(), ".yoke/sessions/assets")
        File.mkdir_p!(dir)

        timestamp = System.system_time(:millisecond)
        filename = "clipboard_#{timestamp}#{ext}"
        filepath = Path.join(dir, filename)
        File.write!(filepath, bytes)

        ref_path = Path.join(".yoke/sessions/assets", filename)
        prompt = "Analyze pasted clipboard image: @#{ref_path}"
        IO.puts(Formatter.format_info("Pasted clipboard image saved to '#{ref_path}'"))
        handle_input(prompt, session_pid, session_id)

      {:error, reason} ->
        IO.puts(Formatter.format_error("Failed to read image from clipboard: #{reason}"))
        :continue
    end
  end

  # ---------------------------------------------------------------------------
  # Aliases Helpers
  # ---------------------------------------------------------------------------

  defp handle_alias_command("list", _session_pid, _session_id) do
    render_aliases_list()
    :continue
  end

  defp handle_alias_command("", session_pid, session_id) do
    handle_alias_command("list", session_pid, session_id)
  end

  defp handle_alias_command("show " <> name, _session_pid, _session_id) do
    render_alias_detail(String.trim(name))
    :continue
  end

  defp handle_alias_command("show", _session_pid, _session_id) do
    IO.puts(Formatter.format_error("Usage: /alias show <name>"))
    :continue
  end

  defp handle_alias_command("add " <> rest, _session_pid, _session_id) do
    case String.split(String.trim(rest), ~r/\s+/, parts: 2) do
      [name, cmd] when name != "" and cmd != "" ->
        clean_name = String.trim_leading(name, "/")

        alias_def = %{
          "name" => clean_name,
          "description" => "Custom alias #{clean_name}",
          "commands" => [cmd],
          "scope" => "project"
        }

        case Yoke.Aliases.save_alias(alias_def) do
          {:ok, path} ->
            IO.puts(Formatter.format_success("Saved alias '/#{clean_name}' to #{path}"))

          {:error, reason} ->
            IO.puts(Formatter.format_error("Failed to save alias: #{reason}"))
        end

      _ ->
        IO.puts(Formatter.format_error("Usage: /alias add <name> <command>"))
    end

    :continue
  end

  defp handle_alias_command("add", _session_pid, _session_id) do
    IO.puts(Formatter.format_error("Usage: /alias add <name> <command>"))
    :continue
  end

  defp handle_alias_command("rm " <> name, _session_pid, _session_id) do
    handle_alias_delete(String.trim(name))
  end

  defp handle_alias_command("rm", _session_pid, _session_id) do
    IO.puts(Formatter.format_error("Usage: /alias rm <name>"))
    :continue
  end

  defp handle_alias_command("delete " <> name, _session_pid, _session_id) do
    handle_alias_delete(String.trim(name))
  end

  defp handle_alias_command("delete", _session_pid, _session_id) do
    IO.puts(Formatter.format_error("Usage: /alias delete <name>"))
    :continue
  end

  defp handle_alias_command("run " <> rest, session_pid, session_id) do
    case String.split(String.trim(rest), ~r/\s+/, parts: 2) do
      [name] ->
        run_alias_by_name(String.trim_leading(name, "/"), "", session_pid, session_id)

      [name, args] ->
        run_alias_by_name(
          String.trim_leading(name, "/"),
          String.trim(args),
          session_pid,
          session_id
        )

      _ ->
        IO.puts(Formatter.format_error("Usage: /alias run <name> [args]"))
        :continue
    end
  end

  defp handle_alias_command("run", _session_pid, _session_id) do
    IO.puts(Formatter.format_error("Usage: /alias run <name> [args]"))
    :continue
  end

  defp handle_alias_command("help", _session_pid, _session_id) do
    print_alias_help()
    :continue
  end

  defp handle_alias_command(other, session_pid, session_id) do
    case String.split(other, ~r/\s+/, parts: 2) do
      [candidate_name] ->
        clean_name = String.trim_leading(candidate_name, "/")

        case Yoke.Aliases.get_alias(clean_name) do
          {:ok, alias_def} ->
            run_alias_definition(alias_def, "", session_pid, session_id)

          :error ->
            IO.puts(
              Formatter.format_error("Unknown alias subcommand or alias '#{candidate_name}'.")
            )

            print_alias_help()
            :continue
        end

      [candidate_name, args] ->
        clean_name = String.trim_leading(candidate_name, "/")

        case Yoke.Aliases.get_alias(clean_name) do
          {:ok, alias_def} ->
            run_alias_definition(alias_def, String.trim(args), session_pid, session_id)

          :error ->
            IO.puts(
              Formatter.format_error("Unknown alias subcommand or alias '#{candidate_name}'.")
            )

            print_alias_help()
            :continue
        end
    end
  end

  defp handle_alias_delete(name) do
    clean_name = String.trim_leading(name, "/")

    case Yoke.Aliases.delete_alias(clean_name) do
      {:ok, _} ->
        IO.puts(Formatter.format_success("Deleted alias '/#{clean_name}'."))

      {:error, reason} ->
        IO.puts(Formatter.format_error(reason))
    end

    :continue
  end

  defp print_alias_help do
    IO.puts("""
    #{Formatter.bold()}#{Formatter.cyan()}Yoke Session Aliases#{Formatter.reset()}
    #{Formatter.dim()}─────────────────────────────────────────────────────────────────────────────#{Formatter.reset()}
      #{Formatter.cyan()}/alias#{Formatter.reset()} or #{Formatter.cyan()}/alias list#{Formatter.reset()}      List all declared aliases
      #{Formatter.cyan()}/alias show <name>#{Formatter.reset()}       Display alias definition and commands
      #{Formatter.cyan()}/alias add <name> <cmd>#{Formatter.reset()}  Quickly define a single-command alias
      #{Formatter.cyan()}/alias rm <name>#{Formatter.reset()}         Remove an alias from .yoke/aliases.json
      #{Formatter.cyan()}/alias run <name> [args]#{Formatter.reset()} Execute an alias
      #{Formatter.cyan()}/<alias-name> [args]#{Formatter.reset()}     Directly execute alias as a slash command
    """)
  end

  defp render_aliases_list do
    aliases = Yoke.Aliases.load_aliases()

    if map_size(aliases) == 0 do
      IO.puts(
        Formatter.format_info(
          "No aliases declared. Declare them in .yoke/aliases.json or using /alias add <name> <cmd>."
        )
      )
    else
      IO.puts(
        "\n#{Formatter.bold()}#{Formatter.cyan()}Declared Session Aliases (#{map_size(aliases)}):#{Formatter.reset()}"
      )

      IO.puts(
        Formatter.dim() <>
          "─────────────────────────────────────────────────────────────────────────────" <>
          Formatter.reset()
      )

      aliases
      |> Enum.sort_by(fn {name, _} -> name end)
      |> Enum.each(fn {name, defn} ->
        cmd_count =
          cond do
            is_list(defn["commands"]) -> length(defn["commands"])
            is_binary(defn["command"]) -> 1
            true -> 0
          end

        desc = defn["description"] || "Alias for #{name}"
        scope = defn["scope"] || "project"

        IO.puts(
          "  #{Formatter.cyan()}/#{String.pad_trailing(name, 18)}#{Formatter.reset()} #{Formatter.dim()}[#{cmd_count} step(s), #{scope}]#{Formatter.reset()} #{desc}"
        )
      end)

      IO.puts(
        Formatter.dim() <>
          "─────────────────────────────────────────────────────────────────────────────" <>
          Formatter.reset()
      )

      IO.puts(
        "Run with #{Formatter.cyan()}/<name> [args]#{Formatter.reset()} or #{Formatter.cyan()}/alias run <name> [args]#{Formatter.reset()}.\n"
      )
    end
  end

  defp render_alias_detail(name) do
    clean_name = String.trim_leading(name, "/")

    case Yoke.Aliases.get_alias(clean_name) do
      {:ok, defn} ->
        desc = defn["description"] || "Alias for #{clean_name}"
        scope = defn["scope"] || "project"

        commands =
          cond do
            is_list(defn["commands"]) -> defn["commands"]
            is_binary(defn["command"]) -> [defn["command"]]
            true -> []
          end

        IO.puts(
          "\n#{Formatter.bold()}#{Formatter.cyan()}Alias: /#{clean_name}#{Formatter.reset()} #{Formatter.dim()}(#{scope})#{Formatter.reset()}"
        )

        IO.puts("Description: #{desc}")
        IO.puts("Commands (#{length(commands)}):")

        commands
        |> Enum.with_index(1)
        |> Enum.each(fn {cmd, idx} ->
          trimmed = String.trim(cmd)
          IO.puts("  #{Formatter.cyan()}#{idx}.#{Formatter.reset()} #{trimmed}")
        end)

        IO.puts("")

      :error ->
        IO.puts(
          Formatter.format_error(
            "Alias '#{clean_name}' not found. Type /alias to view declared aliases."
          )
        )
    end
  end

  defp check_and_run_alias(command_line, session_pid, session_id) do
    {name, args} =
      case String.split(command_line, ~r/\s+/, parts: 2) do
        [n] -> {n, ""}
        [n, a] -> {n, String.trim(a)}
      end

    clean_name = String.trim_leading(name, "/")

    case Yoke.Aliases.get_alias(clean_name) do
      {:ok, alias_def} ->
        {:ok, run_alias_definition(alias_def, args, session_pid, session_id)}

      :error ->
        :not_found
    end
  end

  defp run_alias_by_name(name, args, session_pid, session_id) do
    clean_name = String.trim_leading(name, "/")

    case Yoke.Aliases.get_alias(clean_name) do
      {:ok, alias_def} ->
        run_alias_definition(alias_def, args, session_pid, session_id)

      :error ->
        IO.puts(
          Formatter.format_error(
            "Alias '#{clean_name}' not found. Type /alias list to see available aliases."
          )
        )

        :continue
    end
  end

  defp run_alias_definition(alias_def, raw_args, session_pid, session_id) do
    depth = Process.get(:yoke_alias_depth, 0)
    name = alias_def["name"] || "alias"

    if depth >= 5 do
      IO.puts(Formatter.format_error("Alias '#{name}' exceeded maximum recursion depth (5)."))
      :continue
    else
      Process.put(:yoke_alias_depth, depth + 1)

      try do
        case Yoke.Aliases.expand_alias(alias_def, raw_args) do
          {:ok, []} ->
            IO.puts(Formatter.format_info("Alias '#{name}' produced no executable commands."))
            :continue

          {:ok, commands} ->
            desc = alias_def["description"] || name
            step_count = length(commands)

            IO.puts(
              Formatter.format_info(
                "▶ Running alias '/#{name}' (#{desc}) [#{step_count} step(s)]…"
              )
            )

            execute_alias_steps(commands, 1, step_count, session_pid, session_id)
        end
      after
        Process.put(:yoke_alias_depth, depth)
      end
    end
  end

  defp execute_alias_steps([], _idx, _total, _session_pid, _session_id), do: :continue

  defp execute_alias_steps([cmd | rest], idx, total, session_pid, session_id) do
    short_preview =
      if String.length(cmd) > 80 do
        String.slice(cmd, 0, 77) <> "..."
      else
        cmd
      end

    Formatter.safe_puts(
      Formatter.dim() <> "  ↳ [step #{idx}/#{total}] #{short_preview}" <> Formatter.reset()
    )

    case handle_input(cmd, session_pid, session_id) do
      :continue ->
        execute_alias_steps(rest, idx + 1, total, session_pid, session_id)

      other ->
        other
    end
  end
end
