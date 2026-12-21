defmodule Cover.Collect do
  @moduledoc false

  # Code.Coverage exists on Elixir versions with the `:coverage` compiler
  # option, the only ones that call it.
  @compile {:no_warn_undefined, Code.Coverage}

  @doc """
  Reads the counters of every module whose beam is in `compile_path`, taking
  a protocol's beam from `consolidation_path` when it was consolidated, as
  Mix does.

  Returns `%{modules: modules, not_instrumented: not_instrumented}`.
  `modules` is `%{module => %{source: file, files: files, branches: branches}}`
  for every instrumented module, where `source` is the module's own source
  file and `files` is `%{file => %{line => count}}`. Every line with a probe
  is present; a line's count is the sum of its probes' counters. `branches`
  is `%{file => [point]}` with every file of `files`, each point
  `%{line: line, column: column, construct: construct, arms: arms}` and each
  arm `%{label: label, line: line, column: column, count: count}`, in the
  order of the probe table. A module that was reloaded without its probe
  table (a test recompiling it, or loading it from another build path) or
  unloaded lost its counts, and the table Cover.Load kept (or the one in its
  beam) gives its lines and arms, each with count 0. `not_instrumented` is
  `[{module, reason}]` for the modules without a probe table, except those
  whose source file is in one of
  `dependency_dirs` (the mocks `Mox.defmock/2` defines, for example), where
  `reason` is `:no_debug_info` or `:excluded` (its source file isn't
  instrumented).
  """
  def collect(compile_path, consolidation_path, dependency_dirs) do
    {modules, not_instrumented} =
      compile_path
      |> beams(consolidation_path)
      |> Enum.reduce({%{}, []}, fn {module, beam}, {modules, not_instrumented} ->
        case table(module, beam) do
          {:ok, table} ->
            {Map.put(modules, module, results(module, table)), not_instrumented}

          :error ->
            case stored_table(module, beam) do
              {:ok, table} ->
                zeros = List.duplicate(0, table.own_count)

                {Map.put(modules, module, table_results(table, :not_loaded, zeros)),
                 not_instrumented}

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
  `compile_path` to zero, creates (or sets to zero) the own counters of
  every instrumented module there, and then loads the
  instrumented modules that aren't loaded. With `reset?` false, the
  counters keep their counts and only missing own counters are created.

  Loading them before the tests, as `:cover` does, keeps their instrumented
  code when a test later puts a directory with other beams of the same
  modules ahead on the code path (ex_doc's tests prepend
  `_build/test/lib/ex_doc/ebin`). A module that fails to load, because its
  `@on_load` function fails for example, is loaded again when it's first
  called, as it would be without this.
  """
  def start(compile_path, consolidation_path, reset?) do
    modules =
      for {module, beam} <- beams(compile_path, consolidation_path),
          {:ok, table} <- [table(module, beam)] do
        # A module without native probes (only macros, for example) is loaded
        # without coverage, and code:reset_coverage/1 rejects it.
        if reset? and :erlang.module_loaded(module) and
             :code.get_coverage_mode(module) != :none do
          :code.reset_coverage(module)
        end

        reset_own(module, table, reset?)
        module
      end

    # After the own counters exist, so `@on_load` functions are counted.
    _ = :code.ensure_modules_loaded(modules)
    :ok
  end

  @doc """
  Creates (or sets to zero) the own counters of a loaded, instrumented
  module, as start/2 does for the modules in the compile path.
  """
  def reset_own(module) do
    {:ok, table} = table(module, nil)
    reset_own(module, table, true)
  end

  @doc """
  Creates the own counters of `module` from the `own_count` and `hash` of its
  probe table, or sets existing ones to zero when `reset?`.
  """
  # A new key doesn't make the VM scan every process, as replacing one does,
  # so an existing key's counters are set to zero instead.
  def reset_own(_module, %{own_count: 0}, _reset?), do: :ok

  def reset_own(module, %{own_count: count, hash: hash}, reset?) do
    key = {Cover, module, hash}

    case :persistent_term.get(key, nil) do
      nil -> :persistent_term.put(key, :counters.new(count, [:write_concurrency]))
      ref when reset? -> for i <- 1..count, do: :counters.put(ref, i, 0)
      _ref -> :ok
    end

    :ok
  end

  @doc """
  Reads the counters of a loaded, instrumented module, in the same shape as
  the values of `collect/1`.
  """
  def module(module) do
    {:ok, table} = table(module, nil)
    results(module, table)
  end

  @doc """
  Keeps the probe tables of the modules Cover.Load instrumented, whose beams
  on disk have none, for collect/3 to report a module that was reloaded
  without its table.
  """
  def put_tables(tables), do: :persistent_term.put({Cover, :tables}, tables)

  @doc """
  Keeps the counters Elixir kept while the project compiled, mapped onto
  each module's probe table
  (Cover.Transform.locals/2), as `%{module => locals}`, whose counts
  results/2 adds to the module's lines and arms.
  """
  def put_locals(locals), do: :persistent_term.put({Cover, :locals}, locals)

  defp stored_table(module, beam) do
    case :persistent_term.get({Cover, :tables}, %{}) do
      %{^module => table} -> {:ok, table}
      %{} -> beam_table(beam)
    end
  end

  @doc """
  The beams in `compile_path` as `%{module => path}`, a protocol's from
  `consolidation_path` when it was consolidated.
  """
  def beams(compile_path, consolidation_path) do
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

  # Tables of other versions are rejected: the module was built by another
  # version of Cover.
  defp table(module, beam) do
    table =
      if :erlang.module_loaded(module),
        do: attributes_table(module.module_info(:attributes)),
        else: beam_table(beam)

    with {:ok, table} <- table do
      locals = Map.get(:persistent_term.get({Cover, :locals}, %{}), module, [])
      {:ok, Map.put(table, :locals, locals)}
    end
  end

  defp beam_table(beam) do
    case :beam_lib.chunks(String.to_charlist(beam), [:attributes]) do
      {:ok, {_, [attributes: attributes]}} -> attributes_table(attributes)
      {:error, _, _} -> :error
    end
  end

  defp attributes_table(attributes) do
    version = Cover.Transform.version()

    case Keyword.fetch(attributes, Cover.Transform.attribute()) do
      {:ok, [{^version, _files, _probes, _points, _own_count, _hash} = table]} ->
        {:ok, table_map(table)}

      _ ->
        :error
    end
  end

  @doc """
  A probe table attribute's value as a map.
  """
  def table_map({_version, files, probes, points, own_count, hash}),
    do: %{files: files, probes: probes, points: points, own_count: own_count, hash: hash}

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
      {:ok, {_, [debug_info: {:debug_info_v1, :erl_abstract_code, {:none, _}}]}} -> :no_debug_info
      _ -> :excluded
    end
  end

  defp results(module, table) do
    coverage = coverage(:erlang.module_loaded(module) and :code.get_coverage_mode(module), module)
    table_results(table, coverage, own_counts(module, table), local_counts(table))
  end

  defp coverage(:line_counters, module),
    do: {:line_counters, :code.get_coverage(:cover_id_line, module)}

  defp coverage(:line, module), do: {:line, :code.get_coverage(:line, module)}
  defp coverage(_not_loaded, _module), do: :not_loaded

  # The counts of the module's local counters by key. Cover.Load took the
  # keys from Code.Coverage in this VM, so they all have counters.
  defp local_counts(%{locals: locals}) do
    for {key, _lines, _arms} <- locals, into: %{}, do: {key, Code.Coverage.counts(key)}
  end

  # The own counters, or zeros when Cover.start/2 didn't create them.
  defp own_counts(module, %{own_count: count, hash: hash}) do
    case :persistent_term.get({Cover, module, hash}, nil) do
      nil -> List.duplicate(0, count)
      ref -> for i <- 1..count//1, do: :counters.get(ref, i)
    end
  end

  @doc false
  # The results of a probe table, from what code:get_coverage/2 returned for
  # the module in its coverage mode (or `:not_loaded`) and the values of its
  # own counters in index order, and the counts of its local counters by key
  # (Code.Coverage.counts/1), added to the lines and arms `locals` maps them
  # to.
  def table_results(table, coverage, own, local \\ %{})

  def table_results(%{files: files, probes: probes, points: points} = table, coverage, own, local) do
    {native_count, add} = counter(coverage)
    own = List.to_tuple(own)

    probe_count = fn id ->
      case elem(probes, id - 1) do
        {:line, _file_index, line} -> native_count.(id, line)
        {:branch, :native} -> native_count.(id, nil)
        {:branch, k} -> elem(own, k - 1)
      end
    end

    empty = files |> Tuple.to_list() |> Map.new(&{&1, %{}})

    # `counts: false` reports covered or not, also for arms and local counts.
    cap = if match?({:line, _}, coverage), do: &min(&1, 1), else: & &1
    {local_lines, local_arms} = local_targets(Map.get(table, :locals, []), local)

    lines =
      probes
      |> Tuple.to_list()
      |> Enum.with_index(1)
      |> Enum.reduce(empty, fn
        {{:line, file_index, line}, id}, acc ->
          update_in(acc, [elem(files, file_index - 1), line], &add.(&1 || 0, probe_count.(id)))

        {{:branch, _}, _id}, acc ->
          acc
      end)

    lines =
      Enum.reduce(local_lines, lines, fn {{file_index, line}, count}, acc ->
        update_in(acc, [elem(files, file_index - 1), line], &add.(&1, cap.(count)))
      end)

    empty = files |> Tuple.to_list() |> Map.new(&{&1, []})

    branches =
      points
      |> Enum.with_index(1)
      |> Enum.reverse()
      |> Enum.reduce(empty, fn {{file_index, line, column, construct, arms, _definition},
                                point_index},
                               acc ->
        arms =
          for {{label, arm_line, arm_column, source}, arm_index} <- Enum.with_index(arms, 1) do
            count =
              case source do
                {:probe, id} -> probe_count.(id)
                {:derived, reach, ids} -> derived(probe_count, reach, ids)
              end

            count = count + Map.get(local_arms, {point_index, arm_index}, 0)
            %{label: label, line: arm_line, column: arm_column, count: cap.(count)}
          end

        point = %{line: line, column: column, construct: construct, arms: arms}
        Map.update!(acc, elem(files, file_index - 1), &[point | &1])
      end)

    %{source: elem(files, 0), files: lines, branches: branches}
  end

  # The counts of the local counters summed by `{file_index, line}` and by
  # `{point_index, arm_index}`.
  defp local_targets(locals, local) do
    Enum.reduce(locals, {%{}, %{}}, fn {key, lines, arms}, {line_acc, arm_acc} ->
      case local do
        %{^key => counts} ->
          count = fn index -> elem(counts, index - 1) end

          line_acc =
            Enum.reduce(lines, line_acc, fn {index, file_index, line}, acc ->
              Map.update(acc, {file_index, line}, count.(index), &(&1 + count.(index)))
            end)

          arm_acc =
            Enum.reduce(arms, arm_acc, fn {point_index, arm_index, source}, acc ->
              arm_count =
                case source do
                  {:probe, index} -> count.(index)
                  {:derived, reach, indexes} -> derived(count, reach, indexes)
                end

              Map.update(acc, {point_index, arm_index}, arm_count, &(&1 + arm_count))
            end)

          {line_acc, arm_acc}

        %{} ->
          {line_acc, arm_acc}
      end
    end)
  end

  # Counters are read one after the other while processes that outlive the
  # tests may still run the code, so the reach count can be behind.
  defp derived(probe_count, reach, ids) do
    max(probe_count.(reach) - (ids |> Enum.map(probe_count) |> Enum.sum()), 0)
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
  # it has a probe when any probe on that line number ran. Every branch
  # probe has its own counter in this mode.
  defp counter({:line, coverage}) do
    covered = for {line, true} <- coverage, into: MapSet.new(), do: line
    {fn _id, line -> if MapSet.member?(covered, line), do: 1, else: 0 end, &max/2}
  end

  defp counter(:not_loaded), do: {fn _id, _line -> 0 end, &+/2}
end
