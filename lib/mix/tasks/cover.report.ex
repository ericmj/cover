defmodule Mix.Tasks.Cover.Report do
  use Mix.Task

  @shortdoc "Writes the coverage report from exported results"

  @moduledoc """
  Merges the results that `mix cover` exported and writes the report.

      mix cover.report

  Reads every `*.cover` file in the output directory (`test_coverage:
  [output: dir]`, default `"cover"`), which `mix cover` writes for each
  partition of a partitioned run (see `Mix.Tasks.Cover`), sums the counts of
  each line and writes the report with the project's `test_coverage`
  options, as `mix test.coverage` does for Mix's own tool. The threshold
  applies: when the total is below it, the task exits with status 3.

  The exports must come from the same source files: when a file differs
  between two exports, the task stops with an error.

  In an umbrella, run it at the root, where `mix cover` writes the exports
  of all child apps.
  """

  @impl true
  def run(_args) do
    opts = Mix.Project.config()[:test_coverage] || []
    output = Keyword.get(opts, :output, "cover")

    case Path.wildcard(Path.join(output, "*.cover")) do
      [] ->
        Mix.shell().error("Could not find .cover file in #{output}")

      paths ->
        for path <- paths, do: Mix.shell().info("Importing cover results: #{path}")
        Mix.shell().info("")
        Cover.Report.write(Cover.Report.merge(paths, opts), opts)
    end
  end
end
