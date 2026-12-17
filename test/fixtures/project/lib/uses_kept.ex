defmodule Sample.UsesKept do
  use Sample.Kept

  def own, do: kept(1)
end
