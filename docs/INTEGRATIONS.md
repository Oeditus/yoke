# Yoke Integrations

Yoke integrations connect external services — native Elixir modules (such as **Figma**, **Google Drive**, or custom `.exs` modules) and **remote Streamable HTTP / SSE MCP servers** — to your sessions on a **system-wide** (`~/.yoke/`) or **per-project** (`./.yoke/`) basis.

## Quick Start

### Guided Interactive Setup

Run the interactive setup wizard for any built-in integration, remote HTTP MCP preset, custom `.exs` module, or remote MCP URL:

```
/integration setup figma
/integration setup obsidian --project
/integration setup          # displays the catalog and lets you choose
```

The wizard prompts for installation scope (`global` vs `project`), credentials (preserving existing values on Enter and accepting `env:`, `keyring:`, or `file:` references), integration-specific options (with defaults and type coercion), optional OAuth2 browser authorization (for integrations such as `gdrive`), and an optional connectivity health check. Both `/integration` and `/integrations` are accepted.

### 1. Built-in Figma Integration

```
/integrations add figma
```

Pass `--project` to scope it to the current repository (`--global` is the default). When prompted for `access_token`, paste your Figma Personal Access Token (stored in a `0600` credentials file) or enter `env:FIGMA_ACCESS_TOKEN` / `keyring:figma.access_token`.

Verify connectivity:

```
/integrations test figma
```

Tools registered: `figma_get_file`, `figma_get_nodes`, `figma_get_images`, `figma_get_comments` (read-only), and `figma_post_comment` (write).

### 2. Built-in Google Drive Integration

Google Drive (`gdrive`) supports three authentication modes:

1. **OAuth2 (recommended for interactive use)**
   - Set `GOOGLE_DRIVE_CLIENT_ID` and `GOOGLE_DRIVE_CLIENT_SECRET` (or enter them during `/integrations add gdrive`).
   - Run `/integrations auth gdrive` — Yoke spins up a temporary loopback callback server (`127.0.0.1:<ephemeral>`), opens the Google consent URL, exchanges the code, and saves auto-refreshing tokens in `~/.yoke/tokens/gdrive.json` (`0600`).
2. **Direct Access Token**
   - Set `GOOGLE_DRIVE_ACCESS_TOKEN` or store `secret:gdrive.access_token`.
3. **Google Service Account JSON**
   - Set `GOOGLE_APPLICATION_CREDENTIALS=/path/to/service-account.json` (or `credentials.service_account_json: "file:~/.config/gcp/sa.json"`). Yoke signs RS256 JWTs locally using Erlang `:public_key` with no external dependencies.

Tools registered: `gdrive_search`, `gdrive_list_folder`, `gdrive_get_file_metadata`, `gdrive_read_file` (read-only; auto-exports Google Docs/Sheets/Slides to plain text/CSV), and `gdrive_upload_file` (write).

### 3. Remote Streamable HTTP / SSE MCP Servers

Connect any remote MCP endpoint directly from the REPL:

```
/integrations add linear https://mcp.linear.app/mcp
```

Or configure it in `~/.yoke/config.json` / `.yoke/config.json`:

```json
{
  "integrations": {
    "linear": {
      "enabled": true,
      "type": "mcp_http",
      "url": "https://mcp.linear.app/mcp",
      "headers": {
        "Authorization": "Bearer ${env:LINEAR_API_KEY}"
      }
    }
  }
}
```

Yoke handles the MCP `initialize` handshake, `mcp-session-id` tracking, both `application/json` and `text/event-stream` (SSE) responses, `annotations.readOnlyHint` classification, and automatic header secret redaction.

## Built-in Integrations Catalog

| ID | Service | Auth / Env Fallback | Tools (`R` = read-only, `W` = write) |
| --- | --- | --- | --- |
| `figma` | Figma REST API | `FIGMA_ACCESS_TOKEN` | `figma_get_file` (R), `figma_get_nodes` (R), `figma_get_images` (R), `figma_get_comments` (R), `figma_post_comment` (W) |
| `gdrive` | Google Drive API v3 | OAuth2 (`/integrations auth gdrive`), `GOOGLE_DRIVE_ACCESS_TOKEN`, or `GOOGLE_APPLICATION_CREDENTIALS` | `gdrive_search` (R), `gdrive_list_folder` (R), `gdrive_get_file_metadata` (R), `gdrive_read_file` (R), `gdrive_upload_file` (W) |
| `obsidian` | Local Obsidian Vault | `OBSIDIAN_VAULT_PATH` or `options.vault_path` (no API key) | `obsidian_search` (R), `obsidian_read_note` (R), `obsidian_backlinks` (R), `obsidian_list_tags` (R), `obsidian_daily_note` (R), `obsidian_write_note` (W), `obsidian_append_note` (W) |
| `github` | GitHub REST API v3 | `GITHUB_TOKEN` (or `GH_TOKEN`) | `github_get_issue` (R), `github_list_issues` (R), `github_get_pr` (R), `github_get_ci_logs` (R), `github_create_issue` (W), `github_add_comment` (W) |
| `gitlab` | GitLab REST API v4 | `GITLAB_TOKEN` | `gitlab_get_issue` (R), `gitlab_get_mr` (R), `gitlab_get_pipeline_logs` (R), `gitlab_add_mr_note` (W) |
| `jira` | Jira REST API v3 | `JIRA_BASE_URL`, `JIRA_EMAIL`, `JIRA_API_TOKEN` | `jira_get_issue` (R), `jira_search_jql` (R), `jira_add_comment` (W), `jira_transition_issue` (W) |
| `confluence` | Confluence REST API | `CONFLUENCE_BASE_URL`, `CONFLUENCE_EMAIL`, `CONFLUENCE_API_TOKEN` (falls back to `JIRA_*`) | `confluence_search` (R), `confluence_read_page` (R), `confluence_create_page` (W) |
| `sentry` | Sentry REST API | `SENTRY_AUTH_TOKEN`, `SENTRY_ORG` / `options.organization` | `sentry_list_issues` (R), `sentry_get_issue` (R), `sentry_get_latest_event` (R), `sentry_resolve_issue` (W) |
| `slack` | Slack Web API | `SLACK_BOT_TOKEN` | `slack_list_channels` (R), `slack_read_thread` (R), `slack_search_messages` (R), `slack_post_message` (W) |
| `db` | PostgreSQL / SQLite (Read-Only) | `DATABASE_URL` (`postgres://...` or `sqlite:///...`) | `db_list_tables` (R), `db_describe_table` (R), `db_query` (R), `db_explain_query` (R) |
| `hex` | Hex.pm / HexDocs | None required (`HEX_API_KEY` optional) | `hex_get_package` (R), `hex_search_packages` (R), `hex_get_release` (R), `hex_check_retirements` (R) |

### Remote HTTP MCP Presets

Run `/integrations add <preset>` to connect immediately without memorizing URLs:

- `linear` → `https://mcp.linear.app/mcp`
- `notion` → `https://mcp.notion.com/mcp`
- `stripe` → `https://mcp.stripe.com`
- `cloudflare` → `https://docs.mcp.cloudflare.com/mcp`

## Scoping: System-Wide vs. Per-Project

Integrations follow Yoke's two-tier configuration model:

| Layer | Config | Drop-in Modules | Credentials Store (`0600`) |
| --- | --- | --- | --- |
| **System-wide** | `~/.yoke/config.json` | `~/.yoke/integrations/*.exs` | `~/.yoke/credentials.json` or OS Keyring |
| **Per-project** | `./.yoke/config.json` | `./.yoke/integrations/*.exs` | `./.yoke/credentials.local.json` (gitignore this!) |

Project entries deep-merge over global entries (`credentials`, `options`, and `headers` merge key-by-key). You can:

- Enable an integration only for one repository (`--project`).
- Override an option per project (e.g. a project-specific `default_file_key` for Figma or `default_folder_id` for Google Drive).
- Mute a global integration for a specific project:

  ```
  /integrations disable figma --project
  ```

## Writing a Custom Integration Module

Drop an `.exs` file implementing `Yoke.Integration.Behaviour` into `~/.yoke/integrations/` (system-wide) or `./.yoke/integrations/` (per-project), or add it with `/integrations add <id> path/to/module.exs`:

```elixir
defmodule MyCustomIntegration do
  @behaviour Yoke.Integration.Behaviour

  @impl true
  def id, do: "my_service"

  @impl true
  def description, do: "Connects to My Service REST API"

  @impl true
  def config_schema do
    %{
      credentials: [
        %{key: "api_key", env: "MY_SERVICE_API_KEY", secret: true, required: true}
      ],
      options: [
        %{key: "base_url", default: "https://api.example.com"}
      ]
    }
  end

  @impl true
  def init(%{credentials: %{"api_key" => key}, options: %{"base_url" => url}}) do
    req = Req.new(base_url: url, headers: [{"authorization", "Bearer #{key}"}])
    {:ok, %{req: req}}
  end

  @impl true
  def health_check(%{req: req}) do
    case Req.get(req, url: "/health") do
      {:ok, %{status: 200}} -> {:ok, "Connected to My Service"}
      {:ok, %{status: s}} -> {:error, "HTTP #{s}"}
      {:error, e} -> {:error, Exception.message(e)}
    end
  end

  @impl true
  def tools(%{req: req}) do
    [
      %{
        name: "my_service_lookup",
        description: "Look up an item by ID",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{id: %{type: "string"}},
          required: ["id"]
        },
        execute: fn %{"id" => item_id} ->
          case Req.get(req, url: "/items/#{item_id}") do
            {:ok, %{status: 200, body: body}} -> {:ok, Yoke.Json.encode!(body, pretty: true)}
            {:ok, %{status: s, body: b}} -> {:error, "HTTP #{s}: #{inspect(b)}"}
            {:error, e} -> {:error, Exception.message(e)}
          end
        end
      }
    ]
  end
end
```

Hot-reload after editing without dropping session state:

```
/integrations reload my_service
```

## Credential References, OS Keyring & Secret Redaction

Never commit plaintext secrets to `.yoke/config.json`. Reference them instead:

- `"secret:<integration>.<key>"` — reads from `.yoke/credentials.local.json`, then `~/.yoke/credentials.json` (`0600`)
- `"keyring:<integration>.<key>"` — reads from the OS keyring (`secret-tool` on Linux, `security` Keychain on macOS)
- `"env:<VAR_NAME>"` — reads from OS environment
- `"file:<path>"` — reads and trims a local file (supports `~`)
- `"Bearer ${env:TOKEN}"` / `"${secret:ns.key}"` / `"${keyring:ns.key}"` — inline interpolation

Any resolved secret marked `secret: true` (as well as sensitive HTTP headers and OAuth tokens) is automatically registered with the runtime redactor so tool outputs and error strings mask accidental leaks with `[REDACTED]`.

## CI Mode Policy

Integration tools are **disabled by default** in `:ci` mode. To opt in for a repository, set `"allow_integrations": true` in `.yoke/policy.json`. Write-capable integration tools (`read_only: false`) also remain blocked in `:ci` unless `"allow_writes": true` is explicitly set.

## REPL Commands

Both `/integration` and `/integrations` are supported:

- `/integrations` (or `/integrations list`) — list configured & discovered integrations
- `/integration setup [id|path|url] [--global|--project]` — interactive guided setup wizard (scope, credentials, options, OAuth2, health check)
- `/integrations add <id> [source|url] [--global|--project]` — add & activate a module, built-in, or remote HTTP MCP integration
- `/integrations auth <id>` — run interactive OAuth2 browser authorization (e.g. `gdrive`)
- `/integrations test <id>` — run `health_check/1` (or `ping` for remote HTTP MCP)
- `/integrations reload [id]` — hot-reload integration modules, HTTP MCP clients, and credentials
- `/integrations enable <id> [--global|--project]` — enable an integration
- `/integrations disable <id> [--global|--project]` — disable an integration (e.g. mute a global integration for this project)
- `/integrations remove <id> [--global|--project] [--delete-credentials]` — remove an integration
