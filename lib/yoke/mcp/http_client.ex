defmodule Yoke.MCP.HTTPClient do
  @moduledoc """
  Model Context Protocol (MCP) client over Streamable HTTP / SSE transport.

  Supports remote MCP servers (such as hosted Figma, Linear, Notion, or custom
  HTTP MCP endpoints) using JSON-RPC 2.0 over HTTP POST.

  Handles both direct `application/json` responses and `text/event-stream` (SSE)
  responses, tracks the `mcp-session-id` header across requests, and resolves
  secret/env header references via `Yoke.Integration.Credentials`.
  """

  alias Yoke.Integration.Credentials
  alias Yoke.Json

  @protocol_version "2025-03-26"

  defstruct [:url, :headers, :session_id, :req, :server_info]

  @type t :: %__MODULE__{
          url: String.t(),
          headers: [{String.t(), String.t()}],
          session_id: String.t() | nil,
          req: Req.Request.t(),
          server_info: map() | nil
        }

  @doc """
  Connects to a remote MCP HTTP endpoint and performs the `initialize` handshake
  followed by `notifications/initialized`.

  ## Options
    * `:headers` — map or keyword list of HTTP headers (values may contain
      `env:...`, `secret:...`, or `${env:...}` / `${secret:...}` references)
    * `:cwd` — workspace root for resolving project-local secrets (default `"."`)
    * `:timeout` — request receive timeout in ms (default `30_000`)
    * `:req_plug` — optional Plug callback for tests
  """
  @spec connect(String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def connect(url, opts \\ []) when is_binary(url) do
    cwd = Keyword.get(opts, :cwd, ".")
    raw_headers = Keyword.get(opts, :headers, %{})
    timeout = Keyword.get(opts, :timeout, 30_000)

    with {:ok, resolved_headers} <- resolve_headers(raw_headers, cwd) do
      base_headers =
        [
          {"accept", "application/json, text/event-stream"},
          {"content-type", "application/json"}
        ] ++ resolved_headers

      req_opts =
        [
          url: url,
          headers: base_headers,
          receive_timeout: timeout,
          retry: false,
          decode_body: false
        ]
        |> maybe_put_plug(Keyword.get(opts, :req_plug))

      client = %__MODULE__{
        url: url,
        headers: base_headers,
        session_id: nil,
        req: Req.new(req_opts),
        server_info: nil
      }

      initialize(client)
    end
  end

  @doc "Fetches the list of tools advertised by the remote MCP server (`tools/list`)."
  @spec list_tools(t()) :: {:ok, [map()], t()} | {:error, String.t()}
  def list_tools(%__MODULE__{} = client) do
    case rpc_call(client, "tools/list", %{}) do
      {:ok, %{"tools" => tools}, new_client} when is_list(tools) ->
        {:ok, tools, new_client}

      {:ok, other, _new_client} ->
        {:error, "Unexpected tools/list result from #{client.url}: #{inspect(other)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Invokes a tool on the remote MCP server (`tools/call`)."
  @spec call_tool(t(), String.t(), map()) :: {:ok, term()} | {:error, String.t()}
  def call_tool(%__MODULE__{} = client, tool_name, arguments \\ %{})
      when is_binary(tool_name) and is_map(arguments) do
    params = %{"name" => tool_name, "arguments" => arguments}

    case rpc_call(client, "tools/call", params) do
      {:ok, %{"isError" => true, "content" => content}, _new_client} ->
        {:error, format_content(content)}

      {:ok, %{"content" => content}, _new_client} ->
        {:ok, format_content(content)}

      {:ok, result, _new_client} ->
        {:ok, format_content(result)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Verifies the remote MCP server is reachable by calling `ping` or falling back to `tools/list`."
  @spec ping(t()) :: {:ok, String.t()} | {:error, String.t()}
  def ping(%__MODULE__{} = client) do
    case rpc_call(client, "ping", %{}) do
      {:ok, _, _} ->
        {:ok, "Remote MCP server at #{client.url} responded to ping."}

      {:error, _} ->
        case list_tools(client) do
          {:ok, tools, _} ->
            {:ok, "Remote MCP server at #{client.url} is healthy (#{length(tools)} tool(s))."}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # ---------------------------------------------------------------------
  # Protocol helpers
  # ---------------------------------------------------------------------

  defp initialize(client) do
    params = %{
      "protocolVersion" => @protocol_version,
      "capabilities" => %{},
      "clientInfo" => %{"name" => "Yoke-Elixir", "version" => "0.36.2"}
    }

    with {:ok, result, client} <- rpc_call(client, "initialize", params) do
      server_info = Map.get(result, "serverInfo")
      client = %{client | server_info: server_info}
      _ = send_notification(client, "notifications/initialized", %{})
      {:ok, client}
    end
  end

  defp rpc_call(client, method, params) do
    req_id = System.unique_integer([:positive])

    payload = %{
      "jsonrpc" => "2.0",
      "id" => req_id,
      "method" => method,
      "params" => params
    }

    headers =
      if is_binary(client.session_id) and client.session_id != "" do
        [{"mcp-session-id", client.session_id}]
      else
        []
      end

    case Req.post(client.req, headers: headers, body: Json.encode!(payload)) do
      {:ok, %Req.Response{status: status, headers: resp_headers, body: body}}
      when status in 200..299 ->
        new_session = extract_header(resp_headers, "mcp-session-id") || client.session_id
        updated_client = %{client | session_id: new_session}

        case parse_rpc_body(body, resp_headers, req_id) do
          {:ok, %{"error" => err}} ->
            {:error, "MCP JSON-RPC error (#{method}): #{format_rpc_error(err)}"}

          {:ok, %{"result" => result}} ->
            {:ok, result, updated_client}

          {:ok, other} ->
            {:ok, other, updated_client}

          {:error, reason} ->
            {:error, reason}
        end

      {:ok, %Req.Response{status: status, body: body}} ->
        snippet = body |> to_string() |> String.slice(0, 300)
        {:error, "MCP HTTP error (HTTP #{status}) from #{client.url}: #{snippet}"}

      {:error, exception} ->
        {:error, "MCP HTTP request failed (#{client.url}): #{Exception.message(exception)}"}
    end
  end

  defp send_notification(client, method, params) do
    payload = %{"jsonrpc" => "2.0", "method" => method, "params" => params}

    headers =
      if is_binary(client.session_id) and client.session_id != "" do
        [{"mcp-session-id", client.session_id}]
      else
        []
      end

    Req.post(client.req, headers: headers, body: Json.encode!(payload))
  rescue
    _ -> :ok
  end

  @doc false
  @spec parse_rpc_body(term(), map(), integer() | nil) :: {:ok, map()} | {:error, String.t()}
  def parse_rpc_body(body, resp_headers, req_id \\ nil)

  def parse_rpc_body(body, _resp_headers, _req_id) when is_map(body), do: {:ok, body}

  def parse_rpc_body(body, resp_headers, req_id) when is_binary(body) do
    content_type = extract_header(resp_headers, "content-type") || ""

    if String.contains?(content_type, "text/event-stream") or sse_like?(body) do
      parse_sse_payload(body, req_id)
    else
      case Json.decode(String.trim(body)) do
        {:ok, %{} = map} -> {:ok, map}
        {:ok, other} -> {:ok, %{"result" => other}}
        {:error, reason} -> {:error, "Invalid JSON from MCP server: #{inspect(reason)}"}
      end
    end
  end

  def parse_rpc_body(other, _resp_headers, _req_id),
    do: {:error, "Unexpected MCP response body: #{inspect(other)}"}

  defp sse_like?(body) do
    trimmed = String.trim_leading(body)
    String.starts_with?(trimmed, "event:") or String.starts_with?(trimmed, "data:")
  end

  defp parse_sse_payload(body, req_id) do
    messages =
      body
      |> String.split(~r/\r?\n/)
      |> Enum.filter(&String.starts_with?(&1, "data:"))
      |> Enum.map(fn "data:" <> rest -> String.trim(rest) end)
      |> Enum.reject(&(&1 == "" or &1 == "[DONE]"))
      |> Enum.flat_map(fn chunk ->
        case Json.decode(chunk) do
          {:ok, %{} = map} -> [map]
          _ -> []
        end
      end)

    chosen =
      Enum.find(messages, fn m -> not is_nil(req_id) and Map.get(m, "id") == req_id end) ||
        Enum.find(messages, fn m -> Map.has_key?(m, "result") or Map.has_key?(m, "error") end) ||
        List.last(messages)

    case chosen do
      %{} = msg -> {:ok, msg}
      nil -> {:error, "Empty SSE response from MCP server"}
    end
  end

  defp resolve_headers(headers, cwd) do
    pairs =
      cond do
        is_map(headers) -> Map.to_list(headers)
        is_list(headers) -> headers
        true -> []
      end

    Enum.reduce_while(pairs, {:ok, []}, fn {k, v}, {:ok, acc} ->
      key = k |> to_string() |> String.downcase()

      case Credentials.resolve_value(v, cwd) do
        {:ok, resolved} ->
          str_val = to_string(resolved)
          maybe_register_header_secret(key, str_val)
          {:cont, {:ok, [{key, str_val} | acc]}}

        {:error, reason} ->
          {:halt, {:error, "Header '#{k}': #{reason}"}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp maybe_register_header_secret(key, val) do
    if key in ["authorization", "x-api-key", "api-key", "x-auth-token"] do
      token =
        case String.split(val, ~r/\s+/, parts: 2) do
          [_scheme, secret] -> secret
          [secret] -> secret
        end

      Credentials.register_secret(token)
    end
  end

  defp extract_header(headers, name) when is_map(headers) do
    target = String.downcase(name)

    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == target do
        case v do
          [first | _] -> to_string(first)
          val when is_binary(val) -> val
          _ -> nil
        end
      end
    end)
  end

  defp extract_header(_, _), do: nil

  defp format_rpc_error(%{"code" => code, "message" => msg}), do: "[#{code}] #{msg}"
  defp format_rpc_error(%{"message" => msg}), do: to_string(msg)
  defp format_rpc_error(other), do: inspect(other)

  defp format_content(content) when is_list(content) do
    Enum.map_join(content, "\n", fn
      %{"type" => "text", "text" => text} -> text
      %{"text" => text} -> text
      other -> inspect(other)
    end)
  end

  defp format_content(content) when is_binary(content), do: content

  defp format_content(content) when is_map(content) do
    case Json.encode(content, pretty: true) do
      {:ok, json} -> json
      {:error, _} -> inspect(content, pretty: true)
    end
  end

  defp format_content(other), do: to_string(other)

  defp maybe_put_plug(opts, nil), do: opts
  defp maybe_put_plug(opts, plug), do: Keyword.put(opts, :plug, plug)
end
