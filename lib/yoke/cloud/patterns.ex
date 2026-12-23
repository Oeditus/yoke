defmodule Yoke.Cloud.Patterns do
  @moduledoc """
  Fetches promoted review patterns from Yoke Cloud (`GET /v1/patterns`) so
  patterns promoted on the Yoke Cloud dashboard (or via sustained positive
  evidence) are injected as mandatory checks into every review.

  **Fail-open:** when Yoke Cloud is unconfigured or unreachable, returns `{:ok, []}`.
  """

  require Logger

  alias Yoke.Cloud.Client
  alias Yoke.Json

  @patterns_path "/v1/patterns"
  @default_timeout_ms 5_000
  @process_key :yoke_cloud_promoted_patterns

  @type promoted_entry :: %{
          file: String.t(),
          title: String.t(),
          severity: String.t(),
          acted_on_count: non_neg_integer(),
          reason: String.t() | nil
        }

  @doc """
  Fetches promoted patterns for `repo` on `branch` from `GET /v1/patterns`.
  """
  @spec fetch_promoted(String.t() | nil, String.t() | nil, keyword()) :: {:ok, [promoted_entry()]}
  def fetch_promoted(repo, branch, opts \\ [])

  def fetch_promoted(nil, _branch, _opts), do: {:ok, []}

  def fetch_promoted(repo, branch, opts) when is_binary(repo) do
    case Client.base_url(opts) do
      nil ->
        {:ok, []}

      base ->
        query = URI.encode_query(%{"repo" => repo, "branch" => branch || ""})
        url = base <> @patterns_path <> "?" <> query

        case get(url, opts) do
          {:ok, body} -> {:ok, normalize_entries(body)}
          :error -> {:ok, []}
        end
    end
  end

  @doc """
  Fetches promoted patterns and caches them in the current process so
  `Yoke.PRReview.Patterns.format_patterns_for_prompt/1` includes them.
  """
  @spec sync(String.t() | nil, String.t() | nil, keyword()) :: {:ok, [promoted_entry()]}
  def sync(repo, branch, opts \\ []) do
    {:ok, entries} = fetch_promoted(repo, branch, opts)
    put_cached(entries)
    {:ok, entries}
  end

  @doc "Returns cached promoted cloud patterns for the current process."
  @spec get_cached() :: [promoted_entry()]
  def get_cached, do: Process.get(@process_key, [])

  @doc "Stores or clears cached promoted cloud patterns in the current process."
  @spec put_cached([promoted_entry()]) :: :ok
  def put_cached([]) do
    Process.delete(@process_key)
    :ok
  end

  def put_cached(entries) when is_list(entries) do
    Process.put(@process_key, entries)
    :ok
  end

  @doc """
  Formats promoted cloud patterns as a prompt section for the code reviewer.
  """
  @spec format_for_prompt([promoted_entry()]) :: String.t()
  def format_for_prompt([]), do: ""

  def format_for_prompt(entries) when is_list(entries) do
    items =
      Enum.map_join(entries, "\n", fn entry ->
        file_part = if entry.file != "", do: " (`#{entry.file}`)", else: ""

        "- **[ORG MANDATORY CHECK] [#{entry.severity}] #{entry.title}**#{file_part} " <>
          "(Acted on #{entry.acted_on_count}x)"
      end)

    """

    ### Organisation Mandatory Patterns (Yoke Cloud)
    These patterns were promoted by your organisation in Yoke Cloud. Explicitly check the diff for each:
    #{items}
    """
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
        Logger.warning(
          "[cloud] Patterns fetch rejected with HTTP #{status}; continuing without them."
        )

        :error

      {:error, reason} ->
        Logger.warning(
          "[cloud] Patterns unavailable (#{Client.redact(inspect(reason))}); continuing without them."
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

  defp normalize_entries(%{"promoted" => entries}) when is_list(entries) do
    Enum.flat_map(entries, &normalize_entry/1)
  end

  defp normalize_entries(body) when is_binary(body) do
    case Json.decode(body) do
      {:ok, decoded} -> normalize_entries(decoded)
      {:error, _} -> []
    end
  end

  defp normalize_entries(_), do: []

  defp normalize_entry(%{"title" => title} = entry) when is_binary(title) and title != "" do
    [
      %{
        file: to_string(entry["file"] || ""),
        title: title,
        severity: normalize_severity(entry["severity"]),
        acted_on_count: normalize_count(entry["acted_on_count"]),
        reason: entry["reason"]
      }
    ]
  end

  defp normalize_entry(_), do: []

  defp normalize_severity(value) do
    case String.downcase(to_string(value)) do
      sev when sev in ~w(high medium low info) -> sev
      _ -> "medium"
    end
  end

  defp normalize_count(value) when is_integer(value) and value >= 0, do: value
  defp normalize_count(_), do: 0
end
