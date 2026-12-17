defmodule Mix.Tasks.Cover.Report do
  use Mix.Task

  @shortdoc "Writes the coverage report from exported results"

  @moduledoc """
  Merges the results that `mix cover` exported and writes the report.

      mix cover.report

  Reads every `*.cover` file in the output directory (`test_coverage:
  [output: dir]`, default `"cover"`), which `mix cover` writes for each
  partition of a partitioned run (see `Mix.Tasks.Cover`), sums the counts of
  each line and of each arm of each branch point, and writes the report with
  the project's `test_coverage` options, as `mix test.coverage` does for
  Mix's own tool. The thresholds apply: when the total is below
  `summary: [threshold: n]`, or the branch total below
  `summary: [branch_threshold: n]`, the task exits with status 3.

  The exports must come from the same source files and the same version of
  Cover: when a file or its branch points differ between two exports, or an
  export was made by another version of Cover, the task stops with an
  error.

  When the output directory has no exports, the task stops with an error.

  In an umbrella, run it at the root, where `mix cover` writes the exports
  of all child apps.
  """

  @impl true
  def run(_args) do
    opts = Mix.Project.config()[:test_coverage] || []
    output = Keyword.get(opts, :output, "cover")

    case Path.wildcard(Path.join(output, "*.cover")) do
      # Unlike `mix test.coverage`, which exits 0 here, so a CI job whose
      # exports didn't arrive doesn't pass the threshold without a report.
      [] ->
        Mix.raise("Could not find .cover file in #{output}")

      paths ->
        for path <- paths, do: Mix.shell().info("Importing cover results: #{path}")
        Mix.shell().info("")
        Cover.Report.write(Cover.Report.merge(paths, opts), opts)
    end
  end
end
