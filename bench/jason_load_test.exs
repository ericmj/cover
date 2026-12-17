# Copied into the Jason project by bench/jason.sh. The document is the first
# 300 packages (sorted by name) of hex_solver's test/fixtures/registry.json,
# re-encoded with Jason.encode!/1, as in coverage-research's
# bench/contention/jason_load.exs. Appends "rep,processes,microseconds" rows
# to $JASON_OUT.
defmodule LoadTest do
  use ExUnit.Case

  @processes 18
  @iterations 50

  @tag timeout: :infinity
  test "decodes and encodes in many processes at once" do
    doc =
      System.fetch_env!("JASON_DOCUMENT")
      |> File.read!()
      |> Jason.decode!()
      |> Enum.sort()
      |> Enum.take(300)
      |> Map.new()
      |> Jason.encode!()

    _ = run(doc, 1)
    reps = String.to_integer(System.get_env("JASON_REPS", "3"))
    rows = for rep <- 1..reps, do: "#{rep},#{@processes},#{run(doc, @processes)}\n"

    if out = System.get_env("JASON_OUT") do
      File.write!(out, rows, [:append])
    end
  end

  defp run(doc, n) do
    parent = self()

    pids =
      for _ <- 1..n do
        spawn_link(fn ->
          receive do: (:go -> :ok)

          for _ <- 1..@iterations do
            doc |> Jason.decode!() |> Jason.encode!()
          end

          send(parent, {:done, self()})
        end)
      end

    :erlang.garbage_collect()
    t0 = System.monotonic_time(:microsecond)
    Enum.each(pids, &send(&1, :go))
    Enum.each(pids, fn pid -> receive do: ({:done, ^pid} -> :ok) end)
    System.monotonic_time(:microsecond) - t0
  end
end
