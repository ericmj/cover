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
  #   * a branching construct that starts on such a line (in an argument,
  #     for example), before it runs, and a `case` whose own line is such a
  #     line (the operator of a multi-line `&&`/`||`), after its subject
  #   * `cond` conditions, `with` clauses, `for` generators and filters
  #
  # A probe is skipped when an earlier probe on the same path already counts
  # its {file, line}, so a line's count is the number of times execution
  # entered it. When a probe that runs on every path goes on a line that a
  # probe in an earlier branch may have counted (a pipeline stage inside an
  # `&&` operand, on the line of the next `&&`), the earlier probe is removed,
  # so the line isn't counted twice in one evaluation. Literal bodies carry no
  # metadata, so their probe goes on the enclosing clause's line.
  # TODO: put literal branches on their own line once Elixir records positions for keywords and operands (design.md 7.3)

  @marker :cover_probe

  @doc """
  Instruments `definitions` (the `definitions` of an `elixir_v1` debug info
  map). `file` is the module's source file. `include?.(name_arity, file)`
  decides whether a definition is instrumented, where `file` is the file its
  code comes from (another file under `location: :keep`).

  Returns the new definitions and the probes as `[{id, file, line}]` in id
  order.
  """
  def definitions(definitions, file, include?) do
    Process.put({__MODULE__, :probes}, {0, []})
    Process.put({__MODULE__, :removed}, MapSet.new())

    try do
      definitions = Enum.map(definitions, &definition(&1, file, include?))
      {_count, probes} = Process.get({__MODULE__, :probes})
      remove_probes(definitions, Enum.reverse(probes), Process.get({__MODULE__, :removed}))
    after
      Process.delete({__MODULE__, :probes})
      Process.delete({__MODULE__, :removed})
      Process.delete({__MODULE__, :file})
    end
  end

  # Drops the probes in `removed` and numbers the others from 1 again.
  defp remove_probes(definitions, probes, removed) do
    if MapSet.size(removed) == 0 do
      {definitions, probes}
    else
      kept = Enum.reject(probes, fn {id, _, _} -> id in removed end)
      ids = kept |> Enum.with_index(1) |> Map.new(fn {{id, _, _}, new} -> {id, new} end)

      definitions =
        Enum.map(definitions, fn {tuple, kind, meta, clauses} ->
          clauses =
            Enum.map(clauses, fn {clause_meta, args, guards, body} ->
              {clause_meta, args, guards, Macro.postwalk(body, &renumber(&1, ids))}
            end)

          {tuple, kind, meta, clauses}
        end)

      probes = for {id, file, line} <- kept, do: {Map.fetch!(ids, id), file, line}
      {definitions, probes}
    end
  end

  defp renumber({{:., _, [@marker, :hit]} = dot, meta, [id | rest]}, ids) do
    case {ids, rest} do
      {%{^id => new}, _} -> {dot, meta, [new | rest]}
      {_, []} -> :__cover_removed__
      {_, [ast]} -> ast
    end
  end

  defp renumber({:__block__, meta, statements}, _ids) when is_list(statements) do
    case Enum.reject(statements, &(&1 == :__cover_removed__)) do
      [single] -> single
      statements -> {:__block__, meta, statements}
    end
  end

  defp renumber(ast, _ids), do: ast

  # Macros run at compile time; their counts belong to compile-time coverage.
  defp definition({_tuple, kind, _meta, _clauses} = definition, _file, _include?)
       when kind in [:defmacro, :defmacrop],
       do: definition

  # Elixir generates the whole body of __struct__/0,1, struct literals never
  # call them at runtime, and the compiler may run them from the module's
  # in-memory definitions while it's still compiling, so their counts would
  # depend on compile order.
  defp definition({{:__struct__, arity}, _kind, _meta, _clauses} = definition, _file, _include?)
       when arity in [0, 1],
       do: definition

  # Each clause has its own file: a macro with `location: :keep` can define
  # one clause of a function and the caller another.
  defp definition({tuple, kind, meta, clauses}, file, include?) do
    {tuple, kind, meta, Enum.map(clauses, &included_clause(&1, tuple, file, include?))}
  end

  defp included_clause({meta, _args, _guards, _body} = clause, tuple, file, include?) do
    # `location: :keep` and EEx store the file relative to the directory the
    # compiler runs in.
    file =
      case Keyword.get(meta, :file) do
        {other, _line} -> Path.expand(other)
        nil -> file
      end

    if include?.(tuple, file) do
      Process.put({__MODULE__, :file}, file)
      def_clause(clause)
    else
      clause
    end
  end

  # Clauses generated for default arguments only call the full clause, with
  # more arguments. A `super` the user writes takes as many arguments as its
  # clause.
  defp def_clause({_meta, args, _guards, {:super, _, super_args}} = clause)
       when length(super_args) > length(args),
       do: clause

  defp def_clause(clause), do: instrument_def_clause(clause)

  # A statement never starts before its clause's line: a macro can generate a
  # clause with `quote line:` around code without a line, which gets the line
  # of the macro's caller (Phoenix's routes get the `defmodule` line). Lines
  # from another file (`location: :keep`, `@file`) don't compare with the
  # clause's line.
  defp instrument_def_clause({meta, args, guards, body}) do
    floor = if Keyword.has_key?(meta, :file), do: nil, else: line(meta)
    {body, _seen} = body(body, clause_line(meta), %{}, floor)
    {meta, args, guards, body}
  end

  # Under `location: :keep` and `@file`, :line is the caller's line and :file
  # holds the line in the other file, which is 0 when `@file` gives no line
  # (EEx templates).
  defp clause_line(meta) do
    case Keyword.get(meta, :file) do
      {_file, line} -> line(line: line)
      nil -> line(meta)
    end
  end

  ## Bodies

  # A variable from a macro's context as a whole body is code the macro
  # generated to pass a value through (the truthy clause of `||`, for
  # example), not code the user wrote.
  defp body(ast, fallback, seen, floor \\ nil)

  defp body({name, _meta, context} = var, _fallback, seen, _floor)
       when is_atom(name) and is_atom(context) and context != nil,
       do: {var, seen}

  defp body(ast, fallback, seen, floor) do
    {statements, meta} =
      case ast do
        {:__block__, meta, statements} when is_list(statements) -> {statements, meta}
        other -> {[other], []}
      end

    {statements, {_line, seen}} =
      Enum.flat_map_reduce(statements, {fallback, seen}, fn statement, {previous, seen} ->
        line = max_line(start_line(statement), floor) || previous
        {probe, seen} = probe(line, seen)
        {statement, seen} = expr(statement, seen)
        {List.wrap(probe) ++ [statement], {line, seen}}
      end)

    case statements do
      [single] -> {single, seen}
      _ -> {{:__block__, meta, statements}, seen}
    end
  end

  # Clauses are branches: see branch/1 and merge/2.
  defp clauses(clauses, seen) when is_list(clauses) do
    {clauses, branches} =
      Enum.map_reduce(clauses, [], fn {:->, meta, [head, body]}, branches ->
        {body, body_seen} = body(body, line(meta), branch(seen))
        {{:->, meta, [head, body]}, [body_seen | branches]}
      end)

    {clauses, merge(seen, branches)}
  end

  # An expression that starts a step of a chain (a `with` clause, a `for`
  # generator or filter, a `cond` condition) gets a probe for `line` before
  # it runs.
  defp step(ast, line, seen) do
    {probe, seen} = probe(line, seen)
    {ast, seen} = expr(ast, seen)

    case probe do
      nil -> {ast, seen}
      probe -> {{:__block__, [], [probe, ast]}, seen}
    end
  end

  ## Expressions
  #
  # `seen` maps each {file, line} with a probe so far to `{:seen, ids}` when
  # one of the probes `ids` ran on every path, and to `{:maybe, ids}` when
  # they ran on some paths only (in a branch). expr/2 returns the
  # instrumented expression and `seen` after it.

  defp expr({:__block__, meta, statements} = block, seen) when is_list(statements) do
    body(block, line(meta), seen)
  end

  defp expr({:=, meta, [left, right]}, seen) do
    {right, seen} = expr(right, seen)
    {{:=, meta, [left, right]}, seen}
  end

  # A branching construct that starts on a line no probe counted yet (as an
  # argument, for example) gets a probe before it runs, so its line counts
  # the times it was evaluated and not the times one of its clauses ran.
  defp expr({form, _meta, args} = ast, seen)
       when form in [:case, :cond, :receive, :try, :with, :for, :fn] and is_list(args) do
    case probe(start_line(ast), seen) do
      {nil, seen} ->
        branching(ast, seen)

      {probe, seen} ->
        {ast, seen} = branching(ast, seen)
        {{:__block__, [], [probe, ast]}, seen}
    end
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
          {key, seen} = expr(key, seen)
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

  ## Branching constructs

  # A case whose own line comes after the line its subject starts on (the
  # operator line of a multi-line `&&`/`||`, a `|> case`) counts that line
  # once the subject is evaluated, which is when the operator runs. Probes in
  # the clauses on that line are then skipped, so nested `&&`/`||` on one
  # line count it once per evaluation.
  defp branching({:case, meta, [subject, opts]}, seen) do
    {subject, seen} = expr(subject, seen)

    {subject, seen} =
      case probe(line(meta), seen) do
        {nil, seen} -> {subject, seen}
        {{_, probe_meta, [id]}, seen} -> {after_probe(id, probe_meta, subject), seen}
      end

    {clauses, seen} = clauses(Keyword.fetch!(opts, :do), seen)
    {{:case, meta, [subject, Keyword.put(opts, :do, clauses)]}, seen}
  end

  # Conditions run one after the other until one is truthy, so each
  # condition counts as a branch of the ones before it.
  defp branching({:cond, meta, [[do: clauses]]}, seen) do
    {clauses, {_chain, branches}} =
      Enum.map_reduce(clauses, {branch(seen), []}, fn
        {:->, clause_meta, [[condition], body]}, {chain, branches} ->
          {condition, chain} =
            if literal?(condition),
              do: {condition, chain},
              else: step(condition, start_line(condition) || line(clause_meta), chain)

          {body, body_seen} = body(body, line(clause_meta), branch(chain))
          {{:->, clause_meta, [[condition], body]}, {chain, [chain, body_seen | branches]}}
      end)

    {{:cond, meta, [[do: clauses]]}, merge(seen, branches)}
  end

  defp branching({:receive, meta, [opts]}, seen) do
    {opts, branches} =
      Enum.map_reduce(opts, [], fn
        {:do, clauses}, branches when is_list(clauses) ->
          {clauses, clauses_seen} = clauses(clauses, seen)
          {{:do, clauses}, [clauses_seen | branches]}

        {:after, [{:->, after_meta, [[timeout], body]}]}, branches ->
          {timeout, timeout_seen} = expr(timeout, seen)
          {body, body_seen} = body(body, line(after_meta), branch(timeout_seen))
          {{:after, [{:->, after_meta, [[timeout], body]}]}, [body_seen | branches]}

        other, branches ->
          {other, branches}
      end)

    {{:receive, meta, [opts]}, merge(seen, branches)}
  end

  # Each part of a try may stop part way through, so each is a branch.
  defp branching({:try, meta, [opts]}, seen) do
    {opts, branches} =
      Enum.map_reduce(opts, [], fn
        {key, clauses}, branches when key in [:rescue, :catch, :else] ->
          {clauses, clauses_seen} = clauses(clauses, seen)
          {{key, clauses}, [clauses_seen | branches]}

        {key, body}, branches when key in [:do, :after] ->
          {body, body_seen} = body(body, line(meta), branch(seen))
          {{key, body}, [body_seen | branches]}
      end)

    {{:try, meta, [opts]}, merge(seen, branches)}
  end

  defp branching({:with, meta, args}, seen) do
    {steps, [opts]} = Enum.split(args, -1)

    {steps, {_next, step_seens}} =
      Enum.map_reduce(steps, {seen, []}, fn
        {:<-, step_meta, [left, right]}, {seen, step_seens} ->
          line = min_line(line(step_meta), start_line(left))
          {right, seen} = step(right, line, seen)
          {{:<-, step_meta, [left, right]}, {branch(seen), [seen | step_seens]}}

        other, {seen, step_seens} ->
          {other, seen} = step(other, start_line(other), seen)
          {other, {branch(seen), [seen | step_seens]}}
      end)

    # `with` without clauses (`with do: ...`) runs its body on every path.
    [steps_seen | _] = step_seens = if step_seens == [], do: [seen], else: step_seens

    {opts, branches} =
      Enum.map_reduce(opts, step_seens, fn
        {:do, body}, branches ->
          {body, body_seen} = body(body, line(meta), branch(steps_seen))
          {{:do, body}, [body_seen | branches]}

        {:else, clauses}, branches ->
          {clauses, clauses_seen} = clauses(clauses, seen)
          {{:else, clauses}, [clauses_seen | branches]}
      end)

    {{:with, meta, steps ++ [opts]}, merge(seen, branches)}
  end

  defp branching({:for, meta, args}, seen) do
    {steps, [opts]} = Enum.split(args, -1)

    {steps, steps_seen} =
      Enum.map_reduce(steps, branch(seen), fn
        {:<-, step_meta, [left, right]}, seen ->
          line = min_line(line(step_meta), start_line(left))
          {right, seen} = step(right, line, seen)
          {{:<-, step_meta, [left, right]}, seen}

        {:<<>>, bin_meta, [{:<-, step_meta, [left, right]}]}, seen ->
          line = min_line(line(step_meta), start_line(left))
          {right, seen} = step(right, line, seen)
          {{:<<>>, bin_meta, [{:<-, step_meta, [left, right]}]}, seen}

        filter, seen ->
          step(filter, start_line(filter), seen)
      end)

    reduce? = Keyword.has_key?(opts, :reduce)

    {opts, branches} =
      Enum.map_reduce(opts, [steps_seen], fn
        {:do, clauses}, branches when reduce? ->
          {clauses, clauses_seen} = clauses(clauses, steps_seen)
          {{:do, clauses}, [clauses_seen | branches]}

        {:do, body}, branches ->
          {body, body_seen} = body(body, line(meta), branch(steps_seen))
          {{:do, body}, [body_seen | branches]}

        {key, value}, branches when key in [:into, :reduce] ->
          {{key, elem(expr(value, seen), 0)}, branches}

        other, branches ->
          {other, branches}
      end)

    {{:for, meta, steps ++ [opts]}, merge(seen, branches)}
  end

  # A function body runs when the function is called, which may be any
  # number of times or later, so its probes never replace or are replaced by
  # probes outside it.
  defp branching({:fn, meta, clauses}, seen) do
    {clauses, _} = clauses(clauses, seen)
    {{:fn, meta, clauses}, seen}
  end

  defp pairs(pairs, seen) when is_list(pairs) do
    Enum.map_reduce(pairs, seen, fn {key, value}, seen ->
      {key, seen} = expr(key, seen)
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
            {put_elem(call, 2, [after_probe(id, probe_meta, first) | rest]), seen}
        end
    end
  end

  ## Probes

  # A probe that fires after `ast` is evaluated, returning its value.
  defp after_probe(id, meta, ast), do: {{:., [], [@marker, :hit]}, meta, [id, ast]}

  defp probe(nil, seen), do: {nil, seen}

  defp probe(line, seen) do
    key = {Process.get({__MODULE__, :file}), line}

    case seen do
      %{^key => {:seen, _}} ->
        {nil, seen}

      %{^key => {:maybe, ids}} ->
        Process.put(
          {__MODULE__, :removed},
          MapSet.union(Process.get({__MODULE__, :removed}), MapSet.new(ids))
        )

        new_probe(key, seen)

      %{} ->
        new_probe(key, seen)
    end
  end

  defp new_probe({file, line} = key, seen) do
    {count, probes} = Process.get({__MODULE__, :probes})
    id = count + 1
    Process.put({__MODULE__, :probes}, {id, [{id, file, line} | probes]})
    {{{:., [], [@marker, :hit]}, [line: line], [id]}, Map.put(seen, key, {:seen, [id]})}
  end

  # The `seen` a branch starts with. Probes in a branch don't replace probes
  # that an earlier branch may have run: the branch may not run, and then the
  # line would count 0 although it ran.
  defp branch(seen), do: for({_, {:seen, _}} = entry <- seen, into: %{}, do: entry)

  # `seen` after branching: lines with probes in the branches that `seen`
  # didn't count on every path are counted on some paths.
  defp merge(seen, branches) do
    for branch <- branches, {key, {_, ids}} <- branch, reduce: seen do
      acc ->
        case acc do
          %{^key => {:seen, _}} -> acc
          %{^key => {:maybe, old}} -> Map.put(acc, key, {:maybe, Enum.uniq(old ++ ids)})
          %{} -> Map.put(acc, key, {:maybe, ids})
        end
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

  defp max_line(nil, _floor), do: nil
  defp max_line(line, nil), do: line
  defp max_line(line, floor), do: max(line, floor)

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
    do: min_line(min_line(line(meta), start_line(fun)), first_arg_line(args))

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
