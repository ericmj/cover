defmodule Cover.Report.Uncovered do
  @moduledoc false

  @legend """
  # Coverage gaps by file, one line per gap:
  #   FILE: totals
  #   FILE:LINE: uncovered: SOURCE   the line never ran
  #   FILE:LINE: partial: SOURCE  # CONSTRUCT: ARM=COUNT ...   the line ran, but an arm with =0 never did
  """

  @doc """
  Writes `<output>/uncovered.txt` for `modules` (the `modules` of
  `Cover.Collect.collect/2`), the lines and branch arms that never ran, one
  per line in the `FILE:LINE:` shape of compiler and grep output.

  The file starts with four `#` lines that describe the format. Then each
  source file with a line with count 0 or a partial point has a block,
  sorted by path, with paths relative to the current directory, the project
  root, as in `lcov.info`. The lines and points are those of
  `Cover.Report.by_file/1`: a line's count is the sum of its counts in
  every module, and lines and points past the end of their file are
  dropped.

  A block starts with the file's totals:

      PATH: U uncovered lines, P partial branches, lines X% (c/t), branches Y% (c/t)

  without the branches part when the file has no points. Then, in line
  order, `PATH:LINE: uncovered: SOURCE` for each line with count 0 and
  `PATH:LINE: partial: SOURCE` for each other line with a partial point.
  A point is partial when an arm has count 0, except when every arm has
  count 0 and its line has count 0 or no probe, as lcov writes `-` for
  such a point: a line with count 0 is listed as uncovered already, and
  the lines of a function that never ran, whose clauses are such a point,
  are listed as uncovered. A line with
  partial points ends in `  # CONSTRUCT: LABEL=COUNT ...` per point,
  separated by `; ` in order of column, a point without one first, with
  the labels of the text report's Branches section.

  The source text is read when the report is written, as the text and HTML
  reports do. A file that can't be read gets its entries without it.
  """
  def write(modules, output) do
    root = File.cwd!()

    blocks =
      for {file, %{lines: lines, points: points}} <- Enum.sort(Cover.Report.by_file(modules)),
          uncovered = for({line, 0} <- lines, do: line),
          partial = Enum.filter(points, fn {_module, point} -> partial?(point, lines) end),
          uncovered != [] or partial != [] do
        block(Path.relative_to(file, root), file, lines, points, uncovered, partial)
      end

    File.write!(Path.join(output, "uncovered.txt"), [@legend | blocks])
  end

  defp partial?(%{line: line, arms: arms}, lines) do
    Enum.any?(arms, &(&1.count == 0)) and
      (Enum.any?(arms, &(&1.count > 0)) or Map.get(lines, line, 0) > 0)
  end

  defp block(path, file, lines, points, uncovered, partial) do
    texts = texts(file)

    notes =
      partial
      |> Enum.map(&elem(&1, 1))
      |> Enum.sort_by(&{&1.line, &1.column || 0})
      |> Enum.group_by(& &1.line, &note/1)

    entries =
      for line <- Enum.sort(Enum.uniq(uncovered ++ Map.keys(notes))) do
        kind = if Map.get(lines, line) == 0, do: "uncovered", else: "partial"
        text = if texts, do: [" ", elem(texts, line - 1)], else: []
        note = if ns = notes[line], do: ["  # ", Enum.intersperse(ns, "; ")], else: []
        [path, ":", int(line), ": ", kind, ":", text, note, "\n"]
      end

    [totals(path, lines, points, length(uncovered), length(partial)) | entries]
  end

  defp totals(path, lines, points, uncovered, partial) do
    {covered, total} = Cover.Report.line_counts(lines)

    branches =
      case Cover.Report.arm_counts(points) do
        {_taken, 0} -> []
        {taken, arms} -> [", branches ", percentage(taken, arms)]
      end

    [
      [path, ": ", int(uncovered), " uncovered lines, ", int(partial), " partial branches"],
      [", lines ", percentage(covered, total), branches, "\n"]
    ]
  end

  defp note(point) do
    arms = Enum.map(point.arms, &[to_string(&1.label), "=", int(&1.count)])
    [to_string(point.construct), ": ", Enum.intersperse(arms, " ")]
  end

  # Each line of the file without its line break (`\n` or `\r\n`), as the
  # HTML report splits it, or nil when the file can't be read.
  defp texts(file) do
    case File.read(file) do
      {:ok, source} -> source |> String.split(~r/\r?\n/) |> List.to_tuple()
      {:error, _} -> nil
    end
  end

  defp percentage(_covered, 0), do: "100.00% (0/0)"

  defp percentage(covered, total) do
    number = :erlang.float_to_binary(covered / total * 100, decimals: 2)
    [number, "% (", int(covered), "/", int(total), ")"]
  end

  defp int(integer), do: Integer.to_string(integer)
end
