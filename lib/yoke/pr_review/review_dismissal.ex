defmodule Yoke.PRReview.ReviewDismissal do
  @moduledoc false

  alias Yoke.Json
  alias Yoke.PRReview.Context

  @marker "<!-- yoke:code-review:v1 -->"

  def marker, do: @marker

  def dismiss(%{pr_number: nil}, _result), do: :ok
  def dismiss(%{repository: nil}, _result), do: :ok

  # A comment that stands in for a refused change request is the review's
  # verdict, not a clean pass, so it must never dismiss an earlier one. Only a
  # real supersession attempt is an error; a downgraded review with nothing to
  # dismiss is a successful post.
  def dismiss(context, %{event: "COMMENT", downgraded_from: "REQUEST_CHANGES"} = result) do
    if supersession_candidate?(context, result) do
      {:error,
       "The review was posted as a comment because GitHub refuses change requests on your own pull request; " <>
         "an earlier change request was not dismissed. Dismiss it manually if it is obsolete."}
    else
      :ok
    end
  end

  # Use identity from the posted review, not /user: installation tokens do not
  # support that endpoint. Review IDs also protect newer concurrent reviews.
  def dismiss(context, %{review_id: id, reviewer_id: reviewer_id})
      when is_integer(id) and is_integer(reviewer_id) do
    endpoint = "repos/#{context.repository}/pulls/#{context.pr_number}/reviews"

    with {:ok, reviews} <- list_reviews(endpoint, context.cwd) do
      reviews
      |> Enum.filter(&superseded?(&1, id, reviewer_id))
      |> Enum.reduce_while(:ok, fn review, :ok ->
        with :ok <- Context.verify_current(context),
             :ok <- dismiss_review(endpoint, review["id"], context.cwd) do
          {:cont, :ok}
        else
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  def dismiss(_context, _result) do
    {:error,
     "Clean review posted, but GitHub returned no review identity; previous Yoke change requests were not dismissed."}
  end

  # True when an earlier Yoke change request by this identity would have been
  # dismissed. Listing failures stay silent here: the downgraded review already
  # posted, and a listing error must not turn it into a failure.
  defp supersession_candidate?(context, %{review_id: id, reviewer_id: reviewer_id})
       when is_integer(id) and is_integer(reviewer_id) do
    endpoint = "repos/#{context.repository}/pulls/#{context.pr_number}/reviews"

    case list_reviews(endpoint, context.cwd) do
      {:ok, reviews} -> Enum.any?(reviews, &superseded?(&1, id, reviewer_id))
      {:error, _reason} -> false
    end
  end

  defp supersession_candidate?(_context, _result), do: false

  defp superseded?(review, current_id, reviewer_id) do
    id = review["id"]
    body = review["body"] || ""

    is_integer(id) and id < current_id and
      review["state"] == "CHANGES_REQUESTED" and
      get_in(review, ["user", "id"]) == reviewer_id and
      (String.contains?(body, @marker) or legacy_review?(body))
  end

  defp legacy_review?(body) do
    String.starts_with?(body, "## \u{1FAA2} Review from ") and
      String.contains?(body, "**Code review: Changes requested**") and
      String.contains?(body, "There are some comments left. Please address the reported issues.")
  end

  defp list_reviews(endpoint, cwd) do
    case System.cmd("gh", ["api", "#{endpoint}?per_page=100", "--paginate", "--slurp"],
           cd: cwd,
           stderr_to_stdout: true
         ) do
      {out, 0} ->
        case Json.decode(out) do
          {:ok, pages} when is_list(pages) ->
            if Enum.all?(pages, &(is_list(&1) and Enum.all?(&1, fn r -> is_map(r) end))) do
              {:ok, Enum.concat(pages)}
            else
              {:error,
               "Could not parse GitHub review pages; previous Yoke change requests remain."}
            end

          _ ->
            {:error, "Could not parse GitHub review pages; previous Yoke change requests remain."}
        end

      {out, _} ->
        {:error, "Could not list previous Yoke reviews: #{String.trim(out)}"}
    end
  end

  defp dismiss_review(endpoint, id, cwd) do
    args = [
      "api",
      "-X",
      "PUT",
      "#{endpoint}/#{id}/dismissals",
      "-f",
      "message=Superseded by a successful Yoke review with no actionable issues."
    ]

    case System.cmd("gh", args, cd: cwd, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, _} -> {:error, "Could not dismiss Yoke review #{id}: #{String.trim(out)}"}
    end
  end
end
