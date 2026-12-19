defmodule Cover.Report do
  @moduledoc false

  @default_threshold 90

  @doc """
  Writes the reports for `results` (see `Cover.Collect.collect/2`):

    * the reports selected by `:format`, one of `:text` (the default),
      `:html` and `:lcov`, or a list of them:
      * `:text`: `<output>/<module>.txt` per module, in the format of Mix's
        `--coverage-format text` (OTP cover's text analysis)
      * `:html`: `<output>/index.html` and `<output>/<module>.html` per
        module (`Cover.Report.HTML`)
      * `:lcov`: `<output>/lcov.info` (`Cover.Report.Lcov`)
    * `<output>/cover.etf`, the raw per-line and per-arm counts as
      `%{version: 2, modules: modules}`, each module with `:branches`
    * `<output>/uncovered.txt`, the lines and branch arms that never ran,
      per source file (`Cover.Report.Uncovered`)
    * the coverage summary table, unless `summary: false`, with a row per
      source file with lines, its path relative to the current directory
      (the project root), and a `Branches` column when a module has branch
      points; when the total is below `summary: [threshold: n]` (default
      90), or the branch total is below `summary: [branch_threshold: n]`
      (unset by default), a message, and exit status 3 when the VM stops
    * a warning listing the modules that aren't instrumented

  The summary counts each line and branch point of a file once, summing the
  counts of every module with a probe on it (`file_percentages/1`), so its
  totals are those of `lcov.info`.

  Each module's text file and HTML page show the module's own source file,
  followed by every other file the module has lines in (`location: :keep`,
  EEx templates). The percentages on a module's HTML page cover the lines
  and branch points of the module's own source file.
  """
  def write(results, opts) do
    formats = formats(Keyword.get(opts, :format, :text))
    %{modules: results, not_instrumented: not_instrumented} = reject_ignored(results, opts)
    output = Keyword.get(opts, :output, "cover")
    File.mkdir_p!(output)

    File.write!(
      Path.join(output, "cover.etf"),
      :erlang.term_to_binary(%{version: 2, modules: results})
    )

    for format <- formats, do: write_format(format, results, output)
    Cover.Report.Uncovered.write(results, output)

    if summary = Keyword.get(opts, :summary, true) do
      summary(results, summary)
    end

    warn_not_instrumented(not_instrumented)

    for format <- formats do
      Mix.shell().info(
        "Generated #{format_name(format)} coverage results in #{inspect(output)} directory"
      )
    end

    Mix.shell().info("Generated coverage gaps in #{inspect(Path.join(output, "uncovered.txt"))}")

    :ok
  end

  @formats [:text, :html, :lcov]

  # `mix test --coverage-format html|text` (Elixir 1.21 and later) replaces
  # the project's `:format` with one of them.
  defp formats(format) do
    formats = format |> List.wrap() |> Enum.uniq()

    if formats == [] or Enum.any?(formats, &(&1 not in @formats)) do
      Mix.raise(
        "Unknown coverage format #{inspect(format)}, expected :text, :html, :lcov or a list of them"
      )
    end

    formats
  end

  defp write_format(:text, results, output) do
    for {module, %{source: source, files: files} = result} <- results do
      text(source, files, result.branches, Path.join(output, "#{module}.txt"))
    end
  end

  defp write_format(:html, results, output), do: Cover.Report.HTML.write(results, output)
  defp write_format(:lcov, results, output), do: Cover.Report.Lcov.write(results, output)

  defp format_name(:text), do: "text"
  defp format_name(:html), do: "HTML"
  defp format_name(:lcov), do: "lcov"

  @doc """
  Writes `results` to `path` for `merge/2`, with the MD5 digest of each
  source file the results have lines in. The options of the report that
  merges them apply, as in `mix test.coverage`.

  Source paths are stored relative to the project root, so exports from
  checkouts at different paths (partitions on different CI machines) merge.
  """
  def export(results, path) do
    root = root()

    digests =
      for {_module, %{files: files}} <- results.modules,
          file <- Map.keys(files),
          into: %{},
          do: {Path.relative_to(file, root), digest(file)}

    modules = map_paths(results.modules, &Path.relative_to(&1, root))
    export = Map.merge(results, %{version: 2, modules: modules, digests: digests})

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, :erlang.term_to_binary(export))
  end

  # `mix cover` sets COVER_ROOT to the project root for the child VM, where an
  # umbrella child's exports are written from the child's directory.
  # `mix cover.report` and the umbrella parent run at the root.
  defp root, do: System.get_env("COVER_ROOT") || File.cwd!()

  defp map_paths(modules, fun) do
    Map.new(modules, fn {module, result} ->
      files = Map.new(result.files, fn {file, lines} -> {fun.(file), lines} end)
      branches = Map.new(result.branches, fn {file, points} -> {fun.(file), points} end)
      {module, %{result | source: fun.(result.source), files: files, branches: branches}}
    end)
  end

  defp absolute(export, root) do
    digests = Map.new(export.digests, fn {file, digest} -> {Path.expand(file, root), digest} end)
    %{export | modules: map_paths(export.modules, &Path.expand(&1, root)), digests: digests}
  end

  defp digest(file) do
    case File.read(file) do
      {:ok, source} -> :erlang.md5(source)
      {:error, _} -> nil
    end
  end

  @doc """
  Reads the exports at `paths` and merges them into one result, summing the
  counts of each line, and of each arm of each branch point, of each module
  and file. Raises when an export has another version than 2, when a source
  file's digest differs between two exports, because their lines don't
  match, and when two exports list different branch points for a module and
  file. With `counts: false` in `opts`, a line's or arm's count is 1 when it
  ran in any export.
  """
  def merge(paths, opts) do
    root = root()

    exports =
      Enum.map(paths, fn path ->
        export = path |> File.read!() |> :erlang.binary_to_term()
        check_version!(export, path)
        {path, absolute(export, root)}
      end)

    check_digests!(exports)
    check_branches!(exports)

    modules =
      Enum.reduce(exports, %{}, fn {_path, export}, acc ->
        Map.merge(acc, export.modules, fn _module, a, b ->
          %{
            a
            | files: merge_files(a.files, b.files),
              branches: merge_branches(a.branches, b.branches)
          }
        end)
      end)

    modules = if Keyword.get(opts, :counts, true), do: modules, else: covered(modules)

    not_instrumented =
      exports |> Enum.flat_map(fn {_path, export} -> export.not_instrumented end) |> Enum.uniq()

    %{modules: modules, not_instrumented: Enum.sort(not_instrumented)}
  end

  defp covered(modules) do
    Map.new(modules, fn {module, result} ->
      files =
        Map.new(result.files, fn {file, lines} ->
          {file, Map.new(lines, fn {line, count} -> {line, min(count, 1)} end)}
        end)

      branches =
        Map.new(result.branches, fn {file, points} ->
          {file, map_arms(points, fn arm -> %{arm | count: min(arm.count, 1)} end)}
        end)

      {module, %{result | files: files, branches: branches}}
    end)
  end

  defp map_arms(points, fun) do
    Enum.map(points, fn point -> %{point | arms: Enum.map(point.arms, fun)} end)
  end

  defp merge_files(a, b) do
    Map.merge(a, b, fn _file, a_lines, b_lines ->
      Map.merge(a_lines, b_lines, fn _line, a_count, b_count -> a_count + b_count end)
    end)
  end

  # Exports compiled separately can list the arms of a point, and the
  # points of a line, in different orders: clauses generated from a map with
  # atom keys follow the order the compiler created the atoms in, which
  # changes between compiles. Points and arms are matched by position and
  # label; check_branches!/1 makes sure every one has a match.
  defp merge_branches(a, b) do
    Map.merge(a, b, fn _file, a_points, b_points ->
      {points, _rest} =
        Enum.map_reduce(a_points, Enum.group_by(b_points, &point_key/1), fn point, rest ->
          {b_point, rest} = take(rest, point_key(point))

          {arms, _rest} =
            Enum.map_reduce(point.arms, Enum.group_by(b_point.arms, &arm_key/1), fn arm, rest ->
              {b_arm, rest} = take(rest, arm_key(arm))
              {%{arm | count: arm.count + b_arm.count}, rest}
            end)

          {%{point | arms: arms}, rest}
        end)

      points
    end)
  end

  defp take(groups, key) do
    [first | rest] = Map.fetch!(groups, key)
    {first, Map.put(groups, key, rest)}
  end

  defp point_key(point),
    do: {point.line, point.column, point.construct, Enum.sort(Enum.map(point.arms, &arm_key/1))}

  defp arm_key(arm), do: {arm.label, arm.line, arm.column}

  defp check_version!(%{version: 2}, _path), do: :ok

  defp check_version!(_export, path) do
    Mix.raise(
      "Can't merge the coverage export #{path}: it was made by another version of Cover. " <>
        "Run \"mix cover\" again to export it with this one"
    )
  end

  defp check_branches!(exports) do
    Enum.reduce(exports, %{}, fn {path, export}, seen ->
      Enum.reduce(export.modules, seen, fn {module, result}, seen ->
        Enum.reduce(result.branches, seen, fn {file, points}, seen ->
          key = {module, file}
          points = points |> Enum.map(&point_key/1) |> Enum.sort()

          case seen do
            %{^key => {^points, _}} ->
              seen

            %{^key => {_, other}} ->
              Mix.raise(
                "Can't merge the coverage exports #{other} and #{path}: they list different " <>
                  "branch points of #{inspect(module)} in #{Path.relative_to_cwd(file)}, " <>
                  "for example because they were made by different versions of Elixir or " <>
                  "Cover, or with and without --compile-time"
              )

            %{} ->
              Map.put(seen, key, {points, path})
          end
        end)
      end)
    end)
  end

  defp check_digests!(exports) do
    Enum.reduce(exports, %{}, fn {path, export}, seen ->
      Enum.reduce(export.digests, seen, fn {file, digest}, seen ->
        case seen do
          %{^file => {^digest, _}} ->
            seen

          %{^file => {_, other}} ->
            Mix.raise(
              "Can't merge the coverage exports #{other} and #{path}: they were made " <>
                "from different versions of #{Path.relative_to_cwd(file)}"
            )

          %{} ->
            Map.put(seen, file, {digest, path})
        end
      end)
    end)
  end

  defp reject_ignored(%{modules: modules, not_instrumented: not_instrumented}, opts) do
    ignore = opts[:ignore_modules] || []

    %{
      modules: Map.reject(modules, fn {module, _} -> ignored?(module, ignore) end),
      not_instrumented:
        Enum.reject(not_instrumented, fn {module, _} -> ignored?(module, ignore) end)
    }
  end

  defp ignored?(module, ignores), do: Enum.any?(ignores, &ignored_any?(module, &1))
  defp ignored_any?(module, %Regex{} = re), do: Regex.match?(re, inspect(module))
  defp ignored_any?(module, other), do: module == other

  defp warn_not_instrumented([]), do: :ok

  defp warn_not_instrumented(not_instrumented) do
    modules =
      for {module, reason} <- not_instrumented do
        ["\n  * ", inspect(module), " (", reason(reason), ")"]
      end

    IO.warn(
      IO.iodata_to_binary([
        "these modules aren't instrumented and are missing from the coverage results:\n",
        modules,
        "\n"
      ]),
      []
    )
  end

  defp reason(:no_debug_info), do: "compiled without debug info"
  defp reason(:erlang), do: "Erlang module"
  defp reason(:excluded), do: "source file outside the instrumented directories"

  ## Text

  # Each section has the layout of OTP cover's analyse_to_file/3 without the
  # html option. The module's own source file comes first, then each other
  # file the module has lines in (`location: :keep`, EEx templates), sorted,
  # each after a blank line. A section per file with branch points follows,
  # in the same order, with one line per point: its position, construct and
  # each arm's label and count.
  defp text(source, files, branches, path) do
    {{y, mo, d}, {h, mi, s}} = :calendar.local_time()
    pad = &String.pad_leading(Integer.to_string(&1), 2, "0")
    timestamp = "#{y}-#{pad.(mo)}-#{pad.(d)} at #{pad.(h)}:#{pad.(mi)}:#{pad.(s)}"
    others = files |> Map.keys() |> List.delete(source) |> Enum.sort()

    sections =
      for file <- [source | others] do
        section(file, Map.fetch!(files, file), timestamp)
      end

    branch_sections =
      for file <- [source | others],
          points = Map.get(branches, file, []),
          points != [],
          do: branch_section(file, points)

    File.write!(path, Enum.intersperse(sections ++ branch_sections, "\n"))
  end

  defp branch_section(file, points) do
    lines =
      for point <- Enum.sort_by(points, &{&1.line, &1.column}) do
        [
          [Integer.to_string(point.line), ":", column(point.column), " "],
          to_string(point.construct),
          " ",
          for(
            arm <- point.arms,
            do: [" ", to_string(arm.label), "=", Integer.to_string(arm.count)]
          ),
          "\n"
        ]
      end

    ["Branches in ", file, "\n", lines]
  end

  defp column(nil), do: "-"
  defp column(column), do: Integer.to_string(column)

  defp section(file, lines, timestamp) do
    header = [
      "File generated from ",
      file,
      " by COVER ",
      timestamp,
      "\n\n",
      String.duplicate("*", 76),
      "\n\n"
    ]

    body =
      case File.read(file) do
        # The next section starts after a blank line, also when the file has
        # no final newline.
        {:ok, source} -> [source_lines(source, lines) | final_newline(source)]
        {:error, _} -> []
      end

    [header | body]
  end

  defp final_newline(source) do
    if String.ends_with?(source, "\n"), do: [], else: ["\n"]
  end

  defp source_lines(source, lines) do
    source
    |> String.split(~r/(?<=\n)/)
    |> Enum.reject(&(&1 == ""))
    |> Enum.with_index(1)
    |> Enum.map(fn {text, line} ->
      case lines do
        %{^line => count} when count < 1_000_000 ->
          [String.pad_leading(Integer.to_string(count), 6), "..|  ", text]

        %{^line => count} when count < 10_000_000 ->
          [Integer.to_string(count), ".|  ", text]

        %{^line => count} ->
          [Integer.to_string(count), "|  ", text]

        %{} ->
          ["        |  ", text]
      end
    end)
  end

  ## Summary

  @doc false
  # The lines and branch points of `modules`, grouped by source file, as
  # `%{file => %{modules: modules, lines: %{line => count}, points: points}}`.
  # `modules` are the modules with the file among their files, sorted. A
  # line's count is the sum of its counts in every module with a probe on
  # it. `points` are `{module, point}` of every module with points in the
  # file, by module and then in table order. A point several modules have
  # (a `defimpl` for several types, a kept macro) is listed once, under the
  # first of them, with each arm's counts summed: points are the same when
  # all but their counts are, and the n-th of such points in one module is
  # the same as the n-th in another, so equal points of one module stay
  # apart.
  #
  # Lines and points past the end of the file are dropped: a `location:
  # :keep` macro files the code it takes from the caller under its own
  # file, with the caller's line numbers. A file that can't be read keeps
  # all of them.
  def by_file(modules) do
    entries =
      for {module, result} <- Enum.sort(modules),
          file <- Enum.uniq(Map.keys(result.files) ++ Map.keys(result.branches)) do
        {file, {module, Map.get(result.files, file, %{}), Map.get(result.branches, file, [])}}
      end

    entries
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {file, entries} ->
      in_file? = in_file?(file)

      lines =
        entries
        |> Enum.reduce(%{}, fn {_module, lines, _points}, acc ->
          Map.merge(acc, lines, fn _line, a, b -> a + b end)
        end)
        |> Map.filter(fn {line, _count} -> in_file?.(line) end)

      points =
        entries
        |> Enum.flat_map(fn {module, _lines, points} -> keyed_points(module, points) end)
        |> Enum.filter(fn {_key, _module, point} -> in_file?.(point.line) end)
        |> merge_points()

      modules = Enum.map(entries, &elem(&1, 0))
      {file, %{modules: modules, lines: lines, points: points}}
    end)
  end

  # Each point as {key, module, point}, the key being the point without
  # counts and its index among the equal points before it in `points`.
  defp keyed_points(module, points) do
    {keyed, _seen} =
      Enum.map_reduce(points, %{}, fn point, seen ->
        shape = %{point | arms: Enum.map(point.arms, &Map.delete(&1, :count))}
        n = Map.get(seen, shape, 0)
        {{{shape, n}, module, point}, Map.put(seen, shape, n + 1)}
      end)

    keyed
  end

  defp merge_points(keyed) do
    {keys, merged} =
      Enum.reduce(keyed, {[], %{}}, fn {key, module, point}, {keys, merged} ->
        case merged do
          %{^key => {first, sum}} ->
            arms =
              Enum.zip_with(sum.arms, point.arms, fn a, b -> %{a | count: a.count + b.count} end)

            {keys, %{merged | key => {first, %{sum | arms: arms}}}}

          %{} ->
            {[key | keys], Map.put(merged, key, {module, point})}
        end
      end)

    keys |> Enum.reverse() |> Enum.map(&Map.fetch!(merged, &1))
  end

  defp in_file?(file) do
    case File.read(file) do
      {:ok, source} ->
        newlines = length(:binary.matches(source, "\n"))

        last =
          if source == "" or String.ends_with?(source, "\n"), do: newlines, else: newlines + 1

        &(&1 <= last)

      {:error, _} ->
        fn _line -> true end
    end
  end

  @doc false
  # The rows of the summary: `{file, modules, percentage, branch_percentage}`
  # per file of by_file/1 with lines, sorted by path, and the line and
  # branch totals over every file, so each `{file, line}` and each point
  # counts once. A file without points has a nil branch percentage, and the
  # branch total is nil when no file has any.
  def file_percentages(modules) do
    files = modules |> by_file() |> Enum.sort()

    rows =
      for {file, %{lines: lines, points: points, modules: modules}} <- files, lines != %{} do
        {covered, total} = line_counts(lines)
        {arms_covered, arms} = arm_counts(points)
        {file, modules, percentage(covered, total), branch_percentage(arms_covered, arms)}
      end

    {covered, total} = sum(files, &line_counts(&1.lines))
    {arms_covered, arms} = sum(files, &arm_counts(&1.points))
    {rows, percentage(covered, total), branch_percentage(arms_covered, arms)}
  end

  @doc """
  The covered and total line counts of a file's `lines` (from `by_file/1`).
  """
  def line_counts(lines) do
    {Enum.count(lines, fn {_line, count} -> count > 0 end), map_size(lines)}
  end

  @doc """
  The taken and total arm counts of a file's `points` (from `by_file/1`).
  """
  def arm_counts(points) do
    counts = for {_module, point} <- points, arm <- point.arms, do: arm.count
    {Enum.count(counts, &(&1 > 0)), length(counts)}
  end

  defp sum(files, fun) do
    Enum.reduce(files, {0, 0}, fn {_file, data}, {all_covered, all_total} ->
      {covered, total} = fun.(data)
      {all_covered + covered, all_total + total}
    end)
  end

  @doc false
  # Each module's percentage over the lines in its own source file, for its
  # HTML page.
  def percentages(results) do
    Map.new(results, fn {module, result} ->
      {covered, total} = line_counts(Map.fetch!(result.files, result.source))
      {module, percentage(covered, total)}
    end)
  end

  defp percentage(_covered, 0), do: 100.0
  defp percentage(covered, total), do: covered / total * 100

  @doc false
  # Each module's branch percentage over the points in its own source file,
  # as percentages/1 does for lines, nil for a module without points there.
  def branch_percentages(results) do
    Map.new(results, fn {module, result} ->
      points = for point <- Map.get(result.branches, result.source, []), do: {module, point}
      {covered, total} = arm_counts(points)
      {module, branch_percentage(covered, total)}
    end)
  end

  defp branch_percentage(_covered, 0), do: nil
  defp branch_percentage(covered, total), do: covered / total * 100

  @doc false
  # Whether any module has branch points. Without any, the reports have no
  # branch columns.
  def branches?(results) do
    Enum.any?(results, fn {_module, result} ->
      Enum.any?(result.branches, fn {_file, points} -> points != [] end)
    end)
  end

  defp summary(results, opts) do
    opts = if is_list(opts), do: opts, else: []
    threshold = Keyword.get(opts, :threshold, @default_threshold)
    branch_threshold = Keyword.get(opts, :branch_threshold)

    {files, total, branch_total} = file_percentages(results)
    branches? = branches?(results)
    root = File.cwd!()

    # Sorted by percentage and then path, as Mix sorts its modules.
    files =
      files
      |> Enum.map(fn {file, _modules, pct, branches} ->
        {pct, branches, Path.relative_to(file, root)}
      end)
      |> Enum.sort_by(fn {pct, _branches, name} -> {pct, name} end)

    width = files |> Enum.map(&String.length(elem(&1, 2))) |> Enum.max(fn -> 0 end) |> max(10)
    separator = String.duplicate("-", width)
    {header, rule} = if branches?, do: {" Branches |", "----------|"}, else: {"", ""}
    display = &display(&1, threshold, branches? && branch_threshold, width)

    Mix.shell().info("| Percentage |#{header} #{String.pad_trailing("File", width)} |")
    Mix.shell().info("|------------|#{rule}-#{separator}-|")
    Enum.each(files, display)
    Mix.shell().info("|------------|#{rule}-#{separator}-|")
    display.({total, branch_total, "Total"})
    Mix.shell().info("")

    failed =
      [
        total < threshold && {"Coverage:  ", total, "Threshold: ", threshold},
        branch_threshold && branch_total && branch_total < branch_threshold &&
          {"Branch coverage: ", branch_total, "Threshold:       ", branch_threshold}
      ]
      |> Enum.filter(& &1)

    # The message and exit status of Mix's own tool (mix/tasks/test.coverage.ex).
    # System.at_exit/1 hooks run last registered first, and `mix test`
    # registers its hook for failed tests after calling this, so status 3
    # wins over test failures, as with Mix's tool.
    if failed != [] do
      Mix.shell().info("Coverage test failed, threshold not met:\n")

      for {label, coverage, threshold_label, threshold} <- failed do
        Mix.shell().info("    #{label}#{format_number(coverage, 6)}%")
        Mix.shell().info("    #{threshold_label}#{format_number(threshold, 6)}%")
        Mix.shell().info("")
      end

      System.at_exit(fn _ -> exit({:shutdown, 3}) end)
    end
  end

  # `branch_threshold` is false without a branch column, nil when the
  # column isn't colored.
  defp display({percentage, branches, name}, threshold, branch_threshold, width) do
    color = if percentage >= threshold, do: :green, else: :red

    Mix.shell().info([
      "| ",
      color,
      format_number(percentage, 9),
      "%",
      :reset,
      " | ",
      branch_cell(branches, branch_threshold),
      String.pad_trailing(name, width),
      " |"
    ])
  end

  defp branch_cell(_branches, false), do: []
  defp branch_cell(nil, _branch_threshold), do: [String.pad_leading("-", 8), " | "]

  defp branch_cell(branches, nil), do: [format_number(branches, 7), "% | "]

  defp branch_cell(branches, branch_threshold) do
    color = if branches >= branch_threshold, do: :green, else: :red
    [color, format_number(branches, 7), "%", :reset, " | "]
  end

  defp format_number(number, length), do: :io_lib.format("~#{length}.2f", [number / 1])
end
