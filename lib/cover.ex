defmodule Cover do
  @moduledoc """
  Line coverage for Elixir, placed from the expanded Elixir AST and counted
  by the VM's native line counters.

  Add Cover as the test coverage tool and run the suite with `mix cover`:

      def project do
        [test_coverage: [tool: Cover], ...]
      end

      def cli do
        [preferred_envs: [cover: :test]]
      end

  `mix test --cover` can't drive Cover, because the modules have to be
  compiled with instrumentation before the VM loads them. See `Mix.Tasks.Cover`.
  """

  @doc false
  # Called by `mix test --cover` through `test_coverage: [tool: Cover]`.
  def start(compile_path, opts) do
    if :code.get_coverage_mode() != :line_counters do
      Mix.raise(
        "Cover needs the VM to run in line_counters coverage mode. " <>
          "Run the tests with \"mix cover\" instead of \"mix test --cover\""
      )
    end

    consolidation_path = Mix.Project.consolidation_path()

    # Counts from compiling (macros, module attributes, module bodies) depend
    # on which files this run recompiled, so only the test run is reported.
    Cover.Collect.reset(compile_path, consolidation_path)

    # In an umbrella, `mix cover` sets COVER_EXPORT and writes one report for
    # all children once their tests have run.
    case System.get_env("COVER_EXPORT") do
      nil ->
        fn ->
          Mix.shell().info("\nGenerating cover results ...\n")
          results = Cover.Collect.collect(compile_path, consolidation_path)
          Cover.Report.write(results, opts)
        end

      dir ->
        fn ->
          results = Cover.Collect.collect(compile_path, consolidation_path)
          path = Path.join(dir, "#{Mix.Project.config()[:app]}.etf")
          Cover.Report.export(results, opts, path)
        end
    end
  end
end
