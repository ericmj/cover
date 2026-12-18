defmodule Mix.Tasks.Cover do
  use Mix.Task

  @shortdoc "Runs the tests with Cover's line and branch coverage"

  @moduledoc """
  Runs `mix test --cover` with Cover's instrumentation.

      mix cover [test arguments]

  Arguments are passed to `mix test`. The project must use Cover as its
  coverage tool (`test_coverage: [tool: Cover]`).

  The tests run in a child OS process with:

    * `MIX_BUILD_PATH` set to `_build/test/cover`, so instrumented beams never
      mix with the ones in `_build/test/lib`
    * `ERL_COMPILER_OPTIONS` naming the `cover_transform` parse transform, and
      `ERL_LIBS` pointing at a copy of it, so every module the child compiles
      goes through it
    * the emulator flag `+JPcover line_counters`, so the VM counts
      `executable_line` probes natively (`+JPcover line` with
      `counts: false`, see below)

  A module is instrumented when its source file is under the project root,
  outside the build directory and the directories of dependencies, and
  isn't an `.exs` file. The child exits with the status of `mix test`, and
  so does this task.

  ## Threshold

  As with `mix test --cover`, when the total coverage is below
  `test_coverage: [summary: [threshold: n]]` (default 90), the task prints
  the coverage and the threshold and exits with status 3, also when tests
  failed. `summary: [branch_threshold: n]`, unset by default, does the same
  for the branch coverage. `summary: false` turns off the summary and the
  thresholds.

  ## Counts

  With `test_coverage: [counts: false]`, the child VM runs in `line`
  coverage mode instead of `line_counters`: each probe sets a byte instead
  of incrementing a counter that every process running the line shares,
  which slows CPU-bound code run by many processes at once. The reports
  show 1 for a covered line and 0 for a line that didn't run. The VM
  reports covered lines by line number only, so when a module has code
  from several files (`location: :keep`, EEx templates) and a line number
  ran in one of them, that line is covered in each of those files that has
  a probe on it. Branch arms are counted by counters of the module's own in
  this mode and also reported as 1 or 0. Switching the option recompiles
  the project's own apps, not its deps.

  ## Branch counters

  The VM counts a probe natively when it's the only probe of its module on
  its line number. Other branch probes count with counters of the module's
  own (`:counters`), unless the VM gives each probe on a line a counter of
  its own (https://github.com/erlang/otp/pull/12444), which this task checks
  before starting the tests. When the result of that check changes, the
  project's own apps are recompiled.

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
  `:ignore_modules`, `:counts`), as
  `mix test.coverage` does. In a partition, it exports the results of all
  children to the umbrella's output directory instead, for
  `mix cover.report` at the umbrella root.
  """

  # TODO: remove the child VM and separate build path once Mix lets a test_coverage tool declare compile-time instrumentation (design.md 7.2)

  @impl true
  def run(args) do
    config = Mix.Project.config()
    check_tool!(config)

    root = File.cwd!()
    opts = config[:test_coverage] || []
    # `counts: false` stores one byte per probe instead of a shared counter,
    # which CPU-bound code run by many processes at once contends on.
    mode = if Keyword.get(opts, :counts, true), do: "line_counters", else: "line"
    same_line = if same_line_counters?(), do: "1", else: "0"
    build = Path.join(Mix.Project.build_path(), "cover")
    libs = prepare_build(build, config, [mode, same_line])
    export = Mix.Project.umbrella?(config) && Path.join(build, "cover_export")

    if export do
      File.rm_rf!(export)
    end

    # Mix prunes ERL_LIBS from the code path before compiling, so the
    # transform is loaded when the VM starts.
    # TODO: remove once Mix lets a test_coverage tool set the coverage mode before compiling (design.md 7.2)
    {flag_args, flag_env} = erl_flags(["+JPcover", mode, "-s", "cover_transform", "config"])
    {executable, mix_args} = mix_command()

    env = [
      {"MIX_ENV", "test"},
      {"MIX_BUILD_PATH", build},
      {"ERL_COMPILER_OPTIONS", compiler_options()},
      {"ERL_LIBS", join_env(System.get_env("ERL_LIBS"), libs, path_separator())},
      {"COVER_ROOT", root},
      {"COVER_SAME_LINE_COUNTERS", same_line},
      {"COVER_EXCLUDE", Enum.join(excludes(build, config), path_separator())},
      {"COVER_EXPORT", export}
      | flag_env
    ]

    port =
      Port.open({:spawn_executable, executable}, [
        :nouse_stdio,
        :exit_status,
        :binary,
        args: flag_args ++ mix_args ++ ["test", "--cover" | args],
        env: Enum.map(env, fn {k, v} -> {String.to_charlist(k), env_value(v)} end),
        cd: root
      ])

    status = wait(port)

    if export do
      write_umbrella_report(export, config, args)
    end

    if status != 0 do
      exit({:shutdown, status})
    end
  end

  # On Windows the child's stdout is a pipe to the port even with
  # `:nouse_stdio`, so its output arrives as data, written as
  # `Mix.Shell.IO.cmd/2` writes a command's output.
  defp wait(port) do
    receive do
      {^port, {:data, data}} ->
        IO.write(data)
        wait(port)

      {^port, {:exit_status, status}} ->
        status
    end
  end

  defp env_value(false), do: false
  defp env_value(value), do: String.to_charlist(value)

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
    {parsed, _args, _invalid} =
      OptionParser.parse(args, switches: [partitions: :integer, export_coverage: :string])

    partitions = parsed[:partitions]
    partition = is_integer(partitions) and partitions > 1 and System.get_env("MIX_TEST_PARTITION")
    Keyword.get(opts, :export, parsed[:export_coverage] || partition)
  end

  # Whether the VM gives each `executable_line` on one line its own counter
  # (https://github.com/erlang/otp/pull/12444, unmerged, so it's checked by
  # behaviour). The module is the one `code_coverage_SUITE:same_line` tests:
  # `f(a) -> one(); f(b) -> two().` on one line, with probes 1 and 2.
  @same_line_module :cover_same_line_counters
  @compile {:no_warn_undefined, @same_line_module}

  @doc false
  def same_line_counters? do
    module = @same_line_module
    previous = :code.set_coverage_mode(:line_counters)

    result =
      try do
        line = fn line, id, call ->
          [{:executable_line, line, id}, {:call, line, {:atom, line, call}, []}]
        end

        forms = [
          {:attribute, 1, :module, module},
          {:attribute, 1, :export, [f: 1]},
          {:function, 1, :f, 1,
           [
             {:clause, 1, [{:atom, 1, :a}], [], line.(1, 1, :one)},
             {:clause, 1, [{:atom, 1, :b}], [], line.(1, 2, :two)}
           ]},
          {:function, 2, :one, 0, [{:clause, 2, [], [], [{:atom, 2, :one}]}]},
          {:function, 3, :two, 0, [{:clause, 3, [], [], [{:atom, 3, :two}]}]}
        ]

        {:ok, ^module, binary} = :compile.noenv_forms(forms, [:binary, :return_errors])
        {:module, ^module} = :code.load_binary(module, ~c"nofile", binary)
        module.f(:a)
        module.f(:a)
        module.f(:b)
        Enum.sort(:code.get_coverage(:cover_id_line, module))
      rescue
        error -> error
      after
        :code.set_coverage_mode(previous)
        :code.delete(module)
        :code.purge(module)
      end

    case result do
      [{1, 2}, {2, 1}] ->
        true

      [{1, 3}] ->
        false

      other ->
        Mix.raise(
          "mix cover could not check the VM's line counters, " <>
            "code:get_coverage(cover_id_line, M) returned: #{inspect(other)}"
        )
    end
  end

  # The transform is compiled into its own library directory, which the
  # child VM gets in ERL_LIBS, and copied into the build's lib directory,
  # which Mix passes as ERL_LIBS to rebar3 when it compiles Erlang deps.
  # Instrumented beams depend on Cover's version, the coverage mode and
  # whether the VM counts probes on one line separately (`inputs`), so the
  # project's own apps are recompiled when one of them changes.
  # TODO: remove once Elixir has a supported instrumentation hook (design.md 7.1)
  defp prepare_build(build, config, inputs) do
    libs = Path.join(build, "cover_transform")
    ebin = Path.join([libs, "cover_transform", "ebin"])
    build_ebin = Path.join([build, "lib", "cover_transform", "ebin"])
    stamp = Path.join(build, ".cover_stamp")
    source = Application.app_dir(:cover, "priv/cover_transform.erl")
    digest = digest(source, inputs)

    if File.read(stamp) != {:ok, digest} do
      for app <- project_apps(config), do: File.rm_rf!(Path.join([build, "lib", to_string(app)]))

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
    modules = Enum.map([Cover.Transform, Cover.Instrument], & &1.module_info(:md5))

    [File.read!(source), modules | inputs]
    |> :erlang.md5()
    |> Base.encode16(case: :lower)
  end

  # Dependencies outside the deps path (path dependencies inside the
  # project) are compiled as their own projects, without Cover on the code
  # path. Umbrella children are the project's own apps.
  defp excludes(build, config) do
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
    ours = {:parse_transform, :cover_transform}

    options =
      case System.get_env("ERL_COMPILER_OPTIONS") do
        nil -> [ours]
        "" -> [ours]
        existing -> List.wrap(parse_term(existing)) ++ [ours]
      end

    # Erlang term syntax, as compile:env_compiler_options/0 parses it.
    :io_lib.format(~c"~0p", [options]) |> IO.iodata_to_binary()
  end

  defp parse_term(string) do
    {:ok, tokens, _} = :erl_scan.string(String.to_charlist(string <> "."))
    {:ok, term} = :erl_parse.parse_term(tokens)
    term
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
        {flags, [{"ELIXIR_ERL_OPTIONS", false}, {"ERL_AFLAGS", aflags}]}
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
