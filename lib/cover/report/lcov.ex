defmodule Cover.Report.Lcov do
  @moduledoc false

  @doc """
  Writes `<output>/lcov.info` for `modules` (the `modules` of
  `Cover.Collect.collect/2`).

  There's one `SF` record per source file, with the lines of every module
  that has lines in it (a file with several modules, a `location: :keep`
  macro, an EEx template). A line's count is the sum of its counts in those
  modules. Paths are relative to the current directory, the project root,
  as Codecov and Coveralls expect.

  A file with branch points gets a `BRDA` record per arm, sorted by line,
  then `BRF` and `BRH`, ahead of the `DA` records, in geninfo's order. A
  `BRDA` record is `BRDA:<line>,<block>,<branch>,<taken>`: `block` numbers
  the points on the line from 0, by module and then column, `branch` is the
  arm's index in its point, and `taken` is the arm's count, or `-` when every
  arm of the point is 0 and its line has count 0 or no probe.
  """
  def write(modules, output) do
    root = File.cwd!()

    files =
      Enum.reduce(modules, %{}, fn {_module, %{files: files}}, acc ->
        Map.merge(acc, files, fn _file, a, b -> Map.merge(a, b, fn _line, x, y -> x + y end) end)
      end)

    points =
      for {module, result} <- Enum.sort(modules),
          {file, points} <- Cover.Report.branches(result),
          point <- points do
        {file, {module, point}}
      end
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    records =
      for {file, lines} <- Enum.sort(files) do
        branches = branch_records(Map.get(points, file, []), lines)
        lines = Enum.sort(lines)
        hit = Enum.count(lines, fn {_line, count} -> count > 0 end)

        [
          ["SF:", Path.relative_to(file, root), "\n"],
          branches,
          for({line, count} <- lines, do: ["DA:", int(line), ",", int(count), "\n"]),
          ["LF:", int(length(lines)), "\n"],
          ["LH:", int(hit), "\n"],
          "end_of_record\n"
        ]
      end

    File.write!(Path.join(output, "lcov.info"), records)
  end

  defp branch_records([], _lines), do: []

  defp branch_records(points, lines) do
    # Enum.sort_by/2 is stable, so points of one module with the same line
    # and column stay in table order.
    brda =
      points
      |> Enum.sort_by(fn {module, point} -> {point.line, module, point.column} end)
      |> Enum.chunk_by(fn {_module, point} -> point.line end)
      |> Enum.flat_map(&Enum.with_index/1)
      |> Enum.map(fn {{_module, %{line: line, arms: arms}}, block} ->
        taken? = Enum.any?(arms, &(&1.count > 0)) or Map.get(lines, line, 0) > 0

        for {arm, branch} <- Enum.with_index(arms) do
          taken = if taken?, do: int(arm.count), else: "-"
          ["BRDA:", int(line), ",", int(block), ",", int(branch), ",", taken, "\n"]
        end
      end)

    arms = Enum.flat_map(points, fn {_module, point} -> point.arms end)

    [
      brda,
      ["BRF:", int(length(arms)), "\n"],
      ["BRH:", int(Enum.count(arms, &(&1.count > 0))), "\n"]
    ]
  end

  defp int(integer), do: Integer.to_string(integer)
end
