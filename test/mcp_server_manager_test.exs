defmodule Yoke.MCPServerManagerTest do
  use ExUnit.Case, async: false
  # Drives `Yoke.MCP.ServerManager`, a supervised process.
  # See `test/test_helper.exs`.
  @moduletag :app

  alias Yoke.MCP.ServerManager, as: MCPServerManager

  @tag ragex: true
  test "discovers ragex directory path" do
    assert {:ok, dir} = MCPServerManager.discover_ragex_dir(".")
    assert String.contains?(dir, "ragex")
    assert File.exists?(Path.join(dir, "mix.exs"))
  end

  test "lists registered mcp servers" do
    servers = MCPServerManager.list_servers()
    assert is_list(servers)
  end

  test "loads configured servers from config" do
    assert {:ok, results} = MCPServerManager.load_from_config()
    assert is_list(results) or is_map(results)
  end

  test "handles removing connected MCP server gracefully" do
    assert {:error, msg} = MCPServerManager.remove_server("non_existent_server")
    assert msg =~ "not connected"
  end

  describe "activate_dllb_project does not block the manager" do
    # `DllbPM.set_active_project/1` starts (or re-targets) a `dllb-server` OS
    # process and waits for it to accept connections. Running that inline in
    # `handle_call` blocked this GenServer's mailbox -- and therefore every
    # `get_tool` and MCP call in every session -- for as long as the external
    # process took to come up.
    @tag :tmp_dir
    test "the manager answers other calls while activation is in flight", %{tmp_dir: project} do
      alias Ragex.Dllb.ProjectManager, as: DllbPM

      pid = Process.whereis(MCPServerManager)
      assert is_pid(pid)
      manager_state = :sys.get_state(pid)
      dllb_state = :sys.get_state(DllbPM)
      mode = Application.get_env(:ragex, :dllb_mode)

      on_exit(fn ->
        :sys.replace_state(pid, fn _ -> manager_state end)
        :sys.replace_state(DllbPM, fn _ -> dllb_state end)
        Application.put_env(:ragex, :dllb_mode, mode)
      end)

      Application.put_env(:ragex, :dllb_mode, :per_project)
      info = %{project_path: project, owned?: false, proc: nil, pool_pid: nil}

      :sys.replace_state(DllbPM, &%{&1 | instances: Map.put(&1.instances, project, info)})
      :sys.replace_state(pid, &%{&1 | ragex_status: :ready})
      tag = make_ref()
      :sys.suspend(DllbPM)

      try do
        # Same sender guarantees activation precedes the query in the mailbox;
        # the suspended manager guarantees activation cannot finish first.
        send(pid, {:"$gen_call", {self(), tag}, {:activate_dllb_project, project}})
        assert is_list(GenServer.call(pid, :list_servers, 1_000))
      after
        :sys.resume(DllbPM)
      end

      assert_receive {^tag, :ok}, 1_000
      assert :ok = MCPServerManager.stop_ragex()
    end
  end

  test "reanalyzes directory with ragex on each subsequent run when branch files change" do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "yoke_ragex_reanalyze_test_#{System.unique_integer([:positive])}"
      )

    lib_dir = Path.join(tmp_dir, "lib")
    File.mkdir_p!(lib_dir)

    on_exit(fn ->
      File.rm_rf(tmp_dir)
    end)

    shared_file = Path.join(lib_dir, "shared.ex")
    branch_a_file = Path.join(lib_dir, "branch_a_only.ex")
    branch_b_file = Path.join(lib_dir, "branch_b_only.ex")
    unchanged_file = Path.join(lib_dir, "unchanged.ex")

    File.write!(unchanged_file, """
    defmodule YokeRagexTest.Unchanged do
      def stable, do: :stable
    end
    """)

    # Simulate Run 1 on Branch A
    File.write!(shared_file, """
    defmodule YokeRagexTest.Shared do
      def common_fn, do: :ok
      def branch_a_fn, do: :from_a
    end
    """)

    File.write!(branch_a_file, """
    defmodule YokeRagexTest.BranchAOnly do
      def only_a, do: :a
    end
    """)

    assert {:ok, ^tmp_dir, tools} =
             start_ragex_once(target_dir: tmp_dir, watch: false, notify: false)

    assert is_list(tools) and tools != []
    Ragex.Graph.Store.sync()

    assert Ragex.Graph.Store.get_module(YokeRagexTest.Shared) != nil
    assert Ragex.Graph.Store.get_function(YokeRagexTest.Shared, :common_fn, 0) != nil
    assert Ragex.Graph.Store.get_function(YokeRagexTest.Shared, :branch_a_fn, 0) != nil
    assert Ragex.Graph.Store.get_module(YokeRagexTest.BranchAOnly) != nil
    assert Ragex.Graph.Store.get_function(YokeRagexTest.BranchAOnly, :only_a, 0) != nil
    assert Ragex.Graph.Store.get_module(YokeRagexTest.BranchBOnly) == nil

    # A warm restart must neither reload the project twice nor reanalyze files.
    tracked_before = Ragex.Embeddings.FileTracker.export()

    assert {:ok, ^tmp_dir, _tools} =
             start_ragex_once(target_dir: tmp_dir, watch: false, notify: false)

    assert Ragex.Embeddings.FileTracker.export() == tracked_before
    unchanged_id = Ragex.Embeddings.FileTracker.normalize_file_id(unchanged_file)
    unchanged_metadata = tracked_before.tracked_files[unchanged_id]

    # Simulate switching to Branch B in the same directory and restarting Ragex (Run 2):
    # - shared.ex is modified (branch_a_fn removed, branch_b_fn added)
    # - branch_a_only.ex is deleted
    # - branch_b_only.ex is added
    File.rm!(branch_a_file)

    File.write!(shared_file, """
    defmodule YokeRagexTest.Shared do
      def common_fn, do: :ok
      def branch_b_fn, do: :from_b
    end
    """)

    File.write!(branch_b_file, """
    defmodule YokeRagexTest.BranchBOnly do
      def only_b, do: :b
    end
    """)

    # Existing nodes are > 0 before second run
    assert Ragex.Graph.Store.stats().nodes > 0

    assert {:ok, ^tmp_dir, _tools} =
             start_ragex_once(target_dir: tmp_dir, watch: false, notify: false)

    Ragex.Graph.Store.sync()

    # Verify new & modified symbols from Branch B are indexed
    assert Ragex.Graph.Store.get_module(YokeRagexTest.Shared) != nil
    assert Ragex.Graph.Store.get_function(YokeRagexTest.Shared, :common_fn, 0) != nil
    assert Ragex.Graph.Store.get_function(YokeRagexTest.Shared, :branch_b_fn, 0) != nil
    assert Ragex.Graph.Store.get_module(YokeRagexTest.BranchBOnly) != nil
    assert Ragex.Graph.Store.get_function(YokeRagexTest.BranchBOnly, :only_b, 0) != nil

    # Verify removed symbols from Branch A are pruned
    assert Ragex.Graph.Store.get_function(YokeRagexTest.Shared, :branch_a_fn, 0) == nil
    assert Ragex.Graph.Store.get_module(YokeRagexTest.BranchAOnly) == nil
    assert Ragex.Graph.Store.get_function(YokeRagexTest.BranchAOnly, :only_a, 0) == nil
    assert Ragex.Embeddings.FileTracker.export().tracked_files[unchanged_id] == unchanged_metadata

    # A deletion-only branch change must still be pruned even when no files are analyzed.
    File.rm!(branch_b_file)

    assert {:ok, ^tmp_dir, _tools} =
             start_ragex_once(target_dir: tmp_dir, watch: false, notify: false)

    Ragex.Graph.Store.sync()
    assert Ragex.Graph.Store.get_module(YokeRagexTest.BranchBOnly) == nil
    assert Ragex.Graph.Store.get_function(YokeRagexTest.BranchBOnly, :only_b, 0) == nil
    assert {:new, nil} = Ragex.Embeddings.FileTracker.has_changed?(branch_b_file)
    assert Ragex.Embeddings.FileTracker.export().tracked_files[unchanged_id] == unchanged_metadata
  end

  test "forwards embedding controls to Ragex startup analysis" do
    tmp_dir =
      Path.join(System.tmp_dir!(), "yoke_ragex_options_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)
    :erlang.trace_pattern({Ragex.Analyzers.Directory, :analyze_directory, 2}, true, [:local])
    :erlang.trace(:all, true, [:call, :set_on_spawn])

    try do
      assert {:ok, ^tmp_dir, _tools} =
               MCPServerManager.start_ragex(
                 target_dir: tmp_dir,
                 watch: false,
                 notify: false,
                 generate_embeddings: false
               )

      assert_receive {:trace, _, :call,
                      {Ragex.Analyzers.Directory, :analyze_directory, [^tmp_dir, opts]}}

      assert opts[:generate_embeddings] == false
      assert opts[:load_project] == false
    after
      :erlang.trace(:all, false, [:call, :set_on_spawn])
      :erlang.trace_pattern({Ragex.Analyzers.Directory, :analyze_directory, 2}, false, [:local])
    end
  end

  @tag skip:
         if(
           Code.ensure_loaded?(Ragex.Analyzers.Directory) and
             function_exported?(Ragex.Analyzers.Directory, :discover_files, 2),
           do: false,
           else: "Requires Git-aware Ragex source discovery"
         )
  test "unchanged restarts never submit nested Git-ignored bundles for analysis" do
    root =
      Path.join(System.tmp_dir!(), "yoke_ragex_ignored_#{System.unique_integer([:positive])}")

    source = Path.join(root, "apps/web/lib/source.ex")
    bundle = Path.join(root, "apps/web/priv/static/assets/bundle.js")
    old_cache_root = Application.get_env(:ragex, :cache_root)
    Application.put_env(:ragex, :cache_root, Path.join(root, ".cache"))
    File.mkdir_p!(Path.dirname(source))
    File.mkdir_p!(Path.dirname(bundle))
    File.write!(Path.join(root, "apps/web/.gitignore"), "/priv/static/assets/\n")
    File.write!(source, "defmodule YokeIgnoredBundleTest do\n  def value, do: :ok\nend\n")
    File.write!(bundle, "not valid JavaScript {{{")
    {_output, 0} = System.cmd("git", ["init", "--quiet", root], stderr_to_stdout: true)

    on_exit(fn ->
      Ragex.Graph.Store.clear()
      Ragex.Graph.Store.sync()
      File.rm_rf!(root)

      if old_cache_root do
        Application.put_env(:ragex, :cache_root, old_cache_root)
      else
        Application.delete_env(:ragex, :cache_root)
      end
    end)

    :erlang.trace_pattern({Ragex.Analyzers.Directory, :analyze_files, 2}, true, [:local])
    :erlang.trace(:all, true, [:call, :set_on_spawn])

    try do
      for _ <- 1..2 do
        assert {:ok, ^root, _tools} =
                 MCPServerManager.start_ragex(
                   target_dir: root,
                   watch: false,
                   notify: false,
                   generate_embeddings: false
                 )

        assert_receive {:trace, _, :call,
                        {Ragex.Analyzers.Directory, :analyze_files, [files, _opts]}}

        assert [^source] = files
        assert {:unchanged, _} = Ragex.Embeddings.FileTracker.has_changed?(source)
        assert {:new, nil} = Ragex.Embeddings.FileTracker.has_changed?(bundle)
      end
    after
      :erlang.trace(:all, false, [:call, :set_on_spawn])
      :erlang.trace_pattern({Ragex.Analyzers.Directory, :analyze_files, 2}, false, [:local])
    end
  end

  defp start_ragex_once(opts) do
    store = Process.whereis(Ragex.Graph.Store)
    pattern = [{[{:load_project, :_}, :_, :_], [], []}]
    :erlang.trace_pattern({Ragex.Graph.Store, :handle_call, 3}, pattern, [:local])
    :erlang.trace(store, true, [:call])

    try do
      result = MCPServerManager.start_ragex(opts)
      delivery = :erlang.trace_delivered(store)
      assert_receive {:trace_delivered, ^store, ^delivery}

      assert_receive {:trace, ^store, :call,
                      {Ragex.Graph.Store, :handle_call, [{:load_project, _}, _, _]}}

      refute_received {:trace, ^store, :call,
                       {Ragex.Graph.Store, :handle_call, [{:load_project, _}, _, _]}}

      result
    after
      :erlang.trace(store, false, [:call])
      :erlang.trace_pattern({Ragex.Graph.Store, :handle_call, 3}, false, [:local])
    end
  end

  test "recovers cleanly when Ragex.Graph.Store.sync times out during directory analysis" do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "yoke_ragex_sync_timeout_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    store = Process.whereis(Ragex.Graph.Store)
    pattern = [{[{:save_cache, :_}, :_, :_], [], []}]
    :erlang.trace_pattern({Ragex.Graph.Store, :handle_call, 3}, pattern, [:local])
    :erlang.trace(store, true, [:call])

    try do
      assert {:ok, ^tmp_dir, tools} =
               MCPServerManager.start_ragex(
                 target_dir: tmp_dir,
                 watch: false,
                 notify: false,
                 directory_analyzer: fn _dir, _opts ->
                   exit({:timeout, {GenServer, :call, [Ragex.Graph.Store, :sync, 5000]}})
                 end
               )

      assert is_list(tools) and tools != []

      delivery = :erlang.trace_delivered(store)
      assert_receive {:trace_delivered, ^store, ^delivery}

      assert_receive {:trace, ^store, :call,
                      {Ragex.Graph.Store, :handle_call, [{:save_cache, ^tmp_dir}, _, _]}}
    after
      :erlang.trace(store, false, [:call])
      :erlang.trace_pattern({Ragex.Graph.Store, :handle_call, 3}, false, [:local])
    end
  end

  test "still registers Ragex tools when directory analysis exits unexpectedly" do
    tmp_dir =
      Path.join(System.tmp_dir!(), "yoke_ragex_exit_#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    assert {:ok, ^tmp_dir, tools} =
             MCPServerManager.start_ragex(
               target_dir: tmp_dir,
               watch: false,
               notify: false,
               directory_analyzer: fn _dir, _opts -> exit(:boom) end
             )

    assert is_list(tools) and tools != []
    assert :sys.get_state(MCPServerManager).ragex_status == :ready
  end

  test "unblocks waiting callers if the Ragex startup task exits unexpectedly" do
    pid = Process.whereis(MCPServerManager)
    manager_state = :sys.get_state(pid)

    on_exit(fn ->
      :sys.replace_state(pid, fn _ -> manager_state end)
    end)

    task = spawn(fn -> Process.sleep(:infinity) end)
    task_ref = make_ref()
    reply_tag = make_ref()
    caller = self()

    :sys.replace_state(pid, fn state ->
      %{
        state
        | ragex_status: :starting,
          ragex_task: task,
          ragex_task_ref: task_ref,
          waiting_callers: [{:start, {caller, reply_tag}}]
      }
    end)

    send(pid, {:DOWN, task_ref, :process, task, :killed})
    Process.exit(task, :kill)

    assert_receive {^reply_tag, {:error, {:ragex_task_exited, :killed}}}, 1_000

    assert %{ragex_status: :ready, ragex_task: nil, ragex_task_ref: nil, waiting_callers: []} =
             :sys.get_state(pid)
  end

  @tag :tmp_dir
  test "skips auto-SCIP on warm incremental restarts but preserves it on cold starts and force_refresh",
       %{tmp_dir: cache_root} do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "yoke_ragex_warm_scip_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    lib_dir = Path.join(tmp_dir, "lib")
    File.mkdir_p!(lib_dir)

    source_file = Path.join(lib_dir, "sample.ex")

    File.write!(source_file, """
    defmodule YokeWarmScipTest.Sample do
      def ping, do: :pong
    end
    """)

    previous_env =
      for key <- [:enable_auto_scip, :cache_root], do: {key, Application.fetch_env(:ragex, key)}

    on_exit(fn ->
      for {key, previous} <- previous_env do
        case previous do
          {:ok, value} -> Application.put_env(:ragex, key, value)
          :error -> Application.delete_env(:ragex, key)
        end
      end

      File.rm_rf!(tmp_dir)
    end)

    # Project cache hashes survive deletion of temporary source directories.
    # A private cache keeps earlier test runs from turning this cold start warm.
    Application.put_env(:ragex, :cache_root, cache_root)
    Application.put_env(:ragex, :enable_auto_scip, true)
    assert {:error, :not_found} = Ragex.Graph.Persistence.stats(tmp_dir)

    caller = self()

    observer = fn dir, opts ->
      send(caller, {:auto_scip_during_analysis, Application.get_env(:ragex, :enable_auto_scip)})
      Ragex.Analyzers.Directory.analyze_directory(dir, opts)
    end

    # Cold start (empty store): auto-SCIP remains enabled.
    assert {:ok, ^tmp_dir, _tools} =
             MCPServerManager.start_ragex(
               target_dir: tmp_dir,
               watch: false,
               notify: false,
               generate_embeddings: false,
               directory_analyzer: observer
             )

    assert_receive {:auto_scip_during_analysis, true}
    assert Application.get_env(:ragex, :enable_auto_scip) == true
    Ragex.Graph.Store.sync()
    assert Ragex.Graph.Store.stats().nodes > 0

    # Warm incremental restart: auto-SCIP is suppressed during analysis and restored afterward.
    assert {:ok, ^tmp_dir, _tools} =
             MCPServerManager.start_ragex(
               target_dir: tmp_dir,
               watch: false,
               notify: false,
               generate_embeddings: false,
               directory_analyzer: observer
             )

    assert_receive {:auto_scip_during_analysis, false}
    assert Application.get_env(:ragex, :enable_auto_scip) == true

    # Explicit force_refresh (e.g. /ragex reindex): auto-SCIP remains enabled.
    assert {:ok, ^tmp_dir, _tools} =
             MCPServerManager.start_ragex(
               target_dir: tmp_dir,
               watch: false,
               notify: false,
               force_refresh: true,
               generate_embeddings: false,
               directory_analyzer: observer
             )

    assert_receive {:auto_scip_during_analysis, true}
    assert Application.get_env(:ragex, :enable_auto_scip) == true
  end

  test "formats validation errors with dynamic language (JS/TS support)" do
    err_atom = %{
      type: :validation_error,
      language: :javascript,
      errors: [%{line: 12, message: "Unexpected token"}]
    }

    # Verify via private format_mcp_content or through validation error payload:
    formatted_atom_str = :erlang.apply(MCPServerManager, :format_mcp_content, [err_atom])

    assert formatted_atom_str =~
             "Validation Error: Code changes produced invalid javascript syntax:"

    assert formatted_atom_str =~ "● Line 12: Unexpected token"

    err_string_keys = %{
      "type" => "validation_error",
      "language" => "typescript",
      "errors" => [%{"line" => 42, "message" => "Type mismatch"}]
    }

    formatted_str = :erlang.apply(MCPServerManager, :format_mcp_content, [err_string_keys])

    assert formatted_str =~ "Validation Error: Code changes produced invalid typescript syntax:"
    assert formatted_str =~ "● Line 42: Type mismatch"
  end
end
