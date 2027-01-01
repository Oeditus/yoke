defmodule Yoke.Brain.GrepexTest do
  use ExUnit.Case, async: true
  alias Yoke.Brain.{Grepex, Session}

  @state %{grepex: %{}, hands: %{mode: :local}}
  defp tool(name),
    do: %{name: name, description: "[MCP:ragex] " <> name, parameters: %{type: "object"}}

  test "off, review, remote, suppression, disabled search and collisions leave tools intact" do
    extra = tool("mcp_ragex_mcp_stats")

    for state <- [
          %{},
          %{grepex: nil},
          Map.put(@state, :review_context, %{}),
          %{@state | hands: %{mode: :remote}},
          Map.put(@state, :temporarily_disabled_tools, ["search_ragex"])
        ] do
      assert {_, [^extra]} = Grepex.prepare(state, [extra])
    end

    for tools <- [[], [extra, tool("search_ragex")], [extra, extra], [tool("read_file")]] do
      assert {_, ^tools} = Grepex.prepare(@state, tools)
    end
  end

  test "prompt tools, graph entry points and unrelated MCP tools stay visible" do
    names =
      Regex.scan(~r/mcp_ragex_[a-z_]+/, Session.default_system_prompt(".")) |> List.flatten()

    assert "mcp_ragex_grep" in names

    core =
      Enum.map(
        Enum.uniq(
          names ++
            ~w(mcp_ragex_graph_stats mcp_ragex_query_graph mcp_ragex_find_paths mcp_ragex_find_callers mcp_other_stats)
        ),
        &tool/1
      )

    {_, visible} = Grepex.prepare(@state, core ++ [tool("mcp_ragex_mcp_stats")])
    assert List.last(visible).name == "search_ragex"
    assert Enum.drop(visible, -1) == core
  end

  test "results are scoped to the next requests of one turn and require the same schema" do
    stats = tool("mcp_ragex_mcp_stats")
    other = tool("mcp_ragex_quality_report")
    all = [stats, other]
    {state, [_]} = Grepex.prepare(@state, all)
    assert Grepex.hidden?(state, stats.name)
    {:ok, result} = Grepex.search(state.grepex.available, %{"keywords" => ["mcp_stats"]})
    assert JSON.decode!(result)["matches"] == [stats.name]
    call = %{name: "search_ragex"}
    saved = Grepex.remember(state, [{call, {:ok, result}}])
    assert {_, [^stats, %{name: "search_ragex"}]} = Grepex.prepare(saved, all)

    for s <- [Grepex.reset(saved), @state, Grepex.remember(state, [{call, {:error, "denied"}}])] do
      assert {_, [%{name: "search_ragex"}]} = Grepex.prepare(s, all)
    end

    for tools <- [[other], [%{stats | parameters: %{type: "string"}}, other]] do
      {current, [_]} = Grepex.prepare(saved, tools)
      assert Grepex.hidden?(current, stats.name)
    end
  end

  test "a turn keeps at most ten distinct discoveries, preferring newer batches" do
    tools = for n <- 1..15, do: tool("mcp_ragex_extra_#{n}")
    {state, [_]} = Grepex.prepare(@state, tools)

    next =
      Enum.reduce(1..3, state, fn _, current ->
        {:ok, result} = Grepex.search(current.grepex.available, %{"keywords" => ["extra"]})
        assert length(JSON.decode!(result)["matches"]) == 5
        saved = Grepex.remember(current, [{%{name: "search_ragex"}, {:ok, result}}])
        {updated, _} = Grepex.prepare(saved, tools)
        updated
      end)

    assert length(next.grepex.selected) == 10
    assert Grepex.hidden?(next, "mcp_ragex_extra_1")
    refute Grepex.hidden?(next, "mcp_ragex_extra_15")
  end

  test "discovery points only to structural queries available on this request" do
    extra = tool("mcp_ragex_mcp_stats")
    graph = tool("mcp_ragex_query_graph")
    {_, [^graph, search]} = Grepex.prepare(@state, [graph, extra])
    assert search.description =~ graph.name
    refute search.description =~ "mcp_ragex_find_callers"
    {_, [filtered]} = Grepex.prepare(@state, [extra])
    refute filtered.description =~ graph.name
  end

  test "invalid searches fail without adding definitions" do
    for terms <- [nil, [], [" "], [3], List.duplicate("a", 17)] do
      assert {:error, _} = Grepex.search([], %{"keywords" => terms})
    end
  end
end

defmodule Yoke.GrepexSettingsTest do
  use ExUnit.Case, async: false
  @moduletag tmp_dir: true
  alias Yoke.CLI.{ConfigExplorer, Repl}
  alias Yoke.Config

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:yoke, :global_config_path)
    Application.put_env(:yoke, :global_config_path, Path.join(dir, "global.json"))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:yoke, :global_config_path, previous),
        else: Application.delete_env(:yoke, :global_config_path)
    end)
  end

  test "only explicit global booleans enable discovery", %{tmp_dir: dir} do
    Config.put_local("grepex_enabled", true, dir)
    refute Config.load_config(dir)["grepex_enabled"]
    Config.put_global("grepex_enabled", "true")
    refute Config.load_config(dir)["grepex_enabled"]
    Config.put_global("grepex_enabled", true)
    Config.put_local("grepex_enabled", false, dir)
    assert Config.load_config(dir)["grepex_enabled"]
  end

  test "the next message picks up both toggles without restarting" do
    alias Yoke.Brain.Grepex
    state = %{interactive: true, grepex: nil, hands: %{mode: :local}}
    extra = %{name: "mcp_ragex_stats", description: "[MCP:ragex] stats", parameters: %{}}

    toggle = fn ->
      ExUnit.CaptureIO.capture_io(fn ->
        Repl.handle_input("/config toggle grepex_enabled", nil, nil)
      end)
    end

    assert {_, [^extra]} = Grepex.prepare(Grepex.begin_turn(state), [extra])
    assert toggle.() =~ "next message"
    assert %{grepex: nil} = Grepex.begin_turn(%{state | interactive: false})
    assert {active, [%{name: "search_ragex"}]} = Grepex.prepare(Grepex.begin_turn(state), [extra])
    assert toggle.() =~ "next message"
    assert {%{grepex: nil}, [^extra]} = Grepex.prepare(Grepex.begin_turn(active), [extra])
  end

  test "explorer and slash command toggle the same global key", %{tmp_dir: dir} do
    state = ConfigExplorer.new_state(dir)
    tree = %{state.tree | config: %{"grepex_enabled" => false}}

    ConfigExplorer.handle_toggle(%{
      state
      | tree: tree,
        active_tab: :settings,
        loading: %{settings: :ready},
        cursor: 0
    })

    assert Config.load_config(dir)["grepex_enabled"]

    ExUnit.CaptureIO.capture_io(fn ->
      Repl.handle_input("/config toggle grepex_enabled", nil, nil)
    end)

    refute Config.load_config(dir)["grepex_enabled"]
    refute File.exists?(Config.local_config_path(dir))
  end
end

defmodule Yoke.GrepexBatchTest do
  use ExUnit.Case, async: false
  @moduletag :app
  @moduletag tmp_dir: true
  alias Yoke.Brain.{Grepex, Session}
  alias Yoke.TaskEngine.Orchestrator

  test "parallel searches preserve order and do not bypass native permissions", %{tmp_dir: dir} do
    state = %{
      cwd: dir,
      hands: %Yoke.Hands.Executor{mode: :local},
      grepex: %{},
      sandbox_workspace: true
    }

    tools =
      for name <- ~w(stats quality_report),
          do: %{
            name: "mcp_ragex_" <> name,
            description: "[MCP:ragex] " <> name,
            parameters: %{type: "object"}
          }

    {state, [_]} = Grepex.prepare(state, tools)

    calls =
      for name <- ~w(quality_report stats),
          do: %{id: name, name: "search_ragex", arguments: %{"keywords" => [name]}}

    assert {:deny, _, _} = Session.tool_permitted?("mcp_ragex_stats", %{}, state)
    batch = Orchestrator.execute_batch(calls, state)
    assert [{%{id: "quality_report"}, {:ok, _}}, {%{id: "stats"}, {:ok, _}}] = batch
    {next, visible} = Grepex.prepare(Grepex.remember(state, batch), tools)
    assert Enum.map(visible, & &1.name) == ~w(mcp_ragex_quality_report mcp_ragex_stats)
    assert {:allow, _} = Session.tool_permitted?("mcp_ragex_stats", %{}, next)
    denied = Map.put(next, :session_tool_permissions, %{"mcp_ragex_stats" => "deny"})
    assert {:deny, _, _} = Session.tool_permitted?("mcp_ragex_stats", %{}, denied)

    assert {:deny, _, _} =
             Session.tool_permitted?("mcp_ragex_stats", %{"path" => "/outside"}, next)
  end
end
