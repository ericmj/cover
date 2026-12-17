defmodule BetaTest do
  use ExUnit.Case

  # Calls into alpha don't count for alpha's coverage, as in mix test --cover.
  test "quadruples" do
    assert Beta.quadruple(1) == 4
    assert Alpha.unused() == :unused
    assert Alpha.Shape.area(3) == 9
  end
end
