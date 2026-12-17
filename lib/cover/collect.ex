defmodule Cover.Collect do
  @moduledoc false

  @doc """
  Reads the counters of every module whose beam is in `compile_path`, taking
  a protocol's beam from `consolidation_path` when it was consolidated, as
  Mix does.

  Returns `%{modules: modules, not_instrumented: not_instrumented}`.
  `modules` is `%{module => %{source: file, files: %{file => %{line => count}}}}`
  for every instrumented module, where `source` is the module's own source
  file. Every line with a probe is present; a line's count is the sum of its
  probes' counters. A module that was reloaded without its probe table (a
  test recompiling it, or loading it from another build path) lost its
  counts, and the table in its beam gives its lines, each with count 0.
  `not_instrumented` is `[{module, reason}]` for the modules without a probe
  table, except those whose source file is in one of `dependency_dirs` (the
  mocks `Mox.defmock/2` defines, for example), where `reason` is
  `:no_debug_info`, `:erlang` or `:excluded` (the transform didn't include
  its source file).
  """
  def collect(compile_path, consolidation_path, dependency_dirs) do
    {modules, not_instrumented} =
      compile_path
      |> beams(consolidation_path)
      |> Enum.reduce({%{}, []}, fn {module, beam}, {modules, not_instrumented} ->
        case table(module, beam) do
          {:ok, table} ->
            {Map.put(modules, module, lines(module, table)), not_instrumented}

          :error ->
            case :erlang.module_loaded(module) and beam_table(beam) do
              {:ok, table} ->
                {Map.put(modules, module, table_lines(table, :not_loaded)), not_instrumented}

              _ ->
                if dependency?(beam, dependency_dirs),
                  do: {modules, not_instrumented},
                  else: {modules, [{module, reason(beam)} | not_instrumented]}
            end
        end
      end)

    %{modules: modules, not_instrumented: Enum.sort(not_instrumented)}
  end

  @doc """
  Sets the counters of every loaded, instrumented module whose beam is in
  `compile_path` to zero.
  """
  def reset(compile_path, consolidation_path) do
    # A module without probes (only macros, for example) is loaded without
    # coverage, and code:reset_coverage/1 rejects it.
    for {module, beam} <- beams(compile_path, consolidation_path),
        :erlang.module_loaded(module),
        {:ok, {_files, probes}} <- [table(module, beam)],
        tuple_size(probes) > 0 do
      :code.reset_coverage(module)
    end

    :ok
  end

  @doc """
  Reads the counters of a loaded, instrumented module, in the same shape as
  the values of `collect/1`.
  """
  def module(module) do
    {:ok, table} = table(module, nil)
    lines(module, table)
  end

  defp beams(compile_path, consolidation_path) do
    consolidated = ls(consolidation_path)

    for file <- ls(compile_path), Path.extname(file) == ".beam", into: %{} do
      path = if file in consolidated, do: consolidation_path, else: compile_path
      {file |> Path.rootname() |> String.to_atom(), Path.join(path, file)}
    end
  end

  defp ls(path) do
    case File.ls(path) do
      {:ok, files} -> files
      {:error, _} -> []
    end
  end

  defp table(module, beam) do
    if :erlang.module_loaded(module),
      do: attributes_table(module.module_info(:attributes)),
      else: beam_table(beam)
  end

  defp beam_table(beam) do
    case :beam_lib.chunks(String.to_charlist(beam), [:attributes]) do
      {:ok, {_, [attributes: attributes]}} -> attributes_table(attributes)
      {:error, _, _} -> :error
    end
  end

  defp attributes_table(attributes) do
    case Keyword.fetch(attributes, Cover.Transform.attribute()) do
      {:ok, [{1, files, probes}]} -> {:ok, {files, probes}}
      _ -> :error
    end
  end

  defp dependency?(beam, dirs) do
    with {:ok, {_, [compile_info: info]}} <-
           :beam_lib.chunks(String.to_charlist(beam), [:compile_info]),
         source when is_list(source) <- info[:source] do
      source = List.to_string(source)
      Enum.any?(dirs, &String.starts_with?(source, &1 <> "/"))
    else
      _ -> false
    end
  end

  defp reason(beam) do
    case :beam_lib.chunks(String.to_charlist(beam), [:debug_info]) do
      {:ok, {_, [debug_info: {:debug_info_v1, :elixir_erl, :none}]}} -> :no_debug_info
      {:ok, {_, [debug_info: {:debug_info_v1, :elixir_erl, _}]}} -> :excluded
      _ -> :erlang
    end
  end

  defp lines(module, {_files, probes} = table) do
    loaded? = :erlang.module_loaded(module) and tuple_size(probes) > 0
    table_lines(table, coverage(loaded? and :code.get_coverage_mode(module), module))
  end

  defp coverage(:line_counters, module),
    do: {:line_counters, :code.get_coverage(:cover_id_line, module)}

  defp coverage(:line, module), do: {:line, :code.get_coverage(:line, module)}
  defp coverage(_not_loaded, _module), do: :not_loaded

  @doc false
  # The counts of a probe table's lines, from what code:get_coverage/2
  # returned for the module in its coverage mode, or `:not_loaded`.
  def table_lines({files, probes}, coverage) do
    {count, add} = counter(coverage)
    empty = files |> Tuple.to_list() |> Map.new(&{&1, %{}})

    lines =
      probes
      |> Tuple.to_list()
      |> Enum.with_index(1)
      |> Enum.reduce(empty, fn {{file_index, line}, id}, acc ->
        count = count.(id, line)
        update_in(acc, [elem(files, file_index - 1), line], &add.(&1 || 0, count))
      end)

    %{source: elem(files, 0), files: lines}
  end

  # Returns a function from a probe's id and line to its count, and the
  # function that adds the counts of the probes on one line.
  defp counter({:line_counters, coverage}) do
    # The compiler can copy a probe: into every place it inlines a function
    # (`@compile {:inline, ...}`), and when it duplicates a block for
    # different paths through a clause. Each copy has its own counter with
    # the same id.
    counts =
      Enum.reduce(coverage, %{}, fn {id, count}, acc ->
        Map.update(acc, id, count, &(&1 + count))
      end)

    {fn id, _line -> Map.get(counts, id, 0) end, &+/2}
  end

  # `counts: false`. In line mode, OTP 27 to 29 keep no probe ids:
  # code:get_coverage(cover_id_line, Mod) raises badarg, and
  # code:get_coverage(line, Mod) returns `{line, covered}` for each probe,
  # without its file. A line is covered (1) in every file of the module where
  # it has a probe when any probe on that line number ran.
  defp counter({:line, coverage}) do
    covered = for {line, true} <- coverage, into: MapSet.new(), do: line
    {fn _id, line -> if MapSet.member?(covered, line), do: 1, else: 0 end, &max/2}
  end

  defp counter(:not_loaded), do: {fn _id, _line -> 0 end, &+/2}
end
