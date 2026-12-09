# Yoke 0.36.0: Dependently-Typed Development at Full BEAM Speed

**2026-12-09**

Writing dependently-typed code with an AI coding assistant usually feels like watching someone play chess through a keyhole. The model writes a file, shells out to a compiler, gets a terse error, guesses a fix, writes a throwaway Python script to mangle the syntax, and asks you to click "Allow" twelve times along the way.

**Yoke 0.36.0** tears the keyhole open. Built hand-in-hand with **Cure v0.40.0**, **Metastatic 0.48.0**, and **Ragex 0.49.0**, this release turns Yoke into a native, zero-friction, proof-aware partner for Cure development—while also shipping `/btw` side-questions, smarter loop protection, and cleaner PR reviews for every language Yoke supports.

---

## Zero-Friction Cure Tools, Allowed by Default

In Cure workspaces, Yoke already auto-starts Cure's native `cure mcp` server alongside Ragex. Until now, though, every call to `cure_eval` or `mcp_cure_try_tactic` in `ask_confirm` mode paused to ask for permission—and a string of normal type-check failures during proof exploration could trip the non-standard-tool circuit breaker.

In **0.36.0**, every Cure-specific tool (`cure_eval`, `mcp_cure_*`, `cure_*`, `cure`) is **allowed by default** and treated as a first-class standard tool, right alongside Ragex:

- `mcp_cure_parse_cure`, `mcp_cure_type_check_cure`, `mcp_cure_compile_cure`, `mcp_cure_validate_syntax`
- `mcp_cure_get_proof_state`, `mcp_cure_try_tactic`, `mcp_cure_get_syntax_help`, `mcp_cure_get_stdlib_docs`
- `cure_eval` — now supporting `mode: "check"`, `mode: "run"`, **and `mode: "explain"`** for instant, zero-roundtrip lookups of any `Eddd` error or `H001`–`H019` tip without touching `bash`.

Explicit `"deny"` policies and workspace sandboxing are still strictly enforced—you keep full control without the modal fatigue.

---

## Fluent in Cure v0.40.0

Cure v0.40.0 was a massive leap in ergonomics and expressive power, and Yoke 0.36.0 speaks it natively:

- **Type-level infix operators & list literals**: Yoke knows that `(xs ++ ys) ++ zs`, `<>`, `|>`, and `[] ++ xs` work directly inside `Equivalent(...)`, indexed ADT constructors, and `typealias` definitions—no more awkward prefix `Std.List.append/2` fallbacks.
- **Expanded `^x` pin patterns**: Top-level and nested inside tuples, lists, records, and ADTs across primitives, `String`, and all `Equatable` types.
- **Ergonomics sugar everywhere**: Operator placeholder lambdas (`filter(xs, _ != "")`, `foldl(xs, 0, _ + _)`), piping into bare qualified names (`xs |> Std.List.length`) and `match`, container-first `Std.Map`/`Std.Set`/`Std.NonEmpty`, grouped `use Std.{Io, String, List, Map}`, bare `Unit` statements, `const`/`local const`, tuple and ADT parameter destructuring, `matches(expr, Pat)`, and inline `proof name : lhs == rhs` declarations.
- **First-class `proofs/` tier**: `Cure.toml` (`[project] proof_paths`), `Cure.lock`, `/doctor` checks, audit profiles, and `cure migrate --proofs` are all understood out of the box.

---

## In-Process Compiler Tips (`H001`–`H019`) & Write-Time Auto-Check

Cure v0.40.0 ships 19 distinct, `cure explain`-able compiler tips (`H001`–`H019`) that nudge verbose code toward idiomatic Cure sugar and `Std.*`/`Trusted.*` helpers.

Yoke 0.36.0 doesn't wait for a subprocess to see them:

- **`Yoke.Cure.Checks.Tips`** runs `Cure.Compiler.Tips.analyze/2` **directly inside the BEAM** via `Ragex.Cure.Loader`—zero subprocess startup, deduplicated against Yoke's own pipe checks on `H002`, and configurable via `"enable_tips"` in `.yoke/config.json`.
- **`auto_check_on_write`**: Flip `"auto_check_on_write": true` under `"cure"` in `.yoke/config.json`, and every `write_file` / `replace_file` on a `.cure` file automatically runs `cure check` and appends non-blocking type/proof errors (enriched with `cure explain`) plus `H001`–`H019` tips right into the tool response.
- **Mechanical Cure fixes in `/fix`**: `Yoke.Linter.Fixer` now mechanically rewrites nested call chains (`cure.pipe.nested_calls` / `H002`) into `|>` pipelines using exact MetaAST byte spans and formats `cure_fmt` findings with Cure's fail-closed algebra formatter.
- **Proof-assistant nudges**: Whenever compiler output mentions an open proof hole (`?goal`, `unsolved goal`) or a failing tactic, Yoke automatically nudges the agent straight to `mcp_cure_get_proof_state` and `mcp_cure_try_tactic` instead of guessing blind edits.

---

## A First-Class `"cure"` Workflow & Faster PR Reviews

Running `run_workflow` with `"cure"` now walks a Cure feature from branch to commit with real verification gates at every step:

1. Branch off `main`/`master` (`yoke/cure/...`)
2. Summarize the task & propose a non-clashing parallel split
3. Implement with companion proofs (in `proofs/` or inline `proof name : lhs == rhs`), doctests, and `##`/`###` documentation—verified by `cure test --doctests`
4. Gate on `cure fmt --check`, `cure check`, and `cure verify --strict`
5. Produce a clean, comprehensive commit

Meanwhile, `Yoke.CurePlugins` now batches all changed `.cure` files into a **single multi-file `cure check`** invocation, automatically triggers `cure audit trust --check` whenever `Trusted.*` modules or files are touched, and reports **inline proofs** and **compiler tips** alongside proof-to-module ratios in PR reviews and audits. And `/linter` gains `cure_trust_check` and `cure_migrate_proofs` shortcuts right at your fingertips.

---

## Also in 0.36.0

- **`/btw` in the REPL**: Need to ask a quick side question without polluting your active task context? Just prefix it with `/btw` and keep your main thread laser-focused.
- **No more ad-hoc Python scratch loops**: Yoke's agent loop now detects repeating `/tmp/*.py` and `python3 -c` churn and redirects the model back to structured workspace, Ragex MetaAST, and native language tools.
- **Configurable paste-collapse thresholds**: Tune how large pasted blocks collapse in the terminal editor.
- **Cleaner GitHub reviews & symlink-safe `cure` discovery**: Yoke never submits "request changes" on self-authored PRs, and resolves symlinked `cure` paths before invoking Erlang's escript archive loader.

---

## Upgrade & Try It Out

Update your Yoke checkout, make sure `cure` v0.40.0 is on your `PATH` (or `CURE_HOME`), and run `/doctor` in any Cure repository to confirm everything lights up green. Want instant feedback on every `.cure` edit? Add one line to `.yoke/config.json`:

```json
{
  "cure": {
    "auto_check_on_write": true,
    "enable_tips": true
  }
}
```

Then ask Yoke to build something—and prove it.
