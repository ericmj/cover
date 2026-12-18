# Lines of basics.ex where Cover differs from the annotations. Literals carry
# no position in the expanded AST, so a literal-only body is counted on the
# line of its clause (`->`, `def`, or the `if`/`||` that generated it).
# A Kernel construct's arm whose body is a literal (`{:branch, line}`) is
# reported on the construct's line, where the oracle has the literal.
# TODO: remove once Elixir records positions for keywords and operands (design.md 7.3)
%{
  11 => "literal else branch counted on the if line",
  31 => "literal right operand of || counted on the || line",
  46 => "literal body after a multi-line guard counted on the def line",
  49 => "literal body after a multi-line guard counted on the def line",
  {:branch, 8} => "literal else arm reported on the if line",
  {:branch, 30} => "literal right operand arm reported on the || line"
}
