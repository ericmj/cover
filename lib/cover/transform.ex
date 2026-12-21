defmodule Cover.Transform do
  @moduledoc false

  # Probes are placed on a module's expanded Elixir definitions, which are
  # translated to Erlang again, and the probe markers become
  # `executable_line` forms that the JIT counts, or calls to the module's own
  # counters. `mix test --cover` instruments the compiled modules from the
  # debug info in their beams and loads them (elixir_beam/3, erlang_beam/2).
  #
  # `mix cover --compile-time` also counts the code that runs while the
  # project compiles. On Elixir versions with the `:coverage` compiler
  # option, Elixir gives the definitions probes that count on counters of its
  # own (Code.Coverage) while the project compiles, and the modules are then
  # instrumented from their beams, with probes in macros too, and those
  # counts mapped onto their probe tables (locals/2). On older versions the
  # `cover_transform` parse transform runs transform/3 while modules
  # compile, and Erlang modules' beams are instrumented on disk
  # (erlang_beams/1).

  @compile {:no_warn_undefined, :cover_transform}

  @attribute :cover_probes

  # On Elixir versions with the `:coverage` compiler option, Elixir places
  # the probes (Code.Coverage.Instrument), and Cover.Instrument is the same
  # placement for older versions. Cover.Erlang marks the probes of Erlang
  # modules with `:cover_probe`.
  @instrument if Code.ensure_loaded?(Code.Coverage.Instrument),
                do: Code.Coverage.Instrument,
                else: Cover.Instrument

  @markers [:cover_probe, @instrument.marker()]
  @version 3
  @hit :__cover_hit__

  @doc """
  The name of the module attribute that holds the probe table.

  Its value is `{version, files, probes, points, own_count, hash}`:

    * `files` is a tuple of source paths, the module's own file first
    * element `id` of the tuple `probes` is `{:line, file_index, line}` for a
      line probe, `{:branch, :native}` for a branch probe counted by the VM
      and `{:branch, k}` for one counted by index `k` of the module's own
      counters. Line probes come first.
    * `points` is a list of `{file_index, line, column, construct, arms,
      definition}`, where each arm is `{label, line, column, source}`,
      `source` is `{:probe, id}` or `{:derived, reach_id, [id]}`, and
      `definition` is the `{name, arity}` of the Elixir definition the point
      is in, or nil in an Erlang module
    * `own_count` is the number of own counters and `hash` the
      `:erlang.phash2/1` of the other elements, which keys the counters in
      `:persistent_term` as `{Cover, module, hash}`
  """
  def attribute, do: @attribute

  @doc """
  The module that places the probes of Elixir modules.
  """
  def instrument_module, do: @instrument

  @doc """
  The probe table version this module writes and Cover.Collect reads.
  """
  def version, do: @version

  @doc """
  Whether a module's branch probe can be counted by the VM: only in
  `line_counters` mode, and only when no earlier probe of the module has the
  same line number.
  """
  def native_branches do
    cond do
      :code.get_coverage_mode() != :line_counters -> :none
      true -> :unique_lines
    end
  end

  def transform(forms, %{module: module, file: file, definitions: definitions} = map, specs) do
    # Elixir drops unreachable private functions from the forms, so they get
    # no probes and their lines are not executable.
    unreachable = Map.get(map, :unreachable, [])
    include? = fn tuple, file -> tuple not in unreachable and :cover_transform.included(file) end
    # A private macro is only expanded in its own module, from the module's
    # in-memory definitions, so its probes would never count.
    macros = if :cover_transform.compile_time(), do: [:defmacro], else: []

    {definitions, probes, branches} =
      Cover.Instrument.definitions(definitions, file, include?, macros)

    native = native_branches()
    {table, markers} = table(file, probes, branches, native, branch_owners(definitions))

    # The own counters exist before the module is loaded, so they count the
    # calls made while compiling, which `mix cover --compile-time` keeps.
    {_version, _files, _probes, _points, own_count, hash} = table
    Cover.Collect.reset_own(module, %{own_count: own_count, hash: hash}, false)

    functions =
      instrumented_functions(module, %{map | definitions: definitions}, specs, markers)

    forms =
      Enum.map(forms, fn
        {:function, _, name, arity, _} = form -> Map.get(functions, {name, arity}, form)
        form -> form
      end)

    forms
    |> insert_attribute(table)
    |> add_hit_function(module, table)
  end

  @doc """
  Instruments the Erlang modules whose beams are in `compile_path`, as OTP's
  `cover` does: the abstract code in a beam's debug info, saved after every
  parse transform ran, gets probes and is compiled again with the options
  saved with it, and the new beam replaces the old one, keeping its
  modification time, which Mix compares with the source's. A module that is
  loaded is loaded again from the new beam.

  A beam is instrumented when its source file (its first `-file` attribute)
  is an instrumented `.erl` file, it has no probe table yet and it was
  compiled with debug info. The new beam keeps the debug info of the old
  one.
  """
  def erlang_beams(compile_path) do
    for file <- File.ls!(compile_path), Path.extname(file) == ".beam" do
      beam = Path.join(compile_path, file)

      with {:ok, module, binary, _table} <-
             erlang_beam(File.read!(beam), &:cover_transform.included/1) do
        %File.Stat{mtime: mtime} = File.stat!(beam, time: :posix)
        File.write!(beam, binary)
        File.touch!(beam, mtime)

        if :erlang.module_loaded(module) do
          :code.purge(module)
          :code.load_binary(module, String.to_charlist(beam), binary)
        end
      end
    end

    :ok
  end

  @doc """
  Returns a function that tells whether a source file is instrumented: when
  it's under `root`, outside every directory of `excludes` and isn't an
  `.exs` script. priv/cover_transform.erl decides the same for the parse
  transform.
  """
  def included(root, excludes) do
    root = trim(root)
    excludes = Enum.map(excludes, &trim/1)

    fn file ->
      under?(file, root) and not Enum.any?(excludes, &under?(file, &1)) and
        Path.extname(file) != ".exs"
    end
  end

  defp trim(path), do: path |> Path.expand() |> String.trim_trailing("/")

  @doc """
  Maps the counters Elixir registered for a module (Code.Coverage.take/1)
  onto its probe table (a map, see Cover.Collect.table_map/1): a line probe
  onto the table's line with the same file and line, a branch point onto
  the table's point with the same position, construct and arms. Lines and
  points the table doesn't have (the clauses were overridden after they
  were evaluated) are dropped.

  Returns `[{key, lines, arms}]`, where `lines` is
  `[{index, file_index, line}]`: counter `index` adds to the line, and
  `arms` is `[{point_index, arm_index, source}]`: `source`, as an arm's
  source with counter indexes, adds to arm `arm_index` of point
  `point_index` in the table's points.
  """
  def locals(%{files: files, probes: probes, points: points}, registered) do
    index = files |> Tuple.to_list() |> Enum.with_index(1) |> Map.new()

    lines =
      for probe <- Tuple.to_list(probes),
          elem(probe, 0) == :line,
          into: MapSet.new(),
          do: {elem(probe, 1), elem(probe, 2)}

    # Points at the same position in the same definition (an `if` a macro
    # unquotes twice) are matched in the order the placement produced them,
    # the same for the table and for the definition's counters.
    point_index =
      points
      |> Enum.with_index(1)
      |> Enum.group_by(
        fn {{file_index, line, column, construct, arms, definition}, _i} ->
          {file_index, line, column, construct, arm_positions(arms), definition}
        end,
        fn {_point, i} -> i end
      )

    registered
    |> Enum.map(fn {{_module, _kind, tuple, _hash} = key, local_lines, local_points} ->
      line_targets =
        for {id, file, line} <- local_lines,
            file_index = Map.get(index, file),
            MapSet.member?(lines, {file_index, line}),
            do: {id, file_index, line}

      {arm_targets, _seen} =
        Enum.flat_map_reduce(local_points, %{}, fn {file, line, column, construct, arms}, seen ->
          point = {Map.get(index, file), line, column, construct, arm_positions(arms), tuple}
          nth = Map.get(seen, point, 0)

          targets =
            case Enum.at(Map.get(point_index, point, []), nth) do
              nil ->
                []

              i ->
                for {{_label, _line, _column, source}, arm_index} <- Enum.with_index(arms, 1),
                    do: {i, arm_index, source}
            end

          {targets, Map.put(seen, point, nth + 1)}
        end)

      {key, line_targets, arm_targets}
    end)
    |> Enum.reject(&match?({_key, [], []}, &1))
  end

  defp arm_positions(arms),
    do: for({label, line, column, _source} <- arms, do: {label, line, column})

  defp under?(file, dir), do: String.starts_with?(file, dir <> "/")

  @doc """
  Instruments the compiled Elixir module whose beam is the binary `beam`
  from the `elixir_v1` debug info in it. Its source file and the files of
  its definitions must pass `included`. The instrumented module is compiled
  in memory, without debug info, docs or the other chunks of `beam`.

  With `compile_time?`, macros get probes. Elixir leaves private macros out
  of the compiled module, so their probes are only in the probe table, for
  the counts Elixir keeps while the project compiles (locals/2).

  Returns `{:ok, module, binary, table}` or `:skip` when the module isn't
  instrumented (no Elixir debug info or its file excluded).
  """
  def elixir_beam(beam, included, compile_time? \\ false) do
    with {:ok, {module, [debug_info: {:debug_info_v1, backend, {:elixir_v1, map, specs}}]}} <-
           :beam_lib.chunks(beam, [:debug_info]),
         %{file: file, definitions: definitions} = map,
         true <- included.(file) do
      # Elixir drops unreachable private functions from the forms, so they
      # get no probes and their lines are not executable.
      unreachable = Map.get(map, :unreachable, [])

      {instrumented, macros} =
        if compile_time? do
          private = for {tuple, :defmacrop, _, _} <- definitions, do: tuple
          {unreachable -- private, [:defmacro, :defmacrop]}
        else
          {unreachable, []}
        end

      include? = fn tuple, file -> tuple not in instrumented and included.(file) end

      {definitions, probes, branches} =
        @instrument.definitions(definitions, file, include?, macros)

      {table, markers} =
        table(file, probes, branches, native_branches(), branch_owners(definitions))

      dropped =
        for {tuple, _kind, _meta, clauses} <- definitions,
            tuple in unreachable,
            {_meta, _args, _guards, body} <- clauses,
            marker <- markers_in(body),
            do: marker

      map = %{map | definitions: definitions}
      {:ok, forms} = backend.debug_info(:erlang_v1, module, {:elixir_v1, map, specs}, [])

      forms =
        forms |> replace_markers(module, Map.drop(markers, dropped)) |> insert_attribute(table)

      forms = add_hit_function(forms, module, table)

      # The options elixir_erl compiles with, from the module's @compile
      # attributes, without debug info. Elixir checked the code already,
      # and skips erl_lint too.
      options =
        [:binary, :return_errors, :no_spawn_compiler_process, :no_lint, :no_auto_import] ++
          [{:source, String.to_charlist(file)}] ++
          Enum.reject(map.compile_opts, &(match?({:debug_info, _}, &1) or &1 == :debug_info))

      case :compile.noenv_forms(forms, options) do
        {:ok, ^module, binary} ->
          {:ok, module, binary, table}

        {:error, errors, _warnings} ->
          raise "Cover: could not compile the instrumented #{inspect(module)}: " <>
                  inspect(errors)
      end
    else
      _ -> :skip
    end
  end

  # The `{name, arity}` of the definition each branch probe is in.
  defp branch_owners(definitions) do
    for {tuple, _kind, _meta, clauses} <- definitions,
        {_meta, args, guards, body} <- clauses,
        {:branch, id} <- markers_in([args, guards, body]),
        into: %{},
        do: {id, tuple}
  end

  defp markers_in(ast) do
    {_ast, markers} =
      Macro.prewalk(ast, [], fn
        {{:., _, [marker, kind]}, _, [id | _]} = node, acc
        when marker in @markers and kind in [:hit, :branch] ->
          {node, [{kind, id} | acc]}

        node, acc ->
          {node, acc}
      end)

    markers
  end

  defp replace_markers(forms, module, markers) do
    {forms, found} =
      Enum.map_reduce(forms, MapSet.new(), fn
        {:function, _, _, _, _} = form, found ->
          {form, {_, found}} = replace(form, {markers, found})
          {form, found}

        form, found ->
          {form, found}
      end)

    missing =
      for {marker, {_counter, where}} <- markers, marker not in found, do: where

    if missing != [] do
      raise "Cover: probes of #{inspect(module)} were lost in translation at " <>
              Enum.join(missing, ", ")
    end

    forms
  end

  # The source in compile_info skips Elixir modules without decoding their
  # debug info. A deterministic build has no source, and its `-file`
  # attribute names the file without its directory, so its modules aren't
  # instrumented.
  @doc """
  Instruments the Erlang module whose beam is the binary `beam` when its
  source file is an `.erl`
  file that passes `included`, it has no probe table yet and it was
  compiled with debug info. The new binary keeps the debug info of the old
  one.

  Returns `{:ok, module, binary, table}` or `:skip`.
  """
  def erlang_beam(beam, included) do
    with {:ok, {module, [compile_info: info, attributes: attributes]}} <-
           :beam_lib.chunks(beam, [:compile_info, :attributes]),
         true <- erl_source?(info[:source]),
         false <- Keyword.has_key?(attributes, @attribute),
         {:ok, {^module, [debug_info: {:debug_info_v1, :erl_abstract_code, metadata}]}} <-
           :beam_lib.chunks(beam, [:debug_info]),
         {[_ | _] = forms, saved} <- metadata,
         [{:attribute, _, :file, {file, _}} | _] <-
           Enum.filter(forms, &match?({:attribute, _, :file, _}, &1)),
         file = Path.expand(List.to_string(file)),
         ".erl" <- Path.extname(file),
         true <- included.(file) do
      {forms, table} = instrument_erlang(forms, file, included)

      # The compile_info source, which compile:forms/2 would otherwise set
      # to the current directory, and the saved options, which never
      # include the ones that print.
      options =
        [:binary, :return_errors, {:debug_info, {:erl_abstract_code, metadata}}] ++
          for({:source, _} = source <- info, do: source) ++ saved

      case :compile.noenv_forms(forms, options) do
        {:ok, ^module, binary} ->
          {:ok, module, binary, table}

        {:error, errors, _warnings} ->
          raise "Cover: could not compile the instrumented #{inspect(module)}: " <>
                  inspect(errors)
      end
    else
      _ -> :skip
    end
  end

  defp erl_source?(nil), do: false
  defp erl_source?(source), do: Path.extname(List.to_string(source)) == ".erl"

  defp instrument_erlang(forms, file, included) do
    [module] = for {:attribute, _, :module, module} <- forms, do: module
    {forms, probes, branches} = Cover.Erlang.forms(forms, included)
    {table, markers} = table(file, probes, branches, native_branches())

    {_version, _files, _probes, _points, own_count, hash} = table
    Cover.Collect.reset_own(module, %{own_count: own_count, hash: hash}, false)

    # Line probes are executable_line forms already, and only branch markers
    # are replaced.
    {forms, found} =
      Enum.map_reduce(forms, MapSet.new(), fn
        {:function, _, _, _, _} = form, found ->
          {form, {_, found}} = replace(form, {markers, found})
          {form, found}

        form, found ->
          {form, found}
      end)

    missing =
      for {{:branch, _} = marker, {_counter, where}} <- markers,
          marker not in found,
          do: where

    if missing != [] do
      raise "Cover: probes of #{inspect(module)} were lost at " <> Enum.join(missing, ", ")
    end

    forms =
      forms
      |> insert_attribute(table)
      |> add_hit_function(module, table)

    {forms, table}
  end

  defp instrumented_functions(_module, _map, _specs, markers) when map_size(markers) == 0,
    do: %{}

  defp instrumented_functions(module, map, specs, markers) do
    # The documented debug_info backend runs the same translation as
    # elixir_erl:compile/2, so the function forms match the original ones
    # except for the probes.
    {:ok, forms} = :elixir_erl.debug_info(:erlang_v1, module, {:elixir_v1, map, specs}, [])

    {functions, found} =
      Enum.flat_map_reduce(forms, MapSet.new(), fn
        {:function, _, name, arity, _} = form, found ->
          case replace(form, {markers, found}) do
            {^form, {_, found}} -> {[], found}
            {form, {_, found}} -> {[{{name, arity}, form}], found}
          end

        _form, found ->
          {[], found}
      end)

    missing =
      for {marker, {_counter, where}} <- markers, marker not in found, do: where

    if missing != [] do
      raise "Cover: probes of #{inspect(module)} were lost in translation at " <>
              Enum.join(missing, ", ")
    end

    Map.new(functions)
  end

  # A marker becomes the probe's counter: executable_line for a native
  # probe, a call to the module's '__cover_hit__'/1 for an own one. A marker
  # with an expression, :cover_probe.hit(Id, Expr), becomes
  # `begin V = Expr, Counter, V end`, so the probe fires after Expr is
  # evaluated. Each marker appears once, so each variable is bound once.
  defp replace(
         {:call, anno, {:remote, _, {:atom, _, marker}, {:atom, _, kind}}, args},
         {markers, found}
       )
       when marker in @markers and kind in [:hit, :branch] do
    {id, expr} =
      case args do
        [{:integer, _, id}] -> {id, nil}
        [{:integer, _, id}, expr] -> {id, expr}
      end

    marker = {kind, id}
    {counter, _where} = Map.fetch!(markers, marker)
    if MapSet.member?(found, marker), do: raise("Cover: probe #{inspect(marker)} was duplicated")
    found = MapSet.put(found, marker)

    counter =
      case counter do
        {:native, id} -> {:executable_line, anno, id}
        {:own, k} -> {:call, anno, {:atom, anno, @hit}, [{:integer, anno, k}]}
      end

    case expr do
      nil ->
        {counter, {markers, found}}

      expr ->
        {expr, {markers, found}} = replace(expr, {markers, found})
        var = {:var, anno, :"_@cover@#{kind}@#{id}"}
        {{:block, anno, [{:match, anno, var, expr}, counter, var]}, {markers, found}}
    end
  end

  defp replace(tuple, acc) when is_tuple(tuple) do
    {list, acc} = replace(Tuple.to_list(tuple), acc)
    {List.to_tuple(list), acc}
  end

  defp replace(list, acc) when is_list(list), do: Enum.map_reduce(list, acc, &replace/2)
  defp replace(other, acc), do: {other, acc}

  # Returns the probe table and, for each marker `{:hit, id}` or
  # `{:branch, id}`, its counter `{:native, table_id}` or `{:own, k}` and
  # where it is for error messages. Branch probe ids follow the line probes'.
  defp table(file, probes, %{probes: branch_probes, points: points}, native, owners \\ %{}) do
    files =
      Enum.uniq([file | Enum.map(probes, &elem(&1, 1)) ++ Enum.map(points, &elem(&1, 0))])

    index = files |> Enum.with_index(1) |> Map.new()
    offset = length(probes)

    line_entries = for {_id, file, line} <- probes, do: {:line, Map.fetch!(index, file), line}

    line_markers =
      for {id, file, line} <- probes,
          into: %{},
          do: {{:hit, id}, {{:native, id}, "#{file}:#{line}"}}

    taken = MapSet.new(probes, fn {_id, _file, line} -> line end)

    {branch_entries, {branch_markers, _taken, own_count}} =
      Enum.map_reduce(branch_probes, {%{}, taken, 0}, fn {id, line}, {markers, taken, own} ->
        where = "#{file}:#{line}"

        if native == :unique_lines and line not in taken do
          markers = Map.put(markers, {:branch, id}, {{:native, offset + id}, where})
          {{:branch, :native}, {markers, MapSet.put(taken, line), own}}
        else
          markers = Map.put(markers, {:branch, id}, {{:own, own + 1}, where})
          {{:branch, own + 1}, {markers, taken, own + 1}}
        end
      end)

    points =
      points
      |> Enum.map(fn {file, line, column, construct, arms} ->
        [{_label, _line, _column, first} | _] = arms
        definition = Map.get(owners, source_id(first))

        arms =
          for {label, arm_line, arm_column, source} <- arms,
              do: {label, arm_line, arm_column, offset_source(source, offset)}

        {Map.fetch!(index, file), line, column, construct, arms, definition}
      end)
      |> Enum.sort_by(fn {file_index, line, _, _, _, _} -> {file_index, line} end)

    files = List.to_tuple(files)
    probes = List.to_tuple(line_entries ++ branch_entries)
    hash = :erlang.phash2({files, probes, points, own_count})
    table = {@version, files, probes, points, own_count, hash}
    {table, Map.merge(line_markers, branch_markers)}
  end

  defp source_id({:probe, id}), do: id
  defp source_id({:derived, reach, _ids}), do: reach

  defp offset_source({:probe, id}, offset), do: {:probe, offset + id}

  defp offset_source({:derived, reach, ids}, offset),
    do: {:derived, offset + reach, Enum.map(ids, &(offset + &1))}

  defp insert_attribute(forms, table) do
    {before, [{:attribute, anno, :module, _} = module | rest]} =
      Enum.split_while(forms, &(not match?({:attribute, _, :module, _}, &1)))

    before ++ [module, {:attribute, anno, @attribute, table} | rest]
  end

  # Appends '__cover_hit__'/1, which own probes call to add 1 to their
  # counter, as abstract forms. As Erlang source it reads:
  #
  # '__cover_hit__'(I) ->
  #     case persistent_term:get({'Elixir.Cover', Module, Hash}, undefined) of
  #         undefined -> ok;
  #         Ref -> counters:add(Ref, I, 1)
  #     end.
  #
  # transform/3 creates the counters when it compiles the module, and
  # Cover.start/2 when they're missing. Until then, and when the module was
  # recompiled with a different table, hits are dropped.
  defp add_hit_function(forms, _module, {_, _, _, _, 0, _}), do: forms

  defp add_hit_function(forms, module, {_, _, _, _, _own_count, hash}) do
    anno = :erl_anno.set_generated(true, 0)
    i = {:var, anno, :I}
    ref = {:var, anno, :Ref}
    key = :erl_parse.abstract({Cover, module, hash}, 0)

    get =
      {:call, anno, {:remote, anno, {:atom, anno, :persistent_term}, {:atom, anno, :get}},
       [key, {:atom, anno, :undefined}]}

    add =
      {:call, anno, {:remote, anno, {:atom, anno, :counters}, {:atom, anno, :add}},
       [ref, i, {:integer, anno, 1}]}

    body =
      {:case, anno, get,
       [
         {:clause, anno, [{:atom, anno, :undefined}], [], [{:atom, anno, :ok}]},
         {:clause, anno, [ref], [], [add]}
       ]}

    function = {:function, anno, @hit, 1, [{:clause, anno, [i], [], [body]}]}

    case Enum.split_while(forms, &(not match?({:eof, _}, &1))) do
      {before, eof} -> before ++ [function | eof]
    end
  end
end
