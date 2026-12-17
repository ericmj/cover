defmodule Cover.Instrument do
  @moduledoc false

  # Inserts line probes into the expanded Elixir definitions of a module.
  #
  # A probe is a call to `:cover_probe.hit(id)`, or `:cover_probe.hit(id, expr)`
  # for a probe that fires after `expr` is evaluated. Cover.Transform replaces
  # both with `executable_line` after translation to Erlang. Probes go on:
  #
  #   * every statement of a body (`def` clauses, `->` clauses, `do`/`else`/
  #     `after`/`rescue`/`catch` blocks), at the statement's first line
  #   * every call on a line no earlier probe of the same straight-line path
  #     covers, after its first argument is evaluated, so a pipeline stage
  #     only counts once its input exists
  #   * `cond` conditions, `with` clauses, `for` generators and filters
  #
  # A probe is skipped when an earlier probe on the same path already counts
  # its {file, line}, so a line's count is the number of times execution
  # entered it. Literal bodies carry no metadata, so their probe goes on the
  # enclosing clause's line.
  # TODO: put literal branches on their own line once Elixir records positions for keywords and operands (design.md 7.3)

  @marker :cover_probe

  @doc """
  Instruments `definitions` (the `definitions` of an `elixir_v1` debug info
  map). `file` is the module's source file and `include?` decides whether a
  definition whose code comes from another file (`location: :keep`) is
  instrumented.

  Returns the new definitions and the probes as `[{id, file, line}]` in id
  order.
  """
  def definitions(definitions, file, include?) do
    Process.put({__MODULE__, :probes}, {0, []})

    try do
      definitions = Enum.map(definitions, &definition(&1, file, include?))
      {_count, probes} = Process.get({__MODULE__, :probes})
      {definitions, Enum.reverse(probes)}
    after
      Process.delete({__MODULE__, :probes})
      Process.delete({__MODULE__, :file})
    end
  end

  def marker, do: @marker

  # Macros run at compile time; their counts belong to compile-time coverage.
  defp definition({_tuple, kind, _meta, _clauses} = definition, _file, _include?)
       when kind in [:defmacro, :defmacrop],
       do: definition

  defp definition({tuple, kind, meta, clauses} = definition, file, include?) do
    file =
      case Keyword.get(meta, :file) do
        {other, _line} -> other
        nil -> file
      end

    if include?.(file) do
      Process.put({__MODULE__, :file}, file)
      {tuple, kind, meta, Enum.map(clauses, &def_clause/1)}
    else
      definition
    end
  end

  # Clauses generated for default arguments only call the full clause.
  defp def_clause({_meta, _args, _guards, {:super, super_meta, _}} = clause) do
    if Keyword.get(super_meta, :default), do: clause, else: instrument_def_clause(clause)
  end

  defp def_clause(clause), do: instrument_def_clause(clause)

  defp instrument_def_clause({meta, args, guards, body}) do
    {body, _seen} = body(body, line(meta), MapSet.new())
    {meta, args, guards, body}
  end

  ## Bodies

  # A variable from a macro's context as a whole body is code the macro
  # generated to pass a value through (the truthy clause of `||`, for
  # example), not code the user wrote.
  defp body({name, _meta, context} = var, _fallback, seen)
       when is_atom(name) and is_atom(context) and context != nil,
       do: {var, seen}

  defp body(ast, fallback, seen) do
    {statements, meta} =
      case ast do
        {:__block__, meta, statements} when is_list(statements) -> {statements, meta}
        other -> {[other], []}
      end

    {statements, {_line, seen}} =
      Enum.flat_map_reduce(statements, {fallback, seen}, fn statement, {previous, seen} ->
        line = start_line(statement) || previous
        {probe, seen} = probe(line, seen)
        {statement, seen} = expr(statement, seen)
        {List.wrap(probe) ++ [statement], {line, seen}}
      end)

    case statements do
      [single] -> {single, seen}
      _ -> {{:__block__, meta, statements}, seen}
    end
  end

  defp clauses(clauses, seen) when is_list(clauses) do
    Enum.map(clauses, fn {:->, meta, [head, body]} ->
      {body, _seen} = body(body, line(meta), seen)
      {:->, meta, [head, body]}
    end)
  end

  # An expression that starts a step of a chain (a `with` clause, a `for`
  # generator or filter, a `cond` condition) gets a probe before it runs.
  defp step(ast, fallback, seen) do
    case start_line(ast) || fallback do
      nil ->
        expr(ast, seen)

      line ->
        {probe, seen} = probe(line, seen)
        {ast, seen} = expr(ast, seen)

        case probe do
          nil -> {ast, seen}
          probe -> {{:__block__, [], [probe, ast]}, seen}
        end
    end
  end

  ## Expressions
  #
  # expr/2 returns the instrumented expression and the set of lines that
  # probes on every path through it have counted.

  defp expr({:__block__, meta, statements} = block, seen) when is_list(statements) do
    body(block, line(meta), seen)
  end

  defp expr({:=, meta, [left, right]}, seen) do
    {right, seen} = expr(right, seen)
    {{:=, meta, [left, right]}, seen}
  end

  defp expr({:case, meta, [subject, opts]}, seen) do
    {subject, seen} = expr(subject, seen)
    opts = Keyword.update!(opts, :do, &clauses(&1, seen))
    {{:case, meta, [subject, opts]}, seen}
  end

  defp expr({:cond, meta, [[do: clauses]]}, seen) do
    {clauses, _seen} =
      Enum.map_reduce(clauses, seen, fn {:->, clause_meta, [[condition], body]}, seen ->
        {condition, seen} =
          if literal?(condition),
            do: {condition, seen},
            else: step(condition, line(clause_meta), seen)

        {body, _} = body(body, line(clause_meta), seen)
        {{:->, clause_meta, [[condition], body]}, seen}
      end)

    {{:cond, meta, [[do: clauses]]}, seen}
  end

  defp expr({:receive, meta, [opts]}, seen) do
    opts =
      Enum.map(opts, fn
        {:do, clauses} when is_list(clauses) ->
          {:do, clauses(clauses, seen)}

        {:after, [{:->, after_meta, [[timeout], body]}]} ->
          {timeout, timeout_seen} = expr(timeout, seen)
          {body, _} = body(body, line(after_meta), timeout_seen)
          {:after, [{:->, after_meta, [[timeout], body]}]}

        other ->
          other
      end)

    {{:receive, meta, [opts]}, seen}
  end

  defp expr({:try, meta, [opts]}, seen) do
    opts =
      Enum.map(opts, fn
        {key, clauses} when key in [:rescue, :catch, :else] -> {key, clauses(clauses, seen)}
        {key, body} when key in [:do, :after] -> {key, elem(body(body, line(meta), seen), 0)}
      end)

    {{:try, meta, [opts]}, seen}
  end

  defp expr({:with, meta, args}, seen) do
    {steps, [opts]} = Enum.split(args, -1)

    {steps, steps_seen} =
      Enum.map_reduce(steps, seen, fn
        {:<-, step_meta, [left, right]}, seen ->
          line = min_line(line(step_meta), start_line(left))
          {right, seen} = step(right, line, seen)
          {{:<-, step_meta, [left, right]}, seen}

        other, seen ->
          step(other, nil, seen)
      end)

    opts =
      Enum.map(opts, fn
        {:do, body} -> {:do, elem(body(body, line(meta), steps_seen), 0)}
        {:else, clauses} -> {:else, clauses(clauses, seen)}
      end)

    {{:with, meta, steps ++ [opts]}, seen}
  end

  defp expr({:for, meta, args}, seen) do
    {steps, [opts]} = Enum.split(args, -1)

    {steps, steps_seen} =
      Enum.map_reduce(steps, seen, fn
        {:<-, step_meta, [left, right]}, seen ->
          line = min_line(line(step_meta), start_line(left))
          {right, seen} = step(right, line, seen)
          {{:<-, step_meta, [left, right]}, seen}

        {:<<>>, bin_meta, [{:<-, step_meta, [left, right]}]}, seen ->
          line = min_line(line(step_meta), start_line(left))
          {right, seen} = step(right, line, seen)
          {{:<<>>, bin_meta, [{:<-, step_meta, [left, right]}]}, seen}

        filter, seen ->
          step(filter, nil, seen)
      end)

    reduce? = Keyword.has_key?(opts, :reduce)

    opts =
      Enum.map(opts, fn
        {:do, clauses} when reduce? -> {:do, clauses(clauses, steps_seen)}
        {:do, body} -> {:do, elem(body(body, line(meta), steps_seen), 0)}
        {key, value} when key in [:into, :reduce] -> {key, elem(expr(value, seen), 0)}
        other -> other
      end)

    {{:for, meta, steps ++ [opts]}, seen}
  end

  defp expr({:fn, meta, clauses}, seen) do
    {{:fn, meta, clauses(clauses, seen)}, seen}
  end

  # Captures, pins and environment variables evaluate no user code.
  defp expr({form, _meta, _args} = ast, seen) when form in [:&, :^, :__CALLER__, :__STACKTRACE__],
    do: {ast, seen}

  defp expr({:%{}, meta, args}, seen) do
    {args, seen} =
      Enum.map_reduce(args, seen, fn
        {:|, update_meta, [map, pairs]}, seen ->
          {map, seen} = expr(map, seen)
          {pairs, seen} = pairs(pairs, seen)
          {{:|, update_meta, [map, pairs]}, seen}

        {key, value}, seen ->
          {value, seen} = expr(value, seen)
          {{key, value}, seen}
      end)

    {{:%{}, meta, args}, seen}
  end

  defp expr({:%, meta, [struct, map]}, seen) do
    {map, seen} = expr(map, seen)
    {{:%, meta, [struct, map]}, seen}
  end

  defp expr({:{}, meta, args}, seen) when is_list(args) do
    {args, seen} = Enum.map_reduce(args, seen, &expr/2)
    {{:{}, meta, args}, seen}
  end

  defp expr({:<<>>, meta, args}, seen) when is_list(args) do
    {args, seen} =
      Enum.map_reduce(args, seen, fn
        {:"::", segment_meta, [value, type]}, seen ->
          {value, seen} = expr(value, seen)
          {{:"::", segment_meta, [value, type]}, seen}

        other, seen ->
          {other, seen}
      end)

    {{:<<>>, meta, args}, seen}
  end

  # Variables.
  defp expr({name, _meta, context} = ast, seen) when is_atom(name) and is_atom(context),
    do: {ast, seen}

  # Remote calls, including map field access (`map.field`).
  defp expr({{:., dot_meta, [left, right]}, meta, args}, seen)
       when is_atom(right) and is_list(args) do
    {left, seen} = if is_atom(left), do: {left, seen}, else: expr(left, seen)
    {args, seen} = Enum.map_reduce(args, seen, &expr/2)
    call({{:., dot_meta, [left, right]}, meta, args}, seen)
  end

  # Anonymous function calls.
  defp expr({{:., dot_meta, [fun]}, meta, args}, seen) when is_list(args) do
    {fun, seen} = expr(fun, seen)
    {args, seen} = Enum.map_reduce(args, seen, &expr/2)
    call({{:., dot_meta, [fun]}, meta, args}, seen)
  end

  # Local calls and `super`.
  defp expr({name, meta, args}, seen) when is_atom(name) and is_list(meta) and is_list(args) do
    {args, seen} = Enum.map_reduce(args, seen, &expr/2)
    call({name, meta, args}, seen)
  end

  defp expr({left, right}, seen) do
    {left, seen} = expr(left, seen)
    {right, seen} = expr(right, seen)
    {{left, right}, seen}
  end

  defp expr(list, seen) when is_list(list) do
    Enum.map_reduce(list, seen, fn
      {:|, meta, [head, tail]}, seen ->
        {head, seen} = expr(head, seen)
        {tail, seen} = expr(tail, seen)
        {{:|, meta, [head, tail]}, seen}

      other, seen ->
        expr(other, seen)
    end)
  end

  defp expr(other, seen), do: {other, seen}

  defp pairs(pairs, seen) when is_list(pairs) do
    Enum.map_reduce(pairs, seen, fn {key, value}, seen ->
      {value, seen} = expr(value, seen)
      {{key, value}, seen}
    end)
  end

  defp pairs(other, seen), do: expr(other, seen)

  # A call on a line no earlier probe on this path counted gets a probe that
  # fires after its first argument is evaluated and before the call.
  defp call({_, meta, args} = call, seen) do
    case probe(line(meta), seen) do
      {nil, seen} ->
        {call, seen}

      {{_, probe_meta, [id]} = probe, seen} ->
        case args do
          [] ->
            {{:__block__, [], [probe, call]}, seen}

          [first | rest] ->
            after_first = {{:., [], [@marker, :hit]}, probe_meta, [id, first]}
            {put_elem(call, 2, [after_first | rest]), seen}
        end
    end
  end

  ## Probes

  defp probe(nil, seen), do: {nil, seen}

  defp probe(line, seen) do
    file = Process.get({__MODULE__, :file})

    if MapSet.member?(seen, {file, line}) do
      {nil, seen}
    else
      {count, probes} = Process.get({__MODULE__, :probes})
      id = count + 1
      Process.put({__MODULE__, :probes}, {id, [{id, file, line} | probes]})
      {{{:., [], [@marker, :hit]}, [line: line], [id]}, MapSet.put(seen, {file, line})}
    end
  end

  ## Positions

  defp line(meta) do
    case Keyword.get(meta, :line) do
      line when is_integer(line) and line > 0 -> line
      _ -> nil
    end
  end

  defp literal?(ast), do: not is_tuple(ast) and not is_list(ast)

  defp min_line(nil, other), do: other
  defp min_line(other, nil), do: other
  defp min_line(left, right), do: min(left, right)

  # The first line of an expression: its own line or the first line of the
  # sub-expression written first (a pipeline's input, the left side of `=`).
  @doc false
  def start_line({:__block__, meta, [first | _]}), do: start_line(first) || line(meta)
  def start_line({:=, meta, [left, _]}), do: min_line(line(meta), start_line(left))
  def start_line({:case, meta, [subject, _]}), do: min_line(line(meta), start_line(subject))

  def start_line({{:., _, [left, _]}, meta, args}) when is_list(args) do
    left = if is_atom(left), do: nil, else: start_line(left)
    min_line(min_line(line(meta), left), first_arg_line(args))
  end

  def start_line({{:., _, [fun]}, meta, args}) when is_list(args),
    do: min_line(line(meta), start_line(fun))

  def start_line({name, meta, args}) when is_atom(name) and is_list(meta) and is_list(args) do
    if name in [:fn, :cond, :receive, :try, :with, :for, :&],
      do: line(meta),
      else: min_line(line(meta), first_arg_line(args))
  end

  def start_line({name, meta, context}) when is_atom(name) and is_atom(context), do: line(meta)
  def start_line({left, right}), do: start_line(left) || start_line(right)
  def start_line([{:|, _, [head, _]} | _]), do: start_line(head)
  def start_line([head | _]), do: start_line(head)
  def start_line(_), do: nil

  defp first_arg_line([first | _]), do: start_line(first)
  defp first_arg_line([]), do: nil
end
