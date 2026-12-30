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
      "Follow standard Mix project structure (`lib/`, `test/`, `config/`).",
      "Use pattern matching in function heads rather than complex conditional branching.",
      "Prefer the pipe operator `|>` for clear sequential data transformations.",
      "Document public modules and functions using `@moduledoc` and `@doc`.",
      "Keep functions small, pure, and explicit in error handling (`{:ok, result}` / `{:error, reason}`).",
      "Write unit tests with `ExUnit` covering edge cases and boundary conditions."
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
      "Adhere to PEP 8 formatting guidelines and use type hints where feasible.",
      "Use explicit exception handling instead of bare `except:` clauses.",
      "Structure projects cleanly with virtual environments and standard dependency manifests (`pyproject.toml`).",
      "Write docstrings for modules, classes, and public functions.",
      "Prefer list/dict comprehensions over complex loops for readable data transformations."
    ],
    "rust" => [
      "Follow standard Cargo workspace layout (`src/main.rs` or `src/lib.rs`).",
      "Leverage Rust's type system (`Option`, `Result`) for robust error handling without unwrap in production.",
      "Keep scope of mutable borrows as narrow as possible.",
      "Write doc tests and unit tests in a nested `tests` module."
    ],
    "typescript" => [
      "Maintain strict type safety and avoid `any` wherever possible.",
      "Structure code into modular components with explicit interface declarations.",
      "Handle async promises with clear `try/catch` or typed error boundaries.",
      "Use consistent linting and formatting rules (ESLint, Prettier)."
    ],
    "javascript" => [
      "Use modern ES6+ syntax (`const`/`let`, arrow functions, destructuring).",
      "Keep functions small and single-purpose.",
      "Validate inputs at system boundaries and handle asynchronous errors gracefully."
    ],
    "go" => [
      "Follow standard Go project structure (`cmd/`, `pkg/`, `internal/`).",
      "Handle error return values explicitly immediately after call sites.",
      "Keep interfaces small and focused (prefer single-method interfaces where applicable)."
    ],
    "dart" => [
      "Follow standard Dart/Flutter package layout (`pubspec.yaml`, `lib/`, `bin/`, `test/`).",
      "Embrace sound null safety: avoid unnecessary `!` bang operators and handle nullable values explicitly.",
      "Prefer `const` constructors and immutable `StatelessWidget` components in Flutter widget trees.",
      "Run `dart format` and `dart analyze` (and `dart test` / `flutter test`) before reporting completion."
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
      "Prefer small, focused methods with early returns over deeply nested conditionals.",
      "Document public classes and methods with Javadoc (`@param`, `@return`, `@throws`), keeping it accurate when behaviour changes.",
      "Use `Optional` for lookups that may legitimately return nothing, and throw a specific exception at the boundary when absence is an error.",
      "Do not swallow exceptions: catch only what can be handled and preserve the original cause when rethrowing.",
      "Keep persistence concerns (entities, transactions) out of REST resources; map between entities and DTOs at the service boundary.",
      "Annotate transactional service methods explicitly (`@Transactional`) rather than relying on implicit request-scoped transactions.",
      "Write JUnit tests with AssertJ assertions, covering boundary conditions and failure paths as well as the happy path.",
      "When editing an existing method, change only that method's body and leave its annotations, signature, and return type untouched."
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

  @doc "Builds prompt preamble text containing language good practices for `cwd`."
  def build_preamble(cwd \\ ".", opts \\ []) do
    languages = Keyword.get(opts, :languages) || project_languages(cwd)

    practices_blocks =
      languages
      |> Enum.map(&load_practices(&1, cwd, opts))
      |> Enum.reject(fn p -> Enum.empty?(p.items) end)

    if Enum.empty?(practices_blocks) do
      ""
    else
      block_text =
        Enum.map_join(practices_blocks, "\n\n", fn p ->
          lang_title = String.capitalize(p.language)
          items = p.items

          items =
            case p.language do
              "java" ->
                enrich_java_practices(cwd, items)

              "cure" ->
                enrich_cure_practices(cwd, items)

              _ ->
                items
            end

          items_text = Enum.map_join(items, "\n", fn item -> "- #{item}" end)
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
