defmodule Cover do
  @moduledoc """
  Line and branch coverage for Elixir, placed on the expanded Elixir code and
  counted by the VM's native line counters.

  Add Cover as the test coverage tool and run the suite with `mix cover`:

      def project do
        [test_coverage: [tool: Cover], ...]
      end

      def cli do
        [preferred_envs: [cover: :test, "cover.report": :test]]
      end

      defp deps do
        [{:cover, "~> 0.1", only: :test, runtime: false}]
      end

  `mix cover` runs `mix test --cover`, which instruments the compiled
  modules when the tests start. See `Mix.Tasks.Cover`.
  """

  @doc false
  # Called by `mix test --cover` before compiling, on Elixir versions with the
  # `:instrument` compiler option. Mix merges the options it returns into the
  # project's `:elixirc_options`, so the project recompiles when they change.
  #
  # `mix cover --compile-time` sets COVER_COMPILE_TIME. The hook then counts
  # the code that runs while the project compiles with the counters of
  # Cover.Local, and start/2 instruments the compiled modules as without the
  # flag and adds those counts. Without the flag, the modules compile as
  # they would without Cover.
  def elixirc_options(opts) do
    if System.get_env("COVER_COMPILE_TIME") == "true" do
      # Mix prunes the code paths of apps a project doesn't list in
      # `applications:` before compiling, so Cover's modules are loaded first.
      _ = Application.load(:cover)
      :ok = :code.ensure_modules_loaded(Application.spec(:cover, :modules))

      mode = coverage_mode(opts)
      {root, excludes} = instrumented_files()
      cache = cache_dir()

      # The local counters are kept by this process, which runs the tests.
      Cover.Local.setup()

      # The project's Erlang modules are instrumented and loaded once Mix
      # compiled them, before it compiles the Elixir files, so the calls
      # Elixir code makes to them while it compiles run instrumented code.
      Mix.Task.Compiler.after_compiler(:erlang, fn
        {:error, _diagnostics} = result ->
          result

        result ->
          Cover.Load.erlang(Mix.Project.compile_path(), mode, {root, excludes}, cache)
          result
      end)

      [instrument: {Cover.Transform, %{root: root, excludes: excludes}}]
    else
      []
    end
  end

  @doc false
  # Called by `mix test --cover` through `test_coverage: [tool: Cover]`.
  def start(compile_path, opts) do
    consolidation_path = Mix.Project.consolidation_path()
    dependency_dirs = dependency_dirs(Mix.Project.deps_paths(), File.cwd!())
    compile_time? = System.get_env("COVER_COMPILE_TIME") == "true"

    # Without the `:instrument` compiler option, `mix cover --compile-time`
    # sets COVER_COMPILE_TIME in the child VM whose parse transform
    # instrumented the modules while they compiled.
    if compile_time? and :instrument not in Code.available_compiler_options() do
      start_compiled(compile_path, consolidation_path)
    else
      # Counts from compiling depend on which files this run recompiled, so
      # they're reset, unless `mix cover --compile-time` recompiled every
      # file to count them and this is the only or first partition.
      reset? = System.get_env("COVER_COMPILE_COUNTS") != "true"

      Cover.Load.start(
        compile_path,
        consolidation_path,
        coverage_mode(opts),
        instrumented_files(),
        cache_dir(),
        compile_time: compile_time?,
        reset: reset?
      )
    end

    # In an umbrella, `mix cover` sets COVER_EXPORT and writes one report (or
    # export) for all children once their tests have run. `mix test` sets
    # `:export` for `--export-coverage` and in each partition of a
    # partitioned run.
    cond do
      dir = System.get_env("COVER_EXPORT") ->
        fn ->
          results = Cover.Collect.collect(compile_path, consolidation_path, dependency_dirs)
          path = Path.join(dir, "#{Mix.Project.config()[:app]}.etf")
          Cover.Report.export(results, path)
        end

      name = opts[:export] ->
        fn ->
          results = Cover.Collect.collect(compile_path, consolidation_path, dependency_dirs)
          export(results, name, opts)
        end

      true ->
        fn ->
          Mix.shell().info("\nGenerating cover results ...\n")
          results = Cover.Collect.collect(compile_path, consolidation_path, dependency_dirs)
          Cover.Report.write(results, opts)
        end
    end
  end

  defp start_compiled(compile_path, consolidation_path) do
    if :code.get_coverage_mode() not in [:line_counters, :line] do
      Mix.raise("Cover needs the VM to run in line_counters or line coverage mode")
    end

    # `mix cover.erlang` instruments the Erlang modules once Mix compiled
    # them, except an umbrella child's, whose project Mix compiles without
    # the hook. Beams that have a probe table are skipped.
    Cover.Transform.erlang_beams(compile_path)

    # Counts from compiling (macros, module attributes, module bodies) depend
    # on which files this run recompiled, so they're reset, unless
    # `mix cover --compile-time` recompiled every file to count them and this
    # is the only or first partition. The instrumented modules are then
    # loaded, running their `@on_load`, before the tests.
    reset? = System.get_env("COVER_COMPILE_COUNTS") != "true"
    Cover.Collect.start(compile_path, consolidation_path, reset?)
  end

  @doc false
  # `counts: false` stores one byte per probe instead of a shared counter,
  # which CPU-bound code run by many processes at once contends on.
  def coverage_mode(opts) do
    if Keyword.get(opts, :counts, true), do: :line_counters, else: :line
  end

  # The project's root and the directories under it whose files aren't
  # instrumented (see Cover.Transform.included/2).
  defp instrumented_files do
    {File.cwd!(), Mix.Tasks.Cover.excludes(Mix.Project.build_path(), Mix.Project.config())}
  end

  defp cache_dir, do: Path.join([Mix.Project.build_path(), "cover", "cache"])

  @doc false
  # Writes `<output>/<name>.cover` for `mix cover.report`, with the messages
  # of Mix's tool.
  def export(results, name, opts) do
    Mix.shell().info("\nExporting cover results ...\n")
    output = Keyword.get(opts, :output, "cover")
    Cover.Report.export(results, Path.join(output, "#{name}.cover"))
    Mix.shell().info("Run \"mix cover.report\" once all exports complete")
  end

  # The directories of the project's dependencies, without a path dependency
  # on a directory that holds the project (`path: ".."`), whose sources
  # include the project's own.
  @doc false
  def dependency_dirs(deps_paths, root) do
    for {_app, dir} <- deps_paths, Path.relative_to(root, dir) == root, do: dir
  end
end
