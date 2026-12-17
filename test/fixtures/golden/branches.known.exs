# Lines of branches.ex where Cover differs from the oracle. Kernel's `if` and
# `unless` have no position for their arms in the expanded AST, so Cover
# reports the arms on the construct's line, where the oracle has the line of
# the arm's body.
# TODO: remove once Elixir records positions for keywords and operands (design.md 7.3)
%{
  {:branch, 20} => "if arms reported on the if line",
  {:branch, 26} => "unless arms reported on the unless line"
}
