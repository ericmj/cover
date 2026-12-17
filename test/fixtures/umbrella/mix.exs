defmodule Umbrella.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "0.1.0",
      deps: [],
      # Tests that check the threshold set their own.
      test_coverage: [summary: [threshold: 0]]
    ]
  end

  def cli, do: [preferred_envs: [cover: :test, "cover.report": :test]]
end
