# Ported from coverage-research/verification/oracle/ast_oracle.exs.
#
# AST-level line oracle: re-parses Elixir source with columns and literal
# positions (`literal_encoder`), inserts a counter in the ETS table `table`
# (from new_table/0) at the start of every statement, branch body, `->` clause
# body, right operand of ||/&&/and/or and pipeline stage (after its input is
# evaluated), and returns the quoted code plus the list of regions as
# {line, column}. Guards and patterns are untouched.
#
# Added in this project: an argument of a call that starts on a later line
# than the call is a region too. A call there counts when its first argument
# starts if that is on the call's line, and after its first argument is
# evaluated otherwise (like a pipeline stage); a branching construct (if,
# case, ||, fn, ...) counts before it runs. A ||/&&/and/or operator written on a later
# line than its left operand starts counts on its own line once the left
# operand is evaluated.
defmodule AstOracle do
  @branching [:if, :unless, :case, :cond, :try, :receive, :with, :for, :fn, :||, :&&, :and, :or]
  # Nodes whose arguments are patterns, guards or names, not evaluated code
  # on the node's line.
  @no_line_args [:__aliases__, :__block__, :when, :->, :., :&, :^, :"::", :|>] ++
                  [:defmodule, :def, :defp, :defmacro, :defmacrop]
  @not_calls [
    :__aliases__,
    :__block__,
    :<-,
    :when,
    :->,
    :=,
    :|>,
    :.,
    :&,
    :^,
    :{},
    :%{},
    :%,
    :<<>>,
    :"::",
    :|,
    :defmodule,
    :def,
    :defp,
    :defmacro,
    :defmacrop
  ]

  def instrument(source, file, table) do
    Process.put(:regions, [])
    Process.put(:oracle_table, table)

    quoted =
      Code.string_to_quoted!(source,
        file: file,
        columns: true,
        literal_encoder: &{:ok, {:__block__, &2, [&1]}}
      )

    instrumented = quoted |> expr() |> Macro.postwalk(&unwrap/1)
    {instrumented, Process.get(:regions)}
  end

  # A table for the counters, owned by the calling process. Each table has
  # its own name, so tests running in parallel count separately.
  def new_table do
    name = :"Elixir.AstOracle.Hits#{System.unique_integer([:positive])}"
    :ets.new(name, [:named_table, :public])
  end

  def hits(table) do
    table |> :ets.tab2list() |> Map.new()
  end

  def reset(table), do: :ets.delete_all_objects(table)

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

  defp expr({:|>, _meta, [left, right]}), do: pipe(expr(left), right)

  defp expr({op, meta, [left, right]} = node) when op in [:||, :&&, :and, :or] do
    {start_line, _} = start(node)

    if meta[:line] == start_line do
      {op, meta, [expr(left), hit(right)]}
    else
      # The operator is on a later line than its left operand: it runs, on its
      # own line, once the left operand is evaluated.
      var = Macro.unique_var(:left, __MODULE__)
      {:__block__, _, [bump, _]} = hit_at({meta[:line], meta[:column]}, nil)
      left = {:__block__, [], [{:=, [], [var, expr(left)]}, bump, var]}
      {op, meta, [left, hit(right)]}
    end
  end

  defp expr({:fn, meta, clauses}), do: {:fn, meta, Enum.map(clauses, &clause/1)}

  defp expr({name, meta, args}) when is_list(args) do
    {init, last} = Enum.split(args, -1)
    line = if is_atom(name) and name in @no_line_args, do: nil, else: meta[:line]

    case last do
      [kw] ->
        if do_block?(kw) do
          {expr_head(name), meta, Enum.map(init, &arg(&1, line)) ++ [keyword_body(kw)]}
        else
          {expr_head(name), meta, Enum.map(args, &arg(&1, line))}
        end

      [] ->
        {expr_head(name), meta, []}
    end
  end

  defp expr({left, right}), do: {expr(left), expr(right)}
  defp expr(list) when is_list(list), do: Enum.map(list, &expr/1)
  defp expr(other), do: other

  defp pipe(left, right) do
    var = Macro.unique_var(:stage, __MODULE__)
    piped = Macro.pipe(var, expr(right), 0)

    quote do
      unquote(var) = unquote(left)
      unquote(hit_at(start(right), piped))
    end
  end

  # An argument that starts on a later line than its call. A pipeline's input
  # is in the argument's position.
  defp arg(node, nil), do: expr(node)
  defp arg(list, parent) when is_list(list), do: Enum.map(list, &arg(&1, parent))
  defp arg({left, right}, parent), do: {arg(left, parent), arg(right, parent)}

  defp arg({:|>, _meta, [left, right]}, parent), do: pipe(arg(left, parent), right)

  # Lists and 2-tuples are wrapped by the literal encoder.
  defp arg({:__block__, meta, [literal]}, parent)
       when is_list(literal) or tuple_size(literal) == 2,
       do: {:__block__, meta, [arg(literal, parent)]}

  defp arg({:{}, meta, args}, parent) when is_list(args),
    do: {:{}, meta, Enum.map(args, &arg(&1, parent))}

  defp arg({name, meta, args} = node, parent) when is_list(meta) and is_list(args) do
    case meta[:line] do
      line when line in [nil, parent] -> expr(node)
      _ when is_atom(name) and name in @branching -> hit(node)
      _ when is_atom(name) and name in @not_calls -> expr(node)
      _ -> call_region(node)
    end
  end

  defp arg(node, _parent), do: expr(node)

  # A counter after the call's first argument is evaluated.
  defp call_region({name, meta, []} = node), do: hit_at(start(node), {expr_head(name), meta, []})

  # The call's line is entered when its first argument starts, if that is on
  # the same line, and otherwise once the first argument is evaluated.
  defp call_region({name, meta, [first | rest]} = node) do
    {first_line, _} = start(first)
    rest = Enum.map(rest, &arg(&1, meta[:line]))

    if first_line == meta[:line] do
      hit_at(start(node), {expr_head(name), meta, [arg(first, meta[:line]) | rest]})
    else
      var = Macro.unique_var(:arg, __MODULE__)
      {:__block__, _, [bump, _]} = hit_at(start(node), nil)
      first = {:__block__, [], [{:=, [], [var, arg(first, meta[:line])]}, bump, var]}
      {expr_head(name), meta, [first | rest]}
    end
  end

  defp expr_head(name) when is_atom(name), do: name
  defp expr_head(name), do: expr(name)

  defp hit_at(pos, node) do
    Process.put(:regions, [pos | Process.get(:regions)])

    bump =
      quote do
        :ets.update_counter(
          unquote(Process.get(:oracle_table)),
          unquote(Macro.escape(pos)),
          1,
          {unquote(Macro.escape(pos)), 0}
        )
      end

    {:__block__, [], [bump, node]}
  end
end
