defmodule Yoke.Cloud.Policy do
  @moduledoc """
  Fetches the organisation's `.yoke/policy.json` from Yoke Cloud (`GET /v1/policies`)
  so policy updates and freezes made in the Yoke Cloud dashboard take effect
  automatically on every CI run.

  **Fail-open:** when Yoke Cloud is unconfigured or unreachable, returns `{:ok, nil}`
  and the runner falls back to local `.yoke/policy.json` and built-in defaults.
  """

  require Logger

  alias Yoke.Cloud.Client
  alias Yoke.Json

  @policies_path "/v1/policies"
  @default_timeout_ms 5_000
  @process_key :yoke_cloud_policy

  @type cloud_policy :: %{policy: map(), frozen: boolean()}

  @doc """
  Fetches the org policy from `GET /v1/policies`.

  Returns `{:ok, %{policy: map, frozen: boolean}}` when available, or `{:ok, nil}`
  when unconfigured or unavailable.
  """
  @spec fetch(keyword()) :: {:ok, cloud_policy() | nil}
  def fetch(opts \\ []) do
    case Client.base_url(opts) do
      nil ->
        {:ok, nil}

      base ->
        url = base <> @policies_path

        case get(url, opts) do
          {:ok, body} -> {:ok, parse_response(body)}
          :error -> {:ok, nil}
        end
    end
  end

  @doc """
  Fetches and caches the org policy in the current process for `Yoke.Interaction.Policy`.
  """
  @spec sync(keyword()) :: {:ok, cloud_policy() | nil}
  def sync(opts \\ []) do
    {:ok, result} = fetch(opts)
    put_cached(result)
    {:ok, result}
  end

  @doc "Returns the cached cloud policy for the current process, or `nil`."
  @spec get_cached() :: cloud_policy() | nil
  def get_cached, do: Process.get(@process_key)

  @doc "Stores or clears the cached cloud policy in the current process."
  @spec put_cached(cloud_policy() | nil) :: :ok
  def put_cached(nil) do
    Process.delete(@process_key)
    :ok
  end

  def put_cached(%{policy: policy, frozen: frozen} = entry)
      when is_map(policy) and is_boolean(frozen) do
    Process.put(@process_key, entry)
    :ok
  end

  @doc """
  Merges a local policy map with a cloud org policy entry.

  When the org policy is `frozen: true`, org values override local `.yoke/policy.json`.
  When `frozen: false`, org values act as defaults that local `.yoke/policy.json` can override.
  """
  @spec merge(map(), cloud_policy() | nil) :: map()
  def merge(local, nil) when is_map(local), do: local

  def merge(local, %{policy: cloud, frozen: true}) when is_map(local) and is_map(cloud) do
    Map.merge(local, cloud)
  end

  def merge(local, %{policy: cloud, frozen: false}) when is_map(local) and is_map(cloud) do
    Map.merge(cloud, local)
  end

  # ---------------------------------------------------------------------
  # Internals
  # ---------------------------------------------------------------------

  defp get(url, opts) do
    headers =
      [{"accept", "application/json"}, {"user-agent", "yoke-ci"}]
      |> maybe_auth(opts)

    request = [
      method: :get,
      url: url,
      headers: headers,
      receive_timeout: Keyword.get(opts, :timeout, @default_timeout_ms),
      retry: false
    ]

    case Req.request(request) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: status}} ->
        Logger.warning("[cloud] Policy fetch rejected with HTTP #{status}; using local policy.")
        :error

      {:error, reason} ->
        Logger.warning(
          "[cloud] Policy unavailable (#{Client.redact(inspect(reason))}); using local policy."
        )

        :error
    end
  end

  defp maybe_auth(headers, opts) do
    case Client.token(opts) do
      nil -> headers
      secret -> [{"authorization", "Bearer " <> secret} | headers]
    end
  end

  defp parse_response(%{"policy" => policy} = body) when is_map(policy) do
    %{policy: policy, frozen: body["frozen"] == true}
  end

  defp parse_response(body) when is_binary(body) do
    case Json.decode(body) do
      {:ok, decoded} -> parse_response(decoded)
      {:error, _} -> nil
    end
  end

  defp parse_response(_), do: nil
end
