# Lines of operators.ex where Cover differs from the annotations: literal
# bodies are counted on the line of the `if` that generated their clause.
# TODO: remove once Elixir records positions for keywords and operands (design.md 7.3)
%{
  14 => "literal do body counted on the if line",
  16 => "literal else body counted on the if line"
}
