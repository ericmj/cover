# Summarizes bench.sh output: per project and mode, the median, minimum and
# maximum wall time, the median's ratio to plain `mix test`, the range of the
# load average, and how many runs had test failures.
#
#   elixir bench/summarize.exs bench/results/wall_times.tsv
[file] = System.argv()

rows =
  file
  |> File.read!()
  |> String.split("\n", trim: true)
  |> Enum.reject(&(String.starts_with?(&1, "#") or String.starts_with?(&1, "project\t")))
  |> Enum.map(fn line ->
    [project, mode, _round, seconds, _exit, load | result] = String.split(line, "\t")
    result = Enum.join(result, "\t")

    %{
      project: project,
      mode: mode,
      seconds: String.to_float(seconds),
      load: String.to_float(load),
      failed: result =~ ~r/Failed|\d+\/\d+ passed/
    }
  end)

median = fn values ->
  sorted = Enum.sort(values)
  n = length(sorted)
  if rem(n, 2) == 1, do: Enum.at(sorted, div(n, 2)), else: (Enum.at(sorted, div(n, 2) - 1) + Enum.at(sorted, div(n, 2))) / 2
end

groups = Enum.group_by(rows, &{&1.project, &1.mode})

IO.puts("| project | mode | runs | median s | min s | max s | median / plain | load | runs with test failures |")
IO.puts("|---|---|---|---|---|---|---|---|---|")

for project <- rows |> Enum.map(& &1.project) |> Enum.uniq(),
    mode <- ["plain", "mix_test_cover", "mix_cover", "child_only"],
    runs = groups[{project, mode}] do
  seconds = Enum.map(runs, & &1.seconds)
  plain = median.(Enum.map(groups[{project, "plain"}], & &1.seconds))
  loads = Enum.map(runs, & &1.load)

  IO.puts(
    "| #{project} | #{mode} | #{length(runs)} | #{:io_lib.format("~.2f", [median.(seconds)])} | " <>
      "#{:io_lib.format("~.2f", [Enum.min(seconds)])} | #{:io_lib.format("~.2f", [Enum.max(seconds)])} | " <>
      "#{:io_lib.format("~.2f", [median.(seconds) / plain])}x | " <>
      "#{Enum.min(loads)} to #{Enum.max(loads)} | #{Enum.count(runs, & &1.failed)} |"
  )
end
