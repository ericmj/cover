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
      test_coverage: [tool: Cover]
    ]
  end

  def cli, do: [preferred_envs: [cover: :test]]
end
