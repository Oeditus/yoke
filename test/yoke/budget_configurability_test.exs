defmodule Yoke.BudgetConfigurabilityTest do
  # Not async: mutates process-wide environment variables and Application env.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  alias Yoke.CI.Budget
  alias Yoke.Config
  alias Yoke.Config.CI, as: CIConfig
  alias Yoke.Git
  alias Yoke.Interaction.Policy

  @env_vars ~w(
    YOKE_TOKEN_BUDGET
    YOKE_MAX_TOKENS_BUDGET
    YOKE_MAX_TOOL_CALLS
    YOKE_MAX_WALL_CLOCK_S
    YOKE_MAX_COST_USD
    YOKE_MAX_DIFF_BYTES
    YOKE_PRICE_PER_MILLION_PROMPT_TOKENS
    YOKE_PRICE_PER_MILLION_COMPLETION_TOKENS
    YOKE_CHAT_RECEIVE_TIMEOUT_MS
    YOKE_LINT_TIMEOUT_MS
    YOKE_MAX_URL_BYTES
  )

  setup do
    prior_env = Map.new(@env_vars, fn var -> {var, System.get_env(var)} end)
    prior_cfg_defaults = Application.get_env(:yoke, :config_defaults)
    prior_policy_defaults = Application.get_env(:yoke, :policy_defaults)

    Enum.each(@env_vars, &System.delete_env/1)
    Application.delete_env(:yoke, :config_defaults)
    Application.delete_env(:yoke, :policy_defaults)

    on_exit(fn ->
      Enum.each(prior_env, fn
        {var, nil} -> System.delete_env(var)
        {var, value} -> System.put_env(var, value)
      end)

      if prior_cfg_defaults == nil,
        do: Application.delete_env(:yoke, :config_defaults),
        else: Application.put_env(:yoke, :config_defaults, prior_cfg_defaults)

      if prior_policy_defaults == nil,
        do: Application.delete_env(:yoke, :policy_defaults),
        else: Application.put_env(:yoke, :policy_defaults, prior_policy_defaults)
    end)

    :ok
  end

  test "Application :config_defaults overrides default token_budget across Config and Policy", %{
    tmp_dir: dir
  } do
    Application.put_env(:yoke, :config_defaults, %{"token_budget" => 42_000})

    assert Config.default_config_value("token_budget") == 42_000
    assert Config.load_config(dir)["token_budget"] == 42_000
    assert Policy.defaults()["max_tokens"] == 42_000
    assert Policy.max_tokens(dir) == 42_000
    assert Budget.from_policy(dir).max_tokens == 42_000
  end

  test "Application :policy_defaults overrides built-in policy ceilings", %{tmp_dir: dir} do
    Application.put_env(:yoke, :policy_defaults, %{
      "max_tool_calls" => 25,
      "max_wall_clock_s" => 120,
      "max_cost_usd" => 0.75,
      "max_tokens" => nil
    })

    budget = Budget.from_policy(dir)
    assert budget.max_tool_calls == 25
    assert budget.max_wall_clock_s == 120
    assert budget.max_cost_usd == 0.75
    assert budget.max_tokens == nil
  end

  test "environment variables override Config and Policy budgets including unlimited", %{
    tmp_dir: dir
  } do
    System.put_env("YOKE_TOKEN_BUDGET", "123456")
    assert Config.load_config(dir)["token_budget"] == 123_456
    assert CIConfig.load_ci_config(dir)["token_budget"] == 123_456
    assert Policy.max_tokens(dir) == 123_456

    System.put_env("YOKE_MAX_TOKENS_BUDGET", "unlimited")
    assert Policy.max_tokens(dir) == nil
    assert Budget.from_policy(dir).max_tokens == nil

    System.put_env("YOKE_TOKEN_BUDGET", "null")
    assert Config.load_config(dir)["token_budget"] == nil
    assert CIConfig.load_ci_config(dir)["token_budget"] == nil
  end

  test "environment variables override all policy dimensions and diff cap", %{tmp_dir: dir} do
    System.put_env("YOKE_MAX_TOOL_CALLS", "33")
    System.put_env("YOKE_MAX_WALL_CLOCK_S", "444")
    System.put_env("YOKE_MAX_COST_USD", "3.25")
    System.put_env("YOKE_MAX_DIFF_BYTES", "unlimited")

    budget = Budget.from_policy(dir)
    assert budget.max_tool_calls == 33
    assert budget.max_wall_clock_s == 444
    assert budget.max_cost_usd == 3.25
    assert Git.max_diff_bytes(dir) == nil
  end

  test "environment variables override pricing and timeout settings", %{tmp_dir: dir} do
    System.put_env("YOKE_PRICE_PER_MILLION_PROMPT_TOKENS", "0.5")
    System.put_env("YOKE_PRICE_PER_MILLION_COMPLETION_TOKENS", "1.25")
    System.put_env("YOKE_CHAT_RECEIVE_TIMEOUT_MS", "45000")
    System.put_env("YOKE_LINT_TIMEOUT_MS", "90000")
    System.put_env("YOKE_MAX_URL_BYTES", "50000")

    cfg = Config.load_config(dir)
    assert cfg["price_per_million_prompt_tokens"] == 0.5
    assert cfg["price_per_million_completion_tokens"] == 1.25
    assert cfg["chat_receive_timeout_ms"] == 45_000
    assert cfg["lint_timeout_ms"] == 90_000
    assert cfg["max_url_bytes"] == 50_000

    budget = Budget.from_policy(dir)
    assert budget.prompt_price == 0.5
    assert budget.completion_price == 1.25
    assert Yoke.Client.DeepSeekAPI.receive_timeout_ms() == 45_000
  end
end
