defmodule Yoke.Integration.Builtins.Slack do
  @moduledoc """
  Built-in Slack Web API integration for Yoke.

  Supports listing channels, reading threads, searching messages, and posting
  messages/replies using a Slack Bot/User OAuth token (`SLACK_BOT_TOKEN`).
  """

  @behaviour Yoke.Integration.Behaviour

  alias Yoke.Json

  @default_base_url "https://slack.com/api"

  @impl true
  def id, do: "slack"

  @impl true
  def description, do: "Slack Web API integration (channels, threads, search, post messages)"

  @impl true
  def config_schema do
    %{
      credentials: [
        %{
          key: "bot_token",
          env: "SLACK_BOT_TOKEN",
          secret: true,
          required: true,
          doc: "Slack Bot or User OAuth Token (xoxb-... or xoxp-...)"
        }
      ],
      options: [
        %{key: "default_channel", default: nil, doc: "Optional default Slack channel ID"},
        %{key: "base_url", default: @default_base_url, doc: "Slack Web API base URL"}
      ]
    }
  end

  @impl true
  def init(%{credentials: creds, options: opts}) do
    token = Map.get(creds, "bot_token")

    if is_binary(token) and String.trim(token) != "" do
      base_url = Map.get(opts, "base_url") || @default_base_url

      req_opts =
        [
          base_url: String.trim_trailing(base_url, "/"),
          headers: [{"authorization", "Bearer #{String.trim(token)}"}],
          retry: false
        ]
        |> maybe_put_plug(Map.get(opts, "req_plug"))

      {:ok, %{req: Req.new(req_opts), default_channel: Map.get(opts, "default_channel")}}
    else
      {:error, "Missing Slack bot_token (set SLACK_BOT_TOKEN or secret:slack.bot_token)"}
    end
  end

  @impl true
  def health_check(%{req: req}) do
    case slack_call(req, :post, "/auth.test") do
      {:ok, %{"team" => team, "user" => user}} ->
        {:ok, "Authenticated to Slack workspace '#{team}' as @#{user}"}

      {:ok, _} ->
        {:ok, "Authenticated to Slack"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def tools(state) do
    [
      %{
        name: "slack_list_channels",
        description: "List public and private Slack channels accessible to the token.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            types: %{
              type: "string",
              description: "Channel types (default: \"public_channel,private_channel\")"
            },
            limit: %{type: "integer", description: "Max channels to return (default: 50)"}
          },
          required: []
        },
        execute: fn args -> exec_list_channels(state, args) end
      },
      %{
        name: "slack_read_thread",
        description:
          "Read messages in a Slack thread (or recent channel history if thread_ts is omitted).",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            channel: %{
              type: "string",
              description: "Slack channel ID (optional if default_channel is set)"
            },
            thread_ts: %{
              type: "string",
              description: "Optional parent message timestamp (ts) to read thread replies"
            },
            limit: %{type: "integer", description: "Max messages (default: 30)"}
          },
          required: []
        },
        execute: fn args -> exec_read_thread(state, args) end
      },
      %{
        name: "slack_search_messages",
        description: "Search Slack messages across channels.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            query: %{type: "string", description: "Slack search query"},
            count: %{type: "integer", description: "Max results (default: 20)"}
          },
          required: ["query"]
        },
        execute: fn args -> exec_search_messages(state, args) end
      },
      %{
        name: "slack_post_message",
        description: "Post a message (or thread reply) to a Slack channel.",
        read_only: false,
        parameters: %{
          type: "object",
          properties: %{
            channel: %{
              type: "string",
              description: "Slack channel ID (optional if default_channel is set)"
            },
            text: %{type: "string", description: "Message text (Slack mrkdwn)"},
            thread_ts: %{
              type: "string",
              description: "Optional parent timestamp to reply in a thread"
            }
          },
          required: ["text"]
        },
        execute: fn args -> exec_post_message(state, args) end
      }
    ]
  end

  defp exec_list_channels(%{req: req}, args) do
    types = Map.get(args, "types", "public_channel,private_channel")
    limit = Map.get(args, "limit", 50)

    case slack_call(req, :get, "/conversations.list", params: [types: types, limit: limit]) do
      {:ok, body} -> encode_json(body)
      {:error, reason} -> {:error, reason}
    end
  end

  defp exec_read_thread(state, args) do
    with {:ok, channel} <- resolve_channel(state, args) do
      limit = Map.get(args, "limit", 30)

      case Map.get(args, "thread_ts") do
        ts when is_binary(ts) and ts != "" ->
          case slack_call(state.req, :get, "/conversations.replies",
                 params: [channel: channel, ts: ts, limit: limit]
               ) do
            {:ok, body} -> encode_json(body)
            {:error, reason} -> {:error, reason}
          end

        _ ->
          case slack_call(state.req, :get, "/conversations.history",
                 params: [channel: channel, limit: limit]
               ) do
            {:ok, body} -> encode_json(body)
            {:error, reason} -> {:error, reason}
          end
      end
    end
  end

  defp exec_search_messages(%{req: req}, args) do
    with {:ok, query} <- require_nonblank(args, "query") do
      count = Map.get(args, "count", 20)

      case slack_call(req, :get, "/search.messages", params: [query: query, count: count]) do
        {:ok, body} -> encode_json(body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp exec_post_message(state, args) do
    with {:ok, channel} <- resolve_channel(state, args),
         {:ok, text} <- require_nonblank(args, "text") do
      payload =
        %{"channel" => channel, "text" => text}
        |> then(fn p ->
          case Map.get(args, "thread_ts") do
            ts when is_binary(ts) and ts != "" -> Map.put(p, "thread_ts", ts)
            _ -> p
          end
        end)

      case slack_call(state.req, :post, "/chat.postMessage", json: payload) do
        {:ok, body} -> encode_json(body)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp slack_call(req, method, path, opts \\ []) do
    case Req.request(req, Keyword.merge([method: method, url: path], opts)) do
      {:ok, %Req.Response{status: s, body: %{"ok" => true} = body}} when s in 200..299 ->
        {:ok, body}

      {:ok, %Req.Response{body: %{"ok" => false, "error" => err}}} ->
        {:error, "Slack API error: #{err}"}

      {:ok, %Req.Response{status: s, body: b}} ->
        {:error, "Slack HTTP #{s}: #{inspect(b)}"}

      {:error, e} ->
        {:error, "Slack request failed: #{Exception.message(e)}"}
    end
  end

  defp resolve_channel(state, args) do
    case Map.get(args, "channel") || state.default_channel do
      c when is_binary(c) and c != "" -> {:ok, String.trim(c)}
      _ -> {:error, "Missing required parameter 'channel' and no default_channel configured"}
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
