defmodule Cover.GoldenTest do
  use ExUnit.Case, async: true

  import Cover.TestHelpers

  # Each fixture in test/fixtures/golden is checked twice:
  #
  #   * the AST oracle must agree with every `# cov:` annotation, so the
  #     annotations describe what ran
  #   * Cover's line counts must agree with the annotations: a line's count is
  #     its `# line: N` annotation if it has one, otherwise its first region's
  #     count, and a line without annotations has no probe
  #   * the oracle's branch arms must agree with the `# br:` annotations, in
  #     fixtures that have them: `# br: [3 0] [1 1]` lists the arm counts of
  #     each point that starts on the line, in the order the constructs start
  #     (outer first)
  #   * Cover's branch points must agree with the oracle's on every line:
  #     matched by line and order on the line, the same construct, arm counts
  #     and arm lines, and the same columns where Cover has one
  #
  # Lines where Cover is expected to differ are listed in the fixture's
  # `.known.exs` file with the reason, as `line => reason` for line counts
  # and `{:branch, line} => reason` for branch points. The list is strict: a
  # listed line that stops differing fails the test, so fixing a limitation
  # shrinks the list.

  for fixture <- Path.wildcard(Path.expand("fixtures/golden/*.ex", __DIR__)) do
    @fixture fixture

    test "golden fixture #{Path.basename(fixture)}" do
      source = File.read!(@fixture)
      expected = annotations(source)
      line_expected = line_annotations(source)

      {oracle, oracle_points} = oracle_counts(source, @fixture)
      assert oracle == expected, "the oracle disagrees with the annotations"
      branch_expected = branch_annotations(source)

      if branch_expected != %{} do
        oracle_arms = Map.new(oracle_points, fn {line, points} -> {line, arm_counts(points)} end)
        assert oracle_arms == branch_expected, "the oracle disagrees with the # br: annotations"
      end

      # The fixture's module names are compiled twice, by the oracle and
      # with the transform, one after the other: no other test uses them.
      binaries = compile_string_instrumented_binaries(source, Path.basename(@fixture))
      modules = Enum.map(binaries, &elem(&1, 0))
      {drivers, checked} = Enum.split_with(modules, &String.ends_with?(inspect(&1), "Calls"))
      Enum.each(drivers, & &1.run())
      actual = line_counts(checked)
      cover_points = branch_points(checked)

      tables =
        Map.new(modules, &{&1, hd(&1.module_info(:attributes)[Cover.Transform.attribute()])})

      # Instrumented from their beams after compile, as `mix test --cover`
      # does, the modules have the same probe tables and count the same.
      assert load_after_compile(binaries) == tables
      Enum.each(drivers, & &1.run())
      assert line_counts(checked) == actual
      assert branch_points(checked) == cover_points
      purge(modules)

      known = known(@fixture)

      lines =
        (Map.keys(expected) ++ Map.keys(line_expected) ++ Map.keys(actual))
        |> Enum.uniq()
        |> Enum.sort()

      driver_start = driver_start(source)

      failures =
        for line <- lines, line < driver_start, reduce: [] do
          acc ->
            want =
              Map.get_lazy(line_expected, line, fn ->
                if counts = expected[line], do: Enum.max(counts)
              end)

            got = actual[line]

            case {want == got, Map.has_key?(known, line)} do
              {true, true} -> [{line, :stale_known_entry} | acc]
              {false, false} -> [{line, expected: want, actual: got} | acc]
              _ -> acc
            end
        end

      branch_lines =
        (Map.keys(oracle_points) ++ Map.keys(cover_points))
        |> Enum.uniq()
        |> Enum.filter(&(&1 < driver_start))
        |> Enum.sort()

      branch_failures =
        for line <- branch_lines,
            want = Map.get(oracle_points, line, []),
            got = Map.get(cover_points, line, []),
            reduce: [] do
          acc ->
            case {same_points?(want, got), Map.has_key?(known, {:branch, line})} do
              {true, true} -> [{{:branch, line}, :stale_known_entry} | acc]
              {false, false} -> [{{:branch, line}, oracle: want, cover: got} | acc]
              _ -> acc
            end
        end

      stale =
        for {key, _} <- known,
            not match?({:branch, _}, key),
            key not in lines,
            do: {key, :stale_known_entry}

      stale_branches =
        for {{:branch, line} = key, _} <- known,
            line not in branch_lines,
            do: {key, :stale_known_entry}

      assert Enum.reverse(failures) ++ Enum.reverse(branch_failures) ++ stale ++ stale_branches ==
               []
    end
  end

  # Parses `# br: [3 0] [1 1]` annotations into `%{line => [[3, 0], [1, 1]]}`.
  # Before Elixir 1.20, a line annotated `# br <1.20: none` has no points.
  defp branch_annotations(source) do
    before_1_20? = Version.match?(System.version(), "< 1.20.0")

    source
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {text, line} ->
      case Regex.run(~r/# br: ((?:\[[0-9 ]+\]\s*)+)/, text) do
        [_, brackets] ->
          if before_1_20? and text =~ "# br <1.20: none" do
            []
          else
            points =
              for [_, counts] <- Regex.scan(~r/\[([0-9 ]+)\]/, brackets),
                  do: counts |> String.split() |> Enum.map(&String.to_integer/1)

            [{line, points}]
          end

        nil ->
          []
      end
    end)
    |> Map.new()
  end

  defp arm_counts(points), do: Enum.map(points, & &1.counts)

  # Cover's points in the modules' own files, by line, in table order.
  defp branch_points(modules) do
    modules
    |> Enum.flat_map(fn module ->
      %{source: source, branches: branches} = Cover.Collect.module(module)

      for point <- Map.fetch!(branches, source) do
        %{
          line: point.line,
          column: point.column,
          construct: point.construct,
          counts: Enum.map(point.arms, & &1.count),
          arms: Enum.map(point.arms, &{&1.line, &1.column})
        }
      end
    end)
    |> Enum.group_by(& &1.line)
  end

  # Columns are compared where Cover has one: Kernel's constructs and
  # literal bodies have none in the expanded AST.
  defp same_points?(oracle, cover) do
    length(oracle) == length(cover) and
      Enum.all?(Enum.zip(oracle, cover), fn {o, c} ->
        o.construct == c.construct and o.counts == c.counts and
          same_column?(o.column, c.column) and length(o.arms) == length(c.arms) and
          Enum.all?(Enum.zip(o.arms, c.arms), fn {{ol, oc}, {cl, cc}} ->
            ol == cl and same_column?(oc, cc)
          end)
      end)
  end

  defp same_column?(_oracle, nil), do: true
  defp same_column?(oracle, cover), do: oracle == cover

  defp known(fixture) do
    path = Path.rootname(fixture) <> ".known.exs"
    if File.exists?(path), do: elem(Code.eval_file(path), 0), else: %{}
  end

  defp driver_start(source) do
    index = source |> String.split("\n") |> Enum.find_index(&(&1 =~ ~r/^defmodule \S+Calls do/))
    index + 1
  end

  defp oracle_counts(source, fixture) do
    table = AstOracle.new_table()
    {quoted, regions, points} = AstOracle.instrument(source, fixture, table)
    modules = quoted |> Code.compile_quoted(fixture) |> Enum.map(&elem(&1, 0))
    modules |> Enum.filter(&String.ends_with?(inspect(&1), "Calls")) |> Enum.each(& &1.run())
    hits = AstOracle.hits(table)
    purge(modules)
    driver_start = driver_start(source)

    lines =
      regions
      |> Enum.uniq()
      |> Enum.filter(fn {line, _} -> line < driver_start end)
      |> Enum.group_by(&elem(&1, 0))
      |> Map.new(fn {line, positions} ->
        {line, positions |> Enum.sort() |> Enum.map(&Map.get(hits, &1, 0))}
      end)

    branch_points =
      points
      |> Enum.filter(&(&1.line < driver_start))
      |> Enum.map(&Map.put(&1, :counts, AstOracle.arm_counts(&1, hits)))
      |> Enum.group_by(& &1.line)

    {lines, branch_points}
  end
end
