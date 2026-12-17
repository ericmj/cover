defmodule Sample do
  def classify(x) do
    if x > 0 do
      :positive
    else
      negative(x)
    end
  end

  defp negative(0), do: :zero
  defp negative(_), do: :negative

  def unused do
    :never
  end
end

defprotocol Sample.Size do
  def size(term)
end

defimpl Sample.Size, for: List do
  def size(list) do
    length(list)
  end
end

defmodule Sample.Server do
  use GenServer

  def init(state) do
    {:ok, state}
  end
end
