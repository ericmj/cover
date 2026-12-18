# Golden fixture for branch points (design-m2.md 1). `# br:` annotations list
# the arm counts of each point that starts on the line, in the order the
# constructs start (outer first), and must agree with the AST oracle.
# `# br <1.20: none` says the line has no points before Elixir 1.20.
defmodule Golden.Branches do
  def cases(x) do
    case x do # br: [1 1 2] # cov: 4
      {:ok, value} when value > 0 -> value # cov: 1
      {:ok, _} -> 0 # cov: 1
      _ -> nil # cov: 2
    end
  end

  def clauses(:a), do: id(:a) # br: [1 2 0] # cov: 1
  def clauses(other) when is_integer(other), do: id(other) # cov: 2
  def clauses(_), do: nil # cov: 0

  def one_line_if(x), do: if(x, do: id(1), else: id(2)) # br: [1 2] # cov: 3 1 2

  def if_without_else(x) do
    if x do # br: [1 1] # cov: 2
      id(x) # cov: 1
    end
  end

  def negated(x) do
    unless x do # br: [0 1] # cov: 1
      id(x) # cov: 1
    else
      id(:else) # cov: 0
    end
  end

  def andalso(x), do: x && id(x) # br: [1 2] # cov: 3 1
  def orelse(x), do: x || id(:default) # br: [1 0] # cov: 1 1

  def boolean_and(x), do: x and id(true) # br: [1 1] # cov: 2 1
  def boolean_or(x), do: x or id(false) # br: [1 0] # cov: 1 1

  def not_a_point(x), do: !x # cov: 1

  def literal_if(x), do: if(x, do: true, else: false) # br: [1 1] # br <1.20: none # cov: 2 1 1
  def literal_unless(x), do: unless(x, do: false, else: true) # br: [1 1] # br <1.20: none # cov: 2 1 1

  def conds(x) do
    cond do # br: [1 1 1] # cov: 3
      x == 1 -> id(:one) # cov: 1 # line: 3
      x == 2 -> id(:two) # cov: 1 # line: 2
      true -> id(:other) # cov: 1
    end
  end

  def conds_without_true(x) do
    cond do # br: [1 1 1] # cov: 3
      x == 1 -> id(:one) # cov: 1 # line: 3
      x -> id(:truthy) # cov: 1 # line: 2
    end
  end

  def withs(x) do
    with {:ok, a} <- x, # br: [2 1] # cov: 3
         b <- id(a), # line: 2
         {:ok, c} when c > 0 <- id(b) do # br: [1 1] # line: 2
      c # cov: 1
    end
  end

  def withs_else(x) do
    with {:ok, a} <- x, # br: [1 1] [2 1] # cov: 3
         true <- is_integer(a) do # br: [1 1] # line: 2
      a # cov: 1
    else
      :error -> id(:error) # cov: 1
      _ -> id(:other) # cov: 1
    end
  end

  def receiver do
    receive do # br: [1 1] # cov: 2
      {:msg, value} -> id(value) # cov: 1
    after
      0 -> id(:timeout) # cov: 1
    end
  end

  def selector do
    receive do # br: [1 1] # cov: 2
      {:left, value} -> id(value) # cov: 1
      {:right, value} -> id(value) # cov: 1
    end
  end

  def rescuer(x) do
    try do # br: [2 1 1] # cov: 4
      check(x) # cov: 4
    rescue
      ArgumentError -> id(:rescued) # cov: 1
    catch
      :thrown -> id(:caught) # cov: 1
    end
  end

  def try_else(x) do
    try do # br: [2 0] # cov: 2
      id(x) # cov: 2
    catch
      :never -> id(:never) # cov: 0
    else
      1 -> id(:one) # br: [1 1] # cov: 1
      _ -> id(:other) # cov: 1
    end
  end

  def anonymous(x) do
    f = fn # br: [1 2] # cov: 3
      :a -> id(1) # cov: 1
      _ -> id(2) # cov: 2
    end

    f.(x) # cov: 3
  end

  defp check(:throw), do: throw(:thrown) # br: [1 2 1] # cov: 1
  defp check(x) when is_integer(x), do: x # cov: 2
  defp check(_), do: raise(ArgumentError) # cov: 1

  defp id(x), do: x # cov: 36
end

defmodule Golden.BranchesCalls do
  def run do
    alias Golden.Branches, as: B
    B.cases({:ok, 1})
    B.cases({:ok, 0})
    B.cases(:error)
    B.cases(:error)
    B.clauses(:a)
    B.clauses(1)
    B.clauses(1)
    B.one_line_if(true)
    B.one_line_if(nil)
    B.one_line_if(nil)
    B.if_without_else(1)
    B.if_without_else(nil)
    B.negated(nil)
    B.andalso(1)
    B.andalso(nil)
    B.andalso(false)
    B.orelse(nil)
    B.boolean_and(true)
    B.boolean_and(false)
    B.boolean_or(false)
    B.not_a_point(1)
    B.literal_if(1)
    B.literal_if(nil)
    B.literal_unless(1)
    B.literal_unless(nil)
    B.conds(1)
    B.conds(2)
    B.conds(3)
    B.conds_without_true(1)
    B.conds_without_true(2)

    try do
      B.conds_without_true(nil)
    rescue
      CondClauseError -> :ok
    end

    B.withs({:ok, {:ok, 1}})
    B.withs({:ok, {:ok, 0}})
    B.withs(:error)
    B.withs_else({:ok, 1})
    B.withs_else({:ok, :a})
    B.withs_else(:error)
    send(self(), {:msg, 1})
    B.receiver()
    B.receiver()
    send(self(), {:left, 1})
    B.selector()
    send(self(), {:right, 2})
    B.selector()
    B.rescuer(1)
    B.rescuer(:raise)
    B.rescuer(:throw)
    B.rescuer(2)
    B.try_else(1)
    B.try_else(2)
    B.anonymous(:a)
    B.anonymous(:b)
    B.anonymous(:c)
    :ok
  end
end
