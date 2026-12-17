defmodule Sample.Macros do
  defmacro double(x) do
    quote do: unquote(x) * 2
  end
end

defmodule Sample.UsesMacros do
  require Sample.Macros

  def quadruple(x), do: Sample.Macros.double(Sample.Macros.double(x))
end
