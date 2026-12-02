defmodule Yoke.PRReview.Accumulator do
  @moduledoc """
  Per-review-turn accumulator for structured code review findings.

  Allows the reviewer model to record, inspect, and withdraw findings
  incrementally during the read-only review loop. Every recorded finding is
  schema-validated and anchored to the reviewed diff immediately, so bad line
  numbers or self-retracting notes are caught while the model still has the
  relevant file open rather than failing the entire review at the end.
  """

  alias Yoke.PRReview.Context
  alias Yoke.PRReview.Findings

  @type state :: %{
          next_id: pos_integer(),
          findings: [map()],
          used?: boolean()
        }

  @doc "Starts an unlinked accumulator Agent for a single review turn."
  @spec start() :: {:ok, pid()} | {:error, term()}
  def start do
    Agent.start(fn -> %{next_id: 1, findings: [], used?: false} end)
  end

  @doc "Stops the accumulator Agent if it is still alive."
  @spec stop(pid() | nil) :: :ok
  def stop(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      Agent.stop(pid, :normal, 5_000)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  def stop(_), do: :ok

  @doc """
  Validates and records a finding against the pinned review context.

  Deduplicates by `{file, line, normalized_title}`: re-recording the same
  finding updates it in place and keeps its existing ID.
  """
  @spec record(pid(), map(), map()) :: {:ok, map(), :created | :updated} | {:error, String.t()}
  def record(pid, raw_finding, context) when is_pid(pid) and is_map(raw_finding) do
    next_id = Agent.get(pid, & &1.next_id)
    finding_with_id = Map.put(raw_finding, "id", next_id)

    with {:ok, normalized} <- Findings.validate_finding(finding_with_id, next_id),
         :ok <- Context.validate_finding(normalized, context) do
      Agent.get_and_update(pid, fn state ->
        dedup_key = dedup_key(normalized)

        case Enum.find_index(state.findings, &(dedup_key(&1) == dedup_key)) do
          nil ->
            updated_state = %{
              state
              | next_id: state.next_id + 1,
                findings: state.findings ++ [normalized],
                used?: true
            }

            {{:ok, normalized, :created}, updated_state}

          idx ->
            existing = Enum.at(state.findings, idx)
            replaced = %{normalized | id: existing.id}

            updated_state = %{
              state
              | findings: List.replace_at(state.findings, idx, replaced),
                used?: true
            }

            {{:ok, replaced, :updated}, updated_state}
        end
      end)
    end
  end

  @doc "Withdraws a previously recorded finding by its integer ID."
  @spec withdraw(pid(), integer()) :: {:ok, map()} | {:error, String.t()}
  def withdraw(pid, id) when is_pid(pid) and is_integer(id) and id > 0 do
    Agent.get_and_update(pid, fn state ->
      case Enum.split_with(state.findings, &(&1.id == id)) do
        {[removed], remaining} ->
          {{:ok, removed}, %{state | findings: remaining, used?: true}}

        {[], _} ->
          {{:error, "No recorded finding with id #{id}."}, state}
      end
    end)
  end

  def withdraw(_pid, _id), do: {:error, "Finding id must be a positive integer."}

  @doc "Returns all currently accumulated findings in recording order, with sequential IDs."
  @spec list(pid() | nil) :: [map()]
  def list(pid) when is_pid(pid) do
    Agent.get(pid, & &1.findings)
  catch
    :exit, _ -> []
  end

  def list(_), do: []

  @doc "Returns true if the model interacted with the accumulator during this review."
  @spec used?(pid() | nil) :: boolean()
  def used?(pid) when is_pid(pid) do
    Agent.get(pid, & &1.used?)
  catch
    :exit, _ -> false
  end

  def used?(_), do: false

  defp dedup_key(finding) do
    title =
      finding.title
      |> to_string()
      |> String.downcase()
      |> String.trim()

    {finding.file, finding.line, title}
  end
end
