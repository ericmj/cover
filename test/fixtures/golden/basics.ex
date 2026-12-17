# Golden fixture, ported from coverage-research/verification/golden/fixture.ex.
# `# cov: N` is the number of times the region that starts on that line ran
# for the calls in Golden.BasicsCalls.run/0. Several regions on one line are
# listed in column order, as in `# cov: 1 0`. A line without an annotation has
# no region.
defmodule Golden.Basics do
  def branch(x) do
    if x do # cov: 2
      do_this() # cov: 2
    else
      :default # cov: 0
    end
  end

  def kase(x) do
    case x do # cov: 1
      1 -> :one # cov: 0
      _ -> other() # cov: 1
    end
  end

  def pipe(s) do
    s # cov: 1
    |> String.trim() # cov: 1
    |> String.upcase() # cov: 0
    |> String.reverse() # cov: 0
  end

  def orelse(x) do
    x || # cov: 1
      :fallback # cov: 0
  end

  def oneline(x) do
    x || other() # cov: 1 0
  end

  def withy(x) do
    with {:ok, v} <- x do # cov: 1
      v # cov: 1
    else
      _ -> :error # cov: 0
    end
  end

  def guarded(x)
      when is_integer(x) and
             x > 0 do
    :pos # cov: 1
  end

  def guarded(_x), do: :other # cov: 0

  def mapper(list) do
    Enum.map(list, fn # cov: 1
      0 -> :zero # cov: 1
      n -> n # cov: 2
    end)
  end

  defp do_this, do: :this # cov: 2
  defp other, do: :other # cov: 1
end

defmodule Golden.BasicsCalls do
  def run do
    Golden.Basics.branch(true)
    Golden.Basics.branch(true)
    Golden.Basics.kase(2)

    try do
      Golden.Basics.pipe(Process.get(:unset))
    rescue
      _ -> :raised
    end

    Golden.Basics.orelse(1)
    Golden.Basics.oneline(1)
    Golden.Basics.withy({:ok, 1})
    Golden.Basics.guarded(5)
    Golden.Basics.mapper([0, 1, 2])
    :ok
  end
end
