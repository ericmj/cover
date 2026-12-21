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

  describe "branch points only for code the user wrote" do
    test "a Logger call, a protocol and its implementation have none" do
      own = name("Logs")
      protocol = name("Protocol")
      file = instrumented_path("#{inspect(own)}.ex")

      compile(
        """
        defmodule #{inspect(own)} do
          require Logger
          def log(x), do: Logger.debug("x: \#{x}")
        end

        defprotocol #{inspect(protocol)} do
          def area(shape)
        end

        defimpl #{inspect(protocol)}, for: Integer do
          def area(x), do: x * x
        end
        """,
        file
      )

      assert points(own) == []
      assert points(Module.concat(protocol, Integer)) == []
      assert points(protocol) == []
    end

    test "a project macro's case and multi-clause function have none" do
      macros = name("Macros")
      own = name("Own")

      compile(
        """
        defmodule #{inspect(macros)} do
          defmacro generate do
            quote do
              def generated(x) do
                case x do
                  1 -> :one
                  _ -> :other
                end
              end

              def clauses(1), do: :one
              def clauses(_), do: :other
            end
          end
        end
        """,
        instrumented_path("#{inspect(macros)}.ex")
      )

      compile(
        """
        defmodule #{inspect(own)} do
          require #{inspect(macros)}
          #{inspect(macros)}.generate()

          def written(x) do
            case x do
              1 -> :one
              _ -> :other
            end
          end

          def written_clauses(1), do: :one
          def written_clauses(_), do: :other
        end
        """,
        instrumented_path("#{inspect(own)}.ex")
      )

      # Only the code written in the module.
      assert [{1, 6, 5, :case, [_, _]}, {1, 12, 7, :def, [_, _]}] = Enum.sort(points(own))
    end
  end

  describe "Kernel operators" do
    test "are points when the user wrote what they branch on" do
      own = name("Written")

      compile(
        """
        defmodule #{inspect(own)} do
          @flag true
          def positive(x), do: if(x > 0, do: :yes, else: :no)
          def either(a, b), do: a || b
          def both(a, b), do: a and b
          def pair(a, b), do: if({a, b}, do: :yes)
          def literal, do: if(true, do: :yes)
          def flag, do: if(@flag, do: :yes)
        end
        """,
        instrumented_path("#{inspect(own)}.ex")
      )

      # The kind of the comparison's and `and`'s points depends on the Elixir
      # version (:if or :case, :and or :case). A point has the column of the
      # call when Kernel gives its case one.
      assert [
               {1, 3, _, _, [_, _]},
               {1, 4, _, :||, [_, _]},
               {1, 5, _, _, [_, _]},
               {1, 6, _, :if, [_, _]} | rest
             ] = Enum.sort(points(own))

      # A literal condition and a module attribute's value have no column.
      if call_columns?() do
        assert [{1, 7, _, :if, [_, _]}, {1, 8, _, :if, [_, _]}] = rest
      else
        assert rest == []
      end
    end

    test "are points when the user wrote the call, whatever it branches on" do
      macros = name("Macros")
      own = name("Own")

      compile(
        """
        defmodule #{inspect(macros)} do
          defmacro debug?, do: quote(do: Application.get_env(:cover, :debug, false))
        end
        """,
        instrumented_path("#{inspect(macros)}.ex")
      )

      compile(
        """
        defmodule #{inspect(own)} do
          require EEx
          require #{inspect(macros)}
          def debug, do: if(#{inspect(macros)}.debug?(), do: :yes)
          EEx.function_from_string(:def, :render, "<%= if @x do %>yes<% end %>", [:assigns])
        end
        """,
        instrumented_path("#{inspect(own)}.ex")
      )

      # The condition comes from a macro's `quote` and the template's `@x`
      # from EEx's, so neither has a column.
      if call_columns?() do
        assert [{1, 4, _, :if, [_, _]}, {1, 5, _, :if, [_, _]}] = Enum.sort(points(own))
      else
        assert points(own) == []
      end
    end

    test "count a literal branch on the line it starts on when their case has the call's column" do
      own = name("Literal")
      file = instrumented_path("#{inspect(own)}.ex")

      source = """
      defmodule #{inspect(own)} do
        def block(x) do
          if x do
            :yes
          else
            :no
          end
        end

        def keyword(x) do
          unless x,
            do: :no,
            else: :yes
        end

        def either(x) do
          x ||
            :default
        end

        def both(x) do
          x &&
            :ok
        end
      end
      """

      # The source is read from the file to find the written calls.
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, source)
      compile(source, file)

      assert own.block(true) == :yes
      assert own.keyword(true) == :yes
      assert own.either(nil) == :default
      assert own.both(nil) == nil

      %{source: source, branches: branches} = Cover.Collect.module(own)

      arms =
        for point <- Map.fetch!(branches, source),
            do: {point.line, for(arm <- point.arms, do: {arm.label, arm.line, arm.count})}

      if call_columns?() do
        assert line_counts([own]) ==
                 %{
                   3 => 1,
                   4 => 1,
                   6 => 0,
                   11 => 1,
                   12 => 0,
                   13 => 1,
                   17 => 1,
                   18 => 1,
                   22 => 1,
                   23 => 0
                 }

        assert Enum.sort(arms) == [
                 {3, [{"truthy", 4, 1}, {"falsy", 6, 0}]},
                 {11, [{"truthy", 13, 1}, {"falsy", 12, 0}]},
                 {17, [{"right operand", 18, 1}, {"short-circuit", 17, 0}]},
                 {22, [{"right operand", 23, 0}, {"short-circuit", 22, 1}]}
               ]
      else
        assert line_counts([own]) == %{3 => 1, 11 => 1, 17 => 1, 22 => 1}

        assert Enum.sort(arms) == [
                 {3, [{"truthy", 3, 1}, {"falsy", 3, 0}]},
                 {11, [{"truthy", 11, 1}, {"falsy", 11, 0}]},
                 {17, [{"right operand", 17, 1}, {"short-circuit", 17, 0}]},
                 {22, [{"right operand", 22, 0}, {"short-circuit", 22, 1}]}
               ]
      end
    end

    test "from a macro are points only when the caller wrote what they branch on" do
      macros = name("Macros")
      own = name("Own")

      compile(
        """
        defmodule #{inspect(macros)} do
          defmacro generate do
            quote do
              def generated, do: generated_call() or other_call()
              defp generated_call, do: true
              defp other_call, do: false
            end
          end

          defmacro check(user_expr) do
            quote do
              if unquote(user_expr), do: :yes, else: :no
            end
          end

          defmacro refute(user_expr) do
            quote do
              unless unquote(user_expr), do: :yes, else: :no
            end
          end
        end
        """,
        instrumented_path("#{inspect(macros)}.ex")
      )

      compile(
        """
        defmodule #{inspect(own)} do
          require #{inspect(macros)}
          #{inspect(macros)}.generate()

          def checked(x), do: #{inspect(macros)}.check(is_integer(x))
          def refuted(x), do: #{inspect(macros)}.refute(is_integer(x))
        end
        """,
        instrumented_path("#{inspect(own)}.ex")
      )

      # Without the macro call's position, the caller wrote the condition.
      if call_columns?() do
        assert points(own) == []
      else
        assert [{1, 5, _, _, [_, _]}, {1, 6, _, _, [_, _]}] = Enum.sort(points(own))
      end
    end
  end

  defp points(module) do
    [{2, _files, _probes, points, _own_count, _hash}] =
      module.module_info(:attributes)[Cover.Transform.attribute()]

    points
  end

  defp name(suffix),
    do: Module.concat(__MODULE__, "#{suffix}#{System.unique_integer([:positive])}")

  defp compile(source, file) do
    {modules, _diagnostics} = Code.with_diagnostics(fn -> compile_string(source, file) end)
    on_exit(fn -> purge(Enum.map(modules, &elem(&1, 0))) end)
    modules
  end
end
