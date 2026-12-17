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
  """
  def write(modules, output) do
    root = File.cwd!()

    files =
      Enum.reduce(modules, %{}, fn {_module, %{files: files}}, acc ->
        Map.merge(acc, files, fn _file, a, b -> Map.merge(a, b, fn _line, x, y -> x + y end) end)
      end)

    records =
      for {file, lines} <- Enum.sort(files) do
        lines = Enum.sort(lines)
        hit = Enum.count(lines, fn {_line, count} -> count > 0 end)

        [
          ["SF:", Path.relative_to(file, root), "\n"],
          for({line, count} <- lines, do: ["DA:", int(line), ",", int(count), "\n"]),
          ["LF:", int(length(lines)), "\n"],
          ["LH:", int(hit), "\n"],
          "end_of_record\n"
        ]
      end

    File.write!(Path.join(output, "lcov.info"), records)
  end

  defp int(integer), do: Integer.to_string(integer)
end
