defmodule Cover.Transform do
  @moduledoc false

  # Places probes on a module's expanded Elixir definitions. The probe
  # markers become `executable_line` forms that the JIT counts, or calls to
  # the module's own counters. Erlang modules are instrumented after they're
  # compiled, from their beams (erlang_beams/1).
  #
  # On Elixir versions with the `:instrument` compiler option, Elixir calls
  # instrument/2 with the definitions before it translates them, and the
  # markers become `__executable_line__` nodes, which Elixir translates to
  # `executable_line`. On older versions the `cover_transform` parse
  # transform calls transform/3 with the module's Erlang forms; the
  # instrumented definitions are translated to Erlang again and the markers
  # are replaced in the Erlang forms.

  @compile {:no_warn_undefined, :cover_transform}

  @attribute :cover_probes
  @version 3
  @hit :__cover_hit__

  @doc """
  The name of the module attribute that holds the probe table.

  Its value is `{version, files, probes, points, own_count, hash, locals}`:

    * `files` is a tuple of source paths, the module's own file first
    * element `id` of the tuple `probes` is `{:line, file_index, line}` for a
      line probe, `{:branch, :native}` for a branch probe counted by the VM
      and `{:branch, k}` for one counted by index `k` of the module's own
      counters. Line probes come first.
    * `points` is a list of `{file_index, line, column, construct, arms}`,
      where each arm is `{label, line, column, source}` and `source` is
      `{:probe, id}` or `{:derived, reach_id, [id]}`
    * `own_count` is the number of own counters and `hash` the
      `:erlang.phash2/1` of `{files, probes, points, own_count}`, which keys
      the counters in `:persistent_term` as `{Cover, module, hash}`
    * `locals` is a list of `{key, lines, arms}` for the counters of
      `Cover.Local` that counted the module's definitions while the module
      compiled. `lines` is `[{index, file_index, line}]`: counter `index`
      adds to the line. `arms` is `[{point_index, arm_index, source}]`:
      `source`, as an arm's source with counter indexes, adds to arm
      `arm_index` of point `point_index` in `points`. Both only name lines and
      arms that `probes` and `points` have.
  """
  def attribute, do: @attribute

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

  @doc """
  The `:instrument` compiler hook. `config` is `%{root: root, excludes: dirs}`,
  with `compile_time: true` for `mix cover --compile-time`, plus inputs that
  only decide when instrumented modules are stale (see `Cover.elixirc_options/1`).

  With `compile_time: true`, macros get probes. A private macro is only
  expanded in its own module and Elixir leaves it out of the compiled
  module, so its lines and arms count only through instrument_local/2.
  """
  def instrument(%{module: module, file: file, definitions: definitions} = map, config) do
    if included?(file, config) do
      compile_time? = Map.get(config, :compile_time, false)
      unreachable = Map.get(map, :unreachable, [])

      {unreachable, macros} =
        if compile_time? do
          private = for {tuple, :defmacrop, _, _} <- definitions, do: tuple
          {unreachable -- private, [:defmacro, :defmacrop]}
        else
          {unreachable, []}
        end

      include? = fn tuple, file -> tuple not in unreachable and included?(file, config) end

      {definitions, probes, branches} =
        Cover.Instrument.definitions(definitions, file, include?, macros)

      {table, markers} = table(file, probes, branches, native_branches())
      table = put_elem(table, 6, locals(table, Cover.Local.take(module)))

      # The own counters exist before the module is loaded, so they count the
      # calls made while compiling, which `mix cover --compile-time` keeps.
      {_version, _files, _probes, _points, own_count, hash, _locals} = table
      Cover.Collect.reset_own(module, %{own_count: own_count, hash: hash}, false)

      definitions =
        Enum.map(definitions, fn {tuple, kind, meta, clauses} ->
          clauses =
            Enum.map(clauses, fn {clause_meta, args, guards, body} ->
              {clause_meta, args, guards, Macro.postwalk(body, &replace_marker(&1, markers))}
            end)

          {tuple, kind, meta, clauses}
        end)

      %{
        map
        | definitions: definitions ++ hit_definition(module, table),
          attributes: [{@attribute, table} | map.attributes]
      }
    else
      map
    end
  end

  @doc """
  The `:instrument` hook for a definition Elixir evaluates while its module
  compiles (see `Cover.Local`), returning its clauses. Only with
  `compile_time: true`.
  """
  def instrument_local(
        %{module: module, file: file, definitions: [{tuple, kind, _meta, clauses}]},
        %{compile_time: true} = config
      ) do
    if included?(file, config) do
      include? = fn _tuple, file -> included?(file, config) end
      Cover.Local.instrument(module, file, kind, tuple, clauses, include?)
    else
      clauses
    end
  end

  def instrument_local(%{definitions: [{_tuple, _kind, _meta, clauses}]}, _config), do: clauses

  # Maps the local counters registered for the module onto its probe table:
  # a line probe onto the table's line with the same file and line, a branch
  # point onto the table's point with the same position, construct and arms.
  # Lines and points the module's own definitions don't have (the clauses
  # were overridden after they were evaluated) are dropped.
  defp locals({_, files, probes, points, _, _, _}, registered) do
    index = files |> Tuple.to_list() |> Enum.with_index(1) |> Map.new()

    lines =
      for {:line, file_index, line} <- Tuple.to_list(probes),
          into: MapSet.new(),
          do: {file_index, line}

    point_index =
      points
      |> Enum.with_index(1)
      |> Enum.reverse()
      |> Map.new(fn {{file_index, line, column, construct, arms}, i} ->
        {{file_index, line, column, construct, arm_positions(arms)}, i}
      end)

    registered
    |> Enum.map(fn {key, local_lines, local_points} ->
      line_targets =
        for {id, file, line} <- local_lines,
            file_index = Map.get(index, file),
            MapSet.member?(lines, {file_index, line}),
            do: {id, file_index, line}

      arm_targets =
        for {file, line, column, construct, arms} <- local_points,
            point = {Map.get(index, file), line, column, construct, arm_positions(arms)},
            i = Map.get(point_index, point),
            {{_label, _line, _column, source}, arm_index} <- Enum.with_index(arms, 1),
            do: {i, arm_index, source}

      {key, line_targets, arm_targets}
    end)
    |> Enum.reject(&match?({_key, [], []}, &1))
  end

  defp arm_positions(arms),
    do: for({label, line, column, _source} <- arms, do: {label, line, column})

  @doc """
  Whether `file` is instrumented: it is under `root`, outside every directory
  in `excludes`, and isn't an .exs script.
  """
  def included?(file, %{root: root, excludes: excludes}) do
    under?(file, root) and not Enum.any?(excludes, &under?(file, &1)) and
      Path.extname(file) != ".exs"
  end

  defp under?(file, dir), do: String.starts_with?(file, dir <> "/")

  # A marker becomes `__executable_line__` for a native probe or a call to
  # the module's '__cover_hit__'/1 for an own one. A marker with an
  # expression becomes `(var = expr; counter; var)`, with a variable whose
  # version no variable Elixir expands has.
  defp replace_marker({{:., _, [:cover_probe, kind]}, meta, [id | rest]}, markers)
       when kind in [:hit, :branch] do
    counter =
      case Map.fetch!(markers, {kind, id}) do
        {{:native, index}, _where} -> {:__executable_line__, meta, [index]}
        {{:own, k}, _where} -> {@hit, meta, [k]}
      end

    case rest do
      [] ->
        counter

      [expr] ->
        var = {:"cover_#{kind}_#{id}", [version: {Cover, kind, id}], Cover}
        {:__block__, [], [{:=, [], [var, expr]}, counter, var]}
    end
  end

  defp replace_marker(ast, _markers), do: ast

  # hit_definition/2 returns, as AST, this definition of the function that
  # own counters' markers call, written out here as code to be readable:
  #
  #     defp '__cover_hit__'(i) do
  #       case :persistent_term.get({Cover, module, hash}, :undefined) do
  #         :undefined -> :ok
  #         ref -> :counters.add(ref, i, 1)
  #       end
  #     end
  #
  # add_hit_function/3 adds the same function to Erlang forms.
  defp hit_definition(_module, {_, _, _, _, 0, _, _}), do: []

  defp hit_definition(module, {_, _, _, _, _own_count, hash, _}) do
    meta = [generated: true]
    i = {:i, [version: 0], Cover}
    ref = {:ref, [version: 1], Cover}
    key = {:{}, meta, [Cover, module, hash]}
    get = {{:., meta, [:persistent_term, :get]}, meta, [key, :undefined]}
    add = {{:., meta, [:counters, :add]}, meta, [ref, i, 1]}
    clauses = [{:->, meta, [[:undefined], :ok]}, {:->, meta, [[ref], add]}]
    body = {:case, meta, [get, [do: clauses]]}
    [{{@hit, 1}, :defp, meta, [{meta, [i], [], body}]}]
  end

  # Called by the `cover_transform` parse transform, on Elixir versions
  # without the `:instrument` compiler option.
  def transform(forms, %{module: module, file: file, definitions: definitions} = map, specs) do
    # Elixir drops unreachable private functions from the forms, so they get
    # no probes and their lines are not executable.
    unreachable = Map.get(map, :unreachable, [])
    include? = fn tuple, file -> tuple not in unreachable and :cover_transform.included(file) end
    compile_time? = :cover_transform.compile_time()

    # A private macro is only expanded in its own module, from the module's
    # in-memory definitions, so its probes would never count.
    macros = if compile_time?, do: [:defmacro], else: []

    {definitions, probes, branches} =
      Cover.Instrument.definitions(definitions, file, include?, macros)

    native = native_branches()
    {table, markers} = table(file, probes, branches, native)

    # The own counters exist before the module is loaded, so they count the
    # calls made while compiling, which `mix cover --compile-time` keeps.
    {_version, _files, _probes, _points, own_count, hash, _locals} = table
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
    included = included()

    for file <- File.ls!(compile_path), Path.extname(file) == ".beam" do
      erlang_beam(Path.join(compile_path, file), included)
    end

    :ok
  end

  @doc """
  Stores the configuration of the `:instrument` hook for erlang_beams/1.
  """
  def put_config(config), do: :persistent_term.put({__MODULE__, :config}, config)

  # Whether a file is instrumented, from the configuration of the
  # `:instrument` hook when Cover set it, else from the transform's.
  defp included do
    case :persistent_term.get({__MODULE__, :config}, nil) do
      nil -> &:cover_transform.included/1
      config -> &included?(&1, config)
    end
  end

  # The source in compile_info skips Elixir modules without decoding their
  # debug info. A deterministic build has no source, and its `-file`
  # attribute names the file without its directory, so its modules aren't
  # instrumented.
  defp erlang_beam(beam, included) do
    path = String.to_charlist(beam)

    with {:ok, {module, [compile_info: info, attributes: attributes]}} <-
           :beam_lib.chunks(path, [:compile_info, :attributes]),
         true <- erl_source?(info[:source]),
         false <- Keyword.has_key?(attributes, @attribute),
         {:ok, {^module, [debug_info: {:debug_info_v1, :erl_abstract_code, metadata}]}} <-
           :beam_lib.chunks(path, [:debug_info]),
         {[_ | _] = forms, saved} <- metadata,
         [{:attribute, _, :file, {file, _}} | _] <-
           Enum.filter(forms, &match?({:attribute, _, :file, _}, &1)),
         file = Path.expand(List.to_string(file)),
         ".erl" <- Path.extname(file),
         true <- included.(file) do
      forms = instrument_erlang(forms, file, included)

      # The compile_info source, which compile:forms/2 would otherwise set
      # to the current directory, and the saved options, which never
      # include the ones that print.
      options =
        [:binary, :return_errors, {:debug_info, {:erl_abstract_code, metadata}}] ++
          for({:source, _} = source <- info, do: source) ++ saved

      case :compile.noenv_forms(forms, options) do
        {:ok, ^module, binary} ->
          %File.Stat{mtime: mtime} = File.stat!(beam, time: :posix)
          File.write!(beam, binary)
          File.touch!(beam, mtime)

          if :erlang.module_loaded(module) do
            :code.purge(module)
            :code.load_binary(module, path, binary)
          end

        {:error, errors, _warnings} ->
          raise "Cover: could not compile the instrumented #{inspect(module)}: " <>
                  inspect(errors)
      end
    end
  end

  defp erl_source?(nil), do: false
  defp erl_source?(source), do: Path.extname(List.to_string(source)) == ".erl"

  defp instrument_erlang(forms, file, included) do
    [module] = for {:attribute, _, :module, module} <- forms, do: module
    {forms, probes, branches} = Cover.Erlang.forms(forms, included)
    {table, markers} = table(file, probes, branches, native_branches())

    {_version, _files, _probes, _points, own_count, hash, _locals} = table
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

    forms
    |> insert_attribute(table)
    |> add_hit_function(module, table)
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
         {:call, anno, {:remote, _, {:atom, _, :cover_probe}, {:atom, _, kind}}, args},
         {markers, found}
       )
       when kind in [:hit, :branch] do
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
  defp table(file, probes, %{probes: branch_probes, points: points}, native) do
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
        arms =
          for {label, arm_line, arm_column, source} <- arms,
              do: {label, arm_line, arm_column, offset_source(source, offset)}

        {Map.fetch!(index, file), line, column, construct, arms}
      end)
      |> Enum.sort_by(fn {file_index, line, _, _, _} -> {file_index, line} end)

    files = List.to_tuple(files)
    probes = List.to_tuple(line_entries ++ branch_entries)
    hash = :erlang.phash2({files, probes, points, own_count})
    table = {@version, files, probes, points, own_count, hash, []}
    {table, Map.merge(line_markers, branch_markers)}
  end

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
  defp add_hit_function(forms, _module, {_, _, _, _, 0, _, _}), do: forms

  defp add_hit_function(forms, module, {_, _, _, _, _own_count, hash, _}) do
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
