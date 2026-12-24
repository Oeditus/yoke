defmodule Yoke.CLI.CloudTUI.GitContext do
  @moduledoc """
  Local git repository helpers for `Yoke.CLI.CloudTUI`:
  - detects `owner/repo` from `origin` remote URL for one-key repo scoping
  - resolves local file paths to jump directly to `file:line` in `$EDITOR`
  - constructs GitHub blob URLs when a pattern belongs to another repository
  """

  @doc "Detects `{repo, branch}` from the git repository at `cwd`, or `{nil, nil}`."
  @spec detect(String.t()) :: {String.t() | nil, String.t() | nil}
  def detect(cwd \\ File.cwd!()) do
    repo =
      case System.cmd("git", ["remote", "get-url", "origin"], cd: cwd, stderr_to_stdout: true) do
        {out, 0} -> parse_remote_repo(String.trim(out))
        _ -> nil
      end

    branch =
      case System.cmd("git", ["rev-parse", "--abbrev-ref", "HEAD"],
             cd: cwd,
             stderr_to_stdout: true
           ) do
        {out, 0} ->
          trimmed = String.trim(out)
          if trimmed in ["", "HEAD"], do: nil, else: trimmed

        _ ->
          nil
      end

    {repo, branch}
  rescue
    _ -> {nil, nil}
  end

  @doc "Parses an SSH or HTTPS git remote URL into `owner/repo`, or `nil`."
  @spec parse_remote_repo(String.t()) :: String.t() | nil
  def parse_remote_repo(url) when is_binary(url) do
    trimmed = String.trim(url)

    cond do
      match = Regex.run(~r{^git@[^:]+:([^/]+/[^/]+?)(?:\.git)?$}, trimmed) ->
        Enum.at(match, 1)

      match = Regex.run(~r{^https?://[^/]+/([^/]+/[^/]+?)(?:\.git)?/?$}, trimmed) ->
        Enum.at(match, 1)

      match = Regex.run(~r{^ssh://[^/]+/([^/]+/[^/]+?)(?:\.git)?/?$}, trimmed) ->
        Enum.at(match, 1)

      true ->
        nil
    end
  end

  def parse_remote_repo(_), do: nil

  @doc """
  Returns `{:local, abs_path, line}` if `pattern` matches the local repo and
  its file exists under `cwd`; otherwise returns `{:url, github_url}`.
  """
  @spec resolve_open_target(map(), String.t(), String.t() | nil) ::
          {:local, String.t(), pos_integer() | nil} | {:url, String.t()} | :error
  def resolve_open_target(pattern, cwd, local_repo) when is_map(pattern) do
    repo = pattern["repository"]
    file = pattern["file"]
    line = pattern["line"]
    branch = pattern["branch"] || "main"

    cond do
      not is_binary(file) or file == "" ->
        :error

      is_binary(local_repo) and repo == local_repo and File.regular?(Path.join(cwd, file)) ->
        {:local, Path.join(cwd, file), if(is_integer(line) and line > 0, do: line, else: nil)}

      is_binary(repo) and repo != "" ->
        anchor = if is_integer(line) and line > 0, do: "#L#{line}", else: ""
        {:url, "https://github.com/#{repo}/blob/#{branch}/#{file}#{anchor}"}

      true ->
        :error
    end
  end
end
