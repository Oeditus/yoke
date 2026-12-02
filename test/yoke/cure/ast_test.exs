defmodule Yoke.Cure.ASTTest do
  use ExUnit.Case, async: true

  alias Yoke.Cure.AST
  alias Yoke.Plugin.DefaultTools

  setup do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "yoke_cure_p2_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, tmp: tmp}
  end

  describe "AST traversal and location helpers (pure MetaAST)" do
    test "walk/3 visits all 3-tuple MetaAST nodes in pre-order" do
      tree =
        {:container, [container_type: :module, name: "Demo", line: 1],
         [
           {:function_def, [name: "f", arity: 1, line: 2],
            [
              {:function_call, [name: "g", pipe: true, line: 2, col: 10],
               [{:variable, [scope: :local, line: 2, col: 5], "x"}]}
            ]}
         ]}

      types =
        AST.walk(tree, [], fn {type, _meta, _children}, acc -> [type | acc] end)
        |> Enum.reverse()

      assert types == [:container, :function_def, :function_call, :variable]
    end

    test "transform/2 rewrites MetaAST nodes bottom-up" do
      tree =
        {:function_call, [name: "outer", line: 1],
         [{:function_call, [name: "inner", line: 1], [{:variable, [scope: :local], "x"}]}]}

      transformed =
        AST.transform(tree, fn
          {:function_call, meta, args} ->
            {:function_call, Keyword.put(meta, :pipe, true), args}

          other ->
            other
        end)

      assert {:function_call, meta_outer, [{:function_call, meta_inner, _}]} = transformed
      assert Keyword.get(meta_outer, :pipe) == true
      assert Keyword.get(meta_inner, :pipe) == true
    end

    test "line_of/1 and column_of/1 extract from meta or cure_source_info" do
      assert AST.line_of({:variable, [line: 7, col: 12], "x"}) == 7
      assert AST.column_of({:variable, [line: 7, col: 12], "x"}) == 12

      span_node =
        {:container, [cure_source_info: %{whole: %{start_line: 3, start_column: 5}}], []}

      assert AST.line_of(span_node) == 3
      assert AST.column_of(span_node) == 5
      assert AST.line_of(:not_a_node) == nil
    end

    test "summarize/1 extracts modules, proofs, fsms, functions, pipes, and proof chains" do
      tree =
        {:block, [line: 1],
         [
           {:container, [container_type: :module, name: "Math"],
            [
              {:function_def, [name: "double", arity: 1, line: 2],
               [{:function_call, [name: "add", pipe: true], []}]}
            ]},
           {:container, [container_type: :proof, name: "MathProps"],
            [
              {:function_def, [name: "double_comm", arity: 1, line: 6],
               [{:proof_chain, [line: 7], []}]}
            ]},
           {:container, [container_type: :fsm, name: "TrafficLight"], []}
         ]}

      summary = AST.summarize(tree)

      assert summary.modules == ["Math"]
      assert summary.proofs == ["MathProps"]
      assert summary.fsms == ["TrafficLight"]
      assert length(summary.functions) == 2
      assert summary.pipe_calls == 1
      assert summary.proof_chains == 1
    end
  end

  describe "in-process Cure parsing, unparsing, and write-time validation" do
    test "parses valid Cure source into bare MetaAST and summarizes it" do
      if AST.available?() do
        source = """
        mod Demo
          fn double(x: Int) -> Int = x + x
          fn quad(x: Int) -> Int = x |> double() |> double()

        proof DemoProps
          fn id_refl(x: Int) -> Eq(Int, x, x) = refl
        """

        assert {:ok, ast} = AST.parse(source)
        summary = AST.summarize(ast)

        assert summary.modules == ["Demo"]
        assert summary.proofs == ["DemoProps"]
        assert summary.pipe_calls == 2
        assert {:ok, unparsed} = AST.unparse(ast)
        assert unparsed =~ "mod Demo"
        assert unparsed =~ "proof DemoProps"
        assert unparsed =~ "fn quad"
      end
    end

    test "write_file/1 accepts valid .cure files and rejects syntactically invalid ones", %{
      tmp: tmp
    } do
      if AST.available?() do
        valid_path = Path.join(tmp, "valid.cure")
        valid_src = "mod Valid\n  fn id(x: Int) -> Int = x\n"

        assert {:ok, _} = DefaultTools.write_file(%{"path" => valid_path, "content" => valid_src})
        assert File.read!(valid_path) == valid_src

        invalid_path = Path.join(tmp, "invalid.cure")
        invalid_src = "mod Broken\n  fn bad(x: Int -> Int = (\n"

        assert {:error, msg} =
                 DefaultTools.write_file(%{"path" => invalid_path, "content" => invalid_src})

        assert msg =~ "Cure syntax error"
        refute File.exists?(invalid_path)
      end
    end

    test "replace_file/1 rejects replacements that introduce Cure syntax errors", %{tmp: tmp} do
      if AST.available?() do
        path = Path.join(tmp, "edit.cure")
        valid_src = "mod Edit\n  fn id(x: Int) -> Int = x\n"
        File.write!(path, valid_src)

        assert {:error, msg} =
                 DefaultTools.replace_file(%{
                   "path" => path,
                   "target" => "fn id(x: Int) -> Int = x",
                   "replacement" => "fn id(x: Int -> = ("
                 })

        assert msg =~ "Cure syntax error"
        assert File.read!(path) == valid_src
      end
    end
  end
end
