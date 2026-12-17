# Lines of basics.ex where Cover differs from the annotations. Literals carry
# no position in the expanded AST, so a literal-only body is counted on the
# line of its clause (`->`, `def`, or the `if`/`||` that generated it).
# TODO: remove once Elixir records positions for keywords and operands (design.md 7.3)
%{
  11 => "literal else branch counted on the if line",
  31 => "literal right operand of || counted on the || line",
  46 => "literal body after a multi-line guard counted on the def line",
  49 => "literal body after a multi-line guard counted on the def line"
}
