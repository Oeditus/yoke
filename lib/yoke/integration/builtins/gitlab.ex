defmodule Yoke.Integration.Builtins.GitLab do
  @moduledoc """
  Built-in GitLab REST API v4 integration for Yoke.

  Supports issues, merge requests, pipeline job logs, and MR notes against
  gitlab.com or self-hosted GitLab instances.
  """

  @behaviour Yoke.Integration.Behaviour

  alias Yoke.Json

  @default_base_url "https://gitlab.com/api/v4"

  @impl true
  def id, do: "gitlab"

  @impl true
  def description, do: "GitLab REST API v4 integration (issues, MRs, pipeline logs, MR notes)"

  @impl true
  def config_schema do
    %{
      credentials: [
        %{
          key: "token",
          env: "GITLAB_TOKEN",
          secret: true,
          required: true,
          doc: "GitLab Personal or Project Access Token"
        }
      ],
      options: [
        %{
          key: "default_project",
          default: nil,
          doc: "Optional default GitLab project path (\"group/project\") or numeric ID"
        },
        %{
          key: "base_url",
          default: @default_base_url,
          doc: "GitLab API v4 base URL (override for self-hosted GitLab)"
        }
      ]
    }
  end

  @impl true
  def init(%{credentials: creds, options: opts}) do
    token = Map.get(creds, "token")

    if is_binary(token) and String.trim(token) != "" do
      base_url = Map.get(opts, "base_url") || @default_base_url

      req_opts =
        [
          base_url: base_url,
          headers: [{"private-token", String.trim(token)}],
          retry: false
        ]
        |> maybe_put_plug(Map.get(opts, "req_plug"))

      {:ok, %{req: Req.new(req_opts), default_project: Map.get(opts, "default_project")}}
    else
      {:error, "Missing GitLab token (set GITLAB_TOKEN or secret:gitlab.token)"}
    end
  end

  @impl true
  def health_check(%{req: req}) do
    case request(req, :get, "/user") do
      {:ok, %{"username" => u}} -> {:ok, "Authenticated to GitLab as @#{u}"}
      {:ok, _} -> {:ok, "Authenticated to GitLab"}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def tools(state) do
    [
      %{
        name: "gitlab_get_issue",
        description: "Fetch a GitLab issue by IID.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            project: %{type: "string", description: "Project path (\"group/repo\") or numeric ID"},
            iid: %{type: "integer", description: "Issue IID"}
          },
          required: ["iid"]
        },
        execute: fn args -> exec_get_issue(state, args) end
      },
      %{
        name: "gitlab_get_mr",
        description: "Fetch a GitLab Merge Request and its notes by IID.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            project: %{type: "string", description: "Project path (\"group/repo\") or numeric ID"},
            iid: %{type: "integer", description: "Merge Request IID"}
          },
          required: ["iid"]
        },
        execute: fn args -> exec_get_mr(state, args) end
      },
      %{
        name: "gitlab_get_pipeline_logs",
        description:
          "Fetch GitLab CI pipelines for a ref, or the raw log trace for a specific job_id.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            project: %{type: "string", description: "Project path (\"group/repo\") or numeric ID"},
            ref: %{
              type: "string",
              description: "Optional branch/tag ref to list recent pipelines"
            },
            job_id: %{
              type: "integer",
              description: "Optional CI job ID to fetch its raw trace log"
            }
          },
          required: []
        },
        execute: fn args -> exec_get_pipeline_logs(state, args) end
      },
      %{
        name: "gitlab_add_mr_note",
        description: "Post a comment/note on a GitLab Merge Request.",
        read_only: false,
        parameters: %{
          type: "object",
          properties: %{
            project: %{type: "string", description: "Project path (\"group/repo\") or numeric ID"},
            iid: %{type: "integer", description: "Merge Request IID"},
            body: %{type: "string", description: "Comment text in Markdown"}
          },
          required: ["iid", "body"]
        },
        execute: fn args -> exec_add_mr_note(state, args) end
      }
    ]
  end

  defp exec_get_issue(state, args) do
    with {:ok, proj} <- resolve_project(state, args),
         {:ok, iid} <- require_int(args, "iid"),
         {:ok, issue} <- request(state.req, :get, "/projects/#{proj}/issues/#{iid}") do
      encode_json(issue)
    end
  end

  defp exec_get_mr(state, args) do
    with {:ok, proj} <- resolve_project(state, args),
         {:ok, iid} <- require_int(args, "iid"),
         {:ok, mr} <- request(state.req, :get, "/projects/#{proj}/merge_requests/#{iid}") do
      notes =
        case request(state.req, :get, "/projects/#{proj}/merge_requests/#{iid}/notes") do
          {:ok, list} when is_list(list) -> list
          _ -> []
        end

      encode_json(%{merge_request: mr, notes: notes})
    end
  end

  defp exec_get_pipeline_logs(state, args) do
    with {:ok, proj} <- resolve_project(state, args) do
      case Map.get(args, "job_id") do
        job_id when is_integer(job_id) ->
          case request(state.req, :get, "/projects/#{proj}/jobs/#{job_id}/trace",
                 decode_body: false
               ) do
            {:ok, trace} -> {:ok, to_string(trace)}
            {:error, reason} -> {:error, reason}
          end

        _ ->
          params =
            [per_page: 5]
            |> then(fn p ->
              case Map.get(args, "ref") do
                r when is_binary(r) and r != "" -> Keyword.put(p, :ref, r)
                _ -> p
              end
            end)

          case request(state.req, :get, "/projects/#{proj}/pipelines", params: params) do
            {:ok, pipelines} -> encode_json(pipelines)
            {:error, reason} -> {:error, reason}
          end
      end
    end
  end

  defp exec_add_mr_note(state, args) do
    with {:ok, proj} <- resolve_project(state, args),
         {:ok, iid} <- require_int(args, "iid"),
         {:ok, body} <- require_nonblank(args, "body") do
      case request(state.req, :post, "/projects/#{proj}/merge_requests/#{iid}/notes",
             json: %{"body" => body}
           ) do
        {:ok, note} -> encode_json(note)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp request(req, method, url, opts \\ []) do
    case Req.request(req, Keyword.merge([method: method, url: url], opts)) do
      {:ok, %Req.Response{status: s, body: body}} when s in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: s, body: %{"message" => m}}} ->
        {:error, "GitLab API error (HTTP #{s}): #{inspect(m)}"}

      {:ok, %Req.Response{status: s, body: b}} ->
        {:error, "GitLab API error (HTTP #{s}): #{inspect(b)}"}

      {:error, e} ->
        {:error, "GitLab request failed: #{Exception.message(e)}"}
    end
  end

  defp resolve_project(state, args) do
    case Map.get(args, "project") || state.default_project do
      p when is_binary(p) and p != "" -> {:ok, URI.encode_www_form(String.trim(p))}
      p when is_integer(p) -> {:ok, Integer.to_string(p)}
      _ -> {:error, "Missing required parameter 'project' and no default_project configured"}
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

  defp require_int(args, key) do
    case Map.get(args, key) do
      n when is_integer(n) -> {:ok, n}
      _ -> {:error, "Missing required integer parameter '#{key}'"}
    end
  end

  defp maybe_put_plug(opts, nil), do: opts
  defp maybe_put_plug(opts, plug), do: Keyword.put(opts, :plug, plug)

  defp encode_json(data) do
    case Json.encode(data, pretty: true) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> {:ok, inspect(data, pretty: true)}
    end
  end
end
