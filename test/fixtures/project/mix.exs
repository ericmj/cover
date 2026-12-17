defmodule Sample.MixProject do
  use Mix.Project

  def project do
    [
      app: :sample,
      version: "0.1.0",
      deps: [
        {:cover, path: System.fetch_env!("COVER_PATH"), only: :test, runtime: false},
        # Compiled by rebar3 in its own OS process, which inherits
        # ERL_COMPILER_OPTIONS from mix cover.
        {:erl_dep, path: "erl_dep", manager: :rebar3}
      ],
      # Tests that check the threshold set their own.
      test_coverage: [tool: Cover, summary: [threshold: 0]],
      # Test files end in _tests.exs, so Cover's own mix test, which loads
      # every *_test.exs under test/ on Elixir before 1.19, skips them.
      test_pattern: "*_tests.exs",
      test_load_filters: [&String.ends_with?(&1, "_tests.exs")]
    ]
  end

  def cli, do: [preferred_envs: [cover: :test, "cover.report": :test]]
end
