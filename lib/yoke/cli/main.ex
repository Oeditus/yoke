defmodule Yoke.CLI.Main do
  @moduledoc """
  CLI entrypoint module for `yoke` escript executable.
  Supports interactive REPL and command-line execution arguments.

  ## Subcommand dispatch

  `yoke <subcommand> ...` is routed through `@subcommands`. The table is
  deliberately built out in full even where only some entries are wired yet
  (`docs/CI_PLAN.md` Phase 1.1), so later capabilities are *additive* rather
  than a refactor. An entry that is not yet implemented prints a clear
  "not implemented" message and exits non-zero, rather than silently falling
  through to the REPL.

  Anything that is not a known subcommand keeps the historical behaviour:
  one-shot mode when a prompt is present, otherwise the interactive REPL.
  """
  alias Yoke.Brain.SessionSupervisor
  alias Yoke.CLI.Repl
  alias Yoke.Distribution.NodeManager

  # The full dispatch table. Every entry is wired; the `:planned` status is
  # retained in the vocabulary so a future command can be advertised before it
  # is implemented (see `dispatch_subcommand/2`).
  @subcommands %{
    "review" => %{module: Yoke.CLI.CI, fun: :review, status: :implemented},
    "lint" => %{module: Yoke.CLI.CI, fun: :lint, status: :implemented},
    "describe" => %{module: Yoke.CLI.CI, fun: :describe, status: :implemented},
    "run" => %{module: Yoke.CLI.CI, fun: :run_workflow, status: :implemented},
    "audit" => %{module: Yoke.CLI.CI, fun: :audit, status: :implemented},
    "fix" => %{module: Yoke.CLI.Fix, fun: :fix, status: :implemented},
    "resolve" => %{module: Yoke.IssueResolve, fun: :cli_resolve, status: :implemented},
    "rag" => %{module: Yoke.CLI.CI, fun: :rag, status: :implemented},
    "report" => %{module: Yoke.CLI.Report, fun: :report, status: :implemented},
    "cloud" => %{module: Yoke.CLI.Cloud, fun: :cloud, status: :implemented},
    "update" => %{module: Yoke.AutoUpdate, fun: :cli_update, status: :implemented}
  }

  @doc "Returns the subcommand dispatch table."
  @spec subcommands() :: %{String.t() => map()}
  def subcommands, do: @subcommands

  def main(args) do
    run(args)
  after
    shutdown_ragex()
  end

  defp run(args) do
    # Probe terminal capability FIRST, before anything else can write output.
    # `Application.ensure_all_started/1` below logs startup lines through
    # `Yoke.CLI.LogFormatter`, so priming after it would let ANSI escapes
    # reach a CI log for the entire boot sequence. In CI (`</dev/null`,
    # piped stdout) this pins the presentation seam to `:plain` up front.
    Yoke.CLI.Output.prime()

    # Install the log formatter before starting anything. In a `mix run` /
    # release this is also done by `config/runtime.exs`, but an escript
    # bootstraps differently: its archive starts the dependency tree before
    # `runtime.exs` is evaluated, so `:ragex` and `:dllb` would emit ~15 raw
    # `[info]` lines (timestamps and tags included) ahead of the command's own
    # output. Installing here -- the first statement of the escript's entry
    # point -- is what actually silences them. Idempotent.
    Yoke.CLI.LogFormatter.install()
    Yoke.Hands.Environment.sanitize_runtime_env()
    Yoke.CLI.MdexNif.prepare()
    Yoke.CLI.FileSystemMac.prepare()

    configure_ragex_ai()
    configure_exla()
    Yoke.Config.CI.configure_boot_seams(args)

    # Ensure application dependencies are started
    Application.ensure_all_started(:yoke)

    if workspace = System.get_env("YOKE_WORKSPACE") do
      File.cd!(workspace)
    end

    args =
      case args do
        ["--" | rest] -> rest
        other -> other
      end

    {provider_opts, _, invalid} = OptionParser.parse(args, switches: [provider: :string])

    validation =
      if Enum.any?(invalid, fn {flag, _} -> flag == "--provider" end),
        do: {:error, "--provider requires a profile name."},
        else: validate_provider(provider_opts)

    case validation do
      :ok ->
        case split_subcommand(args) do
          {subcommand, rest} -> dispatch_subcommand(subcommand, rest)
          nil -> run_legacy(args)
        end

      {:error, message} ->
        IO.puts(Yoke.CLI.Formatter.format_error(message))
        halt(2)
    end
  end

  @doc false
  def validate_provider(opts \\ []) do
    config = Yoke.Config.load_config(opts[:cwd] || File.cwd!())
    name = opts[:provider] || System.get_env("YOKE_PROVIDER") || config["provider"]

    if name not in [nil, :null, ""] do
      Yoke.Provider.profile!(name)
    end

    :ok
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  defp update_step(executable, args, repo_dir, env) do
    IO.puts(Yoke.CLI.Formatter.format_info("Running #{executable} #{Enum.join(args, " ")}"))

    {_, status} =
      System.cmd(executable, args,
        cd: repo_dir,
        env: env,
        stderr_to_stdout: true,
        into: IO.stream(:stdio, :line)
      )

    if status != 0 do
      IO.puts(
        Yoke.CLI.Formatter.format_error(
          "Update failed: #{executable} exited with status #{status}. See output above."
        )
      )
    end

    status
  rescue
    error in [ErlangError, File.Error] ->
      IO.puts(
        Yoke.CLI.Formatter.format_error(
          "Update failed: could not run #{executable}: #{Exception.message(error)}"
        )
      )

      127
  end

  defp shutdown_ragex do
    Yoke.MCP.ServerManager.stop_ragex()
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc """
  Splits `args` into `{subcommand, rest}` when the first non-flag argument
  names a known subcommand, or `nil` otherwise.
  """
  @spec split_subcommand([String.t()]) :: {String.t(), [String.t()]} | nil
  def split_subcommand(["--provider", name | rest]) do
    case split_subcommand(rest) do
      {command, args} -> {command, ["--provider", name | args]}
      nil -> nil
    end
  end

  def split_subcommand(args) do
    case Enum.split_while(args, &String.starts_with?(&1, "-")) do
      {_flags, []} ->
        nil

      {flags, [candidate | rest]} ->
        if Map.has_key?(@subcommands, candidate) do
          {candidate, flags ++ rest}
        else
          nil
        end
    end
  end

  # Every entry in `@subcommands` is currently implemented. When a future
  # command is added to the table before it is wired, `Map.fetch!/2` still
  # resolves it and `apply/3` would raise `UndefinedFunctionError`; the guard
  # below turns that into a clear message instead.
  defp dispatch_subcommand(subcommand, args) do
    %{module: module, fun: fun} = Map.fetch!(@subcommands, subcommand)

    # `function_exported?/3` returns false for a module that is not yet
    # loaded, which in a freshly-booted escript is the normal state. Ensure
    # the module is loaded first, otherwise every command reports as
    # "not implemented" -- which is exactly what happened in CI.
    _ = Code.ensure_loaded(module)

    unless function_exported?(module, fun, 1) do
      IO.puts(
        Yoke.CLI.Formatter.format_warning(
          "`yoke #{subcommand}` is not implemented yet. See docs/CI_PLAN.md §6."
        )
      )

      halt(2)
    end

    code = apply(module, fun, [args])
    halt(code)
  end

  defp run_legacy(args) do
    {opts, extra_args, _invalid} =
      OptionParser.parse(args,
        switches: [
          prompt: :string,
          model: :string,
          provider: :string,
          endpoint: :string,
          conversation: :string,
          resume: :string,
          node: :string,
          connect: :string,
          plugin: :string,
          languages: :string,
          update: :boolean,
          doctor: :boolean,
          help: :boolean
        ],
        aliases: [
          p: :prompt,
          m: :model,
          e: :endpoint,
          c: :conversation,
          r: :resume,
          l: :languages,
          u: :update,
          d: :doctor,
          h: :help
        ]
      )

    if opts[:languages] do
      langs =
        opts[:languages]
        |> String.split(~r/[,;\s]+/, trim: true)
        |> Enum.map(&Yoke.Practices.sanitize_language/1)
        |> Enum.reject(&(&1 == ""))

      Application.put_env(:yoke, :project_languages, langs)
    end

    cond do
      opts[:help] ->
        print_usage()
        halt(0)

      opts[:doctor] ->
        Yoke.CLI.Doctor.print_report(File.cwd!(), opts)
        halt(0)

      opts[:update] || "update" in extra_args || "self-update" in extra_args ->
        halt(handle_self_update())

      opts[:node] ->
        NodeManager.start_node(opts[:node])
        if opts[:connect], do: NodeManager.connect(opts[:connect])

        if has_prompt?(opts, extra_args) do
          run_one_shot(opts, extra_args)
        else
          Repl.start(opts)
        end

      has_prompt?(opts, extra_args) ->
        run_one_shot(opts, extra_args)

      true ->
        Repl.start(opts)
    end
  end

  defp has_prompt?(opts, extra_args) do
    prompt_opt = opts[:prompt]
    non_empty_extra = Enum.filter(extra_args, &(String.trim(&1) != ""))

    (is_binary(prompt_opt) and String.trim(prompt_opt) != "") or non_empty_extra != []
  end

  def handle_self_update do
    IO.puts(Yoke.CLI.Formatter.format_info("Checking for Yoke updates…"))

    repo_dir =
      System.get_env("YOKE_REPO_DIR") ||
        Application.get_env(:yoke, :repo_dir) || File.cwd!()

    if File.exists?(Path.join(repo_dir, ".git")) do
      IO.puts(
        Yoke.CLI.Formatter.format_info(
          "Pulling latest git changes and refreshing production release…"
        )
      )

      with 0 <- update_step("git", ["pull", "--rebase"], repo_dir, []),
           0 <-
             update_step("mix", ["release", "--overwrite"], repo_dir, [{"MIX_ENV", "prod"}]) do
        IO.puts(
          Yoke.CLI.Formatter.format_success("Update completed; production release refreshed.")
        )

        0
      end
    else
      IO.puts(
        Yoke.CLI.Formatter.format_error(
          "Cannot self-update: no git checkout at #{repo_dir}. Set YOKE_REPO_DIR to the source checkout."
        )
      )

      1
    end
  end

  defp run_one_shot(opts, extra_args) do
    prompt = opts[:prompt] || Enum.join(extra_args, " ")
    session_id = opts[:conversation] || opts[:resume] || generate_uuid()

    session_opts = [session_id: session_id, provider: opts[:provider]]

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

    IO.puts(
      Yoke.CLI.Formatter.format_info(
        Yoke.Provider.describe(Yoke.Brain.Session.provider_options(session_pid))
      )
    )

    if opts[:plugin] do
      Yoke.Plugin.Loader.load_file(opts[:plugin])
    end

    result = Repl.handle_input(prompt, session_pid, session_id)

    Repl.print_resume_banner(session_id)

    case result do
      :continue -> halt(0)
      :exit -> halt(0)
    end
  end

  # Wraps `System.halt/1` so tests can exercise the CLI's exit paths in-process
  # without killing the whole BEAM (and thus the rest of the test suite).
  # Real CLI invocations always halt; tests set
  # `Application.put_env(:yoke, :system_halt_enabled, false)`.
  defp halt(code) do
    # System.halt skips `after` blocks and OTP terminate callbacks.
    shutdown_ragex()

    if Application.get_env(:yoke, :system_halt_enabled, true) do
      System.halt(code)
    else
      :ok
    end
  end

  @doc "Returns a random (version 4) UUID string."
  defdelegate generate_uuid, to: Yoke.UUID, as: :v4

  @doc false
  def configure_ragex_ai do
    ai_cfg = Application.get_env(:ragex, :ai, [])
    Application.put_env(:ragex, :ai, Keyword.put(ai_cfg, :providers, []))
  end

  @doc false
  def configure_ragex_ai(model, endpoint) when is_binary(model) and is_binary(endpoint) do
    case ollama_base_url(endpoint) do
      {:ok, base_url} ->
        ai_cfg =
          Application.get_env(:ragex, :ai, [])
          |> Keyword.put(:providers, [:ollama])
          |> Keyword.put(:default_provider, :ollama)

        ollama_cfg =
          Application.get_env(:ragex, :ai_providers, [])
          |> Keyword.get(:ollama, [])
          |> Keyword.put(:endpoint, base_url)
          |> Keyword.put(:model, model)

        providers = Application.get_env(:ragex, :ai_providers, [])

        Application.put_env(:ragex, :ai, ai_cfg)
        Application.put_env(:ragex, :ai_providers, Keyword.put(providers, :ollama, ollama_cfg))

      :error ->
        configure_ragex_ai()
    end
  end

  defp ollama_base_url(endpoint) do
    uri = URI.parse(endpoint)

    if uri.scheme in ["http", "https"] and is_binary(uri.host) and
         String.ends_with?(uri.path || "", "/v1/chat/completions") do
      {:ok, URI.to_string(%{uri | path: nil, query: nil, fragment: nil})}
    else
      :error
    end
  end

  @doc false
  def configure_exla do
    if Code.ensure_loaded?(Yoke.CudaDetector) and Yoke.CudaDetector.cuda_available?() do
      Application.put_env(:ragex, :exla_client, :cuda)
    end

    gpu_mem_fraction =
      case System.get_env("EXLA_GPU_MEMORY_FRACTION") do
        nil ->
          0.25

        val ->
          case Float.parse(val) do
            {f, _} -> f
            :error -> 0.25
          end
      end

    gpu_preallocate = System.get_env("EXLA_GPU_PREALLOCATE") in ["true", "1"]

    existing_clients = Application.get_env(:exla, :clients, [])

    cuda_opts =
      Keyword.get(existing_clients, :cuda, platform: :cuda)
      |> Keyword.put_new(:preallocate, gpu_preallocate)
      |> Keyword.put_new(:memory_fraction, gpu_mem_fraction)

    rocm_opts =
      Keyword.get(existing_clients, :rocm, platform: :rocm)
      |> Keyword.put_new(:preallocate, gpu_preallocate)
      |> Keyword.put_new(:memory_fraction, gpu_mem_fraction)

    clients =
      existing_clients
      |> Keyword.put(:cuda, cuda_opts)
      |> Keyword.put(:rocm, rocm_opts)
      |> Keyword.put_new(:tpu, platform: :tpu)
      |> Keyword.put_new(:host, platform: :host)

    Application.put_env(:exla, :clients, clients)
  end

  defp print_usage do
    IO.puts("""
    Yoke (Yoke) — CLI Agentic Framework in Elixir

    USAGE:
      yoke                             Launch interactive REPL mode
      yoke -c <conversation_id>        Resume existing conversation
      yoke "Your prompt here"          One-shot mode
      yoke --prompt "Your prompt"      One-shot mode with flags
      yoke --model deepseek-flash      Specify model (deepseek-flash, deepseek-v4-pro, or deepseek-reasoner)
      yoke --node brain_1 --connect hands@127.0.0.1   Distributed Brain/Hands mode
      yoke --plugin path/to/plugin.exs Load custom plugin on startup

    SUBCOMMANDS:
      yoke fix [options] ["<cmd>"]   Replay the last terminal command, analyse the
                                     failure, and plan a fix (see `yoke fix --help`)
      yoke resolve <issue> [--allow-ai]  Triage and resolve a GitHub issue with PR creation
      yoke review|lint|describe|run   CI code review, linting, description, workflows
      yoke audit                     Emit the AI Guard audit trail as a CI artifact
      yoke rag                       Query the Ragex knowledge graph
      yoke report --upload           Upload a review artifact to Yoke Cloud
      yoke update                    Check GitHub Releases for updates and install

    OPTIONS:
      -c, --conversation STRING  Resume specific conversation ID
      -p, --prompt STRING        Input prompt to send to agent
      -m, --model STRING         Model selection (deepseek-flash, deepseek-v4-pro, deepseek-reasoner, deepseek-v4-flash-vision-exp)
          --provider NAME        local (Devstral), local-qwen, or deepseek; selects model and endpoint together
      -e, --endpoint URL         Custom chat-completions endpoint
          --node STRING          Start local Erlang distributed node name
          --connect STRING       Connect to remote Hands node
          --plugin FILE          Load external Elixir plugin file (.ex or .exs)
      -u, --update               Check GitHub Releases for updates and install
      -h, --help                 Display this help message
    """)
  end
end
