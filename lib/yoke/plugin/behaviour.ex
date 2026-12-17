defmodule Yoke.Plugin.Behaviour do
  @moduledoc """
  Defines the behaviour contract for Yoke (Yoke) plugins.
  Plugins allow dynamic extension of tools and session hooks.
  Supports hot-code swapping without dropping active session state.
  """

  @type tool_param_schema :: %{
          type: String.t(),
          properties: map(),
          required: list(String.t())
        }

  @type tool_def :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:parameters) => tool_param_schema(),
          required(:execute) => (map() -> {:ok, String.t() | map()} | {:error, String.t()}),
          optional(:read_only) => boolean(),
          optional(:integration) => String.t() | nil
        }

  @callback name() :: String.t()
  @callback description() :: String.t()
  @callback tools() :: [tool_def()]

  @optional_callbacks [tools: 0]
end
