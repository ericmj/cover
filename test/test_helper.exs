# Modules loaded from here on get native line counters for executable_line.
:code.set_coverage_mode(:line_counters)
:line_counters = :code.get_coverage_mode()
Cover.TestHelpers.setup_transform()
ExUnit.start()
