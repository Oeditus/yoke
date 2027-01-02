defmodule Yoke.Config do
  @moduledoc """
  Manages persistent configuration (~/.yoke/config.json) and project rules (.yokerules, .yoke/rules.md).
  """

  @default_config %{
    "assistant_name" => "Robby Ott",
    "model" => "deepseek-flash",
    "endpoint" => "https://api.deepseek.com/chat/completions",
    # "auto_approve" | "ask_confirm"
    "permission_mode" => "ask_confirm",
    # Per-tool overrides: e.g. %{"bash" => "confirm", "read_file" => "allow"}
    "grepex_enabled" => false,
    "tool_permissions" => %{},
    "sandbox_workspace" => false,
    "temperature" => 0.7,
    "system_prompt_addon" => "",
    "mcp_servers" => %{},
    "integrations" => %{},
    "prompt_style" => "starship",
    "enable_autosuggestions" => true,
    "enable_syntax_highlighting" => true,
    "enable_context_gauge" => true,
    "enable_file_picker" => true,
    "enable_code_highlighting" => true,
    # Terminal alarm bell (`\a`) and OS-independent desktop notifications when
    # user input is needed or a run completes. Toggle via `/config toggle enable_bell`
    # or `/config toggle enable_notifications`.
    "enable_bell" => true,
    "enable_notifications" => true,
    # Thresholds above which a pasted clipboard fragment collapses into a
    # compact "📋 [N lines]" / "📋 [N chars]" placeholder chip in the CLI
    # line editor instead of being inserted as plain inline text.
    # Defaults: up to 3 lines (so 4+ lines collapse) and up to 1000 chars.
    "paste_inline_max_lines" => 3,
    "paste_inline_max_chars" => 1000,
    # Switches the idle status bar's toggleable segment from the token/cost
    # gauge to a compact "id + message count" line (toggle: Ctrl+B or
    # `/config toggle compact_status_bar`).
    "compact_status_bar" => false,
    # Assumed model context window size (tokens) used by the status bar's
    # usage gauge. Override per-workspace if DeepSeek's limits change.
    "max_context_tokens" => 64_000,
    # Maximum number of tokens to request per API completion call (sent as
    # the `max_tokens` field on each DeepSeek chat-completions request). This
    # bounds the length of a single model response. It is configurable so
    # users can tune it per model/provider; set it to `null` to omit the
    # parameter and let the provider apply its own default. Override globally
    # in ~/.yoke/config.json (or per workspace in .yoke/config.json).
    "max_tokens" => nil,
    # Cumulative provider retry budget (issue #22). The HTTP client and the
    # agent harness used to retry independently, so one user turn could issue
    # up to 12 attempts while reporting two unrelated counters. These settings
    # bound a single turn across both layers:
    # - api_retry_max_attempts: total provider attempts per turn (default 6)
    # - api_retry_total_timeout_ms: cumulative wall-clock limit (default 120s)
    # - api_retry_max_backoff_ms: ceiling on exponential backoff (default 8s)
    # - api_retry_identical_failure_limit: stop after N identical consecutive
    #   failures instead of burning the rest of the budget (default 2)
    "api_retry_max_attempts" => 6,
    "api_retry_total_timeout_ms" => 120_000,
    "api_retry_max_backoff_ms" => 8_000,
    "api_retry_identical_failure_limit" => 2,
    # Default local session token budget (prompt + completion). Exceeding this
    # limit aborts the turn fail-closed. Set to `null` (or `YOKE_TOKEN_BUDGET=unlimited`)
    # for unlimited.
    "token_budget" => 100_000_000,
    # Per-request HTTP receive timeout for chat completions (ms). Override via
    # `chat_receive_timeout_ms` in config or `YOKE_CHAT_RECEIVE_TIMEOUT_MS`.
    "chat_receive_timeout_ms" => 300_000,
    # Default per-tool timeout for `yoke lint` (ms). Override via
    # `lint_timeout_ms` in config, `YOKE_LINT_TIMEOUT_MS`, or `--timeout`.
    "lint_timeout_ms" => 300_000,
    # Maximum bytes read when expanding external URLs in context.
    "max_url_bytes" => 300_000,
    # Model pricing, expressed as USD per 1,000,000 tokens, used to compute
    # the estimated session cost shown by the status bar gauge, /cost, and
    # /stats. Defaults to 100,000,000 tokens per 1 USD ($0.01/1M for both
    # prompt and completion tokens). Override globally in ~/.yoke/config.json
    # (or per workspace in .yoke/config.json) when you use a different
    # model/provider so the reported cost reflects your actual per-million price.
    "price_per_million_prompt_tokens" => 0.01,
    "price_per_million_completion_tokens" => 0.01,
    # Maximum number of consecutive tool-calling turns a single agent loop
    # will run before pausing to ask the user whether to continue. Override
    # per-workspace (or globally) by adding "max_tool_depth": <n> to
    # .yoke/config.json (or ~/.yoke/config.json).
    "max_tool_depth" => 1000,
    # These enforce the built-in "plan -> approve -> execute" gate for
    # non-trivial tasks. The gate is default-ON: once a task requires more
    # than `plan_gate_threshold` modifying tool calls, Yoke pauses to present
    # a plan and require explicit approval before proceeding. Override by
    # adding "plan_gate_enabled": <bool> / "plan_gate_threshold": <n> to
    # .yoke/config.json (or ~/.yoke/config.json).
    "plan_gate_enabled" => true,
    "plan_gate_threshold" => 2,
    # Repeating tool loop detection: identifies periodic tool cycles (e.g. A -> B -> A -> B)
    # and automatically injects an interruption directive before wasting turns and tokens.
    "loop_detection_enabled" => true,
    "max_cycle_period" => 4,
    # A tool-free assistant message that only announces the next action
    # ("Let me implement the method now") leaves the requested work undone.
    # When enabled, the harness answers with a short continuation notice and
    # lets the model act instead of returning the unfinished turn to the user.
    # Bounded to two consecutive notices per turn. Disable by adding
    # "narrate_continuation_enabled": false to .yoke/config.json.
    "narrate_continuation_enabled" => true,
    # Explicit questions (opt-out): when enabled, the assistant is instructed to
    # restate unresolved tensions, ambiguities, design trade-offs, and implicit
    # questions as explicit questions via `ask_question` instead of stating them
    # in plain text, and the harness nudges tool-free responses that still contain
    # implicit questions to invoke `ask_question`. Opt out by setting
    # "explicit_questions_enabled": false in .yoke/config.json (or via
    # `/config toggle explicit_questions_enabled`).
    "explicit_questions_enabled" => true,
    # God mode switcher: when enabled, all questions and confirmations are
    # automatically answered without user interaction. Default: false.
    "god_mode" => false,
    # Reasoning output ANSI color ("yellow", "cyan", "green", "magenta", "blue", "red", "gray", "white", etc.)
    "reasoning_color" => "gray",
    # Default base branch used for code reviews and comparisons (/cr, /review) when not specified.
    # When unset or nil, Yoke probes for "main" first and falls back to "master".
    "default_branch" => nil,
    # Explicit list of programming languages used in the project (e.g. ["elixir"]).
    # When set (non-empty list or string), only practices for these languages are exposed to the model as constraints.
    # When nil or empty, languages are automatically detected from workspace files.
    "languages" => nil,
    # Reusable session command aliases (name => command | commands | definition)
    "aliases" => %{},
    # Auto-update: periodically checks GitHub Releases for new Yoke releases on startup.
    "auto_update" => true,
    # Interval in seconds between update checks (default: 86400 = 24 hours).
    "update_check_interval" => 86_400,
    # /review GitHub posting tuning options:
    # - review_post_endorsements: include "👍" / endorsement findings when posting (does not affect verdict)
    # - review_post_summary: post a top-level summary comment even when findings are present (always posted when clean)
    # - review_robot_instructions: include Recommended Fix Prompt for AI agents inside the summary comment
    # - review_post_inline_comments: post findings as inline diff comments (when false, all go to the review body)
    # - review_poster_name: override header name in posted review summary (nil falls back to assistant_name)
    # - review_poster_icon: override header icon in posted review summary (default "🪢", "" for none)
    "review_post_endorsements" => true,
    "review_post_summary" => false,
    "review_robot_instructions" => false,
    "review_post_inline_comments" => true,
    "review_poster_name" => nil,
    "review_poster_icon" => "\u{1FAA2}",
    # Run Elixir language plugins (oeditus_credo, propwise, credo) on diffs during
    # code reviews and project audits. Set to false (or pass --no-elixir-plugins) to opt out.
    "elixir_plugins" => true,
    # Hard-block raw shell commands that have dedicated Ragex / Yoke tool analogs
    # (sed, awk, cat, head, tail, grep, rg, ag, find, ls, tree, wc, etc.) when invoked
    # directly (or after `cd <dir> &&`) through the LLM `bash` tool. Legitimate build/test
    # pipelines such as `mix test | tail -n 30` remain allowed. Set to false to opt out.
    "enforce_bash_analogs" => true,
    # Allow `/resolve` to work on GitHub issues detected as AI-assistant-authored
    # without passing `--allow-ai`. When false (default), AI-authored issues are
    # closed as "not planned" with a comment requesting a human rewrite.
    "allow_ai" => false,
    # Validate final assistant responses (fenced code blocks) against the
    # project's active language good practices before returning to the user.
    # Bounded to one repair nudge per turn. Set to false to opt out.
    "practices_validation_enabled" => true
  }

  @doc "Returns the configured project languages list or nil if auto-detection should be used."
  def languages(cwd \\ ".") do
    cfg = load_config(cwd)

    case Map.get(cfg, "languages") do
      langs when is_list(langs) ->
        langs
        |> Enum.map(&to_string/1)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      lang when is_binary(lang) and lang != "" ->
        [String.trim(lang)]

      _ ->
        nil
    end
  end

  @doc "Returns the configured assistant name, defaulting to 'Robby Ott'."
  def assistant_name(cwd \\ ".") do
    case Application.get_env(:yoke, :assistant_name) do
      name when is_binary(name) and name != "" and name != "Robby Ott" ->
        name

      app_name ->
        cfg = load_config(cwd)

        case Map.get(cfg, "assistant_name") do
          name when is_binary(name) and name != "" and name != "Robby Ott" ->
            name

          _ ->
            if is_binary(app_name) and app_name != "", do: app_name, else: "Robby Ott"
        end
    end
  end

  @doc "Sets the global assistant name."
  def set_assistant_name(name) when is_binary(name) do
    Application.put_env(:yoke, :assistant_name, name)
  end

  @doc "Returns resolved `/review` posting & formatting options for `cwd`."
  def review_options(cwd \\ ".") do
    cfg = load_config(cwd)

    [
      post_endorsements: boolean_opt(cfg, "review_post_endorsements", true),
      post_summary: boolean_opt(cfg, "review_post_summary", false),
      robot_instructions: boolean_opt(cfg, "review_robot_instructions", false),
      post_inline_comments: boolean_opt(cfg, "review_post_inline_comments", true),
      poster_name: nonblank_string(Map.get(cfg, "review_poster_name")),
      poster_icon: poster_icon_opt(cfg, "review_poster_icon", "\u{1FAA2}")
    ]
  end

  defp boolean_opt(cfg, key, default) do
    case Map.get(cfg, key) do
      val when is_boolean(val) -> val
      _ -> default
    end
  end

  defp nonblank_string(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp nonblank_string(_), do: nil

  defp poster_icon_opt(cfg, key, default) do
    case Map.fetch(cfg, key) do
      {:ok, nil} -> ""
      {:ok, val} when is_binary(val) -> String.trim(val)
      _ -> default
    end
  end

  @doc """
  Returns true if God mode is enabled (auto-answering all model questions and confirmations).

  Reads `Application.get_env(:yoke, :god_mode)` first, then the config files.
  There is deliberately no `MIX_ENV=test` default here: a production module that
  auto-approves every permission decision under test would make a test that
  forgets to disable it pass silently, which is the worst failure mode for a
  permission gate. `test/test_helper.exs` sets the application env explicitly
  instead, so the default is visible and overridable in one place.
  """
  def god_mode?(cwd \\ ".") do
    case Application.get_env(:yoke, :god_mode) do
      b when is_boolean(b) ->
        b

      _ ->
        cfg = load_config(cwd)
        Map.get(cfg, "god_mode", false) or Map.get(cfg, "god_mode_enabled", false)
    end
  end

  @doc "Returns the configured reasoning color (e.g. 'yellow', 'cyan', 'magenta'). Defaults to 'yellow'."
  def reasoning_color(cwd \\ ".") do
    case Application.get_env(:yoke, :reasoning_color) do
      c when is_binary(c) and c != "" ->
        c

      _ ->
        cfg = load_config(cwd)
        Map.get(cfg, "reasoning_color") || Map.get(cfg, "reasoning_colour") || "gray"
    end
  end

  @doc "Returns the configured default base branch for code reviews and comparisons, or nil if unset."
  def default_branch(cwd \\ ".") do
    case Application.get_env(:yoke, :default_branch) do
      b when is_binary(b) and b != "" ->
        b

      _ ->
        cfg = load_config(cwd)

        case Map.get(cfg, "default_branch") do
          b when is_binary(b) and b != "" -> String.trim(b)
          _ -> nil
        end
    end
  end

  @doc "Sets the default branch in Application env."
  def set_default_branch(branch) when is_binary(branch) do
    Application.put_env(:yoke, :default_branch, branch)
  end

  @doc "Returns true when explicit question enforcement is enabled (default: true, opt-out)."
  @spec explicit_questions_enabled?(String.t()) :: boolean()
  def explicit_questions_enabled?(cwd \\ ".") do
    boolean_opt(load_config(cwd), "explicit_questions_enabled", true)
  end

  @doc "Returns true when final-response language practice validation is enabled (default: true, opt-out)."
  @spec practices_validation_enabled?(String.t()) :: boolean()
  def practices_validation_enabled?(cwd \\ ".") do
    case Application.get_env(:yoke, :practices_validation_enabled) do
      val when is_boolean(val) -> val
      _ -> boolean_opt(load_config(cwd), "practices_validation_enabled", true)
    end
  end

  @doc """
  Returns true when runtime enforcement of dedicated Ragex / Yoke tool analogs
  over raw bash commands (`sed`, `cat`, `grep`, `find`, `ls`, etc.) is enabled.
  Default: `true` (opt-out via `"enforce_bash_analogs": false` in config or
  `Application.put_env(:yoke, :enforce_bash_analogs, false)`).
  """
  @spec enforce_bash_analogs?(String.t()) :: boolean()
  def enforce_bash_analogs?(cwd \\ ".") do
    case Application.get_env(:yoke, :enforce_bash_analogs) do
      val when is_boolean(val) -> val
      _ -> boolean_opt(load_config(cwd), "enforce_bash_analogs", true)
    end
  end

  @doc """
  Returns true when `/resolve` is allowed to proceed on GitHub issues detected
  as authored by an AI assistant without the `--allow-ai` flag.

  Checks `Application.get_env(:yoke, :allow_ai)` first, then returns `true` if
  `"allow_ai": true` is set in either the workspace-local config
  (`.yoke/config.json`) or the system-wide config (`~/.yoke/config.json`).
  Defaults to `false`.
  """
  @spec allow_ai?(String.t()) :: boolean()
  def allow_ai?(cwd \\ ".") do
    case Application.get_env(:yoke, :allow_ai) do
      val when is_boolean(val) ->
        val

      _ ->
        global_cfg = read_json_config(global_config_path())
        local_cfg = read_json_config(local_config_path(cwd || "."))
        Map.get(global_cfg, "allow_ai") == true or Map.get(local_cfg, "allow_ai") == true
    end
  end

  @env_overrides %{
    "YOKE_TOKEN_BUDGET" => {:nullable_int, "token_budget"},
    "YOKE_MAX_TOKENS" => {:nullable_int, "max_tokens"},
    "YOKE_MAX_CONTEXT_TOKENS" => {:int, "max_context_tokens"},
    "YOKE_MAX_TOOL_DEPTH" => {:int, "max_tool_depth"},
    "YOKE_PRICE_PER_MILLION_PROMPT_TOKENS" => {:float, "price_per_million_prompt_tokens"},
    "YOKE_PRICE_PER_MILLION_COMPLETION_TOKENS" => {:float, "price_per_million_completion_tokens"},
    "YOKE_API_RETRY_MAX_ATTEMPTS" => {:int, "api_retry_max_attempts"},
    "YOKE_API_RETRY_TOTAL_TIMEOUT_MS" => {:int, "api_retry_total_timeout_ms"},
    "YOKE_API_RETRY_MAX_BACKOFF_MS" => {:int, "api_retry_max_backoff_ms"},
    "YOKE_API_RETRY_IDENTICAL_FAILURE_LIMIT" => {:int, "api_retry_identical_failure_limit"},
    "YOKE_CHAT_RECEIVE_TIMEOUT_MS" => {:int, "chat_receive_timeout_ms"},
    "YOKE_LINT_TIMEOUT_MS" => {:int, "lint_timeout_ms"},
    "YOKE_MAX_URL_BYTES" => {:int, "max_url_bytes"}
  }

  @doc """
  Returns the built-in default configuration map, merged with any
  `Application.get_env(:yoke, :config_defaults)` overrides.
  """
  @spec defaults() :: map()
  def defaults do
    case Application.get_env(:yoke, :config_defaults) do
      overrides when is_map(overrides) ->
        normalized = Map.new(overrides, fn {k, v} -> {to_string(k), v} end)
        Map.merge(@default_config, normalized)

      _ ->
        @default_config
    end
  end

  @doc "Returns the built-in default value for a configuration key."
  def default_config_value(key), do: Map.get(defaults(), key)

  @doc "Reads and decodes a JSON config file, returning `%{}` when absent or malformed."
  def read_json_file(path), do: read_json_config(path)

  @doc "Loads combined configuration (defaults + global + workspace override + env overrides)."
  def load_config(cwd \\ ".") do
    global_cfg = read_json_config(global_config_path())
    local_cfg = read_json_config(local_config_path(cwd || "."))

    merged_cfg = Map.merge(global_cfg, local_cfg)

    # Migrate legacy default model "deepseek-chat" to "deepseek-flash"
    merged_cfg =
      case Map.get(merged_cfg, "model") do
        "deepseek-chat" -> Map.put(merged_cfg, "model", "deepseek-flash")
        _ -> merged_cfg
      end

    global_perms = Map.get(global_cfg, "tool_permissions", %{})
    local_perms = Map.get(local_cfg, "tool_permissions", %{})
    combined_perms = Map.merge(global_perms, local_perms)

    global_mcp = Map.get(global_cfg, "mcp_servers", %{})
    local_mcp = Map.get(local_cfg, "mcp_servers", %{})
    combined_mcp = merge_named_maps(global_mcp, local_mcp)

    global_integrations = Map.get(global_cfg, "integrations", %{})
    local_integrations = Map.get(local_cfg, "integrations", %{})
    combined_integrations = merge_integration_maps(global_integrations, local_integrations)

    defaults()
    |> Map.merge(merged_cfg)
    |> Map.merge(env_config_overrides())
    # Project files cannot opt a user into experimental discovery.
    |> Map.put("grepex_enabled", global_cfg["grepex_enabled"] === true)
    |> Map.put("tool_permissions", combined_perms)
    |> Map.put("mcp_servers", combined_mcp)
    |> Map.put("integrations", combined_integrations)
  end

  defp env_config_overrides do
    Enum.reduce(@env_overrides, %{}, fn {var, {type, key}}, acc ->
      case System.get_env(var) do
        nil ->
          acc

        "" ->
          acc

        raw ->
          case parse_env_value(type, raw) do
            {:ok, value} -> Map.put(acc, key, value)
            :error -> acc
          end
      end
    end)
  end

  defp parse_env_value(:nullable_int, raw) do
    trimmed = String.trim(raw)

    if String.downcase(trimmed) in ["null", "none", "unlimited"] do
      {:ok, nil}
    else
      parse_env_value(:int, trimmed)
    end
  end

  defp parse_env_value(:int, raw) do
    case Integer.parse(String.trim(raw)) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_env_value(:float, raw) do
    case Float.parse(String.trim(raw)) do
      {f, ""} when f >= 0 -> {:ok, f}
      _ -> :error
    end
  end

  defp merge_named_maps(global, local) when is_map(global) and is_map(local),
    do: Map.merge(global, local)

  defp merge_named_maps(global, _) when is_map(global), do: global
  defp merge_named_maps(_, local) when is_map(local), do: local
  defp merge_named_maps(_, _), do: %{}

  defp merge_integration_maps(global, local) when is_map(global) and is_map(local) do
    Map.merge(global, local, fn _id, g_entry, l_entry ->
      merge_integration_entry(g_entry, l_entry)
    end)
  end

  defp merge_integration_maps(global, _) when is_map(global), do: global
  defp merge_integration_maps(_, local) when is_map(local), do: local
  defp merge_integration_maps(_, _), do: %{}

  defp merge_integration_entry(g_entry, l_entry) when is_map(g_entry) and is_map(l_entry) do
    merged = Map.merge(g_entry, l_entry)

    merged
    |> deep_merge_submap("credentials", g_entry, l_entry)
    |> deep_merge_submap("options", g_entry, l_entry)
    |> deep_merge_submap("headers", g_entry, l_entry)
  end

  defp merge_integration_entry(_g_entry, l_entry), do: l_entry

  defp deep_merge_submap(acc, key, g_entry, l_entry) do
    case {Map.get(g_entry, key), Map.get(l_entry, key)} do
      {g, l} when is_map(g) and is_map(l) -> Map.put(acc, key, Map.merge(g, l))
      _ -> acc
    end
  end

  @doc "Discovers project rule files (.yokerules, .yoke/rules.md, .yoke/SYSTEM.md) in current workspace."
  def discover_project_rules(cwd \\ ".") do
    rule_files = [
      Path.join(cwd, ".yokerules"),
      Path.join(cwd, ".yoke/rules.md"),
      Path.join(cwd, ".yoke/SYSTEM.md")
    ]

    file_rules =
      rule_files
      |> Enum.filter(&File.exists?/1)
      |> Enum.map_join("\n", fn path ->
        case File.read(path) do
          {:ok, content} -> "=== Project Rule (#{Path.basename(path)}) ===\n#{content}\n"
          _ -> ""
        end
      end)

    practices = Yoke.Practices.build_preamble(cwd)

    case {file_rules, practices} do
      {"", ""} -> ""
      {r, ""} -> r
      {"", p} -> p
      {r, p} -> r <> "\n" <> p
    end
  end

  @doc """
  Returns the path of the workspace-local config file for `cwd`.

  `cwd` is expanded first: callers that pass `"."` (the common case) must not
  have their writes land in the *process* working directory when it differs
  from the workspace the user is looking at, and an unexpanded relative path
  would make `Path.dirname/1` create `.yoke/` relative to wherever the VM
  happens to be.
  """
  @spec local_config_path(String.t()) :: String.t()
  def local_config_path(cwd \\ ".") do
    Path.join(Path.expand(cwd), ".yoke/config.json")
  end

  @doc "Returns the path of the global config file (`~/.yoke/config.json`)."
  @spec global_config_path() :: String.t()
  def global_config_path do
    case Application.get_env(:yoke, :global_config_path) do
      path when is_binary(path) and path != "" -> Path.expand(path)
      _ -> Path.expand("~/.yoke/config.json")
    end
  end

  @doc """
  Persists a single key/value pair into the workspace-local config
  (`.yoke/config.json`) and returns `{:ok, path}`.

  Unlike `save_config/2`, this performs a read-modify-write of the *raw file
  on disk* rather than dumping a merged snapshot. That distinction matters:
  `load_config/1` merges `~/.yoke/config.json` into the result, so writing a
  loaded snapshot back into the workspace file silently copies every global
  setting into the project (and freezes it there, shadowing later global
  changes). It also means a concurrent writer's keys are preserved instead of
  being clobbered by a stale in-memory copy.

  Writes are atomic (temp file + rename) and the parent directory is created
  on demand, so a crash mid-write can never leave a truncated config behind.
  """
  @spec put_local(String.t(), term(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def put_local(key, value, cwd \\ ".") when is_binary(key) do
    path = local_config_path(cwd)
    current = read_json_config(path)
    write_json_atomic(path, Map.put(current, key, value))
  end

  @doc """
  Persists a single key/value pair into the global config
  (`~/.yoke/config.json`) and returns `{:ok, path}`.
  """
  @spec put_global(String.t(), term()) :: {:ok, String.t()} | {:error, String.t()}
  def put_global(key, value) when is_binary(key) do
    path = global_config_path()
    current = read_json_config(path)
    write_json_atomic(path, Map.put(current, key, value))
  end

  @doc """
  Writes `config` to `path` atomically: encode, write to a sibling temp file,
  `fsync`, then rename over the target.

  A plain `File.write/2` truncates the destination before writing, so a crash,
  a full disk, or a kill signal in between leaves an empty or half-written
  JSON file — which `load_config/1` then silently treats as `%{}`, i.e. every
  setting the user saved is gone. Rename is atomic on POSIX, so the target is
  either the old file or the complete new one, never a partial.
  """
  @spec write_json_atomic(String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def write_json_atomic(path, config) when is_map(config) do
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- path |> Path.dirname() |> File.mkdir_p(),
         {:ok, json} <- Yoke.Json.encode(config, pretty: true),
         :ok <- File.write(tmp, json),
         :ok <- fsync(tmp),
         :ok <- File.rename(tmp, path) do
      {:ok, path}
    else
      err ->
        _ = File.rm(tmp)
        {:error, "Failed to save config to #{path}: #{inspect(err)}"}
    end
  end

  defp fsync(path) do
    case File.open(path, [:read, :write, :binary]) do
      {:ok, io} ->
        result = :file.sync(io)
        File.close(io)
        result

      {:error, _} = err ->
        err
    end
  end

  def save_global_config(new_config) do
    global_path = global_config_path()

    case write_json_atomic(global_path, new_config) do
      {:ok, path} -> {:ok, path}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Saves workspace local configuration file (.yoke/config.json)."
  def save_config(config, cwd \\ ".") do
    case write_json_atomic(local_config_path(cwd), config) do
      {:ok, _path} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Persists a per-tool permission policy override in global system config (~/.yoke/config.json)."
  def set_global_tool_permission(tool_name, policy) do
    global_path = global_config_path()
    global_cfg = read_json_config(global_path)
    perms = Map.get(global_cfg, "tool_permissions", %{})
    updated_perms = Map.put(perms, tool_name, policy)
    updated_cfg = Map.put(global_cfg, "tool_permissions", updated_perms)
    save_global_config(updated_cfg)
  end

  @doc """
  Persists a per-tool permission policy override in local workspace config
  (`.yoke/config.json`).

  This is the "Allow/Deny always (save to project config)" path. It used to
  write back a `load_config/1` snapshot — i.e. the whole merged global+local
  config — which both copied global settings into the project file and could
  resurrect stale values. It now patches only the `tool_permissions` map in
  the on-disk file.
  """
  def set_tool_permission(tool_name, policy, cwd \\ ".") do
    path = local_config_path(cwd)
    current_cfg = read_json_config(path)
    perms = Map.get(current_cfg, "tool_permissions", %{})
    updated_perms = Map.put(perms, tool_name, policy)

    case write_json_atomic(path, Map.put(current_cfg, "tool_permissions", updated_perms)) do
      {:ok, _path} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_json_config(path) do
    if File.exists?(path) do
      case File.read(path) do
        {:ok, content} ->
          case Yoke.Json.decode(content) do
            {:ok, map} when is_map(map) -> map
            _ -> %{}
          end

        _ ->
          %{}
      end
    else
      %{}
    end
  end
end
