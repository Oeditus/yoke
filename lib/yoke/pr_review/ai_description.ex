defmodule Yoke.PRReview.AIDescription do
  @moduledoc """
  Analyzes a Pull Request's description before running `/review` to detect
  whether it appears to have been written in its entirety by an AI assistant.

  When full-AI authorship is suspected, prompts the user through
  `Yoke.Interaction` (`:pr_ai_description`) to either continue with the code
  review, drop a comment on the PR asking for a human rewrite (with optional
  amendment), or cancel the review.
  """

  alias Yoke.Brain.Session
  alias Yoke.CLI.Formatter
  alias Yoke.Client.DeepSeekAPI
  alias Yoke.Interaction
  alias Yoke.Json
  alias Yoke.PRReview

  @type verdict :: %{
          full_ai: boolean(),
          confidence: String.t(),
          reason: String.t()
        }

  @ai_bot_logins MapSet.new([
                   "copilot",
                   "copilot[bot]",
                   "github-copilot[bot]",
                   "devin-ai-integration[bot]",
                   "claude[bot]",
                   "claude-code[bot]",
                   "codex[bot]",
                   "openai-codex[bot]",
                   "sweep-ai[bot]",
                   "coderabbitai[bot]",
                   "codiumai[bot]",
                   "cursor[bot]",
                   "aider[bot]",
                   "ai-agent[bot]"
                 ])

  @ai_signature_patterns [
    ~r/\bgenerated\s+(?:with|by)\s+(?:claude(?:\s+code)?|chatgpt|gpt-\d|copilot|cursor|aider|codex|devin|gemini|an?\s+ai\b)/i,
    ~r/\bco-authored-by:\s*(?:claude|copilot|chatgpt|codex|cursor|devin|gemini)\b/i,
    ~r/\bcreated\s+by\s+(?:an?\s+ai\s+assistant|claude(?:\s+code)?|devin|copilot|codex)\b/i,
    ~r/\bwritten\s+by\s+(?:an?\s+ai\s+assistant|claude(?:\s+code)?|chatgpt)\b/i,
    ~r/\x{1F916}\s*generated\s+(?:with|by)\b/iu
  ]

  @default_rewrite_comment """
  This PR description reads like it was ghostwritten in its entirety by an LLM rather than the person who intends to own the diff. Before we spend human review cycles deciphering synthetic prose, could a human being please rewrite the description in plain human language—stating what actually changed, why it was needed, and how it was verified? Thanks.
  """

  @doc "Returns the default comment dropped on a PR whose description is suspected to be full-AI."
  @spec default_rewrite_comment() :: String.t()
  def default_rewrite_comment, do: String.trim(@default_rewrite_comment)

  @doc """
  Runs the pre-review PR description authorship check for `ctx`.

  For non-PR reviews (`ctx.pr_number == nil`) or empty PR descriptions, returns
  `:continue` immediately without making any model or network calls.

  Returns:
    * `:continue` - proceed with the code review.
    * `{:stop, :commented}` - posted the human-rewrite comment to the PR and stopped.
    * `{:stop, :cancelled}` - user cancelled the review without commenting.
    * `{:error, reason}` - failed to post the requested PR comment.
  """
  @spec check_before_review(map(), pid() | nil, keyword()) ::
          :continue | {:stop, :commented | :cancelled} | {:error, String.t()}
  def check_before_review(ctx, session_pid, opts \\ []) do
    if is_nil(Map.get(ctx, :pr_number)) or blank?(Map.get(ctx, :pr_body)) do
      :continue
    else
      io_puts = Keyword.get(opts, :io_puts, &IO.puts/1)
      provider_opts = provider_options_for(session_pid)
      verdict = analyze(ctx, provider_opts, opts)

      if verdict.full_ai do
        prompt_user_for_ai_description(ctx, verdict, io_puts, opts)
      else
        :continue
      end
    end
  end

  @doc """
  Analyzes whether the PR description in `ctx` was written in full by an AI assistant.
  """
  @spec analyze(map(), keyword(), keyword()) :: verdict()
  def analyze(ctx, provider_opts \\ [], opts \\ []) do
    body = to_string(Map.get(ctx, :pr_body) || "")

    if String.trim(body) == "" do
      %{full_ai: false, confidence: "high", reason: "PR description is empty"}
    else
      case heuristic_check(ctx) do
        {:full_ai, reason} ->
          %{full_ai: true, confidence: "high", reason: reason}

        :unknown ->
          llm_check(ctx, provider_opts, opts)
      end
    end
  end

  @doc false
  @spec heuristic_check(map()) :: {:full_ai, String.t()} | :unknown
  def heuristic_check(ctx) do
    author = to_string(Map.get(ctx, :pr_author) || "")
    author_down = String.downcase(author)
    author_is_bot = Map.get(ctx, :pr_author_is_bot, false) == true
    text = "#{Map.get(ctx, :pr_title) || ""}\n#{Map.get(ctx, :pr_body) || ""}"

    cond do
      MapSet.member?(@ai_bot_logins, author_down) ->
        {:full_ai, "PR author '#{author}' is a known AI assistant account"}

      author_is_bot and
          String.contains?(author_down, ["ai", "copilot", "claude", "gpt", "devin", "codex"]) ->
        {:full_ai, "PR author '#{author}' is an AI bot account"}

      Enum.any?(@ai_signature_patterns, &Regex.match?(&1, text)) ->
        {:full_ai, "PR description contains an explicit AI-generation attribution"}

      true ->
        :unknown
    end
  end

  defp llm_check(ctx, provider_opts, opts) do
    chat_fn = Keyword.get(opts, :chat_fn, &DeepSeekAPI.chat_completion/3)

    messages = [
      %{
        "role" => "system",
        "content" => """
        You classify whether a GitHub Pull Request description was written in its entirety by an AI assistant (full-AI) rather than by a human developer.
        Distinguish carefully: a normal human-written PR using a repository template, bullet points, or light proofreading is NOT full-AI.
        Flag `full_ai: true` only when the description strongly exhibits unedited end-to-end LLM generation (exhaustive formulaic boilerplate, robotic self-congratulatory summary prose, synthetic checklists/tables detached from human voice, or explicit AI attribution).
        Respond with ONLY a valid JSON object matching:
        {"full_ai": true | false, "confidence": "high" | "medium" | "low", "reason": "one concise sentence"}
        """
      },
      %{
        "role" => "user",
        "content" => """
        PR ##{Map.get(ctx, :pr_number)}
        Author: #{Map.get(ctx, :pr_author) || "unknown"} (bot: #{Map.get(ctx, :pr_author_is_bot, false)})
        Title: #{Map.get(ctx, :pr_title) || ""}

        Description:
        #{Map.get(ctx, :pr_body) || ""}
        """
      }
    ]

    case chat_fn.(messages, [], provider_opts) do
      {:ok, %{content: content}} when is_binary(content) ->
        parse_verdict(content)

      _ ->
        %{full_ai: false, confidence: "low", reason: "AI description check unavailable"}
    end
  rescue
    _ ->
      %{full_ai: false, confidence: "low", reason: "AI description check failed"}
  end

  @doc false
  @spec parse_verdict(String.t()) :: verdict()
  def parse_verdict(content) when is_binary(content) do
    json_str = extract_json_object(content)

    case Json.decode(json_str) do
      {:ok, %{"full_ai" => full_ai?} = map} when is_boolean(full_ai?) ->
        confidence =
          map
          |> Map.get("confidence", "medium")
          |> to_string()
          |> String.downcase()

        reason =
          map
          |> Map.get("reason", "classified by model")
          |> to_string()
          |> String.trim()

        effective_full_ai? = full_ai? and confidence in ["high", "medium"]

        %{
          full_ai: effective_full_ai?,
          confidence: confidence,
          reason: if(reason == "", do: "classified by model", else: reason)
        }

      _ ->
        %{full_ai: false, confidence: "low", reason: "inconclusive classification output"}
    end
  end

  defp prompt_user_for_ai_description(ctx, verdict, io_puts, opts) do
    draft = default_rewrite_comment()

    question = """
    PR ##{ctx.pr_number} description appears to be fully AI-generated (#{verdict.reason}).

    Draft comment if you choose to reject:
    ---
    #{draft}
    ---
    Would you like to continue with the code review, or drop a comment asking for a human rewrite?
    """

    case Interaction.ask(:pr_ai_description, %{
           question: String.trim(question),
           comment: draft,
           pr_number: ctx.pr_number,
           verdict: verdict,
           cwd: Map.get(ctx, :cwd, ".")
         }) do
      :approve ->
        io_puts.(
          Formatter.format_info(
            "Continuing code review for PR ##{ctx.pr_number} despite suspected AI-generated description."
          )
        )

        :continue

      {:answer, comment} when is_binary(comment) ->
        trimmed = String.trim(comment)

        if trimmed == "" do
          io_puts.(Formatter.format_info("Cancelled PR ##{ctx.pr_number} review."))
          {:stop, :cancelled}
        else
          post_comment(ctx, trimmed, io_puts, opts)
        end

      _ ->
        io_puts.(Formatter.format_info("Cancelled PR ##{ctx.pr_number} review."))
        {:stop, :cancelled}
    end
  end

  defp post_comment(ctx, comment, io_puts, opts) do
    post_fn =
      Keyword.get(opts, :post_comment_fn, fn pr_num, body, cwd ->
        PRReview.post_to_github_pr(pr_num, body, cwd)
      end)

    case post_fn.(ctx.pr_number, comment, Map.get(ctx, :cwd, ".")) do
      {:ok, _} ->
        io_puts.(
          Formatter.format_success(
            "Posted human-rewrite request comment on PR ##{ctx.pr_number}. Skipping code review."
          )
        )

        {:stop, :commented}

      {:error, reason} ->
        io_puts.(
          Formatter.format_error("Failed to post comment on PR ##{ctx.pr_number}: #{reason}")
        )

        {:error, reason}
    end
  end

  defp provider_options_for(pid) when is_pid(pid) do
    Session.provider_options(pid)
  catch
    :exit, _ -> []
  end

  defp provider_options_for(_), do: []

  defp blank?(nil), do: true
  defp blank?(str) when is_binary(str), do: String.trim(str) == ""
  defp blank?(_), do: true

  defp extract_json_object(content) do
    trimmed = String.trim(content)

    case Regex.run(~r/```(?:json)?\s*\n(.*?)\n```/s, trimmed) do
      [_, inner] ->
        String.trim(inner)

      _ ->
        case Regex.run(~r/\{.*\}/s, trimmed) do
          [obj] -> obj
          _ -> trimmed
        end
    end
  end
end
