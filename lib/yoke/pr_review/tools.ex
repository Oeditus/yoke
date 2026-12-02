defmodule Yoke.PRReview.Tools do
  @moduledoc "Read-only review tools that inspect Git objects and accumulate validated review findings."

  alias Yoke.PRReview.Accumulator

  @read_names ~w(read_file read_files list_dir grep_search glob_search git_diff git_root)
  @finding_names ~w(record_finding withdraw_finding list_findings)
  @names @read_names ++ @finding_names
  @max_output 100_000

  @doc "Whether a tool belongs to the revision-pinned read-only catalog."
  def allowed?(name), do: name in @names

  @doc "Returns the restricted tool catalog used only by review turns."
  def definitions do
    read_tools =
      Yoke.Plugin.DefaultTools.tools()
      |> Enum.filter(&(&1.name in @read_names))
      |> Enum.map(&with_revision_option/1)
      |> Enum.map(
        &Map.put(
          &1,
          :description,
          &1.description <>
            " REVIEW MODE: reads only the pinned reviewed Git revision, not the working tree."
        )
      )

    read_tools ++ finding_tool_definitions()
  end

  defp finding_tool_definitions do
    [
      %{
        name: "record_finding",
        description:
          "Record a verified code review finding (issue or endorsement) into the review accumulator. " <>
            "Validates schema and diff line anchoring immediately so any bad line number can be fixed right away. " <>
            "Re-recording the same file, line, and title updates the existing finding in place.",
        parameters: %{
          type: "object",
          properties: %{
            file: %{
              type: "string",
              description:
                "Path to the changed file relative to the repo root (omit or null only for general endorsements)."
            },
            line: %{
              type: "integer",
              description:
                "RIGHT-side diff line number in the changed file (omit or null only for deleted files or general endorsements)."
            },
            title: %{
              type: "string",
              description: "Short Markdown title with `inline_code` in backticks."
            },
            description: %{
              type: "string",
              description:
                "Clear Markdown explanation of the verified problem (never include self-retracting text)."
            },
            kind: %{
              type: "string",
              enum: ["issue", "endorsement"],
              description: "Use \"issue\" for actionable problems, \"endorsement\" for praise."
            },
            severity: %{
              type: "string",
              enum: ["high", "medium", "low", "info"],
              description: "Severity level (\"info\" for endorsements)."
            },
            fix_suggestion: %{
              type: "string",
              description:
                "Concrete replacement code or recommendation (empty string for endorsements)."
            },
            patch: %{
              type: "string",
              description: "Optional unified diff patch for machine-applicable fixes."
            }
          },
          required: ["title", "description", "severity"]
        }
      },
      %{
        name: "withdraw_finding",
        description:
          "Remove a previously recorded finding by its numeric ID if further verification disproved it.",
        parameters: %{
          type: "object",
          properties: %{
            id: %{
              type: "integer",
              description: "The integer ID returned when the finding was recorded."
            }
          },
          required: ["id"]
        }
      },
      %{
        name: "list_findings",
        description:
          "List all findings currently accumulated in this review turn, with their IDs, locations, kinds, and severities.",
        parameters: %{
          type: "object",
          properties: %{}
        }
      }
    ]
  end

  defp with_revision_option(%{name: name} = tool) when name in ["read_file", "read_files"] do
    put_in(tool, [:parameters, :properties, :revision], %{
      type: "string",
      enum: ["head", "base"],
      description:
        "Read the reviewed head (default) or the comparison merge-base, including deleted files."
    })
  end

  defp with_revision_option(tool), do: tool

  @doc "Executes a read-only call against the immutable review context."
  def execute(name, args, context) do
    result = dispatch(name, args, context)

    case result do
      {:ok, output} when byte_size(output) > @max_output ->
        {:error, "Review tool output exceeds 100 KB. Narrow the path, query, or line range."}

      other ->
        other
    end
  rescue
    e -> {:error, "Review tool failed: #{Exception.message(e)}"}
  end

  defp dispatch("git_diff", _args, context), do: {:ok, context.raw_diff}
  defp dispatch("git_root", _args, context), do: {:ok, context.cwd}

  defp dispatch("record_finding", args, %{findings_store: store} = context)
       when is_pid(store) and is_map(args) do
    case Accumulator.record(store, args, context) do
      {:ok, finding, action} ->
        verb = if action == :created, do: "Recorded", else: "Updated"

        loc =
          cond do
            finding.file && finding.line -> "#{finding.file}:#{finding.line}"
            finding.file -> finding.file
            true -> "general"
          end

        {:ok,
         "#{verb} finding ##{finding.id} (#{finding.kind}, #{finding.severity}) at #{loc}: #{finding.title}"}

      {:error, reason} ->
        {:error, "Finding was NOT recorded: #{reason}"}
    end
  end

  defp dispatch("record_finding", _args, _context),
    do: {:error, "Findings accumulator is not active for this review context."}

  defp dispatch("withdraw_finding", %{"id" => id}, %{findings_store: store}) when is_pid(store) do
    parsed_id =
      cond do
        is_integer(id) ->
          id

        is_binary(id) ->
          case Integer.parse(String.trim(id)) do
            {n, ""} -> n
            _ -> nil
          end

        true ->
          nil
      end

    case Accumulator.withdraw(store, parsed_id) do
      {:ok, removed} -> {:ok, "Withdrew finding ##{removed.id}: #{removed.title}"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp dispatch("withdraw_finding", _args, %{findings_store: store}) when is_pid(store),
    do: {:error, "withdraw_finding requires an integer id."}

  defp dispatch("withdraw_finding", _args, _context),
    do: {:error, "Findings accumulator is not active for this review context."}

  defp dispatch("list_findings", _args, %{findings_store: store}) when is_pid(store) do
    case Accumulator.list(store) do
      [] ->
        {:ok, "No findings recorded yet."}

      findings ->
        lines =
          Enum.map_join(findings, "\n", fn f ->
            loc =
              cond do
                f.file && f.line -> "#{f.file}:#{f.line}"
                f.file -> f.file
                true -> "general"
              end

            "##{f.id} [#{f.kind}/#{f.severity}] #{loc} — #{f.title}"
          end)

        {:ok, "Recorded findings (#{length(findings)}):\n#{lines}"}
    end
  end

  defp dispatch("list_findings", _args, _context),
    do: {:error, "Findings accumulator is not active for this review context."}

  defp dispatch("read_file", %{"path" => path} = args, context) do
    with {:ok, relative} <- relative_path(path, context),
         {:ok, revision} <- revision(args, context),
         {:ok, output} <- git(["show", "#{revision}:#{relative}"], context) do
      slice(output, args)
    end
  end

  defp dispatch("read_files", %{"paths" => paths} = args, context) when is_list(paths) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, files} ->
      case dispatch("read_file", Map.put(args, "path", path), context) do
        {:ok, content} -> {:cont, {:ok, ["=== File: #{path} ===\n#{content}" | files]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, files} -> {:ok, files |> Enum.reverse() |> Enum.join("\n")}
      error -> error
    end
  end

  defp dispatch("list_dir", args, context) do
    with {:ok, path} <- relative_path(Map.get(args, "path", "."), context) do
      tree = if path == ".", do: context.head_sha, else: "#{context.head_sha}:#{path}"
      git(["ls-tree", "--name-only", tree], context)
    end
  end

  defp dispatch("glob_search", %{"pattern" => pattern}, context) when is_binary(pattern) do
    with {:ok, paths} <- git(["ls-tree", "-r", "--name-only", "-z", context.head_sha], context) do
      regex =
        pattern
        |> Regex.escape()
        |> String.replace("\\*\\*/", "(?:.*/)?")
        |> String.replace("\\*\\*", ".*")
        |> String.replace("\\*", "[^/]*")
        |> String.replace("\\?", "[^/]")

      matcher = Regex.compile!("\\A" <> regex <> "\\z")

      {:ok,
       paths
       |> String.split(<<0>>, trim: true)
       |> Enum.filter(&Regex.match?(matcher, &1))
       |> Enum.join("\n")}
    end
  end

  defp dispatch("grep_search", args, context) do
    query = Map.get(args, "query") || Map.get(args, "pattern")

    with true <- is_binary(query) and query != "",
         {:ok, path} <- relative_path(Map.get(args, "path", "."), context) do
      pathspec =
        case Map.get(args, "path_pattern") do
          pattern when is_binary(pattern) and pattern != "" ->
            prefix = if path == ".", do: "", else: path <> "/"
            glob = if String.contains?(pattern, "/"), do: pattern, else: "**/" <> pattern
            [":(glob)#{prefix}#{glob}"]

          _ ->
            if path == ".", do: [], else: [":(literal)#{path}"]
        end

      git(
        ["grep", "-n", "-I", "-E", "-e", query, context.head_sha, "--"] ++ pathspec,
        context,
        true
      )
    else
      false -> {:error, "grep_search requires a nonempty query."}
      error -> error
    end
  end

  defp dispatch(name, _args, _context),
    do: {:error, "Tool #{inspect(name)} is unavailable during read-only code review."}

  defp relative_path(path, context) when is_binary(path) do
    expanded = Path.expand(path, context.cwd)
    relative = Path.relative_to(expanded, context.cwd)

    if Path.type(relative) == :relative and relative != ".." and
         not String.starts_with?(relative, "../") do
      {:ok, relative}
    else
      {:error, "Review paths must stay inside the reviewed repository."}
    end
  end

  defp relative_path(_path, _context), do: {:error, "Review path must be a string."}

  defp revision(args, context) do
    case Map.get(args, "revision", "head") do
      "head" -> {:ok, context.head_sha}
      "base" -> {:ok, context.merge_base}
      _ -> {:error, "Review file revision must be head or base."}
    end
  end

  defp slice(output, args) do
    start_line = Map.get(args, "start_line", 1)
    end_line = Map.get(args, "end_line")

    if is_integer(start_line) and start_line > 0 and
         (is_nil(end_line) or (is_integer(end_line) and end_line >= start_line)) do
      if Map.has_key?(args, "start_line") or end_line do
        lines =
          if output == "",
            do: [],
            else: output |> String.replace_suffix("\n", "") |> String.split("\n")

        last = end_line || length(lines)

        if start_line > length(lines) do
          {:error,
           "Requested range is past end of file (#{length(lines)} lines). " <>
             "Use an earlier range or finish the review with the evidence already supplied."}
        else
          {:ok,
           lines
           |> Enum.slice(start_line - 1, last - start_line + 1)
           |> Enum.with_index(start_line)
           |> Enum.map_join("\n", fn {line, n} -> "#{n}: #{line}" end)}
        end
      else
        {:ok, output}
      end
    else
      {:error, "Invalid review file line range."}
    end
  end

  defp git(args, context, no_matches? \\ false) do
    case System.cmd("git", ["--no-pager" | args], cd: context.cwd, stderr_to_stdout: true) do
      {output, 0} ->
        {:ok, Yoke.Json.sanitize_utf8(output)}

      {_output, 1} when no_matches? ->
        {:ok, "No matches in the reviewed revision."}

      {_output, _} ->
        {:error, "Cannot inspect that path or query at reviewed commit #{context.head_sha}."}
    end
  end
end
