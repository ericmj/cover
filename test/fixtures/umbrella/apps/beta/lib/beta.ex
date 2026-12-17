defmodule Beta do
  def quadruple(x) do
    Alpha.double(Alpha.double(x))
  end
end

defimpl Alpha.Shape, for: Integer do
  def area(x), do: x * x
end
