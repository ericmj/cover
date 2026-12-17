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
  #
  # Lines where Cover is expected to differ are listed in the fixture's
  # `.known.exs` file with the reason. The list is strict: a listed line that
  # stops differing fails the test, so fixing a limitation shrinks the list.

  for fixture <- Path.wildcard(Path.expand("fixtures/golden/*.ex", __DIR__)) do
    @fixture fixture

    test "golden fixture #{Path.basename(fixture)}" do
      source = File.read!(@fixture)
      expected = annotations(source)
      line_expected = line_annotations(source)

      oracle = oracle_counts(source, @fixture)
      assert oracle == expected, "the oracle disagrees with the annotations"

      # The fixture's module names are compiled twice, by the oracle and
      # with the transform, one after the other: no other test uses them.
      modules = compile_string_instrumented(source, Path.basename(@fixture))
      {drivers, checked} = Enum.split_with(modules, &String.ends_with?(inspect(&1), "Calls"))
      Enum.each(drivers, & &1.run())
      actual = line_counts(checked)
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

      stale = for {line, _} <- known, line not in lines, do: {line, :stale_known_entry}
      assert Enum.reverse(failures) ++ stale == []
    end
  end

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
    {quoted, regions} = AstOracle.instrument(source, fixture, table)
    modules = quoted |> Code.compile_quoted(fixture) |> Enum.map(&elem(&1, 0))
    modules |> Enum.filter(&String.ends_with?(inspect(&1), "Calls")) |> Enum.each(& &1.run())
    hits = AstOracle.hits(table)
    purge(modules)
    driver_start = driver_start(source)

    regions
    |> Enum.uniq()
    |> Enum.filter(fn {line, _} -> line < driver_start end)
    |> Enum.group_by(&elem(&1, 0))
    |> Map.new(fn {line, positions} ->
      {line, positions |> Enum.sort() |> Enum.map(&Map.get(hits, &1, 0))}
    end)
  end
end
