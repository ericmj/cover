# Compares OTP :cover's per-line counts with Cover's for one project.
#
#   cd PROJECT
#   MIX_ENV=test mix test --cover --export-coverage a
#   MIX_ENV=test mix test --cover --export-coverage b
#   COVER_TOOL=cover MIX_ENV=test mix cover
#   elixir COVER_CHECKOUT/bench/compare.exs cover/a.coverdata cover/b.coverdata
#
# :cover's count for a line is cover:analyse(Mod, calls, line), which sums
# every counter on the line. Cover's count is from cover/cover.etf, for lines
# of the module's own source file. Lines whose :cover counts differ between
# the two :cover runs are reported as nondeterministic, not compared. Prints
# totals, then every line that only one tool instruments or where the counts
# differ, with the source text, as tab-separated rows: kind, module, line,
# :cover count, Cover count, source.
[coverdata, other] = System.argv()

Code.prepend_path(Path.join(:code.lib_dir(:tools), "ebin"))

load = fn file ->
  {:ok, pid} = :cover.start()
  # :cover prints a notice on every analysis of imported data.
  {:ok, quiet} = StringIO.open("")
  Process.group_leader(pid, quiet)
  :ok = :cover.import(String.to_charlist(file))

  result =
    Map.new(:cover.imported_modules(), fn module ->
      {:ok, calls} = :cover.analyse(module, :calls, :line)
      {module, for({{_, line}, n} <- calls, line != 0, into: %{}, do: {line, n})}
    end)

  :cover.stop()
  result
end

otp = load.(coverdata)
otp_other = load.(other)
%{version: 1, modules: ours} = "cover/cover.etf" |> File.read!() |> :erlang.binary_to_term()

sources = Map.new(ours, fn {module, %{source: source}} -> {module, source} end)

ours =
  Map.new(ours, fn {module, %{source: source, files: files}} ->
    {module, Map.fetch!(files, source)}
  end)

modules = (Map.keys(otp) ++ Map.keys(ours)) |> Enum.uniq() |> Enum.sort()

text = fn module, line ->
  with source when is_binary(source) <- sources[module],
       {:ok, content} <- File.read(source) do
    content |> String.split("\n") |> Enum.at(line - 1, "") |> String.trim()
  else
    _ -> ""
  end
end

rows =
  for module <- modules,
      o = Map.get(otp, module),
      c = Map.get(ours, module),
      line <- Enum.uniq(Map.keys(o || %{}) ++ Map.keys(c || %{})) |> Enum.sort() do
    a = o && o[line]
    b = c && c[line]

    kind =
      cond do
        o == nil -> :module_only_in_cover_tool
        c == nil -> :module_only_in_otp
        a == nil -> :line_only_in_cover_tool
        b == nil -> :line_only_in_otp
        a == b -> :same
        otp_other[module][line] != a -> :nondeterministic
        (a == 0) != (b == 0) -> :covered_differs
        true -> :count_differs
      end

    {kind, module, line, a, b}
  end

both = Enum.count(rows, &(elem(&1, 0) in [:same, :nondeterministic, :count_differs, :covered_differs]))
in_both = Enum.count(modules, &(Map.has_key?(otp, &1) and Map.has_key?(ours, &1)))

IO.puts("modules: :cover #{map_size(otp)}, Cover #{map_size(ours)}, both #{in_both}")
IO.puts("lines instrumented by both: #{both}")

for {kind, n} <- rows |> Enum.frequencies_by(&elem(&1, 0)) |> Enum.sort() do
  IO.puts("  #{kind}: #{n}")
end

IO.puts("")

for {kind, module, line, a, b} <- rows, kind not in [:same, :nondeterministic] do
  IO.puts(Enum.join([kind, inspect(module), line, inspect(a), inspect(b), text.(module, line)], "\t"))
end
