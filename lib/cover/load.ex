defmodule Cover.Load do
  @moduledoc false

  # Code.Coverage exists on Elixir versions with the `:coverage` compiler
  # option, the only ones that call it.
  @compile {:no_warn_undefined, Code.Coverage}

  @doc """
  Instruments the modules whose beams are in `compile_path` (a protocol's
  from `consolidation_path` when it was consolidated, as Mix loads it) and
  loads them in coverage `mode`, before the tests start. The beams on disk
  don't change.

  Elixir modules are instrumented from the `elixir_v1` debug info in their
  beams, Erlang modules from their abstract code. A module is instrumented
  when its source file is under `root` and outside every directory of
  `excludes` (see Cover.Transform.included/2). The VM counts
  `executable_line` only in modules loaded after `:code.set_coverage_mode/1`
  set a line mode, so a module that's already loaded is loaded again,
  unless it's loaded in `mode` with the same probe table (the Erlang
  modules erlang/4 loaded), which keeps its code and its counts.

  With `compile_time: true` (`mix cover --compile-time` on Elixir versions
  with the `:coverage` compiler option), macros get probes, and the
  counters Elixir kept for a module's definitions while the
  project compiled are mapped onto the module's probe table
  (Cover.Transform.locals/2), for Cover.Collect to add their counts. With
  `reset: true` (the default), the counts of the modules that stay loaded
  and of Elixir's counters are set to zero.

  The result for each beam is kept in `cache_dir` under the MD5 of the
  beam's contents, Cover's own modules, `mode`, `root`, `excludes` and
  `compile_time`, in a directory for each coverage mode, counter layout and
  `compile_time`, so switching `counts:` or `--compile-time` keeps both. A
  module's older entries in that directory are removed.
  """
  def start(compile_path, consolidation_path, mode, {root, excludes}, cache_dir, opts \\ []) do
    compile_time? = Keyword.get(opts, :compile_time, false)
    reset? = Keyword.get(opts, :reset, true)
    set_mode!(mode)

    {instrumented, cache_dir, results} =
      compile_path
      |> Cover.Collect.beams(consolidation_path)
      |> instrument(mode, {root, excludes}, cache_dir, compile_time?)

    prune(cache_dir, results)

    {kept, instrumented} = Enum.split_with(instrumented, &loaded?(&1, mode))

    for {module, _beam, _binary, table} <- kept do
      if reset?, do: :code.reset_coverage(module)
      Cover.Collect.reset_own(module, table, reset?)
    end

    load(instrumented)
    tables = Map.new(kept ++ instrumented, fn {module, _, _, table} -> {module, table} end)
    Cover.Collect.put_tables(tables)

    locals =
      if compile_time? do
        for {module, table} <- tables,
            locals = Cover.Transform.locals(table, Code.Coverage.take(module)),
            locals != [],
            into: %{},
            do: {module, locals}
      else
        %{}
      end

    if reset? do
      for {_module, locals} <- locals,
          {key, _lines, _arms} <- locals,
          do: Code.Coverage.reset(key)
    end

    Cover.Collect.put_locals(locals)
  end

  @doc """
  Instruments the Erlang modules whose beams are in `compile_path` and loads
  them in coverage `mode`, as start/6 with `compile_time: true` does, which
  then keeps them loaded. `mix cover --compile-time` calls it once Mix
  compiled the Erlang modules, before the Elixir files, so the calls Elixir
  code makes to them while it compiles are counted.

  The beams of Elixir modules in `compile_path` are the ones of the last
  compile, which the Elixir files may compile to again, so they're left to
  start/6.
  """
  def erlang(compile_path, mode, {root, excludes}, cache_dir) do
    set_mode!(mode)

    beams =
      for file <- File.ls!(compile_path),
          Path.extname(file) == ".beam",
          beam = Path.join(compile_path, file),
          erl_source?(beam),
          do: {file |> Path.rootname() |> String.to_atom(), beam}

    {instrumented, _cache_dir, _results} =
      instrument(beams, mode, {root, excludes}, cache_dir, true)

    load(instrumented)
  end

  defp erl_source?(beam) do
    case :beam_lib.chunks(String.to_charlist(beam), [:compile_info]) do
      {:ok, {_, [compile_info: info]}} -> Path.extname(to_string(info[:source])) == ".erl"
      {:error, _, _} -> false
    end
  end

  defp set_mode!(mode) do
    if :code.set_coverage_mode(mode) == :not_supported do
      Mix.raise("Cover needs a runtime system with coverage support (the JIT)")
    end
  end

  # Returns `{module, beam, binary, table}` for each instrumented module,
  # the cache directory and the cache entry and result for each beam.
  defp instrument(beams, mode, {root, excludes}, cache_dir, compile_time?) do
    included = Cover.Transform.included(root, excludes)
    native = Cover.Transform.native_branches()
    dir = if compile_time?, do: "#{mode}-#{native}-compile_time", else: "#{mode}-#{native}"
    cache_dir = Path.join(cache_dir, dir)
    File.mkdir_p!(cache_dir)

    cover =
      Enum.map(
        [Cover.Transform, Cover.Transform.instrument_module(), Cover.Erlang],
        & &1.module_info(:md5)
      )

    base = :erlang.term_to_binary({cover, mode, native, root, excludes, compile_time?})

    results =
      beams
      |> Task.async_stream(
        fn {module, beam} ->
          {module, beam,
           cached(beam, base, cache_dir, &instrument_beam(&1, included, compile_time?))}
        end,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    instrumented =
      for {module, beam, {_cache, {:ok, module, binary, table}}} <- results,
          do: {module, String.to_charlist(beam), binary, Cover.Collect.table_map(table)}

    {instrumented, cache_dir, results}
  end

  defp cached(beam, base, cache_dir, instrument) do
    contents = File.read!(beam)
    key = :erlang.md5([base, contents]) |> Base.encode16(case: :lower)
    cache = Path.join(cache_dir, "#{Path.basename(beam, ".beam")}-#{key}")

    case File.read(cache) do
      {:ok, data} ->
        {cache, :erlang.binary_to_term(data)}

      {:error, _} ->
        result = instrument.(contents)
        # Written whole under another name first, so an interrupted run or
        # another OS process using the same build never reads part of it.
        tmp = "#{cache}.#{System.pid()}"
        File.write!(tmp, :erlang.term_to_binary(result))
        File.rename!(tmp, cache)
        {cache, result}
    end
  end

  defp instrument_beam(beam, included, compile_time?) do
    case Cover.Transform.elixir_beam(beam, included, compile_time?) do
      :skip -> Cover.Transform.erlang_beam(beam, included)
      result -> result
    end
  end

  defp loaded?({module, _beam, _binary, %{hash: hash}}, mode) do
    :erlang.module_loaded(module) and :code.get_coverage_mode(module) == mode and
      match?(
        [{_version, _files, _probes, _points, _own_count, ^hash}],
        module.module_info(:attributes)[Cover.Transform.attribute()]
      )
  end

  # Removes the entries of the modules in `results` other than the ones
  # this run used.
  defp prune(cache_dir, results) do
    used = MapSet.new(results, fn {_module, _beam, {cache, _}} -> Path.basename(cache) end)
    modules = MapSet.new(results, fn {module, _beam, _} -> Atom.to_string(module) end)

    for name <- File.ls!(cache_dir),
        name not in used,
        {module, "-" <> <<_key::binary-32>>} <- [String.split_at(name, -33)],
        module in modules do
      File.rm(Path.join(cache_dir, name))
    end
  end

  # The own counters exist before the modules are loaded, so `@on_load`
  # functions are counted.
  # The own counters exist before the modules are loaded, so `@on_load`
  # functions are counted. A module that's loaded (one a compile-time call
  # loaded while the project compiled) is deleted and purged first, as an
  # `@on_load` function can refuse to load while another instance is
  # current: a NIF library without an upgrade callback does.
  defp load(instrumented) do
    for {module, _beam, _binary, table} <- instrumented do
      Cover.Collect.reset_own(module, table, true)
      :code.purge(module)
      :code.delete(module)
      :code.purge(module)
    end

    finish_loading(instrumented)
  end

  # code:prepare_loading/1 prepares the modules in parallel, and
  # code:finish_loading/1 loads them at once. It rejects modules with
  # `@on_load`, which are loaded one by one.
  defp finish_loading([]), do: :ok

  defp finish_loading(instrumented) do
    case :code.prepare_loading(Enum.map(instrumented, fn {m, beam, bin, _} -> {m, beam, bin} end)) do
      {:ok, prepared} ->
        :ok = :code.finish_loading(prepared)

      {:error, errors} ->
        {on_load, other} = Enum.split_with(errors, &match?({_, :on_load_not_allowed}, &1))

        if other != [] do
          raise "Cover: could not load the instrumented modules: #{inspect(other)}"
        end

        on_load = Enum.map(on_load, &elem(&1, 0))
        {rest, on_load} = Enum.split_with(instrumented, &(elem(&1, 0) not in on_load))
        finish_loading(rest)

        for {module, beam, binary, _table} <- on_load do
          _ = :code.load_binary(module, beam, binary)
        end

        :ok
    end
  end
end
