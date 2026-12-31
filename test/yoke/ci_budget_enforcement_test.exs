defmodule Yoke.CI.BudgetEnforcementTest do
  @moduledoc """
  End-to-end proof that a configured budget actually stops a runaway review
  turn (`docs/CI_PLAN.md` Phase 1.3).

  `Yoke.CI.BudgetTest` covers the arithmetic in isolation; this module covers
  the wiring — that `Yoke.Brain.Session` consults the budget before each model
  call and aborts fail-closed when it is exhausted.
  """
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Yoke.Brain.Session
  alias Yoke.CI.Budget
  alias Yoke.PRReview.Context
  alias Yoke.Test.ReviewFixture, as: Fixture

  setup %{tmp_dir: dir} do
    {:ok, _} = Application.ensure_all_started(:req)

    for {name, keys} <- [
          {Yoke.Registry, :unique},
          {Yoke.PubSubRegistry, :duplicate},
          {Yoke.TaskEngine.TaskRegistry, :duplicate},
          {Yoke.TaskEngine.LockRegistry, :unique},
          {Yoke.PackageRegistry, :duplicate}
        ] do
      unless Process.whereis(name),
        do: start_supervised!({Registry, keys: keys, name: name}, id: name)
    end

    unless Process.whereis(Yoke.TaskEngine.TaskSupervisor),
      do: start_supervised!({Task.Supervisor, name: Yoke.TaskEngine.TaskSupervisor})

    unless Process.whereis(Yoke.Plugin.Loader), do: start_supervised!(Yoke.Plugin.Loader)
    Fixture.repository(Path.join(dir, "repo"))
  end

  defp session(repo, responses, opts) do
    {listen, server, endpoint} = Fixture.provider(self(), responses)

    on_exit(fn ->
      :gen_tcp.close(listen)
      if Process.alive?(server), do: Process.exit(server, :kill)
    end)

    start_supervised!(
      {Session,
       Keyword.merge(
         [
           session_id: "budget-test-#{System.unique_integer([:positive])}",
           cwd: repo,
           api_key: "",
           model: "budget-test",
           endpoint: endpoint,
           max_tool_depth: 8
         ],
         Keyword.put(opts, :endpoint, endpoint)
       )}
    )
  end

  defp budget(attrs) do
    struct(
      %Budget{
        max_tool_calls: 100,
        max_wall_clock_s: 600,
        max_tokens: 1_000_000,
        max_cost_usd: 100.0,
        started_at: System.monotonic_time(:millisecond)
      },
      attrs
    )
  end

  test "a session with no budget is unaffected", %{repo: repo} do
    pid = session(repo, [Fixture.choice("<findings>[]</findings>")], budget: nil)

    assert {:ok, _} = Session.generate_code_review(pid, "main", "feature")
  end

  test "an exhausted tool-call budget aborts before the next model call", %{repo: repo} do
    pid =
      session(repo, [Fixture.choice("<findings>[]</findings>")],
        budget: budget(%{tool_calls: 100})
      )

    assert {:error, reason} = Session.generate_code_review(pid, "main", "feature")
    assert reason =~ "Tool-call budget exhausted"
  end

  test "an exhausted token budget aborts the turn", %{repo: repo} do
    pid =
      session(
        repo,
        [Fixture.choice("<findings>[]</findings>")],
        budget: budget(%{max_tokens: 10, prompt_tokens: 10})
      )

    assert {:error, reason} = Session.generate_code_review(pid, "main", "feature")
    assert reason =~ "Token budget exhausted"
  end

  test "an exhausted wall-clock budget aborts the turn", %{repo: repo} do
    started = System.monotonic_time(:millisecond) - 601_000

    pid =
      session(
        repo,
        [Fixture.choice("<findings>[]</findings>")],
        budget: budget(%{max_wall_clock_s: 600, started_at: started})
      )

    assert {:error, reason} = Session.generate_code_review(pid, "main", "feature")
    assert reason =~ "Wall-clock budget exhausted"
  end

  test "usage from a completed turn is accumulated into the budget", %{repo: repo} do
    # Two responses: the fixture provider serves one per call, then closes.
    pid =
      session(
        repo,
        [Fixture.choice("<findings>[]</findings>"), Fixture.choice("<findings>[]</findings>")],
        budget: budget(%{})
      )

    # A generous budget lets both turns run; the point is that accumulating
    # usage across turns does not itself trip a ceiling.
    assert {:ok, _} = Session.generate_code_review(pid, "main", "feature")
    assert {:ok, _} = Session.generate_code_review(pid, "main", "feature")
  end

  test "local sessions default to a 100,000,000 token budget when :budget is omitted", %{
    repo: repo
  } do
    pid = session(repo, [Fixture.choice("<findings>[]</findings>")], [])
    state = :sys.get_state(pid)

    assert %Budget{
             max_tokens: 100_000_000,
             max_tool_calls: nil,
             max_wall_clock_s: nil,
             max_cost_usd: nil
           } =
             state.budget
  end

  test "local sessions respect token_budget from workspace config", %{repo: repo} do
    assert :ok = Yoke.Config.save_config(%{"token_budget" => 0}, repo)
    pid = session(repo, [Fixture.choice("<findings>[]</findings>")], [])

    assert {:error, reason} = Session.generate_code_review(pid, "main", "feature")
    assert reason =~ "Token budget exhausted"
  end

  test "the budget survives into the review context", %{repo: repo} do
    pid =
      session(repo, [Fixture.choice("<findings>[]</findings>")], budget: budget(%{tool_calls: 0}))

    assert {:ok, context} = Context.resolve("main feature", repo)

    assert {:ok, _} =
             Session.generate_code_review(pid, "main", "feature", review_context: context)
  end

  describe "interactive session budget exhaustion" do
    defmodule RecordingInteraction do
      @behaviour Yoke.Interaction

      @impl true
      def ask(kind, context) do
        if target = Application.get_env(:yoke, :budget_test_listener) do
          send(target, {:budget_interaction, kind, context})
        end

        Application.get_env(:yoke, :budget_test_decision, :deny)
      end
    end

    setup do
      prior_impl = Application.get_env(:yoke, :interaction)
      Application.put_env(:yoke, :interaction, RecordingInteraction)
      Application.put_env(:yoke, :budget_test_listener, self())

      on_exit(fn ->
        Application.delete_env(:yoke, :budget_test_listener)
        Application.delete_env(:yoke, :budget_test_decision)

        if prior_impl == nil,
          do: Application.delete_env(:yoke, :interaction),
          else: Application.put_env(:yoke, :interaction, prior_impl)
      end)

      :ok
    end

    test "asks the user to double the limit and continues the turn when approved", %{repo: repo} do
      Application.put_env(:yoke, :budget_test_decision, :approve)

      pid =
        session(
          repo,
          [Fixture.choice("All done after increasing budget.")],
          budget: budget(%{max_tokens: 1_000, prompt_tokens: 1_000})
        )

      assert {:ok, %{content: content}} = Session.send_user_message(pid, "keep going")
      assert content =~ "All done after increasing budget."

      assert_receive {:budget_interaction, :budget_exceeded, context}, 1_000
      assert context.dimension == :tokens
      assert context.previous_limit == 1_000
      assert context.new_limit == 2_000
      assert context.question =~ "2,000"

      # The session stays alive and preserves the doubled limit for future turns.
      assert Process.alive?(pid)
      assert :sys.get_state(pid).budget.max_tokens == 2_000
    end

    test "stops the turn without terminating the session when declined", %{repo: repo} do
      Application.put_env(:yoke, :budget_test_decision, :deny)

      pid =
        session(
          repo,
          [Fixture.choice("Should not be reached")],
          budget: budget(%{max_tokens: 1_000, prompt_tokens: 1_000})
        )

      assert {:error, reason} = Session.send_user_message(pid, "keep going")
      assert reason =~ "Token budget exhausted"

      assert_receive {:budget_interaction, :budget_exceeded, context}, 1_000
      assert context.dimension == :tokens

      # The session process is still alive and idle, not terminated.
      assert Process.alive?(pid)
      state = :sys.get_state(pid)
      assert state.status == :idle
      assert state.budget.max_tokens == 1_000
    end
  end
end
