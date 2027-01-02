# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.44.0] - 2027-01-02

### Added

- **Fork PR guard in `action.yml`**: Added `skip-on-fork` input (default `'true'`) and `skipped` output (default `'false'`) to skip model-requiring commands (`review`, `describe`, `run`) cleanly with a notice and step summary when triggered by a fork `pull_request` without API credentials, while leaving static commands (`lint`, `audit`, `rag`) and `dry-run: 'true'` unaffected.
- **External PR lint and safe manual review in `.github/workflows/yoke-review.yml`**: Guarded the automatic `review` job to same-repo PRs, added a `fork-lint` job running `yoke lint` without credentials on external PRs, and added a maintainer-triggered `workflow_dispatch` `manual-review` job (`pr` and optional `head-sha` inputs) that keeps the working tree on trusted `main` and fetches PR commits as git objects only.
- **Fork PR documentation and tests**: Documented fork PR handling and safe manual review dispatch in `docs/CI.md` and added unit tests for the action fork guard in `test/action_cache_test.exs`.

## [0.43.0] - 2026-12-31

### Changed

- **Aligned with latest `ragex`, `metastatic`, and `dllb_ex`**: Bumped `:ragex` (`~> 0.52`, `0.52.0`), `:dllb` (`~> 0.11`, `0.11.0`), and transitive `:metastatic` (`0.49.0`) in `mix.exs` and `mix.lock`.
- **Updated `dllb-server` references to `v1.3.0`**: Updated `action.yml`, `scripts/install-dllb.sh`, `README.md`, and `docs/CI.md` to reference `dllb` `v1.3.0` and documented `./scripts/install-dllb.sh` for checksum-verified installation.

## [0.42.1] - 2026-12-31

### Changed

- **Higher default token budget**: Raised the default `token_budget` / `max_tokens` ceiling from `20,000,000` to `100,000,000` in `Yoke.Config`, `Yoke.Interaction.Policy`, and `docs/CI.md`.
- **Dependency updates**: Updated `mdex_pure` to `0.1.5` and `metastatic` to `0.48.2` in `mix.lock`.

## [0.42.0] - 2026-12-30

### Added

- **Comprehensive built-in default practices for all 17 supported languages**: Expanded `Yoke.Practices` (`@default_practices`) with authoritative, idiomatic best practices covering Elixir, Cure, Python, Rust, TypeScript, JavaScript, Go, Dart/Flutter, C, C++, Java, Kotlin, Ruby, PHP, C#, Swift, and Zig (replacing shallow stubs and adding the 8 previously missing languages).
- **Always-on language practice injection**: Added `Yoke.Practices.effective_practices/3` and updated `Yoke.Practices.build_preamble/2` so built-in defaults are always merged with any global/local `.lmml` practices and injected into prompts even before running `/practices` onboarding.
- **Final-response practice validation (`Yoke.Practices.Validator`)**: Added deterministic post-turn validation of fenced code blocks against the project's active language practices in `Yoke.Brain.Session` (`maybe_validate_practices/2`), triggering a single bounded repair nudge on detected violations. Configurable via `"practices_validation_enabled"` in `.yoke/config.json` / `~/.yoke/config.json` (default: `true`).
- **`/resolve` command for GitHub issue triage and resolution**: Added `Yoke.IssueResolve` and the `/resolve <issue> [--allow-ai]` slash command accepting full GitHub/GHE issue URLs, `owner/repo#number`, `#number`, or bare issue numbers. Detects AI-authored issues via bot/attribution heuristics and LLM classification, closing them as `"not planned"` with a human-rewrite request unless `--allow-ai` is passed or `allow_ai: true` is configured in `.yoke/config.json` or `~/.yoke/config.json` (`Yoke.Config.allow_ai?/1`). Investigates and resolves issues on a new branch (or rejects them as not reproducible), confirms and allows amending the drafted GitHub comment via the new `:resolve_comment` `Yoke.Interaction` kind before posting, and pushes the branch and opens a PR referencing the original issue.
- **Pre-review AI-generated PR description check in `/review`**: Extended `Yoke.PRReview.detect_pr/2` and `Yoke.PRReview.Context` to capture PR title, body, and bot authorship, and added `Yoke.PRReview.AIDescription` plus the `:pr_ai_description` `Yoke.Interaction` kind. Before starting a PR code review, `/review` checks whether the PR description appears to be fully AI-generated and prompts the user to either continue the review, drop a comment requesting a human rewrite (with optional `$EDITOR` or inline amendment) and stop, or cancel.
- **Dart & Flutter support aligned with `ragex` `~> 0.51` and `metastatic` `0.48.1`**: Bumped the `ragex` dependency floor in `mix.exs`, added Dart syntax validation on `write_file`/`edit_file` (`Metastatic.Adapters.Dart` / `Ragex.Editor.Validators.Dart`), Dart language detection and default practices in `Yoke.Practices`, Dart audit profile in `Yoke.Audit.Profiles`, `dart analyze` support in `Yoke.Linter`, and `.dart`/`.cure` fence inference in `Yoke.PRReview.Markdown`.
- **Top-level `yoke resolve` CLI subcommand**: Exposed `Yoke.IssueResolve.cli_resolve/1` via `Yoke.CLI.Main`.

### Fixed

- **JSON tool argument validation & safe atom lookups**: Fixed `Yoke.Validation.JSON.check_properties/2` returning bare `:ok` instead of `{:cont, :ok}` inside `Enum.reduce_while/3` on extra tool arguments, and replaced dynamic `String.to_atom/1` calls with safe `String.to_existing_atom/1` in `Yoke.Validation.JSON` and `Yoke.SelfImprove.Consolidator`.
- **Safe `/config toggle` validation and REPL completion parity**: Validated `/config toggle <key>` against boolean keys in `Yoke.Config.defaults/0`, added all 29 missing slash commands to `Yoke.CLI.LineEditor` tab completions with a static parity test, replaced unsafe runtime `File.read!/1` calls, restored cooked TTY mode around `$EDITOR` in `Yoke.Interaction.TTY`, and guarded `/resolve` against dirty working trees.

## [0.41.1] - 2026-12-29

### Changed

- **Interactive budget extension instead of terminating sessions**: When a session budget ceiling (tokens, tool calls, cost, or wall clock) is exhausted in an interactive turn, `Yoke.Brain.Session` now prompts via the new `:budget_exceeded` `Yoke.Interaction` kind asking whether to double the exhausted limit (`Yoke.CI.Budget.increase_exceeded/2`) and continue. Declining stops only the current turn without terminating the session; headless CI runs (`Yoke.Interaction.Policy`) and code-review turns remain fail-closed.

### Fixed

- **Flaky CI test in `Yoke.LineEditorTest`**: Switched `Yoke.LineEditorTest` to `async: false`, added a brief settle check for global task-registry `:DOWN` cleanup, and tagged the `PackageTracker` prompt test with `@tag :app` so it no longer races with concurrent `Orchestrator`/`TaskEngine` tests or fails under `mix test --no-start`.

## [0.41.0] - 2026-12-29

### Changed

- **Full configurability for budgets, policy ceilings, pricing, and limits**:
  - Removed duplicated hardcoded `20_000_000` token budgets, pricing (`0.01`), timeout (`300_000`), retry, context window, and diff-cap fallbacks across `Yoke.Config`, `Yoke.Config.CI`, `Yoke.Interaction.Policy`, `Yoke.CI.Budget`, `Yoke.Brain.Session`, `Yoke.Git`, `Yoke.Client.RetryBudget`, `Yoke.Client.DeepSeekAPI`, `Yoke.CI.Lint`, and CLI helpers.
  - Added `Yoke.Config.defaults/0` (supporting `:yoke, :config_defaults`) and `:yoke, :policy_defaults` overrides, plus environment overrides (`YOKE_TOKEN_BUDGET`, `YOKE_MAX_TOKENS_BUDGET`, `YOKE_MAX_TOOL_CALLS`, `YOKE_MAX_WALL_CLOCK_S`, `YOKE_MAX_COST_USD`, `YOKE_MAX_DIFF_BYTES`, `YOKE_PRICE_PER_MILLION_*`, `YOKE_API_RETRY_*`, `YOKE_CHAT_RECEIVE_TIMEOUT_MS`, `YOKE_LINT_TIMEOUT_MS`, `YOKE_MAX_URL_BYTES`).
  - Allowed `null` / `unlimited` budget ceilings in `.yoke/policy.json`, environment variables, and CLI flags, and added `--max-tokens`, `--max-tool-calls`, `--max-wall-clock`, and forwarded `--max-cost` in `Yoke.CLI.CI`.

### Fixed

- **Policy ceiling preservation in `Yoke.CI.Budget.from_policy/2`**: Passing omitted (`nil`) CLI budget options no longer overwrites configured `.yoke/policy.json` ceilings (pass `:unlimited` to lift a ceiling explicitly), and CI budgets now inherit repository `price_per_million_*_tokens` pricing.
- **Workflow lint**: Fixed shellcheck SC2016 warning in `.github/workflows/yoke-remediate.yml`.

## [0.40.2] - 2026-12-28

### Changed

- **Boot-time Ragex and CI seam gating**: Added `Yoke.Config.CI.with_ragex?/0` and `Yoke.Config.CI.configure_boot_seams/1` (invoked in `Yoke.CLI.Main` before `Application.ensure_all_started(:yoke)`) to disable `:auto_start_ragex` by default in CI, for non-REPL subcommands (`review`, `lint`, `describe`, `run`, `audit`, `rag`, `report`, `cloud`, `update`), and for `--help`/`--doctor`/`--update` unless `YOKE_WITH_RAGEX` explicitly opts in. Exported `YOKE_WITH_RAGEX=true` in `action.yml` when `inputs.with-ragex == 'true'`.
- **Clean ETS fallback when `dllb-server` is unavailable**: `Yoke.MCP.ServerManager.configure_ragex_store/1` now checks `ensure_dllb_server_binary/0` (also probing `/usr/local/bin/dllb-server`) and falls back to the in-memory `:ets` backend with an info log when `dllb-server` is missing in `:per_project` mode.

### Fixed

- **Headless/CI filesystem watching**: Added `Yoke.MCP.ServerManager.should_watch_filesystem?/0` and passed `:watch` to the Ragex analyzer so filesystem watching is skipped in CI, non-interactive mode, and on Linux systems without `inotifywait`.
- **GitHub API rate-limit resilience in installers and CI workflows**: Added a web redirect fallback (`/releases/latest` -> `/releases/tag/<version>`) in `scripts/install-dllb.sh` and `scripts/install.sh` when the GitHub REST API returns HTTP 403, passed `GITHUB_TOKEN` to `Install dllb-server` in `.github/workflows/ci.yml` and `.github/workflows/ragex-ci.yml`, and enabled `DLLB_REQUIRED: "1"` in `.github/workflows/ragex-ci.yml` so failed installs fail fast.

## [0.40.1] - 2026-12-28

### Added

- **Clean PR review approvals and full conversation context**:
  - `Yoke.PRReview` now publishes `APPROVE` on clean derived PR reviews (falling back to `COMMENT` when approval is refused) and dismisses prior `CHANGES_REQUESTED` reviews.
  - Fetches and includes the full chronological PR conversation (including PR author replies and prior reviews) in subsequent review prompts (`Yoke.PRReview`, `Yoke.PRReview.Context`).
- **GitHub Actions audit workflow**: Added `.github/workflows/yoke-audit.yml` and synced `.github/workflows/yoke-remediate.yml` and `.github/workflows/yoke-review.yml` workflow templates.

### Changed

- **Higher default token budgets and updated pricing**: Raised the default token budget from `400,000` to `20,000,000` in `Yoke.Interaction.Policy`, added a `20,000,000` default local session `token_budget` in `Yoke.Config` and `Yoke.Brain.Session`, and updated the default token price to `100,000,000` tokens per 1 USD (`$0.01/1M`) across `Yoke.Config`, `Yoke.CI.Budget`, and `Yoke.Brain.Session`.

## [0.40.0] - 2026-12-27

### Added

- **Yoke Cloud audit workflow bootstrap (`yoke cloud audit bootstrap`)**:
  - Added `yoke cloud audit bootstrap` (and `yoke cloud bootstrap` alias) in `Yoke.CLI.Cloud` to open a GitHub Setup Workflows PR via Yoke Cloud's bootstrap API.
  - Updated `yoke cloud audit run` to detect a missing `.github/workflows/yoke-audit.yml` (locally or on a 404 response) and prompt interactively to open the setup PR, auto-open with `-y`/`--yes`, or print a clear suggestion in non-interactive environments instead of hanging.

### Fixed

- **Interrupt watcher race and cross-process monitor timeout**: Serialized `pause/0`, `resume/0`, and `stop/0` transitions through `Agent.get_and_update/2` in `Yoke.CLI.Interrupt` and monitored the watcher in the calling process so cross-process `pause/0` calls receive `:DOWN` immediately instead of waiting out the 500ms timeout.
- **LineEditor `:sys` helper stall on non-`:group` processes**: `Yoke.CLI.LineEditor.purge_dead_io_requests/1`, `cancel_io_request/2`, and `peek_group_buffer/1` now skip non-`:group` group leaders (such as `:application_master`) and bound `:sys.replace_state/3` to 100ms, preventing 5-second timeouts in supervised processes and CI.

## [0.39.2] - 2026-12-26

### Added

- **Unfinished-tasks prompt indicator (`[⌛]`)**: `Yoke.CLI.LineEditor.build_prompt/6` now displays a yellow `[⌛]` hint right before `❯` across all prompt styles (`starship`, `extended`, `compact`, `minimal`, and custom templates via `{pending}`/`{unfinished}`) whenever background packages, active TaskEngine tasks, or JobManager jobs are still running. A clean prompt appears if and only if no unfinished tasks and no pending background notices remain.

### Changed

- **Cleaner plan-gate display**: `Yoke.PlanGate.render_plan/2` now hides guardrails and rules by default (`show_rules: false`), stripping injected rules/practices/lessons/episodes preambles and `Guardrails`/`Rules` Markdown sections so the approval prompt shows just the task description and answer variants. `Yoke.Brain.Session` and `Yoke.Workflow.Plan.draft/2` also strip injected preambles before drafting plans.

### Fixed

- **Ghostty / macOS spinner flicker**: `Yoke.CLI.Spinner` now writes each frame in a single atomic `IO.write` wrapped in DEC Mode 2026 Synchronized Output (`\e[?2026h`…`\e[?2026l`) using overwrite-in-place + clear-to-EOL (`\e[K`) and ANSI-aware width truncation (`LineEditor.truncate_to_width/2`), preventing blank-frame blinking on fast decoupled GPU terminals. `Yoke.CLI.LogFormatter` also wraps active-spinner log interjection in synchronized output.
- **Background task prompt refresh**: `Yoke.Brain.Session` now schedules an asynchronous `TerminalOwner.redraw/0` when background subagents or jobs finish so the prompt badges update immediately.

## [0.39.1] - 2026-12-24

### Added

- **Yoke Cloud project audit commands (`yoke cloud audit`)**:
  - Added `list`, `run`, `show <id>`, `plan <id>`, and `execute <id> <phase_id>` subcommands for managing project audits and remediation phases.
  - Support repository filtering and automatic local repository detection, branch selection, focus and instruction options, Markdown audit uploads with `--file`, and phase execution kind selection with `--kind`.
- **Project audit API client (`Yoke.Cloud.DashboardClient`)**: Added `/v1/client/audits` endpoints for listing, creating, and retrieving audits, splitting findings, updating finding status, planning remediation phases, and executing phases, with regression coverage for HTTP methods, paths, and request bodies.

## [0.39.0] - 2026-12-24

### Added

- **Interactive Yoke Cloud CLI & TUI (`yoke cloud`)**:
  - Added `Yoke.CLI.Cloud` (`yoke cloud`, `yoke cloud tui`, `yoke cloud login`, `yoke cloud logout`, `yoke cloud status`) wired into `Yoke.CLI.Main`.
  - Added pure-Elixir ANSI full-screen TUI (`Yoke.CLI.CloudTUI` and `Yoke.CLI.CloudTUI.Renderer`, with plain-text fallback for non-TTY output) covering Precision, Review Runs, Learned Patterns (filter, search, pagination, details, and decision overrides), Organisation Policy (`$EDITOR` editing and owner freeze/unfreeze), Audit Trail, Settings, and a Remediation modal (Create PR, Open GitHub Issue, AI Fix Workflow).
  - Added local git repository context detection (`Yoke.CLI.CloudTUI.GitContext`) for one-key repo scoping and opening findings directly at `file:line` in `$EDITOR` or via GitHub blob URLs.
  - Added RFC 8628 browser Device Authorization (`Yoke.Cloud.DeviceAuth`), per-endpoint `0600` credential persistence (`Yoke.Cloud.Credentials` in `$XDG_CONFIG_HOME/yoke/cloud_credentials.json`), and the `/v1/client/*` API client (`Yoke.Cloud.DashboardClient`).

## [0.38.0] - 2026-12-23

### Added

- **Automatic bidirectional Yoke Cloud sync**:
  - Extended `Yoke.Cloud.Client` with `base_url/1`, `upload_audit/2` (`POST /v1/audit`), `upload_feedback/2` (`POST /v1/feedback`), and `report_remediation/3` (`POST /v1/remediations/:id/callback`), all optional, fail-open, and token-redacted.
  - Added organization policy sync (`Yoke.Cloud.Policy`, `GET /v1/policies`) merged into `Yoke.Interaction.Policy.load/1` so frozen org policies override local `.yoke/policy.json` while unfrozen org policies provide defaults.
  - Added promoted pattern sync (`Yoke.Cloud.Patterns`, `GET /v1/patterns`) injected into `Yoke.PRReview.Patterns.format_patterns_for_prompt/1` during `Yoke.CI.Review`.
  - Updated `action.yml` with `cloud-endpoint`, `cloud-token`, and `cloud-upload` (default `'true'`) inputs and an automatic fail-open `Upload review to Yoke Cloud` step running `yoke report --upload`.
  - Wired `yoke audit` to upload AI Guard audit events and `yoke fix --from-review` to report applied patches as `acted_on` feedback, with documentation updates in `README.md` and `docs/CI.md`.

### Changed

- **Updated dependencies**: Updated `mix.lock` dependencies, including `ragex` to `0.50.1`, `prisma` to `0.2.15`, `complex` to `1.2.0`, and `vix` to `0.46.0`.

### Fixed

- **Suppressed noisy file-tracker log**: Filtered `"File tracker already initialized"` debug messages in `Yoke.CLI.LogFormatter`.

## [0.37.1] - 2026-12-17

### Added

- **Interactive integration setup wizard (`Yoke.CLI.IntegrationSetup`)**:
  - Added `/integration setup [id|path|url] [--global|--project]` (also accepted via `/integrations setup`) to interactively guide users through selecting a built-in integration, remote HTTP MCP preset, custom `.exs` module, or remote MCP URL.
  - Prompts for installation scope (`global` vs `project`), credentials (preserving existing values on Enter and supporting `env:`, `keyring:`, and `file:` references, plus Google Drive auth-mode selection for OAuth2, access token, or service account), `config_schema/0`-driven options with defaults and type coercion, optional OAuth2 browser authorization, and a live connectivity health check.
  - Added `/integration` as a REPL alias for `/integrations` with `/help`, formatter, tab-completion, and `docs/INTEGRATIONS.md` updates.

## [0.37.0] - 2026-12-17

### Added

- **Extensible integrations framework**:
  - Added `Yoke.Integration.Behaviour` and `Yoke.Integration.Manager` supporting system-wide (`~/.yoke/`) and per-project (`./.yoke/`) integration discovery, drop-in `.exs` modules, hot-reloading, runtime secret redaction in `Yoke.Hands.Executor`, and a CI policy gate (`allow_integrations: false` by default in `Yoke.Interaction.Policy`).
  - Added secure credential storage (`Yoke.Integration.Credentials`, `Yoke.Integration.Keyring`) supporting `0600` JSON stores and OS keyrings, plus an OAuth2 loopback/refresh helper (`Yoke.Integration.OAuth`).
  - Added a Streamable HTTP / SSE MCP client (`Yoke.MCP.HTTPClient`) with MCP `initialize` handshake, `mcp-session-id` tracking, JSON and `text/event-stream` responses, `annotations.readOnlyHint` classification, header secret redaction, and built-in remote MCP presets (`linear`, `notion`, `stripe`, `cloudflare`).
  - Shipped 11 built-in integrations: **Figma** (`figma`), **Google Drive** (`gdrive`), **Obsidian** (`obsidian`), **GitHub** (`github`), **GitLab** (`gitlab`), **Jira** (`jira`), **Confluence** (`confluence`), **Sentry** (`sentry`), **Slack** (`slack`), **Read-Only Database Inspector** (`db` for PostgreSQL/SQLite), and **Hex.pm** (`hex`).
  - Added `/integrations` REPL management commands (`Yoke.CLI.Integrations`), `/help` entries, tab completions, `/doctor` diagnostics, and documentation in `docs/INTEGRATIONS.md`.
- **`/continue` command and REPL hotkeys** (closes #26):
  - Added `/continue [--force] [guidance]` (hotkey `Ctrl+N`) and `Yoke.Brain.Session.continue_turn/2` to resume an unfinished conversation after an unexpected exit, crash, `Ctrl+Q` interruption, provider error, or pending background task results.
  - Added `Ctrl+X` hotkey to trigger `/compact`.
- **Cross-platform user attention alerts (`Yoke.Notify`)** (closes #26):
  - Trigger terminal alarm bells (`\a`) and OS-independent desktop notifications (macOS `terminal-notifier`/`osascript`, Linux/BSD `notify-send`/`kdialog`/`zenity`/WSL, Windows PowerShell) when Yoke awaits user input or finishes a run.
  - Configurable via `"enable_bell"` and `"enable_notifications"` in `Yoke.Config` and automatically suppressed in CI, headless, and test environments.
- **Eval / scratch-probe churn detection**:
  - Added numbered-module (`Probe1`, `Probe2`, ...) and consecutive eval-probe loop detection in `Yoke.Brain.AgentLoop` (`cure_eval`, `elixir_eval`, and `mcp_cure_*` probe tools) with targeted loop-break guidance in `Yoke.Brain.Session`.

### Changed

- **Updated dependencies**: Updated `mix.lock` dependencies, including `ragex` to `0.50.0`, `bandit` to `1.16.0`, `mdex` to `0.15.2` (`mdex_native` `0.4.0`), `mint` to `1.12.1`, `plug` to `1.20.6`, and `vix` to `0.45.0`.

### Fixed

- **Large LMML session decoding crash**: Replaced the backtracking regex embed scanner in `Yoke.Brain.SessionLmml` with a linear single-pass line-oriented scanner (`scan_embeds/1`), preventing PCRE `:match_limit` `SystemLimitError` / `CaseClauseError` crashes when loading large session files on startup.
- **Deep-merged config maps**: `Yoke.Config` now deep-merges `integrations` and `mcp_servers` maps across global and project configuration files so per-project overrides do not clobber global entries.
- **MCP ServerManager deadlock**: Fixed a self-call deadlock in `Yoke.MCP.ServerManager.load_from_config/0`.

## [0.36.0] - 2026-12-09

### Added

- **Cure v0.40.0 language & toolchain support**:
  - Updated Cure project detection, `Cure.toml` manifest parsing (with legacy `cure.json` fallback), `Cure.lock` tracking, `/doctor` diagnostics, and audit profiles for Cure's first-class `proofs/` source-root tier (`[project] proof_paths`).
  - Updated Cure good practices (`Yoke.Practices`) and `docs/CURE_SUPPORT.md` for Cure v0.40.0 idioms: type-level custom and built-in infix operators (`++`, `<>`, `|>`) and list literals inside `Equivalent(...)` / indexed ADTs / `typealias`, expanded `^x` pin patterns (top-level and nested across primitives, `String`, and `Equatable`), operator placeholder lambdas (`_ != ""`, `_ * 2`, `_ + _`), pipe into bare qualified names and `match`, container-first `Std.Map`/`Std.Set`/`Std.NonEmpty`, grouped `use Std.{...}`, bare `Unit` statements, `const`/`local const`, inline `proof name : lhs == rhs`, parameter destructuring, tuple literal patterns, `matches(expr, Pat)`, fenced `### ... ###` doc comments, 93 canonical stdlib modules (86 `Std.*` + 7 `Trusted.*`), and compiler tips (`H001`–`H019` with `@allow`).
  - **In-process Compiler Tips (`Yoke.Cure.Checks.Tips`)**: Runs Cure v0.40.0's `Cure.Compiler.Tips.analyze/2` (`H001`–`H019`) directly inside the BEAM via `Ragex.Cure.Loader` with zero subprocess overhead, configurable via `"enable_tips"` in `.yoke/config.json` and deduplicated against `Yoke.Cure.Checks.Pipes` on `H002`.
  - **First-class `"cure"` workflow (`Yoke.Workflow`)**: Bundled a `"cure"` workflow alongside `"elixir"` (`yoke/cure` branch → task summary → parallel split → companion proofs + `cure test --doctests` + docs → Cure verification gate `cure fmt --check` / `cure check` / `cure verify --strict` → commit), with Cure-aware `Steps.TestsAndDocs` and `Steps.Lint`.
  - **Write-time auto-check & mechanical Cure fixer**: Wired `auto_check_on_write` into `write_file` / `replace_file` to append non-blocking `cure check` diagnostics and `H001`–`H019` tips on save; wired `Pipes.rewrite_pipes/2` (`cure.pipe.nested_calls` / `H002`) and mechanical `cure fmt` formatting into `Yoke.Linter.Fixer`, and taught `Yoke.Linter.Parser` to parse bare `cure fmt --check` paths.
  - **Extended `Yoke.Cure.Compiler` & `/linter` commands**: Added multi-file `check/2` and `tips: false` (`--no-tips`), project-wide `compile/2` with `hints: true` (`--hints`), `audit_trust/2` flags (`--path`, `--format`, `--strict`, `--target`), `audit_trust_check/1` (`cure audit trust --check`), `doctor/1`, `fmt_check/2` modes (`:safe`, `:aggressive`, `:ast`), `migrate_proofs/1` (`cure migrate --proofs [--dry-run]`), `extract_tip_codes/1`, and `/linter` subcommands `cure_trust_check` and `cure_migrate_proofs`.
  - **Proof-assistant ergonomics**: Added `mode: "explain"` and optional `hints` control to `cure_eval` for zero-roundtrip `cure explain <Eddd|H0xx>` lookups; automatically append a hint directing the agent to `mcp_cure_get_proof_state` and `mcp_cure_try_tactic` when compiler diagnostics report open proof holes (`?goal`, `unsolved goal`) or tactic failures.
- **`/btw` side-question command**: Ask quick side questions in the REPL without cluttering or derailing the main conversation context.
- **Configurable paste-collapse thresholds**: Customize when large pasted blocks collapse in the CLI line editor.
- **Python scratch-script churn detection**: Added loop-break detection in `Yoke.Brain.AgentLoop` and targeted guidance in `Yoke.Brain.Session` to stop ad-hoc `/tmp/*.py` / `python3 -c` iteration cycles in favor of workspace tools, Ragex MetaAST tools, `cure_eval`, and `cure mcp`.

### Changed

- **Cure tools allowed by default**: `Yoke.Brain.Session.tool_permitted?/3` and `confirm_tool_with_user/4` now allow all Cure-specific tools (`cure_eval`, `mcp_cure_*`, `cure_*`, `cure`) by default (mirroring `ragex_tool?/1` while still honoring explicit `"deny"` policies and workspace sandboxing), and `Yoke.Brain.AgentLoop.non_standard_tool?/1` treats them as standard tools so normal type-check/tactic iteration never trips the circuit breaker.
- **Batched `Yoke.CurePlugins` & richer proof metrics**: `cure_check` now batches all changed `.cure` files into a single multi-file `cure check` invocation; `cure_trust` automatically runs `cure audit trust --check` whenever `Trusted.*` modules/files change; `Yoke.Cure.AST.summarize/1`, `Yoke.Cure.Checks.Proofs`, `Yoke.Practices.count_cure_constructs/1`, and `Yoke.CurePlugins` now recognize inline `proof name : lhs == rhs` declarations and report `inline_proofs` and `tips` counts.
- **Auto-start `cure mcp` in Cure workspaces**: `Yoke.MCP.ServerManager` automatically starts the native `cure mcp` server when entering a Cure project with `auto_mcp: true` (default).
- **Updated dependencies**: Bumped `metastatic` to `0.48.0` and `ragex` to `0.49.0` for full Cure v0.40.0 MetaAST support.

### Fixed

- **Symlinked `cure` executable resolution**: `Yoke.Cure.Compiler.executable/0` resolves symlinks (including parent directory symlinks) so Erlang's escript archive loader reliably boots `cure_escript:main/1`.
- **Self-authored PR review guard**: Never submit a "request changes" review on a pull request authored by the reviewing account.

## [0.35.0] - 2026-12-02

### Added

- **Cure project detection and toolchain diagnostics**: Detect `cure.json` and `.cure` sources, supply Cure-specific development practices and workspace context, preserve `CURE_HOME` and `CURE_ESCRIPT` for subprocesses, and report Cure toolchain availability in `/doctor`.
- **Native Cure MetaAST and write-time validation**: Added `Yoke.Cure.AST` for parsing, traversal, transformation, and source summaries through the Cure/Ragex toolchain. Validate `.cure` changes before `write_file` and `replace_file` write them to disk.
- **Cure proof and pipe checks**: Detect unproved assumptions, potentially unguarded partial operations, missing companion proofs, and non-idiomatic nested calls. Rewrite eligible call chains into pipelines using source spans while preserving surrounding comments and formatting.
- **Tiered Cure compiler and lint integration**: Wrap compiler checks, formatting, doctests, strict verification, trust audits, fixes, and `cure explain` diagnostics. Expose the checks through interactive linters and headless `yoke lint`, with automatic explanations for compiler error codes.
- **Cure MCP, review plugins, and auditing**: Start the native `cure mcp` server in eligible Cure workspaces, run Cure-specific diff checks in reviews and audits, report proof-coverage metrics, and provide a Cure audit profile. The `cure_eval` tool checks or runs snippets in isolated temporary files. See [Cure Language Support](docs/CURE_SUPPORT.md).
- **Incremental review findings**: Record, list, and withdraw findings during a review so verified issues and endorsements can be tracked as the review proceeds.

### Changed

- **Consistent Cure tool naming**: Expose the snippet-evaluation tool as `cure_eval` throughout tool registration, agent-loop handling, documentation, and ecosystem tests.
- **Pinned development toolchain**: Added `mise.toml` selecting Elixir `1.21.0-rc.0` for OTP 29.
- **Review feedback and cancellation**: Improve finding-validation diagnostics and endorsement labeling. Cancelling an interactive review declines the current and remaining findings instead of continuing to prompt.

### Fixed

- **Global tool-permission persistence**: Recognize permission choices naming `~/.yoke` as global rather than treating them as one-time decisions. Added regression coverage for every permission option exposed by the session.

## [0.31.1] - 2026-11-25

### Added

- **Bounded provider retry budget and request-size diagnostics**: Added `Yoke.Client.RetryBudget` to enforce a single cumulative per-turn budget (`max_attempts`, `total_timeout_ms`, `max_backoff_ms`, and an `identical_failure_limit` circuit breaker) across both `Yoke.Client.DeepSeekAPI` and `Yoke.Brain.Session`, configurable via session options and `api_retry_*` keys in `Yoke.Config` (fixes #22). Added `Yoke.Client.RequestDiagnostics` to attach metadata-only payload metrics (serialized bytes, message count, largest message, and tool-definition bytes) to retry logs and final errors, and surfaced current-turn retry consumption in `/cost`.

### Fixed

- **Misleading zero-file `/audit` results for nested projects**: `Yoke.Audit` now resolves the audited root before measuring. When the given directory holds no project root, the single nested project below it is audited instead (`Yoke.Audit.resolve_root/2`), several nested projects are reported as ambiguous rather than guessed, and an explicit `--root <dir>` (or `:root` option) selects one directly. The facts gained a **Scope** block that names the audited root, records every unmeasurable fact (empty scan, no project root, non-Git directory), and the prompt forbids reading a zero-file scan as a clean project. `format_facts/1` no longer claims "every source file has a matching test file" when no source files were found, and `/audit` prints an explicit warning when nothing was scanned.

## [0.31.0] - 2026-11-25

### Added

- **`yoke fix --from-review`**: Applies findings from a `yoke review` JSON artifact directly to the local working tree (`Yoke.CI.FixFromReview`), supporting `--dry-run`, clean-checkout and `head_sha` verification via `Yoke.PRReview.Context.verify_fix_checkout/2`, worst-first severity ordering, and endorsement filtering without auto-committing or pushing.
- **Yoke Cloud client, precision measurement, and baseline suppression**:
  - `Yoke.Cloud.Client` and `yoke report --upload` to upload CI review artifacts (fail-open; warns and exits `0` on non-fatal errors).
  - `Yoke.Cloud.Baseline` for fail-open, severity-bounded, auditable suppression of consistently ignored findings during CI reviews (suppressed items are recorded under `"suppressed"` in the review artifact).
  - `Yoke.Cloud.Outcome`, `Yoke.Cloud.GitHub` (GraphQL thread resolution and reaction evidence), and `scripts/precision_report.exs` to measure review precision on merged pull requests.
  - `Yoke.Cloud.Scoring` implementing Laplace-smoothed precision scoring (`promote` / `suppress` / `observe`) and baseline generation.
  - Design and CI documentation in `docs/YAAS.md` and `docs/CI.md`.
- **Cross-project conversation history in `/explorer`**: Track known project directories (`Yoke.Brain.SessionStore.register_project_dir/2`, `known_project_dirs/1`), store project labels in `Yoke.Brain.SessionMetadata`, render a tabular conversation list, and toggle between current-project and all-project conversations.

### Changed

- **Reject self-retracting review findings**: Added self-critique rule 11 to `Yoke.PRReview` prompt instructions and parse-time rejection in `Yoke.PRReview.Findings` so findings whose text withdraws themselves (e.g., "withdrawn.", "this is fine", "no action needed") never reach reports or pull request annotations.
- **Outcome classification precedence**: Reordered `Yoke.Cloud.Outcome` to prioritize explicit human signals (`reaction` > `resolved` > `review_fix` commit > `line movement`).

### Fixed

- **Malformed JSON in tool-call responses**: Hardened `Yoke.Client.DeepSeekAPI` against malformed, double-encoded, non-object, and truncated (`finish_reason: "length"`) tool-call arguments, with automatic recovery retries in `Yoke.Brain.Session`.
- **Tool subprocess `PATH` and ERTS environment leakage**: Captured `YOKE_ORIG_PATH` in the `yoke` launcher and sanitized `PATH` and ERTS/release variables (`RELEASE_*`, `ROOTDIR`, `BINDIR`, `EMU`, `PROGNAME`) in `Yoke.Hands.Environment` so spawned tools reliably resolve host executables.
- **Conversation loading in `/explorer`**: Fixed pagination guards, background loader cancellation (`cancel_loading/1`), and fast prefix-based LMML metadata extraction with legacy fallback.
- **Precision measurement accuracy**: Fixed GraphQL reaction parsing (`THUMBS_UP`/`THUMBS_DOWN`), `originalLine` anchoring fallback, merge-commit diff range (`<merge>^1..<merge>`), and legacy `**[HIGH]**` severity badge detection in `Yoke.Cloud.Outcome`, `Yoke.Cloud.GitHub`, and `scripts/precision_report.exs`.

## [0.29.0] - 2026-11-23

### Added

- **Cross-language MetaCredo linting**: Integrated MetaCredo (`metacredo`, aliases `meta_credo` / `meta-credo`) into `Yoke.Linter` and `run_linter` for ~70 security, warning, design, readability, and refactoring checks across Elixir, Go, JS/TS, Rust, Python, Ruby, and more.
- **Go linting and syntax checks**: Added `go vet` support in `Yoke.Linter` and Go syntax validation in `Yoke.Plugin.DefaultTools`.
- **Explicit user-question enforcement**: Added opt-out enforcement (`Yoke.Config.explicit_questions_enabled?/1`, `Yoke.Brain.AgentLoop.contains_implicit_question?/1`, `Yoke.Brain.Session.set_explicit_questions/2`, and `/config toggle` in the REPL) to nudge the agent to ask explicit clarifying questions via `ask_user` when uncertain.
- **LFE dependency**: Added `{:lfe, "~> 2.2"}` to `mix.exs`.

### Changed

- **Metastatic, MetaCredo, and Ragex alignment**: Updated `:ragex` to `~> 0.46`, updated `.metacredo.exs`, added `mcp_ragex_metacredo_analyze` guidance to `Yoke.Brain.Session` and `Yoke.BashTracker`, and adjusted PR review markdown formatting in `Yoke.PRReview.Markdown`.

## [0.28.0] - 2026-11-21

### Added

- **Cached session metadata**: Added `Yoke.Brain.SessionMetadata` to extract and cache lightweight session listing metadata for LMML, JSON, and ZIP-backed session files without decoding full conversation narratives.
- **Lazy-loaded conversation pagination**: Added paginated lazy loading for conversations in `/explorer` (`Yoke.CLI.ConfigExplorer.load_sessions_page/2`) along with `Page Up` / `Page Down` pager navigation in `Yoke.CLI.QuestionPrompt`.

### Changed

- **Event-driven lock waiting and job monitoring**: Replaced polling-based resource lock waiting in `Yoke.TaskEngine.Orchestrator` with `Registry`-dispatched `{:lock_released, resource_key}` notifications and improved process `:DOWN` monitoring in `Yoke.TaskEngine.JobManager`.
- **LMML 0.3 integration**: Updated `:lmml` to `~> 0.3` and streamlined LMML narrative-to-Markdown export in `Yoke.Brain.Session` and `Yoke.Brain.SessionLmml`.

[0.39.1]: https://github.com/Oeditus/yoke/compare/v0.39.0...v0.39.1
[0.39.0]: https://github.com/Oeditus/yoke/compare/v0.38.0...v0.39.0
[0.38.0]: https://github.com/Oeditus/yoke/compare/v0.37.1...v0.38.0
[0.37.1]: https://github.com/Oeditus/yoke/compare/v0.37.0...v0.37.1
[0.37.0]: https://github.com/Oeditus/yoke/compare/v0.36.0...v0.37.0
[0.36.0]: https://github.com/Oeditus/yoke/compare/v0.35.0...v0.36.0
[0.35.0]: https://github.com/Oeditus/yoke/compare/v0.34.0...v0.35.0
[0.31.1]: https://github.com/Oeditus/yoke/compare/v0.31.0...v0.31.1
[0.31.0]: https://github.com/Oeditus/yoke/compare/v0.29.0...v0.31.0
[0.29.0]: https://github.com/Oeditus/yoke/compare/v0.28.0...v0.29.0
[0.28.0]: https://github.com/Oeditus/yoke/compare/v0.27.0...v0.28.0
