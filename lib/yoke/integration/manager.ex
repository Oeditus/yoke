defmodule Yoke.Integration.Manager do
  @moduledoc """
  Manages discovery, lifecycle, hot-reloading, and tool registration for Yoke
  integrations across system-wide (`~/.yoke/`) and per-project (`./.yoke/`)
  scopes.

  Integrations are discovered from:

    1. Configured entries under `"integrations"` in `~/.yoke/config.json` and
       `./.yoke/config.json` (project entries deep-merge over global ones).
    2. Integration modules (`.ex` / `.exs` implementing
       `Yoke.Integration.Behaviour`) placed in `./.yoke/integrations/` or
       `~/.yoke/integrations/`.
    3. Built-in integrations under `Yoke.Integration.Builtins.*` (activated
       when referenced in config or via `/integrations add`).

  Each active integration's tools are tagged with `integration: id` and
  registered with `Yoke.Plugin.Loader` via `register_tool_set/2`, so sessions
  receive live `{:tools_reloaded, ...}` updates without dropping state.
  """

  use GenServer
  require Logger

  alias Yoke.Config
  alias Yoke.Integration.Credentials
  alias Yoke.MCP.HTTPClient
  alias Yoke.Plugin.Loader, as: PluginLoader

  @name __MODULE__

  @builtins %{
    "confluence" => Yoke.Integration.Builtins.Confluence,
    "db" => Yoke.Integration.Builtins.Database,
    "figma" => Yoke.Integration.Builtins.Figma,
    "gdrive" => Yoke.Integration.Builtins.GoogleDrive,
    "github" => Yoke.Integration.Builtins.GitHub,
    "gitlab" => Yoke.Integration.Builtins.GitLab,
    "hex" => Yoke.Integration.Builtins.Hex,
    "jira" => Yoke.Integration.Builtins.Jira,
    "obsidian" => Yoke.Integration.Builtins.Obsidian,
    "sentry" => Yoke.Integration.Builtins.Sentry,
    "slack" => Yoke.Integration.Builtins.Slack
  }

  @mcp_presets %{
    "linear" => %{
      url: "https://mcp.linear.app/mcp",
      description: "Linear issue tracker (official remote MCP)"
    },
    "notion" => %{
      url: "https://mcp.notion.com/mcp",
      description: "Notion workspace (official remote MCP)"
    },
    "stripe" => %{
      url: "https://mcp.stripe.com",
      description: "Stripe payments & billing (official remote MCP)"
    },
    "cloudflare" => %{
      url: "https://docs.mcp.cloudflare.com/mcp",
      description: "Cloudflare Docs (official remote MCP)"
    }
  }

  @type status :: :active | :disabled | :unconfigured | :error
  @type scope :: :global | :project | :both | :builtin

  @type entry :: %{
          id: String.t(),
          description: String.t(),
          module: module() | nil,
          source: String.t() | nil,
          scope: scope(),
          status: status(),
          tools: [String.t()],
          error: String.t() | nil,
          state: term()
        }

  # ---------------------------------------------------------------------
  # Client API
  # ---------------------------------------------------------------------

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, @name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns the map of built-in integration IDs to their Elixir modules."
  @spec builtins() :: %{String.t() => module()}
  def builtins, do: @builtins

  @doc "Returns the catalog of official remote HTTP MCP presets."
  @spec mcp_presets() :: %{String.t() => %{url: String.t(), description: String.t()}}
  def mcp_presets, do: @mcp_presets

  @doc "Returns the global integrations directory (`~/.yoke/integrations`)."
  @spec global_dir() :: String.t()
  def global_dir do
    case Application.get_env(:yoke, :global_integrations_dir) do
      dir when is_binary(dir) and dir != "" -> Path.expand(dir)
      _ -> Path.expand("~/.yoke/integrations")
    end
  end

  @doc "Returns the project-local integrations directory (`<cwd>/.yoke/integrations`)."
  @spec local_dir(String.t()) :: String.t()
  def local_dir(cwd \\ ".") do
    Path.join(Path.expand(cwd), ".yoke/integrations")
  end

  @doc """
  Discovers and loads all configured and dropped-in integrations for `cwd`.
  Safe to call repeatedly (reconciles active integrations cleanly).
  """
  @spec load_all(String.t(), GenServer.server()) :: {:ok, [map()]}
  def load_all(cwd \\ ".", server \\ @name) do
    GenServer.call(server, {:load_all, Path.expand(cwd)}, :infinity)
  end

  @doc "Lists all known integrations (active, disabled, unconfigured, or errored)."
  @spec list(GenServer.server()) :: [map()]
  def list(server \\ @name) do
    if server_alive?(server) do
      GenServer.call(server, :list)
    else
      []
    end
  catch
    :exit, _ -> []
  end

  @doc "Returns the public summary for a single integration by `id`."
  @spec get(String.t(), GenServer.server()) :: {:ok, map()} | :error
  def get(id, server \\ @name) when is_binary(id) do
    GenServer.call(server, {:get, id})
  end

  @doc """
  Compiles/resolves a source (`\"builtin:figma\"`, file path, or module name)
  and returns its metadata and `config_schema/0` without activating it.
  """
  @spec inspect_source(String.t(), String.t()) ::
          {:ok,
           %{
             id: String.t(),
             description: String.t(),
             module: module(),
             schema: map(),
             source: String.t()
           }}
          | {:error, String.t()}
  def inspect_source(source, cwd \\ ".") when is_binary(source) do
    with {:ok, mod, normalized_source} <- resolve_module_from_source(source, cwd) do
      {:ok,
       %{
         id: mod.id(),
         description: mod.description(),
         module: mod,
         schema: mod.config_schema(),
         source: normalized_source
       }}
    end
  end

  @doc """
  Configures and activates an integration, persisting its non-secret entry in
  global (`~/.yoke/config.json`) or project (`.yoke/config.json`) config and
  storing any provided secret credentials in the `0600` credentials store.

  ## Options
    * `:scope` — `:global` (default) or `:project`
    * `:cwd` — workspace root (default `"."`)
    * `:credentials` — map of credential key => value (saved to `0600` store
      unless already a reference like `"env:..."`, `"secret:..."`, `"file:..."`)
    * `:options` — map of integration options
    * `:server` — GenServer name/pid (default `Yoke.Integration.Manager`)
  """
  @spec add(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def add(id, source, opts \\ []) when is_binary(id) and is_binary(source) do
    server = Keyword.get(opts, :server, @name)
    GenServer.call(server, {:add, id, source, opts}, :infinity)
  end

  @doc "Runs `health_check/1` on an active integration."
  @spec test(String.t(), GenServer.server()) :: {:ok, String.t()} | {:error, String.t()}
  def test(id, server \\ @name) when is_binary(id) do
    GenServer.call(server, {:test, id}, :infinity)
  end

  @doc "Hot-reloads a single integration (recompiles file if applicable, re-runs `init/1`)."
  @spec reload(String.t(), GenServer.server()) :: {:ok, map()} | {:error, String.t()}
  def reload(id, server \\ @name) when is_binary(id) do
    GenServer.call(server, {:reload, id}, :infinity)
  end

  @doc "Hot-reloads all integrations for the current workspace."
  @spec reload_all(GenServer.server()) :: {:ok, [map()]}
  def reload_all(server \\ @name) do
    GenServer.call(server, :reload_all, :infinity)
  end

  @doc "Enables or disables an integration in global or project config and reconciles live."
  @spec set_enabled(String.t(), boolean(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def set_enabled(id, enabled?, opts \\ [])
      when is_binary(id) and is_boolean(enabled?) do
    server = Keyword.get(opts, :server, @name)
    GenServer.call(server, {:set_enabled, id, enabled?, opts}, :infinity)
  end

  @doc "Removes an integration from global or project config and unregisters its tools."
  @spec remove(String.t(), keyword()) :: :ok | {:error, String.t()}
  def remove(id, opts \\ []) when is_binary(id) do
    server = Keyword.get(opts, :server, @name)
    GenServer.call(server, {:remove, id, opts}, :infinity)
  end

  # ---------------------------------------------------------------------
  # Server Callbacks
  # ---------------------------------------------------------------------

  @impl true
  def init(opts) do
    cwd = Path.expand(Keyword.get(opts, :cwd, File.cwd!()))

    auto_load? =
      Keyword.get(opts, :auto_load, Application.get_env(:yoke, :auto_load_integrations, true))

    state = %{
      cwd: cwd,
      entries: %{}
    }

    if auto_load? do
      send(self(), :auto_load)
    end

    {:ok, state}
  end

  @impl true
  def handle_info(:auto_load, state) do
    new_state = reconcile_all(state)
    {:noreply, new_state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call({:load_all, cwd}, _from, state) do
    new_state = reconcile_all(%{state | cwd: cwd})
    {:reply, {:ok, public_list(new_state.entries)}, new_state}
  end

  def handle_call(:list, _from, state) do
    {:reply, public_list(state.entries), state}
  end

  def handle_call({:get, id}, _from, state) do
    case Map.fetch(state.entries, id) do
      {:ok, entry} -> {:reply, {:ok, public_entry(entry)}, state}
      :error -> {:reply, :error, state}
    end
  end

  def handle_call({:add, id, source, opts}, _from, state) do
    scope = Keyword.get(opts, :scope, :global)
    cwd = Path.expand(Keyword.get(opts, :cwd, state.cwd))
    raw_creds = Keyword.get(opts, :credentials, %{})
    raw_opts = Keyword.get(opts, :options, %{})
    raw_headers = Keyword.get(opts, :headers, %{})

    resolved_source =
      case Map.fetch(@mcp_presets, source) do
        {:ok, %{url: url}} -> url
        :error -> source
      end

    if http_url?(resolved_source) do
      add_mcp_http_integration(
        id,
        resolved_source,
        raw_creds,
        raw_headers,
        raw_opts,
        scope,
        cwd,
        state
      )
    else
      add_module_integration(id, resolved_source, raw_creds, raw_opts, scope, cwd, state)
    end
  end

  def handle_call({:test, id}, _from, state) do
    case Map.fetch(state.entries, id) do
      {:ok, %{status: :active, module: mod, state: mod_state}} ->
        result = run_health_check(id, mod, mod_state)
        {:reply, result, state}

      {:ok, %{status: status, error: err}} ->
        msg = err || "Integration '#{id}' is #{status}"
        {:reply, {:error, msg}, state}

      :error ->
        {:reply, {:error, "Unknown integration '#{id}'"}, state}
    end
  end

  def handle_call({:reload, id}, _from, state) do
    new_state = reconcile_all(state)

    case Map.fetch(new_state.entries, id) do
      {:ok, entry} -> {:reply, {:ok, public_entry(entry)}, new_state}
      :error -> {:reply, {:error, "Unknown integration '#{id}'"}, new_state}
    end
  end

  def handle_call(:reload_all, _from, state) do
    new_state = reconcile_all(state)
    {:reply, {:ok, public_list(new_state.entries)}, new_state}
  end

  def handle_call({:set_enabled, id, enabled?, opts}, _from, state) do
    scope = Keyword.get(opts, :scope, :project)
    cwd = Path.expand(Keyword.get(opts, :cwd, state.cwd))

    case update_config_enabled(id, enabled?, scope, cwd) do
      {:ok, _path} ->
        new_state = reconcile_all(%{state | cwd: cwd})

        case Map.fetch(new_state.entries, id) do
          {:ok, entry} -> {:reply, {:ok, public_entry(entry)}, new_state}
          :error -> {:reply, {:error, "Integration '#{id}' not found"}, new_state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:remove, id, opts}, _from, state) do
    scope = Keyword.get(opts, :scope, :global)
    cwd = Path.expand(Keyword.get(opts, :cwd, state.cwd))
    delete_creds? = Keyword.get(opts, :delete_credentials, false)

    case remove_config_entry(id, scope, cwd) do
      :ok ->
        if delete_creds? do
          _ = Credentials.delete(id, nil, scope: scope, cwd: cwd)
        end

        new_state = reconcile_all(%{state | cwd: cwd})
        {:reply, :ok, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.entries, fn {_id, entry} ->
      safe_terminate_entry(entry)
    end)

    :ok
  end

  # ---------------------------------------------------------------------
  # Reconciliation & activation
  # ---------------------------------------------------------------------

  defp reconcile_all(state) do
    cwd = state.cwd

    # Teardown previously active entries cleanly before reloading
    Enum.each(state.entries, fn {id, entry} ->
      safe_terminate_entry(entry)
      unregister_tools(id)
    end)

    discovered = discover_files(cwd)
    {configured, scopes} = load_configured_entries(cwd)

    all_ids =
      (Map.keys(configured) ++ Map.keys(discovered))
      |> Enum.uniq()
      |> Enum.sort()

    entries =
      Enum.reduce(all_ids, %{}, fn id, acc ->
        cfg_entry = Map.get(configured, id, %{})
        disc_entry = Map.get(discovered, id)
        scope = resolve_scope(id, scopes, disc_entry)

        entry = activate_one(id, cfg_entry, disc_entry, scope, cwd)
        Map.put(acc, id, entry)
      end)

    %{state | entries: entries}
  end

  defp activate_one(id, cfg_entry, disc_entry, scope, cwd) do
    enabled? = Map.get(cfg_entry, "enabled", true) != false
    mcp_http? = Map.get(cfg_entry, "type") == "mcp_http" or http_url?(Map.get(cfg_entry, "url"))
    source = Map.get(cfg_entry, "source") || (disc_entry && disc_entry.path) || builtin_source(id)

    cond do
      not enabled? ->
        %{
          id: id,
          description: (disc_entry && disc_entry.description) || "Disabled integration",
          module: nil,
          source: Map.get(cfg_entry, "url") || source,
          scope: scope,
          status: :disabled,
          tools: [],
          error: nil,
          state: nil
        }

      mcp_http? ->
        activate_mcp_http(id, cfg_entry, scope, cwd)

      is_nil(source) ->
        %{
          id: id,
          description: "Missing integration source",
          module: nil,
          source: nil,
          scope: scope,
          status: :error,
          tools: [],
          error:
            "No module found for '#{id}'. Set \"source\" or place #{id}.exs in .yoke/integrations/ or ~/.yoke/integrations/.",
          state: nil
        }

      true ->
        load_and_init(id, source, cfg_entry, scope, cwd)
    end
  end

  defp activate_mcp_http(id, cfg_entry, scope, cwd) do
    url = Map.get(cfg_entry, "url")
    headers = Map.get(cfg_entry, "headers", %{})
    options = Map.get(cfg_entry, "options", %{})
    timeout = Map.get(options, "timeout", 30_000)
    req_plug = Map.get(options, "req_plug") || Application.get_env(:yoke, :mcp_http_test_plug)

    connect_opts =
      [headers: headers, cwd: cwd, timeout: timeout]
      |> then(fn o -> if req_plug, do: Keyword.put(o, :req_plug, req_plug), else: o end)

    with {:ok, client} <- HTTPClient.connect(url, connect_opts),
         {:ok, mcp_tools, client} <- HTTPClient.list_tools(client) do
      tagged_tools =
        Enum.map(mcp_tools, fn t ->
          raw_name = t["name"]

          tool_name =
            if String.starts_with?(raw_name, "#{id}_") or
                 String.starts_with?(raw_name, "mcp_#{id}_"),
               do: raw_name,
               else: "#{id}_#{raw_name}"

          read_only? = get_in(t, ["annotations", "readOnlyHint"]) == true

          %{
            name: tool_name,
            description: Map.get(t, "description", "Remote MCP tool from #{id}"),
            parameters: Map.get(t, "inputSchema", %{"type" => "object", "properties" => %{}}),
            read_only: read_only?,
            integration: id,
            execute: fn args -> HTTPClient.call_tool(client, raw_name, args) end
          }
        end)

      register_tools(id, tagged_tools)
      tool_names = Enum.map(tagged_tools, & &1.name)
      server_name = get_in(client.server_info || %{}, ["name"]) || url

      %{
        id: id,
        description: "Remote MCP server (#{server_name})",
        module: HTTPClient,
        source: url,
        scope: scope,
        status: :active,
        tools: tool_names,
        error: nil,
        state: client
      }
    else
      {:error, reason} ->
        Logger.warning("[Integration.Manager] Remote MCP '#{id}' (#{url}) failed: #{reason}")

        %{
          id: id,
          description: "Remote MCP server (#{url})",
          module: HTTPClient,
          source: url,
          scope: scope,
          status: :error,
          tools: [],
          error: reason,
          state: nil
        }
    end
  end

  defp add_module_integration(id, source, raw_creds, raw_opts, scope, cwd, state) do
    case resolve_module_from_source(source, cwd) do
      {:ok, mod, normalized_source} ->
        schema = mod.config_schema()

        with {:ok, config_creds} <- persist_credentials(id, raw_creds, schema, scope, cwd),
             {:ok, _path} <-
               persist_config_entry(id, normalized_source, config_creds, raw_opts, scope, cwd) do
          reply_after_add(id, cwd, state)
        else
          {:error, reason} -> {:reply, {:error, reason}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp add_mcp_http_integration(id, url, raw_creds, raw_headers, raw_opts, scope, cwd, state) do
    with {:ok, config_headers} <-
           persist_http_headers(id, raw_creds, raw_headers, scope, cwd),
         {:ok, _path} <-
           persist_mcp_http_entry(id, url, config_headers, raw_opts, scope, cwd) do
      reply_after_add(id, cwd, state)
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp reply_after_add(id, cwd, state) do
    new_state = reconcile_all(%{state | cwd: cwd})

    case Map.fetch(new_state.entries, id) do
      {:ok, %{status: :active} = entry} ->
        {:reply, {:ok, public_entry(entry)}, new_state}

      {:ok, %{error: err}} ->
        {:reply, {:error, err || "Integration '#{id}' did not activate"}, new_state}

      :error ->
        {:reply, {:error, "Integration '#{id}' was saved but could not be loaded"}, new_state}
    end
  end

  defp persist_http_headers(id, raw_creds, raw_headers, scope, cwd) do
    base_headers = if is_map(raw_headers), do: raw_headers, else: %{}

    case Map.get(raw_creds, "bearer_token") do
      tok when is_binary(tok) and tok != "" ->
        if reference_value?(tok) do
          ref = if String.contains?(tok, "${"), do: tok, else: "${#{tok}}"
          {:ok, Map.put(base_headers, "Authorization", "Bearer #{ref}")}
        else
          case Credentials.put(id, "bearer_token", tok, scope: scope, cwd: cwd) do
            {:ok, _} ->
              {:ok, Map.put(base_headers, "Authorization", "Bearer ${secret:#{id}.bearer_token}")}

            {:error, reason} ->
              {:error, reason}
          end
        end

      _ ->
        {:ok, base_headers}
    end
  end

  defp persist_mcp_http_entry(id, url, headers, opts, scope, cwd) do
    path = config_path_for_scope(scope, cwd)
    cfg = Config.read_json_file(path)
    integrations = Map.get(cfg, "integrations", %{})
    integrations = if is_map(integrations), do: integrations, else: %{}

    existing = Map.get(integrations, id, %{})
    existing = if is_map(existing), do: existing, else: %{}

    entry =
      existing
      |> Map.put("enabled", true)
      |> Map.put("type", "mcp_http")
      |> Map.put("url", url)
      |> maybe_put_nonempty_map("headers", Map.merge(Map.get(existing, "headers", %{}), headers))
      |> maybe_put_nonempty_map("options", Map.merge(Map.get(existing, "options", %{}), opts))

    updated = Map.put(cfg, "integrations", Map.put(integrations, id, entry))
    Config.write_json_atomic(path, updated)
  end

  defp http_url?(val) when is_binary(val) do
    String.starts_with?(val, "http://") or String.starts_with?(val, "https://")
  end

  defp http_url?(_), do: false

  defp load_and_init(id, source, cfg_entry, scope, cwd) do
    case resolve_module_from_source(source, cwd) do
      {:ok, mod, normalized_source} ->
        desc = mod.description()
        schema = mod.config_schema()

        case Credentials.resolve_for_schema(id, schema, cfg_entry, cwd) do
          {:ok, %{credentials: creds, options: opts}} ->
            init_config = %{
              id: id,
              credentials: creds,
              options: opts,
              cwd: cwd
            }

            run_module_init(id, mod, desc, normalized_source, scope, init_config)

          {:error, missing_errors} ->
            %{
              id: id,
              description: desc,
              module: mod,
              source: normalized_source,
              scope: scope,
              status: :unconfigured,
              tools: [],
              error: Enum.join(missing_errors, "; "),
              state: nil
            }
        end

      {:error, reason} ->
        Logger.warning("[Integration.Manager] Failed to load '#{id}': #{reason}")

        %{
          id: id,
          description: "Failed to load",
          module: nil,
          source: source,
          scope: scope,
          status: :error,
          tools: [],
          error: reason,
          state: nil
        }
    end
  end

  defp run_module_init(id, mod, desc, source, scope, init_config) do
    case mod.init(init_config) do
      {:ok, mod_state} ->
        raw_tools = mod.tools(mod_state)

        tagged_tools =
          Enum.map(raw_tools, fn tool ->
            tool
            |> Map.put(:integration, id)
            |> Map.put_new(:read_only, false)
          end)

        register_tools(id, tagged_tools)
        tool_names = Enum.map(tagged_tools, & &1.name)

        %{
          id: id,
          description: desc,
          module: mod,
          source: source,
          scope: scope,
          status: :active,
          tools: tool_names,
          error: nil,
          state: mod_state
        }

      {:error, reason} ->
        msg = if is_binary(reason), do: reason, else: inspect(reason)
        Logger.warning("[Integration.Manager] init/1 failed for '#{id}': #{msg}")

        %{
          id: id,
          description: desc,
          module: mod,
          source: source,
          scope: scope,
          status: :error,
          tools: [],
          error: msg,
          state: nil
        }
    end
  rescue
    e ->
      msg = "Exception during init/1 for '#{id}': #{Exception.message(e)}"
      Logger.warning("[Integration.Manager] #{msg}")

      %{
        id: id,
        description: desc,
        module: mod,
        source: source,
        scope: scope,
        status: :error,
        tools: [],
        error: msg,
        state: nil
      }
  end

  # ---------------------------------------------------------------------
  # Discovery & module resolution
  # ---------------------------------------------------------------------

  defp discover_files(cwd) do
    roots = [
      {:global, global_dir()},
      {:project, local_dir(cwd)}
    ]

    # Global first, project second so project overrides global on matching ID
    Enum.reduce(roots, %{}, fn {scope, dir}, acc ->
      scan_dir(dir, scope, acc)
    end)
  end

  defp scan_dir(dir, scope, acc) do
    if File.dir?(dir) do
      dir
      |> File.ls!()
      |> Enum.filter(&(String.ends_with?(&1, ".exs") or String.ends_with?(&1, ".ex")))
      |> Enum.sort()
      |> Enum.reduce(acc, fn file, inner_acc ->
        path = Path.join(dir, file)

        case compile_integration_file(path) do
          {:ok, mod} ->
            id = mod.id()

            Map.put(inner_acc, id, %{
              id: id,
              description: mod.description(),
              module: mod,
              path: path,
              scope: scope
            })

          {:error, reason} ->
            Logger.warning("[Integration.Manager] Skipping #{path}: #{reason}")
            inner_acc
        end
      end)
    else
      acc
    end
  rescue
    _ -> acc
  end

  defp resolve_module_from_source("builtin:" <> name, _cwd) do
    key = String.trim(name)

    case Map.fetch(@builtins, key) do
      {:ok, mod} ->
        if integration_module?(mod) do
          {:ok, mod, "builtin:#{key}"}
        else
          {:error,
           "Built-in module #{inspect(mod)} does not implement Yoke.Integration.Behaviour"}
        end

      :error ->
        {:error,
         "Unknown built-in integration '#{key}'. Available: #{Enum.join(Map.keys(@builtins), ", ")}"}
    end
  end

  defp resolve_module_from_source(source, cwd) when is_binary(source) do
    trimmed = String.trim(source)

    cond do
      Map.has_key?(@builtins, trimmed) ->
        resolve_module_from_source("builtin:" <> trimmed, cwd)

      String.ends_with?(trimmed, ".ex") or String.ends_with?(trimmed, ".exs") ->
        expanded = expand_source_path(trimmed, cwd)

        case compile_integration_file(expanded) do
          {:ok, mod} -> {:ok, mod, trimmed}
          {:error, reason} -> {:error, reason}
        end

      true ->
        resolve_existing_module_name(trimmed)
    end
  end

  defp resolve_existing_module_name(name) do
    mod =
      if String.starts_with?(name, "Elixir."),
        do: String.to_existing_atom(name),
        else: Module.safe_concat([name])

    if integration_module?(mod) do
      {:ok, mod, inspect(mod)}
    else
      {:error, "Module #{inspect(mod)} does not implement Yoke.Integration.Behaviour"}
    end
  rescue
    ArgumentError ->
      {:error,
       "Integration source '#{name}' not found (expected builtin:<id>, .ex/.exs path, or module name)"}
  end

  defp compile_integration_file(path) do
    if File.regular?(path) do
      try do
        compiled = Code.compile_file(path)
        modules = Enum.map(compiled, fn {mod, _bin} -> mod end)

        case Enum.find(modules, &integration_module?/1) do
          nil ->
            {:error, "No module implementing Yoke.Integration.Behaviour found in #{path}"}

          mod ->
            {:ok, mod}
        end
      rescue
        e -> {:error, "Compilation error in #{path}: #{Exception.message(e)}"}
      end
    else
      {:error, "Integration file not found: #{path}"}
    end
  end

  defp integration_module?(mod) when is_atom(mod) do
    Code.ensure_loaded?(mod) and
      function_exported?(mod, :id, 0) and
      function_exported?(mod, :description, 0) and
      function_exported?(mod, :config_schema, 0) and
      function_exported?(mod, :init, 1) and
      function_exported?(mod, :tools, 1)
  end

  defp integration_module?(_), do: false

  defp builtin_source(id) do
    if Map.has_key?(@builtins, id), do: "builtin:#{id}", else: nil
  end

  defp expand_source_path("~" <> _ = path, _cwd), do: Path.expand(path)
  defp expand_source_path(path, cwd), do: Path.expand(path, cwd)

  # ---------------------------------------------------------------------
  # Config & credential persistence
  # ---------------------------------------------------------------------

  defp load_configured_entries(cwd) do
    global_raw =
      Config.read_json_file(Config.global_config_path()) |> Map.get("integrations", %{})

    local_raw =
      Config.read_json_file(Config.local_config_path(cwd)) |> Map.get("integrations", %{})

    global_raw = if is_map(global_raw), do: global_raw, else: %{}
    local_raw = if is_map(local_raw), do: local_raw, else: %{}

    merged = Config.load_config(cwd) |> Map.get("integrations", %{})
    merged = if is_map(merged), do: merged, else: %{}

    scopes =
      Enum.reduce(Map.keys(merged), %{}, fn id, acc ->
        in_g? = Map.has_key?(global_raw, id)
        in_l? = Map.has_key?(local_raw, id)

        scope =
          cond do
            in_g? and in_l? -> :both
            in_l? -> :project
            true -> :global
          end

        Map.put(acc, id, scope)
      end)

    {merged, scopes}
  end

  defp resolve_scope(id, config_scopes, disc_entry) do
    case Map.get(config_scopes, id) do
      nil -> (disc_entry && disc_entry.scope) || :global
      scope -> scope
    end
  end

  defp persist_credentials(id, raw_creds, schema, scope, cwd) do
    secret_keys =
      schema
      |> Map.get(:credentials, [])
      |> Enum.filter(&Map.get(&1, :secret, true))
      |> Map.new(&{&1.key, true})

    Enum.reduce_while(raw_creds, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      key = to_string(k)

      cond do
        not is_binary(v) or v == "" ->
          {:cont, {:ok, acc}}

        reference_value?(v) ->
          {:cont, {:ok, Map.put(acc, key, v)}}

        Map.get(secret_keys, key, true) ->
          case Credentials.put(id, key, v, scope: scope, cwd: cwd) do
            {:ok, _path} -> {:cont, {:ok, Map.put(acc, key, "secret:#{id}.#{key}")}}
            {:error, reason} -> {:halt, {:error, reason}}
          end

        true ->
          {:cont, {:ok, Map.put(acc, key, v)}}
      end
    end)
  end

  defp reference_value?("env:" <> _), do: true
  defp reference_value?("secret:" <> _), do: true
  defp reference_value?("keyring:" <> _), do: true
  defp reference_value?("file:" <> _), do: true
  defp reference_value?(val), do: String.contains?(val, "${")

  defp persist_config_entry(id, source, creds, opts, scope, cwd) do
    path = config_path_for_scope(scope, cwd)
    cfg = Config.read_json_file(path)
    integrations = Map.get(cfg, "integrations", %{})
    integrations = if is_map(integrations), do: integrations, else: %{}

    existing = Map.get(integrations, id, %{})
    existing = if is_map(existing), do: existing, else: %{}

    entry =
      existing
      |> Map.put("enabled", true)
      |> Map.put("source", source)
      |> maybe_put_nonempty_map(
        "credentials",
        Map.merge(Map.get(existing, "credentials", %{}), creds)
      )
      |> maybe_put_nonempty_map("options", Map.merge(Map.get(existing, "options", %{}), opts))

    updated = Map.put(cfg, "integrations", Map.put(integrations, id, entry))
    Config.write_json_atomic(path, updated)
  end

  defp maybe_put_nonempty_map(map, _key, sub) when map_size(sub) == 0, do: map
  defp maybe_put_nonempty_map(map, key, sub), do: Map.put(map, key, sub)

  defp update_config_enabled(id, enabled?, scope, cwd) do
    path = config_path_for_scope(scope, cwd)
    cfg = Config.read_json_file(path)
    integrations = Map.get(cfg, "integrations", %{})
    integrations = if is_map(integrations), do: integrations, else: %{}

    existing = Map.get(integrations, id, %{})
    existing = if is_map(existing), do: existing, else: %{}

    updated_entry = Map.put(existing, "enabled", enabled?)
    updated = Map.put(cfg, "integrations", Map.put(integrations, id, updated_entry))
    Config.write_json_atomic(path, updated)
  end

  defp remove_config_entry(id, scope, cwd) do
    path = config_path_for_scope(scope, cwd)

    if File.exists?(path) do
      cfg = Config.read_json_file(path)
      integrations = Map.get(cfg, "integrations", %{})

      if is_map(integrations) and Map.has_key?(integrations, id) do
        updated = Map.put(cfg, "integrations", Map.delete(integrations, id))

        case Config.write_json_atomic(path, updated) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end
      else
        :ok
      end
    else
      :ok
    end
  end

  defp config_path_for_scope(:project, cwd), do: Config.local_config_path(cwd)
  defp config_path_for_scope(:global, _cwd), do: Config.global_config_path()

  # ---------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------

  defp run_health_check(_id, HTTPClient, mod_state) do
    HTTPClient.ping(mod_state)
  end

  defp run_health_check(id, mod, mod_state) do
    if function_exported?(mod, :health_check, 1) do
      case mod.health_check(mod_state) do
        :ok -> {:ok, "Integration '#{id}' is healthy."}
        {:ok, msg} -> {:ok, to_string(msg)}
        {:error, reason} -> {:error, if(is_binary(reason), do: reason, else: inspect(reason))}
      end
    else
      {:ok, "Integration '#{id}' is active (no health_check/1 callback defined)."}
    end
  rescue
    e -> {:error, "Health check failed for '#{id}': #{Exception.message(e)}"}
  end

  defp safe_terminate_entry(%{status: :active, module: mod, state: mod_state})
       when not is_nil(mod) do
    if function_exported?(mod, :terminate, 1) do
      mod.terminate(mod_state)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp safe_terminate_entry(_), do: :ok

  defp register_tools(id, tools) do
    if Process.whereis(PluginLoader) do
      PluginLoader.register_tool_set("integration:" <> id, tools)
    end
  catch
    :exit, _ -> :ok
  end

  defp unregister_tools(id) do
    if Process.whereis(PluginLoader) do
      PluginLoader.unregister_tool_set("integration:" <> id)
    end
  catch
    :exit, _ -> :ok
  end

  defp public_list(entries) do
    entries
    |> Map.values()
    |> Enum.sort_by(& &1.id)
    |> Enum.map(&public_entry/1)
  end

  defp public_entry(entry) do
    Map.drop(entry, [:state])
  end

  defp server_alive?(server) when is_pid(server), do: Process.alive?(server)
  defp server_alive?(server) when is_atom(server), do: Process.whereis(server) != nil
  defp server_alive?(_), do: true
end
