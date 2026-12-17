defmodule Cover.GenerativeTest do
  # Adapted from coverage-research/verification/generative/gen.exs. Random
  # functions built from nested if/case/||/&&/pipelines/fn/try/for are
  # compiled three times (plain, with Cover's transform, with the AST oracle)
  # and run on every input pair.
  #
  # Checked for every program:
  #
  #   * semantics: the plain and instrumented builds return the same values
  #     and raise the same exceptions on every input
  #   * counts: on every line of f/2, Cover's count (the times the line was
  #     entered) equals the largest count of the line's oracle regions, and a
  #     line without regions has no probe. The largest count is the line's
  #     first region to run: the generator's lists have one element, so no
  #     region on a line runs more often than the one that entered the line.
  #     A line whose regions are all literals is exempt when Cover has no
  #     probe there: literals have no position in the expanded AST, so their
  #     count goes to the enclosing clause's line (design.md 3.2). That line
  #     (a `->` written on the line before the literal) may then have a count
  #     without a region, if it equals the literal's count.
  #
  # GEN_PROGRAMS and GEN_SEED change the number of programs and the seed.
  # The programs are checked in @chunks test modules, which run in parallel:
  # each generates the whole sequence from the seed and checks every
  # @chunks-th program.
  import ExUnit.Assertions
  import Cover.TestHelpers

  @chunks 8

  def chunks, do: @chunks

  defmodule Gen do
    @vars [:x, :y]

    def program(depth) do
      stmts = for _ <- 1..Enum.random(1..2), do: expr(depth)
      {:__block__, [], stmts}
    end

    def expr(0), do: leaf()

    def expr(d) do
      case Enum.random(1..11) do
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
      end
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
      end
      """
    end
  end

  @inputs for x <- [nil, :a, 0, 1, 3], y <- [nil, :a, 1], do: {x, y}

  def check_chunk(chunk) do
    programs = String.to_integer(System.get_env("GEN_PROGRAMS", "300"))
    seed = String.to_integer(System.get_env("GEN_SEED", "1"))
    :rand.seed(:exsss, {seed, seed, seed})
    bodies = for _ <- 1..programs, do: Gen.program(Enum.random(1..4))
    table = AstOracle.new_table()

    violations =
      for {body, i} <- Enum.with_index(bodies, 1), rem(i - 1, @chunks) == chunk do
        check_program(i, body, table)
      end
      |> Enum.concat()

    checked = Enum.count(1..programs, &(rem(&1 - 1, @chunks) == chunk))

    IO.puts(
      "\ngenerative: seed #{seed}, #{checked} of #{programs} programs (chunk #{chunk + 1} " <>
        "of #{@chunks}), #{length(@inputs)} inputs each, #{length(violations)} violations"
    )

    if violations != [] do
      {kind, source, details} =
        Enum.min_by(violations, fn {_, source, _} -> byte_size(source) end)

      IO.puts("smallest failing program (#{kind}, #{inspect(details)}):\n#{source}")
    end

    assert violations == []
  end

  # Each program has its own module names and is compiled from a file
  # under instrumented_root/0 with the transform, and from a file outside it
  # without (plain and oracle).
  defp check_program(i, body, table) do
    plain = :"Elixir.GenP#{i}"
    instrumented = :"Elixir.GenC#{i}"
    oracle = :"Elixir.GenO#{i}"
    source = Gen.source(inspect(instrumented), body)
    file = Path.join([System.tmp_dir!(), "cover_generative", "gen_#{i}.ex"])

    [^plain] =
      compile_quiet(fn -> Code.compile_string(Gen.source(inspect(plain), body), file) end)

    [^instrumented] =
      compile_quiet(fn -> compile_string_instrumented(source, "gen_#{i}.ex") end)

    AstOracle.reset(table)
    {quoted, regions} = AstOracle.instrument(Gen.source(inspect(oracle), body), file, table)
    compile_quiet(fn -> Code.compile_quoted(quoted, file) end)

    expected = for {x, y} <- @inputs, do: outcome(fn -> plain.f(x, y) end)
    actual = for {x, y} <- @inputs, do: outcome(fn -> instrumented.f(x, y) end)
    oracle_results = for {x, y} <- @inputs, do: outcome(fn -> oracle.f(x, y) end)
    hits = AstOracle.hits(table)
    counts = line_counts([instrumented])
    purge([plain, instrumented, oracle])

    lines = String.split(source, "\n")
    last = Enum.find_index(lines, &(&1 =~ "defp id")) + 1
    in_f? = fn line -> line > 2 and line < last end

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

        {line, {positions |> Enum.map(&Map.get(hits, &1, 0)) |> Enum.max(), literal?}}
      end)

    semantic =
      if expected == actual and expected == oracle_results,
        do: [],
        else: [{:semantics, source, expected: expected, actual: actual}]

    count_violations =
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

    semantic ++ count_violations
  end

  defp compile_quiet(fun) do
    {result, _diagnostics} = Code.with_diagnostics(fn -> fun.() end)

    Enum.map(result, fn
      {module, _binary} -> module
      module -> module
    end)
  end

  defp outcome(fun) do
    {:ok, fun.()}
  rescue
    e -> {:error, e.__struct__}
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
