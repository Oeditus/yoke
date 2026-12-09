# Cure Language Support in Yoke

Yoke provides first-class support for the [Cure](https://cure-lang.org) dependently-typed BEAM language, combining Cure's bare-MetaAST representation with the `cure` compiler toolchain.

## Phase 1: Detection, Good Practices, Environment & Doctor

### Language Detection & Good Practices (`Yoke.Practices`)
- **Detection**: Workspaces containing `Cure.toml`, legacy `cure.json`, or `*.cure` files are automatically detected as `"cure"` projects.
- **Default Good Practices (Cure v0.40.0)**: Baseline Cure practices emphasize:
  - Standard Cure layout (`Cure.toml`, `lib/`, `proofs/`, `test/`, `bench/`), with `proofs/` as a first-class source-root tier (`[project] proof_paths = ["proofs"]`, `cure migrate --proofs`) and `[entry]` for runnable apps.
  - Proof-first development (`proof` containers, inline `proof name : lhs == rhs` declarations, `proof chain`, type-level custom/built-in infix operators `++`/`<>`/`|>` and list literals inside `Equivalent(...)`/indexed ADTs/`typealias`, `with <scrut> proof <name>` convoy pattern, and refinement/dependent types).
  - Cure v0.40.0 ergonomics sugar: operator placeholder lambdas (`_ != ""`, `_ * 2`, `_ + _`), expanded `^x` pin patterns (top-level & nested across primitives, `String`, and `Equatable`), grouped `use Std.{...}`, bare `Unit` block statements, `const`/`local const`, tuple & ADT parameter destructuring, tuple literal patterns, `matches(expr, Pat)`, and container-first `Std.Map`/`Std.Set`/`Std.NonEmpty`.
  - Clear `Std.*` vs `Trusted.*` boundary (93 canonical stdlib modules: 86 `Std.*` + 7 `Trusted.*`) and zero unproved assumptions in production modules (`cure audit trust <Module>` / `cure audit trust --check`).
  - Idiomatic pipe operator `|>` usage (including piping into bare qualified names and `match`).
  - Exhaustive pattern matching and explicit `fsm` modeling.
  - Compiler Tips (`H001`–`H019`): read non-fatal `:hint` tips from `cure check` / `cure compile --hints` / `cure run --hints`, inspect with `cure explain <H0xx>`, and suppress intentional exceptions with `@allow(:H0xx)` / `@allow(:rule_name)` / `@allow(:tips)`.
  - Verification via `cure check` (multi-file), project-wide `cure compile`, `cure test --doctests`, `cure fmt --check` (fail-closed algebra formatter), `cure verify --strict` (kernel-replayable `.cureproof` verification), `cure doctor`, and `cure explain <Eddd|H0xx>`.
  - Strict tool-first discipline: use `cure_eval`, native `cure mcp` tools (`mcp_cure_*`), `cure` CLI, and Ragex MetaAST tools instead of ad-hoc `python`/`python3` scratch scripts. All Cure-specific tools (`cure_eval`, `mcp_cure_*`, `cure_*`) are allowed by default without interactive confirmation prompts (explicit `"deny"` policies and workspace sandboxing still apply).
- **Dynamic Workspace Introspection (`Yoke.Practices.detect_cure_layout/1`)**: Inspects `Cure.toml` (with legacy `cure.json` fallback) for project name, edition, version, `source_paths`, `proof_paths`, `proofs/` directory, `cure` CLI availability, and existing `proof`/`fsm` footprint to enrich the LLM prompt preamble automatically.

### Environment & Diagnostics
- **`Yoke.Hands.Environment`**: Preserves `CURE_HOME` and `CURE_ESCRIPT` in scrubbed subprocess environments so `cure` invocations and `Ragex.Cure.Loader` always find the user's Cure installation.
- **`Yoke.CLI.Doctor`**: Automatically adds a **Cure Toolchain** diagnostic check in Cure workspaces, reporting `cure` executable/version, `Cure.toml` (or legacy `cure.json`) presence, `proofs/` root, and `Ragex.Cure.Loader` availability.

## Phase 2: Bare-MetaAST Engine & Write-Time Validation

### In-Process Bare-MetaAST Interface (`Yoke.Cure.AST`)
Cure's native AST is already bare MetaAST 3-tuples (`{type, meta, children}`). `Yoke.Cure.AST` safely loads the Cure compiler beams via `Ragex.Cure.Loader.ensure_loaded/0` (never clobbering host modules) and exposes:
- `parse/1`, `parse_file/1`, and `unparse/1` via `Metastatic.Adapters.Cure`.
- `validate_syntax/2` with line/column diagnostics via `Ragex.Editor.Validators.Cure`.
- `walk/3` (pre-order accumulator traversal) and `transform/2` (bottom-up AST rewriting).
- `line_of/1`, `column_of/1`, and `summarize/1` (extracting modules, `proof` containers, `fsm` containers, functions, `|>` pipe calls, and `proof chain` blocks).

### Write-Time Syntax Guard & Auto-Check (`Yoke.Plugin.DefaultTools`)
- Both `write_file/1` and `replace_file/1` validate `.cure` edits in-process via `Yoke.Cure.AST.validate_syntax/2` before writing to disk, catching syntax errors immediately with exact line/column feedback.
- When `"auto_check_on_write": true` is enabled under `"cure"` in `.yoke/config.json`, `write_file/1` and `replace_file/1` automatically run `cure check` on the saved `.cure` file and append non-blocking type/proof errors (enriched with `cure explain`) and `H001`–`H019` compiler tips directly to the tool output.

## Phase 3: Proof & Pipe `|>` MetaAST Checks + Deterministic Auto-Fixer

### Configuration (`Yoke.Cure.Config`)
Configure Cure rules in `.yoke/config.json` under `"cure"`:

```json
{
  "cure": {
    "enforce_pipes": true,
    "pipe_min_depth": 2,
    "enforce_proofs": "warn",
    "forbid_assumptions": true,
    "enable_tips": true,
    "auto_check_on_write": false,
    "auto_explain_errors": true,
    "auto_mcp": true
  }
}
```

### Proof Enforcement (`Yoke.Cure.Checks.Proofs`)
- `cure.proof.unproved_assumption` (`high`): flags proof-escape hatches (`assume`, `sorry`, `admit`, `trust_me`, `axiom`) in non-test code.
- `cure.proof.unguarded_partial_op` (`medium`/`high`): flags division/modulo and partial list calls (`head`, `tail`, `at`, `nth`, `get!`) on bare unrefined parameters when no refinement type or `proof` witness is present.
- `cure.proof.missing_companion_proof` (`low`/`medium`): advises adding a companion `proof <Module>Props` container when a module defines public functions with zero proof witnesses.

### Pipe `|>` Enforcement & Auto-Fixer (`Yoke.Cure.Checks.Pipes`)
- `cure.pipe.nested_calls` (`medium`): flags non-pipe nested function calls of depth `>= pipe_min_depth` (skipping uppercase constructors like `Ok(Some(x))`).
- `cure.pipe.nested_pipe_head` (`low`): flags pipelines starting with a nested call (`f(x) |> g()`).
- `cure.pipe.single_use_bindings` (`low`): flags sequential single-use intermediate bindings that collapse into a `|>` chain.
- **Deterministic Auto-Fixer (`Pipes.rewrite_pipes/2` & `Yoke.Linter.Fixer`)**: uses Cure's `Cure.MetaAST.SourceInfo` byte spans to surgically rewrite nested call chains (`cure.pipe.nested_calls` / `H002`) into `|>` pipelines while preserving surrounding comments and formatting. Wired directly into `Yoke.Linter.Fixer` alongside mechanical `cure fmt` formatting fixes for `cure_fmt` findings.

### In-Process Compiler Tips (`Yoke.Cure.Checks.Tips`)
- Invokes Cure v0.40.0's `Cure.Compiler.Tips.analyze/2` directly inside the BEAM (zero subprocess overhead) when `enable_tips: true` (default) and converts `H001`–`H019` hints into `cure.tip.H0xx` (`:low` severity) findings.
- Automatically deduplicates `H002` when `Yoke.Cure.Checks.Pipes` already reported a pipe finding on the same line, and fails open (`[]`) if an older Cure binary without `Cure.Compiler.Tips` is installed.

## Phase 4: Tiered Cure Compiler, Linter, `cure explain` Enrichment & CI Lint

### Tiered Compiler Wrapper (`Yoke.Cure.Compiler`)
- Wraps `cure check` (single or multi-file, with optional `tips: false` for `--no-tips`), `cure compile` (project-wide with no target, or targeted, with optional `hints: true` for `--hints`), `cure fmt --check` (with optional `:mode` for `:safe`, `:aggressive`, `:ast`), `cure test --doctests`, `cure verify --strict`, `cure audit trust <Module>` (with `:path`, `:format`, `:strict`, `:target`), `cure audit trust --check`, `cure migrate --proofs` (with `:dry_run`), `cure doctor`, `cure fix`, and `cure explain <Eddd|H0xx>`.
- **Automatic `cure explain <Eddd>` enrichment**, **`H001`–`H019` tip-code extraction**, and **proof-assistant nudges**: whenever a Cure compiler invocation fails with error codes (`E001`–`E999`), Yoke automatically appends the corresponding `cure explain` rationale (up to 3 unique codes) so the agent fixes dependent-type/proof errors on the first pass. When output contains open proof holes (`?goal`, `unsolved goal`) or tactic failures, Yoke also appends a hint nudging the agent to `mcp_cure_get_proof_state` and `mcp_cure_try_tactic`. `extract_tip_codes/1` extracts compiler tip codes (`H001`–`H019`), and `explain/2` works for both `Eddd` and `H0xx` codes.

### Interactive Linter (`Yoke.Linter` & `Yoke.Linter.Parser`)
- Adds `cure` (composite), `cure_ast` (in-process bare MetaAST + `H001`–`H019` tips), `cure_check`, `cure_fmt`, `cure_trust`, `cure_trust_check` (`cure audit trust --check`), `cure_verify`, `cure_fix`, and `cure_migrate_proofs` (`cure migrate --proofs --dry-run`).
- `/linter all` automatically selects the Cure toolset (`cure_ast`, `cure_check`, `cure_fmt`, `cure_trust`) in Cure projects.
- `Yoke.Linter.Parser` parses `.cure` diagnostics from both MetaAST checks and `cure` compiler output.

### Headless CI Linting (`Yoke.CI.Lint` & `Yoke.CI.Lint.Parser`)
- `yoke lint` automatically selects `["cure_ast", "cure_fmt", "cure_check", "cure_trust", "cure_verify"]` in Cure workspaces (`cure.json` / `*.cure` without `mix.exs`).
- Normalizes Cure diagnostics into the shared CI finding schema for GitHub annotations, step summaries, and artifacts.

## Phase 5: `cure mcp`, Cure Plugins, Audit Profile & `cure_eval`

### First-Class `cure mcp` Server (`Yoke.MCP.ServerManager`)
- `ServerManager.start_cure_mcp/1` registers the native `cure mcp` server over stdio for live compiler-backed Cure tools (`mcp_cure_compile_cure`, `mcp_cure_parse_cure`, `mcp_cure_type_check_cure`, `mcp_cure_validate_syntax`, `mcp_cure_get_syntax_help`, `mcp_cure_get_stdlib_docs`, `mcp_cure_get_proof_state`, `mcp_cure_try_tactic`).
- `ServerManager.maybe_auto_start_cure_mcp/2` is automatically triggered on `ServerManager` startup in Cure workspaces when `auto_mcp: true` (default) and `cure` is available.
- All Cure-specific tools (`cure_eval`, `mcp_cure_*`, `cure_*`, `cure`) are allowed by default in `Yoke.Brain.Session.tool_permitted?/3` (mirroring `ragex_tool?/1`) and treated as standard tools in `Yoke.Brain.AgentLoop`.

### Cure Review & Audit Plugins (`Yoke.CurePlugins`)
- Mirrors `Yoke.ElixirPlugins` for Cure diffs in `Yoke.PRReview` and `Yoke.Audit` (opt-out via `cure_plugins: false`, `YOKE_CURE_PLUGINS=false`, or `"cure_plugins": false` in `.yoke/config.json`).
- Runs `cure_ast` (including in-process `H001`–`H019` tips), multi-file `cure_check` (single `cure check <files...>` invocation), `cure_fmt`, and `cure_trust` (automatically adding `cure audit trust --check` when `Trusted.*` modules/files are touched).
- Computes **proof-coverage & tip metrics** (`modules`, `proofs`, `inline_proofs`, `proof_to_module_ratio`, `proof_chains`, `fsms`, `pipe_calls`, `tips`).

### Cure Audit Profile (`Yoke.Audit.Profiles`)
- Registers the `"cure"` profile (`lib/**/*.cure`, `proofs/**/*.cure`, `src/**/*.cure`, `test/**/*_test.cure`, sibling `:cure` test path mapping, `Cure.lock` / `cure.lock`, and `Cure.toml` / `cure.json` quality gates).

### Agent Ergonomics (`Yoke.Plugin.DefaultTools`)
- Adds the `cure_eval` tool (`mode: "check"`, `"run"`, or `"explain"`, optional `hints` boolean for `--hints` / `--no-tips`) to verify Cure type signatures, proof tactics, and snippets in an isolated temporary `.cure` file, or look up `Eddd`/`H0xx` diagnostic explanations directly without shelling out to `bash`. Allowed by default without confirmation prompts.

### Built-In `"cure"` Workflow (`Yoke.Workflow`)
- Bundles a `"cure"` workflow definition alongside `"elixir"` in `Yoke.Workflow.Definition`: branch (`yoke/cure/...`) → task summary → non-clashing parallel task split → companion proofs + tests/doctests (`cure test --doctests`) + docs → Cure verification gate (`cure fmt --check`, `cure check`, `cure verify --strict`) → commit.




