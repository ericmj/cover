defmodule Cover.MixProject do
  use Mix.Project

  def project do
    [
      app: :cover,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      test_ignore_filters: [&String.starts_with?(&1, "test/fixtures/")],
      deps: []
    ]
  end

  def application do
    [extra_applications: [:mix]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
