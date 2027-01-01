defmodule Yoke.Brain.Grepex do
  @moduledoc """
  Request-local discovery for interactive Ragex sessions. Only schemas are
  deferred. Selected tools keep their native names and execution paths.
  """
  alias McpGrepex.Catalogue

  @core ~w(grep search_code symbol_definition symbol_references metaast_search ast_search
    structure view analyze_file metacredo_analyze prisma_analyze edit_file edit_files
    image_info image_resize image_crop image_rotate image_convert image_apply_filter
    image_composite image_avatar image_draw_text image_compare
    find_callers query_graph find_paths graph_stats)
  @search %{
    name: "search_ragex",
    description:
      "Search additional Ragex capabilities by keyword. Matching tools become available by their native names on the next request.",
    parameters: %{
      type: "object",
      properties: %{keywords: %{type: "array", items: %{type: "string"}}},
      required: ["keywords"]
    }
  }

  # Keep the tool set stable throughout a turn, including parallel calls.
  def begin_turn(%{interactive: true} = state) do
    config = Yoke.Config.read_json_file(Yoke.Config.global_config_path())
    %{state | grepex: if(config["grepex_enabled"] === true, do: %{})}
  end

  def begin_turn(state), do: state

  def reset(%{grepex: %{}} = state), do: %{state | grepex: %{}}
  def reset(state), do: state

  def prepare(%{grepex: %{} = previous, hands: %{mode: :local}} = state, tools)
      when not is_map_key(state, :review_context) do
    {extra, core} = Enum.split_with(tools, &deferred?/1)
    disabled = Map.get(state, :temporarily_disabled_tools, [])
    names = Enum.map(tools, & &1.name)

    if extra == [] or "search_ragex" in disabled or "search_ragex" in names or
         Enum.uniq(names) != names do
      {reset(state), tools}
    else
      selected = Map.get(previous, :selected, []) |> Enum.filter(&(&1 in extra))
      available = extra -- selected
      search = if available == [], do: [], else: [search_tool(core)]
      visible = core ++ selected ++ search

      snapshot = %{
        selected: selected,
        available: available,
        offered: MapSet.new(visible, & &1.name)
      }

      {%{state | grepex: snapshot}, visible}
    end
  end

  def prepare(state, tools), do: {reset(state), tools}

  # Point to native structural queries only when they survived session filtering.
  defp search_tool(core) do
    names = MapSet.new(core, & &1.name)

    hints =
      for {name, purpose} <- [
            {"mcp_ragex_find_callers", "direct callers"},
            {"mcp_ragex_query_graph", "module relationships"},
            {"mcp_ragex_metaast_search", "AST patterns"}
          ],
          MapSet.member?(names, name),
          do: " Use #{name} directly for #{purpose}."

    %{@search | description: @search.description <> Enum.join(hints)}
  end

  defp deferred?(%{name: "mcp_ragex_" <> name, description: "[MCP:ragex] " <> _}),
    do: name not in @core

  defp deferred?(_), do: false

  def hidden?(%{grepex: %{offered: offered}}, "mcp_ragex_" <> _ = name),
    do: not MapSet.member?(offered, name)

  def hidden?(_, _), do: false

  def search(tools, %{"keywords" => terms}) when is_list(terms) and length(terms) in 1..16 do
    definitions =
      for t <- tools do
        %{
          "name" => String.replace_prefix(t.name, "mcp_ragex_", ""),
          "description" => t.description,
          "inputSchema" => t.parameters
        }
      end

    with true <-
           Enum.all?(terms, &(is_binary(&1) and byte_size(&1) <= 256 and String.trim(&1) != "")),
         {:ok, catalogue} <- Catalogue.new(%{"ragex" => definitions}) do
      {kind, hits} = Catalogue.discover(catalogue, terms)
      names = for hit <- Enum.take(hits, 5), do: "mcp_ragex_" <> hit.tool["name"]
      {:ok, JSON.encode!(%{kind: kind, matches: names})}
    else
      _ -> {:error, "Invalid keywords or Ragex catalogue"}
    end
  end

  def search(_, _), do: {:error, "Expected 1 to 16 keywords"}

  # Only consume successful results from the local search handler in batch order.
  def remember(%{grepex: %{available: [_ | _] = tools, selected: selected}} = state, batch) do
    names =
      for {%{name: "search_ragex"}, {:ok, result}} <- batch,
          name <- JSON.decode!(result)["matches"],
          do: name

    by_name = Map.new(tools, &{&1.name, &1})
    matches = for name <- names, Map.has_key?(by_name, name), do: by_name[name]
    chosen = Enum.take(Enum.uniq(matches ++ selected), 10)
    %{state | grepex: %{selected: chosen}}
  end

  def remember(state, _), do: state
end
