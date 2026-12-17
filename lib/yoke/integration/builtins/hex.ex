defmodule Yoke.Integration.Builtins.Hex do
  @moduledoc """
  Built-in Hex.pm / HexDocs API integration for Yoke.

  Zero authentication required for public packages (optional `HEX_API_KEY` for
  private Hex organizations). Exposes read-only tools for inspecting packages,
  searching Hex.pm, reading release metadata/dependencies, and checking
  retirements.
  """

  @behaviour Yoke.Integration.Behaviour

  alias Yoke.Json

  @default_base_url "https://hex.pm/api"

  @impl true
  def id, do: "hex"

  @impl true
  def description, do: "Hex.pm / HexDocs package intelligence (versions, releases, retirements)"

  @impl true
  def config_schema do
    %{
      credentials: [
        %{
          key: "api_key",
          env: "HEX_API_KEY",
          secret: true,
          required: false,
          doc: "Optional Hex.pm API key (only needed for private repos)"
        }
      ],
      options: [
        %{key: "base_url", default: @default_base_url, doc: "Hex.pm API base URL"}
      ]
    }
  end

  @impl true
  def init(%{credentials: creds, options: opts}) do
    base_url = Map.get(opts, "base_url") || @default_base_url
    api_key = Map.get(creds, "api_key")

    headers =
      [{"user-agent", "Yoke-Elixir"}] ++
        if is_binary(api_key) and String.trim(api_key) != "" do
          [{"authorization", String.trim(api_key)}]
        else
          []
        end

    req_opts =
      [
        base_url: String.trim_trailing(base_url, "/"),
        headers: headers,
        retry: false
      ]
      |> maybe_put_plug(Map.get(opts, "req_plug"))

    {:ok, %{req: Req.new(req_opts)}}
  end

  @impl true
  def health_check(%{req: req}) do
    case request(req, :get, "/packages/req") do
      {:ok, %{"name" => name, "latest_version" => vsn}} ->
        {:ok, "Hex.pm API reachable (sample package: #{name} #{vsn})"}

      {:ok, _} ->
        {:ok, "Hex.pm API reachable"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def tools(state) do
    [
      %{
        name: "hex_get_package",
        description:
          "Fetch Hex.pm package metadata, latest versions, docs URL, and recent releases.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            name: %{type: "string", description: "Hex package name (e.g. \"req\", \"ecto\")"}
          },
          required: ["name"]
        },
        execute: fn args -> exec_get_package(state, args) end
      },
      %{
        name: "hex_search_packages",
        description: "Search Hex.pm for Elixir/Erlang packages.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            query: %{type: "string", description: "Search query"},
            sort: %{
              type: "string",
              description:
                "Sort order: downloads, recent_downloads, name, inserted_at, updated_at (default: recent_downloads)"
            }
          },
          required: ["query"]
        },
        execute: fn args -> exec_search_packages(state, args) end
      },
      %{
        name: "hex_get_release",
        description:
          "Fetch detailed metadata, dependencies, and retirement status for a specific package release.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            name: %{type: "string", description: "Hex package name"},
            version: %{type: "string", description: "Release version (e.g. \"0.7.5\")"}
          },
          required: ["name", "version"]
        },
        execute: fn args -> exec_get_release(state, args) end
      },
      %{
        name: "hex_check_retirements",
        description:
          "Check whether a Hex package (or specific version) has any retired releases and why.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            name: %{type: "string", description: "Hex package name"},
            version: %{type: "string", description: "Optional specific version to check"}
          },
          required: ["name"]
        },
        execute: fn args -> exec_check_retirements(state, args) end
      }
    ]
  end

  defp exec_get_package(%{req: req}, args) do
    with {:ok, name} <- require_nonblank(args, "name"),
         {:ok, body} <- request(req, :get, "/packages/#{URI.encode_www_form(name)}") do
      encode_json(body)
    end
  end

  defp exec_search_packages(%{req: req}, args) do
    with {:ok, query} <- require_nonblank(args, "query") do
      sort = Map.get(args, "sort", "recent_downloads")

      case request(req, :get, "/packages", params: [search: query, sort: sort]) do
        {:ok, list} when is_list(list) ->
          summary =
            list
            |> Enum.take(15)
            |> Enum.map(fn p ->
              %{
                name: p["name"],
                latest_version: p["latest_version"],
                description: get_in(p, ["meta", "description"]),
                docs_html_url: p["docs_html_url"],
                downloads: get_in(p, ["downloads", "recent"])
              }
            end)

          encode_json(summary)

        {:ok, body} ->
          encode_json(body)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp exec_get_release(%{req: req}, args) do
    with {:ok, name} <- require_nonblank(args, "name"),
         {:ok, version} <- require_nonblank(args, "version"),
         {:ok, body} <-
           request(
             req,
             :get,
             "/packages/#{URI.encode_www_form(name)}/releases/#{URI.encode_www_form(version)}"
           ) do
      encode_json(body)
    end
  end

  defp exec_check_retirements(%{req: req}, args) do
    with {:ok, name} <- require_nonblank(args, "name"),
         {:ok, pkg} <- request(req, :get, "/packages/#{URI.encode_www_form(name)}") do
      retirements = Map.get(pkg, "retirements") || %{}

      result =
        case Map.get(args, "version") do
          v when is_binary(v) and v != "" ->
            %{
              package: name,
              version: v,
              retired: Map.has_key?(retirements, v),
              retirement: Map.get(retirements, v),
              latest_stable_version: pkg["latest_stable_version"]
            }

          _ ->
            %{
              package: name,
              latest_stable_version: pkg["latest_stable_version"],
              retired_count: map_size(retirements),
              retirements: retirements
            }
        end

      encode_json(result)
    end
  end

  defp request(req, method, url, opts \\ []) do
    case Req.request(req, Keyword.merge([method: method, url: url], opts)) do
      {:ok, %Req.Response{status: s, body: body}} when s in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{status: s, body: %{"message" => m}}} ->
        {:error, "Hex.pm API error (HTTP #{s}): #{m}"}

      {:ok, %Req.Response{status: s, body: b}} ->
        {:error, "Hex.pm API error (HTTP #{s}): #{inspect(b)}"}

      {:error, e} ->
        {:error, "Hex.pm request failed: #{Exception.message(e)}"}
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

  defp maybe_put_plug(opts, nil), do: opts
  defp maybe_put_plug(opts, plug), do: Keyword.put(opts, :plug, plug)

  defp encode_json(data) do
    case Json.encode(data, pretty: true) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> {:ok, inspect(data, pretty: true)}
    end
  end
end
