defmodule Cover.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/ericmj/cover"

  def project do
    [
      app: :cover,
      version: @version,
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      test_load_filters: [&(String.ends_with?(&1, "_test.exs") and not fixture?(&1))],
      test_ignore_filters: [&fixture?/1],
      deps: deps(),
      name: "Cover",
      source_url: @source_url,
      docs: docs(),
      description: description(),
      package: package()
    ]
  end

  def application do
    [extra_applications: [:mix]]
  end

  defp deps do
    [
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:makeup_elixir, "~> 1.0", optional: true}
    ]
  end

  defp description do
    "Line and branch coverage for Elixir tests, placed from the expanded " <>
      "Elixir AST and counted by the VM's native line counters."
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url},
      files: ["lib", "priv", "mix.exs", "README.md", "LICENSE", "CHANGELOG.md"]
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md", "CHANGELOG.md", "LICENSE"]
    ]
  end

  defp fixture?(path), do: String.starts_with?(path, "test/fixtures/")

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
