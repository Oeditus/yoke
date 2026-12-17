defmodule Yoke.CLI.IntegrationSetup do
  @moduledoc """
  Interactive guided setup wizard for `/integration setup <what>` (and
  `/integrations setup <what>`).

  Walks the user through selecting an integration (when omitted), choosing
  installation scope (`--global` vs `--project`), filling in required and
  optional credentials and options driven by `config_schema/0`, activating the
  integration, optionally running OAuth2 authorization, and running a live
  health check.
  """

  alias Yoke.CLI.Formatter
  alias Yoke.Config
  alias Yoke.Integration.Builtins.GoogleDrive
  alias Yoke.Integration.Credentials
  alias Yoke.Integration.Manager

  @setup_hints %{
    "confluence" =>
      "Create an API token at https://id.atlassian.com/manage-profile/security/api-tokens.",
    "db" =>
      "Provide a PostgreSQL URL (postgres://user:pass@host/db) or SQLite path (sqlite:///path/to/db.sqlite3).",
    "figma" =>
      "Generate a Personal Access Token in Figma -> Settings -> Security -> Personal access tokens.",
    "gdrive" =>
      "Supports OAuth2 browser sign-in (recommended), a direct access token, or a Google Service Account JSON file.",
    "github" =>
      "Create a token in GitHub -> Settings -> Developer settings -> Personal access tokens.",
    "gitlab" =>
      "Create a token in GitLab -> User Settings -> Access Tokens (api or read_api scope).",
    "hex" =>
      "Public Hex.pm packages require no credentials; an API key is only needed for private organizations.",
    "jira" =>
      "Create an API token at https://id.atlassian.com/manage-profile/security/api-tokens.",
    "obsidian" => "Point to your local Obsidian vault directory (no API key required).",
    "sentry" => "Create an Auth Token in Sentry -> Settings -> Auth Tokens.",
    "slack" =>
      "Create a Slack App and copy the Bot User OAuth Token (xoxb-...) from OAuth & Permissions.",
    "linear" => "Connects to Linear's official remote MCP server (https://mcp.linear.app/mcp).",
    "notion" => "Connects to Notion's official remote MCP server (https://mcp.notion.com/mcp).",
    "stripe" => "Connects to Stripe's official remote MCP server (https://mcp.stripe.com).",
    "cloudflare" => "Connects to Cloudflare's official Docs remote MCP server."
  }

  @gdrive_auth_modes %{
    "1" => {:oauth, ["client_id", "client_secret"]},
    "oauth" => {:oauth, ["client_id", "client_secret"]},
    "oauth2" => {:oauth, ["client_id", "client_secret"]},
    "2" => {:token, ["access_token"]},
    "token" => {:token, ["access_token"]},
    "access_token" => {:token, ["access_token"]},
    "3" => {:service_account, ["service_account_json"]},
    "service_account" => {:service_account, ["service_account_json"]},
    "sa" => {:service_account, ["service_account_json"]}
  }

  @doc """
  Runs the interactive setup wizard for the given CLI argument tokens.

  ## Options
    * `:cwd` — workspace root (default `File.cwd!()`)
    * `:server` — `Yoke.Integration.Manager` server (default `Yoke.Integration.Manager`)
    * `:prompt_fn` — `(prompt_text -> String.t() | :eof)` (default `&IO.gets/1`)
    * `:io_fn` — `(text -> any())` (default `&IO.puts/1`)
    * `:authorize_fn` — optional `(mod, cwd, opts -> {:ok, String.t()} | {:error, String.t()})`
      override for testing OAuth flows
  """
  @spec run([String.t()], keyword()) :: :ok | {:error, String.t()}
  def run(tokens, opts \\ []) when is_list(tokens) do
    ctx = build_context(opts)
    {flags, positional} = Enum.split_with(tokens, &String.starts_with?(&1, "--"))

    case resolve_target(positional, ctx) do
      :cancelled ->
        ctx.emit.(Formatter.format_info("Integration setup cancelled."))
        :ok

      {:error, msg} ->
        ctx.emit.(Formatter.format_error(msg))
        {:error, msg}

      {:ok, id, source} ->
        dispatch_setup(id, source, flags, ctx)
    end
  end

  # ---------------------------------------------------------------------
  # Target resolution
  # ---------------------------------------------------------------------

  defp build_context(opts) do
    %{
      cwd: Keyword.get(opts, :cwd, File.cwd!()),
      server: Keyword.get(opts, :server, Manager),
      emit: Keyword.get(opts, :io_fn, &IO.puts/1),
      prompt_fn: Keyword.get(opts, :prompt_fn, &IO.gets/1),
      authorize_fn: Keyword.get(opts, :authorize_fn, &default_authorize/3)
    }
  end

  defp resolve_target([], ctx) do
    catalog = build_catalog()
    print_catalog(catalog, ctx.emit)

    case read_prompt(
           ctx.prompt_fn,
           "Select an integration (number, ID, .exs path, or MCP URL; blank to cancel): "
         ) do
      :eof ->
        :cancelled

      "" ->
        :cancelled

      answer ->
        resolve_catalog_answer(answer, catalog)
    end
  end

  defp resolve_target(positional, _ctx), do: parse_positional(positional)

  defp build_catalog do
    builtins =
      Manager.builtins()
      |> Enum.sort_by(fn {id, _mod} -> id end)
      |> Enum.map(fn {id, mod} -> {id, :builtin, mod.description()} end)

    presets =
      Manager.mcp_presets()
      |> Enum.sort_by(fn {id, _meta} -> id end)
      |> Enum.map(fn {id, meta} -> {id, :mcp_preset, meta.description} end)

    builtins ++ presets
  end

  defp print_catalog(catalog, emit) do
    rows =
      catalog
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {{id, kind, desc}, idx} ->
        kind_label = if kind == :builtin, do: "built-in", else: "MCP preset"
        "| #{idx} | `#{id}` | #{kind_label} | #{desc} |"
      end)

    md = """
    ### Integration Setup

    | # | ID | Type | Description |
    | --- | --- | --- | --- |
    #{rows}

    *You can also enter a custom `.exs` module path or remote `https://...` MCP URL.*
    """

    emit.("\n" <> Formatter.format_markdown(md) <> "\n")
  end

  defp resolve_catalog_answer(answer, catalog) do
    case Integer.parse(answer) do
      {num, ""} when num >= 1 and num <= length(catalog) ->
        {id, _kind, _desc} = Enum.at(catalog, num - 1)
        {:ok, id, id}

      _ ->
        answer
        |> String.split(~r/\s+/, trim: true)
        |> parse_positional()
    end
  end

  defp parse_positional([single]) do
    if String.ends_with?(single, ".exs") or String.ends_with?(single, ".ex") or
         http_url?(single) do
      {:ok, :auto, single}
    else
      {:ok, single, single}
    end
  end

  defp parse_positional([id, source]), do: {:ok, id, source}

  defp parse_positional(_) do
    {:error, "Usage: /integration setup [id|path|url] [source|url] [--global|--project]"}
  end

  # ---------------------------------------------------------------------
  # Dispatch
  # ---------------------------------------------------------------------

  defp dispatch_setup(id, source, flags, ctx) do
    case Map.fetch(Manager.mcp_presets(), source) do
      {:ok, %{url: url, description: desc}} ->
        resolved_id = if id == :auto, do: source, else: id
        setup_http_mcp(resolved_id, url, desc, flags, ctx)

      :error ->
        if http_url?(source) do
          resolved_id = if id == :auto, do: infer_id_from_url(source), else: id
          setup_http_mcp(resolved_id, source, "Remote HTTP MCP server", flags, ctx)
        else
          setup_module(id, source, flags, ctx)
        end
    end
  end

  # ---------------------------------------------------------------------
  # Module integration setup
  # ---------------------------------------------------------------------

  defp setup_module(id, source, flags, ctx) do
    case inspect_module_source(id, source, ctx) do
      {:ok, info} ->
        resolved_id = if id == :auto, do: info.id, else: id
        print_setup_banner(resolved_id, info.description, ctx.emit)

        with {:ok, scope} <- resolve_scope(flags, ctx),
             existing_cfg = load_existing_entry(resolved_id, ctx.cwd),
             {:ok, cred_fields, auth_mode} <-
               select_credential_fields(info, ctx),
             {:ok, creds} <-
               collect_credentials(resolved_id, cred_fields, existing_cfg, ctx),
             cred_keys = MapSet.new(cred_fields, & &1.key),
             {:ok, collected_opts} <-
               collect_options(info.schema, existing_cfg, cred_keys, ctx) do
          activate_and_finalize(
            resolved_id,
            info,
            scope,
            creds,
            collected_opts,
            auth_mode,
            ctx
          )
        else
          :cancelled ->
            ctx.emit.(Formatter.format_info("Integration setup cancelled."))
            :ok
        end

      {:error, reason} ->
        ctx.emit.(Formatter.format_error(reason))
        {:error, reason}
    end
  end

  defp inspect_module_source(id, source, ctx) do
    case Manager.inspect_source(source, ctx.cwd) do
      {:ok, info} ->
        {:ok, info}

      {:error, reason} ->
        lookup_id = if id == :auto, do: source, else: id

        case safe_manager_get(lookup_id, ctx.server) do
          {:ok, %{source: existing_source}} when is_binary(existing_source) ->
            Manager.inspect_source(existing_source, ctx.cwd)

          _ ->
            {:error, reason}
        end
    end
  end

  defp safe_manager_get(id, server) do
    Manager.get(id, server)
  catch
    :exit, _ -> :error
  end

  defp select_credential_fields(%{module: GoogleDrive, schema: schema}, ctx) do
    all_fields = Map.get(schema, :credentials, [])

    ctx.emit.(
      Formatter.format_info(
        "Google Drive authentication methods:\n" <>
          "  1. OAuth2 browser sign-in (client_id + client_secret) [recommended]\n" <>
          "  2. Direct access token\n" <>
          "  3. Google Service Account JSON"
      )
    )

    case read_prompt(ctx.prompt_fn, "Choose auth method [1/2/3, default 1]: ") do
      :eof ->
        :cancelled

      raw ->
        key = if raw == "", do: "1", else: String.downcase(raw)

        {mode, allowed_keys} =
          Map.get(@gdrive_auth_modes, key, {:oauth, ["client_id", "client_secret"]})

        selected = Enum.filter(all_fields, &(&1.key in allowed_keys))
        {:ok, selected, mode}
    end
  end

  defp select_credential_fields(%{schema: schema}, _ctx) do
    {:ok, Map.get(schema, :credentials, []), :standard}
  end

  defp activate_and_finalize(id, info, scope, creds, collected_opts, auth_mode, ctx) do
    add_opts = [
      scope: scope,
      cwd: ctx.cwd,
      credentials: creds,
      options: collected_opts,
      server: ctx.server
    ]

    case Manager.add(id, info.source, add_opts) do
      {:ok, entry} ->
        ctx.emit.(
          Formatter.format_success(
            "Integration '#{entry.id}' (#{scope}) activated with #{length(entry.tools)} tool(s): " <>
              Enum.join(entry.tools, ", ")
          )
        )

        maybe_run_health_check(entry.id, ctx)
        :ok

      {:error, reason} ->
        handle_post_add_error(id, info.module, scope, reason, auth_mode, ctx)
    end
  end

  defp handle_post_add_error(id, mod, scope, reason, :oauth, ctx) do
    if function_exported?(mod, :authorize, 2) do
      ctx.emit.(
        Formatter.format_info(
          "Saved '#{id}' configuration (#{scope}). Complete OAuth2 authorization to activate it."
        )
      )

      if confirm?(
           ctx.prompt_fn,
           "Run interactive OAuth2 browser authorization now? [Y/n]: ",
           true
         ) do
        run_oauth_and_verify(id, mod, ctx)
      else
        ctx.emit.(
          Formatter.format_info("Run `/integration auth #{id}` when you are ready to authorize.")
        )

        :ok
      end
    else
      ctx.emit.(Formatter.format_error("Failed to activate '#{id}': #{reason}"))
      {:error, reason}
    end
  end

  defp handle_post_add_error(id, _mod, _scope, reason, _auth_mode, ctx) do
    ctx.emit.(Formatter.format_error("Failed to activate '#{id}': #{reason}"))
    {:error, reason}
  end

  defp run_oauth_and_verify(id, mod, ctx) do
    case ctx.authorize_fn.(mod, ctx.cwd, io_fn: ctx.emit) do
      {:ok, msg} ->
        _ = Manager.reload(id, ctx.server)
        ctx.emit.(Formatter.format_success(msg))
        maybe_run_health_check(id, ctx)
        :ok

      {:error, reason} ->
        ctx.emit.(Formatter.format_error("OAuth authorization failed for '#{id}': #{reason}"))
        {:error, reason}
    end
  end

  defp default_authorize(mod, cwd, opts), do: mod.authorize(cwd, opts)

  # ---------------------------------------------------------------------
  # Remote HTTP MCP setup
  # ---------------------------------------------------------------------

  defp setup_http_mcp(id, url, description, flags, ctx) do
    print_setup_banner(id, "#{description} (#{url})", ctx.emit)

    with {:ok, scope} <- resolve_scope(flags, ctx),
         {:ok, creds} <- prompt_mcp_bearer(id, ctx),
         {:ok, headers} <- prompt_mcp_header(ctx),
         {:ok, mcp_opts} <- prompt_mcp_timeout(ctx) do
      case Manager.add(id, url,
             scope: scope,
             cwd: ctx.cwd,
             credentials: creds,
             headers: headers,
             options: mcp_opts,
             server: ctx.server
           ) do
        {:ok, entry} ->
          ctx.emit.(
            Formatter.format_success(
              "Remote MCP integration '#{entry.id}' (#{scope}) connected with #{length(entry.tools)} tool(s): " <>
                Enum.join(entry.tools, ", ")
            )
          )

          maybe_run_health_check(entry.id, ctx)
          :ok

        {:error, reason} ->
          ctx.emit.(Formatter.format_error("Failed to connect '#{id}': #{reason}"))
          {:error, reason}
      end
    else
      :cancelled ->
        ctx.emit.(Formatter.format_info("Integration setup cancelled."))
        :ok
    end
  end

  defp prompt_mcp_bearer(id, ctx) do
    prompt =
      "Bearer token for #{id} [optional; paste token, env:VAR, or keyring:#{id}.bearer_token; blank for none]: "

    case read_prompt(ctx.prompt_fn, prompt) do
      :eof -> :cancelled
      "" -> {:ok, %{}}
      val -> {:ok, %{"bearer_token" => val}}
    end
  end

  defp prompt_mcp_header(ctx) do
    case read_prompt(
           ctx.prompt_fn,
           "Extra HTTP header (Name: Value) [optional, blank to skip]: "
         ) do
      :eof ->
        :cancelled

      "" ->
        {:ok, %{}}

      raw ->
        case String.split(raw, ":", parts: 2) do
          [name, value] ->
            trimmed_name = String.trim(name)
            trimmed_val = String.trim(value)

            if trimmed_name != "" and trimmed_val != "" do
              {:ok, %{trimmed_name => trimmed_val}}
            else
              {:ok, %{}}
            end

          _ ->
            ctx.emit.(
              Formatter.format_info("Ignoring malformed header (expected 'Name: Value').")
            )

            {:ok, %{}}
        end
    end
  end

  defp prompt_mcp_timeout(ctx) do
    case read_prompt(ctx.prompt_fn, "Request timeout in ms [30000]: ") do
      :eof ->
        :cancelled

      "" ->
        {:ok, %{}}

      raw ->
        case Integer.parse(raw) do
          {ms, ""} when ms > 0 ->
            {:ok, %{"timeout" => ms}}

          _ ->
            ctx.emit.(
              Formatter.format_info("Invalid timeout '#{raw}', keeping default 30000 ms.")
            )

            {:ok, %{}}
        end
    end
  end

  # ---------------------------------------------------------------------
  # Interactive prompts: scope, credentials, options, health check
  # ---------------------------------------------------------------------

  defp resolve_scope(flags, ctx) do
    cond do
      "--project" in flags or "--local" in flags ->
        {:ok, :project}

      "--global" in flags ->
        {:ok, :global}

      true ->
        case read_prompt(
               ctx.prompt_fn,
               "Scope — global (~/.yoke) or project (./.yoke) [global]: "
             ) do
          :eof ->
            :cancelled

          raw ->
            {:ok, parse_scope(raw)}
        end
    end
  end

  defp parse_scope(raw) do
    case String.downcase(raw) do
      s when s in ["project", "local", "p", "l"] -> :project
      _ -> :global
    end
  end

  defp collect_credentials(id, fields, existing_cfg, ctx) do
    Enum.reduce_while(fields, {:ok, %{}}, fn field, {:ok, acc} ->
      case prompt_credential_field(id, field, existing_cfg, ctx) do
        :cancelled -> {:halt, :cancelled}
        :keep -> {:cont, {:ok, acc}}
        {:set, value} -> {:cont, {:ok, Map.put(acc, field.key, value)}}
      end
    end)
  end

  defp prompt_credential_field(id, field, existing_cfg, ctx) do
    status = existing_credential_status(id, field, existing_cfg, ctx.cwd)
    prompt = build_credential_prompt(id, field, status)

    case read_prompt(ctx.prompt_fn, prompt) do
      :eof ->
        :cancelled

      "" ->
        handle_blank_credential(field, status, prompt, ctx)

      val ->
        {:set, val}
    end
  end

  defp handle_blank_credential(field, status, prompt, ctx) do
    required? = Map.get(field, :required, true)

    if required? and status == :missing do
      ctx.emit.(Formatter.format_info("'#{field.key}' is required for this integration."))

      case read_prompt(ctx.prompt_fn, prompt) do
        :eof -> :cancelled
        "" -> :keep
        val -> {:set, val}
      end
    else
      :keep
    end
  end

  defp existing_credential_status(id, field, existing_cfg, cwd) do
    key = field.key
    env_var = Map.get(field, :env)
    secret? = Map.get(field, :secret, true)
    cfg_val = get_in(existing_cfg, ["credentials", key])

    cond do
      is_binary(cfg_val) and cfg_val != "" ->
        if secret?, do: {:configured, "already configured"}, else: {:configured, cfg_val}

      match?({:ok, _}, Credentials.fetch_secret(id, key, cwd)) ->
        {:configured, "already stored"}

      is_binary(env_var) and System.get_env(env_var) not in [nil, ""] ->
        {:configured, "from env:#{env_var}"}

      true ->
        :missing
    end
  end

  defp build_credential_prompt(id, field, status) do
    key = field.key
    env_var = Map.get(field, :env)
    required? = Map.get(field, :required, true)
    secret? = Map.get(field, :secret, true)
    doc = Map.get(field, :doc)

    doc_part = if doc, do: " — #{doc}", else: ""

    meta_part =
      case status do
        {:configured, label} ->
          "#{label}; Enter to keep"

        :missing ->
          req = if required?, do: "required", else: "optional"
          env = if env_var, do: ", or env:#{env_var}", else: ""
          ref = if secret?, do: ", keyring:#{id}.#{key}", else: ""
          "#{req}#{env}#{ref}"
      end

    "#{key}#{doc_part} [#{meta_part}]: "
  end

  defp collect_options(schema, existing_cfg, skip_keys, ctx) do
    fields =
      schema
      |> Map.get(:options, [])
      |> Enum.reject(fn field -> MapSet.member?(skip_keys, field.key) end)

    Enum.reduce_while(fields, {:ok, %{}}, fn field, {:ok, acc} ->
      case prompt_option_field(field, existing_cfg, ctx) do
        :cancelled -> {:halt, :cancelled}
        :keep -> {:cont, {:ok, acc}}
        {:set, value} -> {:cont, {:ok, Map.put(acc, field.key, value)}}
      end
    end)
  end

  defp prompt_option_field(field, existing_cfg, ctx) do
    key = field.key
    default = Map.get(field, :default)
    current = get_in(existing_cfg, ["options", key])
    display_val = format_option_default(if(is_nil(current), do: default, else: current))
    doc_part = if field[:doc], do: " — #{field[:doc]}", else: ""

    case read_prompt(ctx.prompt_fn, "Option #{key}#{doc_part} [#{display_val}]: ") do
      :eof -> :cancelled
      "" -> :keep
      raw -> {:set, coerce_option_value(raw, default, ctx.emit)}
    end
  end

  defp format_option_default(nil), do: "none"
  defp format_option_default(""), do: "none"
  defp format_option_default(list) when is_list(list), do: Enum.join(list, ", ")
  defp format_option_default(other), do: to_string(other)

  defp coerce_option_value(raw, default, emit) when is_integer(default) do
    case Integer.parse(raw) do
      {int, ""} ->
        int

      _ ->
        emit.(
          Formatter.format_info("Expected an integer for '#{raw}', keeping default #{default}.")
        )

        default
    end
  end

  defp coerce_option_value(raw, default, _emit) when is_boolean(default) do
    String.downcase(raw) in ["true", "yes", "y", "1"]
  end

  defp coerce_option_value(raw, default, _emit) when is_list(default) do
    String.split(raw, ~r/[,\s]+/, trim: true)
  end

  defp coerce_option_value(raw, _default, _emit), do: raw

  defp maybe_run_health_check(id, ctx) do
    if confirm?(ctx.prompt_fn, "Run connectivity health check now? [Y/n]: ", true) do
      case Manager.test(id, ctx.server) do
        {:ok, msg} ->
          ctx.emit.(Formatter.format_success(msg))

        {:error, reason} ->
          ctx.emit.(Formatter.format_error("Health check failed for '#{id}': #{reason}"))
      end
    end
  end

  # ---------------------------------------------------------------------
  # Utilities
  # ---------------------------------------------------------------------

  defp print_setup_banner(id, description, emit) do
    hint = Map.get(@setup_hints, id)
    hint_line = if hint, do: "\n> #{hint}\n", else: ""

    md = """
    ### Setup: `#{id}`

    #{description}
    #{hint_line}
    """

    emit.("\n" <> Formatter.format_markdown(md))
  end

  defp load_existing_entry(id, cwd) do
    case Config.load_config(cwd) |> get_in(["integrations", id]) do
      entry when is_map(entry) -> entry
      _ -> %{}
    end
  end

  defp confirm?(prompt_fn, prompt, default_yes?) do
    case read_prompt(prompt_fn, prompt) do
      :eof -> false
      "" -> default_yes?
      raw -> String.downcase(raw) in ["y", "yes"]
    end
  end

  defp read_prompt(prompt_fn, text) do
    case prompt_fn.(text) do
      val when is_binary(val) -> String.trim(val)
      _ -> :eof
    end
  end

  defp http_url?(val) when is_binary(val) do
    String.starts_with?(val, "http://") or String.starts_with?(val, "https://")
  end

  defp http_url?(_), do: false

  defp infer_id_from_url(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" ->
        host
        |> String.split(".")
        |> Enum.reject(&(&1 in ["www", "mcp", "api"]))
        |> List.first() || "mcp"

      _ ->
        "mcp"
    end
  end
end
