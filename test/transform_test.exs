defmodule Cover.TransformTest do
  use ExUnit.Case, async: true

  import Cover.TestHelpers

  # Modules are compiled in the test VM with the transform, which instruments
  # the files under instrumented_root/0.

  test "adds the probe table and a counter for each probe" do
    kept_file = instrumented_path("kept_#{System.unique_integer([:positive])}.ex")
    own_file = instrumented_path("own_#{System.unique_integer([:positive])}.ex")
    kept = name("Kept")
    own = name("Own")

    compile(
      """
      defmodule #{inspect(kept)} do
        defmacro __using__(_opts) do
          quote location: :keep do
            def kept(x) do
              x + 1
            end
          end
        end
      end
      """,
      kept_file
    )

    compile(
      """
      defmodule #{inspect(own)} do
        use #{inspect(kept)}
      end
      """,
      own_file
    )

    # The module's own file comes first, also without probes, and each
    # line probe is {:line, file index, line}.
    assert [{2, {^own_file, ^kept_file}, {{:line, 2, 5}}, [], 0, _hash}] =
             own.module_info(:attributes)[Cover.Transform.attribute()]

    # Each probe became an executable_line counted under its id.
    assert own.kept(1) == 2
    assert :code.get_coverage(:cover_id_line, own) == [{1, 1}]
  end

  test "doesn't instrument clauses from files outside the root" do
    # As code that `use GenServer` injects from GenServer's file.
    outside = name("Outside")
    own = name("Own")

    compile(
      """
      defmodule #{inspect(outside)} do
        defmacro __using__(_opts) do
          quote location: :keep do
            def injected, do: :injected
          end
        end
      end
      """,
      Path.join(System.tmp_dir!(), "cover_transform_outside.ex")
    )

    file = instrumented_path("#{inspect(own)}.ex")

    compile(
      """
      defmodule #{inspect(own)} do
        use #{inspect(outside)}
        def own, do: injected()
      end
      """,
      file
    )

    assert [{2, {^file}, {{:line, 1, 3}}, [], 0, _hash}] =
             own.module_info(:attributes)[Cover.Transform.attribute()]
  end

  test "doesn't instrument unreachable private functions" do
    # Elixir drops them from the module's forms, so their probes would be
    # missing after translation.
    own = name("Own")
    file = instrumented_path("#{inspect(own)}.ex")

    compile(
      """
      defmodule #{inspect(own)} do
        def used, do: :used

        defp unreachable do
          :unreachable
        end
      end
      """,
      file
    )

    assert [{2, {^file}, {{:line, 1, 2}}, [], 0, _hash}] =
             own.module_info(:attributes)[Cover.Transform.attribute()]
  end

  test "adds an empty probe table to a module without probes" do
    own = name("Own")
    file = instrumented_path("#{inspect(own)}.ex")

    compile(
      """
      defmodule #{inspect(own)} do
        defmacro double(x), do: quote(do: unquote(x) * 2)
      end
      """,
      file
    )

    assert [{2, {^file}, {}, [], 0, _hash}] =
             own.module_info(:attributes)[Cover.Transform.attribute()]
  end

  defp name(suffix),
    do: Module.concat(__MODULE__, "#{suffix}#{System.unique_integer([:positive])}")

  defp compile(source, file) do
    {modules, _diagnostics} = Code.with_diagnostics(fn -> compile_string(source, file) end)
    on_exit(fn -> purge(Enum.map(modules, &elem(&1, 0))) end)
    modules
  end
end
