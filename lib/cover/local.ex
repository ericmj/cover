defmodule Cover.Local do
  @moduledoc false

  # Counters for definitions the compiler evaluates while their module is
  # still compiling: a macro expanded in the module that defines it, and the
  # local functions it calls. Elixir calls `instrument_local/6` of the
  # `:instrument` hook with the clauses of such a definition and evaluates
  # the clauses it returns with `:erl_eval`, so the probes are remote calls
  # to hit/2 instead of `executable_line` forms or the module's own
  # '__cover_hit__'/1, which doesn't exist yet.
  #
  # The counters of a definition are keyed by `{module, kind, {name, arity},
  # hash}`, where `hash` is the `:erlang.phash2/1` of the clauses Elixir
  # passed, so the compiler evaluating the same definition again counts on
  # the same counters. Each key also records the file and line of each line
  # probe and the branch points of the clauses. Cover.Transform.instrument/2
  # takes the keys registered for its module and maps them onto the module's
  # probe table (`locals` in Cover.Transform.attribute/0).
  #
  # The table is created by setup/0 in the process that runs `mix test`, so
  # the counters outlive the compiler processes and are there when the
  # report is built.

  @table __MODULE__
  @marker :cover_probe

  @doc """
  Creates the table of local counters, unless it exists. The calling process
  owns it.
  """
  def setup do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :ordered_set, read_concurrency: true])
    end

    :ok
  end

  @doc """
  Returns `clauses` with probes that count on the counters of their key, and
  registers the key for `module`. `include?` is as in
  `Cover.Instrument.definitions/4`. Returns `clauses` unchanged when setup/0
  didn't run or nothing in them is instrumented.
  """
  def instrument(module, file, kind, tuple, clauses, include?) do
    key = {module, kind, tuple, :erlang.phash2(clauses)}

    cond do
      :ets.whereis(@table) == :undefined ->
        clauses

      instrumented = lookup(key) ->
        :ets.insert(@table, {{:pending, module, key}})
        instrumented

      true ->
        instrument_new(key, file, kind, tuple, clauses, include?)
    end
  end

  defp lookup(key) do
    case :ets.lookup(@table, {:counters, key}) do
      [{_, _ref, clauses, _lines, _points}] -> clauses
      [] -> nil
    end
  end

  defp instrument_new({module, _, _, _} = key, file, kind, tuple, clauses, include?) do
    macros = [:defmacro, :defmacrop]

    {[{^tuple, ^kind, _meta, instrumented}], probes, branches} =
      Cover.Instrument.definitions([{tuple, kind, [], clauses}], file, include?, macros)

    line_count = length(probes)
    count = line_count + length(branches.probes)

    if count == 0 do
      clauses
    else
      escaped = Macro.escape(key)

      instrumented =
        for {meta, args, guards, body} <- instrumented do
          {meta, args, guards, Macro.postwalk(body, &replace_marker(&1, escaped, line_count))}
        end

      points =
        for {file, line, column, construct, arms} <- branches.points do
          arms =
            for {label, arm_line, arm_column, source} <- arms,
                do: {label, arm_line, arm_column, offset(source, line_count)}

          {file, line, column, construct, arms}
        end

      ref = :counters.new(count, [:write_concurrency])
      :ets.insert_new(@table, {{:counters, key}, ref, instrumented, probes, points})
      :ets.insert(@table, {{:pending, module, key}})
      lookup(key)
    end
  end

  defp offset({:probe, id}, offset), do: {:probe, offset + id}

  defp offset({:derived, reach, ids}, offset),
    do: {:derived, offset + reach, Enum.map(ids, &(offset + &1))}

  # Line probe `id` counts on index `id`, branch probe `id` on index
  # `line_count + id`. A marker with an expression becomes
  # `(var = expr; hit; var)`, as in Cover.Transform.
  defp replace_marker({{:., _, [@marker, kind]}, meta, [id | rest]}, key, line_count)
       when kind in [:hit, :branch] do
    index = if kind == :hit, do: id, else: line_count + id
    hit = {{:., meta, [__MODULE__, :hit]}, meta, [key, index]}

    case rest do
      [] ->
        hit

      [expr] ->
        var = {:"cover_#{kind}_#{id}", [version: {Cover, kind, id}], Cover}
        {:__block__, [], [{:=, [], [var, expr]}, hit, var]}
    end
  end

  defp replace_marker(ast, _key, _line_count), do: ast

  @doc """
  Counts a hit of probe `index` of the definition `key`.
  """
  def hit(key, index) do
    :counters.add(:ets.lookup_element(@table, {:counters, key}, 2), index, 1)
  end

  @doc """
  Takes the keys registered for `module` since the last call, with their
  line probes as `[{index, file, line}]` and branch points as in
  `Cover.Instrument.definitions/4`, with arm sources as counter indexes.
  """
  def take(module) do
    if :ets.whereis(@table) == :undefined do
      []
    else
      pending = {{:pending, module, :"$1"}}
      keys = :ets.select(@table, [{pending, [], [:"$1"]}])
      :ets.select_delete(@table, [{pending, [], [true]}])

      for key <- keys,
          [{_, _ref, _clauses, lines, points}] <- [:ets.lookup(@table, {:counters, key})],
          do: {key, lines, points}
    end
  end

  @doc """
  The counts of the definition `key` as a tuple, or nil when it has no
  counters in this VM.
  """
  def counts(key) do
    with ref when ref != nil <- ref(key) do
      %{size: size} = :counters.info(ref)
      List.to_tuple(for i <- 1..size, do: :counters.get(ref, i))
    end
  end

  @doc """
  Sets the counters of the definition `key` to zero.
  """
  def reset(key) do
    with ref when ref != nil <- ref(key) do
      %{size: size} = :counters.info(ref)
      for i <- 1..size, do: :counters.put(ref, i, 0)
    end

    :ok
  end

  defp ref(key) do
    with tid when tid != :undefined <- :ets.whereis(@table),
         [{_, ref, _clauses, _lines, _points}] <- :ets.lookup(@table, {:counters, key}) do
      ref
    else
      _ -> nil
    end
  end
end
