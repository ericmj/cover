defmodule Mix.Tasks.Cover do
  use Mix.Task

  # Mix.Task.Compiler.reenable/0 exists since Elixir 1.19. Only Elixir
  # versions with the `:coverage` compiler option call it.
  @compile {:no_warn_undefined, {Mix.Task.Compiler, :reenable, 0}}

  @shortdoc "Runs the tests with Cover's line and branch coverage"

  @moduledoc """
  Runs `mix test --cover` with Cover's instrumentation.

      mix cover [--compile-time] [test arguments]

  Arguments other than `--compile-time` are passed to `mix test`. The
  project must use Cover as its coverage tool
  (`test_coverage: [tool: Cover]`).

  The task runs `mix test --cover` in the same VM. When the tests start,
  Cover reads the expanded Elixir definitions from the debug info in each
  compiled beam (the abstract code for Erlang modules), adds probes,
  compiles the module again in memory and loads it, after setting the VM's
  coverage mode with `:code.set_coverage_mode/1` (`line_counters`, or
  `line` with `counts: false`, see below). The beams Mix compiled don't
  change, so `mix test --cover` gives the same results.

  A module is instrumented when its source file is under the project root,
  outside the build directory and the directories of dependencies, and
  isn't an `.exs` file.

  With `--compile-time` on Elixir versions with the `:coverage` compiler
  option, the task runs `mix compile --cover --force` and then
  `mix test --cover` in the same VM, and Cover gives the project's
  `:elixirc_options` the option: Elixir gives every definition of the
  project's modules probes that count the calls made while the project
  compiles, on counters outside the compiled modules. When the tests
  start, Cover instruments the compiled modules from their beams, with
  probes in macros too, and adds those counts to their lines and arms, so
  the tests run code the VM counts natively. On older versions, the tests
  run in a child OS process with:

    * `MIX_BUILD_PATH` set to `_build/test/cover`, so instrumented beams never
      mix with the ones in `_build/test/lib`
    * `ERL_COMPILER_OPTIONS` naming the `cover_transform` parse transform, and
      `ERL_LIBS` pointing at a copy of it, so every Elixir module the child
      compiles goes through it
    * `mix cover.erlang` run before `mix test`, which instruments the
      project's Erlang modules from their beams once Mix has compiled them,
      before it compiles the Elixir files
    * the emulator flag `+JPcover line_counters` (`+JPcover line` with
      `counts: false`)

  The child exits with the status of `mix test`, and so does this task.

  ## Threshold

  As with `mix test --cover`, when the total coverage is below
  `test_coverage: [summary: [threshold: n]]` (default 90), the task prints
  the coverage and the threshold and exits with status 3, also when tests
  failed, except at the root of an umbrella, where failed tests give the
  test failure status (2). `summary: [branch_threshold: n]`, unset by
  default, does the same for the branch coverage. `summary: false` turns
  off the summary and the thresholds.

  ## Counts

  With `test_coverage: [counts: false]`, the instrumented modules are
  loaded in `line` coverage mode instead of `line_counters`: each probe sets a byte instead
  of incrementing a counter that every process running the line shares,
  which slows CPU-bound code run by many processes at once. The reports
  show 1 for a covered line and 0 for a line that didn't run. The VM
  reports covered lines by line number only, so when a module has code
  from several files (`location: :keep`, EEx templates) and a line number
  ran in one of them, that line is covered in each of those files that has
  a probe on it. Branch arms are counted by counters of the module's own in
  this mode and also reported as 1 or 0. With `--compile-time`, switching
  the option recompiles the project's own apps, not its deps.

  ## Branch counters

  With `counts: true` (the default), the VM counts a probe natively when
  it's the only probe of its module on its line number. Other branch
  probes count with counters of the module's own (`:counters`).

  ## Compile-time coverage

  By default the modules are instrumented when the tests start, so calls
  made while the project compiled (module bodies, module attributes, macros)
  aren't counted, and macros get no probes, so their lines aren't
  executable.

  With `--compile-time`, public macros (`defmacro`) get probes and the
  counters keep the calls made while compiling. The project's own apps,
  not their deps, are compiled again on every run, so the counts don't
  depend on which files changed since the last one. Turning the flag on or
  off also recompiles them.

  A macro expanded in the module that defines it runs from that module's
  definitions in memory, not from the compiled module. On Elixir versions
  with the `:coverage` compiler option, Elixir instruments those
  definitions too: a macro expanded in its own module and the local
  functions it calls add their counts to the module's lines and arms, and
  `defmacrop` gets probes that count its expansions. On older versions,
  that expansion and the local functions it calls aren't counted, a public
  macro used both in its own module and in others counts only the
  expansions in other modules, and `defmacrop` gets no probes.

  Calls to the project's Erlang modules while the Elixir files compile are
  counted. On older versions, an umbrella's children's Erlang modules are
  instrumented only before their tests run, so those calls aren't counted
  there.

  In a partitioned run, every partition compiles the project, and only
  partition 1 keeps the counts from compiling, so `mix cover.report` counts
  them once.

  ## Partitions

  As with `mix test --cover`, a run with `--partitions` and
  `MIX_TEST_PARTITION` (or with `--export-coverage name`, or
  `test_coverage: [export: name]`) writes its results to
  `<output>/<name>.cover` instead of a report, where `name` is the
  partition. Once every partition has run, `mix cover.report` merges the
  exports and writes the report:

      MIX_TEST_PARTITION=1 mix cover --partitions 2
      MIX_TEST_PARTITION=2 mix cover --partitions 2
      mix cover.report

  ## Umbrella projects

  At the root of an umbrella, `mix test` runs the tests of each child app
  with that app's configuration, so every child needs
  `test_coverage: [tool: Cover]`. Each child's results cover its own modules
  as its own tests ran them, as with `mix test --cover`. When all tests have
  run, this task writes one report for all children, with the umbrella's
  `test_coverage` options (`:format`, `:output`, `:summary`,
  `:ignore_modules`), as `mix test.coverage` does. `:counts` is read from
  each child's `test_coverage`, since each child's tests load its modules.
  In a partition, it exports the results of all children to the umbrella's
  output directory instead, for `mix cover.report` at the umbrella root.
  """

  @impl true
  def run(args) do
    config = Mix.Project.config()
    check_tool!(config)
    {compile_time?, args} = {"--compile-time" in args, List.delete(args, "--compile-time")}

    cond do
      not compile_time? -> run_test(config, args)
      :coverage in Code.available_compiler_options() -> run_compile_time(config, args)
      true -> run_child(config, args)
    end
  end

  # `mix compile --cover --force`, then `mix test --cover`, in this VM.
  # Cover.elixirc_options/1 reads COVER_COMPILE_TIME and gives the project
  # the `:coverage` compiler option, and Cover.start/2 reads both variables.
  # `--force` compiles the project's own apps on every run.
  #
  # Mix runs `compile` once per VM and asks the coverage tool for compiler
  # options only when `compile` gets `--cover`, so the project is compiled
  # here first: a `test` alias that runs a task that compiles before `test`
  # (`ecto.migrate`) would compile it without the hook.
  defp run_compile_time(config, args) do
    System.put_env(%{
      "COVER_COMPILE_TIME" => "true",
      "COVER_COMPILE_COUNTS" => to_string(partition(args) in [false, nil, "1"])
    })

    try do
      # A task that ran before in this VM (`mix do compile + cover`) compiled
      # the project already, and Mix would skip `compile`.
      Mix.Task.Compiler.reenable()
      Mix.Task.run("compile", ["--cover", "--force"])
      run_test(config, args)
    after
      System.delete_env("COVER_COMPILE_TIME")
      System.delete_env("COVER_COMPILE_COUNTS")
    end
  end

  # `mix test --cover` in this VM: Cover.start/2 instruments the compiled
  # modules from their beams and loads them before the tests run. `mix test`
  # sets the exit status with System.at_exit/1.
  defp run_test(config, args) do
    if Mix.Project.umbrella?(config) do
      export = Path.join([Mix.Project.build_path(), "cover", "cover_export"])
      File.rm_rf!(export)
      # Each child exports its results to COVER_EXPORT with paths relative
      # to COVER_ROOT (see Cover.Report.export/2).
      System.put_env(%{"COVER_EXPORT" => export, "COVER_ROOT" => File.cwd!()})

      try do
        Mix.Task.run("test", ["--cover" | args])
      after
        System.delete_env("COVER_EXPORT")
        System.delete_env("COVER_ROOT")
      end

      write_umbrella_report(export, config, args)
    else
      Mix.Task.run("test", ["--cover" | args])
    end
  end

  defp run_child(config, args) do
    root = File.cwd!()
    opts = config[:test_coverage] || []
    # `counts: false` stores one byte per probe instead of a shared counter,
    # which CPU-bound code run by many processes at once contends on.
    mode = if Keyword.get(opts, :counts, true), do: "line_counters", else: "line"
    build = Path.join(Mix.Project.build_path(), "cover")
    libs = prepare_build(build, config, [mode])
    export = if Mix.Project.umbrella?(config), do: Path.join(build, "cover_export")

    if export do
      File.rm_rf!(export)
    end

    # Mix prunes ERL_LIBS from the code path before compiling, so the
    # transform is loaded when the VM starts.
    {flag_args, flag_env} = erl_flags(["+JPcover", mode, "-s", "cover_transform", "config"])
    {executable, mix_args} = mix_command()

    env = [
      {"MIX_ENV", "test"},
      {"MIX_BUILD_PATH", build},
      {"ERL_COMPILER_OPTIONS", compiler_options()},
      {"ERL_LIBS", join_env(System.get_env("ERL_LIBS"), libs, path_separator())},
      {"COVER_ROOT", root},
      {"COVER_EXCLUDE", Enum.join(excludes(build, config), path_separator())},
      {"COVER_EXPORT", export},
      {"COVER_COMPILE_TIME", "true"},
      {"COVER_COMPILE_COUNTS", to_string(partition(args) in [false, nil, "1"])}
      | flag_env
    ]

    # On Windows the child's stdout is a pipe to the port even with
    # `use_stdio: false`, so its output arrives as data and is written to
    # standard output.
    {_, status} =
      System.cmd(
        executable,
        flag_args ++ mix_args ++ ["do", "cover.erlang", "+", "test", "--cover" | args],
        use_stdio: false,
        into: IO.stream(),
        env: env,
        cd: root
      )

    if export do
      write_umbrella_report(export, config, args)
    end

    if status != 0 do
      exit({:shutdown, status})
    end
  end

  # In an umbrella, `mix test --cover` runs each child's tests with the
  # child's `test_coverage` configuration.
  defp check_tool!(config) do
    case Mix.Project.apps_paths(config) do
      nil ->
        if get_in(config, [:test_coverage, :tool]) != Cover do
          Mix.raise(
            "mix cover requires test_coverage: [tool: Cover] in your project configuration"
          )
        end

      apps_paths ->
        missing =
          for {app, path} <- Enum.sort(apps_paths),
              Mix.Project.in_project(app, path, fn _ ->
                get_in(Mix.Project.config(), [:test_coverage, :tool]) != Cover
              end),
              do: app

        if missing != [] do
          Mix.raise(
            "mix cover requires test_coverage: [tool: Cover] in the project configuration " <>
              "of every umbrella child, missing in: #{Enum.join(missing, ", ")}"
          )
        end
    end
  end

  # Each child exports its results to `export` when its tests finish (see
  # Cover.start/2). The report uses the umbrella's `test_coverage` options,
  # as `mix test.coverage` does. When `mix test` would export coverage
  # (`--export-coverage`, partitions), the merged results are exported for
  # `mix cover.report` instead.
  defp write_umbrella_report(export, config, args) do
    opts = config[:test_coverage] || []

    case Path.wildcard(Path.join(export, "*.etf")) do
      [] ->
        :ok

      paths ->
        results = Cover.Report.merge(paths, opts)

        if name = export_name(opts, args) do
          Cover.export(results, name, opts)
        else
          Mix.shell().info("\nGenerating cover results ...\n")
          Cover.Report.write(results, opts)
        end
    end
  end

  # The `:export` option `mix test` passes to the coverage tool
  # (mix/tasks/test.ex): the project's `test_coverage: [export: name]`, else
  # `--export-coverage`, else the partition in a partitioned run.
  defp export_name(opts, args) do
    {parsed, _args, _invalid} = OptionParser.parse(args, switches: [export_coverage: :string])
    Keyword.get(opts, :export, parsed[:export_coverage] || partition(args))
  end

  # MIX_TEST_PARTITION in a run with `--partitions` above 1, as `mix test`
  # reads it.
  defp partition(args) do
    {parsed, _args, _invalid} = OptionParser.parse(args, switches: [partitions: :integer])
    partitions = parsed[:partitions]
    is_integer(partitions) and partitions > 1 and System.get_env("MIX_TEST_PARTITION")
  end

  # The transform is compiled into its own library directory, which the
  # child VM gets in ERL_LIBS, and copied into the build's lib directory,
  # which Mix passes as ERL_LIBS to rebar3 when it compiles Erlang deps.
  # The transform is compiled again when Cover's version or the coverage
  # mode (`inputs`) changes. The project's own apps are compiled again on
  # every run.
  defp prepare_build(build, config, inputs) do
    libs = Path.join(build, "cover_transform")
    ebin = Path.join([libs, "cover_transform", "ebin"])
    build_ebin = Path.join([build, "lib", "cover_transform", "ebin"])
    stamp = Path.join(build, ".cover_stamp")
    source = Application.app_dir(:cover, "priv/cover_transform.erl")
    digest = digest(source, inputs)
    stale? = File.read(stamp) != {:ok, digest}

    for app <- project_apps(config), do: File.rm_rf!(Path.join([build, "lib", to_string(app)]))

    if stale? do
      for dir <- [libs, Path.dirname(build_ebin)], do: File.rm_rf!(dir)
      File.mkdir_p!(ebin)
      File.mkdir_p!(build_ebin)
      compile_transform(source, ebin)

      File.cp!(
        Path.join(ebin, "cover_transform.beam"),
        Path.join(build_ebin, "cover_transform.beam")
      )

      File.write!(stamp, digest)
    end

    libs
  end

  @doc false
  def compile_transform(source, ebin) do
    options = [:report, :debug_info, outdir: String.to_charlist(ebin)]

    case :compile.noenv_file(String.to_charlist(source), options) do
      {:ok, :cover_transform} -> :ok
      _ -> Mix.raise("Could not compile #{source}")
    end
  end

  defp digest(source, inputs) do
    modules =
      Enum.map(
        [Cover.Transform, Cover.Transform.instrument_module(), Cover.Erlang],
        & &1.module_info(:md5)
      )

    [File.read!(source), modules | inputs]
    |> :erlang.md5()
    |> Base.encode16(case: :lower)
  end

  # Dependencies outside the deps path (path dependencies inside the
  # project) are compiled as their own projects, without Cover on the code
  # path. Umbrella children are the project's own apps.
  @doc false
  def excludes(build, config) do
    deps =
      Mix.Project.deps_paths()
      |> Map.drop(project_apps(config))
      |> Cover.dependency_dirs(File.cwd!())

    [Mix.Project.deps_path(), build | deps]
  end

  defp project_apps(config) do
    case Mix.Project.apps_paths(config) do
      nil -> [config[:app]]
      paths -> Map.keys(paths)
    end
  end

  defp compiler_options do
    options = :compile.env_compiler_options() ++ [{:parse_transform, :cover_transform}]

    # Erlang term syntax, as compile:env_compiler_options/0 parses it.
    :io_lib.format(~c"~0p", [options]) |> IO.iodata_to_binary()
  end

  defp join_env(nil, value, _sep), do: value
  defp join_env("", value, _sep), do: value
  defp join_env(existing, value, sep), do: existing <> sep <> value

  # The separator of ERL_LIBS, which priv/cover_transform.erl also splits
  # COVER_EXCLUDE on.
  defp path_separator do
    case :os.type() do
      {:win32, _} -> ";"
      {:unix, _} -> ":"
    end
  end

  # The emulator flags `flags` for the VM mix_command/0 starts, as
  # `{arguments, environment}`. The mix script passes ELIXIR_ERL_OPTIONS to
  # erl, so on Unix the flags go there, after the user's own. On Windows the
  # flags are arguments of erl.exe, and the user's ELIXIR_ERL_OPTIONS go in
  # ERL_AFLAGS, which erl reads before its arguments, where elixir.bat puts
  # ELIXIR_ERL_OPTIONS.
  defp erl_flags(flags) do
    options = System.get_env("ELIXIR_ERL_OPTIONS")

    case :os.type() do
      {:unix, _} ->
        {[], [{"ELIXIR_ERL_OPTIONS", join_env(options, Enum.join(flags, " "), " ")}]}

      {:win32, _} when options in [nil, ""] ->
        {flags, []}

      {:win32, _} ->
        aflags = join_env(System.get_env("ERL_AFLAGS"), options, " ")
        {flags, [{"ELIXIR_ERL_OPTIONS", nil}, {"ERL_AFLAGS", aflags}]}
    end
  end

  # The executable and the arguments before mix's own that run `mix` in a new
  # VM of the running Elixir and Erlang/OTP. On Windows `mix` is mix.bat,
  # which cmd.exe runs, and cmd.exe interprets `&`, `|`, `<`, `>`, `^` and `%`
  # in its arguments. So erl.exe is started directly, with the arguments
  # elixir.bat gives it (bin/elixir.bat from Elixir 1.17 on): Elixir's
  # directories, `-s elixir start_cli` and the mix script after `-extra`.
  # elixir.bat finds them relative to its own directory, so they're next to
  # the running Elixir's lib directory.
  @doc false
  def mix_command do
    elixir = to_string(:code.lib_dir(:elixir))

    case :os.type() do
      {:win32, _} ->
        erl = Path.join([to_string(:code.root_dir()), "bin", "erl.exe"])

        args = [
          "-noshell",
          "-elixir_root",
          Path.dirname(elixir),
          "-pa",
          Path.join(elixir, "ebin"),
          "-s",
          "elixir",
          "start_cli",
          "-extra",
          Path.expand("../../bin/mix", elixir)
        ]

        {erl, args}

      {:unix, _} ->
        bundled = Path.expand("../../bin/mix", elixir)
        mix = if File.regular?(bundled), do: bundled, else: System.find_executable("mix")
        {mix, []}
    end
  end
end
