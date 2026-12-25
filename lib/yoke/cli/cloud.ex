defmodule Yoke.CLI.Cloud do
  @moduledoc """
  CLI entrypoint for `yoke cloud` subcommands:

    * `yoke cloud` / `yoke cloud tui` — launch the interactive Yoke Cloud TUI
    * `yoke cloud login` — authenticate via RFC 8628 browser Device Login
    * `yoke cloud logout` — revoke and clear stored credentials
    * `yoke cloud status` — print current authenticated org, role, and plan
    * `yoke cloud audit` — list, trigger, inspect, plan phases, and execute Cloud Project Audits
  """

  alias Yoke.Audit
  alias Yoke.CLI.{CloudTUI, Formatter}
  alias Yoke.Cloud.{Credentials, DashboardClient, DeviceAuth}

  @switches [
    url: :string,
    repo: :string,
    focus: :string,
    branch: :string,
    instruction: :string,
    file: :string,
    kind: :string,
    no_browser: :boolean,
    help: :boolean
  ]

  @aliases [
    u: :url,
    r: :repo,
    f: :focus,
    i: :instruction,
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
  defp dispatch(["audit" | rest], opts), do: run_audit(rest, opts)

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

  defp run_audit(rest, opts) do
    base_url = Credentials.resolve_base_url(url: opts[:url])

    case DashboardClient.new(url: base_url) do
      {:ok, client} ->
        dispatch_audit(rest, client, opts)

      {:error, :not_authenticated} ->
        IO.puts(
          Formatter.format_error(
            "Not logged in to #{base_url}. Run `yoke cloud login` to authenticate."
          )
        )

        1
    end
  end

  defp dispatch_audit([], client, opts), do: audit_list(client, opts)
  defp dispatch_audit(["list"], client, opts), do: audit_list(client, opts)
  defp dispatch_audit(["run"], client, opts), do: audit_run(client, opts)
  defp dispatch_audit(["show", id], client, _opts), do: audit_show(client, id)
  defp dispatch_audit(["plan", id], client, opts), do: audit_plan(client, id, opts)

  defp dispatch_audit(["execute", audit_id, phase_id], client, opts),
    do: audit_execute(client, audit_id, phase_id, opts)

  defp dispatch_audit(other, _client, _opts) do
    IO.puts(
      Formatter.format_error("Unknown `yoke cloud audit` arguments: #{Enum.join(other, " ")}")
    )

    IO.puts(
      "Usage: yoke cloud audit [list | run | show <id> | plan <id> | execute <id> <phase_id>]"
    )

    2
  end

  defp audit_list(client, opts) do
    params = if opts[:repo], do: %{"repo" => opts[:repo]}, else: %{}

    case DashboardClient.project_audits(client, params) do
      {:ok, %{"audits" => []}} ->
        IO.puts(
          "No cloud project audits found. Run `yoke cloud audit run --repo owner/name` to start one."
        )

        0

      {:ok, %{"audits" => audits}} ->
        IO.puts("Cloud Project Audits (#{length(audits)}):")

        Enum.each(audits, fn a ->
          IO.puts(
            "  #{a["id"]}  [#{a["status"]}]  #{a["repository"]}  " <>
              "(#{a["findings_count"]} findings, #{a["completed_phases_count"]}/#{a["phases_count"]} phases)"
          )
        end)

        0

      {:error, reason} ->
        IO.puts(Formatter.format_error("Could not list audits: #{inspect(reason)}"))
        1
    end
  end

  defp audit_run(client, opts) do
    repo = opts[:repo] || detect_local_repo()

    if is_nil(repo) or repo == "" do
      IO.puts(Formatter.format_error("Repository is required. Pass `--repo owner/name`."))
      2
    else
      payload =
        case opts[:file] do
          path when is_binary(path) and path != "" ->
            case File.read(path) do
              {:ok, doc} ->
                facts = Audit.collect(File.cwd!())

                {:ok,
                 %{
                   "mode" => "document",
                   "repository" => repo,
                   "branch" => opts[:branch],
                   "focus" => opts[:focus] || "all",
                   "instruction" => opts[:instruction],
                   "document_markdown" => doc,
                   "facts" => facts,
                   "trigger_source" => "cli"
                 }}

              {:error, reason} ->
                {:error, "Could not read #{path}: #{inspect(reason)}"}
            end

          _ ->
            {:ok,
             %{
               "mode" => "dispatch",
               "repository" => repo,
               "branch" => opts[:branch],
               "focus" => opts[:focus] || "all",
               "instruction" => opts[:instruction],
               "trigger_source" => "cli"
             }}
        end

      with {:ok, params} <- payload,
           {:ok, %{"audit" => audit}} <- DashboardClient.create_project_audit(client, params) do
        IO.puts(
          Formatter.format_success(
            "Audit #{audit["id"]} (#{audit["status"]}) for #{audit["repository"]} — " <>
              "#{audit["findings_count"]} finding(s)."
          )
        )

        0
      else
        {:error, reason} ->
          IO.puts(Formatter.format_error("Could not start audit: #{inspect(reason)}"))
          1
      end
    end
  end

  defp audit_show(client, id) do
    case DashboardClient.project_audit(client, id) do
      {:ok, %{"audit" => a}} ->
        IO.puts("#{a["title"]} (#{a["id"]})")
        IO.puts("  Repo: #{a["repository"]}  Focus: #{a["focus"]}  Status: #{a["status"]}")
        IO.puts("\nFindings (#{length(a["findings"] || [])}):")

        Enum.each(a["findings"] || [], fn f ->
          loc =
            if f["file"],
              do: " (#{f["file"]}#{if f["line"], do: ":#{f["line"]}", else: ""})",
              else: ""

          IO.puts("  #{f["position"]}. [#{f["severity"]}] [#{f["status"]}] #{f["title"]}#{loc}")
        end)

        IO.puts("\nPhases (#{length(a["phases"] || [])}):")

        Enum.each(a["phases"] || [], fn p ->
          IO.puts(
            "  Phase #{p["position"]} (#{p["id"]}) [#{p["status"]}]: #{p["title"]} — #{p["findings_count"]} findings"
          )

          if p["instruction"], do: IO.puts("    Instruction: #{p["instruction"]}")
        end)

        0

      {:error, reason} ->
        IO.puts(Formatter.format_error("Could not fetch audit: #{inspect(reason)}"))
        1
    end
  end

  defp audit_plan(client, id, opts) do
    case DashboardClient.plan_audit_phases(client, id, %{"instruction" => opts[:instruction]}) do
      {:ok, %{"audit" => a}} ->
        IO.puts(
          Formatter.format_success(
            "Planned #{length(a["phases"] || [])} phase(s) for audit #{a["id"]}:"
          )
        )

        Enum.each(a["phases"] || [], fn p ->
          IO.puts(
            "  Phase #{p["position"]} (#{p["id"]}): #{p["title"]} (#{p["findings_count"]} findings)"
          )
        end)

        0

      {:error, reason} ->
        IO.puts(Formatter.format_error("Could not plan phases: #{inspect(reason)}"))
        1
    end
  end

  defp audit_execute(client, audit_id, phase_id, opts) do
    params = %{
      "kind" => opts[:kind] || "workflow_dispatch",
      "instruction" => opts[:instruction]
    }

    case DashboardClient.execute_audit_phase(client, audit_id, phase_id, params) do
      {:ok, %{"phase" => p, "remediation" => rem}} ->
        IO.puts(
          Formatter.format_success(
            "Executed #{p["title"]} via #{rem["kind"]} (#{rem["status"]})" <>
              if(rem["external_url"], do: " — #{rem["external_url"]}", else: "")
          )
        )

        0

      {:error, reason} ->
        IO.puts(Formatter.format_error("Could not execute phase: #{inspect(reason)}"))
        1
    end
  end

  defp detect_local_repo do
    {repo, _branch} = CloudTUI.GitContext.detect(File.cwd!())
    repo
  rescue
    _ -> nil
  end

  defp print_help do
    IO.puts("""
    Usage: yoke cloud [command] [options]

    Commands:
      tui       Launch the interactive Yoke Cloud TUI (default)
      login     Authenticate via browser Device Login
      logout    Revoke and clear saved credentials
      status    Show current authenticated user, org, and plan
      audit     Manage Cloud Project Audits (list | run | show <id> | plan <id> | execute <id> <phase_id>)

    Options:
      -u, --url URL           Yoke Cloud base URL (default: YOKE_CLOUD_ENDPOINT or https://oeditus.com)
      -r, --repo REPO         Target repository (owner/repo)
      -f, --focus FOCUS       Audit focus: all, code, or ux
      -i, --instruction TEXT  User instruction for audit or phase planning/execution
          --file PATH         Upload a local Audit Markdown document with workspace facts
          --kind KIND         Phase execution kind: workflow_dispatch (default) or issue
          --no-browser        Do not auto-open browser during `yoke cloud login`
      -h, --help              Show this help
    """)
  end
end
