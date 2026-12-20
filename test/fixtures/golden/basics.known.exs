# Lines of basics.ex where Cover differs from the annotations. When the
# parser doesn't record the positions of literals, a literal-only body is
# counted on the line of its clause (`def`, or the `if`/`||` that generated
# it), and a Kernel construct's arm whose body is a literal
# (`{:branch, line}`) is reported on the construct's line, where the oracle
# has the literal.
if Cover.TestHelpers.literal_positions?() do
  %{}
else
  %{
    11 => "literal else branch counted on the if line",
    31 => "literal right operand of || counted on the || line",
    46 => "literal body after a multi-line guard counted on the def line",
    49 => "literal body after a multi-line guard counted on the def line",
    {:branch, 8} => "literal else arm reported on the if line",
    {:branch, 30} => "literal right operand arm reported on the || line"
  }
end
