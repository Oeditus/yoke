defmodule Yoke.CLI.ConfigExplorerTerminalTest do
  use ExUnit.Case, async: false
  alias Yoke.CLI.ConfigExplorer

  test "scroll redraw touches only changed rows and unchanged frames write nothing" do
    old = ["header", "line 1", "line 2", "footer"]
    new = ["header", "line 2", "line 3", "footer"]
    result = ConfigExplorer.frame_update(old, new) |> IO.iodata_to_binary()
    assert result == "\e[2;1Hline 2\e[3;1Hline 3"
    assert IO.iodata_to_binary(ConfigExplorer.frame_update(new, new)) == ""
  end

  test "conversation lines wrap at 80 columns without losing text or ANSI styles" do
    source = "\e[31m" <> String.duplicate("x", 175) <> "\e[0m"
    lines = ConfigExplorer.wrap_detail_line(source, 80)
    plain = fn line -> Regex.replace(~r/\e\[[0-9;]*m/, line, "") end
    assert Enum.map(lines, &String.length(plain.(&1))) == [80, 80, 15]
    assert Enum.map_join(lines, plain) == String.duplicate("x", 175)
    assert Enum.all?(lines, &String.starts_with?(&1, "\e[31m"))
    assert length(ConfigExplorer.wrap_detail_line(String.duplicate("界", 50), 80)) == 2
    assert ConfigExplorer.wrap_detail_line("", 80) == [""]
  end

  test "arrows scroll details faster without skipping items in the conversation list" do
    assert ConfigExplorer.arrow_step(%{view_mode: :detail}) == 3
    assert ConfigExplorer.arrow_step(%{view_mode: :list}) == 1
  end

  test "numeric keypad page keys scroll details while list tab shortcuts stay intact" do
    detail = %{view_mode: :detail}
    list = %{view_mode: :list}
    assert ConfigExplorer.navigation_key(detail, {:char, ?9}) == :page_up
    assert ConfigExplorer.navigation_key(detail, {:char, ?3}) == :page_down
    assert ConfigExplorer.navigation_key(list, {:char, ?3}) == {:char, ?3}
    assert ConfigExplorer.navigation_key(detail, :escape) == :escape
  end

  test "conversation wrapping follows available terminal width beyond 80 columns" do
    path = Path.join(System.tmp_dir!(), "yoke-width-#{System.unique_integer([:positive])}.lmml")
    on_exit(fn -> File.rm(path) end)

    File.write!(
      path,
      "@@@manifest.json\n" <>
        Jason.encode!(%{
          session_id: "width",
          messages: [%{role: "user", content: String.duplicate("x", 250)}]
        }) <> "\n@@@\n"
    )

    item = %{id: "width", path: path, size: 1, model: "fixture"}
    state = %{ConfigExplorer.new_state("/private/tmp") | active_tab: :sessions}

    for cols <- [80, 120, 200] do
      lines = ConfigExplorer.detail_lines(state, item, cols)
      plain = Enum.map(lines, &Regex.replace(~r/\e\[[0-9;]*m/, &1, ""))
      assert Enum.any?(plain, &(&1 == String.duplicate("x", cols - 6)))
    end
  end

  test "detail frames fit the terminal, with no extra scrolling row" do
    state = ConfigExplorer.new_state("/private/tmp", include_global?: false)

    state = %{
      state
      | loading: Map.put(state.loading, :settings, :ready),
        view_mode: :detail,
        tree: Map.put(state.tree, :config, %{"example" => true})
    }

    for {cols, rows} <- [{80, 24}, {120, 35}, {200, 51}] do
      output =
        ExUnit.CaptureIO.capture_io(:user, fn ->
          ConfigExplorer.render_full_screen(state, {cols, rows})
        end)

      lines = String.split(output, "\r\n")
      assert length(lines) == rows
      assert Enum.all?(lines, &(ConfigExplorer.display_width(&1) <= cols))
      refute output =~ ~r/(?<!\r)\n/
      refute String.ends_with?(output, "\r\n")
    end
  end

  test "session detail cache reuses rendering and invalidates on file change" do
    path = Path.join(System.tmp_dir!(), "yoke-detail-#{System.unique_integer([:positive])}.lmml")
    on_exit(fn -> File.rm(path) end)

    write = fn text ->
      File.write!(
        path,
        "@@@manifest.json\n{\"session_id\":\"fixture\",\"messages\":[{\"role\":\"user\",\"content\":\"#{text}\"}]}\n@@@\n"
      )
    end

    write.("first")
    item = %{id: "fixture", path: path, size: 1, model: "fixture"}
    state = %{ConfigExplorer.new_state("/private/tmp") | active_tab: :sessions}
    first = ConfigExplorer.detail_lines(state, item, 120)
    assert Enum.join(first) =~ "first"
    assert ConfigExplorer.detail_lines(state, item, 120) === first
    write.("changed conversation")
    assert Enum.join(ConfigExplorer.detail_lines(state, item, 120)) =~ "changed conversation"
  end
end
