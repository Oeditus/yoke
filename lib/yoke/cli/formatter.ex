defmodule Yoke.CLI.Formatter do
  @moduledoc """
  ANSI terminal styling, banner rendering, and text formatting helpers.

  Every colour helper in this module delegates to `Yoke.CLI.Output.style/1`,
  so when output is not a real terminal (CI logs, piped stdout,
  `</dev/null`) each one returns `""` and the rendered text stays readable
  instead of being wrapped in raw escape bytes. `display_width/1` likewise
  degrades to a plain grapheme count in that mode.

  This is the whole of the "presentation seam" described in
  `docs/CI_PLAN.md` §2.2: no call site had to change, because they all
  already build their lines out of these helpers.
  """

  alias Yoke.CLI.{MarkdownFallback, MdexNif, Output}

  # IO ANSI shortcuts. Each is suppressed to "" when output is not a TTY.
  def reset, do: Output.style(IO.ANSI.reset())
  def bold, do: Output.style(IO.ANSI.bright())
  def dim, do: Output.style(IO.ANSI.faint())
  def cyan, do: Output.style(IO.ANSI.cyan())
  def green, do: Output.style(IO.ANSI.green())
  def yellow, do: Output.style(IO.ANSI.yellow())
  def magenta, do: Output.style(IO.ANSI.magenta())
  def red, do: Output.style(IO.ANSI.red())
  def blue, do: Output.style(IO.ANSI.blue())
  def gray, do: Output.style(IO.ANSI.light_black())
  def italic, do: Output.style(IO.ANSI.italic())
  def blink, do: Output.style(IO.ANSI.blink_slow())

  @doc """
  Forces buffered standard output to the terminal.

  Elixir has no `IO.flush/0`, and `:io.request(:standard_io, :flush)` is not a
  supported request, so the reliable way to push a partial (newline-less)
  write out immediately is a zero-length binary write to `:stdio`, which
  bypasses the group leader's character buffer. Call this after writing a
  response (or clearing a spinner line) before the LineEditor re-enters raw
  mode, so the output is guaranteed visible rather than swallowed by the next
  raw-mode render.
  """
  def flush do
    IO.binwrite(:stdio, "")
  rescue
    _ -> :ok
  end

  @doc "Returns the full list of tips derived from /help commands."
  def tips do
    name = Yoke.Config.assistant_name()

    [
      "Use !command to execute shell commands directly (e.g. !git status)",
      "Use !! to flip into pure console mode -- a plain shell passthrough with no #{name}/tooling in between -- and !! again to flip back",
      "Use /alias [list|show|add|rm|run] or /<alias> to run prepared command sequences in your session",
      "Use /finish [files] [--commit-only] or /pr to format, commit with 5-section rationale, and open a PR",
      "Use /commit-structured [files] or /cpr to create a structured commit without opening a PR",
      "Use /help to view available slash commands and shortcuts",
      "Use /model or /models to list available models dynamically from DeepSeek API, or /model <name> to switch",
      "Use /mode [local|remote|docker] to set Hands execution target",
      "Use /plugins [reload] to list tools or hot-reload plugins live without dropping state",
      "Use /mcp [list|add|load] to manage Model Context Protocol (MCP) servers and tools",
      "Use /ragex to mount first-class Ragex code analysis & refactoring MCP tools",
      "Use /skills [list|show|path|edit|new|<name>] to list, inspect, scaffold, or execute skills",
      "Use /compact (or Ctrl+X) to compress conversation context to save tokens",
      "Use /continue (or Ctrl+N) to resume an unfinished conversation after an unexpected exit or interruption",
      "Use /diff to show colorized git diff of workspace changes",
      "Use /linter <tool> [cr|diff|project] to run native Elixir linters (oeditus_credo, propwise, credo)",
      "Use /review [queue|next|skip|patterns|<base> [head]|<pr>] or /prboard for PR reviews & queue triage",
      "Use /commit <message> to auto-commit staged workspace changes to git",
      "Use /permissions [auto|ask] to set tool execution safety mode",
      "Use /subagent <prompt> to spawn a background subagent worker for sub-tasks",
      "Use /workflow [list|run|status|resume|abort|init] to run customizable multi-step workflows (branch, describe, split & parallelize, test/docs, lint, commit)",
      "Use /checkpoint to list saved snapshots or /checkpoint <label> to save conversation/provider state",
      "Use /undo to roll back state to previous checkpoint",
      "Use /session to display active session metadata & statistics",
      "Use /nodes to view distributed Erlang node cluster status",
      "Use /cb or /clipboard to copy latest #{name} response to system clipboard",
      "Use /clear to clear terminal output",
      "Use /exit or /quit to exit Yoke",
      "Press Ctrl+P to toggle permission mode, Ctrl+G to toggle sandbox, Ctrl+B to toggle the status bar, Ctrl+N to /continue, Ctrl+X to /compact"
    ]
  end

  @doc "Returns a random tip string from the /help tips list."
  def random_tip, do: Enum.random(tips())

  def banner do
    color = banner_color()
    version = Yoke.version()
    title_line = String.pad_trailing("  ✦ Yoke Agentic CLI (YOKE RAGE)  v#{version}", 78)

    """

    #{color}#{bold()}╭──────────────────────────────────────────────────────────────────────────────╮
    │#{title_line}│
    │  #{dim()}Actors • Hot-Code Reloading • Distributed Brain/Hands • Aliases • Snapshots#{reset()}#{color} │
    ╰──────────────────────────────────────────────────────────────────────────────╯#{reset()}
    """
  end

  def banner_color do
    env = System.get_env("YOKE_ENV")

    dev? =
      cond do
        env == "dev" -> true
        env == "prod" -> false
        Code.ensure_loaded?(Mix) -> Mix.env() == :dev
        true -> false
      end

    if dev? do
      Output.style(IO.ANSI.cyan())
    else
      Output.style(Output.style(IO.ANSI.light_magenta()))
    end
  end

  def help_menu do
    name = Yoke.Config.assistant_name()

    """

    #{bold()}#{cyan()}AVAILABLE SLASH COMMANDS & SHORTCUTS:#{reset()}
    #{dim()}─────────────────────────────────────────────────────────────────────────────#{reset()}
      #{cyan()}!command#{reset()}                 Execute shell command directly (e.g. !ls -la or !git status)
      #{cyan()}!!#{reset()}                      Flip into/out of pure console mode (plain shell passthrough, no #{name}/tooling)
      #{cyan()}/alias [list|show|add|rm|run]#{reset()} Manage or execute custom session command aliases (or /<alias>)
      #{cyan()}/audit [code|ux] [--root dir]#{reset()} Audit the project: strong parts, weaknesses, codebase & UX improvements
      #{cyan()}/bash [stats|export|clear]#{reset()} View bash command calls, counts, frequencies & export Ragex tool analogs
      #{cyan()}/btw [question]#{reset()}          Ask an unrelated side question in a temporary two-column overlay (no history pollution)
      #{cyan()}/cb#{reset()} or #{cyan()}/clipboard#{reset()}       Copy latest #{name} response to system clipboard (Markdown)
      #{cyan()}/checkpoint [label]#{reset()}     List snapshots; with a label, save conversation/provider state
      #{cyan()}/clear#{reset()}                  Clear terminal output
      #{cyan()}/commit <message>#{reset()}       Auto-commit staged workspace changes to git
      #{cyan()}/compact#{reset()}                Compress conversation context to save tokens (hotkey: Ctrl+X)
      #{cyan()}/continue [--force]#{reset()}     Continue an unfinished conversation after exit/error/interruption (hotkey: Ctrl+N)
      #{cyan()}/cost#{reset()}                   Display token usage and session cost statistics
      #{cyan()}/diff#{reset()}                   Show colorized git diff of workspace changes
      #{cyan()}/doctor#{reset()}                 Diagnose environment, provider, and toolchain readiness
      #{cyan()}/edit#{reset()}                   Compose a prompt in $EDITOR and send it
      #{cyan()}/endpoint [url]#{reset()}         Show or set the generation endpoint URL
      #{cyan()}/env#{reset()}                    Show relevant environment variables (secrets redacted)
      #{cyan()}/exit#{reset()} or #{cyan()}/quit#{reset()}            Exit Yoke
      #{cyan()}/explorer#{reset()}               Launch interactive TUI for exploring & managing .yoke configs, rules, skills, jobs & analytics
      #{cyan()}/export [format]#{reset()}        Export the session (lmml | lmmlz | json | markdown)
      #{cyan()}/git <args>#{reset()}             Run a git subcommand and show its output
      #{cyan()}/god [on|off|status]#{reset()}    Toggle God mode (auto-answer all model questions/confirmations)
      #{cyan()}/guide#{reset()} or #{cyan()}/docs#{reset()}        Display Getting Started & Customization Guide summary
      #{cyan()}/help [command]#{reset()}         Show command menu or detailed help (e.g. /help workflow)
      #{cyan()}/history [search <q>]#{reset()}    Show or search REPL input history
      #{cyan()}/import <path> [id]#{reset()}     Import an external session .lmml or JSON file into Yoke's session store
      #{cyan()}/integration#{reset()} or #{cyan()}/integrations [setup|add|auth|test|reload|disable]#{reset()} Manage external integrations (Figma, Google Drive, HTTP MCP, custom modules)
      #{cyan()}/jobs [kill <id>|kill all]#{reset()} List or kill background jobs
      #{cyan()}/lessons [add <text>]#{reset()}   View or record operational lessons learned in project/lessons.md
      #{cyan()}/lint [files]#{reset()}           Run the linter and offer to apply its fixes
      #{cyan()}/mcp [list|add|load]#{reset()}    Manage Model Context Protocol (MCP) servers and tools
      #{cyan()}/memory [diff|promote|reject|consolidate|stats]#{reset()}  Manage self-improvement memory & telemetry
      #{cyan()}/mode [local|remote|docker]#{reset()}  Set Hands execution target
      #{cyan()}/model#{reset()} or #{cyan()}/models#{reset()}        List available API models dynamically or switch model (/model <id>)
      #{cyan()}/nodes#{reset()}                  View distributed Erlang node cluster status
      #{cyan()}/permissions [auto|ask]#{reset()} Set tool execution safety mode
      #{cyan()}/plan [on|off|status|threshold <n>]#{reset()} Configure the plan-approval gate
      #{cyan()}/plugins [reload]#{reset()}       List tools or hot-reload plugins live without dropping state
      #{cyan()}/practices [add|learn|squeeze|edit]#{reset()} View, teach, or edit language good practices
      #{cyan()}/prboard#{reset()}                 Live PR review queue board (alias for /review queue)
      #{cyan()}/provider [local|local-qwen|deepseek]#{reset()} Select generation provider atomically; show local/remote status
      #{cyan()}/ragex#{reset()}                  Mount first-class Ragex code analysis & refactoring MCP tools (@../ragex)
      #{cyan()}/reset#{reset()}                  Reset conversation context, history, and clear screen
      #{cyan()}/resolve <issue> [--allow-ai]#{reset()} Investigate & resolve a GitHub issue (with AI-authorship gate, comment confirmation & PR)
      #{cyan()}/resume [id]#{reset()}            Resume a saved session (same as /session switch)
      #{cyan()}/review [queue|next|skip|patterns|<pr>]#{reset()} Interactive PR review, queue triage, atomic inline comments, living memory
      #{cyan()}/review_conversation [id]#{reset()} Review conversation history (current session or specific ID)
      #{cyan()}/rules [add|delete|toggle]#{reset()}  Manage prompt preamble rules in .yoke/rules.json
      #{cyan()}/sandbox [on|off]#{reset()}        Toggle workspace sandbox bounds
      #{cyan()}/scrap [note|clear]#{reset()}     Capture or view transient scratch notes in project/scrap.md
      #{cyan()}/session [list|switch|cleanup]#{reset()} Display metadata, list, switch, or prune sessions
      #{cyan()}/skill <name>#{reset()}            Execute a skill (back-compat alias for /skills <name>)
      #{cyan()}/skills [show|path|edit|new|<name>]#{reset()} List, inspect, scaffold, or execute skills
      #{cyan()}/spar [socratic|adversarial] <topic>#{reset()} Prompt Socratic or Adversarial sparring session with prior-art sweep
      #{cyan()}/stats#{reset()}                  Session analytics dashboard (tokens, cost, tools, jobs)
      #{cyan()}/subagent <prompt>#{reset()}      Spawn a background subagent worker for sub-tasks
      #{cyan()}/sweep <tokens>#{reset()}         Run multi-corpus prior-art search across workflow, reference, lessons, and vault
      #{cyan()}/undo#{reset()}                   Roll back state to previous checkpoint
      #{cyan()}/update#{reset()}                 Check GitHub for updates and self-update Yoke
      #{cyan()}/workflow [cmd]#{reset()}         Run customizable multi-step workflows (list|run|status|resume|abort|init)

    #{bold()}#{cyan()}HOTKEYS:#{reset()}
    #{dim()}─────────────────────────────────────────────────────────────────────────────#{reset()}
      #{cyan()}Ctrl+P#{reset()}                  Toggle permission mode (ask_confirm ⇄ auto_approve)
      #{cyan()}Ctrl+G#{reset()}                  Toggle workspace sandbox bounds on/off
      #{cyan()}Ctrl+B#{reset()}                  Toggle idle status bar mode (gauge ⇄ compact session line)
      #{cyan()}Ctrl+O#{reset()}                  Toggle tool call expansion mode (collapsed ⇄ expanded)
      #{cyan()}Ctrl+N#{reset()}                  Continue an unfinished conversation (/continue)
      #{cyan()}Ctrl+X#{reset()}                  Compress conversation context (/compact)
      #{cyan()}Ctrl+Q#{reset()}                  Interrupt #{name}'s current turn while it's responding (Ctrl+C kills the whole app instead)
    """
  end

  def getting_started_guide do
    """

    #{bold()}#{cyan()}DEEPSEEK HARNESS (Yoke) — GETTING STARTED & CUSTOMIZATION GUIDE#{reset()}
    #{dim()}─────────────────────────────────────────────────────────────────────────────#{reset()}

    #{cyan()}1. Core Architecture & Quickstart#{reset()}
       • Decoupled Brain (GenServer) and Hands (Executor) on BEAM/OTP.
       • REPL invocation: `yoke`, `yoke "prompt"`, `yoke -c <session_id>`.
       • `@file`, `@url`, `@error` inline context expansion.
       • List temporal snapshots with `/checkpoint`, save with `/checkpoint <label>`, restore conversation/provider state (not files) with `/undo`.

    #{cyan()}2. Teaching Yoke Language Practices (`.yoke/practices`)#{reset()}
       • Project-local (`.yoke/practices/<lang>.lmml`) & global (`~/.yoke/practices/<lang>.lmml`).
       • Learn idiomatic conventions from exemplary projects via `/practices teach <language>`.

    #{cyan()}3. Driving Workflows (`/workflow`)#{reset()}
       • Run multi-step engineering pipelines: `/workflow run elixir "task"`.
       • Non-clashing parallel execution using isolated Git worktrees under `.yoke/workflows/`.

    #{cyan()}4. Tuning Workflows for Your Team#{reset()}
       • Scaffold new workflow definitions: `/workflow init my-team-flow --from elixir`.
       • Edit step manifests in `.yoke/workflows/definitions/my-team-flow.json`.

    #{cyan()}5. Custom Elixir Plugins (`Plugin.Behaviour`)#{reset()}
       • Implement `Yoke.Plugin.Behaviour` in `.exs`/`.ex` files.
       • Hot-reload tools live using `/plugins reload` without clearing session memory.

    #{cyan()}6. Rules, Skills & Ragex MCP#{reset()}
       • Add scoped preambles with `/rules add <scope>:<rule>`.
       • Custom skills in `.yoke/skills/<name>/SKILL.md`.
       • Mount Ragex MCP (`/ragex`) for SCIP symbol navigation & AST search.

    #{cyan()}7. Iterative Tuning Cycle#{reset()}
       • Observe → Codify (`.yoke/practices`) → Automate (`.yoke/workflows`) → Replicate (Commit `.yoke/`).

    #{yellow()}Full detailed guide: docs/GETTING_STARTED_GUIDE.md#{reset()}
    """
  end

  def format_user_prompt(session_id, model) do
    "#{green()}#{bold()}user@#{session_id} [#{model}]> #{reset()}"
  end

  @doc """
  Sanitizes binary, chardata, or arbitrary terms into valid UTF-8, replacing
  any invalid byte sequences with the Unicode replacement character (U+FFFD).
  Safe against non-binary and malformed inputs.
  """
  def sanitize_utf8(data) when is_binary(data) do
    String.replace_invalid(data)
  end

  def sanitize_utf8(data) when is_list(data) do
    data |> IO.chardata_to_string() |> String.replace_invalid()
  rescue
    _ ->
      Enum.map_join(data, "", fn
        bin when is_binary(bin) -> String.replace_invalid(bin)
        other -> inspect(other)
      end)
  end

  def sanitize_utf8(nil), do: ""

  def sanitize_utf8(data) do
    data |> to_string() |> String.replace_invalid()
  rescue
    _ -> inspect(data)
  end

  def format_user_prompt_str(prompt_str) do
    "#{green()}#{bold()}#{sanitize_utf8(prompt_str)}#{reset()}"
  end

  @doc "Renders markdown text using Marcli library into styled ANSI terminal text."
  def format_markdown(text) when is_binary(text) do
    safe_text = sanitize_utf8(text)

    if MdexNif.available?() do
      Marcli.render(safe_text)
    else
      MarkdownFallback.render(safe_text)
    end
  rescue
    _ -> MarkdownFallback.render(sanitize_utf8(text))
  catch
    _kind, _reason -> MarkdownFallback.render(sanitize_utf8(text))
  end

  def format_markdown(text), do: inspect(text)

  @doc """
  Safely writes to an IO device (default `:stdio`), ensuring invalid UTF-8 byte
  sequences or invalid iodata constructs never cause `:io.put_chars` to raise
  an `ArgumentError` and crash the caller.
  """
  def safe_puts(device \\ :stdio, item) do
    IO.puts(device, sanitize_utf8(item))
  rescue
    _ in ArgumentError ->
      try do
        IO.puts(device, sanitize_utf8(item))
      rescue
        _ -> IO.binwrite(device, inspect(item) <> "\n")
      end
  catch
    _, _ ->
      try do
        IO.binwrite(device, inspect(item) <> "\n")
      rescue
        _ -> :ok
      end
  end

  @doc """
  Formats context window memory usage percentage and token cost gauge bar.

  `delta_tokens` (optional) is the token count consumed by the most recent
  turn and is rendered as a `(+N)` suffix next to the running total. As
  usage climbs toward the context limit, the gauge escalates from green to
  yellow to bold red, and finally to a bold+blinking `/compact` warning hint
  near the recommended compaction threshold (terminal blink support varies).
  """
  def format_context_gauge(
        total_tokens,
        max_tokens \\ nil,
        cost_usd \\ 0.0,
        delta_tokens \\ 0,
        serving_processes \\ nil
      ) do
    max_tokens = max_tokens || Yoke.Config.default_config_value("max_context_tokens")
    pct = min(100, round(total_tokens / max(max_tokens, 1) * 100))
    bar_width = 14
    filled = round(pct / 100 * bar_width)
    empty = bar_width - filled

    bar =
      String.duplicate("━", filled) <>
        String.duplicate("╸", if(empty > 0, do: 1, else: 0)) <>
        String.duplicate("─", max(0, empty - 1))

    {color, emphasis, hint} =
      cond do
        pct >= 90 -> {red(), bold() <> blink(), "  󰀦 /compact strongly recommended"}
        pct >= 75 -> {red(), bold(), "  󰀦 /compact recommended"}
        pct >= 50 -> {yellow(), "", ""}
        true -> {cyan(), "", ""}
      end

    cost_str = :erlang.float_to_binary(cost_usd, [{:decimals, 4}])

    delta_str =
      if is_integer(delta_tokens) and delta_tokens > 0 do
        " #{green()}(+#{delta_tokens})#{reset()}"
      else
        ""
      end

    proc_count =
      cond do
        is_integer(serving_processes) -> serving_processes
        is_binary(serving_processes) -> serving_processes
        true -> length(Process.list())
      end

    "#{color}#{emphasis}#{bar} #{pct}%#{reset()} " <>
      "#{dim()}• #{total_tokens}/#{max_tokens} tokens#{reset()}#{delta_str}#{dim()} • $#{cost_str} • ⚡ #{proc_count} procs#{reset()}" <>
      "#{color}#{bold()}#{hint}#{reset()}"
  end

  def format_agent_response(%{content: content} = map) do
    reasoning = Map.get(map, :reasoning_content) || Map.get(map, "reasoning_content")

    if is_binary(reasoning) and String.trim(reasoning) != "" do
      format_reasoning(reasoning) <> "\n\n" <> format_agent_response(content)
    else
      format_agent_response(content)
    end
  end

  def format_agent_response(content) when is_binary(content) do
    safe_content = String.replace_invalid(content)
    rendered = format_markdown(safe_content)

    header =
      "#{cyan()}#{bold()}Yoke >#{reset()} #{dim()}─────────────────────────────────────────────────#{reset()}"

    "\n#{header}\n\n#{rendered}\n"
  end

  def format_agent_response(content) do
    format_agent_response(to_string(content))
  rescue
    _ -> inspect(content)
  end

  @doc """
  Formats reasoning / chain-of-thought model output as Marcli-rendered Markdown,
  with yellow default text (or configured reasoning color), ensuring all lines
  start at the beginning of the line with CRLF.
  """
  def format_reasoning(content, opts \\ [])

  def format_reasoning(content, opts) when is_binary(content) do
    clean_raw = sanitize_utf8(content) |> String.trim()

    if clean_raw == "" do
      ""
    else
      {header_title, body_text} = extract_reasoning_title_and_body(clean_raw, opts)

      clean_body =
        body_text
        |> String.trim()
        |> String.trim_leading("“")
        |> String.trim_trailing("”")
        |> String.trim()

      if clean_body == "" do
        ""
      else
        title = clean_title(header_title)
        cwd = Keyword.get(opts, :cwd, ".")
        color_name = Keyword.get(opts, :color) || Yoke.Config.reasoning_color(cwd)
        color = ansi_color(color_name)

        header = "#{color}#{bold()}● [#{title}]#{reset()}"

        formatted_body = render_reasoning_markdown(clean_body, color)

        header <> "\r\n" <> formatted_body
      end
    end
  end

  def format_reasoning(nil, _opts), do: ""

  def format_reasoning(content, opts) do
    format_reasoning(to_string(content), opts)
  rescue
    _ -> inspect(content)
  end

  defp render_reasoning_markdown(clean_body, color) do
    rendered =
      if MdexNif.available?() do
        theme = %Marcli.Theme{Marcli.Theme.default() | reset: reset() <> color}

        clean_body
        |> Marcli.render(theme: theme, newline: "\r\n")
        |> String.replace(~r/(?<!\r)\n/, "\r\n")
        |> String.trim_trailing("\r\n")
      else
        clean_body
        |> sanitize_utf8()
        |> MarkdownFallback.render(newline: "\r\n", base_color: color)
        |> String.trim_trailing("\r\n")
      end

    color <> rendered <> reset()
  rescue
    _ ->
      safe = sanitize_utf8(clean_body) |> String.replace(~r/(?<!\r)\n/, "\r\n")
      color <> safe <> reset()
  catch
    _kind, _reason ->
      safe = sanitize_utf8(clean_body) |> String.replace(~r/(?<!\r)\n/, "\r\n")
      color <> safe <> reset()
  end

  defp extract_reasoning_title_and_body(clean_raw, opts) do
    case Regex.run(~r/^\s*\[(.*?)\]\s*\r?\n(.*)$/s, clean_raw) do
      [_, header_title, rest] ->
        title = Keyword.get(opts, :title, header_title)
        {title, rest}

      _ ->
        title =
          Keyword.get(opts, :title) || default_reasoning_title(Keyword.get(opts, :model, ""))

        {title, clean_raw}
    end
  end

  defp clean_title(title) do
    title
    |> String.trim()
    |> String.trim_leading("[")
    |> String.trim_trailing("]")
  end

  defp default_reasoning_title(model) when is_binary(model) do
    down = String.downcase(model)

    cond do
      down == "" ->
        "DeepSeek-R1 Reasoning"

      String.contains?(down, "r1") or String.contains?(down, "deepseek-reasoner") ->
        "DeepSeek-R1 Reasoning"

      String.contains?(down, "deepseek") ->
        "DeepSeek Reasoning"

      true ->
        "#{model} Reasoning"
    end
  end

  defp default_reasoning_title(_), do: "DeepSeek-R1 Reasoning"

  @doc """
  Resolves a color name string or atom into its ANSI escape sequence.
  Supported: yellow (default), cyan, green, magenta, red, blue, gray/grey/light_black,
  white, light_yellow, light_cyan, light_green, light_magenta, light_red, light_blue, etc.
  """
  def ansi_color(color_name) when is_binary(color_name) or is_atom(color_name) do
    case color_name |> to_string() |> String.downcase() |> String.trim() do
      "yellow" -> yellow()
      "light_yellow" -> Output.style(IO.ANSI.light_yellow())
      "cyan" -> cyan()
      "light_cyan" -> Output.style(IO.ANSI.light_cyan())
      "green" -> green()
      "light_green" -> Output.style(IO.ANSI.light_green())
      "magenta" -> magenta()
      "light_magenta" -> Output.style(IO.ANSI.light_magenta())
      "purple" -> magenta()
      "red" -> red()
      "light_red" -> Output.style(IO.ANSI.light_red())
      "blue" -> blue()
      "light_blue" -> Output.style(IO.ANSI.light_blue())
      "gray" -> gray()
      "grey" -> gray()
      "light_black" -> gray()
      "white" -> Output.style(IO.ANSI.white())
      "light_white" -> Output.style(IO.ANSI.light_white())
      "dim" -> dim()
      "bright" -> bold()
      "bold" -> bold()
      _ -> yellow()
    end
  end

  def ansi_color(_), do: yellow()

  @doc "Returns the current terminal column width safely."
  def terminal_columns do
    case :io.columns() do
      {:ok, c} when is_integer(c) and c > 10 -> c
      _ -> 120
    end
  end

  def format_error(msg) do
    "#{red()}#{bold()}●#{reset()} #{sanitize_utf8(msg)}"
  end

  def format_success(msg) do
    "#{green()}#{bold()}●#{reset()} #{sanitize_utf8(msg)}"
  end

  def format_info(msg) do
    "#{cyan()}#{bold()}●#{reset()} #{sanitize_utf8(msg)}"
  end

  def format_warning(msg) do
    "#{yellow()}#{bold()}●#{reset()} #{sanitize_utf8(msg)}"
  end

  @doc """
  Computes a string's terminal display width, in columns.

  Delegates to `Yoke.CLI.Output.display_width/1`, which in `:tty` mode strips
  ANSI escape/cursor-control sequences (zero width) and sums each remaining
  grapheme's rendered width -- 1 column for ordinary characters, 2 columns for
  East-Asian-Wide/Fullwidth code points and the common emoji blocks, matching
  how virtually every terminal emulator actually renders them -- and in
  `:plain` mode returns a plain grapheme count.

  Safely sanitizes invalid UTF-8 byte sequences upfront and falls back to
  0 on non-binary/nil inputs or unexpected errors.
  """
  def display_width(str) when is_binary(str) do
    Output.display_width(str)
  rescue
    _ -> 0
  end

  def display_width(_), do: 0

  # A grapheme cluster's rendered width is the width of its base (first)
  # code point -- combining marks, variation selectors, and any other code
  # points that follow within the same cluster render as zero-width
  # modifiers of that base character. The width algorithm lives in
  # `Yoke.CLI.Output` so the two modules can never disagree (and so
  # `Output.display_width/1` never has to call back into this module).
  @doc false
  def grapheme_width(grapheme), do: Output.grapheme_width(grapheme)

  # Approximates POSIX `wcwidth(3)` -- see `Yoke.CLI.Output.codepoint_width/1`.
  @doc false
  def codepoint_width(cp), do: Output.codepoint_width(cp)

  @doc "Copies a markdown text payload to the OS clipboard."
  def copy_to_clipboard(text) when is_binary(text) do
    safe_text = sanitize_utf8(text)

    cmd_info =
      cond do
        wl = System.find_executable("wl-copy") -> {wl, []}
        xc = System.find_executable("xclip") -> {xc, ["-selection", "clipboard"]}
        xs = System.find_executable("xsel") -> {xs, ["--clipboard", "--input"]}
        pb = System.find_executable("pbcopy") -> {pb, []}
        cl = System.find_executable("clip.exe") || System.find_executable("clip") -> {cl, []}
        true -> nil
      end

    case cmd_info do
      {exec_path, args} ->
        try do
          port = Port.open({:spawn_executable, exec_path}, [:binary, args: args])
          Port.command(port, safe_text)
          Port.close(port)
          :ok
        rescue
          e -> {:error, "Failed to copy to clipboard: #{Exception.message(e)}"}
        end

      nil ->
        {:error, "No system clipboard utility found (install xclip, wl-copy, xsel, or pbcopy)."}
    end
  end

  def copy_to_clipboard(text), do: copy_to_clipboard(sanitize_utf8(text))

  @doc """
  Renders comprehensive help menu for Pull Request and Code Review commands.
  """
  def review_help do
    """

    #{bold()}#{cyan()}YOKE PULL REQUEST & CODE REVIEW SUBSYSTEM (/review, /prboard):#{reset()}
    #{dim()}─────────────────────────────────────────────────────────────────────────────#{reset()}

    #{bold()}Commands:#{reset()}
      #{cyan()}/review [<base> [head] | <pr_num>] [flags]#{reset()}
          Start conversational code review for branch range or GitHub pull request.
          Interactively triage findings with #{bold()}[i] Include#{reset()}, #{bold()}[e] Edit#{reset()}, and #{bold()}[d] Drop#{reset()}.
          Posts atomically via GitHub API with inline diff comments and committable suggestions.
          Flags (override `.yoke/config.json` defaults for one run):
            #{dim()}--[no-]endorsements#{reset()}        Post positive observations without affecting verdict (default: yes)
            #{dim()}--[no-]summary#{reset()}             Post top-level summary comment when findings exist (default: no; always posted when clean)
            #{dim()}--[no-]robot-instructions#{reset()}  Include Recommended Fix Prompt for AI agents in summary (default: no)
            #{dim()}--[no-]inline#{reset()}              Post findings as inline diff comments (default: yes)
            #{dim()}--poster-name <name>#{reset()}       Override header name in summary comment (GitHub actor stays your `gh` token)
            #{dim()}--poster-icon <icon>#{reset()}       Override header icon in summary comment (default: 🪢)

      #{cyan()}/prboard#{reset()} or #{cyan()}/review queue#{reset()}
          Display live Pull Request review queue board:
          - Shows visible vs. hidden PRs (drafts, author, approvals, CI status).
          - Categorizes by review readiness (#{yellow()}re-review#{reset()}, #{cyan()}new#{reset()}, #{dim()}waiting on author#{reset()}).
          - Highlights suggested next PR to review.

      #{cyan()}/review next#{reset()}
          Auto-advance and begin reviewing the top recommended PR in the review queue.

      #{cyan()}/review skip <pr_num>#{reset()}
          Commit-pinned skip: hides PR from review queue until author pushes new commits.

      #{cyan()}/review unskip <pr_num>#{reset()}
          Restores previously skipped PR to the active review queue.

      #{cyan()}/review patterns#{reset()}
          Inspect living codebase review memory (#{dim()}.yoke/review_patterns.md#{reset()}).
          Patterns with #{red()}[MANDATORY Seen: 3+]#{reset()} are automatically enforced as tripwires.

      #{cyan()}/cr [<base> [head] | <pr_num>]#{reset()}
          Exact alias of /review, including numeric PR targets and explicit head revisions.
          Defaults to committed changes from the configured base to HEAD; workspace edits are excluded.
          Empty or oversized diffs stop without a model request. PR commits are fetched and pinned.
          Reviews use fresh context and read-only tools at the reviewed head, never a stale checkout.
          Posting is opt-in for explicit PR reviews and checks that base/head commits have not changed.

    #{bold()}Design & Review Standards:#{reset()}
      • #{bold()}Human-in-the-loop:#{reset()} Claude/DeepSeek proposes; engineer decides every comment.
      • #{bold()}Atomic Reviews:#{reset()} Requests changes when accepted issues remain.
        Clean or endorsement-only results say "Code review: Approved" in a regular review comment,
        without submitting a formal PR approval or satisfying merge-approval requirements.
        Posting is opt-in, with right-side diff comments and committable ```suggestion blocks in a single call.
        Severity uses red (high), yellow (medium), and blue (low/info) circles.
        The main review is brief; finding details appear only inline, or once in off-diff observations.
      • #{bold()}Self-Critique:#{reset()} 10-point checklist filtering false flags, bikeshedding, and linters.
      • #{bold()}Typography:#{reset()} Enforces real em dashes (—) and proper typographic quotes (“ ” and ‘ ’).
      • #{bold()}Endorsements:#{reset()} Optional plain-text praise is separate from issues and never becomes a fix request.
    """
  end
end
