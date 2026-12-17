defmodule Sample.UsesKept do
  use Sample.Kept

  def handle(_other), do: :unknown

  def own, do: kept(1)
end
