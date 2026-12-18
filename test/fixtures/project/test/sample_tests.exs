defmodule SampleTest do
  use ExUnit.Case

  test "classifies" do
    assert Sample.classify(1) == :positive
    assert Sample.classify(0) == :zero
    assert Sample.Size.size([1, 2]) == 2
    assert :erl_dep.double(2) == 4
    assert :sample_erl.sign(1) == :positive
    assert :sample_erl.sign(0) == :zero
    assert {:ok, _} = GenServer.start_link(Sample.Server, :state)
    assert Sample.UsesKept.own() == 2
    assert Sample.Template.render([1, 2]) =~ "2"
    IO.puts("output: café")
  end

  @tag :fail
  test "fails" do
    assert Sample.classify(-1) == :zero
  end
end
