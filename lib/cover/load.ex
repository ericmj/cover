defmodule Cover.Load do
  @moduledoc false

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
  set a line mode, so a module that's already loaded is loaded again.

  The result for each beam is kept in `cache_dir` under the MD5 of the
  beam's contents, Cover's own modules, `mode`, `root` and `excludes`, in
  a directory for each coverage mode and counter layout, so switching
  `counts:` keeps both. A module's older entries in that directory are
  removed.
  """
  def start(compile_path, consolidation_path, mode, {root, excludes}, cache_dir) do
    if :code.set_coverage_mode(mode) == :not_supported do
      Mix.raise("Cover needs a runtime system with coverage support (the JIT)")
    end

    included = Cover.Transform.included(root, excludes)
    native = Cover.Transform.native_branches()
    cache_dir = Path.join(cache_dir, "#{mode}-#{native}")
    File.mkdir_p!(cache_dir)
    cover = Enum.map([Cover.Transform, Cover.Instrument, Cover.Erlang], & &1.module_info(:md5))
    base = :erlang.term_to_binary({cover, mode, native, root, excludes})

    results =
      compile_path
      |> Cover.Collect.beams(consolidation_path)
      |> Task.async_stream(
        fn {module, beam} -> {module, beam, cached(beam, base, cache_dir, included)} end,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    prune(cache_dir, results)

    instrumented =
      for {module, beam, {_cache, {:ok, module, binary, table}}} <- results,
          do: {module, String.to_charlist(beam), binary, Cover.Collect.table_map(table)}

    # The own counters exist before the modules are loaded, so `@on_load`
    # functions are counted. A module that's loaded (one a compile-time call
    # loaded while the project compiled) is deleted and purged first, as an
    # `@on_load` function can refuse to load while another instance is
    # current: a NIF library without an upgrade callback does.
    for {module, _beam, _binary, table} <- instrumented do
      Cover.Collect.reset_own(module, table, true)
      :code.purge(module)
      :code.delete(module)
      :code.purge(module)
    end

    load(instrumented)

    Cover.Collect.put_tables(
      Map.new(instrumented, fn {module, _, _, table} -> {module, table} end)
    )
  end

  defp cached(beam, base, cache_dir, included) do
    contents = File.read!(beam)
    key = :erlang.md5([base, contents]) |> Base.encode16(case: :lower)
    cache = Path.join(cache_dir, "#{Path.basename(beam, ".beam")}-#{key}")

    case File.read(cache) do
      {:ok, data} ->
        {cache, :erlang.binary_to_term(data)}

      {:error, _} ->
        result = instrument(contents, included)
        # Written whole under another name first, so an interrupted run or
        # another OS process using the same build never reads part of it.
        tmp = "#{cache}.#{System.pid()}"
        File.write!(tmp, :erlang.term_to_binary(result))
        File.rename!(tmp, cache)
        {cache, result}
    end
  end

  defp instrument(beam, included) do
    case Cover.Transform.elixir_beam(beam, included) do
      :skip -> Cover.Transform.erlang_beam(beam, included)
      result -> result
    end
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

  # code:prepare_loading/1 prepares the modules in parallel, and
  # code:finish_loading/1 loads them at once. It rejects modules with
  # `@on_load`, which are loaded one by one.
  defp load([]), do: :ok

  defp load(instrumented) do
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
        load(rest)

        for {module, beam, binary, _table} <- on_load do
          _ = :code.load_binary(module, beam, binary)
        end

        :ok
    end
  end
end
