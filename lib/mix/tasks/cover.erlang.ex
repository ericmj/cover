defmodule Mix.Tasks.Cover.Erlang do
  @moduledoc false

  # Run by `mix cover --compile-time` in its child VM before `mix test`. Instruments the
  # project's Erlang modules once compile.erlang compiled them, before
  # compile.elixir runs, so the calls Elixir code makes to them while it
  # compiles run instrumented code. The hook is kept by the project that runs
  # this task, so an umbrella's children, which Mix compiles in projects of
  # their own, don't get it, and Cover.start/2 instruments their modules.

  use Mix.Task

  @impl true
  def run(_args) do
    Mix.Task.Compiler.after_compiler(:erlang, fn
      {:error, _diagnostics} = result ->
        result

      result ->
        Cover.Transform.erlang_beams(Mix.Project.compile_path())
        result
    end)
  end
end
