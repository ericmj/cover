defmodule Cover.InstrumentTest do
  use ExUnit.Case, async: true

  import Cover.TestHelpers, only: [call_columns?: 0, compile_string: 2, purge: 1]

  # Each test compiles a module in the test VM, reads its expanded
  # definitions from the debug info and instruments them with
  # Cover.Instrument.definitions/3. assert_probes/1 compares the lines that
  # get probes with the lines marked `# probe` (or `# probes: N` for N
  # probes) in the source. The rules are in the comments at the top of
  # Cover.Instrument.

  describe "statements" do
    test "every statement of a body gets a probe on its first line" do
      assert_probes("""
      def f(x) do
        a = id(x) # probe
        b = # probe
          a
        {a, b} # probe
      end
      """)
    end

    test "a statement starts on the line of its first sub-expression" do
      # The pipeline's input and the left side of `=` come before the line
      # of the call or the match. The probe before the statement is on the
      # input's line, and the stage gets its own (see "calls").
      {definitions, _probes} =
        assert_probes("""
        def f(x) do
          x # probe
          |> id() # probe
        end

        def g(x) do
          {a, # probe
           b} = x
          a + b # probe
        end
        """)

      assert body(definitions, {:f, 1}) == "hit() id(hit(x))"
    end

    test "an anonymous function call starts on the line of its first argument" do
      # The statement's probe goes on the input's line, before it is
      # evaluated, and `fun.()` counts once its input exists.
      {definitions, _probes} =
        assert_probes("""
        def f(m, fun) do
          id(m) # probe
          |> fun.() # probe
        end
        """)

      assert body(definitions, {:f, 2}) == "hit() fun.(hit(id(m)))"
    end

    test "a literal body is counted on the line it starts on in the source" do
      # Literals carry no line. The written `->` clause or definition has
      # the line its body starts on.
      assert_probes(
        """
        def f(:a), do: :ok # probe

        def f(x)
            when is_integer(x) and
                   x > 0 do
          :positive # probe
        end

        def f(x)
            when is_float(x),
            do: :float # probe

        defp p(x)
             when is_atom(x),
             do:
               {:p, 1} # probe

        def q,
          do: p(:x) # probe

        defmacro m(x)
                 when is_atom(x) do
          :m # probe
        end

        def g(x) do
          case x do # probe
            1 ->
              :one # probe
            2 -> {:two, 2} # probe
            3 ->
              [ # probe
                :three
              ]
          end
        end
        """,
        macros: true
      )
    end

    test "a definition body that starts with alias or require is counted on that line" do
      # `alias`, `require` and `import` expand to atoms, without a line.
      assert_probes("""
      def f(x) do
        alias String.Chars # probe
        Chars.to_string(x) # probe
      end

      def g(x)
          when is_integer(x) do
        require Integer # probe
        id(x) # probe
      end
      """)
    end

    test "a literal definition body is counted on its clause's line when no written definition has its position" do
      # A definition's clause has the line of its `def` and the column of
      # its head. The macro's `def` is on the line of the macro's call, so
      # no written `def` has that position. a/1 and b/1 are on one line with
      # heads in the same column, so neither is looked up.
      macros =
        compile_module("""
        defmacro define(head, do: body) do
          quote do
            def unquote(head), do: unquote(body)
          end
        end
        """)

      assert_probes("""
      require #{inspect(macros)}

      #{inspect(macros)}.define d(x) # probe
                         when is_atom(x) do
        :d
      end

      def a(_), do: :a; def( # probes: 2
          b(_), do: :b)
      """)
    end

    test "a -> clause's literal body is counted on its clause's line when its file can't be read" do
      # `@file` files the clause under a file that doesn't exist, with the
      # lines of the module's own file.
      assert_probes("""
      @file #{inspect(unit_path("missing.ex"))}
      def g(x) do
        case x do # probe
          1 -> # probe
            :one
        end
      end
      """)
    end

    test "a -> clause under @file isn't looked up in the other file" do
      # The `->` below is at line 5, column 7 of the module's own file. The
      # other file has a `->` with one pattern at the same position, whose
      # body starts on line 9.
      other_file = unit_path("other.ex")
      File.mkdir_p!(Path.dirname(other_file))

      File.write!(other_file, """
      case y do
      #
      #
      #
          2 ->
      #
      #
      #
            :two
      end
      """)

      assert_probes("""
      @file #{inspect(other_file)}
      def g(x) do
        case x do # probe
          1 -> # probe
            :one
        end
      end
      """)
    end

    test "a statement doesn't start before its clause's line" do
      # Phoenix generates each route's clause with `quote line:` and a map
      # without a line, which gets the line of `defmodule`.
      macros =
        compile_module("""
        defmacro __before_compile__(_env) do
          quote line: 4 do
            def match("/a"), do: {unquote({:%{}, [], [path: "/a"]}), :x}
          end
        end
        """)

      assert_probes("""
      @before_compile #{inspect(macros)}

      # route # probe
      """)
    end

    test "a body that is a variable from a macro's context" do
      # Derived Phoenix.Param and credo's `use Credo.CLI.Command` generate
      # functions like this one.
      macros =
        compile_module("""
        defmacro identity(name) do
          quote do
            def unquote(name)(x), do: x
          end
        end
        """)

      assert_probes("""
      require #{inspect(macros)}
      #{inspect(macros)}.identity(:generated) # probe

      def written(x), do: x # probe
      """)
    end
  end

  describe "calls" do
    test "a call on a line no probe counted yet gets a probe after its first argument" do
      {definitions, _probes} =
        assert_probes("""
        def f(s) do
          s # probe
          |> String.trim() # probe
          |> String.upcase() # probe
        end
        """)

      assert body(definitions, {:f, 1}) == "hit() String.upcase(hit(String.trim(hit(s))))"
    end

    test "a call without arguments gets a probe before it" do
      {definitions, _probes} =
        assert_probes("""
        def f(x) do
          id(x) |> # probe
            pair( # probe
              zero() # probe
            )
        end

        defp pair(a, b), do: {a, b} # probe
        defp zero, do: 0 # probe
        """)

      assert body(definitions, {:f, 1}) == "hit() pair(hit(id(x)), (hit() zero()))"
    end

    test "arguments on later lines get probes when they're calls" do
      assert_probes("""
      def f(x) do
        Map.put( # probe
          %{},
          id(x), # probe
          [
            x,
            id(x) # probe
          ]
        )
      end
      """)
    end

    test "map keys on later lines get probes when they're calls" do
      assert_probes("""
      def f(x, m) do
        %{ # probe
          String.downcase(x) => 1 # probe
        }

        %{ # probe
          m
          | String.upcase(x) => 2 # probe
        }
      end
      """)
    end
  end

  describe "branching constructs" do
    test "a branching construct on a line no probe counted yet gets a probe before it" do
      {definitions, _probes} =
        assert_probes("""
        def f(x) do
          id( # probe
            case x do # probe
              1 -> id(1) # probe
              _ -> id(2) # probe
            end
          )
        end
        """)

      assert body(definitions, {:f, 1}) =~ "hit() id((hit() case x do"
    end

    test "a case on a later line than its subject counts that line after the subject" do
      # The `&&` on line 4 runs once its left operand (lines 2 to 4) ran.
      {definitions, _probes} =
        assert_probes("""
        def f(x) do
          if x do # probe
            id(x) # probe
          end && id(x) # probe
        end
        """)

      assert body(definitions, {:f, 1}) =~ ~r/^hit\(\) case hit\(case x do .* end\) do /
    end

    test "case, receive and fn clause bodies get probes" do
      assert_probes("""
      def f(x) do
        case x do # probe
          1 ->
            id(1) # probe
        end

        receive do # probe
          {:msg, value} ->
            id(value) # probe
        after
          0 ->
            id(0) # probe
        end

        Enum.map([x], fn # probe
          y -> id(y) # probe
        end)
      end
      """)
    end

    test "cond conditions and bodies get probes, a literal condition doesn't" do
      # The variable `y` gets a probe as a condition only.
      assert_probes("""
      def f(x, y) do
        cond do # probe
          x == 1 -> :one # probe
          y -> # probe
            id(2) # probe
          true ->
            id(3) # probe
        end
      end
      """)
    end

    test "with clauses, bodies and else clauses get probes" do
      # The clauses on lines of their own evaluate variables only, which
      # get probes as clauses.
      assert_probes("""
      def f(x) do
        with {:ok, a} <- x, # probe
             {:ok, b} <- a, # probe
             c = b do # probe
          id(c) # probe
        else
          :error ->
            id(:error) # probe
        end
      end
      """)
    end

    test "for generators, filters, bodies and reduce clauses get probes" do
      # The generators and the filter on lines of their own evaluate
      # variables only, which get probes as steps.
      assert_probes("""
      def f(list) do
        for x <- list, # probe
            y <- x, # probe
            <<z <- y>>, # probe
            z do # probe
          id(z) # probe
        end
      end

      def g(list) do
        for x <- list, reduce: 0 do # probe
          acc ->
            acc + x # probe
        end
      end
      """)
    end

    test "try bodies and rescue, catch, else and after clauses get probes" do
      assert_probes("""
      def f(x) do
        try do # probe
          id(x) # probe
        rescue
          e in ArgumentError ->
            id(e) # probe
        catch
          :thrown ->
            id(:caught) # probe
        else
          value ->
            id(value) # probe
        after
          id(:after) # probe
        end
      end
      """)
    end

    test "a try body that is a 2-tuple is kept" do
      # On one line the body gets no probe of its own and stays a 2-tuple.
      {definitions, _probes} =
        assert_probes("""
        def f(x), do: try(do: {x, id(x)}, after: x) # probe
        """)

      assert body(definitions, {:f, 1}) == "hit() try do {x, id(x)} after x end"
    end
  end

  describe "one probe per line and path" do
    test "a probe is skipped when an earlier probe on the same path counted its line" do
      assert_probes("""
      def f(x) do
        x |> id() |> id() # probe
        if x, do: id(1), else: id(2) # probe
      end
      """)
    end

    test "probes in different branches on one line are all kept" do
      # A branch may not run, so a probe in one never replaces a probe in
      # another.
      assert_probes("""
      def f(x) do
        case x do # probe
          1 -> id(1); _ -> id(2) # probes: 2
        end
      end
      """)
    end

    test "a probe on every path removes an earlier branch's probe on its line" do
      # `b |> id()` runs in a branch of the first `&&`, on the line of the
      # second `&&`, whose probe runs on every path once its left operand
      # ran. The branch's probe is removed and the ids are numbered again.
      {definitions, probes} =
        assert_probes("""
        def f(a, b) do
          a && # probe
            b |> id() && # probe
            id(b) # probe
        end
        """)

      assert Enum.map(probes, &elem(&1, 0)) == Enum.to_list(1..length(probes))
      assert hit_ids(definitions) == Enum.map(probes, &elem(&1, 0))
      # The removed probe was the one after `b`.
      assert body(definitions, {:f, 2}) =~
               ~r/^hit\(\) case hit\(case a do .* -> id\(b\) end\) do /
    end

    test "a probe on every path removes the probes of all branches on its line" do
      # Both clauses count line 3 on some paths, so the merged `seen` holds
      # both probes, and `|> id()` removes both.
      {definitions, _probes} =
        assert_probes("""
        def f(x) do
          case x do # probe
            1 -> id(1); _ -> id(2) end |> id() # probe
        end
        """)

      assert body(definitions, {:f, 1}) ==
               "hit() id(hit(case x do 1 -> id(1) _ -> id(2) end))"
    end

    test "a with clause after the first doesn't remove an earlier branch's probe on its line" do
      # The second clause runs only when the first matched, so the probe of
      # the `||` operand on its line is kept.
      assert_probes("""
      def f(x) do
        with {:ok, a} <- id(x) || # probe
             id(x), {:ok, b} <- id(a) do # probes: 2
          {a, b} # probe
        end
      end
      """)
    end

    test "a for step after the first doesn't remove an earlier branch's probe on its line" do
      # The filter runs only for the elements the second generator yields,
      # so the probe of the `||` operand on its line is kept.
      assert_probes("""
      def f(xs) do
        for x <- xs, y <- id(x) || # probe
            id([]), id(y) do # probes: 2
          y # probe
        end
      end
      """)
    end

    test "a with without clauses" do
      assert_probes("""
      def f(x) do
        with do # probe
          id(x) # probe
        end
      end
      """)
    end

    test "an anonymous function's probes are independent of the probes around it" do
      # The function's body may run any number of times, or never: the
      # probe of `|> id()` on its last line is neither skipped nor replaces
      # the body's probe.
      assert_probes("""
      def f(list) do
        Enum.map(list, fn x -> # probe
          id(x) end) |> id() # probes: 2
      end
      """)
    end
  end

  describe "definitions without probes" do
    test "macros" do
      assert_probes("""
      defmacro m(x) do
        quote do: unquote(x) * 2
      end
      """)
    end

    test "private macros, also with macros: true" do
      # With macros: true, public macros get probes like functions, with a
      # branch point for their clauses.
      body = """
      defmacro m(:double, x) do
        Macro.to_string(x) # probe
      end

      defmacro m(:triple, x) do
        y = x # probe
        Macro.to_string(y) # probe
      end

      defmacrop p(x) do
        quote do: unquote(x) * 2
      end

      def f(x), do: p(x) # probe
      """

      assert_probes(body, macros: true)
      {_source, _definitions, _probes, branches} = instrument_all(body, macros: true)

      assert [{_file, 2, 10, :def, [{"(:double, x)", 2, 10, _}, {"(:triple, x)", 6, 10, _}]}] =
               branches.points
    end

    test "the clauses of an overridden function" do
      # Elixir stores the overridden clauses under a name of its own, and
      # the arms are labelled without it.
      {_source, _definitions, _probes, branches} =
        instrument_all(
          """
          def f(:a), do: :a
          def f(x) when is_atom(x), do: x
          defoverridable f: 1
          def f(x), do: super(x)
          """,
          []
        )

      assert [{_file, 2, 5, :def, [{"(:a)", 2, 5, _}, {"(x) when :erlang.is_atom(x)", 3, 5, _}]}] =
               branches.points
    end

    test "clauses generated for default arguments" do
      # f/1 only calls f/2. A `super` the user writes keeps its probe.
      {definitions, _probes} =
        assert_probes("""
        def f(a, b \\\\ 2) do
          a + b # probe
        end

        def g(x), do: x # probe
        defoverridable g: 1
        def g(x), do: super(x) # probe
        """)

      assert body(definitions, {:f, 1}) =~ ~r/^super\(\w+, 2\)$/
    end

    test "__struct__/0 and __struct__/1" do
      {definitions, _probes} =
        assert_probes("""
        defstruct a: 1

        def new, do: %__MODULE__{} # probe
        """)

      assert {:__struct__, 0} in Enum.map(definitions, &elem(&1, 0))
      assert {:__struct__, 1} in Enum.map(definitions, &elem(&1, 0))
    end

    test "definitions include? rejects" do
      assert_probes(
        """
        def f(x) do
          id(x)
        end

        def g(x) do
          id(x) # probe
        end
        """,
        include?: fn {name, _arity}, _file -> name != :f end
      )
    end
  end

  describe "lines in other files" do
    test "a clause from a location: :keep macro is filed under the macro's file" do
      # Elixir stores the macro's file relative to the current directory.
      kept_file = Path.join(File.cwd!(), "tmp/#{inspect(__MODULE__)}/kept.ex")

      kept =
        compile_module(
          """
          defmacro __using__(_opts) do
            quote location: :keep do
              def kept(x) do
                id(x)
              end

              def handle(:known), do: :known
            end
          end
          """,
          kept_file
        )

      own_file = unit_path("own.ex")

      {_source, _definitions, probes} =
        instrument(
          """
          use #{inspect(kept)}

          def handle(_other), do: :unknown
          """,
          file: own_file
        )

      # The macro's kept/1 and handle/1 clauses at their lines in its file,
      # the caller's handle/1 clause and id/1 in the caller's file.
      assert Enum.sort(for {_id, file, line} <- probes, do: {file, line}) ==
               Enum.sort([{kept_file, 5}, {kept_file, 8}, {own_file, 4}, {own_file, 6}])

      # include? gets each clause's file: the caller's own clause of
      # handle/1 stays instrumented without the macro's.
      {_source, _definitions, probes} =
        instrument(
          """
          use #{inspect(kept)}

          def handle(_other), do: :unknown
          """,
          file: own_file,
          include?: fn _tuple, file -> file == own_file end
        )

      assert Enum.sort(for {_id, file, line} <- probes, do: {file, line}) ==
               [{own_file, 4}, {own_file, 6}]
    end

    test "the arms of a function with clauses in two files are at its point" do
      own_file = unit_path("own.ex")
      other_file = unit_path("other.ex")

      {_source, _definitions, _probes, %{points: points}} =
        instrument_all(
          """
          @file {#{inspect(other_file)}, 20}
          def handle(:known), do: :known

          def handle(_other), do: :unknown
          """,
          file: own_file
        )

      # The point is at the first clause, on the line `@file` gives in the
      # other file, and the clause in the module's own file (line 5) reports
      # that position instead of a line of its own file.
      assert [{^other_file, 20, nil, :def, arms}] = points

      assert [{"(:known)", 20, nil, {:probe, _}}, {"(_other)", 20, nil, {:probe, _}}] =
               arms
    end

    test "a clause under @file is filed under that file" do
      own_file = unit_path("own.ex")
      other_file = unit_path("other.eex")

      {_source, _definitions, probes} =
        instrument(
          """
          @file #{inspect(other_file)}
          def literal, do: :ok

          @file {#{inspect(other_file)}, 20}
          def kept_line, do: :ok

          @file #{inspect(other_file)}
          def call(x) do
            id(x)
          end
          """,
          file: own_file
        )

      # `@file` without a line gives the clause line 0, so literal/0's
      # literal body has no line to count on. kept_line/0's literal body is
      # counted on the line `@file` gives, call/1's statement on its own line
      # in the other file, and id/1 is in the module's own file.
      assert Enum.sort(for {_id, file, line} <- probes, do: {file, line}) ==
               Enum.sort([{other_file, 20}, {other_file, 10}, {own_file, 13}])
    end
  end

  describe "branch arms" do
    test "a Kernel operator's arm is on the line its body starts on" do
      {_source, _definitions, _probes, %{points: points}} =
        instrument_all(
          """
          def branch(x) do
            if x do
              id(:do)
            else
              :else
            end
          end

          def negated(x) do
            unless x do
              id(:do)
            end
          end

          def both(a, b) do
            a &&
              id(b)
          end

          def either(a, b) do
            a ||
              id(b)
          end

          def strict_and(a, b) do
            a and
              id(b)
          end

          def strict_or(a, b) do
            a or
              id(b)
          end
          """,
          []
        )

      arms =
        for {_file, line, _column, construct, arms} <- points,
            do: {line, construct, for({label, arm_line, _, _} <- arms, do: {label, arm_line})}

      # The literal `else` body is on the line it starts on when Kernel gives
      # its case the column of the call.
      falsy = if call_columns?(), do: 6, else: 3

      assert Enum.sort(arms) == [
               {3, :if, [{"truthy", 4}, {"falsy", falsy}]},
               {11, :if, [{"truthy", 11}, {"falsy", 12}]},
               {17, :&&, [{"right operand", 18}, {"short-circuit", 17}]},
               {22, :||, [{"right operand", 23}, {"short-circuit", 22}]},
               {27, :and, [{"right operand", 28}, {"short-circuit", 27}]},
               {32, :or, [{"right operand", 33}, {"short-circuit", 32}]}
             ]
    end

    test "a literal branch of a Kernel construct is on the line it starts on" do
      # Found in the source by the position of the call, which Kernel gives
      # its case when it gives it a column. Otherwise a literal branch is
      # counted and reported on the call's line.
      {_source, _definitions, probes, %{points: points}} =
        instrument_all(
          """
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
              else:
                [:yes]
          end

          def either(x) do
            x ||
              :default
          end

          def both(x) do
            x &&
              {:ok, 1}
          end
          """,
          []
        )

      lines = for {_id, _file, line} <- probes, line < 26, do: line

      arms =
        for {_file, line, _column, _construct, arms} <- points,
            do: {line, for({label, arm_line, _, _} <- arms, do: {label, arm_line})}

      if call_columns?() do
        assert Enum.sort(lines) == [3, 4, 6, 11, 12, 14, 18, 19, 23, 24]

        assert Enum.sort(arms) == [
                 {3, [{"truthy", 4}, {"falsy", 6}]},
                 {11, [{"truthy", 14}, {"falsy", 12}]},
                 {18, [{"right operand", 19}, {"short-circuit", 18}]},
                 {23, [{"right operand", 24}, {"short-circuit", 23}]}
               ]
      else
        assert Enum.sort(lines) == [3, 11, 18, 23]

        assert Enum.sort(arms) == [
                 {3, [{"truthy", 3}, {"falsy", 3}]},
                 {11, [{"truthy", 11}, {"falsy", 11}]},
                 {18, [{"right operand", 18}, {"short-circuit", 18}]},
                 {23, [{"right operand", 23}, {"short-circuit", 23}]}
               ]
      end
    end

    test "an arm of a -> clause is labelled as written" do
      {_source, _definitions, _probes, %{points: points}} =
        instrument_all(
          """
          alias String.Chars, as: C

          def conds(x) do
            cond do
              not C.impl_for(x) -> id(1)
              x != :ok -> id(2)
            end
          end

          def cases(x) do
            case x do
              {:ok, %URI{host: host}} when host != nil -> id(host)
              [1, 2 | _] -> id(:list)
              _ -> id(:other)
            end
          end

          def fns do
            fn
              a, b when a > b -> id(a)
              _, b -> id(b)
            end
          end

          def rescues(x) do
            try do
              id(x)
            rescue
              e in [ArgumentError, KeyError] -> id(e)
            catch
              :thrown -> id(:thrown)
              :exit, _ -> id(:exit)
            end
          end
          """,
          []
        )

      labels =
        for {_file, line, _, _, arms} <- points, do: {line, for(arm <- arms, do: elem(arm, 0))}

      assert Enum.sort(labels) == [
               {5, ["not C.impl_for(x)", "x != :ok", "no clause matched"]},
               {12, ["{:ok, %URI{host: host}} when host != nil", "[1, 2 | _]", "_"]},
               {20, ["a, b when a > b", "_, b"]},
               {27, ["completed", "e in [ArgumentError, KeyError]", ":thrown", ":exit, _"]}
             ]
    end

    test "an arm of a clause whose file can't be read is labelled with its expanded code" do
      {_source, _definitions, _probes, %{points: points}} =
        instrument_all(
          """
          @file #{inspect(unit_path("missing.ex"))}
          def f(x) do
            case x do
              y when y != :ok -> id(y)
              _ -> id(:ok)
            end
          end
          """,
          []
        )

      assert [{_file, _line, _column, :case, [{label, _, _, _}, {"_", _, _, _}]}] = points
      assert label == "y when :erlang.\"/=\"(y, :ok)"
    end
  end

  ## Helpers

  @id "defp id(x), do: x"

  defp unit_path(name) do
    # Expanded, as Cover.Instrument expands the file of an @file clause.
    Path.expand("cover_unit_#{System.unique_integer([:positive])}/#{name}", System.tmp_dir!())
  end

  # Compiles `body` as a module of its own, outside the transform's root.
  # Returns the module, which stays loaded for the test.
  defp compile_module(body, file \\ nil) do
    name = Module.concat(__MODULE__, "M#{System.unique_integer([:positive])}")
    file = file || unit_path("#{inspect(name)}.ex")
    source = "defmodule #{inspect(name)} do\n#{body}\nend\n"
    {[{^name, _binary}], _} = Code.with_diagnostics(fn -> compile_string(source, file) end)
    on_exit(fn -> purge([name]) end)
    name
  end

  # Writes `body` as a module of its own, with `id/1` defined after it, to
  # its file, compiles it and instruments its definitions. Returns the module source, the
  # instrumented definitions and the probes.
  defp instrument(body, opts) do
    {source, definitions, probes, _branches} = instrument_all(body, opts)
    {source, definitions, probes}
  end

  # instrument/2 with the branch probes and points too.
  defp instrument_all(body, opts) do
    name = Module.concat(__MODULE__, "M#{System.unique_integer([:positive])}")
    file = opts[:file] || unit_path("#{inspect(name)}.ex")
    include? = opts[:include?] || fn _tuple, _file -> true end
    source = "defmodule #{inspect(name)} do\n#{body}\n#{@id}\nend\n"
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, source)
    {[{^name, binary}], _} = Code.with_diagnostics(fn -> compile_string(source, file) end)
    purge([name])

    {:ok, {^name, [debug_info: {:debug_info_v1, backend, data}]}} =
      :beam_lib.chunks(binary, [:debug_info])

    {:ok, %{definitions: definitions, file: ^file}} =
      backend.debug_info(:elixir_v1, name, data, [])

    {definitions, probes, branches} =
      Cover.Instrument.definitions(definitions, file, include?, Keyword.get(opts, :macros, false))

    {source, definitions, probes, branches}
  end

  # Asserts that the lines with probes in the module's own file, apart from
  # `id/1`'s, are the lines marked `# probe` or `# probes: N`. Returns the
  # instrumented definitions and the probes.
  defp assert_probes(body, opts \\ []) do
    {source, definitions, probes} = instrument(body, opts)
    lines = String.split(source, "\n")
    text = &String.trim(Enum.at(lines, &1 - 1))

    marked =
      for {line_text, line} <- Enum.with_index(lines, 1),
          match <- [Regex.run(~r/# probes?(?:: (\d+))?$/, line_text)],
          match do
        n = Enum.at(match, 1)
        {line, if(n, do: String.to_integer(n), else: 1), text.(line)}
      end

    actual =
      probes
      |> Enum.reject(fn {_id, _file, line} -> Enum.at(lines, line - 1) == @id end)
      |> Enum.frequencies_by(fn {_id, _file, line} -> line end)
      |> Enum.sort()
      |> Enum.map(fn {line, n} -> {line, n, text.(line)} end)

    assert actual == marked
    {definitions, probes}
  end

  # The instrumented body of the first clause of `tuple` as code on one
  # line, with `hit()` for a line probe before an expression and `hit(expr)`
  # for a line probe after `expr`. Branch probes are left out.
  defp body(definitions, tuple) do
    {^tuple, _kind, _meta, [{_clause_meta, _args, _guards, body} | _]} =
      List.keyfind(definitions, tuple, 0)

    body
    |> without_branch_probes()
    |> Macro.prewalk(fn
      {{:., _, [:cover_probe, :hit]}, _, [_id | args]} -> {:hit, [], args}
      {form, _meta, args} -> {form, [], args}
      other -> other
    end)
    |> Macro.to_string()
    |> String.replace(~r/\s+/, " ")
    |> String.replace(~r/\( | \)/, fn paren -> String.trim(paren) end)
  end

  defp without_branch_probes(ast) do
    Macro.postwalk(ast, fn
      {{:., _, [:cover_probe, :branch]}, _, [_id, expr]} ->
        expr

      {:__block__, meta, statements} when is_list(statements) ->
        case Enum.reject(statements, &match?({{:., _, [:cover_probe, :branch]}, _, [_]}, &1)) do
          [single] -> single
          statements -> {:__block__, meta, statements}
        end

      other ->
        other
    end)
  end

  # The ids of the probes in `definitions`, sorted.
  defp hit_ids(definitions) do
    for {_tuple, _kind, _meta, clauses} <- definitions,
        {_clause_meta, _args, _guards, body} <- clauses,
        reduce: [] do
      ids ->
        {_, ids} =
          Macro.prewalk(body, ids, fn
            {{:., _, [:cover_probe, :hit]}, _, [id | _]} = ast, ids -> {ast, [id | ids]}
            ast, ids -> {ast, ids}
          end)

        ids
    end
    |> Enum.sort()
  end
end
