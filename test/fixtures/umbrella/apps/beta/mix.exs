defmodule Beta.MixProject do
  use Mix.Project

  def project do
    [
      app: :beta,
      version: "0.1.0",
      build_path: "../../_build",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      deps: [
        {:alpha, in_umbrella: true},
        {:cover, path: System.fetch_env!("COVER_PATH"), only: :test, runtime: false}
      ],
      test_coverage: [tool: Cover],
      # Elixir before 1.19 loads every *_test.exs under the test/ directory
      # of this repo, fixtures included; this name keeps them out.
      test_pattern: "*_tests.exs",
      test_load_filters: [&String.ends_with?(&1, "_tests.exs")]
    ]
  end
end
