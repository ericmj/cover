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
#
# Branch arms: each branch point, in the order the
# constructs start in the source (outer first), with a counter per arm in
# the table under `{:arm, point_id, arm_index}`. Clause bodies get a counter
# first; `if`/`unless` always get an `else`; `&&`/`||`/`and`/`or` are
# rewritten to the `case` Kernel generates; a `with` step with a pattern
# checks a renamed copy of the pattern against the right side's value; a
# `cond` whose last condition isn't a truthy atom gets a last clause that
# counts "no clause matched" and raises CondClauseError. Points with fewer
# than two arms are left out, as Cover does.
#
# Before Elixir 1.20, `if`, `unless`, `and`, `or`, `!` and `!!` whose
# condition returns a boolean are expanded to `false -> ...; true -> ...`
# without the marker that names the operator (`elixir_expand:expand_case/5`),
# so Cover reports them as `:case` points with a `false` and a `true` arm.
# The oracle does the same there, deciding whether a condition returns a
# boolean by the rules of `elixir_utils:returns_boolean/1` applied to the
# source.
#
# With `steps: true`, `cond` conditions and `with` steps also get a region
# counted before they're evaluated, which is when Cover counts their line
# (the generative test needs it; the golden fixtures annotate those lines
# with `# line:` instead).
defmodule AstOracle do
  @boolean_case Version.match?(System.version(), "< 1.20.0")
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

  @doc """
  Returns `{quoted, regions, points}`. Each point is
  `%{id: id, line: line, column: column, construct: construct, arms: positions}`
  where `positions` are the arms' `{line, column}`.
  """
  def instrument(source, file, table, opts \\ []) do
    Process.put(:regions, [])
    Process.put(:oracle_table, table)
    Process.put(:oracle_points, [])
    Process.put(:oracle_steps, Keyword.get(opts, :steps, false))

    quoted =
      Code.string_to_quoted!(source,
        file: file,
        columns: true,
        literal_encoder: &{:ok, {:__block__, &2, [&1]}}
      )

    instrumented = quoted |> expr() |> Macro.postwalk(&unwrap/1)
    {instrumented, Process.get(:regions), Enum.reverse(Process.get(:oracle_points))}
  end

  @doc """
  The arm counts of each point, from hits/1.
  """
  def arm_counts(point, hits) do
    for index <- 0..(length(point.arms) - 1), do: Map.get(hits, {:arm, point.id, index}, 0)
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
  defp start({{:., _, [fun]}, _, _}), do: start(fun)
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

  # Definitions: leave the head and guards alone, instrument the body. A
  # function with two or more clauses is a point at its first clause.
  defp expr({kind, meta, [head, kw]}) when kind in [:def, :defp, :defmacro, :defmacrop] do
    if do_block?(kw) do
      arm = next_def_clause(def_key(kind, head))
      kw = keyword_body(kw)

      kw =
        case arm do
          nil -> kw
          {id, index} -> kw_update(kw, :do, &prepend_arm(&1, id, index))
        end

      {kind, meta, [head, kw]}
    else
      {kind, meta, [head, kw]}
    end
  end

  defp expr({:defmodule, meta, [name, kw]}) do
    [{k, b}] = kw
    Process.put(:oracle_defs, def_groups(b))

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
    op_pos = pos(meta)
    right_pos = start(right)

    # A boolean left operand before Elixir 1.20 makes `and`/`or` a `case`
    # point with its `false` and `true` arms in clause order. Otherwise the
    # right operand's arm comes first.
    case? = op in [:and, :or] and boolean_case?(left)
    order = if op == :and and not case?, do: {1, 0}, else: {0, 1}

    arms = if op == :and and case?, do: [op_pos, right_pos], else: [right_pos, op_pos]

    id =
      cond do
        not kernel_point?(left) -> nil
        case? -> new_point(op_pos, :case, arms)
        true -> new_point(op_pos, op, arms)
      end

    if meta[:line] == start_line do
      boolean_case(op, id, expr(left), hit(right), order)
    else
      # The operator is on a later line than its left operand: it runs, on its
      # own line, once the left operand is evaluated.
      var = Macro.unique_var(:left, __MODULE__)
      {:__block__, _, [bump, _]} = hit_at({meta[:line], meta[:column]}, nil)
      left = {:__block__, [], [{:=, [], [var, expr(left)]}, bump, var]}
      boolean_case(op, id, left, hit(right), order)
    end
  end

  defp expr({:!, meta, [operand]} = node) do
    {value, double?} =
      case operand do
        {:!, _, [value]} -> {value, true}
        value -> {value, false}
      end

    if boolean_case?(value) and written_within?(value) do
      id = new_point(pos(meta), :case, [pos(meta), pos(meta)])
      {on_false, on_true} = if double?, do: {false, true}, else: {true, false}

      quote do
        case unquote(expr(value)) do
          false ->
            unquote(arm_hit(id, 0))
            unquote(on_false)

          true ->
            unquote(arm_hit(id, 1))
            unquote(on_true)
        end
      end
    else
      call_expr(node)
    end
  end

  defp expr({:fn, meta, clauses}) do
    id = clauses_point(pos(meta), :fn, clauses)
    {:fn, meta, clauses |> Enum.map(&clause/1) |> clause_arms(id, 0)}
  end

  defp expr({:case, meta, args} = node) when is_list(args) do
    clauses = kw_get(List.last(args), :do)
    id = clauses_point(pos(meta), :case, clauses)
    node |> call_expr() |> update_last_kw(:do, &clause_arms(&1, id, 0))
  end

  defp expr({:receive, meta, [kw]} = node) do
    clauses = List.wrap(kw_get(kw, :do))
    clauses = if Enum.all?(clauses, &match?({:->, _, _}, &1)), do: clauses, else: []
    after_clauses = kw_get(kw, :after) || []

    id =
      if length(clauses) + length(after_clauses) >= 2,
        do: new_point(pos(meta), :receive, Enum.map(clauses ++ after_clauses, &arrow_pos/1))

    node
    |> call_expr()
    |> update_last_kw(:do, &if(clauses == [], do: &1, else: clause_arms(&1, id, 0)))
    |> update_last_kw(:after, &clause_arms(&1, id, length(clauses)))
  end

  # Before Elixir 1.20, an `if` or `unless` whose bodies are `true` and
  # `false` and whose condition isn't a boolean expands to the same `case` as
  # `!!` or `!`, so it isn't a point.
  defp expr({op, _meta, [condition, kw]} = node)
       when @boolean_case and op in [:if, :unless] and is_list(kw) do
    if boolean_literal?(kw_get(kw, :do)) and boolean_literal?(kw_get(kw, :else)) and
         not returns_boolean?(condition),
       do: call_expr(node),
       else: if_expr(node)
  end

  defp expr({op, _meta, [_condition, kw]} = node) when op in [:if, :unless] and is_list(kw),
    do: if_expr(node)

  # Each condition is instrumented before its body, so points in it are
  # recorded in source order.
  defp expr({:cond, meta, [kw]}) do
    clauses = kw_get(kw, :do)
    {:->, _, [[last], _]} = List.last(clauses)
    last = key(last)
    no_match? = not (is_atom(last) and last not in [false, nil])
    positions = Enum.map(clauses, &arrow_pos/1) ++ if(no_match?, do: [pos(meta)], else: [])
    id = if length(positions) >= 2, do: new_point(pos(meta), :cond, positions)

    kw =
      kw_update(kw, :do, fn clauses ->
        clauses =
          Enum.map(clauses, fn {:->, m, [[condition], b]} ->
            condition =
              if Process.get(:oracle_steps) and not literal?(condition),
                do: hit(condition),
                else: expr(condition)

            {:->, m, [[condition], body(b)]}
          end)

        clauses = clause_arms(clauses, id, 0)

        if id && no_match? do
          raise_clause =
            quote do
              true ->
                unquote(arm_hit(id, length(clauses)))
                raise CondClauseError
            end

          clauses ++ raise_clause
        else
          clauses
        end
      end)

    {:cond, meta, [kw]}
  end

  defp expr({:with, meta, args}) when is_list(args) do
    {steps, [kw]} = Enum.split(args, -1)
    else_clauses = kw_get(kw, :else) || []
    else_id = clauses_point(pos(meta), :with, else_clauses)
    line = meta[:line]

    steps =
      Enum.map(steps, fn
        {:<-, step_meta, [left, _right]} = step ->
          id =
            if not var?(left),
              do: new_point(pos(step_meta), :<-, [pos(step_meta), pos(step_meta)])

          {:<-, step_meta, [left, right]} = arg(step, line)
          right = if id, do: match_arms(left, right, id), else: right
          right = if Process.get(:oracle_steps), do: bump_before(start(step), right), else: right
          {:<-, step_meta, [left, right]}

        other ->
          step = arg(other, line)
          if Process.get(:oracle_steps), do: bump_before(start(other), step), else: step
      end)

    kw = kw |> keyword_body() |> kw_update(:else, &clause_arms(&1, else_id, 0))
    {:with, meta, steps ++ [kw]}
  end

  defp expr({:try, meta, [kw]}) do
    handlers =
      for {k, clauses} <- kw, key(k) in [:rescue, :catch], clause <- clauses, do: clause

    id =
      if handlers != [],
        do: new_point(pos(meta), :try, [pos(meta) | Enum.map(handlers, &arrow_pos/1)])

    {kw, _index} =
      Enum.map_reduce(kw, 1, fn {k, v}, index ->
        case key(k) do
          :do when id != nil ->
            var = Macro.unique_var(:completed, __MODULE__)
            body = {:__block__, [], [{:=, [], [var, body(v)]}, arm_hit(id, 0), var]}
            {{k, body}, index}

          handler when handler in [:rescue, :catch] and id != nil ->
            {{k, v |> Enum.map(&clause/1) |> clause_arms(id, index)}, index + length(v)}

          :else ->
            [first | _] = v
            else_id = clauses_point(arrow_pos(first), :else, v)
            {{k, v |> Enum.map(&clause/1) |> clause_arms(else_id, 0)}, index}

          _ ->
            [{k, v}] = keyword_body([{k, v}])
            {{k, v}, index}
        end
      end)

    {:try, meta, [kw]}
  end

  defp expr({_name, _meta, args} = node) when is_list(args), do: call_expr(node)

  defp expr({left, right}), do: {expr(left), expr(right)}
  defp expr(list) when is_list(list), do: Enum.map(list, &expr/1)
  defp expr(other), do: other

  defp call_expr({name, meta, args}) do
    {init, last} = Enum.split(args, -1)
    line = if is_atom(name) and name in @no_line_args, do: nil, else: meta[:line]

    head = expr_head(name)

    case last do
      [kw] ->
        if do_block?(kw) do
          init = Enum.map(init, &arg(&1, line))
          {head, meta, init ++ [keyword_body(kw)]}
        else
          {head, meta, Enum.map(args, &arg(&1, line))}
        end

      [] ->
        {head, meta, []}
    end
  end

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
  # The call's parts are instrumented in the order they're written, so branch
  # points are recorded in source order.
  defp call_region({name, meta, [first | rest]} = node) do
    {first_line, _} = start(first)
    head = expr_head(name)
    first_arg = arg(first, meta[:line])
    rest = Enum.map(rest, &arg(&1, meta[:line]))

    if first_line == meta[:line] do
      hit_at(start(node), {head, meta, [first_arg | rest]})
    else
      var = Macro.unique_var(:arg, __MODULE__)
      {:__block__, _, [bump, _]} = hit_at(start(node), nil)
      first = {:__block__, [], [{:=, [], [var, first_arg]}, bump, var]}
      {head, meta, [first | rest]}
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

  defp if_expr({op, meta, [condition, kw]} = node) do
    do_body = kw_get(kw, :do)
    else_body = kw_get(kw, :else)
    {truthy, falsy} = if op == :if, do: {do_body, else_body}, else: {else_body, do_body}
    truthy_pos = body_pos(truthy, meta)
    falsy_pos = body_pos(falsy, meta)

    # The `case` before Elixir 1.20 has the false arm first.
    {id, truthy_index} =
      cond do
        not kernel_point?(condition) -> {nil, 0}
        boolean_case?(condition) -> {new_point(pos(meta), :case, [falsy_pos, truthy_pos]), 1}
        true -> {new_point(pos(meta), :if, [truthy_pos, falsy_pos]), 0}
      end

    falsy_index = 1 - truthy_index

    {do_index, else_index} =
      if op == :if, do: {truthy_index, falsy_index}, else: {falsy_index, truthy_index}

    {^op, meta, [condition, kw]} = call_expr(node)
    kw = if kw_get(kw, :else) == nil, do: kw ++ [else: nil], else: kw

    kw =
      kw
      |> kw_update(:do, &prepend_arm(&1, id, do_index))
      |> kw_update(:else, &prepend_arm(&1, id, else_index))

    {op, meta, [condition, kw]}
  end

  ## Branch points

  defp boolean_case?(condition), do: @boolean_case and returns_boolean?(condition)

  # Kernel's operators in the source are written by the user, and they're
  # points when Kernel gives its case the column of the call. Otherwise
  # they're points only when the user wrote part of what they branch on.
  defp kernel_point?(ast), do: Cover.TestHelpers.call_columns?() or written_within?(ast)

  # Whether the user wrote part of `ast` that keeps a column after expansion.
  # Literals, aliases and module attributes expand to literals, which have
  # none, and Kernel's operators to a case without one around their operands.
  defp written_within?({:__block__, _, [literal]}), do: written_within?(literal)
  defp written_within?({:@, _, _}), do: false
  defp written_within?({:__aliases__, _, _}), do: false

  defp written_within?({op, _, args}) when op in [:&&, :||, :and, :or, :!, :if, :unless],
    do: written_within?(args)

  defp written_within?({_, meta, _}) when is_list(meta), do: true
  defp written_within?({left, right}), do: written_within?(left) or written_within?(right)
  defp written_within?(list) when is_list(list), do: Enum.any?(list, &written_within?/1)
  defp written_within?(_literal), do: false

  defp boolean_literal?({:__block__, _, [literal]}), do: is_boolean(literal)
  defp boolean_literal?(_ast), do: false

  @comparisons [:==, :!=, :===, :!==, :<, :>, :<=, :>=]
  @type_checks [:is_atom, :is_binary, :is_bitstring, :is_boolean, :is_float] ++
                 [:is_function, :is_integer, :is_list, :is_number, :is_pid, :is_port] ++
                 [:is_reference, :is_tuple, :is_map, :is_nil]

  # Whether the expansion of `ast` returns a boolean by the rules of
  # elixir_utils:returns_boolean/1: comparisons, type checks, `not`, and
  # `and`/`or`/`!`/`if` whose results are all booleans.
  defp returns_boolean?({:__block__, _, [literal]}), do: is_boolean(literal)
  defp returns_boolean?({op, _, [_, _]}) when op in @comparisons, do: true
  defp returns_boolean?({name, _, [_]}) when name in @type_checks, do: true
  defp returns_boolean?({name, _, [_, _]}) when name in [:is_function, :is_map_key], do: true
  defp returns_boolean?({op, _, [_]}) when op in [:not, :!], do: true

  defp returns_boolean?({op, _, [left, right]}) when op in [:and, :or],
    do: returns_boolean?(left) and returns_boolean?(right)

  defp returns_boolean?({op, _, [_condition, kw]}) when op in [:if, :unless] and is_list(kw),
    do: returns_boolean?(kw_get(kw, :do)) and returns_boolean?(kw_get(kw, :else))

  defp returns_boolean?(_ast), do: false

  defp new_point({line, column}, construct, arms) do
    points = Process.get(:oracle_points)
    id = length(points)
    point = %{id: id, line: line, column: column, construct: construct, arms: arms}
    Process.put(:oracle_points, [point | points])
    id
  end

  defp clauses_point(position, construct, clauses) do
    if length(clauses) >= 2,
      do: new_point(position, construct, Enum.map(clauses, &arrow_pos/1))
  end

  defp arm_hit(nil, _index), do: nil

  defp arm_hit(id, index) do
    key = Macro.escape({:arm, id, index})

    quote do
      :ets.update_counter(unquote(Process.get(:oracle_table)), unquote(key), 1, {unquote(key), 0})
    end
  end

  defp prepend_arm(body, id, index), do: {:__block__, [], [arm_hit(id, index), body]}

  defp clause_arms(clauses, nil, _start), do: clauses

  defp clause_arms(clauses, id, start) do
    clauses
    |> Enum.with_index(start)
    |> Enum.map(fn {{:->, meta, [head, body]}, index} ->
      {:->, meta, [head, prepend_arm(body, id, index)]}
    end)
  end

  # The case Kernel generates for each operator, with an arm counter in the
  # clauses Cover reports.
  defp boolean_case(:&&, id, left, right, _order) do
    x = Macro.unique_var(:x, __MODULE__)

    quote do
      case unquote(left) do
        unquote(x) when unquote(x) in [false, nil] ->
          unquote(arm_hit(id, 1))
          unquote(x)

        _ ->
          unquote(arm_hit(id, 0))
          unquote(right)
      end
    end
  end

  defp boolean_case(:||, id, left, right, _order) do
    x = Macro.unique_var(:x, __MODULE__)

    quote do
      case unquote(left) do
        unquote(x) when unquote(x) in [false, nil] ->
          unquote(arm_hit(id, 0))
          unquote(right)

        unquote(x) ->
          unquote(arm_hit(id, 1))
          unquote(x)
      end
    end
  end

  # `order` is the arm indices of the `false` and `true` clauses.
  defp boolean_case(op, id, left, right, {false_arm, true_arm}) when op in [:and, :or] do
    other = Macro.unique_var(:other, __MODULE__)
    {on_false, on_true} = if op == :and, do: {false, right}, else: {right, true}

    quote do
      case unquote(left) do
        false ->
          unquote(arm_hit(id, false_arm))
          unquote(on_false)

        true ->
          unquote(arm_hit(id, true_arm))
          unquote(on_true)

        unquote(other) ->
          :erlang.error({:badbool, unquote(op), unquote(other)})
      end
    end
  end

  # Counts whether the step's value matches its pattern, through a copy of
  # the pattern whose variables don't bind the step's.
  defp match_arms(left, right, id) do
    value = Macro.unique_var(:value, __MODULE__)
    pattern = renamed_pattern(left)

    quote do
      unquote(value) = unquote(right)

      if match?(unquote(pattern), unquote(value)),
        do: unquote(arm_hit(id, 0)),
        else: unquote(arm_hit(id, 1))

      unquote(value)
    end
  end

  defp renamed_pattern({:when, meta, [pattern, guard]}) do
    used = vars(guard)
    rename = &rename_var(&1, used)
    {:when, meta, [Macro.prewalk(pattern, rename), Macro.prewalk(guard, rename)]}
  end

  defp renamed_pattern(pattern), do: Macro.prewalk(pattern, &rename_var(&1, MapSet.new()))

  defp rename_var({:^, _, _} = pin, _used), do: {:__oracle_pin__, pin}

  defp rename_var({name, meta, context} = var, used) when is_atom(name) and is_atom(context) do
    cond do
      name == :_ or String.starts_with?(Atom.to_string(name), "_") -> var
      MapSet.member?(used, name) -> {:"oracle_#{name}", meta, context}
      true -> {:_, meta, context}
    end
  end

  defp rename_var(other, _used), do: other

  defp vars(ast) do
    {_, vars} =
      Macro.prewalk(ast, MapSet.new(), fn
        {name, _, context} = var, acc when is_atom(name) and is_atom(context) ->
          {var, MapSet.put(acc, name)}

        other, acc ->
          {other, acc}
      end)

    vars
  end

  defp var?({name, _meta, context}) when is_atom(name) and is_atom(context), do: true
  defp var?(_ast), do: false

  defp literal?({:__block__, _, [literal]}), do: not is_tuple(literal) and not is_list(literal)
  defp literal?(_ast), do: false

  defp bump_before(position, ast) do
    {:__block__, _, [bump, _]} = hit_at(position, nil)
    {:__block__, [], [bump, ast]}
  end

  # The functions of a module by name and arity, each a list of the positions
  # of its clauses. A clause after `defoverridable` starts a new function.
  defp def_groups(body) do
    statements =
      case body do
        {:__block__, _, statements} when is_list(statements) -> statements
        other -> [other]
      end

    {groups, _open} =
      Enum.reduce(statements, {%{}, MapSet.new()}, fn
        {:defoverridable, _, _}, {groups, _open} ->
          {groups, MapSet.new()}

        {kind, _, [head, kw]}, {groups, open} when kind in [:def, :defp] ->
          if do_block?(kw) do
            {_name, meta, _args} = call_head(head)
            key = def_key(kind, head)

            groups =
              if key in open,
                do:
                  Map.update!(groups, key, &List.update_at(&1, -1, fn g -> g ++ [pos(meta)] end)),
                else: Map.update(groups, key, [[pos(meta)]], &(&1 ++ [[pos(meta)]]))

            {groups, MapSet.put(open, key)}
          else
            {groups, open}
          end

        _other, acc ->
          acc
      end)

    Process.put(:oracle_def_seen, %{})
    groups
  end

  defp def_key(kind, head) when kind in [:def, :defp] do
    {name, _meta, args} = call_head(head)
    {name, length(List.wrap(args))}
  end

  defp def_key(_kind, _head), do: nil

  defp call_head({:when, _, [head | _]}), do: call_head(head)
  defp call_head({name, meta, args}), do: {name, meta, args}

  # The point and arm index of the next clause of a function, or nil when
  # its function has one clause.
  defp next_def_clause(nil), do: nil

  defp next_def_clause(key) do
    groups = Map.get(Process.get(:oracle_defs, %{}), key, [])
    seen = Process.get(:oracle_def_seen, %{})
    {group, index, id} = Map.get(seen, key, {-1, 0, nil})

    {group, index, id} =
      if group >= 0 and index + 1 < length(Enum.at(groups, group)),
        do: {group, index + 1, id},
        else: {group + 1, 0, nil}

    positions = Enum.at(groups, group)

    id =
      if index == 0 and length(positions) >= 2,
        do: new_point(hd(positions), :def, positions),
        else: id

    Process.put(:oracle_def_seen, Map.put(seen, key, {group, index, id}))
    if id, do: {id, index}
  end

  defp pos(meta), do: {meta[:line], meta[:column]}
  defp arrow_pos({:->, meta, _}), do: pos(meta)

  # Where an arm's body starts, or the construct's position without one.
  defp body_pos(nil, meta), do: pos(meta)
  defp body_pos({:__block__, _, [first, _ | _]}, meta), do: body_pos(first, meta)
  defp body_pos(body, _meta), do: start(body)

  defp kw_get(kw, k) do
    Enum.find_value(kw, fn {key, value} -> if key(key) == k, do: value end)
  end

  defp kw_update(kw, k, fun) do
    Enum.map(kw, fn {key, value} ->
      if key(key) == k, do: {key, fun.(value)}, else: {key, value}
    end)
  end

  defp update_last_kw({name, meta, args}, k, fun) do
    {init, [kw]} = Enum.split(args, -1)
    {name, meta, init ++ [kw_update(kw, k, fun)]}
  end
end
