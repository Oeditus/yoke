defmodule Yoke.CLI.Integrations do
  @moduledoc """
  REPL / CLI command handler for `/integrations`.

  Supports listing, adding (with interactive credential prompting driven by
  `config_schema/0`), testing, hot-reloading, enabling/disabling, and removing
  integrations on a system-wide (`--global`) or per-project (`--project`) basis.
  """

  alias Yoke.CLI.Formatter
  alias Yoke.CLI.IntegrationSetup
  alias Yoke.Integration.Credentials
  alias Yoke.Integration.Manager

  @doc """
  Dispatches a `/integrations` command string (the part after `/integrations`).

  ## Options (primarily for testing)
    * `:cwd` — workspace root (default `File.cwd!()`)
    * `:server` — `Yoke.Integration.Manager` server (default `Yoke.Integration.Manager`)
    * `:prompt_fn` — `(prompt_text -> String.t() | :eof)` (default `&IO.gets/1`)
    * `:io_fn` — `(text -> any())` (default `&IO.puts/1`)
  """
  @spec handle(String.t(), keyword()) :: :ok | {:error, String.t()}
  def handle(args_str \\ "", opts \\ []) when is_binary(args_str) do
    tokens = String.split(String.trim(args_str), ~r/\s+/, trim: true)

    case tokens do
      [] -> list_integrations(opts)
      ["list"] -> list_integrations(opts)
      ["ls"] -> list_integrations(opts)
      ["setup" | rest] -> IntegrationSetup.run(rest, opts)
      ["add" | rest] -> add_integration(rest, opts)
      ["auth" | rest] -> auth_integration(rest, opts)
      ["test", id] -> test_integration(id, opts)
      ["reload"] -> reload_integrations(nil, opts)
      ["reload", id] -> reload_integrations(id, opts)
      ["enable" | rest] -> toggle_integration(rest, true, opts)
      ["disable" | rest] -> toggle_integration(rest, false, opts)
      ["remove" | rest] -> remove_integration(rest, opts)
      ["rm" | rest] -> remove_integration(rest, opts)
      ["help"] -> print_usage(opts)
      _ -> print_usage(opts)
    end
  end

  # ---------------------------------------------------------------------
  # Subcommands
  # ---------------------------------------------------------------------

  defp list_integrations(opts) do
    server = Keyword.get(opts, :server, Manager)
    emit = Keyword.get(opts, :io_fn, &IO.puts/1)
    entries = Manager.list(server)
    builtins = Manager.builtins() |> Map.keys() |> Enum.sort()
    presets = Manager.mcp_presets() |> Map.keys() |> Enum.sort()

    md =
      if entries == [] do
        """
        ### Integrations (0)

        *No integrations configured or discovered.*

        - Available built-ins: #{Enum.map_join(builtins, ", ", &"`#{&1}`")}
        - Remote HTTP MCP presets: #{Enum.map_join(presets, ", ", &"`#{&1}`")}
        - Quick start: `/integration setup figma` (guided wizard) or `/integrations add obsidian --project`
        - Custom module: `/integrations add <id> <path/to/module.exs> [--global|--project]`
        """
      else
        rows =
          Enum.map_join(entries, "\n", fn e ->
            status_badge = format_status(e.status)
            tools_label = "#{length(e.tools)}"
            detail = if e.error, do: " — #{e.error}", else: ""

            "| `#{e.id}` | `#{e.scope}` | #{status_badge} | #{tools_label} | #{e.description}#{detail} |"
          end)

        """
        ### Integrations (#{length(entries)})

        | ID | Scope | Status | Tools | Details |
        | --- | --- | --- | --- | --- |
        #{rows}

        *Built-ins: #{Enum.map_join(builtins, ", ", &"`#{&1}`")} • MCP presets: #{Enum.map_join(presets, ", ", &"`#{&1}`")}. Use `/integrations reload` to hot-reload.*
        """
      end

    emit.("\n" <> Formatter.format_markdown(md) <> "\n")
    :ok
  end

  defp add_integration(tokens, opts) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    server = Keyword.get(opts, :server, Manager)
    emit = Keyword.get(opts, :io_fn, &IO.puts/1)
    prompt_fn = Keyword.get(opts, :prompt_fn, &IO.gets/1)

    {flags, positional} = extract_flags(tokens)
    scope = resolve_flag_scope(flags, :global)

    case parse_add_positional(positional) do
      {:ok, id, source} ->
        resolved_source =
          case Map.fetch(Manager.mcp_presets(), source) do
            {:ok, %{url: url}} -> url
            :error -> source
          end

        if String.starts_with?(resolved_source, "http://") or
             String.starts_with?(resolved_source, "https://") do
          add_http_mcp(id, resolved_source, scope, cwd, server, prompt_fn, emit)
        else
          add_module_source(id, resolved_source, scope, cwd, server, prompt_fn, emit)
        end

      :error ->
        msg = "Usage: /integrations add <id> [source|url] [--global|--project]"
        emit.(Formatter.format_error(msg))
        {:error, msg}
    end
  end

  defp add_http_mcp(id, url, scope, cwd, server, prompt_fn, emit) do
    resolved_id = if id == :auto, do: infer_id_from_url(url), else: id

    creds =
      case prompt_fn.(
             "Enter Bearer token for #{resolved_id} [optional, or env:VAR, blank for none]: "
           ) do
        val when is_binary(val) ->
          trimmed = String.trim(val)
          if trimmed == "", do: %{}, else: %{"bearer_token" => trimmed}

        _ ->
          %{}
      end

    case Manager.add(resolved_id, url,
           scope: scope,
           cwd: cwd,
           credentials: creds,
           server: server
         ) do
      {:ok, entry} ->
        emit.(
          Formatter.format_success(
            "Remote MCP integration '#{entry.id}' (#{scope}) connected with #{length(entry.tools)} tool(s): " <>
              Enum.join(entry.tools, ", ")
          )
        )

        :ok

      {:error, reason} ->
        emit.(Formatter.format_error("Failed to connect '#{resolved_id}': #{reason}"))
        {:error, reason}
    end
  end

  defp add_module_source(id, source, scope, cwd, server, prompt_fn, emit) do
    case Manager.inspect_source(source, cwd) do
      {:ok, info} ->
        resolved_id = if id == :auto, do: info.id, else: id
        creds = collect_credentials(resolved_id, info.schema, cwd, prompt_fn, emit)

        case Manager.add(resolved_id, info.source,
               scope: scope,
               cwd: cwd,
               credentials: creds,
               server: server
             ) do
          {:ok, entry} ->
            emit.(
              Formatter.format_success(
                "Integration '#{entry.id}' (#{scope}) activated with #{length(entry.tools)} tool(s): " <>
                  Enum.join(entry.tools, ", ")
              )
            )

            :ok

          {:error, reason} ->
            emit.(Formatter.format_error("Failed to activate '#{resolved_id}': #{reason}"))
            {:error, reason}
        end

      {:error, reason} ->
        emit.(Formatter.format_error(reason))
        {:error, reason}
    end
  end

  defp auth_integration([id | _], opts) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    server = Keyword.get(opts, :server, Manager)
    emit = Keyword.get(opts, :io_fn, &IO.puts/1)

    case Manager.inspect_source(id, cwd) do
      {:ok, %{module: mod}} ->
        if function_exported?(mod, :authorize, 2) do
          case mod.authorize(cwd, io_fn: emit) do
            {:ok, msg} ->
              _ = Manager.reload(id, server)
              emit.(Formatter.format_success(msg))
              :ok

            {:error, reason} ->
              emit.(Formatter.format_error("OAuth authorization failed for '#{id}': #{reason}"))
              {:error, reason}
          end
        else
          msg = "Integration '#{id}' does not require interactive OAuth authorization."
          emit.(Formatter.format_info(msg))
          :ok
        end

      {:error, reason} ->
        emit.(Formatter.format_error(reason))
        {:error, reason}
    end
  end

  defp auth_integration(_, opts) do
    emit = Keyword.get(opts, :io_fn, &IO.puts/1)
    msg = "Usage: /integrations auth <id>"
    emit.(Formatter.format_error(msg))
    {:error, msg}
  end

  defp infer_id_from_url(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" ->
        host |> String.split(".") |> Enum.reject(&(&1 in ["www", "mcp", "api"])) |> List.first() ||
          "mcp"

      _ ->
        "mcp"
    end
  end

  defp test_integration(id, opts) do
    server = Keyword.get(opts, :server, Manager)
    emit = Keyword.get(opts, :io_fn, &IO.puts/1)

    case Manager.test(id, server) do
      {:ok, msg} ->
        emit.(Formatter.format_success(msg))
        :ok

      {:error, reason} ->
        emit.(Formatter.format_error("Health check failed for '#{id}': #{reason}"))
        {:error, reason}
    end
  end

  defp reload_integrations(nil, opts) do
    server = Keyword.get(opts, :server, Manager)
    emit = Keyword.get(opts, :io_fn, &IO.puts/1)
    {:ok, entries} = Manager.reload_all(server)
    active = Enum.count(entries, &(&1.status == :active))

    emit.(
      Formatter.format_success(
        "Reloaded integrations (#{active}/#{length(entries)} active) and updated live sessions."
      )
    )

    :ok
  end

  defp reload_integrations(id, opts) do
    server = Keyword.get(opts, :server, Manager)
    emit = Keyword.get(opts, :io_fn, &IO.puts/1)

    case Manager.reload(id, server) do
      {:ok, %{status: :active} = entry} ->
        emit.(
          Formatter.format_success(
            "Reloaded integration '#{entry.id}' (#{length(entry.tools)} tool(s))."
          )
        )

        :ok

      {:ok, entry} ->
        emit.(
          Formatter.format_error(
            "Reloaded '#{entry.id}' with status #{entry.status}: #{entry.error || "inactive"}"
          )
        )

        :ok

      {:error, reason} ->
        emit.(Formatter.format_error(reason))
        {:error, reason}
    end
  end

  defp toggle_integration(tokens, enabled?, opts) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    server = Keyword.get(opts, :server, Manager)
    emit = Keyword.get(opts, :io_fn, &IO.puts/1)
    {flags, positional} = extract_flags(tokens)
    scope = resolve_flag_scope(flags, :project)

    case positional do
      [id] ->
        case Manager.set_enabled(id, enabled?, scope: scope, cwd: cwd, server: server) do
          {:ok, entry} ->
            verb = if enabled?, do: "Enabled", else: "Disabled"

            emit.(
              Formatter.format_success("#{verb} integration '#{entry.id}' (#{scope} config).")
            )

            :ok

          {:error, reason} ->
            emit.(Formatter.format_error(reason))
            {:error, reason}
        end

      _ ->
        verb = if enabled?, do: "enable", else: "disable"
        msg = "Usage: /integrations #{verb} <id> [--global|--project]"
        emit.(Formatter.format_error(msg))
        {:error, msg}
    end
  end

  defp remove_integration(tokens, opts) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    server = Keyword.get(opts, :server, Manager)
    emit = Keyword.get(opts, :io_fn, &IO.puts/1)
    {flags, positional} = extract_flags(tokens)
    scope = resolve_flag_scope(flags, :global)
    delete_creds? = "--delete-credentials" in flags

    case positional do
      [id] ->
        case Manager.remove(id,
               scope: scope,
               cwd: cwd,
               delete_credentials: delete_creds?,
               server: server
             ) do
          :ok ->
            emit.(Formatter.format_success("Removed integration '#{id}' from #{scope} config."))
            :ok

          {:error, reason} ->
            emit.(Formatter.format_error(reason))
            {:error, reason}
        end

      _ ->
        msg = "Usage: /integrations remove <id> [--global|--project] [--delete-credentials]"
        emit.(Formatter.format_error(msg))
        {:error, msg}
    end
  end

  defp print_usage(opts) do
    emit = Keyword.get(opts, :io_fn, &IO.puts/1)

    md = """
    ### `/integrations` (or `/integration`) Usage

    - `/integrations` (or `/integrations list`) — List configured & discovered integrations
    - `/integration setup [id|path|url] [--global|--project]` — Interactive guided setup wizard (scope, credentials, options, OAuth, health check)
    - `/integrations add <id> [source|url] [--global|--project]` — Add & activate a module, built-in, or remote HTTP MCP integration
    - `/integrations auth <id>` — Run interactive OAuth2 browser authorization (e.g. `gdrive`)
    - `/integrations test <id>` — Run `health_check/1` on an active integration
    - `/integrations reload [id]` — Hot-reload integration modules and credentials live
    - `/integrations enable <id> [--global|--project]` — Enable an integration
    - `/integrations disable <id> [--global|--project]` — Disable an integration (e.g. mute a global integration for this project)
    - `/integrations remove <id> [--global|--project] [--delete-credentials]` — Remove an integration
    """

    emit.("\n" <> Formatter.format_markdown(md) <> "\n")
    :ok
  end

  # ---------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------

  defp parse_add_positional([single]) do
    if String.ends_with?(single, ".exs") or String.ends_with?(single, ".ex") do
      {:ok, :auto, single}
    else
      {:ok, single, single}
    end
  end

  defp parse_add_positional([id, source]), do: {:ok, id, source}
  defp parse_add_positional(_), do: :error

  defp extract_flags(tokens) do
    Enum.split_with(tokens, &String.starts_with?(&1, "--"))
  end

  defp resolve_flag_scope(flags, default) do
    cond do
      "--project" in flags or "--local" in flags -> :project
      "--global" in flags -> :global
      true -> default
    end
  end

  defp collect_credentials(id, schema, cwd, prompt_fn, emit) do
    fields = Map.get(schema, :credentials, [])

    Enum.reduce(fields, %{}, fn field, acc ->
      key = field.key
      env_var = Map.get(field, :env)
      required? = Map.get(field, :required, true)
      doc = Map.get(field, :doc)

      already_present? =
        case Credentials.fetch_secret(id, key, cwd) do
          {:ok, _} -> true
          :error -> is_binary(env_var) and System.get_env(env_var) not in [nil, ""]
        end

      if already_present? do
        emit.(
          Formatter.format_info("Credential '#{key}' already available via store or environment.")
        )

        acc
      else
        hint = build_prompt_hint(key, env_var, doc, required?)

        case prompt_fn.(hint) do
          val when is_binary(val) ->
            trimmed = String.trim(val)
            if trimmed == "", do: acc, else: Map.put(acc, key, trimmed)

          _ ->
            acc
        end
      end
    end)
  end

  defp build_prompt_hint(key, env_var, doc, required?) do
    req_label = if required?, do: "required", else: "optional"
    env_hint = if env_var, do: ", or enter env:#{env_var}", else: ""
    doc_hint = if doc, do: " (#{doc})", else: ""
    "Enter #{key} [#{req_label}#{env_hint}]#{doc_hint}: "
  end

  defp format_status(:active), do: "active"
  defp format_status(:disabled), do: "disabled"
  defp format_status(:unconfigured), do: "unconfigured"
  defp format_status(:error), do: "error"
end
