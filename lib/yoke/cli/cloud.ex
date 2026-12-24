defmodule Yoke.CLI.Cloud do
  @moduledoc """
  CLI entrypoint for `yoke cloud` subcommands:

    * `yoke cloud` / `yoke cloud tui` — launch the interactive Yoke Cloud TUI
    * `yoke cloud login` — authenticate via RFC 8628 browser Device Login
    * `yoke cloud logout` — revoke and clear stored credentials
    * `yoke cloud status` — print current authenticated org, role, and plan
  """

  alias Yoke.CLI.{CloudTUI, Formatter}
  alias Yoke.Cloud.{Credentials, DashboardClient, DeviceAuth}

  @switches [
    url: :string,
    repo: :string,
    no_browser: :boolean,
    help: :boolean
  ]

  @aliases [
    u: :url,
    r: :repo,
    h: :help
  ]

  @doc "Main subcommand dispatcher invoked by `Yoke.CLI.Main`."
  @spec cloud([String.t()]) :: non_neg_integer()
  def cloud(args) do
    {opts, rest, _invalid} = OptionParser.parse(args, switches: @switches, aliases: @aliases)

    if opts[:help] do
      print_help()
      0
    else
      dispatch(rest, opts)
    end
  end

  defp dispatch([], opts), do: run_tui(opts)
  defp dispatch(["tui" | _], opts), do: run_tui(opts)
  defp dispatch(["login" | _], opts), do: run_login(opts)
  defp dispatch(["logout" | _], opts), do: run_logout(opts)
  defp dispatch(["status" | _], opts), do: run_status(opts)

  defp dispatch(["help" | _], _opts),
    do:
      (
        print_help()
        0
      )

  defp dispatch([unknown | _], _opts) do
    IO.puts(Formatter.format_error("Unknown cloud subcommand: #{unknown}"))
    print_help()
    2
  end

  defp run_login(opts) do
    login_opts =
      [
        url: opts[:url],
        open_browser: not Keyword.get(opts, :no_browser, false)
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    case DeviceAuth.login(login_opts) do
      {:ok, payload} ->
        email = get_in(payload, ["user", "email"]) || "unknown"
        org_name = get_in(payload, ["org", "name"]) || "unknown"
        role = payload["role"] || "member"
        endpoint = payload["endpoint"]

        IO.puts(
          Formatter.format_success(
            "Logged in as #{email} (#{org_name}, role: #{role}) on #{endpoint}."
          )
        )

        0

      {:error, reason} ->
        IO.puts(Formatter.format_error("Login failed: #{reason}"))
        1
    end
  end

  defp run_logout(opts) do
    base_url = Credentials.resolve_base_url(url: opts[:url])
    :ok = DeviceAuth.logout(url: base_url)
    IO.puts(Formatter.format_success("Logged out from #{base_url}."))
    0
  end

  defp run_status(opts) do
    base_url = Credentials.resolve_base_url(url: opts[:url])

    with {:ok, client} <- DashboardClient.new(url: base_url),
         {:ok, me} <- DashboardClient.me(client) do
      org = me["org"] || %{}
      ent = me["entitlements"] || %{}
      usage = me["usage"] || %{}

      IO.puts("""
      Yoke Cloud Status
        Endpoint: #{base_url}
        User:     #{get_in(me, ["user", "email"])}
        Org:      #{org["name"]} (#{org["slug"]})
        Role:     #{me["role"]}
        Plan:     #{org["plan"]}#{if ent["unlimited_access"], do: " (Unlimited Access)", else: ""}
        Usage:    #{usage["repos"]} repos · #{usage["runs_this_month"]} runs/mo · #{usage["members"]} member(s)
        Policy:   #{if org["policy_frozen"], do: "frozen", else: "editable"}
      """)

      0
    else
      {:error, :not_authenticated} ->
        IO.puts(
          Formatter.format_error(
            "Not logged in to #{base_url}. Run `yoke cloud login` to authenticate."
          )
        )

        1

      {:error, :unauthorized} ->
        IO.puts(
          Formatter.format_error(
            "Stored token for #{base_url} is invalid or expired. Run `yoke cloud login`."
          )
        )

        1

      {:error, reason} ->
        IO.puts(Formatter.format_error("Could not fetch status: #{reason}"))
        1
    end
  end

  defp run_tui(opts) do
    base_url = Credentials.resolve_base_url(url: opts[:url])

    case DashboardClient.new(url: base_url) do
      {:ok, client} ->
        CloudTUI.run(client: client, repo: opts[:repo], cwd: File.cwd!())
        0

      {:error, :not_authenticated} ->
        IO.puts(
          Formatter.format_info("Not logged in to #{base_url}. Starting browser device login...")
        )

        case run_login(opts) do
          0 ->
            case DashboardClient.new(url: base_url) do
              {:ok, client} ->
                CloudTUI.run(client: client, repo: opts[:repo], cwd: File.cwd!())
                0

              {:error, _} ->
                1
            end

          code ->
            code
        end
    end
  end

  defp print_help do
    IO.puts("""
    Usage: yoke cloud [command] [options]

    Commands:
      tui       Launch the interactive Yoke Cloud TUI (default)
      login     Authenticate via browser Device Login
      logout    Revoke and clear saved credentials
      status    Show current authenticated user, org, and plan

    Options:
      -u, --url URL       Yoke Cloud base URL (default: YOKE_CLOUD_ENDPOINT or https://oeditus.com)
      -r, --repo REPO     Pre-filter Patterns and Runs by repository (owner/repo)
          --no-browser    Do not auto-open browser during `yoke cloud login`
      -h, --help          Show this help
    """)
  end
end
