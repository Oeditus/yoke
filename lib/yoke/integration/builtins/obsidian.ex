defmodule Yoke.Integration.Builtins.Obsidian do
  @moduledoc """
  Built-in local Obsidian vault integration for Yoke.

  Operates directly on a local Obsidian vault directory (Markdown files, YAML
  frontmatter, `#tags`, and `[[wikilinks]]`) with zero API keys or network
  requirements. All read and write operations are strictly confined within the
  configured `vault_path`.
  """

  @behaviour Yoke.Integration.Behaviour

  alias Yoke.Json

  @max_search_results 30

  @impl true
  def id, do: "obsidian"

  @impl true
  def description,
    do: "Local Obsidian vault integration (search, notes, backlinks, tags, daily notes)"

  @impl true
  def config_schema do
    %{
      credentials: [
        %{
          key: "vault_path",
          env: "OBSIDIAN_VAULT_PATH",
          secret: false,
          required: false,
          doc: "Path to the local Obsidian vault directory"
        }
      ],
      options: [
        %{
          key: "vault_path",
          default: nil,
          doc: "Path to the local Obsidian vault directory (alternative to credential/env)"
        },
        %{
          key: "daily_notes_folder",
          default: "",
          doc: "Subfolder inside the vault for daily notes (e.g. \"Daily Notes\")"
        }
      ]
    }
  end

  @impl true
  def init(%{credentials: creds, options: opts}) do
    raw_path = Map.get(opts, "vault_path") || Map.get(creds, "vault_path")

    cond do
      not is_binary(raw_path) or String.trim(raw_path) == "" ->
        {:error, "Missing Obsidian vault_path (set OBSIDIAN_VAULT_PATH or options.vault_path)"}

      not File.dir?(Path.expand(raw_path)) ->
        {:error, "Obsidian vault directory does not exist: #{Path.expand(raw_path)}"}

      true ->
        {:ok,
         %{
           vault_path: Path.expand(raw_path),
           daily_notes_folder: String.trim(to_string(Map.get(opts, "daily_notes_folder", "")))
         }}
    end
  end

  @impl true
  def health_check(%{vault_path: vault_path}) do
    if File.dir?(vault_path) do
      count = list_markdown_files(vault_path) |> length()
      {:ok, "Obsidian vault ready at #{vault_path} (#{count} markdown note(s))"}
    else
      {:error, "Obsidian vault directory not found: #{vault_path}"}
    end
  end

  @impl true
  def tools(state) do
    [
      %{
        name: "obsidian_search",
        description: "Search notes in the Obsidian vault by text, filename, or #tag.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            query: %{type: "string", description: "Case-insensitive search text or #tag"},
            limit: %{type: "integer", description: "Max matching notes (default: 20)"}
          },
          required: ["query"]
        },
        execute: fn args -> exec_search(state, args) end
      },
      %{
        name: "obsidian_read_note",
        description: "Read a note from the Obsidian vault by relative path or wikilink title.",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            note: %{
              type: "string",
              description:
                "Relative path (e.g. \"Architecture/ADR-001.md\") or note title (e.g. \"ADR-001\")"
            }
          },
          required: ["note"]
        },
        execute: fn args -> exec_read_note(state, args) end
      },
      %{
        name: "obsidian_backlinks",
        description: "Find all notes in the vault that link to a given note via [[wikilinks]].",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            note: %{type: "string", description: "Target note title or relative path"}
          },
          required: ["note"]
        },
        execute: fn args -> exec_backlinks(state, args) end
      },
      %{
        name: "obsidian_list_tags",
        description:
          "List all tags (from YAML frontmatter and inline #tags) across the vault with counts.",
        read_only: true,
        parameters: %{type: "object", properties: %{}, required: []},
        execute: fn _args -> exec_list_tags(state) end
      },
      %{
        name: "obsidian_daily_note",
        description: "Read today's daily note (or a specific YYYY-MM-DD date).",
        read_only: true,
        parameters: %{
          type: "object",
          properties: %{
            date: %{
              type: "string",
              description: "Optional ISO date YYYY-MM-DD (defaults to today)"
            }
          },
          required: []
        },
        execute: fn args -> exec_daily_note(state, args) end
      },
      %{
        name: "obsidian_write_note",
        description: "Create or overwrite a Markdown note inside the Obsidian vault.",
        read_only: false,
        parameters: %{
          type: "object",
          properties: %{
            path: %{type: "string", description: "Vault-relative path (e.g. \"Specs/Auth.md\")"},
            content: %{type: "string", description: "Full Markdown content of the note"}
          },
          required: ["path", "content"]
        },
        execute: fn args -> exec_write_note(state, args) end
      },
      %{
        name: "obsidian_append_note",
        description:
          "Append Markdown content to an existing (or new) note in the Obsidian vault.",
        read_only: false,
        parameters: %{
          type: "object",
          properties: %{
            path: %{
              type: "string",
              description: "Vault-relative path (e.g. \"Daily/2026-12-17.md\")"
            },
            content: %{type: "string", description: "Markdown text to append"}
          },
          required: ["path", "content"]
        },
        execute: fn args -> exec_append_note(state, args) end
      }
    ]
  end

  # ---------------------------------------------------------------------
  # Tool executors
  # ---------------------------------------------------------------------

  defp exec_search(%{vault_path: vault}, args) do
    with {:ok, query} <- require_nonblank(args, "query") do
      needle = String.downcase(query)
      limit = min(Map.get(args, "limit", 20), @max_search_results)

      matches =
        vault
        |> list_markdown_files()
        |> Enum.reduce_while([], fn abs_path, acc ->
          if length(acc) >= limit do
            {:halt, acc}
          else
            rel = Path.relative_to(abs_path, vault)

            case File.read(abs_path) do
              {:ok, content} ->
                if String.contains?(String.downcase(rel), needle) or
                     String.contains?(String.downcase(content), needle) do
                  snippet = extract_snippet(content, needle)
                  {:cont, [%{path: rel, snippet: snippet} | acc]}
                else
                  {:cont, acc}
                end

              {:error, _} ->
                {:cont, acc}
            end
          end
        end)
        |> Enum.reverse()

      encode_json(%{query: query, count: length(matches), matches: matches})
    end
  end

  defp exec_read_note(%{vault_path: vault}, args) do
    with {:ok, note} <- require_nonblank(args, "note"),
         {:ok, abs_path} <- resolve_note_path(vault, note),
         {:ok, content} <- File.read(abs_path) do
      rel = Path.relative_to(abs_path, vault)
      {:ok, "# #{rel}\n\n#{content}"}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, "Could not read note: #{inspect(reason)}"}
    end
  end

  defp exec_backlinks(%{vault_path: vault}, args) do
    with {:ok, note} <- require_nonblank(args, "note") do
      stem = note |> String.trim_trailing(".md") |> Path.basename() |> String.downcase()
      rel_no_ext = note |> String.trim_trailing(".md") |> String.downcase()
      link_regex = ~r/\[\[([^\]|#]+)(?:#[^\]|]*)?(?:\|[^\]]*)?\]\]/

      hits =
        vault
        |> list_markdown_files()
        |> Enum.flat_map(fn abs_path ->
          rel = Path.relative_to(abs_path, vault)

          case File.read(abs_path) do
            {:ok, content} ->
              linked? =
                Regex.scan(link_regex, content)
                |> Enum.any?(fn [_, target] ->
                  norm =
                    target |> String.trim() |> String.trim_trailing(".md") |> String.downcase()

                  norm == stem or norm == rel_no_ext or Path.basename(norm) == stem
                end)

              if linked?, do: [rel], else: []

            {:error, _} ->
              []
          end
        end)

      encode_json(%{note: note, count: length(hits), backlinks: hits})
    end
  end

  defp exec_list_tags(%{vault_path: vault}) do
    counts =
      vault
      |> list_markdown_files()
      |> Enum.reduce(%{}, fn abs_path, acc ->
        case File.read(abs_path) do
          {:ok, content} ->
            tags = extract_tags(content)

            Enum.reduce(tags, acc, fn tag, inner ->
              Map.update(inner, tag, 1, &(&1 + 1))
            end)

          {:error, _} ->
            acc
        end
      end)
      |> Enum.sort_by(fn {tag, count} -> {-count, tag} end)
      |> Enum.map(fn {tag, count} -> %{tag: tag, count: count} end)

    encode_json(%{total_unique_tags: length(counts), tags: counts})
  end

  defp exec_daily_note(%{vault_path: vault, daily_notes_folder: folder}, args) do
    date_str =
      case Map.get(args, "date") do
        d when is_binary(d) and d != "" -> String.trim(d)
        _ -> Date.utc_today() |> Date.to_iso8601()
      end

    rel =
      if folder == "",
        do: "#{date_str}.md",
        else: Path.join(folder, "#{date_str}.md")

    exec_read_note(%{vault_path: vault}, %{"note" => rel})
  end

  defp exec_write_note(%{vault_path: vault}, args) do
    with {:ok, raw_path} <- require_nonblank(args, "path"),
         {:ok, content} <- require_string(args, "content"),
         {:ok, abs_path} <- confine_write_path(vault, raw_path) do
      File.mkdir_p!(Path.dirname(abs_path))
      File.write!(abs_path, content)
      rel = Path.relative_to(abs_path, vault)
      {:ok, "Wrote note '#{rel}' (#{byte_size(content)} bytes)."}
    end
  end

  defp exec_append_note(%{vault_path: vault}, args) do
    with {:ok, raw_path} <- require_nonblank(args, "path"),
         {:ok, content} <- require_string(args, "content"),
         {:ok, abs_path} <- confine_write_path(vault, raw_path) do
      File.mkdir_p!(Path.dirname(abs_path))

      existing =
        case File.read(abs_path) do
          {:ok, text} -> text
          {:error, _} -> ""
        end

      separator = if existing == "" or String.ends_with?(existing, "\n"), do: "", else: "\n"
      File.write!(abs_path, existing <> separator <> content)

      rel = Path.relative_to(abs_path, vault)
      {:ok, "Appended #{byte_size(content)} bytes to '#{rel}'."}
    end
  end

  # ---------------------------------------------------------------------
  # Vault helpers
  # ---------------------------------------------------------------------

  defp list_markdown_files(vault) do
    Path.wildcard(Path.join(vault, "**/*.md"))
    |> Enum.reject(fn path ->
      rel = Path.relative_to(path, vault)
      String.starts_with?(rel, ".obsidian/") or String.starts_with?(rel, ".trash/")
    end)
    |> Enum.sort()
  end

  defp resolve_note_path(vault, note) do
    candidate = ensure_md(note)

    case confine_path(vault, candidate) do
      {:ok, abs} ->
        if File.regular?(abs) do
          {:ok, abs}
        else
          find_note_by_title(vault, note)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp find_note_by_title(vault, note) do
    target = note |> String.trim_trailing(".md") |> String.downcase()

    found =
      vault
      |> list_markdown_files()
      |> Enum.find(fn abs ->
        base = abs |> Path.basename(".md") |> String.downcase()
        rel = abs |> Path.relative_to(vault) |> String.trim_trailing(".md") |> String.downcase()
        base == target or rel == target
      end)

    case found do
      nil -> {:error, "Obsidian note not found: #{note}"}
      abs -> {:ok, abs}
    end
  end

  defp confine_write_path(vault, raw_path) do
    confine_path(vault, ensure_md(raw_path))
  end

  defp confine_path(vault, rel_path) do
    abs = Path.expand(rel_path, vault)

    if abs == vault or String.starts_with?(abs, vault <> "/") do
      {:ok, abs}
    else
      {:error, "Path '#{rel_path}' escapes the Obsidian vault boundary (#{vault})"}
    end
  end

  defp ensure_md(path) do
    if String.ends_with?(String.downcase(path), ".md"), do: path, else: path <> ".md"
  end

  defp extract_snippet(content, needle) do
    content
    |> String.split("\n")
    |> Enum.find(fn line -> String.contains?(String.downcase(line), needle) end)
    |> case do
      nil -> content |> String.slice(0, 140) |> String.trim()
      line -> line |> String.trim() |> String.slice(0, 160)
    end
  end

  defp extract_tags(content) do
    inline =
      Regex.scan(~r/(?:^|[\s(])#([A-Za-z][A-Za-z0-9_\/-]*)/, content)
      |> Enum.map(fn [_, tag] -> tag end)

    frontmatter = extract_frontmatter_tags(content)
    Enum.uniq(inline ++ frontmatter)
  end

  defp extract_frontmatter_tags(content) do
    case Regex.run(~r/\A---\r?\n(.*?)\r?\n---/s, content) do
      [_, yaml] ->
        case Regex.run(~r/^tags:\s*\[([^\]]*)\]/m, yaml) do
          [_, list_str] ->
            list_str
            |> String.split(",")
            |> Enum.map(&(&1 |> String.trim() |> String.trim("\"") |> String.trim("'")))
            |> Enum.reject(&(&1 == ""))

          _ ->
            Regex.scan(~r/^\s*-\s+([A-Za-z][A-Za-z0-9_\/-]*)/m, yaml)
            |> Enum.map(fn [_, t] -> t end)
        end

      _ ->
        []
    end
  end

  defp require_nonblank(args, key) do
    case Map.get(args, key) do
      val when is_binary(val) ->
        trimmed = String.trim(val)
        if trimmed == "", do: {:error, "Parameter '#{key}' cannot be empty"}, else: {:ok, trimmed}

      _ ->
        {:error, "Missing required parameter '#{key}'"}
    end
  end

  defp require_string(args, key) do
    case Map.get(args, key) do
      val when is_binary(val) -> {:ok, val}
      _ -> {:error, "Missing required parameter '#{key}'"}
    end
  end

  defp encode_json(data) do
    case Json.encode(data, pretty: true) do
      {:ok, json} -> {:ok, json}
      {:error, _} -> {:ok, inspect(data, pretty: true)}
    end
  end
end
