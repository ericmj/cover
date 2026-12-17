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
      test_coverage: [tool: Cover]
    ]
  end
end
