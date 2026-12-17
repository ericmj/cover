defmodule Alpha do
  def double(x) do
    x * 2
  end

  def unused do
    :unused
  end
end

defprotocol Alpha.Shape do
  def area(shape)
end
