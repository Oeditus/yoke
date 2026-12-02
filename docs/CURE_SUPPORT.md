# Cure Language Support in Yoke

Yoke provides first-class support for the [Cure](https://cure-lang.org) dependently-typed BEAM language, combining Cure's bare-MetaAST representation with the `cure` compiler toolchain.

## Phase 1: Detection, Good Practices, Environment & Doctor

### Language Detection & Good Practices (`Yoke.Practices`)
- **Detection**: Workspaces containing `cure.json` or `*.cure` files are automatically detected as `"cure"` projects.
- **Default Good Practices**: Baseline Cure practices emphasize:
  - Standard Cure layout (`cure.json`, `lib/`, `test/`, `bench/`).
  - Proof-first development (`proof` containers, `proof chain`, `with <scrut> proof <name>` convoy pattern, and refinement/dependent types).
  - Zero unproved assumptions in production modules (`cure audit trust <Module>`).
  - Idiomatic pipe operator `|>` usage for sequential data transformations.
  - Exhaustive pattern matching and explicit `fsm` modeling.
  - Verification via `cure check`, `cure test --doctests`, `cure fmt --check`, `cure verify --strict`, and `cure explain <Eddd>`.
- **Dynamic Workspace Introspection (`Yoke.Practices.detect_cure_layout/1`)**: Inspects `cure.json` (project name, edition, version), source roots, `cure` CLI availability, and existing `proof`/`fsm` footprint to enrich the LLM prompt preamble automatically.

### Environment & Diagnostics
- **`Yoke.Hands.Environment`**: Preserves `CURE_HOME` and `CURE_ESCRIPT` in scrubbed subprocess environments so `cure` invocations and `Ragex.Cure.Loader` always find the user's Cure installation.
- **`Yoke.CLI.Doctor`**: Automatically adds a **Cure Toolchain** diagnostic check in Cure workspaces, reporting `cure` executable/version, `cure.json` presence, and `Ragex.Cure.Loader` availability.
