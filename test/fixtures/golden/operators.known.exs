# Lines of operators.ex where Cover differs from the annotations: literal
# bodies are counted on the line of the `if` that generated their clause.
# Branch points of Kernel constructs (`{:branch, line}`) have no position for
# their arms in the expanded AST, so Cover reports the arms on the
# construct's line, where the oracle has the arm's body or operand.
# TODO: remove once Elixir records positions for keywords and operands (design.md 7.3)
%{
  14 => "literal do body counted on the if line",
  16 => "literal else body counted on the if line",
  {:branch, 7} => "if arms reported on the if line",
  {:branch, 13} => "if arms reported on the if line",
  {:branch, 22} => "&& arms reported on the && line",
  {:branch, 24} => "&& arms reported on the && line"
}
