defmodule Yoke.Integration.Behaviour do
  @moduledoc """
  Behaviour contract for Yoke integrations.

  An integration is a configured, credentialed capability unit (such as Figma,
  Google Drive, Linear, or a custom internal API) that exposes one or more tools
  to Yoke sessions.

  Integrations can be built-in (`Yoke.Integration.Builtins.*`) or user-supplied
  Elixir modules (`.ex` / `.exs`) placed in:

    * `./.yoke/integrations/` (per-project scope)
    * `~/.yoke/integrations/` (system-wide scope)
    * or referenced by explicit path in `config.json`

  Unlike plain `Yoke.Plugin.Behaviour` modules, integrations declare their
  credential and option schema via `config_schema/0`, receive resolved config
  and credentials in `init/1`, return tools closed over their initialized state
  via `tools/1`, and may optionally implement `health_check/1` and
  `terminate/1`.
  """

  @type credential_field :: %{
          required(:key) => String.t(),
          optional(:env) => String.t() | nil,
          optional(:secret) => boolean(),
          optional(:required) => boolean(),
          optional(:doc) => String.t()
        }

  @type option_field :: %{
          required(:key) => String.t(),
          optional(:default) => term(),
          optional(:doc) => String.t()
        }

  @type config_schema :: %{
          optional(:credentials) => [credential_field()],
          optional(:options) => [option_field()]
        }

  @doc ~s{Unique, lowercase identifier for the integration (e.g. `"figma"`, `"gdrive"`).}
  @callback id() :: String.t()

  @doc "Short human-readable description shown in `/integrations`."
  @callback description() :: String.t()

  @doc """
  Declares expected credentials and options.

  Used by `Yoke.Integration.Credentials` to resolve env fallbacks, by
  `/integrations add` to prompt for required credentials, and by the secret
  redactor to identify secret values.
  """
  @callback config_schema() :: config_schema()

  @doc """
  Initializes the integration with resolved `config`, which has the shape:

      %{
        id: String.t(),
        credentials: %{String.t() => term()},
        options: %{String.t() => term()},
        cwd: String.t()
      }

  Returns `{:ok, state}` or `{:error, reason}`.
  """
  @callback init(config :: map()) :: {:ok, state :: term()} | {:error, term()}

  @doc """
  Returns the list of `Yoke.Plugin.Behaviour.tool_def()` maps exposed by this
  integration, closed over the opaque `state` returned by `init/1`.

  Tool definitions should set `read_only: true | false` explicitly so Yoke's
  interactive permission gate and `:ci` policy can enforce safety accurately.
  """
  @callback tools(state :: term()) :: [Yoke.Plugin.Behaviour.tool_def()]

  @doc "Optional connectivity/auth check invoked by `/integrations test <id>`."
  @callback health_check(state :: term()) :: :ok | {:ok, String.t()} | {:error, term()}

  @doc "Optional cleanup callback invoked on unload, reload, or shutdown."
  @callback terminate(state :: term()) :: :ok

  @optional_callbacks [health_check: 1, terminate: 1]
end
