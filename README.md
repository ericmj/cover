# Cover

Line coverage for Elixir, placed from the expanded Elixir AST and counted by
the VM's native line counters. M0 prototype of
`coverage-research/design.md`; results and limitations are in
[NOTES.md](NOTES.md).

```elixir
# mix.exs
def project do
  [test_coverage: [tool: Cover], ...]
end

def cli do
  [preferred_envs: [cover: :test]]
end

defp deps do
  [{:cover, path: "...", only: :test, runtime: false}]
end
```

```console
mix cover [mix test arguments]
```

`mix cover` runs `mix test --cover` in a child VM that compiles the project
into `_build/cover_test` with Cover's parse transform, and writes a text
report per module to `cover/` in the format of `mix test --cover
--coverage-format text`.

`test_coverage: [tool: Cover, format: [:text, :html, :lcov]]` also writes an
HTML report and `cover/lcov.info`; `:format` takes one format or a list.
