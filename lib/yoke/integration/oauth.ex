defmodule Yoke.Integration.OAuth do
  @moduledoc """
  Reusable OAuth2 helper for Yoke integrations (such as Google Drive).

  Provides:

    * `0600`-permissioned token storage in `~/.yoke/tokens/<integration>.json`
    * Automatic access-token refresh when expired (with a 60s skew buffer)
    * Authorization URL construction & code exchange
    * Loopback (`127.0.0.1:<ephemeral>`) browser callback listener with CSRF
      `state` validation using Erlang `:gen_tcp` (zero extra dependencies)
  """

  alias Yoke.Config
  alias Yoke.Integration.Credentials

  @expiry_skew_seconds 60

  # ---------------------------------------------------------------------
  # Token storage (0600 JSON files)
  # ---------------------------------------------------------------------

  @doc "Returns the directory where OAuth token files are stored (`~/.yoke/tokens`)."
  @spec tokens_dir() :: String.t()
  def tokens_dir do
    case Application.get_env(:yoke, :tokens_dir) do
      dir when is_binary(dir) and dir != "" -> Path.expand(dir)
      _ -> Path.expand("~/.yoke/tokens")
    end
  end

  @doc "Returns the token file path for `integration_id`."
  @spec token_path(String.t()) :: String.t()
  def token_path(integration_id) when is_binary(integration_id) do
    Path.join(tokens_dir(), "#{integration_id}.json")
  end

  @doc "Loads the persisted OAuth token map for `integration_id`, or `:error` if absent."
  @spec load_tokens(String.t()) :: {:ok, map()} | :error
  def load_tokens(integration_id) when is_binary(integration_id) do
    path = token_path(integration_id)

    if File.regular?(path) do
      case Config.read_json_file(path) do
        %{} = map when map_size(map) > 0 -> {:ok, map}
        _ -> :error
      end
    else
      :error
    end
  end

  @doc "Persists an OAuth token map for `integration_id` with `0600` permissions."
  @spec save_tokens(String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def save_tokens(integration_id, tokens)
      when is_binary(integration_id) and is_map(tokens) do
    path = token_path(integration_id)

    with {:ok, written_path} <- Config.write_json_atomic(path, tokens) do
      _ = File.chmod(written_path, 0o600)
      register_token_secrets(tokens)
      {:ok, written_path}
    end
  end

  @doc "Deletes the persisted token file for `integration_id`."
  @spec delete_tokens(String.t()) :: :ok
  def delete_tokens(integration_id) when is_binary(integration_id) do
    _ = File.rm(token_path(integration_id))
    :ok
  end

  # ---------------------------------------------------------------------
  # Token validity & refresh
  # ---------------------------------------------------------------------

  @doc "Returns true when `tokens` is missing an `access_token` or expires within 60 seconds."
  @spec expired?(map()) :: boolean()
  def expired?(tokens) when is_map(tokens) do
    access = Map.get(tokens, "access_token")
    expires_at = Map.get(tokens, "expires_at")

    cond do
      not is_binary(access) or access == "" -> true
      is_integer(expires_at) -> System.system_time(:second) + @expiry_skew_seconds >= expires_at
      true -> false
    end
  end

  def expired?(_), do: true

  @doc """
  Returns a valid access token for `integration_id`, refreshing automatically
  if expired and a `refresh_token` + OAuth client credentials are available.

  ## Options
    * `:token_url` — OAuth2 token endpoint URL
    * `:client_id` — OAuth2 client ID
    * `:client_secret` — OAuth2 client secret
    * `:refresh_token` — optional explicit refresh token fallback
    * `:req_plug` — optional Plug callback for tests
  """
  @spec get_valid_access_token(String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def get_valid_access_token(integration_id, opts \\ []) when is_binary(integration_id) do
    cached =
      case load_tokens(integration_id) do
        {:ok, map} -> map
        :error -> %{}
      end

    if expired?(cached) do
      refresh_token = Map.get(cached, "refresh_token") || Keyword.get(opts, :refresh_token)
      client_id = Keyword.get(opts, :client_id)
      client_secret = Keyword.get(opts, :client_secret)
      token_url = Keyword.get(opts, :token_url)

      if nonblank?(refresh_token) and nonblank?(client_id) and nonblank?(token_url) do
        refresh_access_token(integration_id,
          token_url: token_url,
          client_id: client_id,
          client_secret: client_secret,
          refresh_token: refresh_token,
          existing_tokens: cached,
          req_plug: Keyword.get(opts, :req_plug)
        )
      else
        {:error,
         "No valid OAuth access token for '#{integration_id}'. Run `/integrations auth #{integration_id}` or configure credentials."}
      end
    else
      token = cached["access_token"]
      Credentials.register_secret(token)
      {:ok, token}
    end
  end

  @doc "Refreshes an OAuth2 access token using `refresh_token` and persists the updated bundle."
  @spec refresh_access_token(String.t(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def refresh_access_token(integration_id, opts) when is_binary(integration_id) do
    token_url = Keyword.fetch!(opts, :token_url)
    client_id = Keyword.fetch!(opts, :client_id)
    client_secret = Keyword.get(opts, :client_secret)
    refresh_token = Keyword.fetch!(opts, :refresh_token)
    existing = Keyword.get(opts, :existing_tokens, %{})

    form =
      [
        grant_type: "refresh_token",
        client_id: client_id,
        refresh_token: refresh_token
      ]
      |> maybe_put_kw(:client_secret, client_secret)

    req_opts =
      [url: token_url, form: form, retry: false]
      |> maybe_put_kw(:plug, Keyword.get(opts, :req_plug))

    case Req.post(req_opts) do
      {:ok, %Req.Response{status: status, body: %{"access_token" => access_token} = body}}
      when status in 200..299 ->
        merged = normalize_token_response(body, existing, refresh_token)
        _ = save_tokens(integration_id, merged)
        {:ok, access_token}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, "OAuth token refresh failed (HTTP #{status}): #{inspect(body)}"}

      {:error, exception} ->
        {:error, "OAuth token refresh request failed: #{Exception.message(exception)}"}
    end
  end

  # ---------------------------------------------------------------------
  # Authorization code flow & loopback server
  # ---------------------------------------------------------------------

  @doc "Builds an OAuth2 authorization URL."
  @spec build_authorize_url(keyword()) :: String.t()
  def build_authorize_url(opts) do
    auth_url = Keyword.fetch!(opts, :authorize_url)
    client_id = Keyword.fetch!(opts, :client_id)
    redirect_uri = Keyword.fetch!(opts, :redirect_uri)
    scopes = Keyword.get(opts, :scopes, [])
    state = Keyword.fetch!(opts, :state)

    scope_str =
      case scopes do
        list when is_list(list) -> Enum.join(list, " ")
        str when is_binary(str) -> str
        _ -> ""
      end

    query =
      URI.encode_query(%{
        "response_type" => "code",
        "client_id" => client_id,
        "redirect_uri" => redirect_uri,
        "scope" => scope_str,
        "state" => state,
        "access_type" => "offline",
        "prompt" => "consent"
      })

    "#{auth_url}?#{query}"
  end

  @doc "Exchanges an authorization `code` for tokens and persists them."
  @spec exchange_code(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def exchange_code(integration_id, opts) when is_binary(integration_id) do
    token_url = Keyword.fetch!(opts, :token_url)
    client_id = Keyword.fetch!(opts, :client_id)
    client_secret = Keyword.get(opts, :client_secret)
    code = Keyword.fetch!(opts, :code)
    redirect_uri = Keyword.fetch!(opts, :redirect_uri)

    form =
      [
        grant_type: "authorization_code",
        client_id: client_id,
        code: code,
        redirect_uri: redirect_uri
      ]
      |> maybe_put_kw(:client_secret, client_secret)

    req_opts =
      [url: token_url, form: form, retry: false]
      |> maybe_put_kw(:plug, Keyword.get(opts, :req_plug))

    case Req.post(req_opts) do
      {:ok, %Req.Response{status: status, body: %{"access_token" => _} = body}}
      when status in 200..299 ->
        normalized = normalize_token_response(body, %{}, nil)

        with {:ok, _path} <- save_tokens(integration_id, normalized) do
          {:ok, normalized}
        end

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, "OAuth code exchange failed (HTTP #{status}): #{inspect(body)}"}

      {:error, exception} ->
        {:error, "OAuth code exchange request failed: #{Exception.message(exception)}"}
    end
  end

  @doc """
  Runs an interactive OAuth2 authorization code flow using a temporary local
  loopback TCP server (`127.0.0.1:<ephemeral>`).

  ## Options
    * `:authorize_url` (required)
    * `:token_url` (required)
    * `:client_id` (required)
    * `:client_secret` (optional)
    * `:scopes` (list of strings)
    * `:timeout_ms` (default `120_000`)
    * `:io_fn` (default `&IO.puts/1`)
    * `:open_browser` (default `true`)
    * `:on_url` — optional `(url -> any())` callback (useful in tests to simulate the browser redirect)
    * `:req_plug` — optional Plug callback for tests
  """
  @spec authorize_loopback(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def authorize_loopback(integration_id, opts) when is_binary(integration_id) do
    timeout_ms = Keyword.get(opts, :timeout_ms, 120_000)
    emit = Keyword.get(opts, :io_fn, &IO.puts/1)
    open_browser? = Keyword.get(opts, :open_browser, true)
    on_url = Keyword.get(opts, :on_url)

    case :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]) do
      {:ok, listen_sock} ->
        try do
          {:ok, port} = :inet.port(listen_sock)
          redirect_uri = "http://127.0.0.1:#{port}/callback"
          expected_state = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

          url =
            build_authorize_url(
              authorize_url: Keyword.fetch!(opts, :authorize_url),
              client_id: Keyword.fetch!(opts, :client_id),
              redirect_uri: redirect_uri,
              scopes: Keyword.get(opts, :scopes, []),
              state: expected_state
            )

          emit.("Open this URL in your browser to authorize '#{integration_id}':\n#{url}")
          if open_browser?, do: try_open_browser(url)
          if is_function(on_url, 1), do: Task.start(fn -> on_url.(url) end)

          with {:ok, code} <- await_callback(listen_sock, expected_state, timeout_ms) do
            exchange_code(integration_id,
              token_url: Keyword.fetch!(opts, :token_url),
              client_id: Keyword.fetch!(opts, :client_id),
              client_secret: Keyword.get(opts, :client_secret),
              code: code,
              redirect_uri: redirect_uri,
              req_plug: Keyword.get(opts, :req_plug)
            )
          end
        after
          :gen_tcp.close(listen_sock)
        end

      {:error, reason} ->
        {:error, "Could not bind OAuth loopback listener: #{inspect(reason)}"}
    end
  end

  # ---------------------------------------------------------------------
  # Internals
  # ---------------------------------------------------------------------

  defp await_callback(listen_sock, expected_state, timeout_ms) do
    case :gen_tcp.accept(listen_sock, timeout_ms) do
      {:ok, sock} ->
        try do
          case :gen_tcp.recv(sock, 0, 10_000) do
            {:ok, request} ->
              parse_and_reply_callback(sock, request, expected_state)

            {:error, reason} ->
              {:error, "Failed reading OAuth callback: #{inspect(reason)}"}
          end
        after
          :gen_tcp.close(sock)
        end

      {:error, :timeout} ->
        {:error, "Timed out waiting for OAuth browser callback after #{div(timeout_ms, 1000)}s"}

      {:error, reason} ->
        {:error, "OAuth callback accept failed: #{inspect(reason)}"}
    end
  end

  defp parse_and_reply_callback(sock, request, expected_state) do
    first_line = request |> String.split(~r/\r?\n/, parts: 2) |> List.first() || ""

    case String.split(first_line, " ") do
      [_method, target | _] ->
        params = URI.parse(target).query |> decode_query()

        cond do
          Map.has_key?(params, "error") ->
            send_http_html(sock, 400, "Authorization denied: #{params["error"]}")
            {:error, "OAuth authorization denied: #{params["error"]}"}

          Map.get(params, "state") != expected_state ->
            send_http_html(sock, 400, "Invalid OAuth state parameter.")
            {:error, "OAuth state mismatch (possible CSRF)"}

          nonblank?(Map.get(params, "code")) ->
            send_http_html(
              sock,
              200,
              "Yoke authorization complete! You may close this browser tab."
            )

            {:ok, params["code"]}

          true ->
            send_http_html(sock, 400, "Missing OAuth authorization code.")
            {:error, "Missing authorization code in OAuth callback"}
        end

      _ ->
        send_http_html(sock, 400, "Malformed HTTP request.")
        {:error, "Malformed OAuth callback request"}
    end
  end

  defp send_http_html(sock, status, message) do
    body = "<html><body><h3>#{message}</h3></body></html>"

    response =
      "HTTP/1.1 #{status} OK\r\n" <>
        "Content-Type: text/html; charset=utf-8\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <> body

    _ = :gen_tcp.send(sock, response)
    :ok
  end

  defp normalize_token_response(body, existing, fallback_refresh) do
    now = System.system_time(:second)
    expires_in = Map.get(body, "expires_in")
    expires_at = if is_integer(expires_in), do: now + expires_in, else: nil

    refresh =
      Map.get(body, "refresh_token") || Map.get(existing, "refresh_token") || fallback_refresh

    %{
      "access_token" => Map.get(body, "access_token"),
      "refresh_token" => refresh,
      "token_type" => Map.get(body, "token_type", "Bearer"),
      "scope" => Map.get(body, "scope") || Map.get(existing, "scope"),
      "expires_at" => expires_at
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp register_token_secrets(tokens) do
    if is_binary(tokens["access_token"]), do: Credentials.register_secret(tokens["access_token"])

    if is_binary(tokens["refresh_token"]),
      do: Credentials.register_secret(tokens["refresh_token"])

    :ok
  end

  defp try_open_browser(url) do
    cmd =
      case :os.type() do
        {:unix, :darwin} -> "open"
        {:unix, _} -> "xdg-open"
        _ -> nil
      end

    if cmd && System.find_executable(cmd) do
      Task.start(fn -> System.cmd(cmd, [url], stderr_to_stdout: true) end)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp decode_query(nil), do: %{}
  defp decode_query(q), do: URI.decode_query(q)

  defp nonblank?(val) when is_binary(val), do: String.trim(val) != ""
  defp nonblank?(_), do: false

  defp maybe_put_kw(kw, _k, nil), do: kw
  defp maybe_put_kw(kw, _k, ""), do: kw
  defp maybe_put_kw(kw, k, v), do: Keyword.put(kw, k, v)
end
