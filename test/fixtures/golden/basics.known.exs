# Lines of basics.ex where Cover differs from the annotations. Literals carry
# no position in the expanded AST, so a literal-only body that the `if`/`||`
# generated a clause for is counted on the line of that clause.
# A Kernel construct's arm whose body is a literal (`{:branch, line}`) is
# reported on the construct's line, where the oracle has the literal.
# When Kernel gives its case the column of the call, the written call gives
# the line the literal starts on, and Cover agrees with the annotations.
if Cover.TestHelpers.call_columns?() do
  %{}
else
  %{
    11 => "literal else branch counted on the if line",
    31 => "literal right operand of || counted on the || line",
    {:branch, 8} => "literal else arm reported on the if line",
    {:branch, 30} => "literal right operand arm reported on the || line"
  }
end
