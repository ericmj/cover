# Ported from coverage-research/verification/oracle/ast_oracle.exs.
#
# AST-level line oracle: re-parses Elixir source with columns and literal
# positions (`literal_encoder`), inserts an ETS counter at the start of every
# statement, branch body, `->` clause body, right operand of ||/&&/and/or and
# pipeline stage (after its input is evaluated), and returns the quoted code
# plus the list of regions as {line, column}. Guards and patterns are untouched.
defmodule AstOracle do
  @table :oracle_hits

  def instrument(source, file) do
    Process.put(:regions, [])

    quoted =
      Code.string_to_quoted!(source,
        file: file,
        columns: true,
        literal_encoder: &{:ok, {:__block__, &2, [&1]}}
      )

    instrumented = quoted |> expr() |> Macro.postwalk(&unwrap/1)
    {instrumented, Process.get(:regions)}
  end

  def hits do
    @table |> :ets.tab2list() |> Map.new()
  end

  def reset do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table)
    :ets.new(@table, [:named_table, :public])
  end

  # Literal wrappers from the literal encoder are single-expression blocks.
  defp unwrap({:__block__, _, [x]}), do: x
  defp unwrap(x), do: x

  defp key({:__block__, _, [k]}), do: k
  defp key(k), do: k

  # A counter at the start of the original node, then the instrumented node.
  defp hit(node), do: hit_at(start(node), expr(node))

  # Where a region starts: its leftmost token.
  defp start({op, _, [left, _]}) when op in [:|>, :||, :&&, :and, :or, :., :<-, :=],
    do: start(left)

  defp start({{:., _, [left, _]}, _, _}), do: start(left)
  defp start({:__aliases__, meta, _}), do: {meta[:line], meta[:column]}
  defp start({_, meta, _}) when is_list(meta), do: {meta[:line], meta[:column]}

  defp body({:__block__, meta, [_, _ | _] = stmts}),
    do: {:__block__, meta, Enum.map(stmts, &hit/1)}

  defp body(single), do: hit(single)

  defp clause({:->, meta, [patterns, b]}), do: {:->, meta, [patterns, body(b)]}

  defp keyword_body(pairs) do
    Enum.map(pairs, fn {k, v} ->
      v =
        if is_list(v) and match?([{:->, _, _} | _], v), do: Enum.map(v, &clause/1), else: body(v)

      {k, v}
    end)
  end

  defp do_block?(list) when is_list(list),
    do: list != [] and Enum.all?(list, &match?({_, _}, &1)) and key(elem(hd(list), 0)) == :do

  defp do_block?(_), do: false

  # Definitions: leave the head and guards alone, instrument the body.
  defp expr({kind, meta, [head, kw]}) when kind in [:def, :defp, :defmacro, :defmacrop] do
    if do_block?(kw), do: {kind, meta, [head, keyword_body(kw)]}, else: {kind, meta, [head, kw]}
  end

  defp expr({:defmodule, meta, [name, kw]}) do
    [{k, b}] = kw

    stmts =
      case b do
        {:__block__, m, list} when is_list(list) and length(list) > 1 ->
          {:__block__, m, Enum.map(list, &expr/1)}

        other ->
          expr(other)
      end

    {:defmodule, meta, [name, [{k, stmts}]]}
  end

  defp expr({:|>, _meta, [left, right]}) do
    var = Macro.unique_var(:stage, __MODULE__)
    piped = Macro.pipe(var, expr(right), 0)

    quote do
      unquote(var) = unquote(expr(left))
      unquote(hit_at(start(right), piped))
    end
  end

  defp expr({op, meta, [left, right]}) when op in [:||, :&&, :and, :or] do
    {op, meta, [expr(left), hit(right)]}
  end

  defp expr({:fn, meta, clauses}), do: {:fn, meta, Enum.map(clauses, &clause/1)}

  defp expr({name, meta, args}) when is_list(args) do
    {init, last} = Enum.split(args, -1)

    case last do
      [kw] ->
        if do_block?(kw) do
          {expr_head(name), meta, Enum.map(init, &expr/1) ++ [keyword_body(kw)]}
        else
          {expr_head(name), meta, Enum.map(args, &expr/1)}
        end

      [] ->
        {expr_head(name), meta, []}
    end
  end

  defp expr({left, right}), do: {expr(left), expr(right)}
  defp expr(list) when is_list(list), do: Enum.map(list, &expr/1)
  defp expr(other), do: other

  defp expr_head(name) when is_atom(name), do: name
  defp expr_head(name), do: expr(name)

  defp hit_at(pos, node) do
    Process.put(:regions, [pos | Process.get(:regions)])

    bump =
      quote do
        :ets.update_counter(
          unquote(@table),
          unquote(Macro.escape(pos)),
          1,
          {unquote(Macro.escape(pos)), 0}
        )
      end

    {:__block__, [], [bump, node]}
  end
end
