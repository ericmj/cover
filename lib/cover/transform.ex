defmodule Cover.Transform do
  @moduledoc false

  # Called by the `cover_transform` parse transform with a module's Erlang
  # forms and its expanded Elixir definitions. Probes are placed on the Elixir
  # definitions, which are translated to Erlang again, and the probe markers
  # become `executable_line` forms that the JIT counts.
  #
  # TODO: remove once Elixir has a supported instrumentation hook (design.md 7.1)

  @compile {:no_warn_undefined, :cover_transform}

  @attribute :cover_probes
  @version 1

  @doc """
  The name of the module attribute that holds the probe table.

  Its value is `{version, files, probes}`: `files` is a tuple of source paths
  (the module's own file first) and `probes` a tuple whose element `id` is
  `{file_index, line}` for probe `id`.
  """
  def attribute, do: @attribute

  def transform(forms, %{module: module, file: file, definitions: definitions} = map, specs) do
    # Elixir drops unreachable private functions from the forms, so they get
    # no probes and their lines are not executable.
    unreachable = Map.get(map, :unreachable, [])
    include? = fn tuple, file -> tuple not in unreachable and :cover_transform.included(file) end
    {definitions, probes} = Cover.Instrument.definitions(definitions, file, include?)

    functions = instrumented_functions(module, %{map | definitions: definitions}, specs, probes)

    forms =
      Enum.map(forms, fn
        {:function, _, name, arity, _} = form -> Map.get(functions, {name, arity}, form)
        form -> form
      end)

    insert_attribute(forms, table(file, probes))
  end

  defp instrumented_functions(_module, _map, _specs, []), do: %{}

  defp instrumented_functions(module, map, specs, probes) do
    # The documented debug_info backend runs the same translation as
    # elixir_erl:compile/2, so the function forms match the original ones
    # except for the probes.
    # TODO: remove once Elixir has a supported instrumentation hook (design.md 7.1)
    {:ok, forms} = :elixir_erl.debug_info(:erlang_v1, module, {:elixir_v1, map, specs}, [])

    {functions, found} =
      Enum.flat_map_reduce(forms, MapSet.new(), fn
        {:function, _, name, arity, _} = form, found ->
          case replace(form, found) do
            {^form, found} -> {[], found}
            {form, found} -> {[{{name, arity}, form}], found}
          end

        _form, found ->
          {[], found}
      end)

    missing = for {id, file, line} <- probes, id not in found, do: "#{file}:#{line}"

    if missing != [] do
      raise "Cover: probes of #{inspect(module)} were lost in translation at " <>
              Enum.join(missing, ", ")
    end

    Map.new(functions)
  end

  # :cover_probe.hit(Id) becomes executable_line. :cover_probe.hit(Id, Expr)
  # becomes `begin V = Expr, executable_line, V end`, so the probe fires after
  # Expr is evaluated. Each id appears once, so each variable is bound once.
  defp replace(
         {:call, anno, {:remote, _, {:atom, _, :cover_probe}, {:atom, _, :hit}}, args},
         found
       ) do
    case args do
      [{:integer, _, id}] ->
        {{:executable_line, anno, id}, add_id(found, id)}

      [{:integer, _, id}, expr] ->
        {expr, found} = replace(expr, found)
        var = {:var, anno, :"_@cover@#{id}"}
        block = [{:match, anno, var, expr}, {:executable_line, anno, id}, var]
        {{:block, anno, block}, add_id(found, id)}
    end
  end

  defp replace(tuple, found) when is_tuple(tuple) do
    {list, found} = replace(Tuple.to_list(tuple), found)
    {List.to_tuple(list), found}
  end

  defp replace(list, found) when is_list(list), do: Enum.map_reduce(list, found, &replace/2)
  defp replace(other, found), do: {other, found}

  defp add_id(found, id) do
    if MapSet.member?(found, id), do: raise("Cover: probe #{id} was duplicated")
    MapSet.put(found, id)
  end

  defp table(file, probes) do
    files = Enum.uniq([file | Enum.map(probes, fn {_id, file, _line} -> file end)])
    index = files |> Enum.with_index(1) |> Map.new()
    entries = for {_id, file, line} <- probes, do: {Map.fetch!(index, file), line}
    {@version, List.to_tuple(files), List.to_tuple(entries)}
  end

  defp insert_attribute(forms, table) do
    {before, [{:attribute, anno, :module, _} = module | rest]} =
      Enum.split_while(forms, &(not match?({:attribute, _, :module, _}, &1)))

    before ++ [module, {:attribute, anno, @attribute, table} | rest]
  end
end
