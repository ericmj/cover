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

  On Elixir versions where Mix lets a coverage tool instrument modules as
  they compile (the `:instrument` compiler option), `mix test --cover` drives
  Cover too. On older versions it can't, because the modules have to be
  compiled with instrumentation before the VM loads them. See
  `Mix.Tasks.Cover`.
  """

  @doc false
  # Called by `mix test --cover` before compiling, on Elixir versions with the
  # `:instrument` compiler option. Mix merges the options it returns into the
  # project's `:elixirc_options`, so the project recompiles when Cover, the
  # coverage mode, the instrumented directories or `--compile-time` change.
  def elixirc_options(opts) do
    # Mix prunes the code paths of apps a project doesn't list in
    # `applications:` before compiling, so Cover's modules are loaded first.
    _ = Application.load(:cover)
    :ok = :code.ensure_modules_loaded(Application.spec(:cover, :modules))

    mode = coverage_mode(opts)
    root = instrumented_root()
    modules = [Cover.Transform, Cover.Instrument, Cover.Erlang, Cover.Local]

    config = %{
      root: root,
      excludes: excludes(Mix.Project.build_path(), root),
      compile_time: System.get_env("COVER_COMPILE_TIME") == "true",
      mode: mode,
      digest: Enum.map(modules, & &1.module_info(:md5))
    }

    # Mix restores the compiler options once the Elixir files are compiled,
    # so the Erlang modules are instrumented with a configuration of their
    # own. The local counters are kept by this process, which runs the
    # tests. Modules are loaded in `mode` from here on.
    Cover.Transform.put_config(config)
    Cover.Local.setup()
    :code.set_coverage_mode(mode)

    # The project's Erlang modules are instrumented once Mix compiled them,
    # before it compiles the Elixir files, so the calls Elixir code makes to
    # them while it compiles run instrumented code.
    Mix.Task.Compiler.after_compiler(:erlang, fn
      {:error, _diagnostics} = result ->
        result

      result ->
        Cover.Transform.erlang_beams(Mix.Project.compile_path())
        result
    end)

    [instrument: {Cover.Transform, config}]
  end

  @doc false
  # `counts: false` stores one byte per probe instead of a shared counter,
  # which CPU-bound code run by many processes at once contends on.
  def coverage_mode(opts) do
    if Keyword.get(opts, :counts, true), do: :line_counters, else: :line
  end

  # The umbrella's root in an umbrella child, so every child instruments the
  # same files.
  defp instrumented_root do
    case Mix.Project.parent_umbrella_project_file() do
      nil -> File.cwd!()
      file -> Path.dirname(file)
    end
  end

  @doc false
  # The directories under `root` whose files aren't instrumented: the build
  # path, the deps path and the directories of dependencies outside them.
  # Umbrella children are the project's own apps.
  def excludes(build, root) do
    deps =
      for %{app: app, opts: opts} <- Mix.Dep.cached(),
          not Keyword.get(opts, :in_umbrella, false),
          into: %{},
          do: {app, opts[:dest]}

    [Mix.Project.deps_path(), build | dependency_dirs(deps, root)]
  end

  @doc false
  # Called by `mix test --cover` through `test_coverage: [tool: Cover]`.
  def start(compile_path, opts) do
    if :code.get_coverage_mode() not in [:line_counters, :line] do
      Mix.raise(
        "Cover needs the VM to run in line_counters or line coverage mode. " <>
          "Run the tests with \"mix cover\" instead of \"mix test --cover\""
      )
    end

    consolidation_path = Mix.Project.consolidation_path()
    dependency_dirs = dependency_dirs(Mix.Project.deps_paths(), File.cwd!())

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
