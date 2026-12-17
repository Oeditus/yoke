defmodule Yoke.Integration.Builtins.Confluence do
  @moduledoc """
  Built-in Atlassian Confluence REST API integration for Yoke.

  Uses the same Atlassian Basic auth (`base_url`, `email`, `api_token`) as Jira
  and supports CQL search, reading pages (stripping storage XHTML into clean
  text), and creating new pages.
  """

  @behaviour Yoke.Integration.Behaviour

  alias Yoke.Json

  @impl true
  def id, do: "confluence"

  @impl true
  def description, do: "Confluence REST API integration (CQL search, read pages, create pages)"

  @impl true
  def config_schema do
    %{
      credentials: [
        %{
          key: "base_url",
          env: "CONFLUENCE_BASE_URL",
          secret: false,
          required: true,
          doc: "Atlassian site URL (e.g. https://org.atlassian.net)"
        },
        %{
          key: "email",
          env: "CONFLUENCE_EMAIL",
          secret: false,
          required: true,
          doc: "Atlassian account email"
        },
        %{
          key: "api_token",
          env: "CONFLUENCE_API_TOKEN",
          secret: true,
          required: true,
          doc: "Atlassian API token"
        }
      ],
      options: [
        %{key: "default_space", default: nil, doc: "Optional default Confluence space key"}
      ]
    }
  end

  @impl true
  def init(%{credentials: creds, options: opts}) do
    base_url = Map.get(creds, "base_url") || System.get_env("JIRA_BASE_URL")
    email = Map.get(creds, "email") || System.get_env("JIRA_EMAIL")
    token = Map.get(creds, "api_token") || System.get_env("JIRA_API_TOKEN")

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

      {:ok, %{req: Req.new(req_opts), default_space: Map.get(opts, "default_space")}}
    else
      {:error, "Missing Confluence credentials (base_url, email, api_token)"}
    end
  end

  @impl true
  def health_check(%{req: req}) do
    case request(req, :get, "/wiki/rest/api/user/current") do
      {:ok, %{"displayName" => name}} -> {:ok, "Authenticated to Confluence as #{name}"}
      {:ok, _} -> {:ok, "Authenticated to Confluence"}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def tools(state) do
    [
      %{
        name: "confluence_search",
        description: "Search Confluence pages using CQL or a plain text query.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            cql: %{
              type: "string",
              description: "CQL query (e.g. \"type=page AND text ~ 'auth'\")"
            },
            query: %{
              type: "string",
              description: "Simple text query (used when `cql` is omitted)"
            },
            limit: %{type: "integer", description: "Max results (default: 15)"}
          },
          required: []
        },
        execute: fn args -> exec_search(state, args) end
      },
      %{
        name: "confluence_read_page",
        description: "Read a Confluence page by ID and return its title and readable body text.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            page_id: %{type: "string", description: "Confluence page ID"}
          },
          required: ["page_id"]
        },
        execute: fn args -> exec_read_page(state, args) end
      },
      %{
        name: "confluence_create_page",
        description: "Create a new Confluence page in a space.",
        read_only: false,
        parameters: %{
          type: "object",
          properties: %{
            space_key: %{
              type: "string",
              description: "Confluence space key (optional if default_space is set)"
            },
            title: %{type: "string", description: "Page title"},
            body_html: %{
              type: "string",
              description: "Page body in Confluence storage XHTML format"
            }
          },
          required: ["title", "body_html"]
        },
        execute: fn args -> exec_create_page(state, args) end
      }
    ]
  end

  defp exec_search(%{req: req}, args) do
    cql =
      cond do
        nonblank?(Map.get(args, "cql")) ->
          String.trim(args["cql"])

        nonblank?(Map.get(args, "query")) ->
          escaped = String.replace(String.trim(args["query"]), "\"", "\\\"")
          "type=page AND text ~ \"#{escaped}\""

        true ->
          "type=page"
      end

    limit = Map.get(args, "limit", 15)

    case request(req, :get, "/wiki/rest/api/content/search", params: [cql: cql, limit: limit]) do
      {:ok, body} -> encode_json(body)
      {:error, reason} -> {:error, reason}
    end
  end

  defp exec_read_page(%{req: req}, args) do
    with {:ok, page_id} <- require_nonblank(args, "page_id"),
         {:ok, body} <-
           request(req, :get, "/wiki/rest/api/content/#{page_id}",
             params: [expand: "body.storage,version,space"]
           ) do
      title = Map.get(body, "title", page_id)
      html = get_in(body, ["body", "storage", "value"]) || ""
      text = strip_html(html)
      {:ok, "# #{title}\n\n#{text}"}
    end
  end

  defp exec_create_page(state, args) do
    with {:ok, space} <- resolve_space(state, args),
         {:ok, title} <- require_nonblank(args, "title"),
         {:ok, body_html} <- require_nonblank(args, "body_html") do
      payload = %{
        "type" => "page",
        "title" => title,
        "space" => %{"key" => space},
        "body" => %{
          "storage" => %{"value" => body_html, "representation" => "storage"}
        }
      }

      case request(state.req, :post, "/wiki/rest/api/content", json: payload) do
        {:ok, body} -> encode_json(body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp strip_html(html) do
    html
    |> String.replace(~r/<\/(p|div|li|h[1-6]|tr)>/i, "\n")
    |> String.replace(~r/<br\s*\/?>/i, "\n")
    |> String.replace(~r/<[^>]+>/, "")
    |> String.replace(~r/\n{3,}/, "\n\n")
    |> String.trim()
  end

  defp resolve_space(state, args) do
    case Map.get(args, "space_key") || state.default_space do
      s when is_binary(s) and s != "" -> {:ok, String.trim(s)}
      _ -> {:error, "Missing required parameter 'space_key' and no default_space configured"}
    end
  end

  defp request(req, method, url, opts \\ []) do
    case Req.request(req, Keyword.merge([method: method, url: url], opts)) do
      {:ok, %Req.Response{status: s, body: body}} when s in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: s, body: %{"message" => m}}} ->
        {:error, "Confluence API error (HTTP #{s}): #{m}"}

      {:ok, %Req.Response{status: s, body: b}} ->
        {:error, "Confluence API error (HTTP #{s}): #{inspect(b)}"}

      {:error, e} ->
        {:error, "Confluence request failed: #{Exception.message(e)}"}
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
