defmodule Yoke.Cloud.Credentials do
  @moduledoc """
  Persists user-scoped Yoke Cloud CLI/TUI bearer tokens (`yk_cli_...`) in
  `$XDG_CONFIG_HOME/yoke/cloud_credentials.json` (defaulting to
  `~/.config/yoke/cloud_credentials.json`) with `0o600` permissions.

  Credentials are keyed by normalized cloud base URL so a developer can switch
  between self-hosted / staging / production Yoke Cloud endpoints without
  overwriting tokens.
  """

  alias Yoke.Json

  @default_endpoint "https://oeditus.com"

  @doc "Returns the default Yoke Cloud base URL."
  @spec default_endpoint() :: String.t()
  def default_endpoint, do: @default_endpoint

  @doc "Resolves the credentials file path."
  @spec path(keyword()) :: String.t()
  def path(opts \\ []) do
    case Keyword.get(opts, :credentials_path) do
      p when is_binary(p) and p != "" ->
        p

      _ ->
        base =
          case System.get_env("XDG_CONFIG_HOME") do
            dir when is_binary(dir) and dir != "" -> dir
            _ -> Path.expand("~/.config")
          end

        Path.join([base, "yoke", "cloud_credentials.json"])
    end
  end

  @doc "Normalizes a cloud base URL (strips trailing slash and `/v1/runs`)."
  @spec normalize_url(String.t()) :: String.t()
  def normalize_url(url) when is_binary(url) do
    url
    |> String.trim()
    |> String.replace(~r{/v1/runs/?$}, "")
    |> String.trim_trailing("/")
  end

  @doc """
  Resolves the cloud base URL from `:url` opt, `YOKE_CLOUD_ENDPOINT` env var,
  `Yoke.Cloud.Client.base_url/1`, last saved default endpoint, or
  `#{@default_endpoint}`.
  """
  @spec resolve_base_url(keyword()) :: String.t()
  def resolve_base_url(opts \\ []) do
    cond do
      is_binary(opts[:url]) and String.trim(opts[:url]) != "" ->
        normalize_url(opts[:url])

      is_binary(System.get_env("YOKE_CLOUD_ENDPOINT")) and
          String.trim(System.get_env("YOKE_CLOUD_ENDPOINT")) != "" ->
        normalize_url(System.get_env("YOKE_CLOUD_ENDPOINT"))

      base = Yoke.Cloud.Client.base_url(opts) ->
        normalize_url(base)

      saved = load_default_endpoint(opts) ->
        normalize_url(saved)

      true ->
        @default_endpoint
    end
  end

  @doc "Loads credentials for `base_url` (or `YOKE_CLOUD_CLIENT_TOKEN` override)."
  @spec get(String.t(), keyword()) :: {:ok, map()} | :error
  def get(base_url, opts \\ []) when is_binary(base_url) do
    normalized = normalize_url(base_url)

    case System.get_env("YOKE_CLOUD_CLIENT_TOKEN") do
      token when is_binary(token) and token != "" ->
        {:ok, %{"access_token" => String.trim(token), "endpoint" => normalized}}

      _ ->
        data = read_store(opts)

        case get_in(data, ["endpoints", normalized]) do
          %{"access_token" => token} = entry when is_binary(token) and token != "" ->
            {:ok, Map.put(entry, "endpoint", normalized)}

          _ ->
            :error
        end
    end
  end

  @doc "Saves credentials for `base_url` and marks it as the default endpoint."
  @spec put(String.t(), map(), keyword()) :: :ok | {:error, term()}
  def put(base_url, entry, opts \\ []) when is_binary(base_url) and is_map(entry) do
    normalized = normalize_url(base_url)
    file = path(opts)
    store = read_store(opts)
    endpoints = Map.get(store, "endpoints", %{})

    updated_entry =
      entry
      |> Map.put("saved_at", DateTime.utc_now() |> DateTime.to_iso8601())

    updated_store = %{
      "default_endpoint" => normalized,
      "endpoints" => Map.put(endpoints, normalized, updated_entry)
    }

    write_store(file, updated_store)
  end

  @doc "Deletes stored credentials for `base_url`."
  @spec delete(String.t(), keyword()) :: :ok | {:error, term()}
  def delete(base_url, opts \\ []) when is_binary(base_url) do
    normalized = normalize_url(base_url)
    file = path(opts)
    store = read_store(opts)
    endpoints = store |> Map.get("endpoints", %{}) |> Map.delete(normalized)

    default_ep =
      if store["default_endpoint"] == normalized do
        endpoints |> Map.keys() |> List.first()
      else
        store["default_endpoint"]
      end

    write_store(file, %{"default_endpoint" => default_ep, "endpoints" => endpoints})
  end

  defp load_default_endpoint(opts) do
    case read_store(opts) do
      %{"default_endpoint" => ep} when is_binary(ep) and ep != "" -> ep
      _ -> nil
    end
  end

  defp read_store(opts) do
    file = path(opts)

    case File.read(file) do
      {:ok, raw} ->
        case Json.decode(raw) do
          {:ok, %{} = map} -> map
          _ -> %{}
        end

      {:error, _} ->
        %{}
    end
  end

  defp write_store(file, data) do
    with :ok <- File.mkdir_p(Path.dirname(file)),
         {:ok, encoded} <- Json.encode(data, pretty: true),
         :ok <- File.write(file, encoded <> "\n") do
      _ = File.chmod(file, 0o600)
      :ok
    end
  end
end
