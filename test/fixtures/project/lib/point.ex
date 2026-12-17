defmodule Sample.Point do
  defstruct x: 0, y: 0

  def new(x) do
    %Sample.Point{x: x}
  end
end
