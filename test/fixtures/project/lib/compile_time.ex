defmodule Sample.Helper do
  def double(x) do
    x * 2
  end
end

defmodule Sample.Constants do
  @value Sample.Helper.double(21)
  def value, do: @value
end
