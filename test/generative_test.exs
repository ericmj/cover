defmodule Cover.GenerativeTest do
  # Random
  # functions built from nested if/case/||/&&/and/or/cond/with/pipelines/fn/
  # try/receive/for are compiled plain, with Cover's transform and with the
  # AST oracle, and run on every input pair.
  #
  # Checked for every program:
  #
  #   * semantics: the plain and instrumented builds return the same values
  #     and raise the same exceptions on every input
  #   * branches: Cover's points in f/2 match the oracle's (by line and order
  #     on the line) with the same construct and arm counts, also with
  #     `counts: false` (line coverage mode), where each arm is min(oracle, 1)
  #   * counts: on every line of f/2, Cover's count (the times the line was
  #     entered) equals the largest count of the line's oracle regions, and a
  #     line without regions has no probe. The largest count is the line's
  #     first region to run: the generator's lists have one element, so no
  #     region on a line runs more often than the one that entered the line.
  #     A line whose regions are all literals is exempt when Cover has no
  #     probe there: literals have no position in the expanded AST, so their
  #     count goes to the enclosing clause's line. That line
  #     (a `->` written on the line before the literal) may then have a count
  #     without a region, if it equals the literal's count. In every build,
  #     and with `counts: false` the oracle's count capped at 1.
  #
  # GEN_PROGRAMS and GEN_SEED change the number of programs and the seed.
  # The programs are checked in @chunks test modules, which run in parallel:
  # each generates the whole sequence from the seed and checks every
  # @chunks-th program. The coverage mode is global to the VM, so
  # `counts: false` is checked by one module that doesn't run alongside
  # others, with the programs in parallel tasks.
  import ExUnit.Assertions
  import Cover.TestHelpers

  @chunks 8

  def chunks, do: @chunks

  defmodule Gen do
    @vars [:x, :y]

    # A program with a `receive` first sends itself a message.
    def program(depth) do
      Process.delete({__MODULE__, :receive})
      stmts = for _ <- 1..Enum.random(1..2), do: expr(depth)

      if Process.get({__MODULE__, :receive}),
        do: {:__block__, [], [quote(do: send(self(), unquote(var()))) | stmts]},
        else: {:__block__, [], stmts}
    end

    def expr(0), do: leaf()

    def expr(d) do
      case Enum.random(1..19) do
        1 ->
          leaf()

        2 ->
          quote(
            do:
              if(unquote(cond_expr(d - 1)),
                do: unquote(expr(d - 1)),
                else: unquote(expr(d - 1))
              )
          )

        3 ->
          quote(do: if(unquote(cond_expr(d - 1)), do: unquote(expr(d - 1))))

        4 ->
          quote do
            case unquote(expr(d - 1)) do
              1 -> unquote(expr(d - 1))
              :a -> unquote(expr(d - 1))
              _ -> unquote(expr(d - 1))
            end
          end

        5 ->
          quote(do: unquote(expr(d - 1)) || unquote(expr(d - 1)))

        6 ->
          quote(do: unquote(expr(d - 1)) && unquote(expr(d - 1)))

        7 ->
          quote(do: unquote(expr(d - 1)) |> id() |> check() |> id())

        8 ->
          quote(do: Enum.map([unquote(expr(d - 1))], fn _v -> unquote(expr(d - 1)) end) |> hd())

        9 ->
          quote(do: check(unquote(expr(d - 1))))

        10 ->
          quote do
            try do
              unquote(expr(d - 1))
            rescue
              _ -> unquote(expr(d - 1))
            end
          end

        11 ->
          quote(do: for(_v <- [unquote(expr(d - 1))], do: unquote(expr(d - 1))) |> hd())

        12 ->
          quote do
            cond do
              unquote(cond_expr(d - 1)) -> unquote(expr(d - 1))
              unquote(cond_expr(d - 1)) -> unquote(expr(d - 1))
              true -> unquote(expr(d - 1))
            end
          end

        13 ->
          quote do
            cond do
              unquote(cond_expr(d - 1)) -> unquote(expr(d - 1))
              unquote(cond_expr(d - 1)) -> unquote(expr(d - 1))
            end
          end

        14 ->
          steps = for _ <- 1..Enum.random(1..2), do: with_step(d - 1)
          {:with, [], steps ++ [[do: expr(d - 1)]]}

        15 ->
          steps = for _ <- 1..Enum.random(1..2), do: with_step(d - 1)
          else_clauses = [clause(:a, expr(d - 1)), clause(Macro.var(:_, nil), expr(d - 1))]
          {:with, [], steps ++ [[do: expr(d - 1), else: else_clauses]]}

        16 ->
          op = Enum.random([:and, :or])
          {op, [], [bool_expr(), expr(d - 1)]}

        17 ->
          clauses = [
            clause(1, expr(d - 1)),
            clause(:a, expr(d - 1)),
            clause(Macro.var(:_, nil), expr(d - 1))
          ]

          fun = {:fn, [], clauses}
          quote(do: Enum.map([unquote(expr(d - 1))], unquote(fun)) |> hd())

        18 ->
          quote do
            try do
              toss(unquote(expr(d - 1)))
            rescue
              _ -> unquote(expr(d - 1))
            catch
              :throw, _ -> unquote(expr(d - 1))
            end
          end

        19 ->
          Process.put({__MODULE__, :receive}, true)

          quote do
            receive do
              1 -> unquote(expr(d - 1))
              :a -> unquote(expr(d - 1))
            after
              0 -> unquote(expr(d - 1))
            end
          end
      end
    end

    # A step with a literal pattern, a pattern with a guard, or a variable,
    # which Elixir compiles as `=`.
    defp with_step(d) do
      left =
        Enum.random([
          1,
          :a,
          {:when, [], [Macro.var(:v, nil), quote(do: is_integer(v))]},
          Macro.var(:w, nil)
        ])

      {:<-, [], [left, expr(d)]}
    end

    defp clause(pattern, body), do: {:->, [], [[pattern], body]}

    defp bool_expr do
      Enum.random([
        quote(do: unquote(var()) == 1),
        quote(do: is_integer(unquote(var()))),
        quote(do: is_nil(unquote(var())))
      ])
    end

    defp cond_expr(d), do: Enum.random([expr(d), quote(do: unquote(var()) == 1)])
    defp var, do: Macro.var(Enum.random(@vars), nil)
    defp leaf, do: Enum.random([var(), var(), 1, :a, nil, quote(do: id(unquote(var())))])

    def source(name, body) do
      body = Macro.to_string(body)

      """
      defmodule #{name} do
        def f(x, y) do
      #{body |> String.split("\n") |> Enum.map_join("\n", &("    " <> &1))}
        end

        defp id(v), do: v
        defp check(v) when is_integer(v), do: v
        defp toss(:a), do: throw(:a)
        defp toss(v), do: v
      end
      """
    end
  end

  @inputs for x <- [nil, :a, 0, 1, 3], y <- [nil, :a, 1], do: {x, y}

  def check_chunk(chunk) do
    check(fn bodies ->
      table = AstOracle.new_table()

      for {body, i} <- bodies, rem(i - 1, @chunks) == chunk do
        check_program(i, body, table, [:default])
      end
    end)
  end

  # Loads every program's modules in line coverage mode, as `mix cover`
  # does with `counts: false`.
  def check_counts_false do
    previous = :code.set_coverage_mode(:line)

    try do
      check(fn bodies ->
        bodies
        |> Task.async_stream(
          fn {body, i} -> check_program(i, body, AstOracle.new_table(), [:counts_false]) end,
          ordered: false,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, violations} -> violations end)
      end)
    after
      :code.set_coverage_mode(previous)
    end
  end

  defp check(fun) do
    programs = String.to_integer(System.get_env("GEN_PROGRAMS", "300"))
    seed = String.to_integer(System.get_env("GEN_SEED", "1"))
    :rand.seed(:exsss, {seed, seed, seed})
    bodies = for _ <- 1..programs, do: Gen.program(Enum.random(1..4))
    violations = bodies |> Enum.with_index(1) |> fun.() |> Enum.concat()

    if violations != [] do
      {kind, source, details} =
        Enum.min_by(violations, fn {_, source, _} -> byte_size(source) end)

      flunk(
        "#{length(violations)} violations with seed #{seed}, smallest failing program " <>
          "(#{kind}, #{inspect(details)}):\n#{source}"
      )
    end
  end

  # Each program has its own module names and is compiled from a file
  # under instrumented_root/0 with the transform, once per variant, and from
  # a file outside it without (plain and oracle).
  defp check_program(i, body, table, variants) do
    plain = :"Elixir.GenP#{i}"
    oracle = :"Elixir.GenO#{i}"
    file = Path.join([System.tmp_dir!(), "cover_generative", "gen_#{i}.ex"])

    [^plain] =
      compile_quiet(fn -> Code.compile_string(Gen.source(inspect(plain), body), file) end)

    AstOracle.reset(table)

    {quoted, regions, points} =
      AstOracle.instrument(Gen.source(inspect(oracle), body), file, table, steps: true)

    compile_quiet(fn -> Code.compile_quoted(quoted, file) end)

    expected = for {x, y} <- @inputs, do: outcome(fn -> plain.f(x, y) end)
    oracle_results = for {x, y} <- @inputs, do: outcome(fn -> oracle.f(x, y) end)
    hits = AstOracle.hits(table)
    purge([plain, oracle])

    oracle_semantic =
      if expected == oracle_results,
        do: [],
        else: [
          {:oracle_semantics, Gen.source("Gen", body), expected: expected, oracle: oracle_results}
        ]

    oracle_semantic ++
      Enum.flat_map(variants, fn variant ->
        check_variant(i, body, variant, expected, {regions, points, hits})
      end)
  end

  defp check_variant(i, body, variant, expected, {regions, points, hits}) do
    instrumented = :"Elixir.GenC#{i}#{variant}"
    source = Gen.source(inspect(instrumented), body)

    {[{^instrumented, _binary}] = binaries, _diagnostics} =
      Code.with_diagnostics(fn ->
        compile_string_instrumented_binaries(source, "gen_#{i}_#{variant}.ex")
      end)

    actual = for {x, y} <- @inputs, do: outcome(fn -> instrumented.f(x, y) end)
    counts = line_counts([instrumented])
    %{source: file, branches: branches} = Cover.Collect.module(instrumented)
    [table] = instrumented.module_info(:attributes)[Cover.Transform.attribute()]

    # Instrumented from its beam after compile, as `mix test --cover` does,
    # the module has the same probe table and counts the same.
    after_compile_table = load_after_compile(binaries)
    after_compile_actual = for {x, y} <- @inputs, do: outcome(fn -> instrumented.f(x, y) end)
    after_compile_counts = line_counts([instrumented])
    after_compile_module = Cover.Collect.module(instrumented)
    purge([instrumented])

    after_compile =
      if after_compile_table == %{instrumented => table} and after_compile_actual == actual and
           after_compile_counts == counts and after_compile_module.branches == branches,
         do: [],
         else: [{:after_compile, source, variant: variant}]

    lines = String.split(source, "\n")
    last = Enum.find_index(lines, &(&1 =~ "defp id")) + 1
    in_f? = fn line -> line > 2 and line < last end

    semantic =
      if expected == actual,
        do: [],
        else: [{:semantics, source, variant: variant, expected: expected, actual: actual}]

    cap = if variant == :counts_false, do: &min(&1, 1), else: & &1

    oracle_points =
      for %{line: line} = point <- points, in_f?.(line) do
        {line, point.construct, Enum.map(AstOracle.arm_counts(point, hits), cap)}
      end

    cover_points =
      for %{line: line} = point <- Map.fetch!(branches, file), in_f?.(line) do
        {line, point.construct, Enum.map(point.arms, & &1.count)}
      end

    # Points are matched by line and order on the line.
    arm_violations =
      if Enum.sort_by(oracle_points, &elem(&1, 0)) == cover_points,
        do: [],
        else: [{:arms, source, variant: variant, oracle: oracle_points, cover: cover_points}]

    count_violations = count_violations(source, regions, hits, counts, in_f?, cap)

    semantic ++ after_compile ++ arm_violations ++ count_violations
  end

  defp count_violations(source, regions, hits, counts, in_f?, cap) do
    lines = String.split(source, "\n")

    oracle_lines =
      regions
      |> Enum.uniq()
      |> Enum.filter(fn {line, _} -> in_f?.(line) end)
      |> Enum.group_by(&elem(&1, 0))
      |> Map.new(fn {line, positions} ->
        text = Enum.at(lines, line - 1)

        literal? =
          Enum.all?(positions, fn {_, column} ->
            String.slice(text, (column - 1)..-1//1) =~ ~r/^(:\w|\d|nil\b)/
          end)

        {line, {positions |> Enum.map(&Map.get(hits, &1, 0)) |> Enum.max() |> cap.(), literal?}}
      end)

    (Map.keys(oracle_lines) ++ Enum.filter(Map.keys(counts), in_f?))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn line ->
      case {oracle_lines[line], counts[line], oracle_lines[line + 1]} do
        {{count, _literal?}, count, _} -> []
        {{_count, true}, nil, _} -> []
        {nil, count, {count, true}} -> []
        {want, got, _} -> [{:count, source, line: line, oracle: want, cover: got}]
      end
    end)
  end

  defp compile_quiet(fun) do
    {result, _diagnostics} = Code.with_diagnostics(fn -> fun.() end)

    Enum.map(result, fn
      {module, _binary} -> module
      module -> module
    end)
  end

  # Messages a program sent itself and didn't receive are dropped, so each
  # call starts with the same mailbox.
  defp outcome(fun) do
    {:ok, fun.()}
  rescue
    e -> {:error, e.__struct__}
  after
    flush()
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end
end

for chunk <- 0..(Cover.GenerativeTest.chunks() - 1) do
  defmodule Module.concat(Cover.GenerativeTest, "Chunk#{chunk + 1}") do
    use ExUnit.Case, async: true

    @moduletag timeout: :infinity

    test "instrumented programs behave like plain ones and match the oracle" do
      Cover.GenerativeTest.check_chunk(unquote(chunk))
    end
  end
end

defmodule Cover.GenerativeTest.CountsFalse do
  use ExUnit.Case, async: false

  @moduletag timeout: :infinity

  test "with counts: false, lines and arms are 1 where the oracle counted them" do
    Cover.GenerativeTest.check_counts_false()
  end
end
