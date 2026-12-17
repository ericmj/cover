defmodule Cover.MixProject do
  use Mix.Project

  def project do
    [
      app: :cover,
      version: "0.1.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      test_load_filters: [&(String.ends_with?(&1, "_test.exs") and not fixture?(&1))],
      test_ignore_filters: [&fixture?/1],
      deps: []
    ]
  end

  def application do
    [extra_applications: [:mix]]
  end

  defp fixture?(path), do: String.starts_with?(path, "test/fixtures/")

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
