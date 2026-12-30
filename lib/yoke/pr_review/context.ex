defmodule Yoke.PRReview.Context do
  @moduledoc """
  Immutable evidence and identity shared by review generation and submission.
  Branch reviews inspect committed changes only. PR reviews fetch verified objects
  without checking out branches or modifying the user's index or working tree.

  A context also records whose PR it is. GitHub rejects a formal change request on
  a pull request authored by the reviewing account, so the author-relative review
  event is resolved here, where the PR identity is already pinned.
  """
  alias Yoke.Git
  alias Yoke.PRReview

  @typedoc "The author-relative review event a context can publish."
  @type review_event :: :approve | :request_changes | :comment

  @doc "Resolves command arguments into an authoritative review context."
  def resolve(args, cwd \\ ".") do
    case String.split(String.trim(args), ~r/\s+/, trim: true) do
      [] ->
        from_branches(Git.default_base_branch(cwd), "HEAD", cwd)

      [target] ->
        if Regex.match?(~r/^\d+$/, target),
          do: from_pr(target, cwd),
          else: from_branches(target, "HEAD", cwd)

      [base, head] ->
        from_branches(base, head, cwd)

      _ ->
        {:error, "Usage: /review [<base> [<head>] | <pr_number>]"}
    end
  end

  defp matching_remote(repository, host, cwd) do
    case System.cmd("git", ["remote", "get-url", "origin"], cd: cwd, stderr_to_stdout: true) do
      {url, 0} ->
        normalized =
          Regex.replace(~r/^([^@\/]+)@([^:\/]+):(.+)$/, String.trim(url), "ssh://\\1@\\2/\\3")

        uri = URI.parse(normalized)
        path = (uri.path || "") |> String.trim_leading("/") |> String.trim_trailing(".git")

        if String.downcase(uri.host || "") == String.downcase(host) and
             String.downcase(path) == String.downcase(repository),
           do: "origin"

      _ ->
        nil
    end
  end

  @doc "Builds complete evidence from two pinned commit objects."
  def from_branches(base, head, cwd \\ ".") do
    with {:ok, root} <- Git.root_dir(cwd),
         {:ok, data} <- Git.diff_branches(base, head, root),
         :ok <- nonempty(data.raw_diff),
         {:ok, paths} <- Git.review_changed_paths(data.merge_base, data.head_sha, root) do
      {:ok,
       Map.merge(data, %{
         cwd: root,
         pr_number: nil,
         pr_url: nil,
         pr_title: nil,
         pr_body: nil,
         repository: nil,
         pr_author: nil,
         pr_author_is_bot: false,
         viewer: nil,
         peer_comments: [],
         pr_conversation: [],
         changed_paths: paths,
         valid_lines: PRReview.parse_diff_right_lines(data.raw_diff)
       })}
    end
  end

  @doc "Obtains PR identity and exact object IDs, never substituting the current branch."
  def from_pr(number, cwd \\ ".") do
    with {:ok, info} <- PRReview.detect_pr(number, cwd),
         :ok <- valid_pr_revisions(info),
         {:ok, repository} <- PRReview.get_repo_name(cwd),
         {:ok, root} <- Git.root_dir(cwd),
         :ok <- fetch_pr_objects(repository, info, root),
         {:ok, context} <- from_branches(info.base_sha, info.head_sha, root) do
      conversation =
        case PRReview.fetch_pr_conversation(number, cwd: root, pr_author: info.author) do
          {:ok, items} -> items
          _ -> []
        end

      comments = Enum.reject(conversation, &Map.get(&1, :is_pr_author, false))

      {:ok,
       %{
         context
         | base: info.base,
           head: info.head,
           pr_number: to_string(info.number),
           pr_url: info.url,
           pr_title: Map.get(info, :title),
           pr_body: Map.get(info, :body),
           repository: repository,
           pr_author: info.author,
           pr_author_is_bot: Map.get(info, :author_is_bot, false),
           viewer: PRReview.current_user(root),
           peer_comments: comments,
           pr_conversation: conversation
       }}
    end
  rescue
    e -> {:error, "Cannot prepare PR review: #{Exception.message(e)}"}
  end

  @doc """
  Resolves the author-relative review event for `findings`.

  A change request on a pull request authored by the reviewing account is rejected
  by GitHub with `422 Unprocessable Entity`, so that case degrades to a plain
  comment. The code-review verdict itself is unchanged: it is derived from the
  findings, never from the publishing permission.

  Returns `:approve` when `findings` are clean and the caller may approve, and
  `:comment` for clean findings that must stay a conversation comment.
  """
  @spec review_event(map(), [map()], :approve | :comment) :: review_event()
  def review_event(context, findings, clean_event \\ :comment) do
    if PRReview.actionable_findings(findings) == [] do
      if clean_event == :approve and own_pr?(context), do: :comment, else: clean_event
    else
      if own_pr?(context), do: :comment, else: :request_changes
    end
  end

  @doc """
  Returns true when the reviewing account is the author of the reviewed PR.

  Unknown identities are never assumed to be the author: a missing login degrades
  to the normal posting path instead of silently dropping a change request.
  """
  @spec own_pr?(map()) :: boolean()
  def own_pr?(%{pr_author: author, viewer: viewer})
      when is_binary(author) and is_binary(viewer) do
    String.downcase(String.trim(author)) == String.downcase(String.trim(viewer))
  end

  def own_pr?(_context), do: false

  @doc """
  Explains why a change request cannot be published on this PR, or returns `nil`.
  """
  @spec ownership_notice(map()) :: String.t() | nil
  def ownership_notice(context) do
    if own_pr?(context) do
      "GitHub does not allow requesting changes on your own pull request (@#{context.pr_author}). " <>
        "The review is posted as a comment with the same findings."
    end
  end

  @doc "Validates that a single finding is anchored to the reviewed diff, with actionable diagnostics."
  def validate_finding(finding, context) do
    cond do
      PRReview.endorsement?(finding) and is_nil(finding.file) ->
        :ok

      not MapSet.member?(context.changed_paths, finding.file) ->
        changed =
          context.changed_paths
          |> MapSet.to_list()
          |> Enum.sort()
          |> Enum.take(20)
          |> Enum.join(", ")

        {:error,
         "File #{inspect(finding.file)} is not in the reviewed diff. Changed files: #{changed}."}

      is_integer(finding.line) ->
        if MapSet.member?(context.valid_lines, {finding.file, finding.line}) do
          :ok
        else
          nearest = nearest_valid_lines(context.valid_lines, finding.file, finding.line)

          hint =
            if nearest == [],
              do: "This file has no RIGHT-side diff lines (use line: null if deleted).",
              else: "Nearest valid RIGHT-side diff lines: #{Enum.join(nearest, ", ")}."

          {:error,
           "Line #{finding.line} in #{finding.file} is not on the RIGHT side of the reviewed diff. #{hint}"}
        end

      true ->
        if Enum.any?(context.valid_lines, fn {file, _} -> file == finding.file end) do
          nearest = nearest_valid_lines(context.valid_lines, finding.file, 1)

          {:error,
           "File #{finding.file} has RIGHT-side diff lines; supply a valid line number (e.g. #{Enum.join(nearest, ", ")}). Null line is only for deleted files."}
        else
          :ok
        end
    end
  end

  defp nearest_valid_lines(valid_lines, file, target_line) do
    valid_lines
    |> Enum.filter(fn {f, _line} -> f == file end)
    |> Enum.map(fn {_f, line} -> line end)
    |> Enum.sort_by(&abs(&1 - target_line))
    |> Enum.take(8)
    |> Enum.sort()
  end

  @doc "Rejects findings without an anchor in the actual reviewed diff."
  def validate_findings(findings, context) do
    invalid =
      Enum.flat_map(findings, fn finding ->
        case validate_finding(finding, context) do
          :ok -> []
          {:error, reason} -> [{finding, reason}]
        end
      end)

    if invalid == [] do
      :ok
    else
      details =
        Enum.map_join(invalid, "; ", fn {f, reason} ->
          "#{inspect(f.title)}: #{reason}"
        end)

      {:error,
       "Review findings are not anchored to the reviewed diff: #{details} No findings were accepted or posted."}
    end
  end

  @doc "Allows fixes only from the clean reviewed process working directory."
  def verify_fix_checkout(context, execution_cwd \\ File.cwd!()) do
    with true <- Path.expand(execution_cwd) == context.cwd,
         {:ok, head} <- Git.resolve_revision("HEAD", context.cwd),
         true <- head == context.head_sha,
         {:ok, ""} <- Git.status(context.cwd) do
      :ok
    else
      _ ->
        {:error,
         "Fixes were not applied. Start Yoke at the repository root in a clean checkout of reviewed commit #{context.head_sha}, then review again."}
    end
  end

  @doc """
  Checks that a reviewed PR still identifies the same repository, head, and author.

  The author is revalidated because it decides whether a change request may be
  published at all.
  """
  def verify_current(context) do
    with {:ok, repository} <- PRReview.get_repo_name(context.cwd),
         true <- repository == context.repository,
         {:ok, info} <- PRReview.detect_pr(context.pr_number, context.cwd),
         true <-
           info.url == context.pr_url and info.head_sha == context.head_sha and
             info.base_sha == context.base_sha and info.author == context.pr_author do
      :ok
    else
      _ ->
        {:error,
         "The PR repository, base, head, or author changed since review. Run /review again before posting."}
    end
  end

  defp nonempty(diff) do
    if String.trim(diff) == "",
      do:
        {:error,
         "No committed changes in the selected review range. Staged, unstaged, and untracked edits are not included; choose a nonempty commit range."},
      else: :ok
  end

  defp valid_pr_revisions(info) do
    if Enum.all?(
         [info.base_sha, info.head_sha],
         &(is_binary(&1) and Regex.match?(~r/^[0-9a-f]{40,64}$/, &1))
       ),
       do: :ok,
       else: {:error, "GitHub did not return valid base/head commit IDs for this PR."}
  end

  defp fetch_pr_objects(repository, info, cwd) do
    host = URI.parse(info.url).host || "github.com"
    remote = matching_remote(repository, host, cwd) || "https://#{host}/#{repository}.git"

    args = [
      "fetch",
      "--no-tags",
      "--no-write-fetch-head",
      "--",
      remote,
      info.base_sha,
      info.head_sha
    ]

    case System.cmd("git", args, cd: cwd, stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {_, _} ->
        {:error,
         "Cannot fetch the exact PR commits. Check GitHub Git authentication and retry; no local branch was substituted."}
    end
  end
end
