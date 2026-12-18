# Modules loaded from here on get native line counters for executable_line.
:code.set_coverage_mode(:line_counters)
:line_counters = :code.get_coverage_mode()
Cover.TestHelpers.setup_transform()
# The HTML report highlights source with makeup_elixir when it's loaded.
ExUnit.start(exclude: [makeup: not Code.ensure_loaded?(Makeup.Lexers.ElixirLexer)])
