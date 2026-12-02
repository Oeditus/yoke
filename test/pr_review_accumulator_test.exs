defmodule Yoke.PRReview.AccumulatorTest do
  use ExUnit.Case, async: true

  alias Yoke.PRReview.Accumulator
  alias Yoke.PRReview.Tools

  defp context(store) do
    %{
      cwd: "/tmp/repo",
      head_sha: String.duplicate("a", 40),
      merge_base: String.duplicate("b", 40),
      raw_diff: "",
      changed_paths: MapSet.new(["lib/sample.ex", "lib/deleted.ex"]),
      valid_lines:
        MapSet.new([{"lib/sample.ex", 10}, {"lib/sample.ex", 11}, {"lib/sample.ex", 15}]),
      findings_store: store
    }
  end

  defp raw_issue(overrides \\ %{}) do
    Map.merge(
      %{
        "file" => "lib/sample.ex",
        "line" => 10,
        "title" => "Missing nil guard",
        "description" => "Passing `nil` crashes `handle/1`.",
        "kind" => "issue",
        "severity" => "high",
        "fix_suggestion" => "Add a guard clause."
      },
      overrides
    )
  end

  test "records validated findings with sequential IDs and deduplicates updates in place" do
    {:ok, store} = Accumulator.start()
    on_exit(fn -> Accumulator.stop(store) end)
    ctx = context(store)

    refute Accumulator.used?(store)
    assert Accumulator.list(store) == []

    assert {:ok, f1, :created} = Accumulator.record(store, raw_issue(), ctx)
    assert f1.id == 1
    assert Accumulator.used?(store)

    assert {:ok, f2, :created} =
             Accumulator.record(
               store,
               raw_issue(%{"line" => 15, "title" => "Unchecked error tuple"}),
               ctx
             )

    assert f2.id == 2

    # Updating the same {file, line, title} keeps ID 1
    assert {:ok, updated, :updated} =
             Accumulator.record(
               store,
               raw_issue(%{"description" => "Updated description."}),
               ctx
             )

    assert updated.id == 1
    assert updated.description == "Updated description."
    assert [%{id: 1, description: "Updated description."}, %{id: 2}] = Accumulator.list(store)
  end

  test "rejects off-diff lines, unknown files, and self-retracting findings with diagnostics" do
    {:ok, store} = Accumulator.start()
    on_exit(fn -> Accumulator.stop(store) end)
    ctx = context(store)

    assert {:ok, _, :created} = Accumulator.record(store, raw_issue(), ctx)

    assert {:error, msg} = Accumulator.record(store, raw_issue(%{"line" => 12}), ctx)
    assert msg =~ "not on the RIGHT side"
    assert msg =~ "10, 11, 15"

    assert {:error, msg} = Accumulator.record(store, raw_issue(%{"file" => "lib/other.ex"}), ctx)
    assert msg =~ "not in the reviewed diff"
    assert msg =~ "lib/sample.ex"

    assert {:error, msg} =
             Accumulator.record(
               store,
               raw_issue(%{"description" => "Actually this is fine; withdrawn."}),
               ctx
             )

    assert msg =~ "self-retracting"

    # Previously recorded finding remains intact
    assert [%{id: 1, title: "Missing nil guard"}] = Accumulator.list(store)
  end

  test "supports withdraw_finding and list_findings through PRReview.Tools" do
    {:ok, store} = Accumulator.start()
    on_exit(fn -> Accumulator.stop(store) end)
    ctx = context(store)

    assert {:ok, recorded_msg} = Tools.execute("record_finding", raw_issue(), ctx)
    assert recorded_msg =~ "Recorded finding #1"

    assert {:ok, listed} = Tools.execute("list_findings", %{}, ctx)
    assert listed =~ "#1 [issue/high] lib/sample.ex:10"

    assert {:ok, withdrew} = Tools.execute("withdraw_finding", %{"id" => 1}, ctx)
    assert withdrew =~ "Withdrew finding #1"

    assert {:ok, "No findings recorded yet."} = Tools.execute("list_findings", %{}, ctx)
    assert {:error, not_found} = Tools.execute("withdraw_finding", %{"id" => 99}, ctx)
    assert not_found =~ "No recorded finding with id 99"
  end
end
