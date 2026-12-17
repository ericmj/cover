# Golden fixture for multi-line && and ||, from
# coverage-research/verification/generative/minimal_repro.ex and the
# generative test. A line holding an operator counts each time the operator
# runs, so `end || id(x)` counts although id(x) doesn't run.
defmodule Golden.Operators do
  def g(x) do
    if x do # cov: 2
      x # cov: 2
    end && id(x) # cov: 2 2
  end

  def h(x) do
    if x == 1 do # cov: 1
      :a # cov: 1
    else
      nil # cov: 0
    end || id(x) # cov: 1 0
  end

  def chain(x, y) do
    Enum.map([x], fn v -> v end) # cov: 2 2
    |> hd() && # cov: 2 2
      Enum.map([y], fn v -> v end) # cov: 1 1
      |> hd() && # cov: 1 2
      id(y) # cov: 0
  end

  defp id(v), do: v # cov: 2
end

defmodule Golden.OperatorsCalls do
  def run do
    Golden.Operators.g(1)
    Golden.Operators.g(2)
    Golden.Operators.h(1)
    Golden.Operators.chain(1, nil)
    Golden.Operators.chain(nil, 1)
    :ok
  end
end
