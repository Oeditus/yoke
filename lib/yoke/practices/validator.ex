defmodule Yoke.Practices.Validator do
  @moduledoc """
  Deterministic final-response validator that checks code produced by the model
  against the active language's good practices in `Yoke.Practices`.

  Extracts fenced code blocks from the assistant's response (and optionally
  checks explicitly provided modified files) and flags high-precision,
  unambiguous violations of the configured language practices so
  `Yoke.Brain.Session` can trigger a single bounded repair turn before
  returning the final response to the user.
  """

  alias Yoke.Practices

  @type violation :: %{
          language: String.t(),
          rule: String.t(),
          message: String.t()
        }

  @lang_aliases %{
    "ex" => "elixir",
    "exs" => "elixir",
    "elixir" => "elixir",
    "py" => "python",
    "python" => "python",
    "rs" => "rust",
    "rust" => "rust",
    "ts" => "typescript",
    "tsx" => "typescript",
    "typescript" => "typescript",
    "js" => "javascript",
    "jsx" => "javascript",
    "javascript" => "javascript",
    "go" => "go",
    "golang" => "go",
    "dart" => "dart",
    "c" => "c",
    "cpp" => "cpp",
    "c++" => "cpp",
    "cxx" => "cpp",
    "java" => "java",
    "kt" => "kotlin",
    "kotlin" => "kotlin",
    "rb" => "ruby",
    "ruby" => "ruby",
    "php" => "php",
    "cs" => "csharp",
    "csharp" => "csharp",
    "swift" => "swift",
    "zig" => "zig",
    "cure" => "cure"
  }

  @doc """
  Validates an assistant response's fenced code blocks against the active
  language practices for `cwd`.

  Returns `:ok` when no violations are detected, or `{:violations, list}`.
  """
  @spec validate_response(String.t() | nil, String.t(), keyword()) ::
          :ok | {:violations, [violation()]}
  def validate_response(content, cwd \\ ".", opts \\ [])

  def validate_response(content, cwd, opts) when is_binary(content) do
    blocks = extract_code_blocks(content)

    if blocks == [] do
      :ok
    else
      active_langs =
        (Keyword.get(opts, :languages) || Practices.project_languages(cwd))
        |> Enum.map(&Practices.sanitize_language/1)
        |> MapSet.new()

      violations =
        blocks
        |> Enum.flat_map(fn {fence_lang, code} ->
          lang = normalize_fence_lang(fence_lang)

          if lang != nil and
               (MapSet.size(active_langs) == 0 or MapSet.member?(active_langs, lang)) do
            check_code(lang, code)
          else
            []
          end
        end)
        |> Enum.uniq_by(&{&1.language, &1.rule})

      if violations == [], do: :ok, else: {:violations, violations}
    end
  end

  def validate_response(_, _cwd, _opts), do: :ok

  @doc """
  Runs high-precision practice checks for a single language code snippet.
  """
  @spec check_code(String.t(), String.t()) :: [violation()]
  def check_code(language, code) when is_binary(language) and is_binary(code) do
    rules_for(language)
    |> Enum.filter(fn {_rule, regex, _msg} -> Regex.match?(regex, code) end)
    |> Enum.map(fn {rule, _regex, msg} ->
      %{language: language, rule: rule, message: msg}
    end)
  end

  @doc """
  Formats detected practice violations into a concise `SYSTEM NOTICE` repair
  prompt for `Yoke.Brain.Session`.
  """
  @spec format_repair_notice([violation()], String.t()) :: String.t()
  def format_repair_notice(violations, cwd \\ ".") when is_list(violations) do
    langs = violations |> Enum.map(& &1.language) |> Enum.uniq()

    violation_lines =
      Enum.map_join(violations, "\n", fn v ->
        "- [#{v.language}: #{v.rule}] #{v.message}"
      end)

    preamble = Practices.build_preamble(cwd, languages: langs)

    """
    SYSTEM NOTICE: Your response violated the following language good practices:
    #{violation_lines}

    Please revise your code (and update any affected files if needed) to comply with the project's language good practices before giving your final response.

    #{preamble}
    """
    |> String.trim()
  end

  @doc false
  @spec extract_code_blocks(String.t()) :: [{String.t(), String.t()}]
  def extract_code_blocks(content) when is_binary(content) do
    Regex.scan(~r/```([A-Za-z0-9_+-]+)\s*\n(.*?)```/s, content)
    |> Enum.map(fn [_, lang, code] -> {String.downcase(String.trim(lang)), code} end)
  end

  defp normalize_fence_lang(lang), do: Map.get(@lang_aliases, lang)

  defp rules_for("elixir") do
    [
      {"no_dynamic_to_atom", ~r/\bString\.to_atom\s*\(/,
       "Avoid `String.to_atom/1` on dynamic input (atom table leak); use `String.to_existing_atom/1` or string keys."}
    ]
  end

  defp rules_for("python") do
    [
      {"no_bare_except", ~r/^\s*except\s*:/m,
       "Avoid bare `except:` clauses; catch specific exception types (or `Exception` at boundaries)."},
      {"no_mutable_default", ~r/^\s*def\s+\w+\s*\([^)]*=\s*(\[\s*\]|\{\s*\})/m,
       "Avoid mutable default arguments (`=[]` / `={}`); default to `None` and initialize inside the function."},
      {"no_shell_true", ~r/\bsubprocess\.\w+\([^)]*shell\s*=\s*True/s,
       "Avoid `shell=True` in `subprocess` calls; pass an explicit argument list."}
    ]
  end

  defp rules_for("rust") do
    [
      {"no_unwrap_in_code", ~r/(?<!#\[test\]\n)\.unwrap\s*\(\s*\)/,
       "Avoid `.unwrap()` in production/library code; propagate errors with `?` or handle `Option`/`Result` explicitly."}
    ]
  end

  defp rules_for("typescript") do
    [
      {"no_explicit_any", ~r/(?::\s*any\b|\bas\s+any\b)/,
       "Avoid `any` in TypeScript; use `unknown` and narrow with type guards or explicit types."}
    ]
  end

  defp rules_for("javascript") do
    [
      {"no_var", ~r/^\s*var\s+\w+/m,
       "Avoid `var`; use `const` by default or `let` when reassignment is required."},
      {"no_eval", ~r/\b(?:eval\s*\(|new\s+Function\s*\()/,
       "Avoid `eval()` and `new Function()` for security and maintainability."}
    ]
  end

  defp rules_for("c") do
    [
      {"no_unsafe_c_string_fn", ~r/\b(?:gets|strcpy|strcat|sprintf)\s*\(/,
       "Avoid unbounded C string functions (`gets`, `strcpy`, `strcat`, `sprintf`); use `snprintf` or bounded copies."}
    ]
  end

  defp rules_for("cpp") do
    [
      {"prefer_smart_pointers", ~r/\bdelete\s*(?:\[\])?\s+\w+\s*;/,
       "Avoid raw owning `new`/`delete`; manage ownership with RAII (`std::unique_ptr`, `std::make_unique`, containers)."}
    ]
  end

  defp rules_for("java") do
    [
      {"no_wildcard_import", ~r/^\s*import\s+[\w.]+\.\*\s*;/m,
       "Avoid wildcard imports (`import foo.*`); use explicit imports."},
      {"no_placeholder_package", ~r/^\s*package\s+com\.example\b/m,
       "Never use placeholder `com.example` package declarations; match the project's actual package root."}
    ]
  end

  defp rules_for("kotlin") do
    [
      {"no_global_scope", ~r/\bGlobalScope\.(?:launch|async)\b/,
       "Avoid `GlobalScope`; use structured concurrency (`CoroutineScope`, `viewModelScope`, `lifecycleScope`)."},
      {"no_non_null_assertion", ~r/\w+!!\./,
       "Avoid the non-null assertion operator (`!!`); use safe calls (`?.`), Elvis (`?:`), or explicit checks."}
    ]
  end

  defp rules_for("ruby") do
    [
      {"no_rescue_exception", ~r/\brescue\s+Exception\b/,
       "Never rescue `Exception` in Ruby; rescue specific subclasses of `StandardError`."}
    ]
  end

  defp rules_for("php") do
    [
      {"require_strict_types",
       ~r/\A\s*<\?php\b(?![\s\S]*declare\s*\(\s*strict_types\s*=\s*1\s*\))/s,
       "Include `declare(strict_types=1);` after `<?php` in PHP files."}
    ]
  end

  defp rules_for("csharp") do
    [
      {"no_async_void", ~r/\basync\s+void\s+\w+\s*\(/,
       "Avoid `async void` outside top-level event handlers; return `Task` or `Task<T>`."},
      {"no_sync_over_async", ~r/\.(?:Result\b|Wait\s*\(\s*\))/,
       "Avoid blocking on async tasks with `.Result` or `.Wait()`; `await` the task instead."}
    ]
  end

  defp rules_for("swift") do
    [
      {"no_unchecked_sendable", ~r/@unchecked\s+Sendable\b/,
       "Avoid `@unchecked Sendable`; prefer value types (`struct`/`enum`) or `actor` isolation."},
      {"no_try_bang", ~r/\btry!\s+/,
       "Avoid `try!` in production Swift code; handle errors with `do`/`catch` or typed throws."}
    ]
  end

  defp rules_for("zig") do
    [
      {"no_catch_unreachable", ~r/\bcatch\s+unreachable\b/,
       "Avoid `catch unreachable` unless invariants are proven; propagate with `try` or handle explicitly with `catch`."}
    ]
  end

  defp rules_for("cure") do
    [
      {"no_unproved_assumptions", ~r/\b(?:assume|sorry|admit)\b/,
       "Keep pure/verified Cure code free of unproved assumptions (`assume`, `sorry`, `admit`)."}
    ]
  end

  defp rules_for(_), do: []
end
