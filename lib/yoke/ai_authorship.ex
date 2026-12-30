defmodule Yoke.AIAuthorship do
  @moduledoc """
  Shared AI-authorship detection helpers used by both `/resolve` (GitHub issues)
  and `/review` (Pull Request descriptions).

  Combines deterministic bot-login and attribution-signature heuristics with
  JSON extraction and session-scoped provider-option resolution.
  """

  alias Yoke.Brain.Session
  alias Yoke.Json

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

  @doc """
  Checks deterministic bot-account and explicit AI-attribution heuristics.

  `subject` is a short label such as `"issue"` or `"PR"` used in the returned
  reason string.
  """
  @spec heuristic_check(String.t(), boolean(), String.t(), String.t()) ::
          {:ai, String.t()} | :unknown
  def heuristic_check(author, author_is_bot?, text, subject \\ "issue")
      when is_binary(author) and is_boolean(author_is_bot?) and is_binary(text) do
    author_down = String.downcase(author)

    cond do
      MapSet.member?(@ai_bot_logins, author_down) ->
        {:ai, "#{subject} author '#{author}' is a known AI assistant account"}

      author_is_bot? and
          String.contains?(author_down, ["ai", "copilot", "claude", "gpt", "devin", "codex"]) ->
        {:ai, "#{subject} author '#{author}' is an AI bot account"}

      Enum.any?(@ai_signature_patterns, &Regex.match?(&1, text)) ->
        {:ai, "#{subject} body contains an explicit AI-generation attribution"}

      true ->
        :unknown
    end
  end

  @doc """
  Parses an LLM JSON classification response containing `flag_key` (e.g.
  `"ai_generated"` or `"full_ai"`), `"confidence"`, and `"reason"`.

  Requires `"high"` or `"medium"` confidence to return `true`.
  """
  @spec parse_classification(String.t(), String.t()) ::
          %{detected: boolean(), confidence: String.t(), reason: String.t()}
  def parse_classification(content, flag_key)
      when is_binary(content) and is_binary(flag_key) do
    json_str = extract_json_object(content)

    case Json.decode(json_str) do
      {:ok, %{^flag_key => flag} = map} when is_boolean(flag) ->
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

        effective? = flag and confidence in ["high", "medium"]

        %{
          detected: effective?,
          confidence: confidence,
          reason: if(reason == "", do: "classified by model", else: reason)
        }

      _ ->
        %{detected: false, confidence: "low", reason: "inconclusive classification output"}
    end
  end

  @doc "Extracts the first JSON object or fenced JSON block from a model response."
  @spec extract_json_object(String.t()) :: String.t()
  def extract_json_object(content) when is_binary(content) do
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

  @doc "Safely retrieves session-scoped provider options, or `[]` if unavailable."
  @spec provider_options_for(pid() | nil) :: keyword()
  def provider_options_for(pid) when is_pid(pid) do
    Session.provider_options(pid)
  catch
    :exit, _ -> []
  end

  def provider_options_for(_), do: []
end
