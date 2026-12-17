defmodule Yoke.Integration.Builtins.Jira do
  @moduledoc """
  Built-in Jira Cloud / REST API v3 integration for Yoke.

  Uses Atlassian Basic auth (`email` + `api_token`) and `base_url`
  (e.g. `https://your-org.atlassian.net`). Shares the same Atlassian API token
  convention as `Yoke.Integration.Builtins.Confluence`.
  """

  @behaviour Yoke.Integration.Behaviour

  alias Yoke.Json

  @impl true
  def id, do: "jira"

  @impl true
  def description,
    do: "Jira REST API v3 integration (get issue, JQL search, comments, transitions)"

  @impl true
  def config_schema do
    %{
      credentials: [
        %{
          key: "base_url",
          env: "JIRA_BASE_URL",
          secret: false,
          required: true,
          doc: "Atlassian site URL (e.g. https://org.atlassian.net)"
        },
        %{
          key: "email",
          env: "JIRA_EMAIL",
          secret: false,
          required: true,
          doc: "Atlassian account email"
        },
        %{
          key: "api_token",
          env: "JIRA_API_TOKEN",
          secret: true,
          required: true,
          doc: "Atlassian API token"
        }
      ],
      options: []
    }
  end

  @impl true
  def init(%{credentials: creds, options: opts}) do
    base_url = Map.get(creds, "base_url")
    email = Map.get(creds, "email")
    token = Map.get(creds, "api_token")

    if nonblank?(base_url) and nonblank?(email) and nonblank?(token) do
      auth = Base.encode64("#{String.trim(email)}:#{String.trim(token)}")
      clean_base = String.trim_trailing(String.trim(base_url), "/")

      req_opts =
        [
          base_url: clean_base,
          headers: [
            {"authorization", "Basic #{auth}"},
            {"accept", "application/json"}
          ],
          retry: false
        ]
        |> maybe_put_plug(Map.get(opts, "req_plug"))

      {:ok, %{req: Req.new(req_opts)}}
    else
      {:error, "Missing Jira credentials (base_url, email, api_token)"}
    end
  end

  @impl true
  def health_check(%{req: req}) do
    case request(req, :get, "/rest/api/3/myself") do
      {:ok, %{"displayName" => name, "emailAddress" => email}} ->
        {:ok, "Authenticated to Jira as #{name} (#{email})"}

      {:ok, _} ->
        {:ok, "Authenticated to Jira"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def tools(state) do
    [
      %{
        name: "jira_get_issue",
        description: "Fetch a Jira issue by key (e.g. \"ENG-123\").",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            key: %{type: "string", description: "Jira issue key (e.g. \"ENG-123\")"}
          },
          required: ["key"]
        },
        execute: fn args -> exec_get_issue(state, args) end
      },
      %{
        name: "jira_search_jql",
        description: "Search Jira issues using a JQL query.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            jql: %{
              type: "string",
              description: "JQL query string (e.g. \"project = ENG AND status != Done\")"
            },
            max_results: %{type: "integer", description: "Max issues to return (default: 20)"}
          },
          required: ["jql"]
        },
        execute: fn args -> exec_search_jql(state, args) end
      },
      %{
        name: "jira_add_comment",
        description:
          "Add a plain-text comment (wrapped in Atlassian Document Format) to a Jira issue.",
        read_only: false,
        parameters: %{
          type: "object",
          properties: %{
            key: %{type: "string", description: "Jira issue key (e.g. \"ENG-123\")"},
            body: %{type: "string", description: "Comment text"}
          },
          required: ["key", "body"]
        },
        execute: fn args -> exec_add_comment(state, args) end
      },
      %{
        name: "jira_transition_issue",
        description:
          "Transition a Jira issue to a new status by transition_id or target status name.",
        read_only: false,
        parameters: %{
          type: "object",
          properties: %{
            key: %{type: "string", description: "Jira issue key (e.g. \"ENG-123\")"},
            transition_id: %{type: "string", description: "Exact Jira transition ID"},
            status_name: %{
              type: "string",
              description:
                "Target status name (resolved via GET /transitions if transition_id omitted)"
            }
          },
          required: ["key"]
        },
        execute: fn args -> exec_transition_issue(state, args) end
      }
    ]
  end

  defp exec_get_issue(%{req: req}, args) do
    with {:ok, key} <- require_nonblank(args, "key"),
         {:ok, body} <- request(req, :get, "/rest/api/3/issue/#{key}") do
      encode_json(body)
    end
  end

  defp exec_search_jql(%{req: req}, args) do
    with {:ok, jql} <- require_nonblank(args, "jql") do
      max_results = Map.get(args, "max_results", 20)

      case request(req, :get, "/rest/api/3/search/jql",
             params: [jql: jql, maxResults: max_results]
           ) do
        {:ok, body} -> encode_json(body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp exec_add_comment(%{req: req}, args) do
    with {:ok, key} <- require_nonblank(args, "key"),
         {:ok, text} <- require_nonblank(args, "body") do
      adf = %{
        "body" => %{
          "type" => "doc",
          "version" => 1,
          "content" => [
            %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => text}]}
          ]
        }
      }

      case request(req, :post, "/rest/api/3/issue/#{key}/comment", json: adf) do
        {:ok, body} -> encode_json(body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp exec_transition_issue(%{req: req}, args) do
    with {:ok, key} <- require_nonblank(args, "key"),
         {:ok, tid} <- resolve_transition_id(req, key, args) do
      case request(req, :post, "/rest/api/3/issue/#{key}/transitions",
             json: %{"transition" => %{"id" => to_string(tid)}}
           ) do
        {:ok, _} -> {:ok, "Transitioned Jira issue #{key} (transition #{tid})."}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp resolve_transition_id(_req, _key, %{"transition_id" => tid})
       when is_binary(tid) and tid != "",
       do: {:ok, tid}

  defp resolve_transition_id(req, key, %{"status_name" => name})
       when is_binary(name) and name != "" do
    target = String.downcase(String.trim(name))

    case request(req, :get, "/rest/api/3/issue/#{key}/transitions") do
      {:ok, %{"transitions" => list}} when is_list(list) ->
        match =
          Enum.find(list, fn t ->
            String.downcase(to_string(t["name"])) == target or
              String.downcase(to_string(get_in(t, ["to", "name"]) || "")) == target
          end)

        case match do
          %{"id" => id} -> {:ok, id}
          nil -> {:error, "No transition matching '#{name}' for #{key}"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_transition_id(_req, _key, _args),
    do: {:error, "Provide either 'transition_id' or 'status_name'"}

  defp request(req, method, url, opts \\ []) do
    case Req.request(req, Keyword.merge([method: method, url: url], opts)) do
      {:ok, %Req.Response{status: s, body: body}} when s in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: s, body: %{"errorMessages" => msgs}}} when is_list(msgs) ->
        {:error, "Jira API error (HTTP #{s}): #{Enum.join(msgs, "; ")}"}

      {:ok, %Req.Response{status: s, body: b}} ->
        {:error, "Jira API error (HTTP #{s}): #{inspect(b)}"}

      {:error, e} ->
        {:error, "Jira request failed: #{Exception.message(e)}"}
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
