defmodule Sample.NoDebugInfo do
  @compile {:debug_info, false}

  def value do
    :value
  end
end
