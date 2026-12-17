defmodule Yoke.Integration.Credentials do
  @moduledoc """
  Resolves and stores integration credentials without embedding secrets in
  version-controlled `.yoke/config.json` files.

  ## Storage (v1)

  Secrets are stored in `0600`-permissioned JSON files:

    * Project-local (should be gitignored): `<cwd>/.yoke/credentials.local.json`
    * System-wide: `~/.yoke/credentials.json`

  > Note: OS keyring backends (`secret-tool` on Linux, macOS Keychain) are
  > planned as the next step on top of this store interface.

  ## Reference Syntax

  Credential and config values may use any of:

    * `"env:VAR_NAME"` — reads `System.get_env("VAR_NAME")`
    * `"secret:namespace.key"` — reads from project-local, then global store
    * `"file:/path/to/file"` — reads file contents (expanding `~`), trimmed
    * `"${env:VAR_NAME}"` / `"${secret:ns.key}"` — interpolated inside strings
    * Literal strings — passed through as-is

  When a credential key declared in `config_schema/0` is absent from config,
  resolution checks the `secret:<id>.<key>` store first and then falls back to
  the schema's declared `:env` variable (if any).

  ## Runtime Secret Redaction

  Any resolved credential marked `secret: true` (default `true` for fields in
  `config_schema.credentials`) is registered in an ETS table so `redact/1` can
  scrub accidental secret echoes from tool outputs and error messages.
  """

  alias Yoke.Config
  alias Yoke.Integration.Keyring

  @redactor_table :yoke_integration_secrets
  @min_secret_len 6

  @type scope :: :global | :project

  # ---------------------------------------------------------------------
  # Store paths
  # ---------------------------------------------------------------------

  @doc "Returns the global credentials file path (`~/.yoke/credentials.json`)."
  @spec global_path() :: String.t()
  def global_path do
    case Application.get_env(:yoke, :global_credentials_path) do
      path when is_binary(path) and path != "" -> Path.expand(path)
      _ -> Path.expand("~/.yoke/credentials.json")
    end
  end

  @doc "Returns the project-local credentials file path (`<cwd>/.yoke/credentials.local.json`)."
  @spec local_path(String.t()) :: String.t()
  def local_path(cwd \\ ".") do
    Path.join(Path.expand(cwd), ".yoke/credentials.local.json")
  end

  # ---------------------------------------------------------------------
  # Reading & writing the 0600 JSON credential stores
  # ---------------------------------------------------------------------

  @doc """
  Stores `value` under `[integration_id, key]` in the `:global` or `:project`
  credentials file, enforcing `0600` POSIX permissions.
  """
  @spec put(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def put(integration_id, key, value, opts \\ [])
      when is_binary(integration_id) and is_binary(key) and is_binary(value) do
    backend = Keyword.get(opts, :backend, :file)

    if backend == :keyring or (backend == :auto and Keyring.available?()) do
      case Keyring.put(integration_id, key, value, opts) do
        :ok -> {:ok, "keyring:#{integration_id}.#{key}"}
        {:error, reason} -> {:error, reason}
      end
    else
      scope = Keyword.get(opts, :scope, :global)
      cwd = Keyword.get(opts, :cwd, ".")
      path = if scope == :project, do: local_path(cwd), else: global_path()

      current = Config.read_json_file(path)
      ns_map = Map.get(current, integration_id, %{})
      ns_map = if is_map(ns_map), do: ns_map, else: %{}
      updated = Map.put(current, integration_id, Map.put(ns_map, key, value))

      with {:ok, written_path} <- Config.write_json_atomic(path, updated) do
        _ = File.chmod(written_path, 0o600)
        {:ok, written_path}
      end
    end
  end

  @doc "Removes `[integration_id, key]` (or the entire namespace when `key` is `nil`)."
  @spec delete(String.t(), String.t() | nil, keyword()) :: :ok | {:error, String.t()}
  def delete(integration_id, key \\ nil, opts \\ []) when is_binary(integration_id) do
    scope = Keyword.get(opts, :scope, :global)
    cwd = Keyword.get(opts, :cwd, ".")
    path = if scope == :project, do: local_path(cwd), else: global_path()

    if File.exists?(path) do
      current = Config.read_json_file(path)

      updated =
        case key do
          nil ->
            Map.delete(current, integration_id)

          k when is_binary(k) ->
            ns = current |> Map.get(integration_id, %{}) |> Map.delete(k)

            if map_size(ns) == 0,
              do: Map.delete(current, integration_id),
              else: Map.put(current, integration_id, ns)
        end

      case Config.write_json_atomic(path, updated) do
        {:ok, written_path} ->
          _ = File.chmod(written_path, 0o600)
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    else
      :ok
    end
  end

  @doc "Looks up a secret in project-local store first, then global store."
  @spec fetch_secret(String.t(), String.t(), String.t()) :: {:ok, String.t()} | :error
  def fetch_secret(integration_id, key, cwd \\ ".")
      when is_binary(integration_id) and is_binary(key) do
    local = Config.read_json_file(local_path(cwd))
    global = Config.read_json_file(global_path())

    case get_in(local, [integration_id, key]) || get_in(global, [integration_id, key]) do
      val when is_binary(val) and val != "" -> {:ok, val}
      _ -> :error
    end
  end

  # ---------------------------------------------------------------------
  # Value & schema resolution
  # ---------------------------------------------------------------------

  @doc """
  Resolves a single config/credential reference string.

  Supports `"env:VAR"`, `"secret:ns.key"`, `"file:path"`, inline interpolation
  (`"${env:VAR}"`, `"${secret:ns.key}"`), or literal values.
  """
  @spec resolve_value(term(), String.t()) :: {:ok, term()} | {:error, String.t()}
  def resolve_value(value, cwd \\ ".")

  def resolve_value("env:" <> var, _cwd) do
    var = String.trim(var)

    case System.get_env(var) do
      val when is_binary(val) and val != "" -> {:ok, val}
      _ -> {:error, "Environment variable #{var} is not set"}
    end
  end

  def resolve_value("secret:" <> ref, cwd) do
    case String.split(String.trim(ref), ".", parts: 2) do
      [ns, key] when ns != "" and key != "" ->
        case fetch_secret(ns, key, cwd) do
          {:ok, val} -> {:ok, val}
          :error -> {:error, "Secret #{ns}.#{key} not found in credentials store"}
        end

      _ ->
        {:error, "Invalid secret reference '#{ref}' (expected secret:<integration>.<key>)"}
    end
  end

  def resolve_value("keyring:" <> ref, _cwd) do
    case String.split(String.trim(ref), ".", parts: 2) do
      [ns, key] when ns != "" and key != "" ->
        case Keyring.get(ns, key) do
          {:ok, val} -> {:ok, val}
          :error -> {:error, "Secret #{ns}.#{key} not found in OS keyring"}
        end

      _ ->
        {:error, "Invalid keyring reference '#{ref}' (expected keyring:<integration>.<key>)"}
    end
  end

  def resolve_value("file:" <> raw_path, cwd) do
    expanded =
      raw_path
      |> String.trim()
      |> expand_file_path(cwd)

    case File.read(expanded) do
      {:ok, content} ->
        {:ok, String.trim(content)}

      {:error, reason} ->
        {:error, "Could not read credential file #{expanded}: #{inspect(reason)}"}
    end
  end

  def resolve_value(value, cwd) when is_binary(value) do
    if String.contains?(value, "${") do
      interpolate_string(value, cwd)
    else
      {:ok, value}
    end
  end

  def resolve_value(other, _cwd), do: {:ok, other}

  @doc """
  Resolves all credentials and options for `integration_id` against `schema`
  and the raw config entry from `config.json`.

  Registers resolved secret values with the runtime redactor. Returns
  `{:ok, %{credentials: map(), options: map()}}` or `{:error, [String.t()]}`.
  """
  @spec resolve_for_schema(String.t(), map(), map(), String.t()) ::
          {:ok, %{credentials: map(), options: map()}} | {:error, [String.t()]}
  def resolve_for_schema(integration_id, schema, entry, cwd \\ ".")
      when is_binary(integration_id) and is_map(schema) and is_map(entry) do
    raw_creds = Map.get(entry, "credentials", %{})
    raw_creds = if is_map(raw_creds), do: raw_creds, else: %{}
    raw_opts = Map.get(entry, "options", %{})
    raw_opts = if is_map(raw_opts), do: raw_opts, else: %{}

    cred_fields = Map.get(schema, :credentials, [])
    opt_fields = Map.get(schema, :options, [])

    {resolved_creds, errors} =
      Enum.reduce(cred_fields, {%{}, []}, fn field, {acc, errs} ->
        key = field.key
        required? = Map.get(field, :required, true)
        secret? = Map.get(field, :secret, true)
        env_var = Map.get(field, :env)

        case resolve_credential_field(integration_id, key, raw_creds, env_var, cwd) do
          {:ok, val} ->
            if secret? and is_binary(val), do: register_secret(val)
            {Map.put(acc, key, val), errs}

          :missing when not required? ->
            {acc, errs}

          :missing ->
            hint = if env_var, do: " (or set #{env_var})", else: ""
            {acc, ["Missing required credential '#{key}' for '#{integration_id}'#{hint}" | errs]}

          {:error, reason} when not required? ->
            _ = reason
            {acc, errs}

          {:error, reason} ->
            {acc, ["Credential '#{key}' for '#{integration_id}': #{reason}" | errs]}
        end
      end)

    # Also resolve any extra credential keys supplied in config beyond the schema
    {resolved_creds, errors} =
      Enum.reduce(raw_creds, {resolved_creds, errors}, fn {k, v}, {acc, errs} ->
        if Map.has_key?(acc, k) do
          {acc, errs}
        else
          case resolve_value(v, cwd) do
            {:ok, val} ->
              if is_binary(val), do: register_secret(val)
              {Map.put(acc, k, val), errs}

            {:error, reason} ->
              {acc, ["Credential '#{k}' for '#{integration_id}': #{reason}" | errs]}
          end
        end
      end)

    resolved_opts =
      Enum.reduce(opt_fields, raw_opts, fn field, acc ->
        key = field.key

        if Map.has_key?(acc, key) do
          acc
        else
          case Map.fetch(field, :default) do
            {:ok, default} -> Map.put(acc, key, default)
            :error -> acc
          end
        end
      end)

    case Enum.reverse(errors) do
      [] -> {:ok, %{credentials: resolved_creds, options: resolved_opts}}
      errs -> {:error, errs}
    end
  end

  # ---------------------------------------------------------------------
  # Runtime secret redactor
  # ---------------------------------------------------------------------

  @doc "Registers a secret string for automatic redaction in tool outputs and logs."
  @spec register_secret(String.t()) :: :ok
  def register_secret(secret) when is_binary(secret) do
    trimmed = String.trim(secret)

    if byte_size(trimmed) >= @min_secret_len do
      ensure_redactor_table()
      :ets.insert(@redactor_table, {trimmed})
    end

    :ok
  rescue
    _ -> :ok
  end

  def register_secret(_), do: :ok

  @doc "Redacts all registered secrets from a binary string."
  @spec redact(term()) :: term()
  def redact(text) when is_binary(text) do
    case :ets.whereis(@redactor_table) do
      :undefined ->
        text

      _tid ->
        @redactor_table
        |> :ets.tab2list()
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort_by(&(-byte_size(&1)))
        |> Enum.reduce(text, fn secret, acc ->
          String.replace(acc, secret, "[REDACTED]")
        end)
    end
  rescue
    _ -> text
  end

  def redact(other), do: other

  @doc "Clears all registered secrets from the in-memory redactor table."
  @spec clear_secrets() :: :ok
  def clear_secrets do
    if :ets.whereis(@redactor_table) != :undefined do
      :ets.delete_all_objects(@redactor_table)
    end

    :ok
  rescue
    _ -> :ok
  end

  # ---------------------------------------------------------------------
  # Internals
  # ---------------------------------------------------------------------

  defp resolve_credential_field(integration_id, key, raw_creds, env_var, cwd) do
    case Map.fetch(raw_creds, key) do
      {:ok, val} when val not in [nil, ""] ->
        resolve_value(val, cwd)

      _ ->
        case fetch_secret(integration_id, key, cwd) do
          {:ok, val} ->
            {:ok, val}

          :error ->
            lookup_env_fallback(env_var)
        end
    end
  end

  defp lookup_env_fallback(env_var) when is_binary(env_var) and env_var != "" do
    case System.get_env(env_var) do
      val when is_binary(val) and val != "" -> {:ok, val}
      _ -> :missing
    end
  end

  defp lookup_env_fallback(_), do: :missing

  defp interpolate_string(str, cwd) do
    pattern = ~r/\$\{(env|secret|keyring):([^}]+)\}/

    matches = Regex.scan(pattern, str)

    Enum.reduce_while(matches, {:ok, str}, fn [full, kind, ref], {:ok, acc} ->
      case resolve_value("#{kind}:#{ref}", cwd) do
        {:ok, val} -> {:cont, {:ok, String.replace(acc, full, to_string(val))}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp expand_file_path("~" <> _ = path, _cwd), do: Path.expand(path)
  defp expand_file_path(path, cwd), do: Path.expand(path, cwd)

  defp ensure_redactor_table do
    if :ets.whereis(@redactor_table) == :undefined do
      :ets.new(@redactor_table, [:set, :public, :named_table, read_concurrency: true])
    end
  rescue
    ArgumentError -> :ok
  end
end
