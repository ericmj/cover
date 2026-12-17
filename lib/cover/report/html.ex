defmodule Cover.Report.HTML do
  @moduledoc false

  @doc """
  Writes a static HTML report for `modules` (the `modules` of
  `Cover.Collect.collect/2`) to `output`:

    * `index.html`, each module's percentage and the total, as in the
      summary, linking to the module's page
    * `<module>.html` per module, with the module's own source file and then
      each other file the module has lines in, sorted, as in the text
      report. Each line shows its count and is marked covered, uncovered or
      not executable.

  File paths are shown relative to the current directory, the project root.
  """
  def write(modules, output) do
    root = File.cwd!()
    {percentages, total} = Cover.Report.percentages(modules)
    percentages = Map.new(percentages, fn {percentage, module} -> {module, percentage} end)

    for {module, result} <- modules do
      page = module_page(module, result, percentages[module], root)
      File.write!(Path.join(output, "#{module}.html"), page)
    end

    File.write!(Path.join(output, "index.html"), index(modules, percentages, total))
  end

  defp module_page(module, %{source: source, files: files}, percentage, root) do
    others = files |> Map.keys() |> List.delete(source) |> Enum.sort()

    sections =
      for file <- [source | others] do
        section(Path.relative_to(file, root), file, Map.fetch!(files, file))
      end

    name = inspect(module)

    page(name, [
      ~s(<p><a href="index.html">All modules</a></p>\n),
      ["<h1>", escape(name), "</h1>\n"],
      ["<p>", percentage(percentage), " of the lines in "],
      [escape(Path.relative_to(source, root)), " covered</p>\n"],
      sections
    ])
  end

  defp index(modules, percentages, total) do
    rows =
      modules
      |> Map.keys()
      |> Enum.sort_by(&inspect/1)
      |> Enum.map(fn module ->
        href = URI.encode("#{module}.html", &URI.char_unreserved?/1)

        [
          [~s(<tr><td><a href="), href, ~s(">), escape(inspect(module)), "</a></td>"],
          [~s(<td class="percentage">), percentage(percentages[module]), "</td></tr>\n"]
        ]
      end)

    page("Coverage", [
      "<h1>Coverage</h1>\n",
      ~s(<table class="index">\n),
      "<thead><tr><th>Module</th><th>Coverage</th></tr></thead>\n",
      ["<tbody>\n", rows, "</tbody>\n"],
      [~s(<tfoot><tr><td>Total</td><td class="percentage">), percentage(total)],
      "</td></tr></tfoot>\n</table>\n"
    ])
  end

  defp section(name, file, lines) do
    rows =
      case File.read(file) do
        {:ok, source} -> source_rows(source, lines)
        {:error, _} -> []
      end

    [
      ["<h2>", escape(name), "</h2>\n"],
      ~s(<div class="scroll"><table class="source">\n),
      rows,
      "</table></div>\n"
    ]
  end

  defp source_rows(source, lines) do
    source
    |> String.split(~r/\r?\n/)
    |> drop_final_empty()
    |> Enum.with_index(1)
    |> Enum.map(fn {text, line} ->
      {class, count} =
        case lines do
          %{^line => 0} -> {~s( class="uncovered"), "0"}
          %{^line => count} -> {~s( class="covered"), Integer.to_string(count)}
          %{} -> {"", ""}
        end

      [
        ["<tr", class, ~s(><td class="line">), Integer.to_string(line), "</td>"],
        [~s(<td class="count">), count, "</td>"],
        [~s(<td class="code">), escape(text), "</td></tr>\n"]
      ]
    end)
  end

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
      :root { color-scheme: light dark; --fg: #1f2328; --bg: #ffffff; --muted: #6e7781; --rule: #d0d7de; --covered: #dafbe1; --uncovered: #ffebe9; }
      @media (prefers-color-scheme: dark) { :root { --fg: #e6edf3; --bg: #0d1117; --muted: #8b949e; --rule: #30363d; --covered: #12361f; --uncovered: #4a1a1c; } }
      body { margin: 2rem 1rem; font-family: system-ui, sans-serif; color: var(--fg); background: var(--bg); }
      a { color: inherit; }
      h2 { margin-top: 2rem; font-size: 1rem; font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }
      table { border-collapse: collapse; }
      div.scroll { overflow-x: auto; }
      table.index th, table.index td { padding: 0.25rem 1rem 0.25rem 0; text-align: left; border-bottom: 1px solid var(--rule); }
      table.index td.percentage, table.index th:last-child { text-align: right; font-variant-numeric: tabular-nums; }
      table.index tfoot td { font-weight: 600; border-bottom: none; }
      table.source { font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: 13px; line-height: 1.4; }
      table.source td { padding: 0 0.5rem; white-space: pre; vertical-align: top; }
      table.source td.line, table.source td.count { text-align: right; color: var(--muted); user-select: none; }
      tr.covered td.count, tr.covered td.code { background: var(--covered); }
      tr.uncovered td.count, tr.uncovered td.code { background: var(--uncovered); }
      </style>
      </head>
      <body>
      """,
      body,
      "</body>\n</html>\n"
    ]
  end
end
