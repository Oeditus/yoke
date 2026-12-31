defmodule Yoke.CI.BudgetTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  alias Yoke.CI.Budget

  defp budget(attrs) do
    struct(
      %Budget{
        max_tool_calls: 10,
        max_wall_clock_s: 60,
        max_tokens: 1000,
        max_cost_usd: 1.0,
        started_at: System.monotonic_time(:millisecond)
      },
      attrs
    )
  end

  describe "from_policy/2" do
    test "reads every ceiling from the policy file", %{tmp_dir: dir} do
      Yoke.Interaction.Policy.write(dir, %{
        "max_tool_calls" => 5,
        "max_wall_clock_s" => 30,
        "max_tokens" => 500,
        "max_cost_usd" => 0.25
      })

      b = Budget.from_policy(dir)

      assert b.max_tool_calls == 5
      assert b.max_wall_clock_s == 30
      assert b.max_tokens == 500
      assert b.max_cost_usd == 0.25
    end

    test "falls back to defaults with no policy file", %{tmp_dir: dir} do
      b = Budget.from_policy(dir)

      assert b.max_tool_calls == 120
      assert b.max_wall_clock_s == 900
      assert b.max_tokens == 100_000_000
      assert b.max_cost_usd == 2.0
    end

    test "explicit options override the policy", %{tmp_dir: dir} do
      Yoke.Interaction.Policy.write(dir, %{"max_cost_usd" => 5.0, "max_tokens" => 50_000})
      b = Budget.from_policy(dir, max_cost_usd: 0.1, max_tokens: 1_000)

      assert b.max_cost_usd == 0.1
      assert b.max_tokens == 1_000
    end

    test "nil options preserve the policy ceilings and :unlimited lifts them", %{tmp_dir: dir} do
      Yoke.Interaction.Policy.write(dir, %{"max_cost_usd" => 5.0, "max_tokens" => 50_000})

      b_preserved = Budget.from_policy(dir, max_cost_usd: nil, max_tokens: nil)
      assert b_preserved.max_cost_usd == 5.0
      assert b_preserved.max_tokens == 50_000

      b_unlimited = Budget.from_policy(dir, max_cost_usd: :unlimited, max_tokens: :unlimited)
      assert b_unlimited.max_cost_usd == nil
      assert b_unlimited.max_tokens == nil
    end

    test "reads per-million token prices from repo .yoke/config.json", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, ".yoke"))

      File.write!(
        Path.join(dir, ".yoke/config.json"),
        Yoke.Json.encode!(%{
          "price_per_million_prompt_tokens" => 1.5,
          "price_per_million_completion_tokens" => 3.0
        })
      )

      b = Budget.from_policy(dir)
      assert b.prompt_price == 1.5
      assert b.completion_price == 3.0
    end

    test "starts the wall clock" do
      b = Budget.from_policy(".")
      assert is_integer(b.started_at)
    end
  end

  describe "check/1 — tool calls" do
    test "passes below the ceiling" do
      assert :ok = Budget.check(budget(%{tool_calls: 9}))
    end

    test "fails at the ceiling (fail-closed)" do
      assert {:error, reason} = Budget.check(budget(%{tool_calls: 10}))
      assert reason =~ "Tool-call budget exhausted"
      assert reason =~ "10/10"
    end

    test "fails above the ceiling" do
      assert {:error, _} = Budget.check(budget(%{tool_calls: 11}))
    end

    test "a nil ceiling means unlimited" do
      assert :ok = Budget.check(budget(%{max_tool_calls: nil, tool_calls: 1_000_000}))
    end
  end

  describe "check/1 — tokens" do
    test "passes below the ceiling" do
      assert :ok = Budget.check(budget(%{prompt_tokens: 400, completion_tokens: 599}))
    end

    test "fails at the ceiling" do
      assert {:error, reason} =
               Budget.check(budget(%{prompt_tokens: 500, completion_tokens: 500}))

      assert reason =~ "Token budget exhausted"
      assert reason =~ "1000/1000"
    end
  end

  describe "check/1 — cost" do
    test "passes below the ceiling" do
      # 1M prompt tokens at $0.01/M (100M tokens per $1 USD) is $0.01, well under $1.00.
      # The token ceiling is lifted so this test observes the cost check specifically.
      assert :ok = Budget.check(budget(%{prompt_tokens: 1_000_000, max_tokens: nil}))
    end

    test "fails at the ceiling" do
      # 100M completion tokens at $0.01/M is $1.00; 101M is $1.01 > $1.00.
      assert {:error, reason} =
               Budget.check(budget(%{completion_tokens: 101_000_000, max_tokens: nil}))

      assert reason =~ "Cost budget exhausted"
    end

    test "defaults to 100,000,000 tokens per 1 USD" do
      b = budget(%{prompt_tokens: 50_000_000, completion_tokens: 50_000_000})
      assert_in_delta Budget.cost_usd(b), 1.0, 0.0001
    end

    test "uses the configured per-million prices" do
      b = budget(%{prompt_tokens: 1_000_000, prompt_price: 2.0, completion_price: 0.0})
      assert_in_delta Budget.cost_usd(b), 2.0, 0.0001
    end
  end

  describe "check/1 — wall clock" do
    test "passes when the run is young" do
      assert :ok = Budget.check(budget(%{started_at: System.monotonic_time(:millisecond)}))
    end

    test "fails once the ceiling has elapsed" do
      started = System.monotonic_time(:millisecond) - 61_000
      assert {:error, reason} = Budget.check(budget(%{started_at: started}))
      assert reason =~ "Wall-clock budget exhausted"
    end

    test "a budget with no start time reports zero elapsed" do
      assert Budget.elapsed_s(budget(%{started_at: nil})) == 0
    end
  end

  describe "check/1 — precedence" do
    test "names the first exhausted budget in a stable order" do
      b = budget(%{tool_calls: 10, prompt_tokens: 5000})
      assert {:error, reason} = Budget.check(b)
      assert reason =~ "Tool-call budget"
    end
  end

  describe "recording" do
    test "record_tool_call/1 increments" do
      b = budget(%{tool_calls: 0}) |> Budget.record_tool_call() |> Budget.record_tool_call()
      assert b.tool_calls == 2
    end

    test "record_usage/2 accumulates atom-keyed usage" do
      b = Budget.record_usage(budget(%{}), %{prompt_tokens: 10, completion_tokens: 5})
      assert b.prompt_tokens == 10
      assert b.completion_tokens == 5
      assert Budget.total_tokens(b) == 15
    end

    test "record_usage/2 accumulates string-keyed usage" do
      b = Budget.record_usage(budget(%{}), %{"prompt_tokens" => 7, "completion_tokens" => 3})
      assert Budget.total_tokens(b) == 10
    end

    test "record_usage/2 tolerates nil and malformed usage" do
      assert Budget.total_tokens(Budget.record_usage(budget(%{}), nil)) == 0
      assert Budget.total_tokens(Budget.record_usage(budget(%{}), %{})) == 0
      assert Budget.total_tokens(Budget.record_usage(budget(%{}), %{prompt_tokens: "x"})) == 0
      assert Budget.total_tokens(Budget.record_usage(budget(%{}), %{prompt_tokens: -5})) == 0
    end
  end

  describe "increase_exceeded/2" do
    test "returns :ok when no ceiling is exceeded" do
      assert :ok = Budget.increase_exceeded(budget(%{}))
    end

    test "doubles an exhausted token ceiling and restores headroom" do
      b = budget(%{max_tokens: 1_000, prompt_tokens: 600, completion_tokens: 400})
      assert {:ok, updated, info} = Budget.increase_exceeded(b)

      assert info.dimension == :tokens
      assert info.previous_limit == 1_000
      assert info.new_limit == 2_000
      assert info.formatted_previous_limit == "1,000"
      assert info.formatted_new_limit == "2,000"
      assert updated.max_tokens == 2_000
      assert :ok = Budget.check(updated)
    end

    test "doubles an exhausted tool-call ceiling" do
      b = budget(%{max_tool_calls: 10, tool_calls: 10})
      assert {:ok, updated, info} = Budget.increase_exceeded(b)

      assert info.dimension == :tool_calls
      assert updated.max_tool_calls == 20
      assert :ok = Budget.check(updated)
    end

    test "doubles an exhausted cost ceiling" do
      b =
        budget(%{
          max_cost_usd: 1.0,
          max_tokens: nil,
          prompt_tokens: 1_000_000,
          prompt_price: 1.0
        })

      assert {:ok, updated, info} = Budget.increase_exceeded(b)

      assert info.dimension == :cost_usd
      assert updated.max_cost_usd == 2.0
      assert info.formatted_new_limit == "$2.0000"
      assert :ok = Budget.check(updated)
    end

    test "doubles an exhausted wall-clock ceiling" do
      started = System.monotonic_time(:millisecond) - 61_000
      b = budget(%{max_wall_clock_s: 60, started_at: started})
      assert {:ok, updated, info} = Budget.increase_exceeded(b)

      assert info.dimension == :wall_clock_s
      assert updated.max_wall_clock_s == 120
      assert :ok = Budget.check(updated)
    end

    test "grants headroom even when ceiling is 0 or usage overshot by more than 2x" do
      zero = budget(%{max_tokens: 0, prompt_tokens: 0})
      assert {:ok, updated_zero, _info} = Budget.increase_exceeded(zero)
      assert updated_zero.max_tokens > 0
      assert :ok = Budget.check(updated_zero)

      overshot = budget(%{max_tokens: 100, prompt_tokens: 500})
      assert {:ok, updated_overshot, _info} = Budget.increase_exceeded(overshot)
      assert updated_overshot.max_tokens == 1_000
      assert :ok = Budget.check(updated_overshot)
    end
  end

  describe "to_report/1" do
    test "exposes every dimension for the artifact" do
      report = Budget.to_report(budget(%{tool_calls: 3, prompt_tokens: 100}))

      assert report["tool_calls"] == 3
      assert report["max_tool_calls"] == 10
      assert report["total_tokens"] == 100
      assert report["max_tokens"] == 1000
      assert is_float(report["cost_usd"])
      assert is_integer(report["elapsed_s"])
    end
  end
end
