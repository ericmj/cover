defmodule Cover.Report.HTML do
  @moduledoc false

  @doc """
  Writes a static HTML report for `modules` (the `modules` of
  `Cover.Collect.collect/2`) to `output`:

    * `index.html`, a row per source file with lines with the percentage
      the summary shows and links to the pages of the file's modules (the
      modules with lines in it), the total, and the branch percentages when
      a module has branch points
    * `<module>.html` per module, with the module's own source file and then
      each other file the module has lines in, sorted, as in the text
      report. Each line shows its count and is marked covered, uncovered or
      not executable. When the module has branch points, each line with
      points shows the arms taken out of all arms of its points, is marked
      partial when it ran and an arm wasn't taken, and has a `<details>`
      row under it listing each point and arm with its position and count.

  File paths are shown relative to the current directory, the project root.
  """
  def write(modules, output) do
    root = File.cwd!()
    percentages = Cover.Report.percentages(modules)
    branch_percentages = Cover.Report.branch_percentages(modules)

    for {module, result} <- modules do
      page = module_page(module, result, percentages[module], branch_percentages[module], root)
      File.write!(Path.join(output, "#{module}.html"), page)
    end

    index = index(Cover.Report.file_percentages(modules), Cover.Report.branches?(modules), root)
    File.write!(Path.join(output, "index.html"), index)
  end

  defp module_page(module, %{source: source, files: files} = result, percentage, branch, root) do
    others = files |> Map.keys() |> List.delete(source) |> Enum.sort()
    branches = result.branches
    branches? = Cover.Report.branches?(%{module => result})

    sections =
      for file <- [source | others] do
        points = branches? && Map.get(branches, file, [])
        section(Path.relative_to(file, root), file, Map.fetch!(files, file), points)
      end

    name = inspect(module)
    source_name = escape(Path.relative_to(source, root))

    branch =
      if branch do
        ["<p>", percentage(branch), " of the branches in ", source_name, " covered</p>\n"]
      else
        []
      end

    page(name, [
      ~s(<p><a href="index.html">All files</a></p>\n),
      ["<h1>", escape(name), "</h1>\n"],
      ["<p>", percentage(percentage), " of the lines in ", source_name, " covered</p>\n"],
      branch,
      sections
    ])
  end

  # `files` is Cover.Report.file_percentages/1. Without branch points,
  # `branches?` is false and the index has no branch column.
  defp index({files, total, branch_total}, branches?, root) do
    rows =
      for {file, modules, percentage, branches} <- files do
        links =
          modules
          |> Enum.sort_by(&inspect/1)
          |> Enum.map(fn module ->
            href = URI.encode("#{module}.html", &URI.char_unreserved?/1)
            [~s(<a href="), href, ~s(">), escape(inspect(module)), "</a>"]
          end)
          |> Enum.intersperse(", ")

        [
          ["<tr><td>", escape(Path.relative_to(file, root)), "</td>"],
          [~s(<td class="modules">), links, "</td>"],
          [~s(<td class="percentage">), percentage(percentage), "</td>"],
          branch_column(branches?, branches),
          "</tr>\n"
        ]
      end

    header = [
      ~s(<thead><tr><th>File</th><th>Modules</th><th class="percentage">Coverage</th>),
      branch_header(branches?),
      "</tr></thead>\n"
    ]

    page("Coverage", [
      "<h1>Coverage</h1>\n",
      ~s(<table class="index">\n),
      header,
      ["<tbody>\n", rows, "</tbody>\n"],
      [~s(<tfoot><tr><td>Total</td><td></td><td class="percentage">), percentage(total), "</td>"],
      [branch_column(branches?, branch_total), "</tr></tfoot>\n</table>\n"]
    ])
  end

  defp branch_header(false), do: []
  defp branch_header(true), do: ~s(<th class="percentage">Branches</th>)

  defp branch_column(false, _percentage), do: []
  defp branch_column(true, nil), do: ~s(<td class="percentage">-</td>)

  defp branch_column(true, percentage) do
    [~s(<td class="percentage">), percentage(percentage), "</td>"]
  end

  defp section(name, file, lines, points) do
    rows =
      case File.read(file) do
        {:ok, source} -> source_rows(source, lines, points)
        {:error, _} -> []
      end

    [
      ["<h2>", escape(name), "</h2>\n"],
      ~s(<div class="scroll"><table class="source">\n),
      rows,
      "</table></div>\n"
    ]
  end

  # `points` is false when the module has no branch points, and then the
  # table has no branch column.
  defp source_rows(source, lines, points) do
    points_by_line = if points, do: Enum.group_by(points, & &1.line), else: %{}

    source
    |> String.split(~r/\r?\n/)
    |> drop_final_empty()
    |> Enum.with_index(1)
    |> Enum.map(fn {text, line} ->
      line_points = Map.get(points_by_line, line, [])
      arms = Enum.flat_map(line_points, & &1.arms)
      taken = Enum.count(arms, &(&1.count > 0))

      {class, count} =
        case lines do
          %{^line => 0} -> {~s( class="uncovered"), "0"}
          %{^line => count} when taken < length(arms) -> {~s( class="partial"), int(count)}
          %{^line => count} -> {~s( class="covered"), int(count)}
          %{} when taken > 0 and taken < length(arms) -> {~s( class="partial"), ""}
          %{} -> {"", ""}
        end

      branches =
        cond do
          !points -> []
          arms == [] -> ~s(<td class="branches"></td>)
          true -> [~s(<td class="branches">), int(taken), "/", int(length(arms)), "</td>"]
        end

      [
        ["<tr", class, ~s(><td class="line">), int(line), "</td>"],
        [~s(<td class="count">), count, "</td>", branches],
        [~s(<td class="code">), escape(text), "</td></tr>\n"],
        details(line_points)
      ]
    end)
  end

  defp details([]), do: []

  defp details(points) do
    items =
      for point <- Enum.sort_by(points, & &1.column) do
        arms =
          for arm <- point.arms do
            label = escape(to_string(arm.label))
            ["<li>", label, " at ", position(arm), ": ", int(arm.count), "</li>\n"]
          end

        [
          ["<li>", escape(to_string(point.construct)), " at ", position(point), "\n"],
          ["<ul>\n", arms, "</ul></li>\n"]
        ]
      end

    [
      ~s(<tr class="details"><td></td><td></td><td></td><td>),
      ["<details><summary>Branches</summary>\n<ul>\n", items, "</ul></details></td></tr>\n"]
    ]
  end

  defp position(%{line: line, column: nil}), do: int(line)
  defp position(%{line: line, column: column}), do: [int(line), ":", int(column)]

  defp int(integer), do: Integer.to_string(integer)

  defp drop_final_empty(lines) do
    case List.last(lines) do
      "" -> List.delete_at(lines, -1)
      _ -> lines
    end
  end

  defp percentage(percentage) do
    :erlang.float_to_binary(percentage / 1, decimals: 2) <> "%"
  end

  defp escape(text) do
    String.replace(text, ["&", "<", ">", "\"", "'"], fn
      "&" -> "&amp;"
      "<" -> "&lt;"
      ">" -> "&gt;"
      "\"" -> "&quot;"
      "'" -> "&#39;"
    end)
  end

  defp page(title, body) do
    [
      """
      <!DOCTYPE html>
      <html lang="en">
      <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>\
      """,
      escape(title),
      """
      </title>
      <style>
      :root { color-scheme: light dark; --fg: #1f2328; --bg: #ffffff; --muted: #6e7781; --rule: #d0d7de; --covered: #dafbe1; --uncovered: #ffebe9; --partial: #fff8c5; }
      @media (prefers-color-scheme: dark) { :root { --fg: #e6edf3; --bg: #0d1117; --muted: #8b949e; --rule: #30363d; --covered: #12361f; --uncovered: #4a1a1c; --partial: #3b2e00; } }
      body { margin: 2rem 1rem; font-family: system-ui, sans-serif; color: var(--fg); background: var(--bg); }
      a { color: inherit; }
      h2 { margin-top: 2rem; font-size: 1rem; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
      table { border-collapse: collapse; }
      div.scroll { overflow-x: auto; }
      table.index th, table.index td { padding: 0.25rem 1rem 0.25rem 0; text-align: left; border-bottom: 1px solid var(--rule); }
      table.index .percentage { text-align: right; font-variant-numeric: tabular-nums; }
      table.index tfoot td { font-weight: 600; border-bottom: none; }
      table.source { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 13px; line-height: 1.4; }
      table.source td { padding: 0 0.5rem; white-space: pre; vertical-align: top; }
      table.source td.line, table.source td.count, table.source td.branches { text-align: right; color: var(--muted); user-select: none; }
      tr.covered td.count, tr.covered td.code { background: var(--covered); }
      tr.uncovered td.count, tr.uncovered td.code { background: var(--uncovered); }
      tr.partial td.count, tr.partial td.branches, tr.partial td.code { background: var(--partial); }
      table.source tr.details td { white-space: normal; font-family: system-ui, sans-serif; }
      tr.details ul { margin: 0.25rem 0; padding-left: 1.5rem; }
      </style>
      </head>
      <body>
      """,
      body,
      "</body>\n</html>\n"
    ]
  end
end
