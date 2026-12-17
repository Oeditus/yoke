defmodule Yoke.Integration.Builtins.Sentry do
  @moduledoc """
  Built-in Sentry REST API integration for Yoke.

  Fetches unresolved issues, issue details, latest event stack traces /
  breadcrumbs, and resolves issues directly from Yoke.
  """

  @behaviour Yoke.Integration.Behaviour

  alias Yoke.Json

  @default_base_url "https://sentry.io/api/0"

  @impl true
  def id, do: "sentry"

  @impl true
  def description,
    do: "Sentry error-tracking integration (issues, latest event stack traces, resolve)"

  @impl true
  def config_schema do
    %{
      credentials: [
        %{
          key: "auth_token",
          env: "SENTRY_AUTH_TOKEN",
          secret: true,
          required: true,
          doc: "Sentry User or Organization Auth Token"
        }
      ],
      options: [
        %{key: "organization", default: nil, doc: "Sentry organization slug"},
        %{key: "project", default: nil, doc: "Optional default Sentry project slug"},
        %{key: "base_url", default: @default_base_url, doc: "Sentry API v0 base URL"}
      ]
    }
  end

  @impl true
  def init(%{credentials: creds, options: opts}) do
    token = Map.get(creds, "auth_token")
    org = Map.get(opts, "organization") || System.get_env("SENTRY_ORG")

    if nonblank?(token) do
      base_url = Map.get(opts, "base_url") || @default_base_url

      req_opts =
        [
          base_url: String.trim_trailing(base_url, "/"),
          headers: [{"authorization", "Bearer #{String.trim(token)}"}],
          retry: false
        ]
        |> maybe_put_plug(Map.get(opts, "req_plug"))

      {:ok,
       %{
         req: Req.new(req_opts),
         organization: org,
         project: Map.get(opts, "project") || System.get_env("SENTRY_PROJECT")
       }}
    else
      {:error, "Missing Sentry auth_token (set SENTRY_AUTH_TOKEN or secret:sentry.auth_token)"}
    end
  end

  @impl true
  def health_check(%{req: req, organization: org}) do
    path = if nonblank?(org), do: "/organizations/#{org}/", else: "/"

    case request(req, :get, path) do
      {:ok, %{"slug" => slug}} -> {:ok, "Authenticated to Sentry organization '#{slug}'"}
      {:ok, _} -> {:ok, "Authenticated to Sentry"}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def tools(state) do
    [
      %{
        name: "sentry_list_issues",
        description: "List Sentry issues for a project or organization.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            organization: %{
              type: "string",
              description: "Organization slug (optional if configured)"
            },
            project: %{type: "string", description: "Project slug (optional if configured)"},
            query: %{
              type: "string",
              description: "Sentry search query (default: \"is:unresolved\")"
            },
            limit: %{type: "integer", description: "Max issues (default: 15)"}
          },
          required: []
        },
        execute: fn args -> exec_list_issues(state, args) end
      },
      %{
        name: "sentry_get_issue",
        description: "Fetch metadata and stats for a specific Sentry issue ID.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            issue_id: %{type: "string", description: "Sentry issue ID"}
          },
          required: ["issue_id"]
        },
        execute: fn args -> exec_get_issue(state, args) end
      },
      %{
        name: "sentry_get_latest_event",
        description:
          "Fetch the latest event (stack trace, tags, breadcrumbs) for a Sentry issue ID.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            issue_id: %{type: "string", description: "Sentry issue ID"}
          },
          required: ["issue_id"]
        },
        execute: fn args -> exec_get_latest_event(state, args) end
      },
      %{
        name: "sentry_resolve_issue",
        description: "Mark a Sentry issue as resolved.",
        read_only: false,
        parameters: %{
          type: "object",
          properties: %{
            issue_id: %{type: "string", description: "Sentry issue ID"}
          },
          required: ["issue_id"]
        },
        execute: fn args -> exec_resolve_issue(state, args) end
      }
    ]
  end

  defp exec_list_issues(state, args) do
    org = Map.get(args, "organization") || state.organization
    proj = Map.get(args, "project") || state.project
    query = Map.get(args, "query", "is:unresolved")
    limit = Map.get(args, "limit", 15)

    cond do
      not nonblank?(org) ->
        {:error,
         "Missing Sentry 'organization' (set options.organization, SENTRY_ORG, or pass organization arg)"}

      nonblank?(proj) ->
        case request(state.req, :get, "/projects/#{org}/#{proj}/issues/",
               params: [query: query, limit: limit]
             ) do
          {:ok, body} -> encode_json(body)
          {:error, reason} -> {:error, reason}
        end

      true ->
        case request(state.req, :get, "/organizations/#{org}/issues/",
               params: [query: query, limit: limit]
             ) do
          {:ok, body} -> encode_json(body)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp exec_get_issue(%{req: req}, args) do
    with {:ok, issue_id} <- require_nonblank(args, "issue_id"),
         {:ok, body} <- request(req, :get, "/issues/#{issue_id}/") do
      encode_json(body)
    end
  end

  defp exec_get_latest_event(%{req: req}, args) do
    with {:ok, issue_id} <- require_nonblank(args, "issue_id"),
         {:ok, body} <- request(req, :get, "/issues/#{issue_id}/events/latest/") do
      encode_json(body)
    end
  end

  defp exec_resolve_issue(%{req: req}, args) do
    with {:ok, issue_id} <- require_nonblank(args, "issue_id"),
         {:ok, body} <-
           request(req, :put, "/issues/#{issue_id}/", json: %{"status" => "resolved"}) do
      encode_json(body)
    end
  end

  defp request(req, method, url, opts \\ []) do
    case Req.request(req, Keyword.merge([method: method, url: url], opts)) do
      {:ok, %Req.Response{status: s, body: body}} when s in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: s, body: %{"detail" => d}}} ->
        {:error, "Sentry API error (HTTP #{s}): #{d}"}

      {:ok, %Req.Response{status: s, body: b}} ->
        {:error, "Sentry API error (HTTP #{s}): #{inspect(b)}"}

      {:error, e} ->
        {:error, "Sentry request failed: #{Exception.message(e)}"}
    end
  end

  defp require_nonblank(args, key) do
    case Map.get(args, key) do
      val when is_binary(val) ->
        trimmed = String.trim(val)
        if trimmed == "", do: {:error, "Parameter '#{key}' cannot be empty"}, else: {:ok, trimmed}

      _ ->
        {:error, "Missing required parameter '#{key}'"}
    end
  end

  defp nonblank?(val) when is_binary(val), do: String.trim(val) != ""
  defp nonblank?(_), do: false

  defp maybe_put_plug(opts, nil), do: opts
  defp maybe_put_plug(opts, plug), do: Keyword.put(opts, :plug, plug)

  defp encode_json(data) do
    case Json.encode(data, pretty: true) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> {:ok, inspect(data, pretty: true)}
    end
  end
end
