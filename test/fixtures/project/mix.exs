defmodule Sample.MixProject do
  use Mix.Project

  def project do
    [
      app: :sample,
      version: "0.1.0",
      deps: [{:cover, path: System.fetch_env!("COVER_PATH"), only: :test, runtime: false}],
      test_coverage: [tool: Cover]
    ]
  end

  def cli, do: [preferred_envs: [cover: :test]]
end
