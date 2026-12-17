# Lines of constructs.ex where Cover differs from the annotations. A literal
# body has no position in the expanded AST, so it is counted on its clause's
# `->` line, which has no region of its own.
# Branch points of Kernel constructs (`{:branch, line}`) have no position for
# their arms in the expanded AST, so Cover reports the arms on the
# construct's line, where the oracle has the arm's body or operand.
# TODO: remove once Elixir records positions for keywords and operands (design.md 7.3)
%{
  12 => "literal cond body counted on its condition line",
  13 => "literal cond body counted on its condition line",
  35 => "literal rescue body counted on the -> line",
  36 => "literal rescue body counted on the -> line",
  38 => "literal catch body counted on the -> line",
  39 => "literal catch body counted on the -> line",
  53 => "literal after body counted on the -> line",
  54 => "literal after body counted on the -> line",
  63 => "literal with else body counted on the -> line",
  64 => "literal with else body counted on the -> line",
  {:branch, 71} => "unless arms reported on the unless line",
  {:branch, 77} => "&& arms reported on the && line"
}
