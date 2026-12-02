defmodule Yoke.PRReview.Findings do
  @moduledoc """
  Parses and validates structured review findings without interpreting review prose.

  Explicit `<findings>` envelopes and legacy `json findings` fences take precedence
  over generic JSON fences. JSON is decoded before its closing delimiter is read,
  so delimiters appearing inside JSON strings cannot truncate a finding.
  """

  @marker ~r/<findings>|^[ \t]*```json(?:[ \t]+findings)?[ \t]*(?:\r?\n|\z)/m
  @closing_fence ~r/\A[ \t]*```[ \t]*(?:\r?\n|\z)/
  @skip_fence ~r/^[ \t]*```[ \t]*(?:\r?\n|\z)/m
  @payload_hint ~r/<\/?findings\b|^[ \t]*```json\b/m
  @missing_payload "No valid structured findings payload found."
  @severities ~w(high medium low info)

  @doc """
  Parses a completed review response. Nonempty prose without a findings payload
  means no issues; blank responses and malformed payloads remain errors.

  Callers must reject incomplete provider responses and API errors before using
  this function. `parse/1` remains strict for structured-payload validation.
  """
  @spec parse_review(term()) :: {:ok, [map()]} | {:error, String.t()}
  def parse_review(text) do
    case parse(text) do
      {:error, @missing_payload} = error ->
        if String.trim(text) != "" and not Regex.match?(@payload_hint, text),
          do: {:ok, []},
          else: error

      result ->
        result
    end
  end

  @doc """
  Returns normalized atom-keyed findings, or a diagnostic for invalid input.

  Missing `kind` supports legacy informational praise without suggested fixes.
  Explicit endorsements never retain fix suggestions. No prose fallback is used.
  """
  @spec parse(term()) :: {:ok, [map()]} | {:error, String.t()}
  def parse(text) when is_binary(text) do
    if String.valid?(text) do
      with {:ok, explicit, generic} <- collect(text, [], []) do
        select_payload(explicit, generic)
      end
    else
      {:error, "Review output must be valid UTF-8."}
    end
  end

  def parse(_), do: {:error, "Review output must be a string."}

  defp collect(text, explicit, generic) do
    case Regex.run(@marker, text, return: :index) do
      [{offset, size}] ->
        marker = binary_part(text, offset, size)
        rest = binary_part(text, offset + size, byte_size(text) - offset - size)
        type = marker_type(marker)

        case decode_payload(rest, type) do
          {:ok, payload, tail} ->
            result = normalize(payload)

            if type == :generic do
              generic = if match?({:ok, _}, result), do: [result | generic], else: generic
              collect(tail, explicit, generic)
            else
              collect(tail, [result | explicit], generic)
            end

          :error when type == :generic ->
            collect(skip_generic(rest), explicit, generic)

          :error ->
            {:error, "Malformed explicit findings payload or missing closing delimiter."}
        end

      nil ->
        {:ok, explicit, generic}
    end
  end

  defp marker_type("<findings>"), do: :envelope

  defp marker_type(marker) do
    if String.contains?(marker, "findings"), do: :legacy, else: :generic
  end

  defp decode_payload(text, type) do
    # Prefix decoding delegates string escaping and JSON boundaries to OTP.
    # `null: nil` matches Yoke.Json's representation of nullable locations.
    {payload, _, tail} = :json.decode(text, nil, %{null: nil})

    case close_payload(String.trim_leading(tail), type) do
      {:ok, rest} -> {:ok, payload, rest}
      :error -> :error
    end
  rescue
    ArgumentError -> :error
    ErlangError -> :error
  end

  defp close_payload("</findings>" <> rest, :envelope), do: {:ok, rest}
  defp close_payload(_, :envelope), do: :error

  defp close_payload(text, _type) do
    case Regex.run(@closing_fence, text, return: :index) do
      [{0, size}] -> {:ok, binary_part(text, size, byte_size(text) - size)}
      nil -> :error
    end
  end

  defp skip_generic(text) do
    case Regex.run(@skip_fence, text, return: :index) do
      [{offset, size}] ->
        binary_part(text, offset + size, byte_size(text) - offset - size)

      nil ->
        ""
    end
  end

  defp select_payload([payload], _generic), do: payload

  defp select_payload([_, _ | _], _generic),
    do: {:error, "Multiple explicit findings payloads are ambiguous."}

  defp select_payload([], [payload]), do: payload

  defp select_payload([], [_, _ | _]),
    do: {:error, "Multiple generic findings payloads are ambiguous."}

  defp select_payload([], []), do: {:error, @missing_payload}

  defp normalize(payload) when is_list(payload) do
    payload
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {finding, index}, {:ok, acc} ->
      case validate_finding(finding, index) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, reason} -> {:halt, {:error, "Invalid finding at index #{index}: #{reason}"}}
      end
    end)
    |> case do
      {:ok, findings} -> {:ok, Enum.reverse(findings)}
      error -> error
    end
  end

  defp normalize(_), do: {:error, "Findings payload must be a JSON array."}

  @doc """
  Validates and normalizes a single string-keyed finding map.
  Returns `{:ok, normalized_finding}` or `{:error, diagnostic}`.
  """
  @spec validate_finding(term(), pos_integer()) :: {:ok, map()} | {:error, String.t()}
  def validate_finding(finding, index \\ 1)

  def validate_finding(finding, index) when is_map(finding) do
    id = Map.get(finding, "id", index)
    file = Map.get(finding, "file")
    line = normalize_line(Map.get(finding, "line"))
    title = Map.get(finding, "title")
    description = Map.get(finding, "description")
    severity = normalize_label(Map.get(finding, "severity"))
    fix = Map.get(finding, "fix_suggestion", "")
    patch = normalize_patch(Map.get(finding, "patch"))
    kind = finding_kind(finding, severity, fix)

    cond do
      not (is_integer(id) and id > 0) ->
        {:error, "id must be a positive integer."}

      not nullable_file?(file) ->
        {:error, "file must be a non-empty path string or null."}

      line == :invalid ->
        {:error, "line must be a positive integer or null."}

      not nonblank?(title) ->
        {:error, "title must be a non-empty string."}

      not nonblank?(description) ->
        {:error, "description must be a non-empty string."}

      severity not in @severities ->
        {:error, "severity must be one of: high, medium, low, info."}

      not is_binary(fix) ->
        {:error, "fix_suggestion must be a string."}

      patch == :invalid ->
        {:error, "patch must be a string or null."}

      kind not in ["issue", "endorsement"] ->
        {:error, "kind must be \"issue\" or \"endorsement\"."}

      self_retracting?(title, description) ->
        {:error,
         "self-retracting finding rejected; drop findings that your own reasoning refutes."}

      true ->
        base = %{
          id: id,
          file: file,
          line: line,
          title: title,
          description: description,
          severity: severity,
          kind: kind,
          fix_suggestion: if(kind == "endorsement", do: "", else: fix)
        }

        normalized =
          if kind == "issue" and is_binary(patch) do
            Map.put(base, :patch, patch)
          else
            base
          end

        {:ok, normalized}
    end
  end

  def validate_finding(_, _), do: {:error, "finding must be a JSON object."}

  # A finding whose own text retracts it is a false positive by its own
  # admission, so it is dropped rather than published.
  #
  # This is a deterministic guard, not a prompt instruction, because a prompt
  # rule alone is not enforcement: three of sixteen findings on a real review
  # published text like "This is fine; withdrawn." and "not a new regression."
  # The model reasons its way to the right conclusion and then ships the
  # reasoning instead of the conclusion.
  #
  # The patterns are deliberately narrow. They match a retraction as a
  # *conclusion* ("withdrawn." at the end, "this is fine", "no action needed"),
  # not the word appearing anywhere in a description. A bare `withdrawn` match
  # would discard a legitimate finding about code that retracts something —
  # which is exactly the case the test suite caught.
  @retraction_patterns [
    ~r/\bwithdrawn\b\s*\.?\s*$/i,
    ~r/\bthis finding is withdrawn\b/i,
    ~r/\bwithdraw(?:ing)? this finding\b/i,
    ~r/\bthis is fine\b/i,
    ~r/\bnot a (?:new )?regression\b/i,
    ~r/\bno action (?:is )?(?:needed|required)\b/i
  ]

  defp self_retracting?(title, description) do
    text = to_string(title) <> " " <> to_string(description)
    Enum.any?(@retraction_patterns, &Regex.match?(&1, text))
  end

  defp finding_kind(finding, severity, fix) do
    case Map.fetch(finding, "kind") do
      {:ok, kind} ->
        normalize_label(kind)

      :error ->
        if severity == "info" and is_binary(fix) and String.trim(fix) == "",
          do: "endorsement",
          else: "issue"
    end
  end

  defp normalize_label(value) when is_binary(value),
    do: value |> String.trim() |> String.downcase()

  defp normalize_label(_), do: nil

  defp normalize_line(nil), do: nil
  defp normalize_line(value) when is_integer(value) and value > 0, do: value

  defp normalize_line(value) when is_binary(value) do
    if Regex.match?(~r/\A[0-9]+\z/, value) do
      normalize_line(String.to_integer(value))
    else
      :invalid
    end
  end

  defp normalize_line(_), do: :invalid

  defp nullable_file?(nil), do: true
  defp nullable_file?(value), do: nonblank?(value)

  defp normalize_patch(nil), do: nil

  defp normalize_patch(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp normalize_patch(_), do: :invalid

  defp nonblank?(value), do: is_binary(value) and String.trim(value) != ""
end
