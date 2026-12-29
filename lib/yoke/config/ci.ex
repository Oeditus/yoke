defmodule Yoke.Config.CI do
  @moduledoc """
  CI configuration resolution (`docs/CI_PLAN.md` §2.1, Phase 1.0).

  Resolves a single effective configuration for a headless run from three
  layers, in order of increasing precedence:

  1. **Repository config** -- `<cwd>/.yoke/config.json` (the same file the
     interactive REPL reads).
  2. **Policy** -- `<cwd>/.yoke/policy.json` (or `YOKE_POLICY`), see
     `Yoke.Interaction.Policy`.
  3. **Environment** -- `YOKE_*` variables, which is how GitHub Actions
     `action.yml` inputs reach the process.
  4. **Action inputs** -- an explicit keyword list passed by the CLI, which
     wins over everything.

  ## The one hard rule

  This module **never reads or writes `~/.yoke`**. A CI runner starts from a
  clean home directory with no user config, and a review must not silently
  change behaviour because of whatever happens to be in the runner's `$HOME`.
  `Yoke.Config.load_config/1` merges the global layer; this module deliberately
  does not call it.

  ## Why a separate module

  `Yoke.Config.load_config/1` is the interactive path and must keep merging
  `~/.yoke` (users rely on it). Extracting the CI-specific resolution here
  keeps that behaviour untouched while giving CI a hermetic, testable
  alternative.
  """

  alias Yoke.Interaction.Policy
  alias Yoke.Json

  # Environment variables that map onto config keys. Each is read only when
  # set and non-empty, so an unset variable never clobbers a repo value.
  @env_map %{
    "YOKE_MODEL" => "model",
    "YOKE_ENDPOINT" => "endpoint",
    "YOKE_API_KEY" => "api_key",
    "YOKE_DEFAULT_BRANCH" => "default_branch",
    "YOKE_MAX_TOKENS" => "max_tokens",
    "YOKE_TOKEN_BUDGET" => "token_budget",
    "YOKE_MAX_CONTEXT_TOKENS" => "max_context_tokens",
    "YOKE_MAX_TOOL_DEPTH" => "max_tool_depth",
    "YOKE_TEMPERATURE" => "temperature",
    "YOKE_PRICE_PER_MILLION_PROMPT_TOKENS" => "price_per_million_prompt_tokens",
    "YOKE_PRICE_PER_MILLION_COMPLETION_TOKENS" => "price_per_million_completion_tokens",
    "YOKE_API_RETRY_MAX_ATTEMPTS" => "api_retry_max_attempts",
    "YOKE_API_RETRY_TOTAL_TIMEOUT_MS" => "api_retry_total_timeout_ms",
    "YOKE_API_RETRY_MAX_BACKOFF_MS" => "api_retry_max_backoff_ms",
    "YOKE_API_RETRY_IDENTICAL_FAILURE_LIMIT" => "api_retry_identical_failure_limit",
    "YOKE_CHAT_RECEIVE_TIMEOUT_MS" => "chat_receive_timeout_ms",
    "YOKE_LINT_TIMEOUT_MS" => "lint_timeout_ms",
    "YOKE_MAX_URL_BYTES" => "max_url_bytes",
    "YOKE_LANGUAGES" => "languages",
    "YOKE_ASSISTANT_NAME" => "assistant_name",
    "YOKE_ELIXIR_PLUGINS" => "elixir_plugins"
  }

  # Config keys whose environment values are integers (some also accept "null"/"unlimited").
  @nullable_integer_keys ~w(max_tokens token_budget)

  @integer_keys ~w(
    max_tokens
    token_budget
    max_context_tokens
    max_tool_depth
    api_retry_max_attempts
    api_retry_total_timeout_ms
    api_retry_max_backoff_ms
    api_retry_identical_failure_limit
    chat_receive_timeout_ms
    lint_timeout_ms
    max_url_bytes
  )

  # Config keys whose environment values are floats.
  @float_keys ~w(temperature price_per_million_prompt_tokens price_per_million_completion_tokens)

  @doc """
  Loads the effective CI configuration for `cwd`.

  Returns a plain map with string keys, always containing at least the
  repository config merged over `Yoke.Config.default_config_value/1`
  defaults. `inputs` (a keyword list or map) is applied last and wins.

  Never touches `~/.yoke`.
  """
  @spec load_ci_config(String.t(), keyword() | map()) :: map()
  def load_ci_config(cwd \\ ".", inputs \\ []) do
    repo = read_repo_config(cwd)

    env =
      Enum.reduce(@env_map, %{}, fn {var, key}, acc ->
        case System.get_env(var) do
          nil -> acc
          "" -> acc
          value -> Map.put(acc, key, coerce(key, value))
        end
      end)

    explicit =
      inputs
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    repo
    |> Map.merge(env)
    |> Map.merge(explicit)
    |> Map.put("policy", Policy.load(cwd))
    |> Map.put("cwd", cwd)
  end

  @doc """
  Returns the effective policy for a CI run.

  Convenience wrapper over `Yoke.Interaction.Policy.load/1` so callers do not
  need to know which module owns the policy file.
  """
  @spec policy(String.t()) :: map()
  def policy(cwd \\ "."), do: Policy.load(cwd)

  @doc """
  Returns the `--fail-on` threshold a run should use.

  Precedence: explicit `--fail-on` flag → `YOKE_FAIL_ON` → policy `fail_on` →
  `"high"` on `pull_request` events, `"never"` otherwise (§4.6 of the plan).
  """
  @spec fail_on(String.t(), String.t() | nil) :: String.t()
  def fail_on(cwd \\ ".", explicit \\ nil) do
    cond do
      is_binary(explicit) and explicit != "" ->
        normalize_severity(explicit)

      (env = System.get_env("YOKE_FAIL_ON")) && env != "" ->
        normalize_severity(env)

      true ->
        default_fail_on(cwd)
    end
  end

  @doc """
  Returns the default `--fail-on` threshold for the current GitHub event.

  Findings gate on `pull_request` (where a reviewer is expected to block) and
  never gate on `push` (where a red build would be noise).
  """
  @spec default_fail_on(String.t()) :: String.t()
  def default_fail_on(cwd \\ ".") do
    case System.get_env("GITHUB_EVENT_NAME") do
      "pull_request" -> "high"
      "pull_request_target" -> "high"
      nil -> Policy.fail_on(cwd)
      _ -> "never"
    end
  end

  @doc """
  Returns true when the current process looks like it is running in CI.

  Checks the conventional `CI` and `GITHUB_ACTIONS` variables. Used to decide
  whether to install `Yoke.Interaction.Policy` and `:ci` Hands automatically.
  """
  @spec ci?() :: boolean()
  def ci? do
    truthy?(System.get_env("CI")) or truthy?(System.get_env("GITHUB_ACTIONS"))
  end

  @doc """
  Returns whether `YOKE_WITH_RAGEX` explicitly enabled or disabled Ragex.

  Returns `:enabled`, `:disabled`, or `:unset`.
  """
  @spec with_ragex?() :: :enabled | :disabled | :unset
  def with_ragex? do
    case System.get_env("YOKE_WITH_RAGEX") do
      nil ->
        :unset

      "" ->
        :unset

      val ->
        case String.downcase(String.trim(val)) do
          v when v in ["1", "true", "yes"] -> :enabled
          v when v in ["0", "false", "no"] -> :disabled
          _ -> :unset
        end
    end
  end

  # Subcommands that run headlessly / non-interactively and must not eagerly
  # boot Ragex unless `YOKE_WITH_RAGEX` explicitly opts in.
  @non_repl_subcommands ~w(review lint describe run audit rag report cloud update)

  @doc """
  Configures boot-time seams **before** `Application.ensure_all_started(:yoke)`.

  `Yoke.MCP.ServerManager.init/1` checks `:auto_start_ragex` as soon as the
  supervision tree boots. Installing headless seams only inside subcommand
  handlers is too late: by then `ServerManager` has already queued
  `:auto_start_ragex`, spawning `dllb-server` and `Ragex.Watcher` even on
  `yoke review --dry-run` or when `with-ragex: 'false'`.

  Rules:

    * `YOKE_WITH_RAGEX=true|1|yes` → `:auto_start_ragex` = `true`
    * `YOKE_WITH_RAGEX=false|0|no` → `:auto_start_ragex` = `false`
    * Unset in CI (`ci?()`), for any non-REPL subcommand, or for
      `--help`/`--doctor`/`--update` → `:auto_start_ragex` = `false`
    * Unset in an interactive local session → leaves `:auto_start_ragex`
      unchanged (default `true` in dev/prod, `false` in test)

  In CI, also installs `:interaction`, `:non_interactive`, and `:output_mode`
  so one-shot invocations like `yoke --prompt ...` never block waiting for a
  TTY. Always resolves `dllb-server` via `install_dllb_binary/0`.
  """
  @spec configure_boot_seams([String.t()]) :: :ok
  def configure_boot_seams(args \\ []) do
    install_dllb_binary()

    if ci?() do
      Application.put_env(:yoke, :interaction, Yoke.Interaction.Policy)
      Application.put_env(:yoke, :non_interactive, true)
      Application.put_env(:yoke, :output_mode, :plain)
    end

    case with_ragex?() do
      :enabled ->
        Application.put_env(:yoke, :auto_start_ragex, true)

      :disabled ->
        Application.put_env(:yoke, :auto_start_ragex, false)

      :unset ->
        if ci?() or non_repl_invocation?(args) do
          Application.put_env(:yoke, :auto_start_ragex, false)
        end
    end

    :ok
  end

  defp non_repl_invocation?(args) when is_list(args) do
    Enum.any?(args, &(&1 in ["-h", "--help", "-d", "--doctor", "-u", "--update"])) or
      case Enum.drop_while(args, &String.starts_with?(&1, "-")) do
        [cmd | _] -> cmd in @non_repl_subcommands
        [] -> false
      end
  end

  defp non_repl_invocation?(_), do: false

  @doc """
  Installs the headless seams into the application environment.

  Called by `yoke review` (and any other CI subcommand) before starting a
  session:

    * `:interaction` → `Yoke.Interaction.Policy`
    * `:auto_start_ragex` → `false` (no `dllb-server`, no embedding download)
    * `:output_mode` → `:plain` unless a TTY is genuinely present
    * `:non_interactive` → `true`

  Also resolves the `dllb-server` executable once, via
  `install_dllb_binary/0`. Ragex's `:per_project` store backend spawns that
  binary as an OS process; on a fresh CI runner it is only present if the
  action installed it into `~/.local/bin`, which is on `PATH` but which Ragex
  does not search. Resolving it here means the graph works when the binary is
  available and degrades quietly when it is not.

  Returns the list of `{key, value}` pairs that were applied, which is useful
  for `--doctor` output and for tests.
  """
  @spec install_headless_seams(String.t()) :: [{atom(), term()}]
  def install_headless_seams(_cwd \\ ".") do
    applied = [
      {:interaction, Yoke.Interaction.Policy},
      {:auto_start_ragex, false},
      {:non_interactive, true},
      {:output_mode, :plain}
    ]

    Enum.each(applied, fn {key, value} -> Application.put_env(:yoke, key, value) end)
    install_dllb_binary()
    applied
  end

  @doc """
  Resolves the `dllb-server` executable and exports it to Ragex.

  Ragex reads `:ragex, :dllb_server_bin` (or `DLLB_SERVER_BIN`) and otherwise
  searches only `PATH`, `~/.local/bin` and a `../dllb` sibling checkout -- see
  `Ragex.Dllb.ProjectManager.find_dllb_binary/0`. When the binary is absent,
  Ragex logs `:dllb_binary_not_found` and falls back to the ETS backend. That
  is a *degradation, not an error*, so this function never raises and never
  changes the exit code.

  Returns the resolved path, or `nil` when no binary could be found.
  """
  @spec install_dllb_binary() :: String.t() | nil
  def install_dllb_binary do
    case find_dllb_binary() do
      nil ->
        nil

      path ->
        Application.put_env(:ragex, :dllb_server_bin, path)
        System.put_env("DLLB_SERVER_BIN", path)
        path
    end
  end

  # Candidate locations, in the order Ragex itself would try them, plus the
  # two install locations the GitHub Action and `mix yoke.install` use.
  defp find_dllb_binary do
    home = System.user_home() || System.get_env("HOME") || "/root"

    [
      System.get_env("DLLB_SERVER_BIN"),
      Application.get_env(:ragex, :dllb_server_bin),
      System.find_executable("dllb-server"),
      Path.join(home, ".local/bin/dllb-server"),
      Path.join(home, ".cargo/bin/dllb-server"),
      "/usr/local/bin/dllb-server"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.find(&File.exists?/1)
  end

  # ---------------------------------------------------------------------
  # Internals
  # ---------------------------------------------------------------------

  # Reads only the repository layer -- never `~/.yoke`.
  defp read_repo_config(cwd) do
    path = Path.join(cwd, ".yoke/config.json")
    defaults = Yoke.Config.defaults()

    case File.read(path) do
      {:ok, content} ->
        case Json.decode(content) do
          {:ok, map} when is_map(map) -> Map.merge(defaults, map)
          _ -> defaults
        end

      _ ->
        defaults
    end
  end

  defp coerce("languages", value) do
    value
    |> String.split(~r/[,;\s]+/, trim: true)
    |> Enum.reject(&(&1 == ""))
  end

  defp coerce("elixir_plugins", value), do: truthy?(value)

  defp coerce(key, value) when key in @nullable_integer_keys do
    trimmed = String.trim(value)

    if String.downcase(trimmed) in ["null", "none", "unlimited"] do
      nil
    else
      case Integer.parse(trimmed) do
        {int, ""} -> int
        _ -> value
      end
    end
  end

  defp coerce(key, value) when key in @integer_keys do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> int
      _ -> value
    end
  end

  defp coerce(key, value) when key in @float_keys do
    case Float.parse(String.trim(value)) do
      {float, ""} -> float
      _ -> value
    end
  end

  defp coerce(_key, value), do: value

  defp normalize_severity(value) do
    case String.downcase(String.trim(value)) do
      severity when severity in ["high", "medium", "low", "info", "never"] -> severity
      _ -> "high"
    end
  end

  defp truthy?(nil), do: false
  defp truthy?(""), do: false
  defp truthy?("0"), do: false
  defp truthy?("false"), do: false
  defp truthy?(_), do: true
end
