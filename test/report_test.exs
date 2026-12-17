defmodule Cover.ReportTest do
  use ExUnit.Case, async: true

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
      Own => %{source: own, files: %{own => %{2 => 3, 4 => 0}, kept => %{3 => 1, 5 => 0}}},
      Own.Other => %{source: own, files: %{own => %{8 => 2}}},
      Uses => %{source: uses, files: %{uses => %{}, kept => %{3 => 4}}}
    }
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
      Cover.Report.Lcov.write(%{A => %{source: file, files: %{file => %{10 => 1, 9 => 0}}}}, dir)

      assert File.read!(Path.join(dir, "lcov.info")) == """
             SF:#{dir}/lib/a.ex
             DA:9,0
             DA:10,1
             LF:2
             LH:1
             end_of_record
             """
    end
  end

  # %{file => %{da: %{line => count}, lf: n, lh: n}}
  defp parse_lcov(content) do
    assert String.ends_with?(content, "end_of_record\n")

    content
    |> String.split("end_of_record\n", trim: true)
    |> Map.new(fn record ->
      ["SF:" <> file | fields] = String.split(record, "\n", trim: true)

      record =
        Enum.reduce(fields, %{da: %{}}, fn
          "DA:" <> da, acc ->
            [line, count] = da |> String.split(",") |> Enum.map(&String.to_integer/1)
            refute Map.has_key?(acc.da, line)
            put_in(acc, [:da, line], count)

          "LF:" <> n, acc ->
            Map.put(acc, :lf, String.to_integer(n))

          "LH:" <> n, acc ->
            Map.put(acc, :lh, String.to_integer(n))
        end)

      {file, record}
    end)
  end
end
