defmodule Yoke.Cloud.DeviceAuth do
  @moduledoc """
  RFC 8628 Device Authorization client for `yoke cloud login` / `yoke cloud logout`.

  Requests a short-lived device code from Yoke Cloud, displays the verification
  URL and user code (optionally opening the browser), polls until the user
  approves or denies in the browser, and stores the resulting `yk_cli_...`
  bearer token via `Yoke.Cloud.Credentials`.
  """

  alias Yoke.Cloud.Credentials

  @code_path "/v1/auth/device/code"
  @token_path "/v1/auth/device/token"
  @logout_path "/v1/auth/device/logout"
  @default_timeout_ms 15_000

  @doc """
  Starts a device authorization flow and returns the server payload:
  `device_code`, `user_code`, `verification_uri`, `verification_uri_complete`,
  `expires_in`, and `interval`.
  """
  @spec request_code(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def request_code(base_url, opts \\ []) when is_binary(base_url) do
    url = Credentials.normalize_url(base_url) <> @code_path
    client_name = Keyword.get(opts, :client_name, default_client_name())

    case http_request(:post, url, %{"client_name" => client_name}, [], opts) do
      {:ok, %{status: 200, body: %{"device_code" => _, "user_code" => _} = body}} ->
        {:ok, body}

      {:ok, %{status: status, body: body}} ->
        {:error, extract_error(body, "Device auth failed with HTTP #{status}")}

      {:error, reason} ->
        {:error, "Could not reach #{base_url}: #{format_transport_error(reason)}"}
    end
  end

  @doc """
  Polls `POST /v1/auth/device/token` until approved, denied, or expired.
  """
  @spec poll_for_token(String.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def poll_for_token(base_url, code_payload, opts \\ [])
      when is_binary(base_url) and is_map(code_payload) do
    url = Credentials.normalize_url(base_url) <> @token_path
    device_code = code_payload["device_code"]
    interval_sec = max(code_payload["interval"] || 5, 1)
    expires_in = code_payload["expires_in"] || 900
    deadline_ms = System.monotonic_time(:millisecond) + expires_in * 1000
    sleep_fn = Keyword.get(opts, :sleep, &Process.sleep/1)

    do_poll(url, device_code, interval_sec, deadline_ms, sleep_fn, opts)
  end

  @doc """
  Runs the interactive device login flow, saving the resulting token in
  `Yoke.Cloud.Credentials`.
  """
  @spec login(keyword()) :: {:ok, map()} | {:error, String.t()}
  def login(opts \\ []) do
    base_url = Credentials.resolve_base_url(opts)
    on_prompt = Keyword.get(opts, :on_prompt, &default_prompt/1)
    open_browser? = Keyword.get(opts, :open_browser, true)

    with {:ok, code_payload} <- request_code(base_url, opts) do
      if open_browser? do
        _ =
          open_browser(
            code_payload["verification_uri_complete"] || code_payload["verification_uri"]
          )
      end

      on_prompt.(code_payload)

      with {:ok, token_payload} <- poll_for_token(base_url, code_payload, opts),
           :ok <- Credentials.put(base_url, token_payload, opts) do
        {:ok, Map.put(token_payload, "endpoint", base_url)}
      else
        {:error, reason} when is_binary(reason) -> {:error, reason}
        {:error, reason} -> {:error, "Failed to save credentials: #{inspect(reason)}"}
      end
    end
  end

  @doc """
  Revokes the stored client token on the server (best-effort) and deletes it locally.
  """
  @spec logout(keyword()) :: :ok
  def logout(opts \\ []) do
    base_url = Credentials.resolve_base_url(opts)

    case Credentials.get(base_url, opts) do
      {:ok, %{"access_token" => token}} ->
        url = Credentials.normalize_url(base_url) <> @logout_path
        headers = [{"authorization", "Bearer #{token}"}]
        _ = http_request(:post, url, %{}, headers, opts)
        _ = Credentials.delete(base_url, opts)
        :ok

      :error ->
        :ok
    end
  end

  @doc "Best-effort opens `url` in the user's default browser."
  @spec open_browser(String.t() | nil) :: :ok | :error
  def open_browser(nil), do: :error

  def open_browser(url) when is_binary(url) do
    cmd =
      case :os.type() do
        {:unix, :darwin} -> {"open", [url]}
        {:unix, _} -> {"xdg-open", [url]}
        {:win32, _} -> {"cmd", ["/c", "start", "", url]}
      end

    {bin, args} = cmd

    if System.find_executable(bin) do
      Task.start(fn -> System.cmd(bin, args, stderr_to_stdout: true) end)
      :ok
    else
      :error
    end
  rescue
    _ -> :error
  end

  defp do_poll(url, device_code, interval_sec, deadline_ms, sleep_fn, opts) do
    if System.monotonic_time(:millisecond) >= deadline_ms do
      {:error, "Device authorization timed out. Please run `yoke cloud login` again."}
    else
      sleep_fn.(interval_sec * 1000)

      case http_request(:post, url, %{"device_code" => device_code}, [], opts) do
        {:ok, %{status: 200, body: %{"access_token" => _} = body}} ->
          {:ok, body}

        {:ok, %{status: 400, body: %{"error" => "authorization_pending"}}} ->
          do_poll(url, device_code, interval_sec, deadline_ms, sleep_fn, opts)

        {:ok, %{status: 400, body: %{"error" => "slow_down"} = body}} ->
          next_interval = max(body["interval"] || interval_sec + 5, interval_sec + 2)
          do_poll(url, device_code, next_interval, deadline_ms, sleep_fn, opts)

        {:ok, %{status: 400, body: %{"error" => "access_denied"}}} ->
          {:error, "Authorization was denied in the browser."}

        {:ok, %{status: 400, body: %{"error" => "expired_token"}}} ->
          {:error, "Device code expired. Please run `yoke cloud login` again."}

        {:ok, %{status: status, body: body}} ->
          {:error, extract_error(body, "Token exchange failed with HTTP #{status}")}

        {:error, reason} ->
          {:error, "Network error while polling authorization: #{format_transport_error(reason)}"}
      end
    end
  end

  defp default_prompt(payload) do
    uri = payload["verification_uri_complete"] || payload["verification_uri"]
    code = payload["user_code"]

    IO.puts("""

    To authorize Yoke CLI/TUI, open:
      #{uri}

    Confirm code: #{code}
    Waiting for browser approval...
    """)
  end

  defp default_client_name do
    host =
      case :inet.gethostname() do
        {:ok, name} -> List.to_string(name)
        _ -> "local"
      end

    "yoke-cli (#{host})"
  end

  defp http_request(method, url, json_body, headers, opts) do
    case Keyword.get(opts, :http) do
      fun when is_function(fun, 4) ->
        fun.(method, url, json_body, headers)

      _ ->
        timeout = Keyword.get(opts, :timeout, @default_timeout_ms)

        Req.request(
          method: method,
          url: url,
          json: json_body,
          headers: [{"accept", "application/json"} | headers],
          receive_timeout: timeout,
          retry: false
        )
    end
  end

  defp extract_error(%{"error" => msg}, _fallback) when is_binary(msg), do: msg
  defp extract_error(_, fallback), do: fallback

  defp format_transport_error(%{__exception__: true} = err), do: Exception.message(err)
  defp format_transport_error(other), do: inspect(other)
end
