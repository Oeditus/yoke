defmodule Yoke.Integration.Builtins.Figma do
  @moduledoc """
  Built-in Figma REST API integration for Yoke.

  Provides read-only tools for inspecting Figma files, nodes, rendered images,
  and comments, plus a write tool for posting comments.

  ## Authentication

  Requires a Figma Personal Access Token via:

    * `~/.yoke/credentials.json` or `.yoke/credentials.local.json` (`secret:figma.access_token`)
    * or the `FIGMA_ACCESS_TOKEN` environment variable
  """

  @behaviour Yoke.Integration.Behaviour

  alias Yoke.Json

  @default_base_url "https://api.figma.com/v1"

  @impl true
  def id, do: "figma"

  @impl true
  def description, do: "Figma REST API integration (files, nodes, images, comments)"

  @impl true
  def config_schema do
    %{
      credentials: [
        %{
          key: "access_token",
          env: "FIGMA_ACCESS_TOKEN",
          secret: true,
          required: true,
          doc: "Figma Personal Access Token"
        }
      ],
      options: [
        %{
          key: "default_file_key",
          default: nil,
          doc: "Optional default Figma file key or URL used when file_key is omitted"
        },
        %{
          key: "base_url",
          default: @default_base_url,
          doc: "Figma API base URL"
        }
      ]
    }
  end

  @impl true
  def init(%{credentials: creds, options: opts}) do
    token = Map.get(creds, "access_token")

    if is_binary(token) and String.trim(token) != "" do
      base_url = Map.get(opts, "base_url") || @default_base_url
      default_file_key = normalize_file_key(Map.get(opts, "default_file_key"))

      req_opts =
        [
          base_url: base_url,
          headers: [{"x-figma-token", String.trim(token)}],
          retry: false
        ]
        |> maybe_put_plug(Map.get(opts, "req_plug"))

      req = Req.new(req_opts)

      {:ok, %{req: req, default_file_key: default_file_key}}
    else
      {:error, "Missing Figma access_token"}
    end
  end

  @impl true
  def health_check(%{req: req}) do
    case request(req, :get, "/me") do
      {:ok, %{"handle" => handle} = body} ->
        email = Map.get(body, "email")
        suffix = if is_binary(email) and email != "", do: " (#{email})", else: ""
        {:ok, "Authenticated to Figma as #{handle}#{suffix}"}

      {:ok, %{"email" => email}} ->
        {:ok, "Authenticated to Figma as #{email}"}

      {:ok, _} ->
        {:ok, "Authenticated to Figma"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def tools(state) do
    [
      %{
        name: "figma_get_file",
        description:
          "Fetch a Figma file's metadata, pages, and document tree. Accepts either a file key or a Figma URL.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            file_key: %{
              type: "string",
              description:
                "Figma file key or full Figma file URL (optional if default_file_key is configured)"
            },
            depth: %{
              type: "integer",
              description: "Tree traversal depth (e.g. 2 for pages + top-level frames)"
            },
            ids: %{
              type: "string",
              description: "Optional comma-separated node IDs to narrow the response"
            }
          },
          required: []
        },
        execute: fn args -> exec_get_file(state, args) end
      },
      %{
        name: "figma_get_nodes",
        description: "Fetch specific nodes and their properties from a Figma file.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            file_key: %{
              type: "string",
              description: "Figma file key or URL (optional if default_file_key is configured)"
            },
            ids: %{
              type: "string",
              description: "Comma-separated list of node IDs (e.g. \"1:2,1:3\")"
            },
            depth: %{
              type: "integer",
              description: "Optional subtree depth"
            }
          },
          required: ["ids"]
        },
        execute: fn args -> exec_get_nodes(state, args) end
      },
      %{
        name: "figma_get_images",
        description: "Render and return image URLs for one or more Figma node IDs.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            file_key: %{
              type: "string",
              description: "Figma file key or URL (optional if default_file_key is configured)"
            },
            ids: %{
              type: "string",
              description: "Comma-separated list of node IDs to render"
            },
            format: %{
              type: "string",
              description: "Image format: png, jpg, svg, or pdf (default: png)"
            },
            scale: %{
              type: "number",
              description: "Image scale factor between 0.01 and 4 (default: 1)"
            }
          },
          required: ["ids"]
        },
        execute: fn args -> exec_get_images(state, args) end
      },
      %{
        name: "figma_get_comments",
        description: "List comments on a Figma file.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            file_key: %{
              type: "string",
              description: "Figma file key or URL (optional if default_file_key is configured)"
            }
          },
          required: []
        },
        execute: fn args -> exec_get_comments(state, args) end
      },
      %{
        name: "figma_post_comment",
        description: "Post a comment (or reply) to a Figma file.",
        read_only: false,
        parameters: %{
          type: "object",
          properties: %{
            file_key: %{
              type: "string",
              description: "Figma file key or URL (optional if default_file_key is configured)"
            },
            message: %{
              type: "string",
              description: "Comment text to post"
            },
            comment_id: %{
              type: "string",
              description: "Optional parent comment ID to reply to"
            }
          },
          required: ["message"]
        },
        execute: fn args -> exec_post_comment(state, args) end
      }
    ]
  end

  @doc """
  Extracts a Figma file key from either a raw key or a Figma URL such as
  `https://www.figma.com/design/<key>/...` or `https://www.figma.com/file/<key>/...`.
  """
  @spec normalize_file_key(term()) :: String.t() | nil
  def normalize_file_key(nil), do: nil

  def normalize_file_key(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" ->
        nil

      String.starts_with?(trimmed, "http://") or String.starts_with?(trimmed, "https://") ->
        case Regex.run(~r{figma\.com/(?:file|design|proto|board)/([A-Za-z0-9_-]+)}, trimmed) do
          [_, key] -> key
          _ -> trimmed
        end

      true ->
        trimmed
    end
  end

  def normalize_file_key(_), do: nil

  # ---------------------------------------------------------------------
  # Tool executors
  # ---------------------------------------------------------------------

  defp exec_get_file(state, args) do
    with {:ok, key} <- resolve_file_key(state, args) do
      params =
        []
        |> maybe_add_param(:depth, Map.get(args, "depth"))
        |> maybe_add_param(:ids, normalize_ids(Map.get(args, "ids")))

      case request(state.req, :get, "/files/#{key}", params: params) do
        {:ok, body} -> encode_json_result(body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp exec_get_nodes(state, args) do
    with {:ok, key} <- resolve_file_key(state, args),
         {:ok, ids} <- require_ids(args) do
      params =
        [ids: ids]
        |> maybe_add_param(:depth, Map.get(args, "depth"))

      case request(state.req, :get, "/files/#{key}/nodes", params: params) do
        {:ok, body} -> encode_json_result(body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp exec_get_images(state, args) do
    with {:ok, key} <- resolve_file_key(state, args),
         {:ok, ids} <- require_ids(args) do
      params =
        [ids: ids]
        |> maybe_add_param(:format, Map.get(args, "format"))
        |> maybe_add_param(:scale, Map.get(args, "scale"))

      case request(state.req, :get, "/images/#{key}", params: params) do
        {:ok, body} -> encode_json_result(body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp exec_get_comments(state, args) do
    with {:ok, key} <- resolve_file_key(state, args) do
      case request(state.req, :get, "/files/#{key}/comments") do
        {:ok, body} -> encode_json_result(body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp exec_post_comment(state, args) do
    with {:ok, key} <- resolve_file_key(state, args),
         {:ok, message} <- require_string(args, "message") do
      payload =
        %{"message" => message}
        |> maybe_put_map("comment_id", Map.get(args, "comment_id"))

      case request(state.req, :post, "/files/#{key}/comments", json: payload) do
        {:ok, body} -> encode_json_result(body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # ---------------------------------------------------------------------
  # HTTP & parameter helpers
  # ---------------------------------------------------------------------

  defp request(req, method, url, opts \\ []) do
    req_opts = Keyword.merge([method: method, url: url], opts)

    case Req.request(req, req_opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: %{"err" => err}}} ->
        {:error, "Figma API error (HTTP #{status}): #{err}"}

      {:ok, %Req.Response{status: status, body: %{"message" => msg}}} ->
        {:error, "Figma API error (HTTP #{status}): #{msg}"}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, "Figma API error (HTTP #{status}): #{inspect(body)}"}

      {:error, exception} ->
        {:error, "Figma request failed: #{Exception.message(exception)}"}
    end
  end

  defp resolve_file_key(state, args) do
    case normalize_file_key(Map.get(args, "file_key")) || state.default_file_key do
      nil ->
        {:error, "Missing required parameter 'file_key' (and no default_file_key configured)"}

      key ->
        {:ok, key}
    end
  end

  defp require_ids(args) do
    case normalize_ids(Map.get(args, "ids")) do
      nil -> {:error, "Missing required parameter 'ids'"}
      ids -> {:ok, ids}
    end
  end

  defp normalize_ids(ids) when is_list(ids) do
    joined =
      ids
      |> Enum.map(&to_string/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(",")

    if joined == "", do: nil, else: joined
  end

  defp normalize_ids(ids) when is_binary(ids) do
    trimmed = String.trim(ids)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_ids(_), do: nil

  defp require_string(args, key) do
    case Map.get(args, key) do
      val when is_binary(val) ->
        trimmed = String.trim(val)
        if trimmed == "", do: {:error, "Parameter '#{key}' cannot be empty"}, else: {:ok, trimmed}

      _ ->
        {:error, "Missing required parameter '#{key}'"}
    end
  end

  defp maybe_add_param(params, _k, nil), do: params
  defp maybe_add_param(params, _k, ""), do: params
  defp maybe_add_param(params, k, v), do: Keyword.put(params, k, v)

  defp maybe_put_map(map, _k, nil), do: map
  defp maybe_put_map(map, _k, ""), do: map
  defp maybe_put_map(map, k, v), do: Map.put(map, k, v)

  defp maybe_put_plug(opts, nil), do: opts
  defp maybe_put_plug(opts, plug), do: Keyword.put(opts, :plug, plug)

  defp encode_json_result(body) when is_map(body) or is_list(body) do
    case Json.encode(body, pretty: true) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> {:ok, inspect(body, pretty: true)}
    end
  end

  defp encode_json_result(other), do: {:ok, to_string(other)}
end
