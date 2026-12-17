defmodule Yoke.Integration.Builtins.GitHub do
  @moduledoc """
  Built-in GitHub REST API v3 integration for Yoke.

  Unlocks GitHub issues, pull requests, comments, and Actions CI workflow
  run/job logs as first-class tools.
  """

  @behaviour Yoke.Integration.Behaviour

  alias Yoke.Json

  @default_base_url "https://api.github.com"

  @impl true
  def id, do: "github"

  @impl true
  def description, do: "GitHub REST API integration (issues, PRs, CI workflow logs, comments)"

  @impl true
  def config_schema do
    %{
      credentials: [
        %{
          key: "token",
          env: "GITHUB_TOKEN",
          secret: true,
          required: true,
          doc: "GitHub Personal Access Token (or fine-grained token)"
        }
      ],
      options: [
        %{
          key: "default_repo",
          default: nil,
          doc: "Optional default repository in \"owner/repo\" format"
        },
        %{
          key: "base_url",
          default: @default_base_url,
          doc: "GitHub API base URL (override for GitHub Enterprise)"
        }
      ]
    }
  end

  @impl true
  def init(%{credentials: creds, options: opts}) do
    token = Map.get(creds, "token") || System.get_env("GH_TOKEN")

    if is_binary(token) and String.trim(token) != "" do
      base_url = Map.get(opts, "base_url") || @default_base_url

      req_opts =
        [
          base_url: base_url,
          headers: [
            {"authorization", "Bearer #{String.trim(token)}"},
            {"accept", "application/vnd.github+json"},
            {"x-github-api-version", "2022-11-28"},
            {"user-agent", "Yoke-Elixir"}
          ],
          retry: false
        ]
        |> maybe_put_plug(Map.get(opts, "req_plug"))

      {:ok, %{req: Req.new(req_opts), default_repo: Map.get(opts, "default_repo")}}
    else
      {:error, "Missing GitHub token (set GITHUB_TOKEN or secret:github.token)"}
    end
  end

  @impl true
  def health_check(%{req: req}) do
    case request(req, :get, "/user") do
      {:ok, %{"login" => login}} -> {:ok, "Authenticated to GitHub as @#{login}"}
      {:ok, _} -> {:ok, "Authenticated to GitHub"}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def tools(state) do
    [
      %{
        name: "github_get_issue",
        description: "Fetch a GitHub issue and its comments.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            repo: %{
              type: "string",
              description: "\"owner/repo\" (optional if default_repo is set)"
            },
            number: %{type: "integer", description: "Issue number"}
          },
          required: ["number"]
        },
        execute: fn args -> exec_get_issue(state, args) end
      },
      %{
        name: "github_list_issues",
        description: "List issues in a GitHub repository filtered by state and optional labels.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            repo: %{
              type: "string",
              description: "\"owner/repo\" (optional if default_repo is set)"
            },
            state: %{type: "string", description: "open, closed, or all (default: open)"},
            labels: %{type: "string", description: "Comma-separated label names"},
            per_page: %{type: "integer", description: "Results per page (default: 20)"}
          },
          required: []
        },
        execute: fn args -> exec_list_issues(state, args) end
      },
      %{
        name: "github_get_pr",
        description: "Fetch a GitHub Pull Request's metadata, changed-file counts, and reviews.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            repo: %{
              type: "string",
              description: "\"owner/repo\" (optional if default_repo is set)"
            },
            number: %{type: "integer", description: "Pull request number"}
          },
          required: ["number"]
        },
        execute: fn args -> exec_get_pr(state, args) end
      },
      %{
        name: "github_get_ci_logs",
        description:
          "Inspect GitHub Actions workflow runs and jobs for a branch or specific run_id.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            repo: %{
              type: "string",
              description: "\"owner/repo\" (optional if default_repo is set)"
            },
            branch: %{type: "string", description: "Optional branch name to filter recent runs"},
            run_id: %{
              type: "integer",
              description: "Optional specific workflow run ID to inspect jobs"
            }
          },
          required: []
        },
        execute: fn args -> exec_get_ci_logs(state, args) end
      },
      %{
        name: "github_create_issue",
        description: "Create a new GitHub issue.",
        read_only: false,
        parameters: %{
          type: "object",
          properties: %{
            repo: %{
              type: "string",
              description: "\"owner/repo\" (optional if default_repo is set)"
            },
            title: %{type: "string", description: "Issue title"},
            body: %{type: "string", description: "Issue description in Markdown"},
            labels: %{type: "array", description: "Optional list of label strings"}
          },
          required: ["title"]
        },
        execute: fn args -> exec_create_issue(state, args) end
      },
      %{
        name: "github_add_comment",
        description: "Add a comment to a GitHub issue or pull request.",
        read_only: false,
        parameters: %{
          type: "object",
          properties: %{
            repo: %{
              type: "string",
              description: "\"owner/repo\" (optional if default_repo is set)"
            },
            number: %{type: "integer", description: "Issue or PR number"},
            body: %{type: "string", description: "Comment text in Markdown"}
          },
          required: ["number", "body"]
        },
        execute: fn args -> exec_add_comment(state, args) end
      }
    ]
  end

  # ---------------------------------------------------------------------
  # Tool executors
  # ---------------------------------------------------------------------

  defp exec_get_issue(state, args) do
    with {:ok, repo} <- resolve_repo(state, args),
         {:ok, number} <- require_int(args, "number"),
         {:ok, issue} <- request(state.req, :get, "/repos/#{repo}/issues/#{number}") do
      comments =
        case request(state.req, :get, "/repos/#{repo}/issues/#{number}/comments") do
          {:ok, list} when is_list(list) -> list
          _ -> []
        end

      encode_json(%{issue: issue, comments: comments})
    end
  end

  defp exec_list_issues(state, args) do
    with {:ok, repo} <- resolve_repo(state, args) do
      params =
        [state: Map.get(args, "state", "open"), per_page: Map.get(args, "per_page", 20)]
        |> maybe_put_param(:labels, Map.get(args, "labels"))

      case request(state.req, :get, "/repos/#{repo}/issues", params: params) do
        {:ok, list} -> encode_json(list)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp exec_get_pr(state, args) do
    with {:ok, repo} <- resolve_repo(state, args),
         {:ok, number} <- require_int(args, "number"),
         {:ok, pr} <- request(state.req, :get, "/repos/#{repo}/pulls/#{number}") do
      encode_json(pr)
    end
  end

  defp exec_get_ci_logs(state, args) do
    with {:ok, repo} <- resolve_repo(state, args) do
      case Map.get(args, "run_id") do
        run_id when is_integer(run_id) ->
          case request(state.req, :get, "/repos/#{repo}/actions/runs/#{run_id}/jobs") do
            {:ok, jobs} -> encode_json(jobs)
            {:error, reason} -> {:error, reason}
          end

        _ ->
          params =
            [per_page: 5]
            |> maybe_put_param(:branch, Map.get(args, "branch"))

          case request(state.req, :get, "/repos/#{repo}/actions/runs", params: params) do
            {:ok, runs} -> encode_json(runs)
            {:error, reason} -> {:error, reason}
          end
      end
    end
  end

  defp exec_create_issue(state, args) do
    with {:ok, repo} <- resolve_repo(state, args),
         {:ok, title} <- require_nonblank(args, "title") do
      payload =
        %{"title" => title}
        |> maybe_put_map("body", Map.get(args, "body"))
        |> maybe_put_map("labels", Map.get(args, "labels"))

      case request(state.req, :post, "/repos/#{repo}/issues", json: payload) do
        {:ok, issue} -> encode_json(issue)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp exec_add_comment(state, args) do
    with {:ok, repo} <- resolve_repo(state, args),
         {:ok, number} <- require_int(args, "number"),
         {:ok, body} <- require_nonblank(args, "body") do
      case request(state.req, :post, "/repos/#{repo}/issues/#{number}/comments",
             json: %{"body" => body}
           ) do
        {:ok, comment} -> encode_json(comment)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # ---------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------

  defp request(req, method, url, opts \\ []) do
    case Req.request(req, Keyword.merge([method: method, url: url], opts)) do
      {:ok, %Req.Response{status: s, body: body}} when s in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: s, body: %{"message" => m}}} ->
        {:error, "GitHub API error (HTTP #{s}): #{m}"}

      {:ok, %Req.Response{status: s, body: b}} ->
        {:error, "GitHub API error (HTTP #{s}): #{inspect(b)}"}

      {:error, e} ->
        {:error, "GitHub request failed: #{Exception.message(e)}"}
    end
  end

  defp resolve_repo(state, args) do
    case Map.get(args, "repo") || state.default_repo do
      r when is_binary(r) and r != "" ->
        {:ok, String.trim(r)}

      _ ->
        {:error,
         "Missing required parameter 'repo' (\"owner/repo\") and no default_repo configured"}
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
      n when is_integer(n) ->
        {:ok, n}

      s when is_binary(s) ->
        case Integer.parse(s) do
          {n, ""} -> {:ok, n}
          _ -> {:error, "Parameter '#{key}' must be an integer"}
        end

      _ ->
        {:error, "Missing required integer parameter '#{key}'"}
    end
  end

  defp maybe_put_param(params, _k, nil), do: params
  defp maybe_put_param(params, _k, ""), do: params
  defp maybe_put_param(params, k, v), do: Keyword.put(params, k, v)

  defp maybe_put_map(map, _k, nil), do: map
  defp maybe_put_map(map, _k, ""), do: map
  defp maybe_put_map(map, k, v), do: Map.put(map, k, v)

  defp maybe_put_plug(opts, nil), do: opts
  defp maybe_put_plug(opts, plug), do: Keyword.put(opts, :plug, plug)

  defp encode_json(data) do
    case Json.encode(data, pretty: true) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> {:ok, inspect(data, pretty: true)}
    end
  end
end
