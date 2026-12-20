defmodule Cover.CollectTest do
  use ExUnit.Case, async: true

  import Cover.TestHelpers

  describe "table_results/3" do
    # Probes 1 and 2 are on line 3 of own.ex, probe 3 on line 5 of own.ex,
    # probes 4 and 5 on lines 5 and 7 of kept.ex.
    @table %{
      files: {"/own.ex", "/kept.ex"},
      probes: {{:line, 1, 3}, {:line, 1, 3}, {:line, 1, 5}, {:line, 2, 5}, {:line, 2, 7}},
      points: [],
      own_count: 0,
      hash: 0
    }

    @empty %{"/own.ex" => [], "/kept.ex" => []}

    test "sums the counters of each probe and of the probes on each line" do
      # Probe 1 has two counters, as when the compiler copied it. Probe 5
      # has none, as when the compiler removed the code it was in.
      coverage = {:line_counters, [{1, 2}, {2, 1}, {3, 0}, {4, 5}, {1, 3}]}

      assert Cover.Collect.table_results(@table, coverage, []) == %{
               source: "/own.ex",
               files: %{"/own.ex" => %{3 => 6, 5 => 0}, "/kept.ex" => %{5 => 5, 7 => 0}},
               branches: @empty
             }
    end

    test "with counts: false, a line is covered in every file with a probe on it" do
      # In line mode the VM reports each probe's line and whether it ran,
      # without its file: line 5 ran in one of the files.
      coverage = {:line, [{3, true}, {3, false}, {5, false}, {5, true}, {7, false}]}

      assert Cover.Collect.table_results(@table, coverage, []) == %{
               source: "/own.ex",
               files: %{"/own.ex" => %{3 => 1, 5 => 1}, "/kept.ex" => %{5 => 1, 7 => 0}},
               branches: @empty
             }
    end

    test "reads a line probe counted by the module's own counters" do
      # Probe 4 is on line 5 of kept.ex, which probe 3 has in own.ex.
      table = %{
        @table
        | probes: {{:line, 1, 3}, {:line, 1, 3}, {:line, 1, 5}, {:line, 2, 5, 1}, {:line, 2, 7}},
          own_count: 1
      }

      coverage = {:line_counters, [{1, 2}, {2, 1}, {3, 3}, {5, 1}]}

      assert Cover.Collect.table_results(table, coverage, [4]) == %{
               source: "/own.ex",
               files: %{"/own.ex" => %{3 => 3, 5 => 3}, "/kept.ex" => %{5 => 4, 7 => 1}},
               branches: @empty
             }
    end

    test "counts 0 for every line of a module that isn't loaded" do
      assert Cover.Collect.table_results(@table, :not_loaded, []) == %{
               source: "/own.ex",
               files: %{"/own.ex" => %{3 => 0, 5 => 0}, "/kept.ex" => %{5 => 0, 7 => 0}},
               branches: @empty
             }
    end

    test "keeps the module's own file when its probes are all in other files" do
      table = %{@table | files: {"/uses.ex", "/kept.ex"}, probes: {{:line, 2, 3}}}

      assert Cover.Collect.table_results(table, {:line_counters, [{1, 1}]}, []) ==
               %{
                 source: "/uses.ex",
                 files: %{"/uses.ex" => %{}, "/kept.ex" => %{3 => 1}},
                 branches: %{"/uses.ex" => [], "/kept.ex" => []}
               }
    end

    # Line probe 1, native branch probes 2 and 3, own branch probes 4 to 6
    # (own counters 1 to 3). A case on line 3 with arms counted by probes 2
    # and 4, a with step on line 5 whose "not matched" arm is reach probe 5
    # minus "matched" probe 3, and a cond on line 7 in kept.ex whose "no
    # clause matched" arm is reach probe 6 minus probe 2.
    @branch_table %{
      files: {"/own.ex", "/kept.ex"},
      probes:
        {{:line, 1, 3}, {:branch, :native}, {:branch, :native}, {:branch, 1}, {:branch, 2},
         {:branch, 3}},
      points: [
        {1, 3, 5, :case, [{":a", 4, 7, {:probe, 2}}, {"_", 5, 7, {:probe, 4}}]},
        {1, 5, nil, :<-,
         [
           {"matched", 5, nil, {:probe, 3}},
           {"not matched", 5, nil, {:derived, 5, [3]}}
         ]},
        {2, 7, 3, :cond,
         [{"x", 8, 9, {:probe, 2}}, {"no clause matched", 7, 3, {:derived, 6, [2]}}]}
      ],
      own_count: 3,
      hash: 0
    }

    test "counts arms from native and own counters and derives the others" do
      coverage = {:line_counters, [{1, 9}, {2, 4}, {3, 2}, {2, 1}]}

      assert Cover.Collect.table_results(@branch_table, coverage, [3, 7, 4]) == %{
               source: "/own.ex",
               files: %{"/own.ex" => %{3 => 9}, "/kept.ex" => %{}},
               branches: %{
                 "/own.ex" => [
                   %{
                     line: 3,
                     column: 5,
                     construct: :case,
                     arms: [
                       %{label: ":a", line: 4, column: 7, count: 5},
                       %{label: "_", line: 5, column: 7, count: 3}
                     ]
                   },
                   %{
                     line: 5,
                     column: nil,
                     construct: :<-,
                     arms: [
                       %{label: "matched", line: 5, column: nil, count: 2},
                       %{label: "not matched", line: 5, column: nil, count: 5}
                     ]
                   }
                 ],
                 "/kept.ex" => [
                   %{
                     line: 7,
                     column: 3,
                     construct: :cond,
                     arms: [
                       %{label: "x", line: 8, column: 9, count: 5},
                       # The reach count (4) is behind the arm's (5): never
                       # below 0.
                       %{label: "no clause matched", line: 7, column: 3, count: 0}
                     ]
                   }
                 ]
               }
             }
    end

    test "with counts: false, arm counts are 0 or 1 after deriving" do
      # Every branch probe is own in line mode.
      table = %{
        @branch_table
        | probes:
            {{:line, 1, 3}, {:branch, 1}, {:branch, 2}, {:branch, 3}, {:branch, 4}, {:branch, 5}},
          own_count: 5
      }

      results = Cover.Collect.table_results(table, {:line, [{3, true}]}, [2, 2, 0, 3, 2])

      counts =
        for {_file, points} <- results.branches,
            point <- points,
            do: Enum.map(point.arms, & &1.count)

      assert Enum.sort(counts) == Enum.sort([[1, 0], [1, 1], [1, 0]])
    end
  end

  describe "collect/3" do
    setup do
      dir = Path.join(System.tmp_dir!(), "cover_collect_#{System.unique_integer([:positive])}")
      compile_path = Path.join(dir, "ebin")
      consolidation_path = Path.join(dir, "consolidated")
      File.mkdir_p!(compile_path)
      File.mkdir_p!(consolidation_path)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{compile_path: compile_path, consolidation_path: consolidation_path}
    end

    test "reads the counters of the modules in the compile path", paths do
      called = name("Called")
      unloaded = name("Unloaded")

      write_beams(
        paths.compile_path,
        compile_instrumented("""
        defmodule #{inspect(called)} do
          def run(x) do
            x + 1
          end

          def unused do
            :unused
          end
        end

        defmodule #{inspect(unloaded)} do
          def run, do: :run
        end
        """)
      )

      purge([unloaded])
      assert called.run(1) == 2
      results = Cover.Collect.collect(paths.compile_path, paths.consolidation_path, [])
      file = instrumented_path("#{inspect(called)}.ex")

      assert results.modules[called] == %{
               source: file,
               files: %{file => %{3 => 1, 6 => 0}},
               branches: %{file => []}
             }

      # A module that isn't loaded has its probe table read from its beam.
      assert results.modules[unloaded] == %{
               source: file,
               files: %{file => %{12 => 0}},
               branches: %{file => []}
             }

      assert results.not_instrumented == []
    end

    test "reads the probe table of a module reloaded without one from its beam", paths do
      # A test recompiles the module with Code.compile_file/1, without debug
      # info, or loads it from another build path. The counts of the
      # instrumented version are lost with it.
      reloaded = name("Reloaded")
      source = "defmodule #{inspect(reloaded)} do\n  def run(x) do\n    x + 1\n  end\nend\n"
      write_beams(paths.compile_path, compile_instrumented(source))
      purge([reloaded])
      compile_string(source, Path.join(System.tmp_dir!(), "cover_collect_reloaded.ex"))
      assert reloaded.run(1) == 2

      results = Cover.Collect.collect(paths.compile_path, paths.consolidation_path, [])
      file = instrumented_path("#{inspect(reloaded)}.ex")

      assert results.modules[reloaded] == %{
               source: file,
               files: %{file => %{3 => 0}},
               branches: %{file => []}
             }

      assert results.not_instrumented == []
    end

    test "lists the modules without a probe table and why", paths do
      no_debug_info = name("NoDebugInfo")
      excluded = name("Excluded")
      erlang = :"cover_collect_test_#{System.unique_integer([:positive])}"

      write_beams(
        paths.compile_path,
        compile_instrumented("""
        defmodule #{inspect(no_debug_info)} do
          @compile {:debug_info, false}
          def run, do: :run
        end
        """)
      )

      write_beams(
        paths.compile_path,
        compile_string(
          "defmodule #{inspect(excluded)} do\n  def run, do: :run\nend\n",
          Path.join(System.tmp_dir!(), "cover_collect_excluded.ex")
        )
      )

      source = Path.join(paths.compile_path, "#{erlang}.erl")
      File.write!(source, "-module(#{erlang}).\n-export([run/0]).\nrun() -> run.\n")
      {:ok, ^erlang, binary} = :compile.noenv_file(String.to_charlist(source), [:binary])
      write_beams(paths.compile_path, [{erlang, binary}])
      purge([no_debug_info, excluded])

      results = Cover.Collect.collect(paths.compile_path, paths.consolidation_path, [])
      assert results.modules == %{}

      assert results.not_instrumented ==
               Enum.sort([
                 {no_debug_info, :no_debug_info},
                 {excluded, :excluded},
                 {erlang, :no_debug_info}
               ])
    end

    test "doesn't list the modules a dependency defines", paths do
      # Mox.defmock/2 defines a module in the caller's compile path with
      # deps/mox/lib/mox.ex as its source.
      mock = name("Mock")
      dep = Path.expand(Path.join(System.tmp_dir!(), "cover_collect_dep"))

      write_beams(
        paths.compile_path,
        compile_string(
          "defmodule #{inspect(mock)} do\n  def run, do: :run\nend\n",
          Path.join(dep, "lib/dep.ex")
        )
      )

      purge([mock])
      results = Cover.Collect.collect(paths.compile_path, paths.consolidation_path, [dep])
      assert results == %{modules: %{}, not_instrumented: []}

      results = Cover.Collect.collect(paths.compile_path, paths.consolidation_path, [])
      assert results == %{modules: %{}, not_instrumented: [{mock, :excluded}]}
    end

    test "takes a module's beam from the consolidation path when it's there", paths do
      protocol = name("Protocol")
      other = name("Other")
      body = "do\n  def run, do: :run\nend\n"

      # The beam in the compile path is instrumented, the consolidated one
      # isn't, so the module is reported as not instrumented.
      write_beams(
        paths.compile_path,
        compile_instrumented("defmodule #{inspect(protocol)} #{body}")
      )

      purge([protocol])

      write_beams(
        paths.consolidation_path,
        compile_string(
          "defmodule #{inspect(protocol)} #{body}",
          Path.join(System.tmp_dir!(), "cover_collect_consolidated.ex")
        )
      )

      # A consolidated beam without one in the compile path (a protocol of
      # Elixir or a dep) isn't the project's.
      write_beams(
        paths.consolidation_path,
        compile_instrumented("defmodule #{inspect(other)} #{body}")
      )

      purge([protocol, other])
      results = Cover.Collect.collect(paths.compile_path, paths.consolidation_path, [])
      assert results == %{modules: %{}, not_instrumented: [{protocol, :excluded}]}
    end
  end

  describe "start/3" do
    test "sets the counters of the loaded modules to zero" do
      dir = Path.join(System.tmp_dir!(), "cover_reset_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      counted = name("Counted")
      macros = name("Macros")

      write_beams(
        dir,
        compile_instrumented("""
        defmodule #{inspect(counted)} do
          def run, do: :run
        end

        defmodule #{inspect(macros)} do
          defmacro run, do: :run
        end
        """)
      )

      file = instrumented_path("#{inspect(counted)}.ex")
      counted.run()
      assert Cover.Collect.module(counted).files == %{file => %{2 => 1}}

      # A module without probes is loaded without coverage, and resetting
      # it would raise.
      assert :erlang.module_loaded(macros)
      assert Cover.Collect.start(dir, Path.join(dir, "consolidated"), true) == :ok
      assert Cover.Collect.module(counted).files == %{file => %{2 => 0}}
    end

    test "keeps the counts without reset" do
      dir = Path.join(System.tmp_dir!(), "cover_keep_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      counted = name("Counted")

      write_beams(
        dir,
        compile_instrumented("""
        defmodule #{inspect(counted)} do
          def run(x), do: if(x, do: :yes, else: :no)
        end
        """)
      )

      # The arms share the line with its line probe, so they're counted by
      # own counters, which the transform created.
      file = instrumented_path("#{inspect(counted)}.ex")
      counted.run(true)
      assert Cover.Collect.start(dir, Path.join(dir, "consolidated"), false) == :ok
      counted.run(false)

      %{files: files, branches: %{^file => [%{arms: arms}]}} = Cover.Collect.module(counted)
      assert files == %{file => %{2 => 2}}
      assert Enum.map(arms, & &1.count) |> Enum.sort() == [1, 1]
    end
  end

  defp name(suffix),
    do: Module.concat(__MODULE__, "#{suffix}#{System.unique_integer([:positive])}")

  # Compiles `source` under the transform's root, as a file named after the
  # first module in it, and unloads the modules when the test ends.
  defp compile_instrumented(source) do
    [_, first] = Regex.run(~r/defmodule (\S+)/, source)
    modules = compile_string(source, instrumented_path("#{first}.ex"))
    on_exit(fn -> purge(Enum.map(modules, &elem(&1, 0))) end)
    modules
  end

  defp write_beams(dir, modules) do
    for {module, binary} <- modules do
      File.write!(Path.join(dir, "#{module}.beam"), binary)
    end
  end
end
