# Golden fixture for the constructs in design.md 3.2. `# cov:` annotations are
# region counts as in basics.ex and must agree with the AST oracle. `# line: N`
# is the line count Cover reports where line-level counting deliberately
# differs from the line's first region (for example a `cond` condition is
# counted each time it is evaluated, the oracle counts the clause body).
defmodule Golden.Constructs do
  def conds(x) do
    cond do # cov: 3
      x == 1 -> :one # cov: 1 # line: 3
      x == 2 -> # line: 2
        two() # cov: 1
      true ->
        :other # cov: 1
    end
  end

  def comprehension(list) do
    for x <- list, # cov: 1
        x > 1 do # cov: 3
      x * 2 # cov: 2
    end
  end

  def reducer(list) do
    for x <- list, reduce: 0 do # cov: 1
      acc ->
        acc + x # cov: 2
    end
  end

  def rescuer(x) do
    try do # cov: 3
      check(x) # cov: 3
    rescue
      ArgumentError ->
        :rescued # cov: 1
    catch
      :thrown ->
        :caught # cov: 1
    else
      value ->
        {:ok, value} # cov: 1
    after
      Process.put(:after, true) # cov: 3
    end
  end

  def receiver(timeout) do
    receive do # cov: 2
      {:msg, value} ->
        value # cov: 1
    after
      timeout ->
        :timeout # cov: 1
    end
  end

  def multi_with(x) do
    with {:ok, a} <- x, # cov: 3
         {:ok, b} <- fetch(a) do # line: 2
      a + b # cov: 1
    else
      :error ->
        :error # cov: 2
      {:error, reason} ->
        reason # cov: 0
    end
  end

  def negated(x) do
    unless x do # cov: 2
      two() # cov: 1
    end
  end

  def andalso(x) do
    x && # cov: 2
      two() # cov: 1
  end

  def args(x) do
    Map.put( # cov: 1
      %{},
      fetch(x), # cov: 1
      two() # cov: 1
    )
  end

  def defaults(a, b \\ 2) do
    a + b # cov: 2
  end

  def anonymous(f, x) do
    f.(x) # cov: 1
  end

  defp two, do: 2 # cov: 4

  defp check(:throw), do: throw(:thrown) # cov: 1
  defp check(x) when is_integer(x), do: x # cov: 1
  defp check(_), do: raise(ArgumentError) # cov: 1

  defp fetch(0), do: :error # cov: 1
  defp fetch(a), do: {:ok, a} # cov: 2

  def variables(cond, case) do
    cond + case # cov: 1
  end

  def inlining(x) do
    a = inlined(x) # cov: 1
    b = inlined(a) # cov: 1
    a + b # cov: 1
  end

  @compile {:inline, inlined: 1}
  defp inlined(x) do
    x + 1 # cov: 2
  end
end

defmodule Golden.OnLoad do
  @on_load :load

  def load, do: :persistent_term.put(Golden.OnLoad, :loaded) # cov: 1
end

defmodule Golden.Overridden do
  def value(x), do: x # cov: 1
  defoverridable value: 1

  def value(x), do: super(x) # cov: 1
end

defmodule Golden.ConstructsCalls do
  def run do
    alias Golden.Constructs, as: C
    C.conds(1)
    C.conds(2)
    C.conds(3)
    C.comprehension([1, 2, 3])
    C.reducer([1, 2])
    C.rescuer(1)
    C.rescuer(:bad)
    C.rescuer(:throw)
    send(self(), {:msg, 1})
    C.receiver(0)
    C.receiver(0)
    C.multi_with({:ok, 1})
    C.multi_with({:ok, 0})
    C.multi_with(:error)
    C.negated(false)
    C.negated(true)
    C.andalso(true)
    C.andalso(nil)
    C.args(1)
    C.defaults(1)
    C.defaults(1, 3)
    C.anonymous(&Function.identity/1, 1)
    C.variables(1, 2)
    C.inlining(1)
    Golden.Overridden.value(1)
    :ok
  end
end
