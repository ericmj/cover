# Lines of operators.ex where Cover differs from the annotations. When the
# parser doesn't record the positions of literals, literal bodies are counted
# on the line of the `if` that generated their clause, and a Kernel
# construct's arm whose body is a literal (`{:branch, line}`) is reported on
# the construct's line, where the oracle has the literal.
if Cover.TestHelpers.literal_positions?() do
  %{}
else
  %{
    14 => "literal do body counted on the if line",
    16 => "literal else body counted on the if line",
    {:branch, 13} => "literal if arms reported on the if line"
  }
end
