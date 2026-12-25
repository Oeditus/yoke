defmodule Yoke.Cloud.DashboardClient do
  @moduledoc """
  HTTP client for Yoke Cloud's user-scoped `/v1/client/*` API.

  Used by `Yoke.CLI.CloudTUI` and `Yoke.CLI.Cloud` subcommands. Authenticates
  with the `yk_cli_...` token stored by `Yoke.Cloud.DeviceAuth`.
  """

  alias Yoke.Cloud.Credentials

  @default_timeout_ms 20_000

  @type client :: %{
          base_url: String.t(),
          token: String.t(),
          http: (atom(), String.t(), map() | nil, [{String.t(), String.t()}] -> term()) | nil,
          timeout: pos_integer()
        }

  @doc "Builds a client struct from stored credentials (or explicit `:url` / `:token` opts)."
  @spec new(keyword()) :: {:ok, client()} | {:error, :not_authenticated}
  def new(opts \\ []) do
    base_url = Credentials.resolve_base_url(opts)

    token =
      case Keyword.get(opts, :token) do
        t when is_binary(t) and t != "" ->
          t

        _ ->
          case Credentials.get(base_url, opts) do
            {:ok, %{"access_token" => t}} -> t
            :error -> nil
          end
      end

    if is_binary(token) and token != "" do
      {:ok,
       %{
         base_url: base_url,
         token: token,
         http: Keyword.get(opts, :http),
         timeout: Keyword.get(opts, :timeout, @default_timeout_ms)
       }}
    else
      {:error, :not_authenticated}
    end
  end

  def me(client), do: request(client, :get, "/v1/client/me")
  def precision(client), do: request(client, :get, "/v1/client/precision")

  def runs(client, params \\ %{}) do
    request(client, :get, with_query("/v1/client/runs", params))
  end

  def patterns(client, params \\ %{}) do
    request(client, :get, with_query("/v1/client/patterns", params))
  end

  def pattern(client, id) when is_binary(id) do
    request(client, :get, "/v1/client/patterns/#{URI.encode_www_form(id)}")
  end

  def override_pattern(client, id, decision) when is_binary(id) and is_binary(decision) do
    request(client, :patch, "/v1/client/patterns/#{URI.encode_www_form(id)}/override", %{
      "decision" => decision
    })
  end

  def policy(client), do: request(client, :get, "/v1/client/policy")

  def update_policy(client, policy_map) when is_map(policy_map) do
    request(client, :put, "/v1/client/policy", %{"policy" => policy_map})
  end

  def freeze_policy(client, frozen?) when is_boolean(frozen?) do
    request(client, :post, "/v1/client/policy/freeze", %{"frozen" => frozen?})
  end

  def audit(client, params \\ %{}) do
    request(client, :get, with_query("/v1/client/audit", params))
  end

  def settings(client), do: request(client, :get, "/v1/client/settings")

  def github_backfill(client, installation_id) when is_binary(installation_id) do
    request(client, :post, "/v1/client/github/backfill", %{"installation_id" => installation_id})
  end

  def github_bootstrap(client, repo) when is_binary(repo) do
    request(client, :post, "/v1/client/github/bootstrap", %{"repo" => repo})
  end

  def remediation_draft(client, pattern_id) when is_binary(pattern_id) do
    request(client, :post, "/v1/client/remediations/draft", %{"pattern_id" => pattern_id})
  end

  def remediation_ai_draft(client, params) when is_map(params) do
    request(client, :post, "/v1/client/remediations/ai-draft", params)
  end

  def remediation_pr(client, params) when is_map(params) do
    request(client, :post, "/v1/client/remediations/pr", params)
  end

  def remediation_issue(client, params) when is_map(params) do
    request(client, :post, "/v1/client/remediations/issue", params)
  end

  def remediation_workflow(client, params) when is_map(params) do
    request(client, :post, "/v1/client/remediations/workflow", params)
  end

  def project_audits(client, params \\ %{}) do
    request(client, :get, with_query("/v1/client/audits", params))
  end

  def project_audit(client, id) when is_binary(id) do
    request(client, :get, "/v1/client/audits/#{URI.encode_www_form(id)}")
  end

  def create_project_audit(client, params) when is_map(params) do
    request(client, :post, "/v1/client/audits", params)
  end

  def split_project_audit(client, id, params \\ %{}) when is_binary(id) and is_map(params) do
    request(client, :post, "/v1/client/audits/#{URI.encode_www_form(id)}/split", params)
  end

  def update_audit_finding(client, audit_id, finding_id, params)
      when is_binary(audit_id) and is_binary(finding_id) and is_map(params) do
    request(
      client,
      :patch,
      "/v1/client/audits/#{URI.encode_www_form(audit_id)}/findings/#{URI.encode_www_form(finding_id)}",
      params
    )
  end

  def plan_audit_phases(client, audit_id, params) when is_binary(audit_id) and is_map(params) do
    request(
      client,
      :post,
      "/v1/client/audits/#{URI.encode_www_form(audit_id)}/phases/plan",
      params
    )
  end

  def execute_audit_phase(client, audit_id, phase_id, params \\ %{})
      when is_binary(audit_id) and is_binary(phase_id) and is_map(params) do
    request(
      client,
      :post,
      "/v1/client/audits/#{URI.encode_www_form(audit_id)}/phases/#{URI.encode_www_form(phase_id)}/execute",
      params
    )
  end

  # -------------------------------------------------------------------
  # Transport
  # -------------------------------------------------------------------

  defp request(client, method, path, body \\ nil) do
    url = client.base_url <> path

    headers = [
      {"authorization", "Bearer #{client.token}"},
      {"accept", "application/json"}
    ]

    result =
      if is_function(client.http, 4) do
        client.http.(method, url, body, headers)
      else
        req_opts =
          [
            method: method,
            url: url,
            headers: headers,
            receive_timeout: client.timeout,
            retry: false
          ] ++ if(body != nil, do: [json: body], else: [])

        Req.request(req_opts)
      end

    handle_response(result)
  end

  defp handle_response({:ok, %{status: status, body: body}}) when status in 200..299 do
    {:ok, body}
  end

  defp handle_response({:ok, %{status: 401}}) do
    {:error, :unauthorized}
  end

  defp handle_response({:ok, %{status: 403, body: body}}) do
    {:error, extract_error(body, "Only organisation owners can perform this action.")}
  end

  defp handle_response({:ok, %{status: status, body: body}}) do
    {:error, extract_error(body, "Request failed with HTTP #{status}")}
  end

  defp handle_response({:error, %{__exception__: true} = err}) do
    {:error, Exception.message(err)}
  end

  defp handle_response({:error, reason}) do
    {:error, inspect(reason)}
  end

  defp extract_error(%{"error" => msg}, _fallback) when is_binary(msg), do: msg
  defp extract_error(_, fallback), do: fallback

  defp with_query(path, params) when is_map(params) do
    filtered =
      params
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> Enum.map(fn {k, v} -> {to_string(k), to_string(v)} end)

    case filtered do
      [] -> path
      list -> path <> "?" <> URI.encode_query(list)
    end
  end
end
