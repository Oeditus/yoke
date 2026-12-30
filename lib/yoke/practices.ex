defmodule Yoke.Practices do
  @moduledoc """
  Manages system-global (~/.yoke/practices/<language>.lmml) and project-local
  (.yoke/practices/<language>.lmml) "Good Practices" for programming languages in .lmml format.

  When a project in a new language is first seen by yoke, it prompts the user to
  point to exemplary projects, walks through those, and squeezes out a human-editable
  list of good practices in .lmml format. These practices are merged between global
  and local sources and injected into prompt context whenever yoke works with code
  in that language.
  """
  require Logger

  alias Yoke.CLI.Formatter
  alias Yoke.CLI.QuestionPrompt

  @language_indicators %{
    "elixir" => ["mix.exs", "*.ex", "*.exs"],
    "cure" => ["Cure.toml", "cure.json", "*.cure"],
    "python" => ["pyproject.toml", "setup.py", "requirements.txt", "Pipfile", "*.py"],
    "rust" => ["Cargo.toml", "*.rs"],
    "typescript" => ["tsconfig.json", "*.ts", "*.tsx"],
    "javascript" => ["package.json", "*.js", "*.jsx"],
    "go" => ["go.mod", "*.go"],
    "c" => ["*.c", "*.h"],
    "cpp" => ["*.cpp", "*.hpp", "*.cc", "*.cxx", "*.hxx", "*.ipp", "*.hh", "*.c++"],
    "java" => ["pom.xml", "build.gradle", "*.java"],
    "kotlin" => ["build.gradle.kts", "*.kt"],
    "ruby" => ["Gemfile", "*.rb"],
    "php" => ["composer.json", "*.php"],
    "csharp" => ["*.csproj", "*.cs"],
    "swift" => ["Package.swift", "*.swift"],
    "zig" => ["build.zig", "*.zig"],
    "dart" => ["pubspec.yaml", "*.dart"]
  }

  @default_practices %{
    "elixir" => [
      "Follow standard Mix project structure (`lib/`, `test/`, `config/`), keep module namespaces aligned with the application name, and commit `mix.lock` for deterministic builds.",
      "Prefer pattern matching in function heads and guards over deeply nested `if`/`cond`/`case` chains, and use the pipe operator `|>` for sequential data transformations of depth >= 2 (avoid piping a single call).",
      "Follow Elixir's official code anti-pattern guidelines: avoid complex flattened `else` blocks in `with` statements (normalize errors in helper functions), avoid dynamic atom creation (`String.to_atom/1` on untrusted input; use `String.to_existing_atom/1` or string keys), and avoid boolean-flag obsession (prefer descriptive atoms or tagged tuples).",
      "Follow Elixir's official process anti-pattern guidelines: do not wrap stateless utility logic in a `GenServer` (processes are for state, concurrency, or fault isolation, not code organization), always supervise long-lived processes under OTP supervisors, and keep `GenServer` callbacks non-blocking by offloading slow work to supervised `Task`s.",
      "Follow Elixir's library guidelines: avoid compile-time global `Application.get_env/2` coupling in library modules; accept configuration options explicitly as function arguments with sensible defaults.",
      "Avoid unnecessary macros when plain functions or structs suffice, and prevent compile-time dependency bloat by avoiding module-body evaluations that reference unrelated modules.",
      "Handle expected errors explicitly with `{:ok, value}` / `{:error, reason}` tuples and reserve bang (`!`) functions and `raise` for programmer errors or truly exceptional boundary failures.",
      "Document public modules and functions with `@moduledoc`, `@doc`, and accurate `@spec` typespecs so ExDoc and Dialyzer stay green.",
      "Write deterministic `ExUnit` tests covering edge cases and failure paths, preferring pattern matching (`assert [a, b] = list`) and explicit stubs/temporary directories over network calls or global state.",
      "Verify changes with `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix credo --strict`, `mix dialyzer` (when PLT is available), and `mix test` before reporting completion."
    ],
    "cure" => [
      "Follow standard Cure project structure (`Cure.toml`, `lib/`, `proofs/`, `test/`, `bench/`). Place standalone proof modules under `proofs/` (Cure's first-class `proof_paths` root; migrate legacy proofs with `cure migrate --proofs`) and declare `[entry]` in `Cure.toml` for runnable apps.",
      "Adopt proof-first development: express invariants with refinement/dependent types, `proof` containers, inline `proof name : lhs == rhs` declarations (e.g. `proof sum_ok : 91 + 105 == 196`), `proof chain` equational reasoning, arithmetic/infix propositions (`Equivalent(List(Int), (xs ++ ys) ++ zs, xs ++ (ys ++ zs))` — custom/built-in infix operators `++`, `<>`, `|>` and list literals work directly in type-level positions), and `with <scrut> proof <name>` (convoy pattern) instead of runtime defensive checks.",
      "Use idiomatic Cure v0.40.0 ergonomics sugar: operator placeholder lambdas (`filter(xs, _ != \"\")`, `map(xs, _ * 2)`, `foldl(xs, 0, _ + _)`), grouped imports (`use Std.{Io, String, List, Map}`), bare `Unit` statements in blocks (no `let _: Unit =`), `const` / `local const` (referenced bare without `()`), parameter destructuring (`fn add(%[a, b]: Tuple(Int, Int))`, `fn sum(Box(a, b): Box)`), tuple literal patterns (including negative literals like `%[-1, -1]`), `matches(expr, Pat)` boolean predicates, multi-line list literals, and `^x` pin patterns (top-level and nested in tuples, lists, records, and ADTs across primitives, `String`, and all `Equatable` types).",
      "Prefer the pipe operator `|>` for sequential data transformations (depth >= 2), piping directly into bare qualified names (`xs |> Std.List.length`), `match` (`expr |> match ...`), and container-first standard library collections (`Std.Map`, `Std.Set`, `Std.NonEmpty`, `Std.List`, `Std.String`, `Std.Option`, `Std.Result`: e.g. `new() |> put(:a, 1) |> update(:a, 0, _ + 1) |> fetch(:a)`); avoid deeply nested calls and single-use intermediate `let` bindings.",
      "Respect the `Std.*` vs `Trusted.*` boundary (93 canonical stdlib modules: 86 `Std.*` + 7 `Trusted.*`): keep pure/verified code free of unproved assumptions (`assume`, `sorry`, `admit`), use `Trusted.*` (`Trusted.File`, `Trusted.Env`, `Trusted.Random`, `Trusted.Time`, etc.) for unprovable host/IO operations, and verify with `cure audit trust <Module>` (or `cure audit trust --check` for `Trusted.*` contracts).",
      "Model stateful protocols and lifecycle transitions explicitly using `fsm` containers with exhaustive transitions, and use exhaustive pattern matching with refined input types instead of partial runtime operations.",
      "Pay attention to Cure compiler tips (`H001`–`H019`, emitted by `cure check` and `cure compile --hints` / `cure run --hints`): they suggest idiomatic Cure rewrites (`|>`, `|x|>`, `pickup`, `when` guards, `.1`/`.2`, multi-clause `fn`, `rec`, `Std.*`/`Trusted.*` helpers, grouped `use`, etc.). Run `cure explain <H0xx>` for rationale and suppress intentional exceptions with `@allow(:H0xx)`, `@allow(:rule_name)`, or `@allow(:tips)` (or `--no-tips` on CLI).",
      "Always verify changes with `cure check` (accepts multiple files), `cure compile` (no args compiles the whole `Cure.toml` project), `cure test --doctests`, `cure fmt --check` (fail-closed algebra formatter preserving `### ... ###` fenced doc comments), and `cure verify --strict` (kernel-replayable `.cureproof` verification) before reporting completion.",
      "When the Cure compiler reports any error (`Eddd`) or tip (`H001`–`H019`) code, run `cure explain <code>` to inspect the exact diagnostic rationale before editing.",
      "NEVER write or run ad-hoc `python`/`python3` scratch scripts to parse, inspect, edit, or transform Cure code: use `cure_eval`, Cure's native `cure mcp` tools (`mcp_cure_parse_cure`, `mcp_cure_type_check_cure`, `mcp_cure_validate_syntax`, `mcp_cure_compile_cure`, `mcp_cure_get_proof_state`, `mcp_cure_try_tactic`, `mcp_cure_get_stdlib_docs`, `mcp_cure_get_syntax_help` — all allowed by default), `cure` CLI (`cure check`, `cure compile`, `cure fmt`, `cure fix`, `cure explain`, `cure doctor`), and Ragex MetaAST tools (`mcp_ragex_metaast_search`, `mcp_ragex_ast_search`, `mcp_ragex_edit_file`, `mcp_ragex_analyze_file`), which operate directly on Cure's native MetaAST."
    ],
    "python" => [
      "Consolidate project metadata, dependencies, and tool configuration (`[tool.ruff]`, `[tool.mypy]`, `[tool.pytest.ini_options]`) in `pyproject.toml` using a `src/` layout and isolated virtual environments (`uv` or `venv`).",
      "Use modern Python 3.11+ type annotations everywhere: built-in generics (`list[str]`, `dict[str, int]`), PEP 604 unions (`T | None`), `collections.abc` (`Sequence`, `Mapping`, `Iterable`) for parameters, and `Protocol` / `TypedDict` / `dataclass(frozen=True, slots=True)` for structured contracts.",
      "Avoid mutable default arguments (`def f(items=None):`), bare `except:` clauses, and silent exception swallowing; define domain-specific exception hierarchies and preserve tracebacks with `raise DomainError(...) from exc` (or use `contextlib.suppress` when ignoring a specific exception intentionally).",
      "Manage files, locks, and network resources with context managers (`with`), prefer `pathlib.Path` over raw `os.path` string manipulation, and use parameterized queries / safe subprocess argument lists (`shell=False`) to prevent injection.",
      "Keep functions small and cohesive; prefer clear comprehensions, generator expressions, and `itertools` over deeply nested imperative loops.",
      "Use structured `logging` with lazy formatting (`logger.info(\"user %s\", uid)`) rather than `print` statements in library and production code.",
      "Write docstrings for public modules, classes, and functions describing parameters, return values, and raised exceptions.",
      "Verify changes with `ruff format --check`, `ruff check` (enabling `E`, `F`, `I`, `UP`, `B`, `SIM`), strict `mypy` (or `pyright`), and `pytest` covering edge and failure cases."
    ],
    "rust" => [
      "Follow standard Cargo workspace/crate layout (`src/lib.rs`, `src/main.rs`, `tests/`), adhere to Rust API Guidelines naming (`UpperCamelCase` types/traits, `snake_case` functions/modules, `SCREAMING_SNAKE_CASE` constants), and derive standard traits (`Debug`, `Clone`, `PartialEq`, `Eq`, `Hash`, `Default`) where appropriate.",
      "Accept borrowed slices (`&[T]`, `&str`, `&Path`, `AsRef<Path>`) in function parameters instead of `&Vec<T>`, `&String`, or `&PathBuf`, and prefer `&self`/`&mut self` over taking ownership unless the method intentionally consumes the receiver.",
      "Separate recoverable errors (`Result<T, E>`) from unrecoverable bugs (`panic!`): never call `.unwrap()` or `.expect()` in library code or fallible production paths; propagate errors with `?`.",
      "Use `thiserror` for structured, matchable enum errors in libraries and `anyhow` (with `.context(...)`) for ergonomic application-level error propagation.",
      "Design with ownership and borrowing rather than sprinkling `.clone()` to appease the borrow checker; keep mutable borrow scopes narrow and use interior mutability (`RefCell`, `Mutex`, `RwLock`) only when shared mutation is genuinely required.",
      "Keep `unsafe` blocks minimal, isolated behind safe abstractions, and document every `unsafe` block with a `// SAFETY:` comment stating the exact upheld invariants.",
      "Prefer iterator combinators, `matches!`, `Option`/`Result` combinators, and typestate/builder patterns over verbose manual loops or boolean flag arguments.",
      "Write unit tests in `#[cfg(test)] mod tests`, doc tests on public APIs, and integration tests under `tests/`.",
      "Verify changes with `cargo fmt --check`, `cargo clippy --all-targets --all-features -- -D warnings`, and `cargo test` before reporting completion."
    ],
    "typescript" => [
      "Enable strict compiler checks in `tsconfig.json`: `strict: true`, `noUncheckedIndexedAccess: true`, `noImplicitOverride: true`, and `exactOptionalPropertyTypes: true` where supported.",
      "Ban `any` in production code: use `unknown` for untrusted inputs and `catch (err: unknown)` blocks, narrowing values explicitly with type guards or runtime schema validators (Zod/Valibot) at system boundaries.",
      "Model multi-state domains, API responses, and workflows with discriminated unions and compile-time exhaustiveness checks (`const _exhaustive: never = state;`) instead of optional-property bags.",
      "Prefer `readonly` properties, `as const` assertions, and immutable updates (`toSorted`, `toReversed`, spread) to prevent aliasing bugs; avoid non-null assertions (`!`) and unsafe `as` casts.",
      "Avoid `await` inside loops for independent async operations (use `Promise.all` / `Promise.allSettled`), always check `response.ok` on `fetch()` calls, and propagate `AbortSignal` for cancellation/timeouts.",
      "Use `import type` for type-only imports to keep runtime bundles clean and avoid circular runtime dependencies.",
      "Verify changes with `tsc --noEmit`, ESLint (with `@typescript-eslint`), Prettier (or Biome), and the project test runner (`vitest` / `jest` / `node --test`)."
    ],
    "javascript" => [
      "Use modern ES2023+ syntax: default to `const` (never `var`), use `let` only for reassignment, prefer immutable array methods (`toSorted`, `toReversed`, `toSpliced`, `with`), and use strict equality (`===` / `!==`).",
      "Handle async/await cleanly: avoid `await` inside loops for independent work (`Promise.all` / `Promise.allSettled`), never pass `async` callbacks to `Array.prototype.forEach`, and attach `AbortController` signals for cancellable I/O.",
      "Validate `response.ok` on every `fetch()` call (`fetch` only rejects on network failures, not HTTP 4xx/5xx), use custom `Error` subclasses preserving `cause` (`new AppError(msg, { cause: err })`), and avoid empty `catch {}` blocks.",
      "Guard against security pitfalls: validate untrusted payloads at boundaries, never use `eval` or `new Function`, and use `Map` or `Object.create(null)` when indexing dynamic user-supplied keys to prevent prototype pollution.",
      "Keep functions small and single-purpose with early returns and explicit module exports (ESM).",
      "Verify changes with ESLint (flat config with `no-await-in-loop` and promise rules), Prettier, and the project's test suite."
    ],
    "go" => [
      "Follow standard Go module layout (`cmd/`, `internal/`, `pkg/`), concise idiomatic naming without package-name stutter (`json.Encoder`, not `json.JSONEncoder`), and Effective Go / Google Go Style Guide conventions.",
      "Check every returned `error` explicitly; wrap errors with context using `fmt.Errorf(\"action %s: %w\", id, err)`, keep error strings lowercase without trailing punctuation, prefix sentinel errors with `Err`, and inspect errors with `errors.Is` / `errors.As`.",
      "Reserve `panic` strictly for truly unrecoverable programmer invariants or `Must*` startup helpers; library and request-handling code must return errors.",
      "Accept `context.Context` as the first parameter of any blocking, I/O, or cancellable function; never store `Context` in a struct.",
      "Never spawn a goroutine without a clear lifecycle and shutdown mechanism (`context.Context`, `errgroup.Group`, or closed done channel); specify channel directionality (`chan<-` / `<-chan`) in signatures and protect shared state explicitly.",
      "Define small, consumer-side interfaces (often 1–2 methods) and accept interfaces while returning concrete types.",
      "Write table-driven tests (`testing.T` with `t.Run` and `t.Helper()`), benchmarks where performance matters, and always test concurrent code under the race detector.",
      "Verify changes with `gofmt`, `go vet ./...`, `golangci-lint run` (when configured), and `go test -race ./...`."
    ],
    "dart" => [
      "Follow standard Dart/Flutter package layout (`pubspec.yaml`, `lib/`, `bin/`, `test/`, `analysis_options.yaml`) and Effective Dart naming (`UpperCamelCase` types, `lowerCamelCase` members/variables, `snake_case` files/packages).",
      "Embrace sound null safety: keep types non-nullable by default, minimize the `!` null-assertion operator, prefer null-aware operators (`?.`, `??`, `??=`), and copy nullable fields to local `final` variables for flow-based type promotion.",
      "Use `late` only when initialization before first read is structurally guaranteed (such as `late final` controllers initialized in `initState` and disposed in `dispose`); otherwise prefer nullable types with safe fallbacks.",
      "In Flutter, prefer small immutable `StatelessWidget` classes with `const` constructors, `super.key`, and `required` named parameters; handle loading, error, and null data states explicitly in `FutureBuilder`/`StreamBuilder`.",
      "Keep collections non-nullable with non-nullable elements (`List<T>`) by default, use collection-`if`/collection-`for` for clean declarative builders, and never leave `Future`s unawaited unintentionally.",
      "Use Dart 3 sealed classes, records, and exhaustive `switch` expressions to model state and results cleanly without runtime casts.",
      "Verify changes with `dart format --output=none --set-exit-if-changed .`, `dart analyze`, and `dart test` (or `flutter test`) before reporting completion."
    ],
    "c" => [
      "Target modern C (C11/C17/C23) where supported: use `stdint.h` fixed-width types (`uint32_t`, `size_t`), `stdbool.h`, `nullptr` (C23) or `NULL`, and `[[nodiscard]]` / compiler attributes to catch ignored error returns.",
      "Enforce spatial memory safety (SEI CERT C): never use `gets`, `strcpy`, `strcat`, or `sprintf`; always pass explicit buffer lengths (`snprintf`, bounded copies) and check return values for truncation.",
      "Enforce temporal memory safety: initialize every variable and pointer at declaration, establish clear single-owner allocation/free semantics, nullify pointers after `free(ptr); ptr = NULL;`, and centralize cleanup via single-exit `goto cleanup;` blocks.",
      "Guard against integer overflow before every allocation or buffer size computation (`n > SIZE_MAX / sizeof(*p)`), and avoid signed integer overflow and strict-aliasing undefined behavior.",
      "Keep header interfaces minimal with include guards (`#ifndef` / `#pragma once`), mark internal functions and globals `static`, and mark read-only pointer parameters `const`.",
      "Compile with strict warnings (`-Wall -Wextra -Werror -Wpedantic -Wshadow -Wconversion`) and test routinely with sanitizers (`-fsanitize=address,undefined`) and static analyzers (`clang-tidy`, `cppcheck`)."
    ],
    "cpp" => [
      "Follow the C++ Core Guidelines and modern C++20/C++23: rely on RAII for every resource (memory, files, locks, sockets) and never use raw owning `new`/`delete`.",
      "Express ownership explicitly with smart pointers: default to `std::unique_ptr` (`std::make_unique`), use `std::shared_ptr` (`std::make_shared`) only for true shared ownership, break cycles with `std::weak_ptr`, and pass non-owning references (`T&`, `const T&`) or raw pointers (`T*`) for observation.",
      "Pass contiguous sequences with `std::span<const T>` / `std::span<T>` and string slices with `std::string_view` instead of raw `(ptr, len)` pairs or unnecessary container copies.",
      "Follow the Rule of Zero (prefer standard RAII members so compiler-generated special members suffice) or the Rule of Five when implementing a custom resource-owning class.",
      "Use `const`, `constexpr`/`consteval`, `explicit` single-argument constructors, `override` on virtual overrides, `[[nodiscard]]` on fallible/pure functions, and C++20 concepts/`requires` clauses for template constraints.",
      "Prefer `<ranges>`, standard algorithms, `std::optional`, `std::variant`, and `std::expected` (C++23) over raw loops, sentinel values, and unchecked unions.",
      "Verify changes with `clang-format`, `clang-tidy`, strict warnings (`-Wall -Wextra -Werror`), unit tests (GoogleTest / Catch2), and AddressSanitizer + UndefinedBehaviorSanitizer (`-fsanitize=address,undefined`)."
    ],
    "java" => [
      "Follow the standard Maven/Gradle layout (`src/main/java`, `src/main/resources`, `src/test/java`).",
      "Keep one public top-level type per file and match the file name to the type name exactly.",
      "Java package declarations MUST strictly match the directory structure relative to the source root (`src/main/java` or `src/test/java`).",
      "Always inspect existing package declarations before creating new classes; never use placeholder packages like `com.example`.",
      "Before editing an existing Java class, confirm its exact file path via symbol search or find rather than guessing package paths.",
      "When modifying a DTO, entity, or service method signature, perform a full call-site sweep across the workspace (via symbol references or grep): update all callers across controllers, services, and tests in the same change set rather than in separate iterations.",
      "Always verify compilation before reporting completion: run `run_linter javac` (or `./mvnw test-compile -q` / `./gradlew testClasses -q`). Never mark a task complete if there are compilation errors in main or test sources.",
      "Maintain clean imports and zero warnings: remove all unused imports, avoid wildcard imports (`import foo.*`), and resolve any compiler or linter warnings before finishing.",
      "Prefer small, focused methods with early returns over deeply nested conditionals, and leverage modern Java features (immutable `record` DTOs, `sealed` hierarchies, exhaustive pattern-matching `switch`, and `try`-with-resources).",
      "Document public classes and methods with Javadoc (`@param`, `@return`, `@throws`), keeping it accurate when behaviour changes.",
      "Use `Optional` for lookups that may legitimately return nothing, and throw a specific exception at the boundary when absence is an error.",
      "Do not swallow exceptions: catch only what can be handled and preserve the original cause when rethrowing.",
      "Keep persistence concerns (entities, transactions) out of REST resources; map between entities and DTOs at the service boundary.",
      "Annotate transactional service methods explicitly (`@Transactional`) rather than relying on implicit request-scoped transactions.",
      "Write JUnit tests with AssertJ assertions, covering boundary conditions and failure paths as well as the happy path.",
      "When editing an existing method, change only that method's body and leave its annotations, signature, and return type untouched."
    ],
    "kotlin" => [
      "Follow official Kotlin coding conventions: `PascalCase` classes/objects, `camelCase` functions/properties, `UPPER_SNAKE_CASE` constants, leading-underscore backing properties (`_items` / `items`), and no wildcard imports.",
      "Default to immutability: prefer `val` over `var`, read-only collections (`List`, `Map`, `Set`) in public APIs, and `data class` / `value class` for domain models.",
      "Respect null safety: avoid the non-null assertion operator (`!!`), use safe calls (`?.`) and Elvis (`?:`) cleanly, check nullable booleans explicitly (`if (flag == true)`), and guard Java platform types at interop boundaries.",
      "Model closed state hierarchies and results with `sealed interface` / `sealed class` and exhaustive `when` expressions (without a catch-all `else` branch).",
      "Enforce structured concurrency with coroutines: never use `GlobalScope`, inject `CoroutineDispatcher`s rather than hardcoding `Dispatchers.IO`, never swallow `CancellationException`, and remove redundant `suspend` modifiers.",
      "Keep functions concise with expression bodies for simple one-liners, scoped functions (`let`, `apply`, `also`) used sparingly for clarity, and explicit visibility modifiers on public APIs.",
      "Verify changes with `./gradlew detekt`, `ktlintCheck` (when configured), and `./gradlew test` (including `kotlinx-coroutines-test` for coroutine code)."
    ],
    "ruby" => [
      "Start every Ruby source file with `# frozen_string_literal: true` to reduce allocations and prevent accidental in-place string mutation.",
      "Follow the Ruby Style Guide and modern Ruby 3+ idioms: prefer keyword arguments for multi-parameter methods, safe navigation (`&.`), hash value omission (`{ name: }`), pattern matching (`case ... in`), and `Data.define` for immutable value objects.",
      "Handle exceptions precisely: never rescue `Exception`, avoid bare `rescue`, order `rescue` clauses from most specific to least specific, prefer `raise` with meaningful custom error subclasses, and avoid swallowing failures silently.",
      "Keep classes and methods small with guard clauses and early returns; prefer composition and small modules over deep inheritance hierarchies or monkey-patching core classes.",
      "Validate and sanitize external inputs, use parameterized queries (ActiveRecord / Sequel), and pass argument arrays to `Open3` / `system` instead of shell-interpolated strings.",
      "Write clear, isolated unit tests (`RSpec` or `Minitest`) covering edge cases and failure paths without relying on external network services.",
      "Verify changes with `bundle exec rubocop` and the project's test suite (`bundle exec rspec` or `bundle exec rake test`)."
    ],
    "php" => [
      "Declare `declare(strict_types=1);` on the first line after `<?php` in every file, and target modern PHP 8.3/8.4+ with explicit parameter, property, and return type declarations.",
      "Follow PER Coding Style (PER-CS, successor to PSR-12) and PSR-4 autoloading namespaces matching directory structure.",
      "Prefer immutability and strong domain modeling: use `final readonly class` with constructor property promotion for DTOs/value objects, native backed `enum` types instead of magic strings/constants, `match` expressions, and `#[Override]` on overridden methods.",
      "Avoid untyped arrays for structured domain data where DTOs or typed collections fit; document generic shapes (`@param list<User>`, `@return array<string, int>`) for static analyzers.",
      "Handle errors with domain-specific exceptions rather than error suppression (`@`) or returning `false`/`null` ambiguously; use prepared statements (PDO / Doctrine) and proper output escaping at all boundaries.",
      "Verify changes with `vendor/bin/php-cs-fixer fix --dry-run --diff` (PER-CS), `vendor/bin/phpstan analyse --level=8` (or level 9 / Psalm), and `vendor/bin/phpunit` (or Pest)."
    ],
    "csharp" => [
      "Follow official Microsoft .NET / C# coding conventions: file-scoped namespaces, C# language keywords (`string`, `int`, `bool`) over BCL aliases, `PascalCase` types/methods/properties, `_camelCase` private fields, `camelCase` locals/parameters, and `I`-prefixed interfaces.",
      "Enable `<Nullable>enable</Nullable>` across projects: keep reference types non-nullable by default, avoid suppressing warnings with `!` (null-forgiving operator), and validate public boundary inputs with `ArgumentNullException.ThrowIfNull`.",
      "Follow async/await discipline: suffix async methods with `Async`, never use `async void` outside top-level event handlers, never block on tasks with `.Result` or `.Wait()`, avoid wrapping I/O in `Task.Run`, and use `.ConfigureAwait(false)` in reusable libraries.",
      "Propagate `CancellationToken cancellationToken = default` as the final parameter of async methods, pass it down every downstream call, and never swallow `OperationCanceledException`.",
      "Prefer immutable `record` / `readonly struct` types for DTOs and value objects, pattern matching, and `using` declarations for all `IDisposable` / `IAsyncDisposable` resources.",
      "Verify changes with `dotnet format --verify-no-changes`, `dotnet build --warnaserror` (with .NET analyzers enabled), and `dotnet test`."
    ],
    "swift" => [
      "Follow the Swift API Design Guidelines: name functions and argument labels for clarity at the call site, keep types `UpperCamelCase` and members `lowerCamelCase`, and omit needless words.",
      "Prefer value types (`struct`, `enum`) with `let` immutable properties over reference types (`class`); make classes `final` unless designed for inheritance and isolate shared mutable state inside `actor`s.",
      "Embrace Swift 6 strict concurrency: ensure data crossing concurrency boundaries conforms to `Sendable`, mark UI state/view models `@MainActor`, annotate async callbacks `@Sendable`, and avoid `@unchecked Sendable` unless synchronized manually with locks.",
      "Prefer structured concurrency (`async let`, `withThrowingTaskGroup`) over unstructured `Task.detached`, and check `Task.isCancelled` / `try Task.checkCancellation()` in long-running work.",
      "Handle errors cleanly with `Sendable` `Error` enums and typed throws (`throws(MyError)`) where callers benefit from exhaustiveness; avoid force-unwrapping (`!`) and `try!` in production code.",
      "Verify changes with `swift build` (treating concurrency/compiler warnings strictly), `swift test`, and `swift-format` / SwiftLint when configured."
    ],
    "zig" => [
      "Follow the official Zig style guide: `TitleCase` for types and type-returning functions, `camelCase` for functions/methods, `snake_case` for variables/parameters/namespaces, 4-space indentation, same-line `{`, and trailing commas on multiline lists.",
      "Pass `allocator: std.mem.Allocator` explicitly to every function that allocates heap memory; never hide global allocators in library code, and pair every allocation immediately with `defer` or `errdefer` to prevent leaks on early error returns.",
      "Choose the right allocator for the workload (`std.heap.GeneralPurposeAllocator` or `std.testing.allocator` to catch leaks in debug/tests, `ArenaAllocator` for request/batch lifetimes, `FixedBufferAllocator` for bounded stack buffers).",
      "Treat errors as explicit values via narrow error sets (`!T`): propagate with `try`, recover explicitly with `catch |err| switch (err) { ... }`, and avoid `catch unreachable` unless invariants are proven.",
      "Use `comptime` and first-class `type` parameters for generics and compile-time validation (`comptime assert(...)`) instead of preprocessor-style workarounds; use slices (`[]const T`, `[]T`) rather than raw pointer-plus-length pairs.",
      "Avoid shadowing and unused variables (silence intentional discards with `_ = value;`) and avoid redundant type suffixes like `Value`, `Data`, or `Manager`.",
      "Verify changes with `zig fmt --check .`, `zig build`, and `zig build test` (using `std.testing.allocator` to verify zero memory leaks)."
    ]
  }

  @doc "Returns the directory path for system-global practices (~/.yoke/practices)."
  def global_practices_dir(opts \\ []) do
    Keyword.get(opts, :global_dir) || Path.expand("~/.yoke/practices")
  end

  @doc "Returns the directory path for project-local practices (.yoke/practices)."
  def local_practices_dir(cwd \\ ".") do
    Path.join([cwd, ".yoke", "practices"])
  end

  @doc "Returns the path to global practice file for a language."
  def global_practice_path(language, opts \\ []) do
    Path.join(global_practices_dir(opts), "#{sanitize_language(language)}.lmml")
  end

  @doc "Returns the path to local practice file for a language."
  def local_practice_path(language, cwd \\ ".") do
    Path.join(local_practices_dir(cwd), "#{sanitize_language(language)}.lmml")
  end

  @doc "Sanitizes a language name to a safe filename slug."
  def sanitize_language(lang) when is_binary(lang) do
    lang
    |> String.downcase()
    |> String.trim()
    |> String.replace(~r/[^\w\-]/, "_")
  end

  def sanitize_language(lang), do: to_string(lang) |> sanitize_language()

  @doc """
  Returns the list of languages used in the current project.
  Checks CLI flag overrides, then "languages" in .yoke/config.json,
  falling back to detecting languages present in `cwd`.
  """
  def project_languages(cwd \\ ".") do
    case Application.get_env(:yoke, :project_languages) do
      langs when is_list(langs) and langs != [] ->
        langs

      _ ->
        case Yoke.Config.languages(cwd) do
          langs when is_list(langs) and langs != [] ->
            langs
            |> Enum.map(&sanitize_language/1)
            |> Enum.reject(&(&1 == ""))
            |> Enum.uniq()

          _ ->
            detect_languages(cwd)
        end
    end
  end

  @doc "Detects project language(s) by inspecting files in `cwd`."
  def detect_languages(cwd \\ ".") do
    root_files =
      case File.ls(cwd) do
        {:ok, files} -> files
        _ -> []
      end

    detected =
      Enum.reduce(@language_indicators, [], fn {lang, indicators}, acc ->
        matches? =
          Enum.any?(indicators, fn ind ->
            if String.contains?(ind, "*") do
              ext = String.replace(ind, "*", "")
              has_source_with_ext?(cwd, root_files, ext)
            else
              ind in root_files
            end
          end)

        if matches?, do: [lang | acc], else: acc
      end)
      |> Enum.reverse()

    detected
    |> disambiguate_typescript(cwd, root_files)
    |> disambiguate_c(root_files)
  end

  # A project with both `tsconfig.json` and `package.json` detects as both
  # TypeScript and JavaScript. TypeScript is the superset, so JavaScript is only
  # kept when the project also has real `.js`/`.jsx` sources; otherwise it is
  # noise that would inject the JavaScript practice block into a pure-TS
  # project.
  defp disambiguate_typescript(detected, cwd, root_files) do
    if "typescript" in detected and "javascript" in detected do
      typescript_project? =
        File.exists?(Path.join(cwd, "tsconfig.json")) or
          has_source_with_ext?(cwd, root_files, ".ts") or
          has_source_with_ext?(cwd, root_files, ".tsx")

      javascript_sources? =
        has_source_with_ext?(cwd, root_files, ".js") or
          has_source_with_ext?(cwd, root_files, ".jsx")

      if typescript_project? and not javascript_sources? do
        Enum.reject(detected, &(&1 == "javascript"))
      else
        detected
      end
    else
      detected
    end
  end

  # `@language_indicators` lists `.h` under both C and C++, so a C++ project
  # with headers but no `.c` file detects as both. Only keep C when a `.c`
  # source actually exists.
  defp disambiguate_c(detected, root_files) do
    if "c" in detected and "cpp" in detected do
      # `has_source_with_ext?/3` needs a cwd only for directory recursion; the
      # root file list is enough here because `.c` files at the root are the
      # signal.
      if Enum.any?(root_files, &String.ends_with?(&1, ".c")) do
        detected
      else
        Enum.reject(detected, &(&1 == "c"))
      end
    else
      detected
    end
  end

  defp has_source_with_ext?(cwd, root_files, ext) do
    Enum.any?(root_files, fn f ->
      String.ends_with?(f, ext) or
        (File.dir?(Path.join(cwd, f)) and not hidden_or_build_dir?(f) and
           has_extension_in_tree?(Path.join(cwd, f), ext))
    end)
  end

  defp hidden_or_build_dir?(name) do
    String.starts_with?(name, ".") or
      name in [
        "_build",
        "deps",
        "node_modules",
        "target",
        "vendor",
        "dist",
        "build",
        "venv",
        ".venv",
        "env",
        "tmp",
        "cache",
        ".cache",
        "coverage"
      ]
  end

  defp has_extension_in_tree?(dir_path, ext, depth \\ 0, max_depth \\ 3) do
    if depth > max_depth do
      false
    else
      case File.ls(dir_path) do
        {:ok, files} ->
          Enum.any?(files, fn f ->
            full_path = Path.join(dir_path, f)

            cond do
              String.ends_with?(f, ext) ->
                true

              File.dir?(full_path) and not hidden_or_build_dir?(f) ->
                has_extension_in_tree?(full_path, ext, depth + 1, max_depth)

              true ->
                false
            end
          end)

        _ ->
          false
      end
    end
  end

  @doc "Checks if practice file exists in global or local directory for language."
  def has_practices?(language, cwd \\ ".", opts \\ []) do
    g_path = global_practice_path(language, opts)
    l_path = local_practice_path(language, cwd)

    (File.exists?(g_path) and non_empty_file?(g_path)) or
      (File.exists?(l_path) and non_empty_file?(l_path))
  end

  defp non_empty_file?(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size > 10
      _ -> false
    end
  end

  @doc """
  Loads merged practices (global + project-local) for a given language.
  Returns map: `%{language: lang, items: [...], narrative: text, manifest: map}`.
  """
  def load_practices(language, cwd \\ ".", opts \\ []) do
    lang_slug = sanitize_language(language)
    g_path = global_practice_path(lang_slug, opts)
    l_path = local_practice_path(lang_slug, cwd)

    g_parsed = if File.exists?(g_path), do: parse_lmml_file(g_path), else: nil
    l_parsed = if File.exists?(l_path), do: parse_lmml_file(l_path), else: nil

    case {g_parsed, l_parsed} do
      {nil, nil} ->
        %{
          language: lang_slug,
          items: [],
          narrative: "",
          manifest: %{"language" => lang_slug},
          sources: []
        }

      {g, nil} ->
        g

      {nil, l} ->
        l

      {g, l} ->
        merged_items = Enum.uniq(g.items ++ l.items)
        merged_sources = Enum.uniq(g.sources ++ l.sources)

        merged_manifest =
          Map.merge(g.manifest, l.manifest)
          |> Map.put("sources", merged_sources)
          |> Map.put("updated_at", DateTime.utc_now() |> DateTime.to_iso8601())

        narrative = render_narrative(lang_slug, merged_items, merged_manifest)

        %{
          language: lang_slug,
          items: merged_items,
          narrative: narrative,
          manifest: merged_manifest,
          sources: merged_sources
        }
    end
  end

  @doc "Parses a .lmml practice file into items and manifest metadata."
  def parse_lmml_file(path) do
    case File.read(path) do
      {:ok, content} ->
        parse_lmml_content(content, path)

      {:error, err} ->
        Logger.warning("[Practices] Failed to read #{path}: #{inspect(err)}")

        %{
          language: Path.basename(path, ".lmml"),
          items: [],
          narrative: "",
          manifest: %{},
          sources: []
        }
    end
  end

  @doc "Parses raw LMML string content."
  def parse_lmml_content(content, filename \\ "practice.lmml") when is_binary(content) do
    {narrative, manifest} =
      case Lmml.new_text(filename, content) do
        {:ok, bundle} ->
          narr = Lmml.narrative(bundle)

          man =
            case Lmml.manifest(bundle) do
              {:ok, %Lmml.Manifest{data: data}} when is_map(data) -> data
              _ -> extract_manifest_json(content)
            end

          {narr, man}

        _ ->
          {content, extract_manifest_json(content)}
      end

    items = extract_items_from_markdown(narrative)
    lang = Map.get(manifest, "language") || Path.basename(filename, ".lmml")
    sources = Map.get(manifest, "sources", [])

    %{
      language: lang,
      items: items,
      narrative: narrative,
      manifest: manifest,
      sources: sources
    }
  end

  defp extract_manifest_json(content) do
    case Regex.run(~r/@@@manifest\.json\s*\n(.*?)\n\s*@@@/s, content) do
      [_, json_str] ->
        case Yoke.Json.decode(json_str) do
          {:ok, map} when is_map(map) -> map
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  @doc "Extracts practice list items from Markdown text."
  def extract_items_from_markdown(markdown) when is_binary(markdown) do
    # Remove @@@manifest.json block first
    clean_text = Regex.replace(~r/@@@manifest\.json.*?(@@@|$)/s, markdown, "")

    clean_text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.filter(fn line ->
      String.match?(line, ~r/^(\-|\*|\d+\.)\s+/)
    end)
    |> Enum.map(fn line ->
      Regex.replace(~r/^(\-|\*|\d+\.)\s+/, line, "") |> String.trim()
    end)
    |> Enum.reject(&(&1 == ""))
  end

  @doc """
  Saves practices for a language in .lmml format.
  Saves to both global (~/.yoke/practices/<lang>.lmml) and project-local (.yoke/practices/<lang>.lmml)
  by default, or as specified by `opts[:target]` (`:both`, `:global`, or `:local`).
  """
  def save_practices(language, items_or_narrative, opts \\ [], cwd \\ ".") do
    lang_slug = sanitize_language(language)
    target = Keyword.get(opts, :target, :both)
    sources = Keyword.get(opts, :sources, [])
    manifest_extra = Keyword.get(opts, :manifest, %{})

    items =
      cond do
        is_list(items_or_narrative) -> items_or_narrative
        is_binary(items_or_narrative) -> extract_items_from_markdown(items_or_narrative)
        true -> []
      end

    manifest =
      %{
        "language" => lang_slug,
        "updated_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "sources" => sources
      }
      |> Map.merge(manifest_extra)

    lmml_content = render_narrative(lang_slug, items, manifest)

    res_global =
      if target in [:both, :global] do
        g_path = global_practice_path(lang_slug, opts)
        g_path |> Path.dirname() |> File.mkdir_p!()
        File.write(g_path, lmml_content)
      else
        :ok
      end

    res_local =
      if target in [:both, :local] do
        l_path = local_practice_path(lang_slug, cwd)
        l_path |> Path.dirname() |> File.mkdir_p!()
        File.write(l_path, lmml_content)
      else
        :ok
      end

    case {res_global, res_local} do
      {:ok, :ok} -> {:ok, lmml_content}
      {{:error, err}, _} -> {:error, "Failed saving global practice: #{inspect(err)}"}
      {_, {:error, err}} -> {:error, "Failed saving local practice: #{inspect(err)}"}
    end
  end

  @doc "Renders a complete .lmml file payload."
  def render_narrative(language, items, manifest) do
    lang_title = String.capitalize(language)
    items_text = Enum.map_join(items, "\n", fn item -> "- #{item}" end)

    manifest_json = Yoke.Json.encode!(manifest, pretty: true)

    """
    # Good Practices for #{lang_title}

    The following good practices are maintained for projects using #{lang_title}. They are automatically injected into Yoke prompt context. You can edit this list directly or use `/practices` in Yoke REPL.

    #{items_text}

    @@@manifest.json
    #{manifest_json}
    @@@
    """
  end

  @doc """
  Squeezes good practices for `language` by walking through given `project_paths`
  and extracting key code conventions, architecture, and idioms.
  """
  def squeeze_practices(language, project_paths, opts \\ []) do
    lang_slug = sanitize_language(language)
    cwd = Keyword.get(opts, :cwd, ".")

    IO.puts(
      Formatter.format_info(
        "Walking through exemplary projects for '#{lang_slug}' at: #{Enum.join(project_paths, ", ")}…"
      )
    )

    code_samples = collect_exemplary_snippets(project_paths, lang_slug)
    provider_opts = Yoke.Provider.resolve(Keyword.put(opts, :cwd, cwd))

    items =
      if code_samples != "" and provider_opts[:api_key] not in [nil, ""] do
        prompt = """
        You are an expert software architect in #{lang_slug}.
        Walk through the following exemplary project snippets and structure, and squeeze a concise list of 5-10 actionable, high-value "Good Practices" for writing clean, idiomatic, high-quality #{lang_slug} code in this ecosystem.

        Return ONLY bullet points starting with `- `, with no extra intro or conversational text.

        ### Exemplary Code Snippets & Structure:
        #{code_samples}
        """

        case Yoke.Client.DeepSeekAPI.chat_completion(
               [%{"role" => "user", "content" => prompt}],
               [],
               Keyword.put(provider_opts, :temperature, 0.3)
             ) do
          {:ok, %{content: response_text}} ->
            extracted = extract_items_from_markdown(response_text)
            if extracted != [], do: extracted, else: default_practices_for(lang_slug)

          _ ->
            default_practices_for(lang_slug)
        end
      else
        default_practices_for(lang_slug)
      end

    save_opts = Keyword.merge(opts, sources: project_paths)
    save_practices(lang_slug, items, save_opts, cwd)
  end

  def default_practices_for(language) do
    lang_slug = sanitize_language(language)

    Map.get(@default_practices, lang_slug) ||
      [
        "Follow clean modular code organization and clear naming conventions for #{lang_slug}.",
        "Keep functions small, single-purpose, and easy to test.",
        "Write clear inline documentation and public API comments.",
        "Handle potential runtime errors explicitly at boundaries."
      ]
  end

  defp collect_exemplary_snippets(paths, language) do
    Enum.map_join(paths, "\n\n", fn path ->
      expanded = Path.expand(path)

      if File.dir?(expanded) do
        files = find_relevant_files(expanded, language)

        snippets =
          files
          |> Enum.take(12)
          |> Enum.map_join("\n\n", fn file_path ->
            rel_path = Path.relative_to(file_path, expanded)

            case File.read(file_path) do
              {:ok, content} ->
                truncated = content |> String.split("\n") |> Enum.take(60) |> Enum.join("\n")
                "--- File: #{rel_path} ---\n#{truncated}"

              _ ->
                ""
            end
          end)

        "=== Project Path: #{expanded} ===\n#{snippets}"
      else
        ""
      end
    end)
  end

  defp find_relevant_files(dir, language) do
    indicators = Map.get(@language_indicators, language, ["*"])

    case File.ls(dir) do
      {:ok, root_items} ->
        # Find matches in root and subdirectories like lib, src, config
        top_dirs = ["lib", "src", "app", "pkg", "cmd", "config", "test", "tests"]

        candidate_dirs =
          [dir] ++
            (root_items
             |> Enum.filter(&(&1 in top_dirs and File.dir?(Path.join(dir, &1))))
             |> Enum.map(&Path.join(dir, &1)))

        candidate_dirs
        |> Enum.flat_map(fn d ->
          case File.ls(d) do
            {:ok, files} ->
              files
              |> Enum.reject(&hidden_or_build_dir?/1)
              |> Enum.map(&Path.join(d, &1))
              |> Enum.filter(fn f ->
                File.regular?(f) and
                  Enum.any?(indicators, fn ind ->
                    ext = String.replace(ind, "*", "")
                    String.ends_with?(f, ext) or String.ends_with?(f, ind)
                  end)
              end)

            _ ->
              []
          end
        end)

      _ ->
        []
    end
  end

  @doc """
  Ensures that practices are set up for all languages in `cwd`.
  If a project language is first seen (no practices exist yet in ~/.yoke or .yoke):
    - Asks the user to point to exemplary project paths.
    - Squeezes practices from those projects (or uses defaults if skipped).
    - Saves practices to global and project-local .yoke directories.
  """
  def ensure_practices_for_workspace(cwd \\ ".", opts \\ []) do
    languages = Keyword.get(opts, :languages) || project_languages(cwd)
    interactive? = Keyword.get(opts, :interactive, true) and tty_interactive?()

    Enum.each(languages, fn lang ->
      unless has_practices?(lang, cwd, opts) do
        paths =
          if interactive? and not Yoke.Config.god_mode?() do
            question =
              "Language '#{lang}' is new to yoke. Please enter path(s) to exemplary #{lang} project(s) to learn good practices from (or hit Enter for standard defaults):"

            ans =
              QuestionPrompt.do_ask_single_question(
                question,
                ["Hit Enter for defaults (Recommended)"],
                false,
                true,
                []
              )

            case ans do
              %{custom: custom_val} when is_binary(custom_val) and custom_val != "" ->
                custom_val
                |> String.split(~r/[,;\s]+/, trim: true)

              _ ->
                []
            end
          else
            []
          end

        if paths != [] do
          squeeze_practices(lang, paths, Keyword.merge(opts, cwd: cwd))
        else
          IO.puts(Formatter.format_info("Generating baseline good practices for '#{lang}'…"))

          save_practices(
            lang,
            default_practices_for(lang),
            Keyword.merge(opts, sources: ["default_baseline"]),
            cwd
          )
        end

        g_p = global_practice_path(lang, opts)
        l_p = local_practice_path(lang, cwd)

        IO.puts(
          Formatter.format_success(
            "Good practices for '#{lang}' saved to:\n  - Global: #{g_p}\n  - Project: #{l_p}\nYou can edit these files or use `/practices` to view/modify them."
          )
        )
      end
    end)
  end

  defp tty_interactive? do
    if (function_exported?(Mix, :env, 0) and Mix.env() == :test) or
         System.get_env("CI") != nil or
         Application.get_env(:yoke, :non_interactive, false) do
      false
    else
      case :io.columns(:user) do
        {:ok, _} -> true
        _ -> false
      end
    end
  end

  @doc """
  Returns the effective practice items for `language` in `cwd`, merging any
  saved global/local `.lmml` practices with the built-in defaults so the model
  is always instructed with language-specific best practices even before
  running `/practices` onboarding.
  """
  @spec effective_practices(String.t(), String.t(), keyword()) :: [String.t()]
  def effective_practices(language, cwd \\ ".", opts \\ []) do
    lang_slug = sanitize_language(language)
    loaded = load_practices(lang_slug, cwd, opts)

    defaults =
      if Map.has_key?(@default_practices, lang_slug),
        do: default_practices_for(lang_slug),
        else: []

    base_items = Enum.uniq(loaded.items ++ defaults)

    case lang_slug do
      "java" -> enrich_java_practices(cwd, base_items)
      "cure" -> enrich_cure_practices(cwd, base_items)
      _ -> base_items
    end
  end

  @doc "Builds prompt preamble text containing language good practices for `cwd`."
  def build_preamble(cwd \\ ".", opts \\ []) do
    languages = Keyword.get(opts, :languages) || project_languages(cwd)

    practices_blocks =
      languages
      |> Enum.map(fn lang ->
        lang_slug = sanitize_language(lang)
        %{language: lang_slug, items: effective_practices(lang_slug, cwd, opts)}
      end)
      |> Enum.reject(fn p -> Enum.empty?(p.items) end)

    if Enum.empty?(practices_blocks) do
      ""
    else
      block_text =
        Enum.map_join(practices_blocks, "\n\n", fn p ->
          lang_title = String.capitalize(p.language)
          items_text = Enum.map_join(p.items, "\n", fn item -> "- #{item}" end)
          "### Good Practices for #{lang_title}\n#{items_text}"
        end)

      "=== Language Good Practices ===\n\n#{block_text}\n\n===============================\n"
    end
  end

  defp enrich_java_practices(cwd, items) do
    layout = detect_java_layout(cwd)

    extra =
      if layout.base_package do
        [
          "Project root package: `#{layout.base_package}`. All new classes must be placed in `#{layout.base_package}` (never use placeholder packages like `com.example`).",
          "Java package declarations MUST strictly mirror directory layout (e.g. `package #{layout.base_package}.service;` must be in `src/main/java/#{String.replace(layout.base_package, ".", "/")}/service/ClassName.java`).",
          "Before editing an existing Java class, verify its exact path using symbol definition or file search rather than guessing package folder paths.",
          "Always verify compilation of both main and test sources via `run_linter javac` (or `./mvnw test-compile -q` / `./gradlew testClasses -q`) before reporting completion.",
          "When editing DTOs, models, or service methods, update all callers (controllers and test classes) across the workspace in the same change set."
        ]
      else
        [
          "Inspect existing package declarations before creating new classes; do NOT use placeholder packages like `com.example`.",
          "Java package declarations MUST strictly mirror directory layout relative to source roots.",
          "Before editing an existing Java class, verify its exact path using symbol definition or file search rather than guessing package folder paths.",
          "Always verify compilation of both main and test sources via `run_linter javac` (or `./mvnw test-compile -q` / `./gradlew testClasses -q`) before reporting completion.",
          "When editing DTOs, models, or service methods, update all callers (controllers and test classes) across the workspace in the same change set."
        ]
      end

    Enum.uniq(extra ++ items)
  end

  defp enrich_cure_practices(cwd, items) do
    layout = detect_cure_layout(cwd)

    project_line =
      case {layout.project_name, layout.edition} do
        {name, edition} when is_binary(name) and is_binary(edition) ->
          "Cure project `#{name}` (edition `#{edition}`, source roots: #{format_roots(layout.source_roots)})."

        {name, _} when is_binary(name) ->
          "Cure project `#{name}` (source roots: #{format_roots(layout.source_roots)})."

        _ ->
          nil
      end

    compiler_line =
      if layout.cure_executable do
        "Cure compiler available (`#{layout.cure_executable}`): use `cure_eval`, `mcp_cure_*` tools (`cure mcp`), Ragex MetaAST tools, and `cure check` / `cure compile --hints` / `cure audit trust <Module>` / `cure test --doctests` / `cure fmt --check` / `cure verify --strict` (never ad-hoc Python scripts); use `cure explain <Eddd|H0xx>` for any compiler error or tip (`H001`–`H019`)."
      else
        "Cure CLI was not found in PATH; rely on in-process Ragex MetaAST tools and syntax checks (never ad-hoc Python scripts), keeping types, proofs, ergonomics sugar, and pipes `|>` strictly idiomatic."
      end

    proof_line =
      cond do
        layout.proof_files > 0 ->
          "Workspace already contains #{layout.proof_files} file(s) with `proof` containers—preserve existing proofs and add companion proofs (preferring `proofs/` when present) for new invariants."

        layout.cure_files > 0 ->
          "No `proof` containers detected yet across #{layout.cure_files} `.cure` file(s)—introduce `proof` blocks (under `proofs/` or companion modules) and refinement types whenever invariants can be statically verified."

        true ->
          nil
      end

    extra = Enum.reject([project_line, compiler_line, proof_line], &is_nil/1)
    Enum.uniq(extra ++ items)
  end

  defp format_roots([]), do: "`.`"
  defp format_roots(roots), do: Enum.map_join(roots, ", ", &"`#{&1}`")

  @doc """
  Detects Cure project layout, `Cure.toml` (or legacy `cure.json`) manifest metadata,
  compiler presence, and proof/FSM footprint for a directory.
  """
  @spec detect_cure_layout(String.t()) :: map()
  def detect_cure_layout(cwd \\ ".") do
    manifest = Yoke.Cure.Compiler.read_manifest(cwd)

    configured_roots =
      List.wrap(Map.get(manifest, "source_paths", [])) ++
        List.wrap(Map.get(manifest, "proof_paths", []))

    source_roots =
      (["lib", "proofs", "src", "test", "bench"] ++ configured_roots)
      |> Enum.uniq()
      |> Enum.filter(&File.dir?(Path.join(cwd, &1)))

    cure_files =
      cwd
      |> Path.join("**/*.cure")
      |> Path.wildcard()
      |> Enum.reject(&ignored_cure_path?(&1, cwd))
      |> Enum.take(100)

    {proof_files, fsm_files} = count_cure_constructs(cure_files)

    %{
      project_name: Map.get(manifest, "name"),
      edition: Map.get(manifest, "edition"),
      version: Map.get(manifest, "version"),
      manifest_file: Map.get(manifest, "manifest_file"),
      has_manifest: map_size(manifest) > 0,
      source_roots: source_roots,
      proof_paths: Map.get(manifest, "proof_paths", ["proofs"]),
      cure_files: length(cure_files),
      proof_files: proof_files,
      fsm_files: fsm_files,
      cure_executable: find_cure_executable()
    }
  end

  defp ignored_cure_path?(full_path, cwd) do
    rel = Path.relative_to(full_path, cwd)

    rel
    |> Path.split()
    |> Enum.any?(&hidden_or_build_dir?/1)
  end

  defp count_cure_constructs(files) do
    Enum.reduce(files, {0, 0}, fn file, {proofs, fsms} ->
      case File.read(file) do
        {:ok, content} ->
          has_proof = Regex.match?(~r/^\s*proof\s+(?:[A-Z]|[a-z_][A-Za-z0-9_]*\s*:)/m, content)
          has_fsm = Regex.match?(~r/^\s*fsm\s+[A-Z]/m, content)
          {proofs + if(has_proof, do: 1, else: 0), fsms + if(has_fsm, do: 1, else: 0)}

        _ ->
          {proofs, fsms}
      end
    end)
  end

  defp find_cure_executable do
    Yoke.Cure.Compiler.executable()
  end

  @doc """
  Detects Java project layout and base package for a directory.
  """
  def detect_java_layout(cwd \\ ".") do
    pom_path = Path.join(cwd, "pom.xml")
    gradle_path = Path.join(cwd, "build.gradle")
    gradle_kts_path = Path.join(cwd, "build.gradle.kts")

    base_package =
      cond do
        File.exists?(pom_path) ->
          extract_package_from_pom(pom_path) || scan_base_package_from_sources(cwd)

        File.exists?(gradle_path) ->
          extract_package_from_gradle(gradle_path) || scan_base_package_from_sources(cwd)

        File.exists?(gradle_kts_path) ->
          extract_package_from_gradle(gradle_kts_path) || scan_base_package_from_sources(cwd)

        true ->
          scan_base_package_from_sources(cwd)
      end

    source_roots =
      ["src/main/java", "src/test/java", "src"]
      |> Enum.filter(&File.dir?(Path.join(cwd, &1)))

    %{
      base_package: base_package,
      source_roots: source_roots
    }
  end

  defp extract_package_from_pom(pom_path) do
    case File.read(pom_path) do
      {:ok, xml} ->
        # Find top-level <groupId>...</groupId> before <dependencies>
        clean_xml = String.replace(xml, ~r/<dependencies>[\s\S]*?<\/dependencies>/, "")

        case Regex.run(~r/<groupId>\s*([A-Za-z0-9_$.]+)\s*<\/groupId>/, clean_xml) do
          [_, group_id] when group_id not in ["org.apache.maven", "org.springframework.boot"] ->
            group_id

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp extract_package_from_gradle(gradle_path) do
    case File.read(gradle_path) do
      {:ok, content} ->
        case Regex.run(~r/group\s*=\s*['"]([A-Za-z0-9_$.]+)['"]/, content) do
          [_, group] -> group
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp scan_base_package_from_sources(cwd) do
    java_files =
      [
        Path.wildcard(Path.join(cwd, "src/main/java/**/*.java")),
        Path.wildcard(Path.join(cwd, "src/**/*.java"))
      ]
      |> List.flatten()
      |> Enum.take(10)

    packages =
      java_files
      |> Enum.flat_map(fn file ->
        case File.read(file) do
          {:ok, content} ->
            case Regex.run(~r/^\s*package\s+([A-Za-z0-9_$.]+)\s*;/m, content) do
              [_, pkg] -> [pkg]
              _ -> []
            end

          _ ->
            []
        end
      end)
      |> Enum.uniq()

    case packages do
      [] ->
        nil

      [single] ->
        package_prefix(single)

      multiple ->
        common_package_prefix(multiple)
    end
  end

  defp package_prefix(pkg) do
    parts = String.split(pkg, ".")

    if length(parts) > 2 do
      Enum.take(parts, 2) |> Enum.join(".")
    else
      pkg
    end
  end

  defp common_package_prefix(packages) do
    packages
    |> Enum.map(&String.split(&1, "."))
    |> Enum.reduce(fn p1, p2 ->
      p1
      |> Enum.zip(p2)
      |> Enum.take_while(fn {a, b} -> a == b end)
      |> Enum.map(&elem(&1, 0))
    end)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, ".")
    end
  end

  @doc "Adds a new practice item for a language and saves globally & locally."
  def add_practice(language, practice_text, cwd \\ ".", opts \\ []) do
    lang_slug = sanitize_language(language)
    text = String.trim(practice_text)

    if text == "" do
      {:error, "Practice text cannot be empty."}
    else
      current = load_practices(lang_slug, cwd, opts)
      updated_items = Enum.uniq(current.items ++ [text])
      save_opts = Keyword.merge(opts, sources: current.sources)
      save_practices(lang_slug, updated_items, save_opts, cwd)
      {:ok, text}
    end
  end

  @doc "Deletes practice items at given 1-based indices or exact matching text."
  def delete_practices(language, indices_or_texts, cwd \\ ".", opts \\ [])
      when is_list(indices_or_texts) do
    lang_slug = sanitize_language(language)
    current = load_practices(lang_slug, cwd, opts)

    to_remove =
      Enum.reduce(indices_or_texts, MapSet.new(), fn item, acc ->
        cond do
          is_integer(item) ->
            MapSet.put(acc, item)

          is_binary(item) ->
            case Integer.parse(String.trim(item)) do
              {idx, ""} -> MapSet.put(acc, idx)
              _ -> MapSet.put(acc, String.trim(item))
            end

          true ->
            acc
        end
      end)

    updated_items =
      current.items
      |> Enum.with_index(1)
      |> Enum.reject(fn {text, idx} ->
        MapSet.member?(to_remove, idx) or MapSet.member?(to_remove, text)
      end)
      |> Enum.map(fn {text, _idx} -> text end)

    save_opts = Keyword.merge(opts, sources: current.sources)
    save_practices(lang_slug, updated_items, save_opts, cwd)
    {:ok, updated_items}
  end
end
