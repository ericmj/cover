defmodule Cover.Report.HTML do
  @moduledoc false

  # makeup_elixir is an optional dependency: the source of `.ex` and `.exs`
  # files is highlighted when the VM that writes the report has it.
  @lexer Makeup.Lexers.ElixirLexer
  @compile {:no_warn_undefined, @lexer}

  @assets ["cover.css", "cover.js"]

  @doc """
  Writes a static HTML report for `modules` (the `modules` of
  `Cover.Collect.collect/2`) to `output`:

    * `index.html`, a row per source file with lines with the percentage
      the summary shows, its covered and executable lines, and links to the
      pages of the file's modules (the modules with lines in it), the
      totals, and the branch percentages and arms when a module has branch
      points. A file links to the page of the first module with the file as
      its source.
    * `<module>.html` per module, with the module's own source file and then
      each other file the module has lines in, sorted, as in the text
      report. Each line has an anchor (`#L12` in the own file, `#f1-L12` in
      the first other file), shows its count and is marked covered,
      uncovered or not executable. When the module has branch points, each
      line with points shows the arms taken out of all arms of its points,
      is marked partial when it ran and an arm wasn't taken, and has a row
      under it, opened from the arms in the gutter, listing each point and
      arm with its position and count.
    * `cover.css` and `cover.js`, which the pages share. The pages read
      without JavaScript. With it, the index sorts and filters its rows,
      and module pages jump between uncovered lines.

  The lines of `.ex` and `.exs` files are highlighted when makeup_elixir is
  loaded. Each file is lexed whole, so strings and heredocs over several
  lines are highlighted on each of them.

  File paths are shown relative to the current directory, the project root.
  """
  def write(modules, output) do
    root = File.cwd!()
    highlight? = Code.ensure_loaded?(@lexer)
    percentages = Cover.Report.percentages(modules)
    branch_percentages = Cover.Report.branch_percentages(modules)

    for asset <- @assets do
      File.cp!(Application.app_dir(:cover, ["priv/html/", asset]), Path.join(output, asset))
    end

    for {module, result} <- modules do
      percentage = {percentages[module], branch_percentages[module]}
      page = module_page(module, result, percentage, root, highlight?)
      File.write!(Path.join(output, "#{module}.html"), page)
    end

    File.write!(Path.join(output, "index.html"), index(modules, root))
  end

  ## Index

  defp index(modules, root) do
    {files, total, branch_total} = Cover.Report.file_percentages(modules)
    branches? = Cover.Report.branches?(modules)
    by_file = Cover.Report.by_file(modules)

    # The page of a file is that of the first module with it as its source.
    pages =
      modules
      |> Enum.sort_by(fn {module, _} -> inspect(module) end, :desc)
      |> Map.new(fn {module, result} -> {result.source, module} end)

    rows =
      for {file, file_modules, percentage, branch} <- files do
        %{lines: lines, points: points} = by_file[file]
        name = Path.relative_to(file, root)

        links =
          file_modules
          |> Enum.sort_by(&inspect/1)
          |> Enum.map(&[~s(<a href="), href(&1), ~s(">), escape(inspect(&1)), "</a>"])
          |> Enum.intersperse(", ")

        [
          [~s(<tr data-file="), escape(name), ~s(" data-lines="), number(percentage), ?"],
          if(branch, do: [~s( data-branches="), number(branch), ?"], else: []),
          [~s(><td class="file">), file_link(name, pages[file])],
          [~s( <span class="mods">), links, "</span></td>"],
          percentage_cell(percentage, line_counts(lines)),
          if(branches?, do: percentage_cell(branch, arm_counts(points)), else: []),
          "</tr>\n"
        ]
      end

    lines =
      Enum.reduce(by_file, {0, 0}, fn {_, file}, acc -> add(acc, line_counts(file.lines)) end)

    arms =
      Enum.reduce(by_file, {0, 0}, fn {_, file}, acc -> add(acc, arm_counts(file.points)) end)

    stats = [
      stat("Lines", total, lines, "lines"),
      if(branch_total, do: stat("Branches", branch_total, arms, "arms"), else: []),
      ~s(<div class="stat"><span class="label">Files</span><span class="value">),
      [delimit(length(files)), "</span>"],
      ~s(<span class="detail">with executable lines</span></div>\n)
    ]

    header = [
      ~s(<thead><tr><th data-sort="file" aria-sort="ascending">File</th>),
      ~s(<th data-sort="lines">Lines</th>),
      if(branches?, do: ~s(<th data-sort="branches">Branches</th>), else: []),
      "</tr></thead>\n"
    ]

    footer = [
      ~s(<tfoot><tr><td class="file">Total</td>),
      percentage_cell(total, lines),
      if(branches?, do: percentage_cell(branch_total, arms), else: []),
      "</tr></tfoot>\n"
    ]

    page("Coverage", "index", [
      ~s(<header class="top"><span class="logo" aria-hidden="true"></span>),
      ~s(<nav class="crumbs" aria-label="Breadcrumb"><span aria-current="page">Coverage</span></nav></header>\n),
      "<main>\n",
      [~s(<section class="summary">\n<h1>Coverage</h1>\n<div class="stats">\n), stats],
      "</div>\n</section>\n",
      ~s(<div class="toolbar"><input type="search" id="filter" placeholder="Filter files and modules" ),
      ~s(aria-label="Filter files and modules" autocomplete="off" hidden>),
      [~s(<span class="count" id="count">), int(length(files)), " files</span></div>\n"],
      ~s(<table class="files">\n),
      header,
      ["<tbody>\n", rows, "</tbody>\n"],
      footer,
      "</table>\n",
      ~s(<p class="empty" id="empty" hidden>No files match the filter.</p>\n),
      "</main>\n"
    ])
  end

  defp file_link(name, nil), do: path(name)
  defp file_link(name, module), do: [~s(<a href="), href(module), ~s(">), path(name), "</a>"]

  defp href(module), do: URI.encode("#{module}.html", &URI.char_unreserved?/1)

  defp percentage_cell(nil, _counts), do: ~s(<td class="pct none"><span class="v">-</span></td>)

  defp percentage_cell(percentage, {covered, total}) do
    [
      [~s(<td class="pct ), level(percentage), ~s(">), meter(percentage)],
      [~s(<span class="v">), percentage(percentage), "</span>"],
      [~s(<span class="n">), delimit(covered), "/", delimit(total), "</span></td>"]
    ]
  end

  defp line_counts(lines),
    do: {Enum.count(lines, fn {_, count} -> count > 0 end), map_size(lines)}

  defp arm_counts(points) do
    counts = for {_module, point} <- points, arm <- point.arms, do: arm.count
    {Enum.count(counts, &(&1 > 0)), length(counts)}
  end

  defp add({a, b}, {c, d}), do: {a + c, b + d}

  ## Module pages

  defp module_page(module, result, {percentage, branch}, root, highlight?) do
    %{source: source, files: files, branches: branches} = result
    others = files |> Map.keys() |> List.delete(source) |> Enum.sort()
    branches? = Cover.Report.branches?(%{module => result})
    name = inspect(module)

    sections =
      for {file, index} <- Enum.with_index([source | others]) do
        points = branches? && Map.get(branches, file, [])
        prefix = if index == 0, do: "", else: "f#{index}-"
        section(Path.relative_to(file, root), file, files[file], points, prefix, highlight?)
      end

    arms = for point <- Map.get(branches, source, []), arm <- point.arms, do: arm.count

    stats = [
      stat("Lines", percentage, line_counts(files[source]), "lines"),
      if(branch,
        do: stat("Branches", branch, {Enum.count(arms, &(&1 > 0)), length(arms)}, "arms"),
        else: []
      )
    ]

    page(name, "module", [
      ~s(<header class="top"><span class="logo" aria-hidden="true"></span>),
      ~s(<nav class="crumbs" aria-label="Breadcrumb"><a href="index.html">Coverage</a>),
      ~s(<span class="sep" aria-hidden="true">/</span>),
      [~s(<span aria-current="page">), escape(name), "</span></nav></header>\n"],
      "<main>\n",
      [~s(<section class="summary">\n<h1>), escape(name), "</h1>\n"],
      [~s(<p class="path">), escape(Path.relative_to(source, root)), "</p>\n"],
      [~s(<div class="stats">\n), stats, "</div>\n"],
      others(others, root),
      "</section>\n",
      toolbar(branches?),
      sections,
      "</main>\n"
    ])
  end

  defp others([], _root), do: []

  defp others(others, root) do
    items =
      for {file, index} <- Enum.with_index(others, 1) do
        [
          ~s(<li><a href="#f),
          int(index),
          ~s(">),
          escape(Path.relative_to(file, root)),
          "</a></li>"
        ]
      end

    files = if length(others) == 1, do: "1 other file", else: "#{length(others)} other files"

    [
      [~s(<details class="others"><summary>Also has lines in ), files, "</summary>\n"],
      ["<ul>", items, "</ul></details>\n"]
    ]
  end

  defp toolbar(branches?) do
    expand =
      if branches?,
        do: ~s(<button type="button" id="expand" hidden>Expand branches</button>),
        else: []

    [
      ~s(<div class="toolbar">),
      ~s(<ul class="legend"><li class="hit"><span class="mark"></span>Covered</li>),
      ~s(<li class="miss"><span class="mark"></span>Not covered</li>),
      ~s(<li class="part"><span class="mark"></span>Partly covered</li></ul>),
      ~s(<span class="spacer"></span>),
      ~s(<div class="nav" id="nav" hidden><span class="pos"></span>),
      ~s{<button type="button" data-nav="prev" title="Previous uncovered line (p)">&uarr; Previous</button>},
      ~s{<button type="button" data-nav="next" title="Next uncovered line (n)">Next &darr;</button>},
      ~s(<span><kbd>p</kbd> <kbd>n</kbd></span></div>),
      expand,
      "</div>\n"
    ]
  end

  defp section(name, file, lines, points, prefix, highlight?) do
    id = if prefix == "", do: [], else: [~s( id="), String.trim_trailing(prefix, "-"), ?"]

    body =
      case File.read(file) do
        {:ok, source} ->
          texts = texts(source, highlight? and Path.extname(file) in [".ex", ".exs"])
          ["<table>\n", source_rows(texts, lines, points, prefix), "</table>"]

        {:error, _} ->
          ~s(<p class="missing">The source file can't be read.</p>)
      end

    {covered, total} = line_counts(lines)

    [
      [~s(<section class="file-section"), id, ">\n<h2><span>", path(name), "</span>"],
      [
        ~s(<span class="lines">),
        delimit(covered),
        " of ",
        delimit(total),
        " lines covered</span></h2>\n"
      ],
      [~s(<div class="src">), body, "</div>\n</section>\n"]
    ]
  end

  # `points` is false when the module has no branch points, and then the
  # table has no branch column.
  defp source_rows(texts, lines, points, prefix) do
    points_by_line = if points, do: Enum.group_by(points, & &1.line), else: %{}

    texts
    |> Enum.with_index(1)
    |> Enum.map(fn {text, line} ->
      line_points = Map.get(points_by_line, line, [])
      arms = Enum.flat_map(line_points, & &1.arms)
      taken = Enum.count(arms, &(&1.count > 0))
      id = [prefix, ?L, int(line)]

      {class, count} =
        case lines do
          %{^line => 0} -> {~s( class="miss"), "<td>0</td>"}
          %{^line => count} when taken < length(arms) -> {~s( class="part"), count(count)}
          %{^line => count} -> {~s( class="hit"), count(count)}
          %{} when taken > 0 and taken < length(arms) -> {~s( class="part"), "<td></td>"}
          %{} -> {"", "<td></td>"}
        end

      branches =
        cond do
          !points -> []
          arms == [] -> ~s(<td class="br"></td>)
          true -> badge([prefix, ?b, int(line)], line, taken, length(arms))
        end

      [
        [~s(<tr id="), id, ?", class, ~s(><td><a href="#), id, ~s(">), int(line), "</a></td>"],
        [count, branches, "<td>", text, "</td></tr>\n"],
        details(line_points, prefix)
      ]
    end)
  end

  # Counts from 10,000 on are shortened, with the count in the title.
  defp count(count) when count < 10_000, do: ["<td>", int(count), "</td>"]
  defp count(count), do: [~s(<td title="), int(count), ~s(">), compact(count), "</td>"]

  defp compact(count) when count < 1_000_000, do: compact(count, 1_000, "k")
  defp compact(count), do: compact(count, 1_000_000, "M")

  defp compact(count, unit, suffix) when count < 100 * unit do
    [:erlang.float_to_binary(Float.floor(count / unit, 1), decimals: 1), suffix]
  end

  defp compact(count, unit, suffix), do: [int(div(count, unit)), suffix]

  # The arms taken out of all arms of a line, a label for the hidden
  # checkbox before it that shows the line's details row.
  defp badge(id, line, taken, total) do
    class =
      cond do
        taken == total -> "hit"
        taken == 0 -> "miss"
        true -> "part"
      end

    [
      [~s(<td class="br"><input type="checkbox" id="), id, ~s(" aria-label="Branches of line )],
      [int(line), ~s("><label for="), id, ~s(" class="), class, ~s(">)],
      [int(taken), "/", int(total), "</label></td>"]
    ]
  end

  defp details([], _prefix), do: []

  defp details(points, prefix) do
    items =
      for point <- Enum.sort_by(points, & &1.column) do
        arms =
          for arm <- point.arms do
            class = if arm.count > 0, do: "", else: ~s( class="miss")

            [
              ["<li", class, "><code>", escape(to_string(arm.label)), "</code>"],
              [position(arm, prefix), "<span>", int(arm.count), "</span></li>\n"]
            ]
          end

        [
          [~s(<div class="pt"><div><code>), escape(to_string(point.construct)), "</code>"],
          [position(point, prefix), "</div>\n<ul>\n", arms, "</ul></div>\n"]
        ]
      end

    [
      ~s(<tr class="bd"><td colspan="3"></td><td><div class="pts">\n),
      [items, "</div></td></tr>\n"]
    ]
  end

  defp position(%{line: line, column: column}, prefix) do
    text = if column, do: [int(line), ":", int(column)], else: int(line)
    [~s(<a href="#), prefix, ?L, int(line), ~s(">), text, "</a>"]
  end

  ## Source text

  # The HTML of each line of `source`, without its line break (`\n` or
  # `\r\n`), and without the empty line after a final line break.
  defp texts(source, false) do
    source
    |> String.split(~r/\r?\n/)
    |> drop_final_empty()
    |> Enum.map(&escape/1)
  end

  defp texts(source, true) do
    {line, lines} =
      source
      |> @lexer.lex()
      |> Enum.reduce({[], []}, fn {type, _meta, value}, acc ->
        class = token_class(type)
        [first | rest] = [value] |> IO.chardata_to_string() |> String.split("\n")

        Enum.reduce(rest, append(acc, class, first), fn part, acc ->
          {line, lines} = trim_cr(acc)
          append({[], [line | lines]}, class, part)
        end)
      end)

    [line | lines]
    |> Enum.reverse()
    |> drop_final_empty()
    |> Enum.map(&render/1)
  end

  # `line` is a list of {class, text} segments in reverse, with the text of
  # adjacent tokens of the same class in one segment.
  defp append(acc, _class, ""), do: acc

  defp append({[{class, text} | line], lines}, class, part),
    do: {[{class, text <> part} | line], lines}

  defp append({line, lines}, class, part), do: {[{class, part} | line], lines}

  defp trim_cr({[{class, text} | line], lines}) do
    case String.replace_suffix(text, "\r", "") do
      "" -> {line, lines}
      text -> {[{class, text} | line], lines}
    end
  end

  defp trim_cr(acc), do: acc

  defp render(segments) do
    segments
    |> Enum.reverse()
    |> Enum.map(fn
      {nil, text} -> escape(text)
      {class, text} -> [~s(<span class="), class, ~s(">), escape(text), "</span>"]
    end)
  end

  # makeup_elixir lexes variables that start with an underscore as
  # `:comment`.
  defp token_class(:comment), do: "u"
  defp token_class(:string_symbol), do: "a"
  defp token_class(:string_interpol), do: "i"
  defp token_class(:string_escape), do: "e"
  defp token_class(:name_constant), do: "a"
  defp token_class(:name_builtin_pseudo), do: "a"
  defp token_class(:name_entity), do: "a"
  defp token_class(:name_class), do: "m"
  defp token_class(:name_function), do: "f"
  defp token_class(:name_attribute), do: "t"
  defp token_class(:operator_word), do: "k"
  defp token_class(:literal_date), do: "n"

  defp token_class(type) do
    case Atom.to_string(type) do
      "keyword" <> _ -> "k"
      "string" <> _ -> "s"
      "number" <> _ -> "n"
      "comment" <> _ -> "c"
      _ -> nil
    end
  end

  defp drop_final_empty(lines) do
    case List.last(lines) do
      empty when empty in ["", []] -> List.delete_at(lines, -1)
      _ -> lines
    end
  end

  ## Shared

  defp stat(label, percentage, {covered, total}, unit) do
    [
      [~s(<div class="stat ), level(percentage), ~s("><span class="label">), label, "</span>"],
      [~s(<span class="value">), percentage(percentage), "</span>", meter(percentage)],
      [
        ~s(<span class="detail">),
        delimit(covered),
        " of ",
        delimit(total),
        " ",
        unit,
        " covered</span>"
      ],
      "</div>\n"
    ]
  end

  defp meter(percentage) do
    [
      ~s(<svg class="meter" viewBox="0 0 100 1" preserveAspectRatio="none" aria-hidden="true">),
      [~s(<rect width="), number(percentage), ~s(" height="1"/></svg>)]
    ]
  end

  # The colour of a percentage.
  defp level(percentage) when percentage >= 90, do: "q4"
  defp level(percentage) when percentage >= 75, do: "q3"
  defp level(percentage) when percentage >= 50, do: "q2"
  defp level(_percentage), do: "q1"

  # A path with its directory dimmed.
  defp path(name) do
    case Path.dirname(name) do
      "." ->
        escape(name)

      dir ->
        [~s(<span class="dir">), escape(dir), "/</span>", escape(Path.basename(name))]
    end
  end

  defp int(integer), do: Integer.to_string(integer)

  # An integer with commas between groups of three digits.
  defp delimit(integer) do
    integer
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/\d{3}(?=\d)/, "\\0,")
    |> String.reverse()
  end

  defp number(percentage), do: :erlang.float_to_binary(percentage / 1, decimals: 2)

  defp percentage(percentage), do: number(percentage) <> "%"

  defp escape(text) do
    String.replace(text, ["&", "<", ">", "\"", "'"], fn
      "&" -> "&amp;"
      "<" -> "&lt;"
      ">" -> "&gt;"
      "\"" -> "&quot;"
      "'" -> "&#39;"
    end)
  end

  defp page(title, class, body) do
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
      <link rel="stylesheet" href="cover.css">
      <script src="cover.js" defer></script>
      </head>
      """,
      [~s(<body class="), class, ~s(">\n)],
      body,
      "</body>\n</html>\n"
    ]
  end
end
