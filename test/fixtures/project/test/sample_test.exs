defmodule SampleTest do
  use ExUnit.Case

  test "classifies" do
    assert Sample.classify(1) == :positive
    assert Sample.classify(0) == :zero
    assert Sample.Size.size([1, 2]) == 2
    assert {:ok, _} = GenServer.start_link(Sample.Server, :state)
  end

  @tag :fail
  test "fails" do
    assert Sample.classify(-1) == :zero
  end
end
