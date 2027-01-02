# Yoke in CI

> Implementation notes for the phased plan in [`CI_PLAN.md`](CI_PLAN.md).
> This document is the operator's manual; `CI_PLAN.md` is the design record.

Yoke runs headlessly in GitHub Actions with **no TTY, no human, no `~/.yoke`,
and no cloud dependency**. This page documents the seams that make that
possible, the policy document that governs them, and the workflow snippets
that use them.

---

## 1. The three seams

Everything below is built on three small seams. They are the foundation every
later CI capability reuses, so they are documented first.

### 1.1 `Yoke.Interaction` — the blocking seam

Every place where an agent turn would otherwise stop and wait for a human is
routed through the `Yoke.Interaction` behaviour:

```elixir
@callback ask(kind(), map()) :: :approve | :deny | {:answer, String.t()}
```

| Kind | Raised when |
| :--- | :--- |
| `:plan_gate` | A non-trivial batch of tool calls needs plan approval |
| `:plan_revision` | The user asked for plan changes and must supply feedback |
| `:loop_break` | The agent is stuck repeating the same tool cycle |
| `:api_error` | The provider failed after all retries |
| `:max_depth` | The agent loop hit its max tool-iteration depth |
| `:tool_permission` | A tool call needs explicit user confirmation |
| `:review_fix` | A review turn wants to apply fixes / record patterns |

Two implementations ship:

* **`Yoke.Interaction.TTY`** — the interactive REPL. It wraps
  `Yoke.CLI.Spinner.with_paused/1` plus `Yoke.CLI.QuestionPrompt`, so REPL
  behaviour is byte-identical to before the seam existed.
* **`Yoke.Interaction.Policy`** — headless. It **never blocks** and **never
  asks**; it answers immediately from the policy document. It is
  **fail-closed**: a missing or malformed policy answers `:deny`.

The implementation is selected **once**, at startup:

```elixir
config :yoke, interaction: Yoke.Interaction.TTY   # default
config :yoke, interaction: Yoke.Interaction.Policy # CI
```

so no call site branches per call — they all just call
`Yoke.Interaction.ask(kind, context)`.

### 1.2 `Yoke.CLI.Output` — the presentation seam

`Yoke.CLI.Output` decides once whether stdout is a real terminal and caches
the answer in `:yoke, :output_mode` (`:auto` | `:tty` | `:plain`).

In `:plain` mode every colour helper in `Yoke.CLI.Formatter` returns `""` and
`display_width/1` returns a plain grapheme count. Because every CLI surface
already builds its lines out of those helpers, **no call site changed** —
`Yoke.Hands.Executor` in particular needed no presentation changes at all.

`Yoke.CLI.Main.main/1` calls `Yoke.CLI.Output.prime()` before anything else,
so the probe happens exactly once.

### 1.3 `Yoke.Hands.Executor` `:ci` mode — the fourth Hands target

`mode: :ci` sits alongside `:local | :remote | :docker`. Differences from
`:local`:

* **Read-only by policy.** Any write-capable tool (`write_file`,
  `replace_file`, `edit_files`, `git_commit`, …) is refused at the executor,
  before the tool runs. **Every shell-executing tool (`bash`, `cmd`,
  `run_command`, `shell`, `exec`) is refused outright**, regardless of the
  command string: no substring heuristic can decide whether an arbitrary
  command writes (`python3 -c "open('f','w')"`, `perl -pi -e`,
  `git checkout -- .`, `echo hi>out.txt` all defeat a marker list). A review
  does not need a shell — `Yoke.PRReview.Tools` supplies `read_file`,
  `read_files`, `list_dir`, `grep_search`, `glob_search`, `git_diff` and
  `git_root`, all pinned to the reviewed Git objects. A prompt-injected diff
  therefore cannot make the runner modify the checkout.
* **Per-call wall-clock budget.** `timeout_ms` bounds each tool call; a call
  that overruns is killed and reported as an error rather than hanging the job.
* **AI Guard in `:enforce`.** Anything reaching the executor is screened with
  `Yoke.AIGuard.guard_tool/3` in enforce mode.
* **Structured JSON-lines tool logs** on stderr when `YOKE_CI_LOGS=1`.

---

## 2. The policy document

`.yoke/policy.json`, repo-relative. The `YOKE_POLICY` environment variable may
point at an alternative path and takes precedence. **`~/.yoke` is never read
or written.**

```json
{
  "plan_gate": "deny",
  "plan_revision": "deny",
  "loop_break": "deny",
  "api_error": "deny",
  "max_depth": "deny",
  "tool_permission": "deny",
  "review_fix": "deny",
  "allow_writes": false,
  "fail_on": "high",
  "max_tool_calls": 120,
  "max_wall_clock_s": 900,
  "max_cost_usd": 2.0,
  "max_tokens": 100000000,
  "max_diff_bytes": 300000
}
```

| Key | Meaning |
| :--- | :--- |
| `<kind>` | `"approve"` or `"deny"` for that interaction kind |
| `allow_writes` | Whether `:ci` Hands may mutate the checkout at all |
| `fail_on` | Exit-code threshold: `high` \| `medium` \| `low` \| `info` \| `never` |
| `max_tool_calls` | Hard cap on tool calls in one run |
| `max_wall_clock_s` | Hard cap on wall-clock seconds in one run |
| `max_cost_usd` | Hard cap on estimated USD spend |
| `max_tokens` | Hard cap on total tokens |
| `max_diff_bytes` | Cap on the review diff size, in bytes (default 300 KB) |

Recognised `<kind>` values: `plan_gate`, `plan_revision`, `loop_break`,
`api_error`, `max_depth`, `tool_permission`, `review_fix`, `workflow_confirm`,
`lint_fix`.

Every value is validated. An unrecognised value is **dropped** and replaced by
the safe default rather than propagated — a typo must not silently loosen a
safety property.

> **Adding a key requires code changes.** `Yoke.Interaction.Policy` normalises
> against an explicit allowlist, so a key that is not added to
> `normalize_value/2` is silently ignored. This bit us once with
> `max_diff_bytes`; if a policy setting appears to have no effect, check the
> allowlist first.

---

## 3. Quick start

Add three lines to a workflow:

```yaml
name: Review
on: pull_request

jobs:
  review:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      pull-requests: write
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - uses: erlef/setup-beam@v1
        with:
          elixir-version: '1.20'
          otp-version: '29'
      - uses: Oeditus/yoke@v1
        with:
          command: review
          fail-on: high
        env:
          DEEPSEEK_API_KEY: ${{ secrets.DEEPSEEK_API_KEY }}
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
```

### 3.1 Push review

Review everything that landed on a branch. `fail-on: never` is the right
default here — a red build on `main` for a style nit is noise, and the findings
still reach the step summary.

```yaml
name: Review push
on:
  push:
    branches: [main]

jobs:
  review:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - uses: erlef/setup-beam@v1
        with:
          elixir-version: '1.20'
          otp-version: '29'
      - uses: Oeditus/yoke@v1
        with:
          command: review
          # The action derives base/head from the push event's before/after.
          fail-on: never
          post: 'false'
        env:
          DEEPSEEK_API_KEY: ${{ secrets.DEEPSEEK_API_KEY }}
```

### 3.2 Scheduled review

A nightly sweep catches drift that per-PR review misses — a dependency that
went stale, a pattern that accumulated. Use `--fail-on never` and read the
artifact, or gate on `high` if you want it to open an issue.

```yaml
name: Nightly review
on:
  schedule:
    - cron: '0 3 * * *'
  workflow_dispatch:

jobs:
  review:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
      - uses: erlef/setup-beam@v1
        with:
          elixir-version: '1.20'
          otp-version: '29'
      - uses: Oeditus/yoke@v1
        with:
          command: review
          # Compare the last 7 days of commits against main.
          base: HEAD~7
          head: HEAD
          fail-on: never
          post: 'false'
        env:
          DEEPSEEK_API_KEY: ${{ secrets.DEEPSEEK_API_KEY }}
```

### 3.3 Validating the pipeline without spending credits

Before trusting a real review, exercise the action end-to-end with no model
call. `yoke lint` needs no provider credentials, so this proves install,
checksum verification, dispatch, and the sinks all work:

```bash
gh workflow run yoke-review.yml -f dry-run=true
```

That runs the `dry-run` job only: `command: lint`, no `DEEPSEEK_API_KEY`. If it
passes, the plumbing is sound and a real review failure is a *model* problem,
not an infrastructure one.

### 3.4 Lint only (no model call)

`yoke lint` needs no provider credentials and runs in seconds. This is the
cheapest useful CI job:

```yaml
name: Lint
on: [push, pull_request]

jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: erlef/setup-beam@v1
        with:
          elixir-version: '1.20'
          otp-version: '29'
      - uses: Oeditus/yoke@v1
        with:
          command: lint
          fail-on: high
```

### 3.5 External / fork pull requests

On `pull_request` events from forks, GitHub Actions withholds repository secrets
and downgrades `GITHUB_TOKEN` to read-only. Without a guard, `yoke review` fails
with exit code `3` (no API credentials configured).

- **Built-in action guard:** `action.yml` defaults to `skip-on-fork: 'true'`,
  which skips model-requiring commands (`review`, `describe`, `run`) with a
  notice and `outputs.skipped == 'true'` before installing or building when a
  fork PR has no API credentials. Static commands (`lint`, `audit`, `rag`) and
  `dry-run: 'true'` continue to run normally. Set `skip-on-fork: 'false'` if you
  prefer the job to fail instead.
- **Avoid naive `pull_request_target`:** Do not simply switch `pull_request` to
  `pull_request_target` while checking out the PR head with secrets exposed —
  untrusted fork code could exfiltrate API keys or `GITHUB_TOKEN`.
- **Safe maintainer-triggered review:** To review an external PR after
  inspecting its diff, dispatch `yoke-review.yml` manually from `main` (it keeps
  the working tree on trusted `main` and fetches the PR commits as git objects
  only):

```bash
gh workflow run yoke-review.yml -f pr=32
# Optionally pin the exact inspected commit SHA:
gh workflow run yoke-review.yml -f pr=32 -f head-sha=<commit-sha>
```

---

## 4. `yoke review`

```
yoke review --base <rev> [--head <rev>] [options]
yoke review --pr <number> [options]
```

| Flag | Meaning |
| :--- | :--- |
| `--base <rev>` | Base revision for a branch review |
| `--head <rev>` | Head revision (default `HEAD`) |
| `--pr <number>` | Review a GitHub PR instead of a branch range |
| `--fail-on <level>` | `high` \| `medium` \| `low` \| `info` \| `never` |
| `--format <fmt>` | `markdown` \| `json` \| `summary` |
| `--output <path>` | Artifact path (default `$RUNNER_TEMP/yoke-review.json`) |
| `--post` | Post the review to the PR via `gh` |
| `--model` / `--endpoint` | Provider overrides |
| `--max-cost <usd>` | Hard USD budget |
| `--max-diff-bytes <n>` | Override the review diff cap (default 300 KB) |
| `--dry-run` | Resolve the context and exit without a model call |

### 4.1 Large pull requests

A diff over 300 KB is refused rather than partially reviewed — a truncated
review would silently miss files. This is the cap working as designed, but it
means a legitimately large PR cannot be reviewed as-is. The error says so and
names both ways forward:

```
Review diff is 423 KB, over the 300 KB limit. No partial review was generated.
Either review a smaller commit range, or raise the limit with `max_diff_bytes`
in .yoke/policy.json.
```

```bash
# One run, no config change
yoke review --base main --head HEAD --max-diff-bytes 1000000

# Or persistently, for a repository whose PRs are routinely large
# .yoke/policy.json: { "max_diff_bytes": 1000000 }
```

Raising the cap raises the model's context cost proportionally — the budget in
`Yoke.CI.Budget` still applies, so a runaway review is bounded either way.

### 4.2 Exit codes are policy

| Code | Meaning |
| :--- | :--- |
| `0` | Review completed; nothing at or above `--fail-on` |
| `1` | Review completed; at least one finding at or above `--fail-on` |
| `2` | Usage error |
| `3` | Infrastructure failure (model error, posting failed, invalid output) |

The default threshold is `high` on `pull_request` and `never` on `push`: a
reviewer is expected to block a PR, but a red build on `main` would be noise.

**Fail-open on infrastructure, fail-closed on findings.** A model failure or a
failed post exits `3` — a review that did not happen must never look green.

### 4.3 The findings pipeline

```
model output
  → Yoke.PRReview.Findings.parse/1        (schema validation)
  → Yoke.PRReview.Context.validate_findings/2  (off-diff anchors rejected)
  → Yoke.CI.Findings.classify/1           (issue vs endorsement)
  → Yoke.CI.Findings.report/2             (severity rank + gating)
```

Endorsements are observations, never requests for changes: they are reported
in the summary and artifact, but they **never** gate and never count toward
`findings-count`.

### 4.4 Sinks

| Sink | Destination | Notes |
| :--- | :--- | :--- |
| `Yoke.CI.StepSummary` | `$GITHUB_STEP_SUMMARY` | Markdown verdict + counts table + findings |
| `Yoke.CI.Annotations` | stdout workflow commands | `::error file=...,line=...::` inline annotations |
| `Yoke.CI.Artifact` | `$RUNNER_TEMP/yoke-review.json` | Full findings + transcript + policy |

**Annotations are escaped.** A finding whose message contains a newline would
truncate the annotation, and one containing `::` could inject a *different*
workflow command. `Yoke.CI.Annotations` escapes `%`, `\r`, `\n`, `:` and `,`
per GitHub's documented rules.

**Artifacts are guarded.** Everything written to the artifact passes through
`Yoke.AIGuard.guard_llm/3` in `:enforce` mode first. A transcript that trips a
secret pattern is replaced by a redaction record, not uploaded.

---

## 5. Budgets

Every run has four hard, **fail-closed** budgets (`Yoke.CI.Budget`), read from
the policy document:

| Key | Meaning | Default | Env override |
| :--- | :--- | ---: | :--- |
| `max_tool_calls` | Total tool calls in one run | 120 | `YOKE_MAX_TOOL_CALLS` |
| `max_wall_clock_s` | Wall-clock seconds in one run | 900 | `YOKE_MAX_WALL_CLOCK_S` |
| `max_tokens` | Total tokens (prompt + completion) | 100 000 000 | `YOKE_MAX_TOKENS_BUDGET` / `YOKE_TOKEN_BUDGET` |
| `max_cost_usd` | Estimated USD spend | 2.00 | `YOKE_MAX_COST_USD` |

Every ceiling can be set to `null` in `.yoke/policy.json` (or `unlimited` via
environment variable or CLI flag) to lift that limit. Exceeding any active
ceiling aborts the turn with an error naming the ceiling and the value reached —
never a warning that lets the run continue. CLI flags `--max-cost`,
`--max-tokens`, `--max-tool-calls`, and `--max-wall-clock` override the policy
ceilings for a single invocation without editing the policy file.

Cost uses the same per-million-token prices as the status bar and `/cost`
(`price_per_million_prompt_tokens` / `price_per_million_completion_tokens`), so
a CI run and an interactive session never disagree about what a review cost.

### 5.1 Cancellation

If the runner cancels the job (timeout, superseded run, manual cancel) it
sends `SIGTERM`. The handler in `Yoke.Application` flushes whatever the review
has produced so far to the artifact sink, so a cancelled run still leaves
evidence of how far it got rather than failing silently.

---

## 6. `yoke lint`

Runs the project's static-analysis tools as **one annotated report**, in the
same shape `yoke review` produces:

```
yoke lint [--tool <name>]... [options]
```

| Flag | Meaning |
| :--- | :--- |
| `--tool <name>` | Run only this tool (repeatable) |
| `--fail-on <level>` | `high` \| `medium` \| `low` \| `info` \| `never` |
| `--format <fmt>` | `markdown` \| `json` \| `summary` |
| `--output <path>` | Artifact path (default `$RUNNER_TEMP/yoke-lint.json`) |
| `--timeout <ms>` | Per-tool timeout (default 300 000) |

Tools: `format`, `credo`, `oeditus_credo`, `dialyzer`, `deps.audit`.

### 6.1 Exit codes

| Code | Meaning |
| :--- | :--- |
| `0` | All tools ran; nothing at or above `--fail-on` |
| `1` | Findings at or above `--fail-on` |
| `2` | Usage error |
| `3` | A tool could not run |

**Code 3 is deliberately distinct from 1.** A linter that did not run must not
look like a linter that passed, and must not be confused with a real finding.

### 6.2 Why an adapter layer

The tools speak different dialects:

| Tool | Native output | Parsed as |
| :--- | :--- | :--- |
| `credo`, `oeditus_credo` | JSON `{"issues": [...]}` | file, line, message, priority → severity |
| `dialyzer` | `--format short` → `file:line: message` | file, line, message (`high`) |
| `format` | bare paths, one per line | file (`low`) |
| `deps.audit` | advisory blocks | dependency + title (`high`) |
| `propwise` | unstructured prose | one informational finding |

`Yoke.CI.Lint.Parser` is the single place that knows all of them, so the
parsing is unit-testable without shelling out to `mix`.

### 6.3 Exit codes are not failure signals

Every one of these tools signals "issues found" through a **bitmask** exit
code — `credo` 4, `oeditus_credo` 16, `dialyzer` 2, `format` 1. Treating a
non-zero exit as a crash would report every successful run as a failure. The
adapter instead looks for an Elixir stack trace (`** (`) in the output to
distinguish a real crash from a normal findings report.

---

## 7. `yoke describe`

A one-shot pull-request summary. Where `review` runs a read-only agent loop to
find defects, `describe` makes a **single tool-free model call** to explain what
a diff does.

```
yoke describe --base <rev> [--head <rev>] [options]
yoke describe --pr <number> [options]
```

| Flag | Meaning |
| :--- | :--- |
| `--base` / `--head` / `--pr` | The range to describe |
| `--model` / `--endpoint` | Provider overrides |
| `--max-cost <usd>` | Hard USD budget |
| `--format <fmt>` | `markdown` \| `json` \| `summary` |
| `--output <path>` | Artifact path (default `$RUNNER_TEMP/yoke-describe.json`) |

Exit codes: `0` summary produced, `2` usage error, `3` could not be produced
(provider error, empty diff). An empty completion is an **error**, never a
blank success.

The prompt asks for 3–6 sentences covering what changed, why (inferred only
from the diff — "unclear" is an acceptable answer), and what to look at first.
It explicitly excludes defect review, which is `yoke review`'s job, and treats
the diff as untrusted evidence.

---

## 8. `yoke audit`

Emits the `Yoke.AIGuard` audit trail as a CI artifact and step summary.

```
yoke audit [options]
```

| Flag | Meaning |
| :--- | :--- |
| `--fail-on <level>` | `high` \| `medium` \| `low` \| `info` \| `never` |
| `--since <iso8601>` | Only entries at or after this timestamp |
| `--limit <n>` | Max findings rendered (default 50) |
| `--format <fmt>` | `markdown` \| `json` \| `summary` |
| `--output <path>` | Artifact path (default `$RUNNER_TEMP/yoke-audit.json`) |

Exit codes: `0` nothing gating, `1` blocked/flagged at or above `--fail-on`,
`2` usage error, `3` trail unreadable.

### 8.1 What it reports

`Yoke.AIGuard` already writes every guarded LLM call and tool execution to
`.yoke/logs/ai_guard_audit.jsonl`. `yoke audit` turns that into:

- **Counts** by phase (`input` / `output` / `tool_call`) and action
  (`pass` / `flagged` / `blocked`).
- **Findings** for anything `flagged` (`medium`) or `blocked` (`high`).
- **The raw trail** in the artifact.

`pass` entries are counted but never become findings — an audit trail is mostly
evidence that things were fine.

### 8.2 Two things that matter at scale

**`--since`.** A trail accumulates across every local run. Without a window, a
CI report on this repository produced **346 findings from 16 000 entries** —
almost all of it stale test fixtures, not the run under review. Set
`--since` (or `YOKE_AUDIT_SINCE`) to the job's start time.

**`--limit`.** A 300-row step summary is unreadable. The rendered table is
capped at 50 findings by default and says so explicitly
("_Showing 5 of 346 findings_"); the artifact always contains every entry.

---

## 9. `yoke run <workflow>`

Runs a workflow definition end-to-end with no TTY.

```
yoke run <workflow> [--prompt <text>] [--output <path>]
yoke run --list
```

Exit codes: `0` completed, `1` halted (a step declined to continue),
`2` usage error, `3` could not run.

### 9.1 How the engine degrades in CI

The workflow engine was written for an interactive REPL. Once
`Yoke.Interaction.Policy` is installed it degrades without any workflow-specific
code:

| Step | Interactive | In CI |
| :--- | :--- | :--- |
| `task_split` | Asks; may fan out into parallel git worktrees | Policy answers `:deny` → **single task** |
| `branch` | Asks before branching off an unexpected base | Policy answers `:deny` → **halts** with a clear message |

Single-task is the correct behaviour: a CI job has one checkout and no
worktrees to spare. Halting rather than branching is also correct — a runner
should not create branches as a side effect of a review.

### 9.2 A seam gap this closed

`task_split` and `branch` called `Yoke.CLI.QuestionPrompt` **directly**, outside
the seven call sites enumerated in `docs/CI_PLAN.md` §2.1. They are on the
`yoke run` path, so they would have blocked forever in CI. Both now route
through `Yoke.Interaction.ask(:workflow_confirm, ...)`, and
`test/yoke/ci_run_test.exs` asserts they never regress to calling the prompt
directly.

This is worth noting because the original audit was scoped to
`Yoke.Brain.Session` and `Yoke.CLI.Repl`; the workflow steps were missed.
`Yoke.Linter.Interactive` still calls `QuestionPrompt` directly, but it is not
reachable from any CI subcommand.

---

## 10. `yoke rag`

Builds or inspects Ragex code intelligence. **Optional**, and the last Milestone
2 command.

```
yoke rag --index [--strict] [--timeout <ms>]
yoke rag --status
```

| Flag | Meaning |
| :--- | :--- |
| `--index` | Start Ragex and wait for indexing to finish |
| `--status` | Report whether Ragex is running and whether a graph exists |
| `--strict` | Exit `3` when Ragex is unavailable |
| `--timeout <ms>` | Indexing timeout (default 600 000) |

### 10.1 Why it is a separate command

`yoke review` deliberately does **not** start Ragex (§4.2): starting it spawns a
`dllb-server` and may download an embedding model — 2–4 minutes on a cold
runner — for marginal benefit on a diff review. `yoke rag` exists so a
repository that *does* want the graph can build it in a dedicated, cacheable
step:

```yaml
- uses: actions/cache@v4
  with:
    path: |
      .ragex
      .yoke
      !.ragex/**/dllb.instance.json
      !.ragex/**/*.sock
    key: ragex-v2-${{ hashFiles('**/*.ex', '**/*.exs', 'mix.lock') }}
- run: yoke rag --index
```

`.ragex` holds the knowledge graph (`dllb.redb` plus its tantivy search index);
`.yoke` holds the repo config/policy and session checkpoints. Both are keyed on
the sources they describe, so a stale graph is never reused after a code change.

`dllb.instance.json` is runtime metadata (PID and TCP port), not knowledge-graph
data. It and Unix sockets must never be cached between runners. The `ragex-v2`
cache namespace deliberately does not fall back to old `ragex-` archives, which
may contain stale PIDs. The database remains cached.

Every CLI exit, including subcommands, one-shot prompts, usage errors, and
exceptions, stops Ragex instances activated by Yoke before the VM exits.
Pending background startup is cancelled before cleanup and late activations
are rejected, so it cannot recreate the instance file during shutdown.
Owned daemons are stopped and their instance metadata removed; borrowed
daemons are only disconnected, and unrelated instances are left alone.
Uncatchable termination such as `SIGKILL` can still leave runtime metadata,
which is another reason it must not enter the cache.

### 10.1.1 `dllb-server` is not in the dependency tree

Ragex's `:per_project` store backend spawns a **`dllb-server`** OS process
against `<repo>/.ragex/dllb.redb`. That binary is a Rust executable, not an
Elixir dependency, so it is absent from every fresh machine — including every
GitHub Actions runner. Without it, Ragex logs:

```
Failed to initialize per-project dllb instance for <dir>: :dllb_binary_not_found
Per-project Dllb startup notice: :dllb_binary_not_found
```

and silently degrades to the ETS backend. That is a *degradation, not an
error*: the run still succeeds, it just has no knowledge graph. `action.yml`
installs the binary and both workflow files do the same for the dev tree:

```yaml
- name: Install dllb-server
  run: |
    ./scripts/install-dllb.sh
    echo "$HOME/.local/bin" >> "$GITHUB_PATH"
```

`scripts/install-dllb.sh` downloads the latest release tarball (or a pinned
release via `DLLB_VERSION`, e.g. `v1.3.0`), verifies its SHA-256 against the
release's `SHA256SUMS` **before** making it executable, and installs to
`~/.local/bin` without `sudo`. It never fails the job on its own — pass
`DLLB_REQUIRED=1` to opt into that.

> **Two separate lookups, one binary.** `~/.local/bin` is on `PATH`, but Ragex's
> `find_dllb_binary/0` searches `PATH` via `System.find_executable/1`, which
> does **not** consult `$GITHUB_PATH` updates made earlier in the same job in
> every case, and does not know about `~/.local/bin` when it is not on `PATH`.
> `Yoke.Config.CI.install_dllb_binary/0` therefore resolves the path explicitly
> and exports `:ragex, :dllb_server_bin` + `DLLB_SERVER_BIN` before the review
> starts. If you see `:dllb_binary_not_found` despite the install step passing,
> check that export first.

### 10.2 Failure is not fatal

Ragex is an **enhancement, not a dependency**. If it cannot start (no
`dllb-server`, no model, no network), `yoke rag` reports why and exits `0` — a
review that would merely have been slower must not fail because an optional
accelerator was unavailable. `--strict` opts into failing instead.

---

## 10.5 `yoke report`

Uploads a completed run's artifact to a Yoke Cloud endpoint. **Optional**, and
entirely fail-open: the cloud is a sink, never a dependency.

```
yoke report --upload [--endpoint <url>] [--token <t>] [--artifact <path>]
```

| Flag | Meaning |
| :--- | :--- |
| `--upload` | Perform the upload. Without it the command only validates the artifact |
| `--endpoint <url>` | Cloud base URL. Defaults to `YOKE_CLOUD_ENDPOINT` |
| `--token <t>` | API token. Defaults to `YOKE_CLOUD_TOKEN` |
| `--artifact <path>` | Artifact to upload (default `$RUNNER_TEMP/yoke-review.json`) |

Exit codes: `0` uploaded or deliberately skipped, `2` usage error, `3` the
artifact was missing or unreadable.

### 10.5.1 A failed upload never fails the build

A network failure, a rejected token, or an unreachable endpoint prints a
warning and exits `0`. A review that ran correctly must not go red because a
dashboard is down — that is the same fail-open principle as §4.2, applied to the
cloud sink. Only a missing or malformed *artifact* exits `3`, because that is a
local problem the operator can fix.

### 10.5.2 What is uploaded

The artifact `Yoke.CI.Artifact` already writes: identity (base/head SHAs, PR
number, repository, branch), the findings, the run metrics, and the transcript.
The transcript has already passed `Yoke.AIGuard` in `:enforce` mode before it
reached the artifact, so a secret that trips a pattern is uploaded as a
redaction record rather than as content.

### 10.5.3 Baseline suppression

With a cloud endpoint configured, `yoke review` also fetches a **baseline**: the
findings this organisation has consistently ignored on this branch. Those are
removed before the report is built, so they are not annotated, do not appear in
the step summary, and do not gate.

Three properties keep this safe:

* **Fail-open.** An unreachable service, a rejected token, or a malformed
  response yields an empty baseline. The review then reports everything it
  found, exactly as it did before the feature existed. A dashboard outage
  never changes what a review says.
* **Severity-bounded.** A baseline entry may only hide a finding at or below
  its own severity. A stale `low` entry cannot silence a new `high` finding
  that happens to share a title.
* **Auditable.** Suppressed findings are written to the artifact under
  `suppressed`, each with its location, severity, and the reason. A reviewer
  that silently drops findings is indistinguishable from one that missed them.

Pass `--no-baseline` to ignore the baseline and report every finding. This is
the right flag for a first review of a new repository, and for debugging why a
finding you expected did not appear.

Matching is on `{file, normalised title}` rather than on line number, because
lines move. Titles are lowercased, stripped of backticks and punctuation, and
whitespace-collapsed, so cosmetic prompt drift does not defeat the match.

### 10.5.4 How a pattern earns suppression

`Yoke.Cloud.Scoring` derives the baseline from observed outcomes rather than
from hand-maintained configuration. For each pattern it counts how often
matching findings were acted on versus ignored, then computes Laplace-smoothed
precision:

```
score = (acted_on + 1) / (acted_on + ignored + 2)
```

| Decision | Requires |
| :--- | :--- |
| Promote to a mandatory check | `>= 3` decisive observations and score `>= 0.6` |
| Suppress | `>= 5` decisive observations and score `<= 0.2` |
| Observe | Anything else |

Two asymmetries are deliberate:

* **Suppression needs more evidence than promotion.** Hiding a real finding is
  worse than repeating a noisy one, so the bar is five observations rather than
  three.
* **Smoothing prevents single-observation conclusions.** One acted-on finding
  scores 0.67, which clears the score bar but not the occurrence bar. Without
  smoothing it would score 1.0 and look conclusive.

`pending` findings and endorsements are excluded from both numerator and
denominator. An open pull request has not answered the question, and praise is
not a claim that can be wrong.

Every decision carries the counts that produced it, so the dashboard can explain
why a finding disappeared instead of silently omitting it.

### 10.5.5 Bidirectional Yoke Cloud sync

When `YOKE_CLOUD_ENDPOINT` and `YOKE_CLOUD_TOKEN` are configured (either via
environment variables or `action.yml` inputs), `yoke` and Yoke Cloud stay in
sync automatically in both directions — with every cloud call remaining
optional and fail-open:

* **Org policy (`GET /v1/policies`)** — `yoke review` fetches your
  organisation's policy before running. When unfrozen, org settings act as
  defaults that local `.yoke/policy.json` can refine; when frozen in Yoke
  Cloud, the org policy overrides local settings.
* **Promoted patterns (`GET /v1/patterns`)** — patterns promoted in Yoke Cloud
  (manually or by positive evidence) are injected into the review prompt as
  organisation mandatory checks alongside `.yoke/review_patterns.md`.
* **Automatic run upload (`POST /v1/runs`)** — the GitHub Action automatically
  runs `yoke report --upload` after `yoke review` when `cloud-upload: 'true'`
  (the default) and `YOKE_CLOUD_ENDPOINT` is set.
* **Audit & fix feedback (`POST /v1/audit`, `POST /v1/feedback`)** —
  `yoke audit` automatically uploads AI Guard audit events, and
  `yoke fix --from-review` reports applied finding patches as `acted_on`
  feedback.
* **One-click workflow bootstrap** — once the Yoke GitHub App is installed and
  the organisation has an active paid plan or Unlimited Access, Yoke Cloud's
  **Setup Workflows PR** button opens a PR adding
  `.github/workflows/yoke-review.yml`, `.github/workflows/yoke-remediate.yml`,
  and `.github/workflows/yoke-audit.yml` pre-configured for your instance.

---

## 11. The Action

`action.yml` is a composite action. Inputs:

`command`, `base`, `head`, `pr`, `provider`, `model`, `endpoint`, `fail-on`,
`format`, `max-cost`, `max-diff-bytes`, `dry-run`, `elixir-plugins`, `post`,
`with-ragex`, `dllb-version`, `upload`, `artifact-name`, `yoke-version`,
`build-from-source`, `elixir-version`, `otp-version`, `cloud-endpoint`,
`cloud-token`, `cloud-upload`, `skip-on-fork`.

Outputs: `findings-count`, `max-severity`, `run-uid`, `report-path`, `skipped`.

`scripts/install.sh` downloads the pinned escript and **verifies its SHA-256
before making it executable**, so a corrupted or tampered download can never
run. It never uses `sudo`.

`scripts/install-dllb.sh` does the same for `dllb-server` (§10.1.1), and is
skipped entirely when `dllb-version: skip` is set.

### Binary download caching

The action caches only `~/.local/bin/yoke` and `~/.local/bin/dllb-server`.
An exact cache hit skips the installer, including the latest-release API
lookup. Both the ordinary CI and Ragex CI workflows also cache dllb.

Keys include the operating system, architecture, installer hash, and release
tag; yoke keys additionally include the OTP and Elixir versions. Unpinned
versions use a daily UTC bucket, refreshing the latest release on the first
cache miss each day. Pin `yoke-version` or `dllb-version` to reuse the same
release across days. There is no fallback to a different version or day.
Source-built yoke never uses the downloaded-release cache.

On cache misses, installers retry transient download failures up to three
times, with bounded connection, request, and retry timeouts. Downloaded bytes
are still checksum-verified before installation. Failed dllb release lookups
remain non-fatal unless `DLLB_REQUIRED=1` is set.

### Superseded change requests

When a review finishes with no actionable findings, Yoke submits a GitHub
`APPROVE` review (turning any prior `CHANGES_REQUESTED` verdict into
`APPROVED`) and dismisses older `CHANGES_REQUESTED` reviews from the same
GitHub reviewer identity. If GitHub refuses formal approval (for example, on
your own pull request or when GitHub Actions is not permitted to approve pull
requests), Yoke falls back to a `COMMENT` review and still dismisses its older
`CHANGES_REQUESTED` reviews.
This includes a completed, non-empty model response with no structured
findings payload: Yoke treats that response as zero issues and proceeds
through the same clean-review posting and dismissal path. Blank responses,
malformed payloads, truncated or filtered output, and API failures remain
errors and do not clear previous change requests.
New reviews carry a hidden Yoke identifier; the previous generated
heading/verdict/summary format is recognized for existing reviews.

Other reviewers' requests and unrelated reviews are left untouched, as are
newer concurrent reviews. A successful job under `fail-on: never` does not
trigger dismissal while actionable findings remain. Yoke checks the pinned
PR identity again before each dismissal, and listing or dismissal failures
are reported as posting errors. The token needs `pull-requests: write`;
repository rules restricting review dismissal may still deny the operation.

---

### 11.1 `:exla` on CI runners — native dependency compatibility

`exla` downloads a prebuilt XLA binary chosen by `XLA_TARGET`, then compiles
**its own** NIF from source. EXLA 1.0.0 uses Fine's `Decoder<T>::decode` API,
but its `~> 0.1` dependency requirement also accepts Fine 0.2.0. Fine 0.2
introduced a breaking change requiring `Decoder<T>::try_decode` instead.
Combining those versions fails on a cold native build:

```
deps/fine/c_include/fine.hpp:479: error: 'try_decode' is not a member of
  'fine::Decoder<xla::Shape>'
```

This is an EXLA/Fine API incompatibility, not a GCC or OTP incompatibility,
and installing more build tools does not fix it. A cached `libexla.so` can
hide the problem until a dependency update or cache eviction triggers a rebuild.

`mix.exs` constrains Fine to `~> 0.1.6` alongside EXLA in `embeddings_deps/0`,
and `mix.lock` locks Fine 0.1.6. The three-component requirement excludes 0.2,
including during `mix deps.update --all`. Remove or revise this constraint
only after upgrading EXLA to a version supporting Fine's new decoder API.
Fine remains excluded from the escript and default test dependency trees.

Ordinary `mix test` omits the optional Bumblebee/Nx/EXLA/Image group completely;
it boots Yoke and Ragex without CUDA/NCCL and without loading EXLA. Both config
files honor the build-time `:yoke, :embeddings_enabled` setting. Selecting
`Nx.BinaryBackend` or empty EXLA clients alone cannot prevent EXLA application
startup, and changing an environment variable cannot repair an existing CUDA NIF.

`YOKE_EMBEDDINGS=true mix test` opts back into native integration testing.
Its artifacts are isolated in `_build/test_native`, honoring `MIX_BUILD_ROOT`,
so alternating modes cannot reuse a stale native-enabled `.app` file.
Dev/prod builds retain the native group by default; escript builds always
exclude it. Native-enabled jobs in the CI, Ragex CI, and release workflows set
`XLA_TARGET=cpu` to select the
CPU-only XLA archive and `EXLA_CPU_ONLY=true` to skip CUDA detection during
the NIF build. `EXLA_TARGET` and `EXLA_BUILD` are not supported settings.
Native builds must work without a warm cache; caches are an optimization,
not a compatibility workaround. The headless job asserts EXLA is absent on
the default test boot path. The linters job separately forces an EXLA source
rebuild and runs a CPU JIT smoke test, so native coverage is retained without
making every unit-test run depend on this stack.

#### OTP matrix and native caches

The matrix remains OTP 29 only. The earlier `try_decode` failure on an OTP 28
cold build was caused by the same Fine API mismatch, not evidence that OTP 28
cannot build EXLA. Expanding supported OTP versions is a separate change.

The CI deps cache key includes the OTP version
(`-mix-otp<version>-`) in **both** `key` and `restore-keys`. Without that, a
matrix entry restores another entry's cache and loads a NIF built for a
different ERTS — which fails with `bad_lib: needs erts-14.0 or newer`.

## 12. Verifying headlessly

The exit test for the seams is that nothing hangs and nothing emits ANSI:

```bash
# No TTY, no hang, no escape bytes on stdout.
echo "" | MIX_ENV=prod yoke "hello"

# A review against a real commit range, with stdin closed.
MIX_ENV=prod yoke review --base <sha> --head <sha> </dev/null
```

### 12.1 Testing convention: declare your output mode

Because `Yoke.CLI.Formatter`'s colour helpers now return `""` when output is
not a terminal, **any test that asserts on ANSI output must pin the mode**:

```elixir
setup do
  prior = Application.get_env(:yoke, :output_mode)
  Application.put_env(:yoke, :output_mode, :tty)

  on_exit(fn ->
    if prior == nil,
      do: Application.delete_env(:yoke, :output_mode),
      else: Application.put_env(:yoke, :output_mode, prior)
  end)

  :ok
end
```

`MIX_ENV=test` is treated as non-TTY by `Yoke.CLI.Output.detect_mode/0`, so
without this pin the assertions see plain text. Modules that follow this
convention today: `formatter_test.exs`, `spinner_test.exs`,
`log_formatter_test.exs`, `question_prompt_test.exs`, `hands_executor_test.exs`.

This is deliberate: it forces every test to say *which* rendering it is
asserting, instead of silently depending on whether the suite happens to run
in CI.

### 12.2 One width algorithm

`Yoke.CLI.Output.display_width/1` is the single implementation of
ANSI-aware display width; `Yoke.CLI.Formatter.display_width/1` delegates to
it. Do not reintroduce a second copy — an earlier draft had `Formatter`
delegate *to* `Output` while `Output` delegated back to `Formatter` in `:tty`
mode, which recursed infinitely and hung the suite.

### 12.3 Escript startup logs

An escript archive starts the dependency tree (`:ragex`, `:dllb`) before
`config/runtime.exs` is evaluated and before `Yoke.CLI.Main.main/1` runs, so
~15 startup lines were emitted raw — timestamps and `[info]` tags included —
ahead of the command's own output.

**Fixed** by baking the formatter into the archive's `:logger` app env at build
time, in `config/config.exs`:

```elixir
if config_env() == :escript do
  config :logger, default_handler: [formatter: {Yoke.CLI.LogFormatter, %{}}]
end
```

Runtime installation (in `runtime.exs` or `main/0`) cannot work for an escript,
because by then the dependencies have already logged. The config must be
present in the archive itself.

Two related fixes in the same area:

* `config/runtime.exs` configured `:exla` unconditionally, but `mix.exs`
  excludes that dep under `MIX_ENV=escript` — every escript boot printed
  *"Please ensure :exla exists or remove the configuration"*. Now guarded by
  `config_env() != :escript`.
* `escript: [app: :yoke]` made the archive start the application before
  `main/0` could install anything. Removed; `main/0` starts it explicitly.

### 12.4 Golden-file review tests

`test/yoke/golden_review_test.exs` pins the rendered output of the review
sinks over **5 real pull requests**. The fixtures are genuine merge commits
from a sibling checkout (`../muex` by default, or `YOKE_GOLDEN_REPO`), with
base/head SHAs pinned so they stay stable as that repository grows.

Each PR captures two artefacts under `test/support/golden/`:

| File | Contents |
| :--- | :--- |
| `<label>.report.golden` | The rendered step-summary Markdown |
| `<label>.annotations.golden` | The GitHub workflow commands |

Only run UIDs and timestamps are normalised away; everything else — ordering,
wording, escaping, severity→level mapping — must match byte for byte.

```bash
# Run them
mix test test/yoke/golden_review_test.exs

# Regenerate after an intentional change — review the diff before committing
YOKE_UPDATE_GOLDEN=1 mix test test/yoke/golden_review_test.exs
```

The tests **skip rather than fail** when the sibling checkout is absent, so a
fresh clone stays green. To verify they actually catch regressions, tamper with
a `.golden` file and confirm the test fails.

---

## 13. Further reading

* [`CI_PLAN.md`](CI_PLAN.md) — the design record and full roadmap.
* [`ARCHITECTURE.md`](ARCHITECTURE.md) — Brain/Hands/Plugins overview.
* [`TROUBLESHOOTING.md`](TROUBLESHOOTING.md) — common failures.

### 1.4 Sinks emitted by `yoke review`

`yoke review` writes all three sinks on a successful run:

| Sink | Destination | Content |
| :--- | :--- | :--- |
| Step summary | `$GITHUB_STEP_SUMMARY` | Markdown verdict and findings table |
| Annotations | stdout | `::error file=...,line=...::` workflow commands, one per issue |
| Artifact | `$RUNNER_TEMP/yoke-review.json` | Full JSON record of the run |

Annotations are suppressed for `--format json`, whose consumer parses stdout as a
single JSON document; the artifact notice is redirected to stderr in that case.
Endorsements are never annotated -- an annotation is a call to action, and an
endorsement is not one.

`yoke review --dry-run` resolves the review context and reports the diff size,
the changed-file count, and the effective `max_diff_bytes` cap without spending a
model call. It warns when the diff exceeds the cap, which is the failure the real
run would hit.
