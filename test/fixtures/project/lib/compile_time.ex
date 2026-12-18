defmodule Sample.Helper do
  def double(x) do
    x * 2
  end
end

defmodule Sample.Constants do
  @value Sample.Helper.double(21)
  @one :sample_erl.one()
  def value, do: @value
  def one, do: @one
end
