defmodule Cover.ReportTest do
  use ExUnit.Case, async: true

  import Cover.TestHelpers, only: [parse_lcov: 1]

  # Source files live under the current directory, so report paths are
  # relative to it as in a project.
  setup do
    dir = Path.join("tmp", "report_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "lib"))
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # A module with lines in its own file and in a kept macro's file, and a
  # second module in the same own file.
  defp modules(dir) do
    own = Path.expand(Path.join(dir, "lib/own.ex"))
    kept = Path.expand(Path.join(dir, "lib/kept.ex"))
    uses = Path.expand(Path.join(dir, "lib/uses.ex"))

    %{
      Own => %{
        source: own,
        files: %{own => %{2 => 3, 4 => 0}, kept => %{3 => 1, 5 => 0}},
        branches: %{own => [], kept => []}
      },
      Own.Other => %{source: own, files: %{own => %{8 => 2}}, branches: %{own => []}},
      Uses => %{
        source: uses,
        files: %{uses => %{}, kept => %{3 => 4}},
        branches: %{uses => [], kept => []}
      }
    }
  end

  describe "write/2" do
    setup do
      shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(shell) end)
    end

    defp write(dir, opts) do
      write_sources(dir)
      results = %{modules: modules(dir), not_instrumented: []}
      Cover.Report.write(results, [output: dir, summary: false] ++ opts)
      dir |> File.ls!() |> Enum.sort()
    end

    defp generated do
      receive do
        {:mix_shell, :info, ["Generated " <> rest]} -> [rest | generated()]
      after
        0 -> []
      end
    end

    test "writes text by default", %{dir: dir} do
      assert write(dir, []) ==
               ["Elixir.Own.Other.txt", "Elixir.Own.txt", "Elixir.Uses.txt", "cover.etf", "lib"]

      assert generated() == ["text coverage results in #{inspect(dir)} directory"]
    end

    test "writes the counts of lines and arms to cover.etf", %{dir: dir} do
      write_sources(dir)
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      modules = put_in(modules(dir)[Own][:branches], %{own => [point(2, 3, [1, 0])]})
      Cover.Report.write(%{modules: modules, not_instrumented: []}, output: dir, summary: false)
      etf = dir |> Path.join("cover.etf") |> File.read!() |> :erlang.binary_to_term()

      assert etf == %{version: 2, modules: modules}
    end

    test "writes each format in a list", %{dir: dir} do
      assert write(dir, format: [:lcov, :html, :text, :lcov]) == [
               "Elixir.Own.Other.html",
               "Elixir.Own.Other.txt",
               "Elixir.Own.html",
               "Elixir.Own.txt",
               "Elixir.Uses.html",
               "Elixir.Uses.txt",
               "cover.etf",
               "index.html",
               "lcov.info",
               "lib"
             ]

      assert generated() == [
               "lcov coverage results in #{inspect(dir)} directory",
               "HTML coverage results in #{inspect(dir)} directory",
               "text coverage results in #{inspect(dir)} directory"
             ]
    end

    # What `mix test --coverage-format html` passes on Elixir 1.21 and later.
    test "writes a single format", %{dir: dir} do
      assert write(dir, format: :html) ==
               ["Elixir.Own.Other.html", "Elixir.Own.html", "Elixir.Uses.html"] ++
                 ["cover.etf", "index.html", "lib"]
    end

    test "raises on an unknown format before writing anything", %{dir: dir} do
      message =
        "Unknown coverage format [:text, :json], expected :text, :html, :lcov or a list of them"

      assert_raise Mix.Error, message, fn -> write(dir, format: [:text, :json]) end
      assert_raise Mix.Error, ~r/format \[\]/, fn -> write(dir, format: []) end
      assert File.ls!(dir) == ["lib"]
    end
  end

  describe "text" do
    setup do
      shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(shell) end)
    end

    test "appends a section per file with branch points", %{dir: dir} do
      write_sources(dir)
      modules = modules(dir)
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      kept = Path.expand(Path.join(dir, "lib/kept.ex"))

      ok = %{
        line: 4,
        column: 3,
        construct: :case,
        arms: [
          %{label: "{:ok, _}", line: 4, column: 7, count: 3},
          %{label: "{:error, _}", line: 5, column: 7, count: 0}
        ]
      }

      branches = %{
        own => [ok, point(2, nil, [1, 0], :if)],
        kept => [point(3, 9, [2, 2], :&&)]
      }

      text = fn modules, output ->
        results = %{modules: modules, not_instrumented: []}
        Cover.Report.write(results, output: output, summary: false)
        text = File.read!(Path.join(output, "Elixir.Own.txt"))
        String.replace(text, ~r/by COVER .*\n/, "by COVER\n")
      end

      without = text.(modules, Path.join(dir, "without"))
      with = text.(put_in(modules[Own][:branches], branches), Path.join(dir, "with"))

      # The file sections stay byte for byte the same.
      assert with == """
             #{without}
             Branches in #{own}
             2:- if  a0=1 a1=0
             4:3 case  {:ok, _}=3 {:error, _}=0

             Branches in #{kept}
             3:9 &&  a0=2 a1=2
             """

      # A module without points, or with an empty list for a file.
      empty = put_in(modules[Own][:branches], %{own => []})
      assert text.(empty, Path.join(dir, "empty")) == without
    end
  end

  describe "summary" do
    setup do
      shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(shell) end)
    end

    # One module with one of its two lines covered: 50% in total. Uses has
    # no lines, so lib/uses.ex has no row.
    defp write_summary(dir, opts) do
      write_sources(dir)
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      uses = Path.expand(Path.join(dir, "lib/uses.ex"))

      modules = %{
        Own => %{source: own, files: %{own => %{2 => 1, 4 => 0}}, branches: %{own => []}},
        Uses => %{source: uses, files: %{uses => %{}}, branches: %{uses => []}}
      }

      Cover.Report.write(%{modules: modules, not_instrumented: []}, [output: dir] ++ opts)
      messages()
    end

    # lib/own.ex has the lines of Own and Own.Other, line 2 in both, and 2
    # of its 4 arms taken. lib/kept.ex has a line and a point of Own, with 1
    # of its 2 arms taken. lib/uses.ex has a line and no points. In total,
    # 4 of 5 lines and 3 of 6 arms.
    defp write_branch_summary(dir, opts) do
      write_sources(dir)
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      kept = Path.expand(Path.join(dir, "lib/kept.ex"))
      uses = Path.expand(Path.join(dir, "lib/uses.ex"))

      modules = %{
        Own => %{
          source: own,
          files: %{own => %{2 => 1, 4 => 0}, kept => %{3 => 1}},
          branches: %{
            own => [point(2, 3, [1, 0]), point(4, 3, [1, 0])],
            kept => [point(3, 9, [0, 1])]
          }
        },
        Own.Other => %{source: own, files: %{own => %{2 => 0, 8 => 1}}, branches: %{}},
        Uses => %{source: uses, files: %{uses => %{2 => 1}}, branches: %{uses => []}}
      }

      Cover.Report.write(%{modules: modules, not_instrumented: []}, [output: dir] ++ opts)
      messages()
    end

    defp messages do
      receive do
        {:mix_shell, :info, [message]} -> [IO.iodata_to_binary(message) | messages()]
      after
        0 -> []
      end
    end

    test "passes when the total equals the threshold", %{dir: dir} do
      # A total below the threshold registers exit status 3 for the test VM,
      # so `mix cover` tests check that end to end.
      messages = write_summary(dir, summary: [threshold: 50])
      own = Path.join(dir, "lib/own.ex")
      # Without branch points there's no Branches column.
      assert "| Percentage | #{String.pad_trailing("File", String.length(own))} |" in messages
      assert "|     50.00% | #{own} |" in messages
      assert Enum.any?(messages, &(&1 =~ ~r/\|\s+50\.00%\s+\|\s+Total\s+\|/))
      refute Enum.any?(messages, &(&1 =~ "uses.ex"))
      refute Enum.any?(messages, &(&1 =~ "threshold not met"))
    end

    test "prints each file's line and branch percentage", %{dir: dir} do
      messages = write_branch_summary(dir, summary: [threshold: 0])
      width = String.length(Path.join(dir, "lib/uses.ex"))
      name = &String.pad_trailing(&1, width)
      rule = "|------------|----------|-#{String.duplicate("-", width)}-|"

      assert Enum.take(messages, 8) == [
               "| Percentage | Branches | #{name.("File")} |",
               rule,
               "|     66.67% |   50.00% | #{name.(Path.join(dir, "lib/own.ex"))} |",
               "|    100.00% |   50.00% | #{name.(Path.join(dir, "lib/kept.ex"))} |",
               "|    100.00% |        - | #{name.(Path.join(dir, "lib/uses.ex"))} |",
               rule,
               "|     80.00% |   50.00% | #{name.("Total")} |",
               ""
             ]

      refute Enum.any?(messages, &(&1 =~ "threshold not met"))
    end

    test "passes when the branch total equals the branch threshold", %{dir: dir} do
      # A branch total below the threshold registers exit status 3 for the
      # test VM, so a `mix cover.report` test checks that end to end.
      messages = write_branch_summary(dir, summary: [threshold: 0, branch_threshold: 50])
      refute Enum.any?(messages, &(&1 =~ "threshold not met"))
    end

    test "prints no summary and checks no threshold with summary: false", %{dir: dir} do
      messages = write_summary(dir, summary: false)
      refute Enum.any?(messages, &(&1 =~ "| Percentage |"))
      refute Enum.any?(messages, &(&1 =~ "threshold not met"))
    end
  end

  describe "export/2 and merge/2" do
    # Exports `lines` of Own in lib/own.ex and lib/kept.ex, and the branch
    # points in `lines[:branches]` as `[own: points, kept: points]`, if any.
    defp export(dir, name, lines, not_instrumented \\ []) do
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      kept = Path.expand(Path.join(dir, "lib/kept.ex"))
      files = %{own => lines[:own], kept => lines[:kept]}
      paths = %{own: own, kept: kept}

      result =
        case lines[:branches] do
          nil ->
            %{source: own, files: files, branches: %{}}

          branches ->
            %{
              source: own,
              files: files,
              branches: Map.new(branches, fn {key, points} -> {paths[key], points} end)
            }
        end

      results = %{modules: %{Own => result}, not_instrumented: not_instrumented}

      path = Path.join(dir, "cover/#{name}.cover")
      Cover.Report.export(results, path)
      path
    end

    test "sums the counts of each module, file and line", %{dir: dir} do
      write_sources(dir)
      a = export(dir, "a", [own: %{2 => 3, 4 => 0}, kept: %{3 => 1}], [{:a, :erlang}])

      b =
        export(dir, "b", [own: %{2 => 1, 4 => 2}, kept: %{3 => 0, 5 => 1}], [
          {:a, :erlang},
          {B, :no_debug_info}
        ])

      own = Path.expand(Path.join(dir, "lib/own.ex"))
      kept = Path.expand(Path.join(dir, "lib/kept.ex"))

      assert Cover.Report.merge([a, b], []) == %{
               modules: %{
                 Own => %{
                   source: own,
                   files: %{own => %{2 => 4, 4 => 2}, kept => %{3 => 1, 5 => 1}},
                   branches: %{}
                 }
               },
               not_instrumented: [{B, :no_debug_info}, {:a, :erlang}]
             }
    end

    test "sums the counts of each arm of each module, file and point", %{dir: dir} do
      write_sources(dir)

      a =
        export(dir, "a",
          own: %{2 => 1},
          kept: %{3 => 1},
          branches: [own: [point(2, 3, [1, 0]), point(2, 9, [0, 0])], kept: [point(3, 9, [2, 0])]]
        )

      b =
        export(dir, "b",
          own: %{2 => 1},
          kept: %{3 => 0},
          branches: [own: [point(2, 3, [1, 2]), point(2, 9, [0, 1])], kept: [point(3, 9, [0, 0])]]
        )

      own = Path.expand(Path.join(dir, "lib/own.ex"))
      kept = Path.expand(Path.join(dir, "lib/kept.ex"))

      assert Cover.Report.merge([a, b], []).modules[Own].branches == %{
               own => [point(2, 3, [2, 2]), point(2, 9, [0, 1])],
               kept => [point(3, 9, [2, 0])]
             }

      assert Cover.Report.merge([a, b], counts: false).modules[Own].branches == %{
               own => [point(2, 3, [1, 1]), point(2, 9, [0, 1])],
               kept => [point(3, 9, [1, 0])]
             }
    end

    test "matches arms and points that two compiles list in different orders", %{dir: dir} do
      write_sources(dir)

      a =
        export(dir, "a",
          own: %{2 => 1},
          kept: %{},
          branches: [own: [point(2, 3, [1, 0]), point(2, 9, [1, 1], :def)]]
        )

      # Another compile lists the arms of each point, and the points on the
      # line, in the other order.
      reversed = fn point -> %{point | arms: Enum.reverse(point.arms)} end

      b =
        export(dir, "b",
          own: %{2 => 1},
          kept: %{},
          branches: [own: [reversed.(point(2, 9, [2, 0], :def)), reversed.(point(2, 3, [0, 5]))]]
        )

      own = Path.expand(Path.join(dir, "lib/own.ex"))

      assert Cover.Report.merge([a, b], []).modules[Own].branches == %{
               own => [point(2, 3, [1, 5]), point(2, 9, [3, 1], :def)]
             }
    end

    test "raises when two exports list different branch points", %{dir: dir} do
      write_sources(dir)
      a = export(dir, "a", own: %{2 => 1}, kept: %{}, branches: [own: [point(2, 3, [1, 0])]])
      b = export(dir, "b", own: %{2 => 1}, kept: %{}, branches: [own: [point(2, 3, [1, 0, 0])]])

      message =
        "Can't merge the coverage exports #{a} and #{b}: they list different branch points " <>
          "of Own in #{dir}/lib/own.ex, for example because they were made by different " <>
          "versions of Elixir or Cover, or with and without --compile-time"

      assert_raise Mix.Error, message, fn -> Cover.Report.merge([a, b], []) end

      # The same points with other positions.
      b = export(dir, "b", own: %{2 => 1}, kept: %{}, branches: [own: [point(2, 4, [1, 0])]])
      assert_raise Mix.Error, message, fn -> Cover.Report.merge([a, b], []) end
    end

    test "raises on an export of another version", %{dir: dir} do
      write_sources(dir)
      a = export(dir, "a", own: %{2 => 1}, kept: %{})
      b = Path.join(dir, "cover/b.cover")
      export = a |> File.read!() |> :erlang.binary_to_term()
      File.write!(b, :erlang.term_to_binary(%{export | version: 1}))

      message =
        "Can't merge the coverage export #{b}: it was made by another version of Cover. " <>
          ~s(Run "mix cover" again to export it with this one)

      assert_raise Mix.Error, message, fn -> Cover.Report.merge([a, b], []) end
    end

    test "counts a line as 1 when it ran in any export with counts: false", %{dir: dir} do
      write_sources(dir)
      a = export(dir, "a", own: %{2 => 1, 4 => 0}, kept: %{3 => 3})
      b = export(dir, "b", own: %{2 => 1, 4 => 0}, kept: %{3 => 0})
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      kept = Path.expand(Path.join(dir, "lib/kept.ex"))

      assert Cover.Report.merge([a, b], counts: false).modules[Own].files ==
               %{own => %{2 => 1, 4 => 0}, kept => %{3 => 1}}
    end

    test "stores paths relative to the project root", %{dir: dir} do
      # Partitions on different CI machines often check out at different
      # paths. An export stores paths relative to the directory it was
      # written from, and merge/2 expands them against its own.
      write_sources(dir)
      a = export(dir, "a", own: %{2 => 1}, kept: %{}, branches: [own: [point(2, 3, [1, 0])]])
      relative = Path.join(dir, "lib/own.ex")
      kept = Path.join(dir, "lib/kept.ex")

      assert %{
               version: 2,
               modules: %{Own => %{source: ^relative, files: files, branches: branches}},
               digests: digests
             } = a |> File.read!() |> :erlang.binary_to_term()

      assert Map.keys(files) == Enum.sort([relative, kept])
      assert Map.keys(branches) == [relative]
      assert Map.keys(digests) == Enum.sort([relative, kept])

      # An export from a checkout elsewhere, with the same sources.
      other =
        :erlang.term_to_binary(%{
          version: 2,
          modules: %{
            Own => %{
              source: relative,
              files: %{relative => %{2 => 2}},
              branches: %{relative => [point(2, 3, [0, 1])]}
            }
          },
          not_instrumented: [],
          digests: Map.take(digests, [relative])
        })

      b = Path.join(dir, "cover/b.cover")
      File.write!(b, other)
      own = Path.expand(relative)

      assert Cover.Report.merge([a, b], []).modules[Own] == %{
               source: own,
               files: %{own => %{2 => 3}, Path.expand(kept) => %{}},
               branches: %{own => [point(2, 3, [1, 1])]}
             }
    end

    test "raises when a source file differs between two exports", %{dir: dir} do
      write_sources(dir)
      a = export(dir, "a", own: %{2 => 1}, kept: %{})
      own = Path.join(dir, "lib/own.ex")
      File.write!(own, File.read!(own) <> "# changed\n")
      b = export(dir, "b", own: %{2 => 1}, kept: %{})

      message =
        "Can't merge the coverage exports #{a} and #{b}: " <>
          "they were made from different versions of #{own}"

      assert_raise Mix.Error, message, fn -> Cover.Report.merge([a, b], []) end
    end
  end

  describe "lcov" do
    test "writes one record per source file with the summed counts", %{dir: dir} do
      modules = modules(dir)
      Cover.Report.Lcov.write(modules, dir)

      records = parse_lcov(File.read!(Path.join(dir, "lcov.info")))

      assert Map.keys(records) == [
               Path.join(dir, "lib/kept.ex"),
               Path.join(dir, "lib/own.ex"),
               Path.join(dir, "lib/uses.ex")
             ]

      # Every module's lines, summed per file and line.
      expected =
        for {_module, %{files: files}} <- modules,
            {file, lines} <- files,
            {line, count} <- lines,
            reduce: %{} do
          acc ->
            file = Path.relative_to(file, File.cwd!())
            update_in(acc, [Access.key(file, %{}), Access.key(line, 0)], &(&1 + count))
        end

      for {file, record} <- records do
        lines = Map.get(expected, file, %{})
        assert record.da == lines
        assert record.lf == map_size(lines)
        assert record.lh == Enum.count(lines, fn {_, count} -> count > 0 end)
      end

      assert records[Path.join(dir, "lib/kept.ex")].da == %{3 => 5, 5 => 0}
      assert records[Path.join(dir, "lib/uses.ex")] == %{da: %{}, lf: 0, lh: 0}
    end

    test "writes the records in order of path and line", %{dir: dir} do
      file = Path.expand(Path.join(dir, "lib/a.ex"))
      result = %{source: file, files: %{file => %{10 => 1, 9 => 0}}, branches: %{file => []}}
      Cover.Report.Lcov.write(%{A => result}, dir)

      assert File.read!(Path.join(dir, "lcov.info")) == """
             SF:#{dir}/lib/a.ex
             DA:9,0
             DA:10,1
             LF:2
             LH:1
             end_of_record
             """
    end

    test "writes the branch records of every module ahead of the lines", %{dir: dir} do
      file = Path.expand(Path.join(dir, "lib/a.ex"))
      other = Path.expand(Path.join(dir, "lib/b.ex"))

      modules = %{
        B => %{
          source: file,
          files: %{file => %{3 => 0}},
          branches: %{file => [point(3, 5, [1, 0])]}
        },
        A => %{
          source: file,
          files: %{file => %{3 => 2, 5 => 0}, other => %{1 => 1}},
          branches: %{
            file => [
              # The line ran, so untaken arms are 0.
              point(3, nil, [0, 0]),
              point(7, 3, [0, 0]),
              point(3, 9, [0, 2]),
              point(5, 3, [0, 0])
            ],
            other => []
          }
        }
      }

      Cover.Report.Lcov.write(modules, dir)

      # Points on one line are numbered by module, then column. A point
      # whose arms are all 0 on a line with count 0 (5) or without a probe
      # (7) is `-`.
      assert File.read!(Path.join(dir, "lcov.info")) == """
             SF:#{dir}/lib/a.ex
             BRDA:3,0,0,0
             BRDA:3,0,1,2
             BRDA:3,1,0,0
             BRDA:3,1,1,0
             BRDA:3,2,0,1
             BRDA:3,2,1,0
             BRDA:5,0,0,-
             BRDA:5,0,1,-
             BRDA:7,0,0,-
             BRDA:7,0,1,-
             BRF:10
             BRH:2
             DA:3,2
             DA:5,0
             LF:2
             LH:1
             end_of_record
             SF:#{dir}/lib/b.ex
             DA:1,1
             LF:1
             LH:1
             end_of_record
             """

      assert parse_lcov(File.read!(Path.join(dir, "lcov.info")))["#{dir}/lib/a.ex"].brda
             |> Enum.take(2) == [{3, 0, 0, 0}, {3, 0, 1, 2}]
    end

    test "writes a point several modules have once with its arms summed", %{dir: dir} do
      file = Path.expand(Path.join(dir, "lib/a.ex"))

      # A and B are a `defimpl` for two types. A has two equal points on
      # line 3, which stay apart and each match one of B's.
      modules = %{
        A => %{
          source: file,
          files: %{file => %{3 => 1}},
          branches: %{file => [point(3, nil, [1, 0]), point(3, nil, [0, 0])]}
        },
        B => %{
          source: file,
          files: %{file => %{3 => 1}},
          branches: %{file => [point(3, nil, [0, 1]), point(3, nil, [0, 0]), point(3, 5, [1, 0])]}
        }
      }

      Cover.Report.Lcov.write(modules, dir)

      assert File.read!(Path.join(dir, "lcov.info")) == """
             SF:#{dir}/lib/a.ex
             BRDA:3,0,0,1
             BRDA:3,0,1,1
             BRDA:3,1,0,0
             BRDA:3,1,1,0
             BRDA:3,2,0,1
             BRDA:3,2,1,0
             BRF:6
             BRH:3
             DA:3,2
             LF:1
             LH:1
             end_of_record
             """

      assert {[{^file, [A, B], 100.0, 50.0}], 100.0, 50.0} =
               Cover.Report.file_percentages(modules)
    end

    test "drops the lines and points past the end of their file", %{dir: dir} do
      write_sources(dir)
      uses = Path.expand(Path.join(dir, "lib/uses.ex"))
      kept = Path.expand(Path.join(dir, "lib/kept.ex"))
      missing = Path.expand(Path.join(dir, "lib/missing.ex"))

      # lib/kept.ex has 6 lines. Caller code that a kept macro files under
      # its own file keeps the caller's line numbers, here 7 and 9. A file
      # that can't be read keeps every line.
      modules = %{
        Uses => %{
          source: uses,
          files: %{
            uses => %{2 => 1},
            kept => %{3 => 1, 6 => 0, 7 => 1, 9 => 0},
            missing => %{9 => 1}
          },
          branches: %{
            uses => [],
            kept => [point(6, 3, [0, 1]), point(9, 3, [1, 0])],
            missing => []
          }
        }
      }

      Cover.Report.Lcov.write(modules, dir)
      records = parse_lcov(File.read!(Path.join(dir, "lcov.info")))
      assert records["#{dir}/lib/kept.ex"].da == %{3 => 1, 6 => 0}
      assert records["#{dir}/lib/kept.ex"].brda == [{6, 0, 0, 0}, {6, 0, 1, 1}]
      assert records["#{dir}/lib/missing.ex"].da == %{9 => 1}
    end
  end

  describe "HTML" do
    test "writes an index with each file's percentage, modules and the total", %{dir: dir} do
      write_sources(dir)
      Cover.Report.HTML.write(modules(dir), dir)
      index = File.read!(Path.join(dir, "index.html"))

      rows =
        Regex.scan(
          ~r{<tr><td>([^<]+)</td><td class="modules">(.*?)</td><td class="percentage">([^<]+)</td></tr>},
          index,
          capture: :all_but_first
        )

      # Line 3 of lib/kept.ex counts once for Own and Uses. lib/uses.ex has
      # no lines and no row.
      assert rows == [
               [
                 Path.join(dir, "lib/kept.ex"),
                 ~s(<a href="Elixir.Own.html">Own</a>, <a href="Elixir.Uses.html">Uses</a>),
                 "50.00%"
               ],
               [
                 Path.join(dir, "lib/own.ex"),
                 ~s(<a href="Elixir.Own.html">Own</a>, <a href="Elixir.Own.Other.html">Own.Other</a>),
                 "66.67%"
               ]
             ]

      assert index =~
               ~s(<tfoot><tr><td>Total</td><td></td><td class="percentage">60.00%</td></tr></tfoot>)

      refute index =~ "<script"
      refute index =~ ~r/(src|href)="https?:/
    end

    test "writes a page per module with its files, counts and escaped source", %{dir: dir} do
      write_sources(dir)
      modules = modules(dir)
      Cover.Report.HTML.write(modules, dir)
      page = File.read!(Path.join(dir, "Elixir.Own.html"))

      assert page =~ "<p>50.00% of the lines in #{dir}/lib/own.ex covered</p>"

      # The module's own file first, then the other files, each line with
      # its count and class.
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      kept = Path.expand(Path.join(dir, "lib/kept.ex"))
      assert [{own_name, own_rows}, {kept_name, kept_rows}] = html_sections(page)
      assert own_name == Path.join(dir, "lib/own.ex")
      assert kept_name == Path.join(dir, "lib/kept.ex")

      for {file, rows} <- [{own, own_rows}, {kept, kept_rows}] do
        lines = modules[Own].files[file]
        source = file |> File.read!() |> String.split("\n") |> Enum.drop(-1)
        assert Enum.map(rows, & &1.line) == Enum.to_list(1..length(source))
        assert Enum.map(rows, & &1.text) == source

        for %{line: line} = row <- rows do
          case lines do
            %{^line => 0} -> assert {row.class, row.count} == {"uncovered", "0"}
            %{^line => n} -> assert {row.class, row.count} == {"covered", "#{n}"}
            %{} -> assert {row.class, row.count} == {nil, ""}
          end
        end
      end

      # Source text is escaped.
      assert page =~ ~s(x &lt;&gt; &quot;&lt;b&gt;&amp;&lt;/b&gt;&quot;)
      assert page =~ "# &#39;not&#39; executable"
      assert page =~ "# &lt;script&gt;alert(1)&lt;/script&gt;"
      refute page =~ "<b>"
      refute page =~ "<script"

      # A file with no lines and a module with lines only in other files.
      assert [{"" <> _, uses_rows}, {_, [_, _, %{line: 3, count: "4"} | _]}] =
               html_sections(File.read!(Path.join(dir, "Elixir.Uses.html")))

      assert Enum.all?(uses_rows, &(&1.class == nil))
    end

    # Own has 4 of the 8 arms in its own file taken, Own.Other and Uses have
    # no points.
    defp branch_modules(dir) do
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      [arm | arms] = point(2, 3, [1, 0]).arms

      points = [
        %{point(2, 3, [1, 0]) | arms: [%{arm | label: "<b>&"} | arms]},
        point(4, 3, [0, 0]),
        point(2, 9, [1, 1], :if),
        # Points on lines without a probe, one with an arm taken.
        point(3, nil, [0, 1]),
        point(5, nil, [0, 0])
      ]

      put_in(modules(dir)[Own][:branches], %{own => points})
    end

    test "writes each file's branch percentage to the index", %{dir: dir} do
      write_sources(dir)
      Cover.Report.HTML.write(branch_modules(dir), dir)
      index = File.read!(Path.join(dir, "index.html"))

      assert index =~
               ~s(<thead><tr><th>File</th><th>Modules</th><th class="percentage">Coverage</th><th class="percentage">Branches</th></tr></thead>)

      rows =
        Regex.scan(
          ~r{<tr><td>([^<]+)</td><td class="modules">.*?</td><td class="percentage">[^<]+</td><td class="percentage">([^<]+)</td></tr>},
          index,
          capture: :all_but_first
        )

      assert rows == [
               [Path.join(dir, "lib/kept.ex"), "-"],
               [Path.join(dir, "lib/own.ex"), "40.00%"]
             ]

      assert index =~
               ~s(<td>Total</td><td></td><td class="percentage">60.00%</td><td class="percentage">40.00%</td></tr>)
    end

    test "writes the branches of each line with points", %{dir: dir} do
      write_sources(dir)
      Cover.Report.HTML.write(branch_modules(dir), dir)
      page = File.read!(Path.join(dir, "Elixir.Own.html"))
      assert page =~ "<p>40.00% of the branches in #{dir}/lib/own.ex covered</p>"

      rows =
        Regex.scan(
          ~r{<tr(?: class="(\w+)")?><td class="line">(\d+)</td><td class="count">(\d*)</td><td class="branches">([\d/]*)</td>},
          page,
          capture: :all_but_first
        )

      # The lines of lib/own.ex, then those of lib/kept.ex, which has no
      # points. A line with an untaken arm is partial when it ran, or when
      # it has no probe and another of its arms was taken.
      assert Enum.take(rows, 9) == [
               ["", "1", "", ""],
               ["partial", "2", "3", "3/4"],
               ["partial", "3", "", "1/2"],
               ["uncovered", "4", "0", "0/2"],
               ["", "5", "", "0/2"],
               ["", "6", "", ""],
               ["", "7", "", ""],
               ["", "8", "", ""],
               ["", "9", "", ""]
             ]

      assert ["covered", "3", "1", ""] in Enum.drop(rows, 9)

      # Each point and arm under the line, sorted by column.
      assert page =~ """
             &lt;/b&gt;&quot;</td></tr>
             <tr class="details"><td></td><td></td><td></td><td><details><summary>Branches</summary>
             <ul>
             <li>case at 2:3
             <ul>
             <li>&lt;b&gt;&amp; at 2:3: 1</li>
             <li>a1 at 2:4: 0</li>
             </ul></li>
             <li>if at 2:9
             <ul>
             <li>a0 at 2:9: 1</li>
             <li>a1 at 2:10: 1</li>
             </ul></li>
             </ul></details></td></tr>
             <tr class="partial"><td class="line">3</td>\
             """

      assert page =~ "<li>case at 3\n<ul>\n<li>a0 at 3: 0</li>"

      # A module without points has no branch column.
      other = File.read!(Path.join(dir, "Elixir.Own.Other.html"))
      refute other =~ ~s(class="branches")
      refute other =~ "of the branches"
      assert [{_, [_ | _]}] = html_sections(other)
    end
  end

  # A branch point in the shape of `Cover.Collect`, with arms labelled
  # "a0", "a1", ... on the point's line.
  defp point(line, column, counts, construct \\ :case) do
    arms =
      for {count, i} <- Enum.with_index(counts) do
        %{label: "a#{i}", line: line, column: column && column + i, count: count}
      end

    %{line: line, column: column, construct: construct, arms: arms}
  end

  defp write_sources(dir) do
    File.write!(Path.join(dir, "lib/own.ex"), """
    defmodule Own do
      def a(x), do: x <> "<b>&</b>"
      # 'not' executable
      def b(x) when x < 1, do: x
    end

    defmodule Own.Other do
      def c, do: :c
    end
    """)

    File.write!(Path.join(dir, "lib/kept.ex"), """
    defmacro __using__(_) do
      quote location: :keep do
        def k, do: "a" <> "b"
      end
      # <script>alert(1)</script>
    end
    """)

    File.write!(Path.join(dir, "lib/uses.ex"), """
    defmodule Uses do
      use Kept
    end
    """)
  end

  # The file sections of an HTML module page as {file, rows}.
  defp html_sections(page) do
    [_ | sections] = String.split(page, "<h2>")

    for section <- sections do
      [name, rest] = String.split(section, "</h2>", parts: 2)

      rows =
        for [class, line, count, text] <-
              Regex.scan(
                ~r{<tr(?: class="(\w+)")?><td class="line">(\d+)</td><td class="count">(\d*)</td><td class="code">(.*)</td></tr>},
                rest,
                capture: :all_but_first
              ) do
          %{
            class: if(class == "", do: nil, else: class),
            line: String.to_integer(line),
            count: count,
            text: unescape(text)
          }
        end

      {unescape(name), rows}
    end
  end

  defp unescape(html) do
    html
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&amp;", "&")
  end
end
