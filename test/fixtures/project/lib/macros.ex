defmodule Sample.Macros do
  defmacro double(x) do
    quote do: unquote(x) * 2
  end
end

defmodule Sample.LocalMacros do
  defmacro triple(x) do
    tripled = quote(do: unquote(x) * 3)
    if is_integer(x), do: x * 3, else: tripled
  end

  defmacrop halve(x) do
    quote do: div(unquote(x), 2)
  end

  def sixfold(x), do: triple(x) * 2
  def half(x), do: halve(x)
end

defmodule Sample.UsesMacros do
  require Sample.Macros
  require Sample.LocalMacros

  def quadruple(x), do: Sample.Macros.double(Sample.Macros.double(x))
  def triple(x), do: Sample.LocalMacros.triple(x)
end
