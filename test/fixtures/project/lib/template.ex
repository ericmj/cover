defmodule Sample.Template do
  require EEx
  EEx.function_from_file(:def, :render, Path.join(__DIR__, "template.eex"), [:items])
end
