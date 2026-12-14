defmodule Yoke.Notify do
  @moduledoc """
  Cross-platform user attention alerts: terminal alarm bell (`\\a`) and
  OS-independent desktop notifications.

  Notifies the user when Yoke expects input (interactive questions, tool
  confirmations, plan approval) and when a long-running turn or command
  finishes.

  Supported desktop notification backends:
    * macOS (`:darwin`) -- `terminal-notifier`, falling back to built-in `osascript`
    * Linux / BSD (`:unix`) -- `notify-send`, `kdialog`, `zenity`, or WSL `powershell.exe`
    * Windows (`:win32`) -- `powershell.exe`, `powershell`, or `pwsh`

  Controlled via `.yoke/config.json` / `~/.yoke/config.json`:
    * `"enable_bell"` (default `true`)
    * `"enable_notifications"` (default `true`)

  Automatically suppressed in headless/CI environments (`CI=true`,
  `Yoke.Interaction.Policy`), or when `Application.get_env(:yoke, :notifications_enabled)`
  is `false` (such as in tests).
  """

  alias Yoke.Config

  @max_body_chars 160

  @doc """
  Alerts the user that Yoke is waiting for input (e.g. a question, confirmation,
  or plan decision).
  """
  @spec notify_input_needed(String.t() | nil, keyword()) :: :ok
  def notify_input_needed(detail \\ nil, opts \\ []) do
    body = sanitize_summary(detail, "Waiting for your input.")
    alert("Yoke — Input Needed", body, opts)
  end

  @doc """
  Alerts the user that a run or agent turn has finished.

  `status` is typically `:ok` or `:error`.
  """
  @spec notify_run_done(atom(), String.t() | nil, keyword()) :: :ok
  def notify_run_done(status \\ :ok, detail \\ nil, opts \\ []) do
    {title, fallback} =
      case status do
        :ok -> {"Yoke — Run Complete", "The run has finished."}
        :error -> {"Yoke — Run Failed", "The run failed."}
        _ -> {"Yoke — Run Finished", "The run has finished."}
      end

    body = sanitize_summary(detail, fallback)
    alert(title, body, opts)
  end

  @doc """
  Triggers the terminal bell and an OS-independent desktop notification unless
  suppressed or disabled by configuration.
  """
  @spec alert(String.t(), String.t(), keyword()) :: :ok
  def alert(title, body, opts \\ []) when is_binary(title) and is_binary(body) do
    if suppressed?(opts) do
      :ok
    else
      if bell_enabled?(opts) do
        ring_bell(opts)
      end

      if notifications_enabled?(opts) do
        dispatch_notification(title, body, opts)
      end

      :ok
    end
  end

  @doc """
  Rings the terminal alarm bell (`\\a`).
  """
  @spec ring_bell(keyword()) :: :ok
  def ring_bell(opts \\ []) do
    writer = Keyword.get(opts, :bell_writer, &default_bell_writer/1)
    writer.("\a")
    :ok
  rescue
    _ -> :ok
  end

  @doc """
  Sends an OS-independent desktop notification synchronously.

  Returns `:ok` if a notifier command succeeded, or `{:error, reason}` if no
  supported notifier is available or the notifier exited with a non-zero status.
  """
  @spec send_system_notification(String.t(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def send_system_notification(title, body, opts \\ [])
      when is_binary(title) and is_binary(body) do
    os_type = Keyword.get(opts, :os_type, :os.type())
    finder = Keyword.get(opts, :find_executable, &System.find_executable/1)
    runner = Keyword.get(opts, :cmd_runner, &System.cmd/3)

    case build_notification_command(os_type, title, body, finder) do
      {:ok, exec, args} ->
        case runner.(exec, args, stderr_to_stdout: true) do
          {_out, 0} -> :ok
          {out, code} -> {:error, {:exit_status, code, out}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc """
  Resolves the OS-appropriate notification executable and argument list without
  executing it. Exposed for deterministic cross-platform testing.
  """
  @spec build_notification_command(
          {atom(), atom()},
          String.t(),
          String.t(),
          (String.t() -> String.t() | nil)
        ) :: {:ok, String.t(), [String.t()]} | {:error, :no_notifier}
  def build_notification_command(
        os_type,
        title,
        body,
        find_executable \\ &System.find_executable/1
      )

  def build_notification_command({:unix, :darwin}, title, body, find_executable) do
    cond do
      exec = find_executable.("terminal-notifier") ->
        {:ok, exec, ["-title", title, "-message", body]}

      exec = find_executable.("osascript") ->
        script =
          ~s(display notification "#{escape_applescript(body)}" with title "#{escape_applescript(title)}")

        {:ok, exec, ["-e", script]}

      true ->
        {:error, :no_notifier}
    end
  end

  def build_notification_command({:win32, _}, title, body, find_executable) do
    case find_powershell(find_executable) do
      nil -> {:error, :no_notifier}
      exec -> {:ok, exec, powershell_args(title, body)}
    end
  end

  def build_notification_command({:unix, _}, title, body, find_executable) do
    cond do
      exec = find_executable.("notify-send") ->
        {:ok, exec, ["--app-name=Yoke", title, body]}

      exec = find_executable.("kdialog") ->
        {:ok, exec, ["--title", title, "--passivepopup", body, "5"]}

      exec = find_executable.("zenity") ->
        {:ok, exec, ["--notification", "--text", "#{title}: #{body}"]}

      # WSL fallback: Linux userspace with Windows powershell.exe on PATH
      exec = find_executable.("powershell.exe") ->
        {:ok, exec, powershell_args(title, body)}

      true ->
        {:error, :no_notifier}
    end
  end

  def build_notification_command(_other, _title, _body, _find_executable) do
    {:error, :no_notifier}
  end

  @doc "Escapes a string for embedding inside an AppleScript double-quoted literal."
  @spec escape_applescript(String.t()) :: String.t()
  def escape_applescript(text) when is_binary(text) do
    text
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
    |> String.replace(~r/[\r\n]+/, " ")
  end

  @doc "Escapes a string for embedding inside a PowerShell single-quoted literal."
  @spec escape_powershell(String.t()) :: String.t()
  def escape_powershell(text) when is_binary(text) do
    text
    |> String.replace("'", "''")
    |> String.replace(~r/[\r\n]+/, " ")
  end

  # --- Private Helpers ---

  defp dispatch_notification(title, body, opts) do
    if Keyword.get(opts, :sync, false) do
      _ = send_system_notification(title, body, opts)
      :ok
    else
      Task.start(fn ->
        _ = send_system_notification(title, body, opts)
      end)

      :ok
    end
  end

  defp default_bell_writer(data) do
    IO.write(:stdio, data)
  end

  defp suppressed?(opts) do
    cond do
      Keyword.get(opts, :force, false) ->
        false

      Application.get_env(:yoke, :notifications_enabled, true) == false ->
        true

      System.get_env("CI") in ["true", "1"] ->
        true

      Yoke.Interaction.impl() == Yoke.Interaction.Policy ->
        true

      true ->
        false
    end
  end

  defp bell_enabled?(opts) do
    case Keyword.fetch(opts, :bell) do
      {:ok, val} -> val == true
      :error -> config_flag("enable_bell", true)
    end
  end

  defp notifications_enabled?(opts) do
    case Keyword.fetch(opts, :desktop) do
      {:ok, val} -> val == true
      :error -> config_flag("enable_notifications", true)
    end
  end

  defp config_flag(key, default) do
    Config.load_config() |> Map.get(key, default) == true
  rescue
    _ -> default
  end

  defp find_powershell(find_executable) do
    find_executable.("powershell.exe") ||
      find_executable.("powershell") ||
      find_executable.("pwsh")
  end

  defp powershell_args(title, body) do
    escaped_title = escape_powershell(title)
    escaped_body = escape_powershell(body)

    script =
      "[void][System.Reflection.Assembly]::LoadWithPartialName('System.Windows.Forms');" <>
        "$n = New-Object System.Windows.Forms.NotifyIcon;" <>
        "$n.Icon = [System.Drawing.SystemIcons]::Information;" <>
        "$n.BalloonTipTitle = '#{escaped_title}';" <>
        "$n.BalloonTipText = '#{escaped_body}';" <>
        "$n.Visible = $true;" <>
        "$n.ShowBalloonTip(5000);" <>
        "Start-Sleep -Milliseconds 100;" <>
        "$n.Dispose()"

    ["-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", script]
  end

  defp sanitize_summary(nil, fallback), do: fallback

  defp sanitize_summary(text, fallback) when is_binary(text) do
    cleaned =
      text
      |> String.replace(~r/\e\[[0-9;]*[a-zA-Z]/, "")
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    cond do
      cleaned == "" ->
        fallback

      String.length(cleaned) > @max_body_chars ->
        String.slice(cleaned, 0, @max_body_chars - 1) <> "…"

      true ->
        cleaned
    end
  end

  defp sanitize_summary(_, fallback), do: fallback
end
