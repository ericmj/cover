defmodule Cover.Load do
  @moduledoc false

  @doc """
  Instruments the modules whose beams are in `compile_path` (a protocol's
  from `consolidation_path` when it was consolidated, as Mix loads it) and
  loads them in coverage `mode`, before the tests start. The beams on disk
  don't change.

  Elixir modules are instrumented from the `elixir_v1` debug info in their
  beams, Erlang modules from their abstract code. A module is instrumented
  when its source file passes `included`. The VM counts `executable_line`
  only in modules loaded after `:code.set_coverage_mode/1` set a line mode,
  so a module that's already loaded is loaded again.
  """
  def start(compile_path, consolidation_path, mode, included) do
    if :code.set_coverage_mode(mode) == :not_supported do
      Mix.raise("Cover needs a runtime system with coverage support (the JIT)")
    end

    beams = Cover.Collect.beams(compile_path, consolidation_path)

    instrumented =
      beams
      |> Task.async_stream(fn {_module, beam} -> instrument(beam, included) end,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.flat_map(fn
        {:ok, {:ok, module, binary, table}} -> [{module, binary, table}]
        {:ok, :skip} -> []
      end)

    tables =
      for {module, binary, table} <- instrumented, into: %{} do
        table = Cover.Collect.table_map(table)

        # Before loading, so `@on_load` functions are counted.
        Cover.Collect.reset_own(module, table, true)
        :code.purge(module)
        _ = :code.load_binary(module, String.to_charlist(Map.fetch!(beams, module)), binary)
        {module, table}
      end

    Cover.Collect.put_tables(tables)
  end

  defp instrument(beam, included) do
    case Cover.Transform.elixir_beam(beam, included) do
      :skip -> Cover.Transform.erlang_beam(beam, included)
      result -> result
    end
  end
end
