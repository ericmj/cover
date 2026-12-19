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
               ["Elixir.Own.Other.txt", "Elixir.Own.txt", "Elixir.Uses.txt", "cover.etf"] ++
                 ["lib", "uncovered.txt"]

      assert generated() == [
               "text coverage results in #{inspect(dir)} directory",
               "coverage gaps in #{inspect(Path.join(dir, "uncovered.txt"))}"
             ]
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
               "cover.css",
               "cover.etf",
               "cover.js",
               "index.html",
               "lcov.info",
               "lib",
               "uncovered.txt"
             ]

      assert generated() == [
               "lcov coverage results in #{inspect(dir)} directory",
               "HTML coverage results in #{inspect(dir)} directory",
               "text coverage results in #{inspect(dir)} directory",
               "coverage gaps in #{inspect(Path.join(dir, "uncovered.txt"))}"
             ]
    end

    # What `mix test --coverage-format html` passes on Elixir 1.21 and later.
    test "writes a single format", %{dir: dir} do
      assert write(dir, format: :html) ==
               ["Elixir.Own.Other.html", "Elixir.Own.html", "Elixir.Uses.html"] ++
                 ["cover.css", "cover.etf", "cover.js", "index.html", "lib", "uncovered.txt"]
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

  describe "uncovered.txt" do
    @legend """
    # Coverage gaps by file, one line per gap:
    #   FILE: totals
    #   FILE:LINE: uncovered: SOURCE   the line never ran
    #   FILE:LINE: partial: SOURCE  # CONSTRUCT: ARM=COUNT ...   the line ran, but an arm with =0 never did
    """

    defp uncovered(modules, dir) do
      Cover.Report.Uncovered.write(modules, dir)
      File.read!(Path.join(dir, "uncovered.txt"))
    end

    test "writes a block per file with gaps, sorted by path", %{dir: dir} do
      write_sources(dir)
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      kept = Path.expand(Path.join(dir, "lib/kept.ex"))
      uses = Path.expand(Path.join(dir, "lib/uses.ex"))

      # lib/uses.ex has no gaps. lib/kept.ex has no points, so its totals
      # have no branches part. The points on line 2 of lib/own.ex are joined
      # in order of column, the one without a column first.
      modules = %{
        Own => %{
          source: own,
          files: %{own => %{2 => 3, 4 => 0}, kept => %{3 => 1, 5 => 0}},
          branches: %{
            own => [point(2, 5, [3, 0], :&&), point(2, nil, [1, 0], :if)],
            kept => []
          }
        },
        Own.Other => %{
          source: own,
          files: %{own => %{8 => 2}},
          branches: %{own => [point(8, 3, [2, 0, 1])]}
        },
        Uses => %{
          source: uses,
          files: %{uses => %{2 => 1}, kept => %{3 => 4}},
          branches: %{uses => [point(2, 3, [1, 1])], kept => []}
        }
      }

      assert uncovered(modules, dir) == """
             #{@legend}\
             #{dir}/lib/kept.ex: 1 uncovered lines, 0 partial branches, lines 50.00% (1/2)
             #{dir}/lib/kept.ex:5: uncovered:   # <script>alert(1)</script>
             #{dir}/lib/own.ex: 1 uncovered lines, 3 partial branches, lines 66.67% (2/3), branches 57.14% (4/7)
             #{dir}/lib/own.ex:2: partial:   def a(x), do: x <> "<b>&</b>"  # if: a0=1 a1=0; &&: a0=3 a1=0
             #{dir}/lib/own.ex:4: uncovered:   def b(x) when x < 1, do: x
             #{dir}/lib/own.ex:8: partial:   def c, do: :c  # case: a0=2 a1=0 a2=1
             """
    end

    test "writes the legend alone when nothing has a gap", %{dir: dir} do
      write_sources(dir)
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      modules = %{Own => %{source: own, files: %{own => %{2 => 1}}, branches: %{own => []}}}

      assert uncovered(modules, dir) == @legend
    end

    test "leaves out a point whose arms are all 0 on a line that never ran", %{dir: dir} do
      write_sources(dir)
      own = Path.expand(Path.join(dir, "lib/own.ex"))

      # Line 2 ran, so its point is partial although no arm ran. Line 4
      # never ran and is listed without its point. Line 5 has no probe and
      # no arm ran. Line 3 has no probe and an arm ran. Line 8 never ran,
      # but an arm on another line did.
      modules = %{
        Own => %{
          source: own,
          files: %{own => %{2 => 1, 4 => 0, 8 => 0}},
          branches: %{
            own => [
              point(2, 3, [0, 0]),
              point(3, 3, [1, 0]),
              point(4, 3, [0, 0]),
              point(5, 3, [0, 0]),
              point(8, nil, [0, 1], :def)
            ]
          }
        }
      }

      assert uncovered(modules, dir) == """
             #{@legend}\
             #{dir}/lib/own.ex: 2 uncovered lines, 3 partial branches, lines 33.33% (1/3), branches 20.00% (2/10)
             #{dir}/lib/own.ex:2: partial:   def a(x), do: x <> "<b>&</b>"  # case: a0=0 a1=0
             #{dir}/lib/own.ex:3: partial:   # 'not' executable  # case: a0=1 a1=0
             #{dir}/lib/own.ex:4: uncovered:   def b(x) when x < 1, do: x
             #{dir}/lib/own.ex:8: uncovered:   def c, do: :c  # def: a0=0 a1=1
             """
    end

    test "sums the lines and points of every module in a file", %{dir: dir} do
      write_sources(dir)
      own = Path.expand(Path.join(dir, "lib/own.ex"))

      # A and B are a `defimpl` for two types: line 2 ran in B only, and
      # the point they share is listed once with its arms summed.
      modules = %{
        A => %{
          source: own,
          files: %{own => %{2 => 0, 4 => 0}},
          branches: %{own => [point(2, 3, [0, 0])]}
        },
        B => %{
          source: own,
          files: %{own => %{2 => 1, 4 => 0}},
          branches: %{own => [point(2, 3, [1, 0])]}
        }
      }

      assert uncovered(modules, dir) == """
             #{@legend}\
             #{dir}/lib/own.ex: 1 uncovered lines, 1 partial branches, lines 50.00% (1/2), branches 50.00% (1/2)
             #{dir}/lib/own.ex:2: partial:   def a(x), do: x <> "<b>&</b>"  # case: a0=1 a1=0
             #{dir}/lib/own.ex:4: uncovered:   def b(x) when x < 1, do: x
             """
    end

    test "drops the lines and points of a kept macro past the end of its file", %{dir: dir} do
      write_sources(dir)
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      kept = Path.expand(Path.join(dir, "lib/kept.ex"))
      uses = Path.expand(Path.join(dir, "lib/uses.ex"))

      # lib/kept.ex has 6 lines. Caller code that the macro files under its
      # own file keeps the caller's line numbers, here 9.
      modules = %{
        Own => %{
          source: own,
          files: %{own => %{2 => 1}, kept => %{3 => 0}},
          branches: %{own => [], kept => []}
        },
        Uses => %{
          source: uses,
          files: %{uses => %{2 => 1}, kept => %{3 => 0, 9 => 0}},
          branches: %{uses => [], kept => [point(9, 3, [1, 0])]}
        }
      }

      assert uncovered(modules, dir) == """
             #{@legend}\
             #{dir}/lib/kept.ex: 1 uncovered lines, 0 partial branches, lines 0.00% (0/1)
             #{dir}/lib/kept.ex:3: uncovered:     def k, do: "a" <> "b"
             """
    end

    test "writes the entries of a file that can't be read without source", %{dir: dir} do
      missing = Path.expand(Path.join(dir, "lib/missing.ex"))

      modules = %{
        Missing => %{
          source: missing,
          files: %{missing => %{3 => 0, 9 => 1}},
          branches: %{missing => [point(9, 3, [1, 0])]}
        }
      }

      assert uncovered(modules, dir) == """
             #{@legend}\
             #{dir}/lib/missing.ex: 1 uncovered lines, 1 partial branches, lines 50.00% (1/2), branches 50.00% (1/2)
             #{dir}/lib/missing.ex:3: uncovered:
             #{dir}/lib/missing.ex:9: partial:  # case: a0=1 a1=0
             """
    end
  end

  describe "HTML" do
    test "writes an index with each file's percentage, lines, modules and the totals", %{dir: dir} do
      write_sources(dir)
      Cover.Report.HTML.write(modules(dir), dir)
      index = File.read!(Path.join(dir, "index.html"))

      # Line 3 of lib/kept.ex counts once for Own and Uses. lib/uses.ex has
      # no lines and no row. lib/own.ex links to the page of Own, the first
      # module with it as its source; no module has lib/kept.ex as its
      # source.
      assert index_rows(index) == [
               %{
                 file: Path.join(dir, "lib/kept.ex"),
                 href: nil,
                 modules: [["Elixir.Own.html", "Own"], ["Elixir.Uses.html", "Uses"]],
                 cells: [["50.00%", "1/2"]]
               },
               %{
                 file: Path.join(dir, "lib/own.ex"),
                 href: "Elixir.Own.html",
                 modules: [["Elixir.Own.html", "Own"], ["Elixir.Own.Other.html", "Own.Other"]],
                 cells: [["66.67%", "2/3"]]
               }
             ]

      assert index =~ ~s(<tr data-file="#{dir}/lib/own.ex" data-lines="66.67"><td class="file">)
      assert index_cells(index, "tfoot") == [["60.00%", "3/5"]]
      assert index =~ ~s(<span class="value">60.00%</span>)
      assert index =~ "3 of 5 lines covered"
      refute index =~ "Branches"
    end

    test "writes the shared stylesheet and script that the pages link", %{dir: dir} do
      write_sources(dir)
      Cover.Report.HTML.write(modules(dir), dir)

      for asset <- ["cover.css", "cover.js"] do
        assert File.read!(Path.join(dir, asset)) ==
                 File.read!(Application.app_dir(:cover, ["priv/html/", asset]))
      end

      for page <- ["index.html", "Elixir.Own.html"] do
        html = File.read!(Path.join(dir, page))
        assert html =~ ~s(<link rel="stylesheet" href="cover.css">)
        assert html =~ ~s(<script src="cover.js" defer></script>)
        refute html =~ ~r/(src|href)="(https?:)?\/\//
      end

      # The stylesheet loads nothing but data: URLs.
      css = File.read!(Path.join(dir, "cover.css"))
      refute css =~ "@import"

      assert Regex.scan(~r/url\(\s*"?(\w+):/, css, capture: :all_but_first) |> Enum.uniq() == [
               ["data"]
             ]
    end

    test "writes a page per module with its files, counts and escaped source", %{dir: dir} do
      write_sources(dir)
      modules = modules(dir)
      Cover.Report.HTML.write(modules, dir)
      page = File.read!(Path.join(dir, "Elixir.Own.html"))

      assert page =~
               ~s(<nav class="crumbs" aria-label="Breadcrumb"><a href="index.html">Coverage</a>)

      assert page =~ ~s(<h1>Own</h1>\n<p class="path">#{dir}/lib/own.ex</p>)
      assert page =~ ~s(<span class="value">50.00%</span>)
      assert page =~ "1 of 2 lines covered"
      refute page =~ ~s(<span class="label">Branches</span>)

      # The other files are listed in the summary and linked to their
      # sections.
      assert page =~
               ~s(<details class="others"><summary>Also has lines in 1 other file</summary>\n) <>
                 ~s(<ul><li><a href="#f1">#{dir}/lib/kept.ex</a></li></ul></details>)

      assert page =~ ~s(<section class="file-section" id="f1">)

      # The module's own file first, then the other files, each line with
      # its anchor, count and class.
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      kept = Path.expand(Path.join(dir, "lib/kept.ex"))
      assert [{own_name, own_rows}, {kept_name, kept_rows}] = html_sections(page)
      assert own_name == Path.join(dir, "lib/own.ex") <> "1 of 2 lines covered"
      assert kept_name == Path.join(dir, "lib/kept.ex") <> "1 of 2 lines covered"

      for {file, prefix, rows} <- [{own, "", own_rows}, {kept, "f1-", kept_rows}] do
        lines = modules[Own].files[file]
        source = file |> File.read!() |> String.split("\n") |> Enum.drop(-1)
        assert Enum.map(rows, & &1.line) == Enum.to_list(1..length(source))
        assert Enum.map(rows, & &1.text) == source

        for %{line: line} = row <- rows do
          assert row.id == "#{prefix}L#{line}"
          assert row.href == row.id

          case lines do
            %{^line => 0} -> assert {row.class, row.count} == {"miss", "0"}
            %{^line => n} -> assert {row.class, row.count} == {"hit", "#{n}"}
            %{} -> assert {row.class, row.count} == {nil, ""}
          end
        end
      end

      # Source text is escaped.
      assert page =~ ~s(&quot;&lt;b&gt;&amp;&lt;/b&gt;&quot;)
      assert page =~ "# &#39;not&#39; executable"
      assert page =~ "# &lt;script&gt;alert(1)&lt;/script&gt;"
      refute page =~ "<b>"
      refute page =~ "<script>"

      # A file with no lines and a module with lines only in other files.
      assert [{"" <> _, uses_rows}, {_, [_, _, %{line: 3, count: "4"} | _]}] =
               html_sections(File.read!(Path.join(dir, "Elixir.Uses.html")))

      assert Enum.all?(uses_rows, &(&1.class == nil))
    end

    test "shortens counts from 10,000 on", %{dir: dir} do
      write_sources(dir)
      own = Path.expand(Path.join(dir, "lib/own.ex"))
      lines = %{1 => 9_999, 2 => 12_345, 3 => 123_456, 4 => 1_234_567, 5 => 723_858_200}
      modules = %{Own => %{source: own, files: %{own => lines}, branches: %{own => []}}}
      Cover.Report.HTML.write(modules, dir)
      [{_, rows}] = html_sections(File.read!(Path.join(dir, "Elixir.Own.html")))

      assert rows |> Enum.take(5) |> Enum.map(&{&1.count, &1.title}) == [
               {"9999", nil},
               {"12.3k", "12345"},
               {"123k", "123456"},
               {"1.2M", "1234567"},
               {"723M", "723858200"}
             ]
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
               ~s(<thead><tr><th data-sort="file" aria-sort="ascending">File</th><th data-sort="lines">Lines</th><th data-sort="branches">Branches</th></tr></thead>)

      assert Enum.map(index_rows(index), &{&1.file, &1.cells}) == [
               {Path.join(dir, "lib/kept.ex"), [["50.00%", "1/2"], ["-", nil]]},
               {Path.join(dir, "lib/own.ex"), [["66.67%", "2/3"], ["40.00%", "4/10"]]}
             ]

      assert index =~ ~s(<tr data-file="#{dir}/lib/kept.ex" data-lines="50.00">)

      assert index =~
               ~s(<tr data-file="#{dir}/lib/own.ex" data-lines="66.67" data-branches="40.00">)

      assert index_cells(index, "tfoot") == [["60.00%", "3/5"], ["40.00%", "4/10"]]
      assert index =~ "4 of 10 arms covered"
    end

    test "writes the branches of each line with points", %{dir: dir} do
      write_sources(dir)
      Cover.Report.HTML.write(branch_modules(dir), dir)
      page = File.read!(Path.join(dir, "Elixir.Own.html"))
      assert page =~ ~s(<span class="label">Branches</span><span class="value">40.00%</span>)
      assert page =~ "4 of 10 arms covered"
      assert page =~ ~s(<button type="button" id="expand" hidden>Expand branches</button>)

      # The lines of lib/own.ex, then those of lib/kept.ex, which has no
      # points. A line with an untaken arm is partial when it ran, or when
      # it has no probe and another of its arms was taken.
      rows =
        Regex.scan(
          ~r{<tr id="[\w-]+"(?: class="(\w+)")?><td><a href="#[\w-]+">(\d+)</a></td><td>(\d*)</td><td class="br">(.*?)</td>},
          page,
          capture: :all_but_first
        )
        |> Enum.map(fn [class, line, count, branches] ->
          [class, line, count, Regex.replace(~r/<[^>]*>/, branches, "")]
        end)

      assert Enum.take(rows, 9) == [
               ["", "1", "", ""],
               ["part", "2", "3", "3/4"],
               ["part", "3", "", "1/2"],
               ["miss", "4", "0", "0/2"],
               ["", "5", "", "0/2"],
               ["", "6", "", ""],
               ["", "7", "", ""],
               ["", "8", "", ""],
               ["", "9", "", ""]
             ]

      assert ["hit", "3", "1", ""] in Enum.drop(rows, 9)

      # The arms in the gutter label a checkbox that shows the row under
      # the line, with each point and arm, sorted by column, linking to
      # their lines.
      assert page =~ """
             <tr id="L2" class="part"><td><a href="#L2">2</a></td><td>3</td>\
             <td class="br"><input type="checkbox" id="b2" aria-label="Branches of line 2">\
             <label for="b2" class="part">3/4</label></td>\
             """

      assert page =~ ~r{<tr id="L2" [^\n]*</td></tr>\n<tr class="bd">}

      assert page =~ """
             <tr class="bd"><td colspan="3"></td><td><div class="pts">
             <div class="pt"><div><code>case</code><a href="#L2">2:3</a></div>
             <ul>
             <li><code>&lt;b&gt;&amp;</code><a href="#L2">2:3</a><span>1</span></li>
             <li class="miss"><code>a1</code><a href="#L2">2:4</a><span>0</span></li>
             </ul></div>
             <div class="pt"><div><code>if</code><a href="#L2">2:9</a></div>
             <ul>
             <li><code>a0</code><a href="#L2">2:9</a><span>1</span></li>
             <li><code>a1</code><a href="#L2">2:10</a><span>1</span></li>
             </ul></div>
             </div></td></tr>
             <tr id="L3" class="part">\
             """

      assert page =~ ~s(<label for="b4" class="miss">0/2</label>)
      assert page =~ ~s(<div class="pt"><div><code>case</code><a href="#L3">3</a></div>)

      # A module without points has no branch column.
      other = File.read!(Path.join(dir, "Elixir.Own.Other.html"))
      refute other =~ ~s(class="br")
      refute other =~ ~s(id="expand")
      refute other =~ ~s(<span class="label">Branches</span>)
      assert [{_, [_ | _]}] = html_sections(other)
    end

    # A file with a heredoc and CRLF line breaks, and an EEx template the
    # module has lines in.
    defp highlight_modules(dir) do
      file = Path.expand(Path.join(dir, "lib/doc.ex"))
      template = Path.expand(Path.join(dir, "lib/doc.eex"))

      File.write!(
        file,
        ~s[defmodule Doc do\r\n  @doc """\r\n  <b>\r\n  """\r\n  def f(_x), do: :ok # done\r\nend\r\n]
      )

      File.write!(template, "<%= :ok %>\n")

      %{
        Doc => %{
          source: file,
          files: %{file => %{5 => 1}, template => %{1 => 1}},
          branches: %{file => [], template => []}
        }
      }
    end

    @doc_lines [
      "defmodule Doc do",
      ~s(  @doc """),
      "  <b>",
      ~s(  """),
      "  def f(_x), do: :ok # done",
      "end"
    ]

    test "highlights .ex files lexed whole when makeup_elixir is loaded", %{dir: dir} do
      Cover.Report.HTML.write(highlight_modules(dir), dir)
      page = File.read!(Path.join(dir, "Elixir.Doc.html"))
      assert [{_, rows}, {_, [template_row]}] = html_sections(page)
      assert Enum.map(rows, & &1.text) == @doc_lines

      # The heredoc's lines are each in a string span, and no line keeps the
      # \r of its line break.
      assert Enum.map(rows, & &1.html) == [
               ~s(<span class="k">defmodule</span> <span class="m">Doc</span> <span class="k">do</span>),
               ~s(  <span class="t">@doc</span> <span class="s">&quot;&quot;&quot;</span>),
               ~s(<span class="s">  &lt;b&gt;</span>),
               ~s(<span class="s">  &quot;&quot;&quot;</span>),
               ~s[  <span class="k">def</span> <span class="f">f</span>(<span class="u">_x</span>), ] <>
                 ~s(<span class="a">do</span>: <span class="a">:ok</span> <span class="c"># done</span>),
               ~s(<span class="k">end</span>)
             ]

      # Templates aren't highlighted.
      assert template_row.html == "&lt;%= :ok %&gt;"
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

  # The rows of the index as maps with the file, the page it links to,
  # its modules as [href, name] and its cells as [percentage, lines].
  defp index_rows(index) do
    for [row] <- Regex.scan(~r{<tr data-file=.*?</tr>}, index) do
      [file, modules] =
        Regex.run(~r{<td class="file">(.*?) <span class="mods">(.*?)</span></td>}, row,
          capture: :all_but_first
        )

      href =
        case Regex.run(~r{^<a href="([^"]+)">}, file, capture: :all_but_first) do
          [href] -> href
          nil -> nil
        end

      %{
        file: text(file),
        href: href,
        modules: Regex.scan(~r{<a href="([^"]+)">([^<]+)</a>}, modules, capture: :all_but_first),
        cells: cells(row)
      }
    end
  end

  # The cells of the index's `<tfoot>`.
  defp index_cells(index, "tfoot") do
    [footer] = Regex.run(~r{<tfoot>.*?</tfoot>}, index)
    cells(footer)
  end

  defp cells(row) do
    for [percentage | lines] <-
          Regex.scan(
            ~r{<td class="pct[^"]*">.*?<span class="v">([^<]+)</span>(?:<span class="n">([^<]+)</span>)?</td>},
            row,
            capture: :all_but_first
          ) do
      [percentage, List.first(lines)]
    end
  end

  # The file sections of an HTML module page as {file, rows}, the file
  # being the text of the section's heading.
  defp html_sections(page) do
    [_ | sections] = String.split(page, "<h2>")

    for section <- sections do
      [name, rest] = String.split(section, "</h2>", parts: 2)

      rows =
        for [id, class, href, line, title, count, html] <-
              Regex.scan(
                ~r{<tr id="([\w-]+)"(?: class="(\w+)")?><td><a href="#([\w-]+)">(\d+)</a></td><td(?: title="(\d+)")?>([^<]*)</td>(?:<td class="br">.*?</td>)?<td>(.*)</td></tr>},
                rest,
                capture: :all_but_first
              ) do
          %{
            id: id,
            href: href,
            class: if(class == "", do: nil, else: class),
            line: String.to_integer(line),
            title: if(title == "", do: nil, else: title),
            count: count,
            text: text(html),
            html: html
          }
        end

      {text(name), rows}
    end
  end

  defp text(html), do: unescape(Regex.replace(~r/<[^>]*>/, html, ""))

  defp escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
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
