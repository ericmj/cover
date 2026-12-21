# End-to-end tests of `mix cover` and `mix cover.report` on copies of the
# projects in test/fixtures (see Cover.MixCase). Each module runs its own
# `mix` commands in its own copy, so the modules run concurrently; the tests
# of a module share its runs.

defmodule Mix.Tasks.CoverTest.Project do
  use Cover.MixCase, async: true

  setup_all do
    dir = copy_project()

    set_test_coverage(
      dir,
      "[tool: Cover, summary: [threshold: 0], format: [:text, :html, :lcov]]"
    )

    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    %{dir: dir, output: output, status: status}
  end

  test "runs the tests with coverage and writes the text report", context do
    %{dir: dir, output: output, status: status} = context
    assert status == 0, output
    assert output =~ sample_row("70.00", "75.00")
    assert output =~ "output: café"

    report = File.read!(Path.join(dir, "cover/Elixir.Sample.txt"))
    assert report =~ ~r"^File generated from (\w:)?/.*/lib/sample.ex by COVER"

    # The `if`'s literal body (:positive) is counted on the `if`'s line, and
    # unused/0's (:never) on its own line.
    assert source_lines(report, 1..14) == [
             "        |  defmodule Sample do",
             "        |    def classify(x) do",
             "     2..|      if x > 0 do",
             "        |        :positive",
             "        |      else",
             "     1..|        negative(x)",
             "        |      end",
             "        |    end",
             "        |  ",
             "     1..|    defp negative(0), do: :zero",
             "     0..|    defp negative(_), do: :negative",
             "        |  ",
             "        |    def unused do",
             "     0..|      :never"
           ]

    # The modules are instrumented in memory, and the beams Mix compiled in
    # its build path have no probe table.
    beam = Path.join(dir, "_build/test/lib/sample/ebin/Elixir.Sample.beam")
    {:ok, {Sample, [attributes: attributes]}} = :beam_lib.chunks(~c"#{beam}", [:attributes])
    refute Keyword.has_key?(attributes, Cover.Transform.attribute())
    refute File.exists?(Path.join(dir, "_build/test/cover/lib"))
  end

  test "reports consolidated protocols and their implementations", %{dir: dir} = context do
    assert context.status == 0, context.output
    size = File.read!(Path.join(dir, "cover/Elixir.Sample.Size.txt"))

    assert source_lines(size, 18..19) == [
             "     2..|  defprotocol Sample.Size do",
             "     1..|    def size(term)"
           ]

    impl = File.read!(Path.join(dir, "cover/Elixir.Sample.Size.List.txt"))
    assert source_lines(impl, 24..24) == ["     1..|      length(list)"]
  end

  test "reports generated code, structs and macro-only modules", %{dir: dir} = context do
    assert context.status == 0, context.output

    # Code that `use GenServer` injects from GenServer's file isn't instrumented.
    server = File.read!(Path.join(dir, "cover/Elixir.Sample.Server.txt"))

    assert source_lines(server, 29..32) == [
             "        |    use GenServer",
             "        |  ",
             "        |    def init(state) do",
             "     1..|      {:ok, state}"
           ]

    point = File.read!(Path.join(dir, "cover/Elixir.Sample.Point.txt"))

    assert source_lines(point, 2..5) == [
             "        |    defstruct x: 0, y: 0",
             "        |  ",
             "        |    def new(x) do",
             "     0..|      %Sample.Point{x: x}"
           ]

    # Sample.Macros has no probes and is loaded while compiling
    # Sample.UsesMacros, before the counters are reset.
    macros = File.read!(Path.join(dir, "cover/Elixir.Sample.Macros.txt"))

    assert source_lines(macros, 2..3) == [
             "        |    defmacro double(x) do",
             "        |      quote do: unquote(x) * 2"
           ]
  end

  test "warns about the modules that aren't instrumented", %{dir: dir} = context do
    %{output: output, status: status} = context
    assert status == 0, output

    assert output =~ """
           these modules aren't instrumented and are missing from the coverage results:

             * Sample.NoDebugInfo (compiled without debug info)
           """

    refute File.exists?(Path.join(dir, "cover/Elixir.Sample.NoDebugInfo.txt"))

    # Consolidated protocols from Elixir and deps aren't the project's.
    refute output =~ "Enumerable"
  end

  test "reports the project's Erlang modules", %{dir: dir} = context do
    assert context.status == 0, context.output
    %{source: source, files: files, branches: branches} = etf_modules(dir)[:sample_erl]
    assert source =~ ~r"^(\w:)?/.*/src/sample_erl.erl$"
    hrl = Path.join(Path.dirname(source), "sample_erl.hrl")

    # As OTP's line_coverage places probes, with the function from the
    # included file under that file.
    assert files == %{source => %{5 => 0, 8 => 2, 9 => 1, 10 => 1}, hrl => %{2 => 1, 4 => 0}}

    assert branches == %{
             source => [
               %{
                 line: 8,
                 column: 5,
                 construct: :case,
                 arms: [
                   %{label: "true", line: 9, column: 9, count: 1},
                   %{label: "false", line: 10, column: 9, count: 1}
                 ]
               }
             ],
             hrl => [
               %{
                 line: 1,
                 column: 1,
                 construct: :function,
                 arms: [
                   %{label: "(0)", line: 1, column: 1, count: 1},
                   %{label: "(_)", line: 3, column: 1, count: 0}
                 ]
               }
             ]
           }

    report = File.read!(Path.join(dir, "cover/sample_erl.txt"))
    assert [{^source, own_lines}, {^hrl, hrl_lines}] = sections(report)

    assert Enum.slice(own_lines, 4..10) == [
             "     0..|  one() -> 1.",
             "        |  ",
             "        |  sign(X) ->",
             "     2..|      case X > 0 of",
             "     1..|          true -> positive;",
             "     1..|          false -> not_positive(X)",
             "        |      end."
           ]

    assert Enum.slice(hrl_lines, 0..3) == [
             "        |  not_positive(0) ->",
             "     1..|      zero;",
             "        |  not_positive(_) ->",
             "     0..|      negative."
           ]
  end

  test "instruments an Erlang module after its parse transforms", %{dir: dir} = context do
    assert context.status == 0, context.output

    # ms_transform turned the fun given to ets:fun2ms/1 into a match
    # specification, a literal on line 6.
    %{source: source, files: files, branches: branches} = etf_modules(dir)[:sample_ms]
    assert source =~ ~r"^(\w:)?/.*/src/sample_ms.erl$"
    assert files == %{source => %{6 => 1}}
    assert branches == %{source => []}
  end

  test "reports lines in other files after the module's own source", %{dir: dir} = context do
    assert context.status == 0, context.output

    # Code that `use Sample.Kept` injects with `location: :keep`.
    report = File.read!(Path.join(dir, "cover/Elixir.Sample.UsesKept.txt"))
    assert [{own, own_lines}, {kept, kept_lines}] = sections(report)
    assert own =~ ~r"^(\w:)?/.*/lib/uses_kept.ex$"
    assert kept =~ ~r"^(\w:)?/.*/lib/kept.ex$"
    # The caller's own clause of a function the macro also defines a clause
    # of is in the caller's file. uses_kept.ex has no final newline, and the
    # next section still starts after a blank line.
    assert Enum.at(own_lines, 3) == "     0..|    def handle(_other), do: :unknown"
    assert Enum.at(own_lines, 5) == "     1..|    def own, do: kept(1)"

    assert Enum.slice(kept_lines, 1..8) == [
             "        |    defmacro __using__(_opts) do",
             "        |      quote location: :keep do",
             "        |        def kept(x) do",
             "     1..|          x + 1",
             "        |        end",
             "        |  ",
             "     0..|        def kept_unused do",
             "        |          :unused"
           ]

    # An EEx template compiled into a function. EEx assigns `<%= item %>` to
    # a variable it generates without a line, and the line comes from the
    # expression.
    report = File.read!(Path.join(dir, "cover/Elixir.Sample.Template.txt"))
    assert [{_own, _}, {template, template_lines}] = sections(report)
    assert template =~ ~r"^(\w:)?/.*/lib/template.eex$"

    assert template_lines == [
             "     1..|  <%= for item <- items do %>",
             "     2..|    <%= item %>",
             "        |  <% end %>",
             "     1..|  <%= if items == [] do %>",
             "        |    none",
             "        |  <% end %>"
           ]
  end

  test "writes the formats in test_coverage's :format", %{dir: dir} = context do
    %{output: output, status: status} = context
    assert status == 0, output
    assert output =~ ~s(Generated text coverage results in "cover" directory)
    assert output =~ ~s(Generated HTML coverage results in "cover" directory)
    assert output =~ ~s(Generated lcov coverage results in "cover" directory)
    assert File.exists?(Path.join(dir, "cover/Elixir.Sample.txt"))

    # lcov has the counts of cover.etf, summed per file, with paths relative
    # to the project root (the directory of the absolute paths in cover.etf,
    # which may differ from `dir` by a symlink).
    %{modules: modules} =
      dir |> Path.join("cover/cover.etf") |> File.read!() |> :erlang.binary_to_term()

    root = String.replace_suffix(modules[Sample].source, "/lib/sample.ex", "")

    expected =
      for {_module, %{files: files}} <- modules, {file, lines} <- files, reduce: %{} do
        acc ->
          file = Path.relative_to(file, root)
          Map.update(acc, file, lines, &Map.merge(&1, lines, fn _, a, b -> a + b end))
      end

    records = Cover.TestHelpers.parse_lcov(File.read!(Path.join(dir, "cover/lcov.info")))
    assert Map.keys(records) == Map.keys(expected)
    assert "lib/sample.ex" in Map.keys(records)
    assert "lib/template.eex" in Map.keys(records)

    for {file, record} <- records do
      assert record.da == expected[file], file
      assert record.lf == map_size(expected[file])
      assert record.lh == Enum.count(expected[file], fn {_, count} -> count > 0 end)
    end

    # Cover.ReportTest checks the rows of the pages.
    index = File.read!(Path.join(dir, "cover/index.html"))

    assert index =~
             ~s(<td class="file"><a href="Elixir.Sample.html"><span class="dir">lib/</span>sample.ex</a> ) <>
               ~s(<span class="mods"><a href="Elixir.Sample.html">Sample</a>, )

    assert File.exists?(Path.join(dir, "cover/cover.css"))
    assert File.exists?(Path.join(dir, "cover/cover.js"))

    # The project doesn't have makeup_elixir, so the source isn't
    # highlighted.
    page = File.read!(Path.join(dir, "cover/Elixir.Sample.html"))
    assert page =~ ~s(<h2><span><span class="dir">lib/</span>sample.ex</span>)

    assert page =~
             ~s(<td><a href="#L1">1</a></td><td></td><td class="br"></td><td>defmodule Sample do</td>)

    refute page =~ ~s(<span class="k">)
  end

  test "writes the gaps of every file to uncovered.txt", %{dir: dir} = context do
    %{output: output, status: status} = context
    assert status == 0, output
    assert output =~ ~s(Generated coverage gaps in "cover/uncovered.txt"\n)
    uncovered = File.read!(Path.join(dir, "cover/uncovered.txt"))
    entries = String.split(uncovered, "\n", trim: true)

    assert Enum.filter(entries, &String.starts_with?(&1, "lib/sample.ex")) == [
             "lib/sample.ex: 3 uncovered lines, 1 partial branches, " <>
               "lines 70.00% (7/10), branches 75.00% (3/4)",
             "lib/sample.ex:10: partial:   defp negative(0), do: :zero  # def: (0)=1 (_)=0",
             "lib/sample.ex:11: uncovered:   defp negative(_), do: :negative",
             "lib/sample.ex:14: uncovered:     :never",
             "lib/sample.ex:22: uncovered: defimpl Sample.Size, for: List do"
           ]

    # The lines that never ran are those with count 0 in lcov.
    records = Cover.TestHelpers.parse_lcov(File.read!(Path.join(dir, "cover/lcov.info")))

    lcov =
      for {file, %{da: da}} <- records, {line, 0} <- da, do: "#{file}:#{line}"

    listed =
      for entry <- entries,
          [location] <- [Regex.run(~r/^[^:]+:\d+(?=: uncovered:)/, entry)],
          do: location

    assert Enum.sort(listed) == Enum.sort(lcov)
    assert "lib/kept.ex:8" in listed
  end

  test "collects branch counts", %{dir: dir} = context do
    assert context.status == 0, context.output

    %{source: source, branches: branches} = etf_modules(dir)[Sample]
    assert branches == %{source => sample_points(1)}
  end

  test "writes the branch points of cover.etf to lcov", %{dir: dir} = context do
    assert context.status == 0, context.output
    modules = etf_modules(dir)
    root = String.replace_suffix(modules[Sample].source, "/lib/sample.ex", "")

    # Each file's arms, as {point line, count}, from every module with points
    # in it.
    expected =
      for {_module, %{branches: branches}} <- modules,
          {file, points} <- branches,
          point <- points,
          arm <- point.arms,
          reduce: %{} do
        acc ->
          arm = {point.line, arm.count}
          Map.update(acc, Path.relative_to(file, root), [arm], &[arm | &1])
      end

    records = Cover.TestHelpers.parse_lcov(File.read!(Path.join(dir, "cover/lcov.info")))

    for {file, record} <- records do
      arms = Map.get(expected, file, [])
      # `-` is an arm of a point that never ran.
      brda = for {line, _block, _branch, taken} <- Map.get(record, :brda, []), do: {line, taken}

      assert Enum.sort(Enum.map(brda, fn {line, t} -> {line, if(t == "-", do: 0, else: t)} end)) ==
               Enum.sort(arms),
             file

      if arms != [] do
        assert record.brf == length(arms), file
        assert record.brh == Enum.count(arms, fn {_line, count} -> count > 0 end), file
      end
    end

    sample =
      for {line, _, _, taken} <- records["lib/sample.ex"].brda, line < 12, do: {line, taken}

    assert sample == [{3, 1}, {3, 1}, {10, 1}, {10, 0}]
  end

  test "prints a row per file with lines and the totals of lcov", %{dir: dir} = context do
    %{output: output, status: status} = context
    assert status == 0, output
    records = Cover.TestHelpers.parse_lcov(File.read!(Path.join(dir, "cover/lcov.info")))
    percentage = &String.to_float(String.trim_trailing(&1, "%"))

    # {percentage, branches} by file, "-" for a file without points.
    rows =
      for [lines, branches, name] <-
            Regex.scan(~r/^\|\s+(\S+%)\s+\|\s+(\S+)\s+\|\s+(\S+)\s+\|$/m, output,
              capture: :all_but_first
            ),
          into: %{},
          do: {name, {percentage.(lines), branches}}

    assert "lib/template.eex" in Map.keys(rows)

    assert Enum.sort(Map.keys(rows) -- ["Total"]) ==
             Enum.sort(for {file, %{lf: lf}} <- records, lf > 0, do: file)

    for {file, record} <- records, record.lf > 0 do
      {lines, branches} = rows[file]
      assert_in_delta lines, record.lh / record.lf * 100, 0.005, file

      if record[:brf] do
        assert_in_delta percentage.(branches), record.brh / record.brf * 100, 0.005, file
      else
        assert branches == "-", file
      end
    end

    sum = fn key -> records |> Map.values() |> Enum.map(&Map.get(&1, key, 0)) |> Enum.sum() end
    {total, branch_total} = rows["Total"]
    assert_in_delta total, sum.(:lh) / sum.(:lf) * 100, 0.005
    assert_in_delta percentage.(branch_total), sum.(:brh) / sum.(:brf) * 100, 0.005
  end

  test "writes Sample's branch points to the text and HTML reports", %{dir: dir} = context do
    assert context.status == 0, context.output
    source = etf_modules(dir)[Sample].source

    text =
      for point <- sample_points(1) do
        arms = Enum.map_join(point.arms, " ", &"#{&1.label}=#{&1.count}")
        "#{point.line}:#{point.column || "-"} #{point.construct}  #{arms}\n"
      end

    report = File.read!(Path.join(dir, "cover/Elixir.Sample.txt"))
    assert String.ends_with?(report, "\n\nBranches in #{source}\n#{text}")

    page = File.read!(Path.join(dir, "cover/Elixir.Sample.html"))
    assert page =~ ~s(<span class="label">Branches</span><span class="value">75.00%</span>)

    assert page =~
             ~s(<tr id="L3" class="hit"><td><a href="#L3">3</a></td><td>2</td><td class="br">) <>
               ~s(<input type="checkbox" id="b3" aria-label="Branches of line 3"><label for="b3" class="hit">2/2</label></td>)

    assert page =~
             ~s(<tr id="L10" class="part"><td><a href="#L10">10</a></td><td>1</td><td class="br">) <>
               ~s(<input type="checkbox" id="b10" aria-label="Branches of line 10"><label for="b10" class="part">1/2</label></td>)

    assert page =~
             ~s(<div class="pt"><div><code>def</code><a href="#L10">10:8</a></div>\n<ul>\n) <>
               ~s[<li><code>(0)</code><a href="#L10">10:8</a><span>1</span></li>\n] <>
               ~s[<li class="miss"><code>(_)</code><a href="#L11">11:8</a><span>0</span></li>]

    index = File.read!(Path.join(dir, "cover/index.html"))

    assert index =~
             ~s(<a href="Elixir.Sample.Size.List.html">Sample.Size.List</a></span></td>) <>
               ~s(<td class="pct q2"><svg class="meter" viewBox="0 0 100 1" preserveAspectRatio="none" aria-hidden="true"><rect width="70.00" height="1"/></svg><span class="v">70.00%</span>) <>
               ~s(<span class="n">7/10</span></td>) <>
               ~s(<td class="pct q3"><svg class="meter" viewBox="0 0 100 1" preserveAspectRatio="none" aria-hidden="true"><rect width="75.00" height="1"/></svg><span class="v">75.00%</span>)
  end

  test "doesn't count calls made while compiling", %{dir: dir} = context do
    assert context.status == 0, context.output

    # Sample.Constants calls Sample.Helper.double/1 only to compute a module
    # attribute, while compiling.
    report = File.read!(Path.join(dir, "cover/Elixir.Sample.Helper.txt"))
    assert source_lines(report, 3..3) == ["     0..|      x * 2"]
  end
end

defmodule Mix.Tasks.CoverTest.Cache do
  use Cover.MixCase, async: true

  test "keeps one instrumented binary per module and reuses it" do
    dir = copy_project()
    cache = Path.join(dir, "_build/test/cover/cache/line_counters-unique_lines")
    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output
    entries = File.ls!(cache)
    [sample] = Enum.filter(entries, &String.starts_with?(&1, "Elixir.Sample-"))
    %{mtime: mtime} = File.stat!(Path.join(cache, sample), time: :posix)

    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output
    assert output =~ sample_row("70.00", "75.00")
    # Mix can consolidate the protocols again, so only Sample's entry is
    # checked to be the same.
    assert length(File.ls!(cache)) == length(entries)
    assert File.stat!(Path.join(cache, sample), time: :posix).mtime == mtime

    sample_ex = Path.join(dir, "lib/sample.ex")

    File.write!(
      sample_ex,
      String.replace(File.read!(sample_ex), "def unused do", "def unused2 do")
    )

    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output
    assert [new] = Enum.filter(File.ls!(cache), &String.starts_with?(&1, "Elixir.Sample-"))
    assert new != sample
  end
end

defmodule Mix.Tasks.CoverTest.FailingTests do
  use Cover.MixCase, async: true

  test "exits with the status of mix test" do
    {output, status} = mix(copy_project(), ["cover", "--only", "fail"])
    assert status == 2, output
    assert output =~ "1) test fails (SampleTest)"
  end
end

defmodule Mix.Tasks.CoverTest.Arguments do
  use Cover.MixCase, async: true

  test "passes arguments and ELIXIR_ERL_OPTIONS unchanged" do
    # Through mix.bat, cmd.exe would interpret `&`, `^` and `%` in the
    # arguments.
    dir = copy_project()

    File.write!(Path.join(dir, "test/arguments_tests.exs"), """
    defmodule ArgumentsTest do
      use ExUnit.Case

      @tag arg: "a&b^c%PATH%"
      test "prints the emulator flag" do
        IO.puts("cover_arg: \#{inspect(:init.get_argument(:cover_arg))}")
      end
    end
    """)

    {output, status} =
      mix(dir, ["cover", "--only", "arg:a&b^c%PATH%"],
        env: [{"ELIXIR_ERL_OPTIONS", "-cover_arg x"}]
      )

    assert status == 0, output
    assert output =~ ~s(Including tags: [arg: "a&b^c%PATH%"])
    assert output =~ ~s|cover_arg: {:ok, [[~c"x"]]}|
  end
end

defmodule Mix.Tasks.CoverTest.PathDependency do
  use Cover.MixCase, async: true

  test "doesn't instrument a path dependency inside the project" do
    # Mix compiles it as its own project, without Cover on the code path.
    dir = copy_project()
    File.mkdir_p!(Path.join(dir, "sub/lib"))

    File.write!(Path.join(dir, "sub/mix.exs"), """
    defmodule Sub.MixProject do
      use Mix.Project
      def project, do: [app: :sub, version: "0.1.0"]
    end
    """)

    File.write!(Path.join(dir, "sub/lib/sub.ex"), "defmodule Sub, do: def(hi, do: :hi)\n")
    mix_exs = Path.join(dir, "mix.exs")

    File.write!(
      mix_exs,
      String.replace(File.read!(mix_exs), "deps: [", ~s|deps: [{:sub, path: "sub"},|)
    )

    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output
    assert output =~ sample_row("70.00", "75.00")
    refute output =~ "sub/lib/sub.ex"
  end
end

defmodule Mix.Tasks.CoverTest.Unloaded do
  use Cover.MixCase, async: true

  test "reports a module a test unloaded with zero counts" do
    dir = copy_project()
    File.write!(Path.join(dir, "lib/gone.ex"), "defmodule Gone, do: def(hello, do: :world)\n")

    File.write!(Path.join(dir, "test/gone_tests.exs"), """
    defmodule GoneTest do
      use ExUnit.Case

      test "unloads Gone" do
        assert Gone.hello() == :world
        :code.purge(Gone)
        true = :code.delete(Gone)
        :code.purge(Gone)
        refute :erlang.module_loaded(Gone)
      end
    end
    """)

    {output, status} = mix(dir, ["cover", "test/gone_tests.exs"])
    assert status == 0, output
    refute output =~ "* Gone ("
    %{source: source, files: files} = etf_modules(dir)[Gone]
    assert Path.basename(source) == "gone.ex"
    assert files == %{source => %{1 => 0}}
  end
end

defmodule Mix.Tasks.CoverTest.LoadedWhileCompiling do
  use Cover.MixCase, async: true

  test "instruments a module loaded while compiling whose @on_load refuses an upgrade" do
    # UsesExclusive calls Exclusive while it compiles, which loads it in the
    # VM that runs the tests. Exclusive's @on_load fails while another
    # instance of it is current, as a NIF library without an upgrade
    # callback does.
    dir = copy_project()

    File.write!(Path.join(dir, "lib/exclusive.ex"), """
    defmodule Exclusive do
      @on_load :init

      def init do
        if :erlang.module_loaded(__MODULE__), do: :refused, else: :ok
      end

      def value(x) do
        x + 1
      end
    end
    """)

    File.write!(Path.join(dir, "lib/uses_exclusive.ex"), """
    defmodule UsesExclusive do
      @two Exclusive.value(1)
      def two, do: @two
    end
    """)

    File.write!(Path.join(dir, "test/exclusive_tests.exs"), """
    defmodule ExclusiveTest do
      use ExUnit.Case
      test "calls Exclusive", do: assert(Exclusive.value(2) == 3)
    end
    """)

    {output, status} = mix(dir, ["cover", "test/exclusive_tests.exs"])
    assert status == 0, output
    %{source: source, files: files} = etf_modules(dir)[Exclusive]
    assert Path.basename(source) == "exclusive.ex"
    assert files == %{source => %{5 => 1, 9 => 1}}
  end
end

defmodule Mix.Tasks.CoverTest.PlainBuildOnCodePath do
  use Cover.MixCase, async: true

  test "counts a module first called after a test puts the plain build on the code path" do
    # ex_doc's tests prepend _build/test/lib/ex_doc/ebin, which holds the
    # beams of a plain `mix test`.
    dir = copy_project()
    File.write!(Path.join(dir, "lib/lazy.ex"), "defmodule Lazy, do: def(hello, do: :world)\n")

    File.write!(Path.join(dir, "test/lazy_tests.exs"), """
    defmodule LazyTest do
      use ExUnit.Case

      test "calls Lazy" do
        Code.prepend_path("_build/dev/lib/sample/ebin")
        assert Lazy.hello() == :world
      end
    end
    """)

    {output, status} = mix(dir, ["compile"])
    assert status == 0, output
    assert File.exists?(Path.join(dir, "_build/dev/lib/sample/ebin/Elixir.Lazy.beam"))

    {output, status} = mix(dir, ["cover", "test/lazy_tests.exs"])
    assert status == 0, output
    %{source: source, files: files} = etf_modules(dir)[Lazy]
    assert Path.basename(source) == "lazy.ex"
    assert files == %{source => %{1 => 1}}
  end
end

defmodule Mix.Tasks.CoverTest.Threshold do
  use Cover.MixCase, async: true

  # Cover.ReportTest checks a total equal to the threshold and
  # `summary: false`.
  test "exits with status 3 when the total is below the threshold" do
    # Mix's default threshold is 90%.
    dir = copy_project()
    set_test_coverage(dir, "[tool: Cover]")
    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 3, output
    assert output =~ sample_row("70.00", "75.00")
    [_, total] = Regex.run(~r/\|\s+(\d+\.\d+)%\s+\|\s+\S+\s+\|\s+Total\s+\|/, output)

    assert output =~ """
           Coverage test failed, threshold not met:

               Coverage:  #{String.pad_leading(total, 6)}%
               Threshold:  90.00%
           """
  end
end

defmodule Mix.Tasks.CoverTest.ThresholdAndFailingTests do
  use Cover.MixCase, async: true

  test "exits with status 3 when tests fail and the total is below the threshold" do
    # As with Mix's own tool, the coverage failure decides the status.
    dir = copy_project()
    set_test_coverage(dir, "[tool: Cover]")
    {output, status} = mix(dir, ["cover"])
    assert status == 3, output
    assert output =~ "1) test fails (SampleTest)"
    assert output =~ "Coverage test failed, threshold not met:"
  end
end

defmodule Mix.Tasks.CoverTest.Partitions do
  use Cover.MixCase, async: true

  # Cover.ReportTest checks merging exports of different sources and from
  # checkouts at different paths, and Mix.Tasks.CoverTest.UmbrellaPartitions
  # a merged report that meets the threshold.
  test "exports each partition and merges the exports with mix cover.report" do
    dir = copy_project()
    add_negative_test(dir)
    set_test_coverage(dir, "[tool: Cover, summary: [threshold: 100]]")

    for partition <- ["1", "2"] do
      {output, status} =
        mix(dir, ["cover", "--partitions", "2", "--exclude", "fail"], partition: partition)

      assert status == 0, output
      assert output =~ ~s(Run "mix cover.report" once all exports complete)
      refute output =~ "| Percentage |"
    end

    assert dir |> Path.join("cover/*") |> Path.wildcard() |> Enum.map(&Path.basename/1) ==
             ["1.cover", "2.cover"]

    # The threshold applies to the merged report.
    {output, status} = mix(dir, ["cover.report"])
    assert status == 3, output
    assert output =~ "Coverage test failed, threshold not met:"
    assert output =~ "Importing cover results: cover/1.cover\n"
    assert output =~ "Importing cover results: cover/2.cover\n"
    assert output =~ sample_row("80.00", "100.00")

    # Counts are summed: partition 1 calls classify/1 once, partition 2 twice.
    report = File.read!(Path.join(dir, "cover/Elixir.Sample.txt"))

    assert source_lines(report, 3..11) == [
             "     3..|      if x > 0 do",
             "        |        :positive",
             "        |      else",
             "     2..|        negative(x)",
             "        |      end",
             "        |    end",
             "        |  ",
             "     1..|    defp negative(0), do: :zero",
             "     1..|    defp negative(_), do: :negative"
           ]

    # Arms are summed too: partition 1 takes the `if`'s false arm and
    # negative(_), partition 2 both `if` arms and negative(0).
    assert sample_arm_counts(dir) == [[1, 2], [1, 1]]

    # uncovered.txt has the merged counts.
    uncovered = File.read!(Path.join(dir, "cover/uncovered.txt"))
    assert output =~ ~s(Generated coverage gaps in "cover/uncovered.txt"\n)

    assert uncovered |> String.split("\n") |> Enum.filter(&(&1 =~ ~r/^lib\/sample.ex/)) == [
             "lib/sample.ex: 2 uncovered lines, 0 partial branches, " <>
               "lines 80.00% (8/10), branches 100.00% (4/4)",
             "lib/sample.ex:14: uncovered:     :never",
             "lib/sample.ex:22: uncovered: defimpl Sample.Size, for: List do"
           ]

    # mix cover.report passes counts: false from mix.exs to the merge.
    set_test_coverage(dir, "[tool: Cover, summary: [threshold: 0], counts: false]")
    {output, status} = mix(dir, ["cover.report"])
    assert status == 0, output
    report = File.read!(Path.join(dir, "cover/Elixir.Sample.txt"))
    assert source_lines(report, 3..3) == ["     1..|      if x > 0 do"]
    assert sample_arm_counts(dir) == [[1, 1], [1, 1]]
  end
end

defmodule Mix.Tasks.CoverTest.BranchThreshold do
  use Cover.MixCase, async: true

  # The exports are written by hand, in the shape Cover.Collect returns.
  test "mix cover.report sums the arms and exits with status 3 below the branch threshold" do
    dir = copy_project()
    set_test_coverage(dir, "[tool: Cover, summary: [threshold: 0, branch_threshold: 60]]")
    source = "lib/sample.ex"
    digest = :erlang.md5(File.read!(Path.join(dir, source)))

    for {name, truthy} <- [{"a", 1}, {"b", 0}] do
      arms = [
        %{label: "truthy", line: 4, column: nil, count: truthy},
        %{label: "falsy", line: 6, column: nil, count: 0}
      ]

      point = %{line: 3, column: nil, construct: :if, arms: arms}

      export = %{
        version: 2,
        modules: %{
          Sample => %{
            source: source,
            files: %{source => %{3 => 1}},
            branches: %{source => [point]}
          }
        },
        not_instrumented: [],
        digests: %{source => digest}
      }

      File.mkdir_p!(Path.join(dir, "cover"))
      File.write!(Path.join(dir, "cover/#{name}.cover"), :erlang.term_to_binary(export))
    end

    {output, status} = mix(dir, ["cover.report"])
    assert status == 3, output
    assert output =~ sample_row("100.00", "50.00")

    assert output =~ """
           Coverage test failed, threshold not met:

               Branch coverage:  50.00%
               Threshold:        60.00%
           """

    report = File.read!(Path.join(dir, "cover/Elixir.Sample.txt"))
    assert report =~ ~r/\nBranches in .*lib\/sample\.ex\n3:- if  truthy=1 falsy=0\n$/
  end
end

defmodule Mix.Tasks.CoverTest.ReportWithoutExports do
  use Cover.MixCase, async: true

  test "mix cover.report fails without exports" do
    {output, status} = mix(copy_project(), ["cover.report"])
    assert status == 1, output
    assert output =~ "Could not find .cover file in cover"
  end
end

defmodule Mix.Tasks.CoverTest.CountsFalse do
  use Cover.MixCase, async: true

  # The child VM runs in line coverage mode. Cover.CollectTest checks how
  # lines are mapped in that mode, and Cover.ReportTest merging exports with
  # counts: false.
  test "reports covered or not covered with counts: false" do
    dir = copy_project()

    File.write!(Path.join(dir, "test/positive_tests.exs"), """
    defmodule PositiveTest do
      use ExUnit.Case
      test "positive", do: assert(Sample.classify(2) == :positive)
      test "positive again", do: assert(Sample.classify(3) == :positive)
    end
    """)

    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output
    assert sample_arm_counts(dir) == [[1, 3], [0, 1]]

    # Every branch probe has its own counter in line mode. The modules are
    # instrumented when the tests start, so switching the option doesn't
    # recompile the project.
    set_test_coverage(dir, "[tool: Cover, summary: [threshold: 0], counts: false]")
    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output
    refute output =~ ~r/Compiling \d+ files \(\.ex\)/
    assert output =~ sample_row("70.00", "75.00")

    # The `if` line runs twice.
    report = File.read!(Path.join(dir, "cover/Elixir.Sample.txt"))

    assert source_lines(report, 3..11) == [
             "     1..|      if x > 0 do",
             "        |        :positive",
             "        |      else",
             "     1..|        negative(x)",
             "        |      end",
             "        |    end",
             "        |  ",
             "     1..|    defp negative(0), do: :zero",
             "     0..|    defp negative(_), do: :negative"
           ]

    # Lines in another file are reported in that file.
    report = File.read!(Path.join(dir, "cover/Elixir.Sample.UsesKept.txt"))
    assert [{_own, own_lines}, {_kept, kept_lines}] = sections(report)
    assert Enum.at(own_lines, 3) == "     0..|    def handle(_other), do: :unknown"
    assert Enum.at(own_lines, 5) == "     1..|    def own, do: kept(1)"
    assert Enum.at(kept_lines, 4) == "     1..|          x + 1"
    assert Enum.at(kept_lines, 7) == "     0..|        def kept_unused do"

    # Arms are 1 or 0, after the `if`'s true arm ran three times.
    %{source: source, branches: branches} = etf_modules(dir)[Sample]
    assert branches == %{source => sample_points(1)}
  end
end

defmodule Mix.Tasks.CoverTest.CompileTime do
  use Cover.MixCase, async: true

  # Cover.CollectTest checks that the counters keep their counts, and
  # Cover.InstrumentTest which macros get probes.
  test "counts macros and calls made while compiling with --compile-time" do
    dir = copy_project()
    add_local_expansion(dir)
    {output, status} = mix(dir, ["cover", "--compile-time", "--exclude", "fail"])
    assert status == 0, output
    assert_compile_time_counts(dir)

    # Each run compiles the project's files again, so the counts don't
    # depend on which files changed.
    {output, status} = mix(dir, ["cover", "--compile-time", "--exclude", "fail"])
    assert status == 0, output
    assert output =~ ~r/Compiling \d+ files \(\.ex\)/
    assert_compile_time_counts(dir)

    # Without the flag, the project is compiled again without probes in
    # macros.
    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output
    assert output =~ ~r/Compiling \d+ files \(\.ex\)/

    assert source_lines(report(dir, Sample.Macros), 2..3) == [
             "        |    defmacro double(x) do",
             "        |      quote do: unquote(x) * 2"
           ]

    assert source_lines(report(dir, Sample.Helper), 3..3) == ["     0..|      x * 2"]
    assert source_lines(report(dir, :sample_erl), 5..5) == ["     0..|  one() -> 1."]
    assert arm_counts(etf_modules(dir)[Sample.LocalMacros]) == []
  end

  test "counts the calls made while compiling with an empty cache and a compiled project" do
    dir = copy_project()
    add_local_expansion(dir)
    {output, status} = mix(dir, ["cover", "--compile-time", "--exclude", "fail"])
    assert status == 0, output

    # The project compiles to the same beams again, which are on disk
    # before the Elixir files compile.
    File.rm_rf!(Path.join(dir, "_build/test/cover/cache"))
    {output, status} = mix(dir, ["cover", "--compile-time", "--exclude", "fail"])
    assert status == 0, output
    refute output =~ "source file outside the instrumented directories", output
    assert_compile_time_counts(dir)
  end

  test "counts the calls made while compiling when the VM compiled the project first" do
    dir = copy_project()
    add_local_expansion(dir)
    args = ["do", "compile", "+", "cover", "--compile-time", "--exclude", "fail"]
    {output, status} = mix(dir, args, env: [{"MIX_ENV", "test"}])
    assert status == 0, output
    assert_compile_time_counts(dir)
  end

  test "counts the calls made while compiling with a test alias that compiles first" do
    dir = copy_project()
    add_local_expansion(dir)
    mix_exs = Path.join(dir, "mix.exs")
    source = File.read!(mix_exs)
    alias = "app: :sample,\n      aliases: [test: [\"compile\", \"test\"]],"
    replaced = String.replace(source, "app: :sample,", alias)
    assert replaced != source
    File.write!(mix_exs, replaced)

    {output, status} = mix(dir, ["cover", "--compile-time", "--exclude", "fail"])
    assert status == 0, output
    assert_compile_time_counts(dir)
  end

  test "counts the calls made while compiling once in a partitioned run" do
    dir = copy_project()
    add_local_expansion(dir)
    # A second test file, so that partition 2 runs tests and exports.
    add_negative_test(dir)

    for partition <- ["1", "2"] do
      args = ["cover", "--compile-time", "--partitions", "2", "--exclude", "fail"]
      {output, status} = mix(dir, args, partition: partition)
      assert status == 0, output
    end

    {output, status} = mix(dir, ["cover.report"])
    assert status == 0, output
    assert_compile_time_counts(dir)
  end

  defp assert_compile_time_counts(dir) do
    # Sample.UsesMacros expands double/1 twice and triple/1 once. Before
    # Elixir 1.20, a `quote` expands to a tuple without a line, which is
    # counted on the line its written body starts on.
    assert source_lines(report(dir, Sample.Macros), 2..3) == [
             "        |    defmacro double(x) do",
             "     2..|      quote do: unquote(x) * 2"
           ]

    if Cover.TestHelpers.coverage_option?() do
      # Elixir's `:coverage` option counts the expansion of triple/1 in
      # its own module, added to the expansion in Sample.UsesMacros, and the
      # expansion of the private macro.
      assert source_lines(report(dir, Sample.LocalMacros), 8..18) == [
               "        |    defmacro triple(x) do",
               "     2..|      tripled = quote(do: unquote(x) * 3)",
               "     2..|      if is_integer(x), do: x * 3, else: tripled",
               "        |    end",
               "        |  ",
               "        |    defmacrop halve(x) do",
               "     1..|      quote do: div(unquote(x), 2)",
               "        |    end",
               "        |  ",
               "     0..|    def sixfold(x), do: triple(x) * 2",
               "     0..|    def half(x), do: halve(x)"
             ]

      # Both expansions pass a variable.
      assert arm_counts(etf_modules(dir)[Sample.LocalMacros]) == [[0, 2]]

      assert_local_expansion_counts(dir)
    else
      # The expansion of triple/1 in its own module and the private macro run
      # from the module's in-memory definitions, never the instrumented beam.
      assert source_lines(report(dir, Sample.LocalMacros), 8..18) == [
               "        |    defmacro triple(x) do",
               "     1..|      tripled = quote(do: unquote(x) * 3)",
               "     1..|      if is_integer(x), do: x * 3, else: tripled",
               "        |    end",
               "        |  ",
               "        |    defmacrop halve(x) do",
               "        |      quote do: div(unquote(x), 2)",
               "        |    end",
               "        |  ",
               "     0..|    def sixfold(x), do: triple(x) * 2",
               "     0..|    def half(x), do: halve(x)"
             ]

      # Arms are counted while compiling too: Sample.UsesMacros passes a
      # variable.
      assert arm_counts(etf_modules(dir)[Sample.LocalMacros]) == [[0, 1]]
    end

    # Sample.Constants calls Sample.Helper.double/1 and the Erlang
    # :sample_erl.one/0 to compute module attributes.
    assert source_lines(report(dir, Sample.Helper), 3..3) == ["     1..|      x * 2"]
    assert source_lines(report(dir, :sample_erl), 5..5) == ["     1..|  one() -> 1."]
  end

  # A private macro, a public macro used in its own module and in another
  # one, and a private function the public macro calls when it expands.
  defp add_local_expansion(dir) do
    File.write!(Path.join(dir, "lib/local_expansion.ex"), """
    defmodule Sample.LocalExpansion do
      defmacrop negate(x) do
        quote do: -unquote(x)
      end

      defmacro add_one(x) do
        one = one()
        quote do: unquote(x) + unquote(one)
      end

      defp one, do: 1

      def minus_two, do: negate(2)
      def minus_three, do: negate(3)
      def two, do: add_one(1)
    end

    defmodule Sample.UsesLocalExpansion do
      require Sample.LocalExpansion

      def four, do: Sample.LocalExpansion.add_one(3)
      def five, do: Sample.LocalExpansion.add_one(4)
    end

    defmodule Sample.Twice do
      defmacro twice(expr) do
        quote do: {unquote(expr), unquote(expr)}
      end
    end

    defmodule Sample.UsesTwice do
      require Sample.Twice
      def pair(x), do: Sample.Twice.twice(if x, do: 1, else: 0)
    end

    defmodule Sample.CallsTwice do
      @pair Sample.UsesTwice.pair(true)
      def pair, do: @pair
    end

    defmodule Sample.PrivateHelper do
      defmacrop clamp(x) do
        bound(x)
      end

      defp bound(x) do
        if x > 10, do: 10, else: x
      end

      def eleven, do: clamp(11)
    end
    """)
  end

  defp assert_local_expansion_counts(dir) do
    # negate/1 is expanded twice, in its own module. add_one/1 is expanded
    # once in its own module and twice in Sample.UsesLocalExpansion, and
    # one/0 runs in each expansion: from the module's definitions in memory
    # in the first, from the compiled module in the others.
    assert source_lines(report(dir, Sample.LocalExpansion), 2..11) == [
             "        |    defmacrop negate(x) do",
             "     2..|      quote do: -unquote(x)",
             "        |    end",
             "        |  ",
             "        |    defmacro add_one(x) do",
             "     3..|      one = one()",
             "     3..|      quote do: unquote(x) + unquote(one)",
             "        |    end",
             "        |  ",
             "     3..|    defp one, do: 1"
           ]

    # bound/1 runs only while clamp/1 expands. Its compile-time counts are
    # reported: the `if` is true for 11.
    assert source_lines(report(dir, Sample.PrivateHelper), 41..50) == [
             "        |  defmodule Sample.PrivateHelper do",
             "        |    defmacrop clamp(x) do",
             "     1..|      bound(x)",
             "        |    end",
             "        |  ",
             "        |    defp bound(x) do",
             "     1..|      if x > 10, do: 10, else: x",
             "        |    end",
             "        |  ",
             "     0..|    def eleven, do: clamp(11)"
           ]

    assert arm_counts(etf_modules(dir)[Sample.PrivateHelper]) == [[0, 1]]

    # The `if` that twice/1 unquotes twice is two branch points at the same
    # position, each true once while Sample.CallsTwice compiles.
    assert arm_counts(etf_modules(dir)[Sample.UsesTwice]) == [[0, 1], [0, 1]]
  end

  defp report(dir, module), do: File.read!(Path.join(dir, "cover/#{module}.txt"))
end

defmodule Mix.Tasks.CoverTest.Umbrella do
  use Cover.MixCase, async: true

  test "writes one report for all apps of an umbrella" do
    dir = copy_project("umbrella")
    {output, status} = mix(dir, ["cover"])
    assert status == 0, output
    assert output =~ "==> alpha"
    assert output =~ "==> beta"

    # The umbrella has no branch points the user wrote.
    assert output =~ """
           | Percentage | File                    |
           |------------|-------------------------|
           |     25.00% | apps/alpha/lib/alpha.ex |
           |     66.67% | apps/beta/lib/beta.ex   |
           |------------|-------------------------|
           """

    assert dir
           |> Path.join("cover/*.txt")
           |> Path.wildcard()
           |> Enum.map(&Path.basename/1)
           |> Enum.sort() ==
             [
               "Elixir.Alpha.Shape.Integer.txt",
               "Elixir.Alpha.Shape.txt",
               "Elixir.Alpha.txt",
               "Elixir.Beta.txt",
               "uncovered.txt"
             ]

    assert Path.wildcard(Path.join(dir, "apps/*/cover")) == []

    # uncovered.txt is written once, with paths relative to the root.
    uncovered = File.read!(Path.join(dir, "cover/uncovered.txt"))
    assert uncovered =~ ~r/^apps\/alpha\/lib\/alpha.ex: \d+ uncovered lines/m
    assert uncovered =~ ~r/^apps\/beta\/lib\/beta.ex: \d+ uncovered lines/m

    # Each app's modules are counted by that app's tests only: beta's tests
    # call Alpha.unused/0 and dispatch through Alpha.Shape.
    report = File.read!(Path.join(dir, "cover/Elixir.Alpha.txt"))
    assert report =~ ~r"^File generated from (\w:)?/.*/apps/alpha/lib/alpha.ex by COVER"

    assert source_lines(report, 3..7) == [
             "     1..|      x * 2",
             "        |    end",
             "        |  ",
             "        |    def unused do",
             "     0..|      :unused"
           ]

    report = File.read!(Path.join(dir, "cover/Elixir.Alpha.Shape.txt"))

    assert source_lines(report, 11..12) == [
             "     0..|  defprotocol Alpha.Shape do",
             "     0..|    def area(shape)"
           ]

    # Every module of the apps is instrumented.
    assert File.exists?(Path.join(dir, "_build/test/lib/beta/ebin/Elixir.Beta.beam"))
    refute output =~ "aren't instrumented"
  end
end

defmodule Mix.Tasks.CoverTest.UmbrellaPartitions do
  use Cover.MixCase, async: true

  test "exports the results of all apps of an umbrella in each partition" do
    dir = copy_project("umbrella")

    # Each app's test files are partitioned in sorted order: alpha_tests.exs
    # and this file run in partition 1, beta_tests.exs in partition 2.
    File.write!(Path.join(dir, "apps/beta/test/beta_more_tests.exs"), """
    defmodule BetaMoreTest do
      use ExUnit.Case
      test "quadruples", do: assert(Beta.quadruple(2) == 8)
      test "positive", do: assert(Beta.sign(1) == :positive)
    end
    """)

    # A branch point whose arms run in different partitions.
    beta = Path.join(dir, "apps/beta/lib/beta.ex")

    File.write!(
      beta,
      String.replace(
        File.read!(beta),
        "    Alpha.double(Alpha.double(x))\n  end\n",
        "    Alpha.double(Alpha.double(x))\n  end\n\n" <>
          "  def sign(x), do: if(x > 0, do: :positive, else: :negative)\n"
      )
    )

    File.write!(
      Path.join(dir, "apps/beta/test/beta_tests.exs"),
      String.replace(
        File.read!(Path.join(dir, "apps/beta/test/beta_tests.exs")),
        ~r/end\s*$/,
        "  test \"negative\", do: assert(Beta.sign(-1) == :negative)\nend\n"
      )
    )

    for partition <- ["1", "2"] do
      {output, status} = mix(dir, ["cover", "--partitions", "2"], partition: partition)
      assert status == 0, output
      assert output =~ ~s(Run "mix cover.report" once all exports complete)
    end

    assert dir |> Path.join("cover/*") |> Path.wildcard() |> Enum.map(&Path.basename/1) ==
             ["1.cover", "2.cover"]

    assert Path.wildcard(Path.join(dir, "apps/*/cover")) == []

    {output, status} = mix(dir, ["cover.report"])
    assert status == 0, output

    assert output =~ """
           |------------|----------|-------------------------|
           |     25.00% |        - | apps/alpha/lib/alpha.ex |
           |     75.00% |  100.00% | apps/beta/lib/beta.ex   |
           |------------|----------|-------------------------|
           """

    report = File.read!(Path.join(dir, "cover/Elixir.Beta.txt"))
    assert source_lines(report, 3..3) == ["     2..|      Alpha.double(Alpha.double(x))"]

    # Each partition took one arm of Beta.sign/1, and the merge sums them.
    for name <- ["1.cover", "2.cover"] do
      export = dir |> Path.join("cover/#{name}") |> File.read!() |> :erlang.binary_to_term()
      assert arm_counts(export.modules[Beta]) == [[0, 1]]
    end

    assert arm_counts(etf_modules(dir)[Beta]) == [[1, 1]]
  end
end

defmodule Mix.Tasks.CoverTest.UmbrellaThreshold do
  use Cover.MixCase, async: true

  test "checks the umbrella's threshold against the total of all apps" do
    dir = copy_project("umbrella")
    mix_exs = Path.join(dir, "mix.exs")

    File.write!(
      mix_exs,
      String.replace(File.read!(mix_exs), "[threshold: 0]", "[threshold: 50]")
    )

    {output, status} = mix(dir, ["cover"])
    assert status == 3, output

    assert output =~ """
           Coverage test failed, threshold not met:

               Coverage:   42.86%
               Threshold:  50.00%
           """
  end
end

defmodule Mix.Tasks.CoverTest.UmbrellaTool do
  use Cover.MixCase, async: true

  test "requires Cover as the tool of every umbrella child" do
    dir = copy_project("umbrella")
    mix_exs = Path.join(dir, "apps/beta/mix.exs")
    File.write!(mix_exs, String.replace(File.read!(mix_exs), "[tool: Cover]", "[]"))

    {output, status} = mix(dir, ["cover"])
    assert status == 1, output

    assert output =~
             "mix cover requires test_coverage: [tool: Cover] in the project configuration " <>
               "of every umbrella child, missing in: beta"
  end
end
