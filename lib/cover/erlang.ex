defmodule Cover.Erlang do
  @moduledoc false

  # Inserts probes into the forms of an Erlang module.
  #
  # Line probes are `executable_line` forms placed by the rules of OTP's
  # sys_coverage (the `line_coverage` compiler option and the `cover` tool),
  # so an Erlang module's line results match `mix test --cover`: a probe
  # goes before each expression of a body on a line no earlier probe of the
  # same path counts, a clause starts with the probes of the code before its
  # construct, `andalso` and `orelse` outside guards are expanded to a `case`
  # so their right operand is a branch, and a probe of a line that a branch
  # counted before the expression after it is added to the other branches
  # (OTP-8188). sys_coverage only instruments the module's own file; here
  # every function whose file (from `-file` attributes) is instrumented gets
  # probes, so code from a project `.hrl` and the actions of a leex or yecc
  # file are reported under those files.
  #
  # Branch points (design-m2.md 1) are, with the arms of each:
  #
  #   * `:function`: each clause of a function with two or more clauses
  #   * `:case`: each clause
  #   * `:if`: each clause, and "no clause matched" (derived from a reach
  #     probe before the `if`) unless the last guard is `true`
  #   * `:receive`: each clause and "after"
  #   * `:try` (with `catch` clauses): "completed", after the body, and each
  #     `catch` clause
  #   * `:of` (`try ... of`): each `of` clause
  #   * `:fun`: each clause of a fun with two or more clauses
  #   * `:"?="` (a `maybe` step whose left side isn't a variable): "matched",
  #     before the next expression, and "not matched", derived from a reach
  #     probe on the right side
  #   * `:maybe`: each `else` clause
  #   * `:andalso`, `:orelse`: "right operand" and "short-circuit", the
  #     clauses of the `case` they're expanded to, as for `&&` and `||`
  #
  # Only code the user wrote is a point. The preprocessor gives the tokens a
  # macro expands to the location of the macro call, so a construct is
  # written when its keyword is at its location in the source. Code parsed
  # without columns has no points. In a module leex or yecc generated (one
  # with a `-file` attribute naming an `.xrl` or `.yrl` file), only the
  # actions, filed under the grammar file, are written: the scanner or
  # parser in the generated `.erl` and in OTP's `leexinc.hrl` and
  # `yeccpre.hrl` has no points.
  #
  # Branch probes are markers that Cover.Transform replaces, as for Elixir
  # modules. They're added after the line probes of the code they're in are
  # placed, so they don't change where line probes go.

  @marker :cover_probe

  @doc """
  Instruments the functions of `forms` whose file passes `include?`.

  Returns `{forms, probes, branches}` in the shape of
  `Cover.Instrument.definitions/4`: line probes are `executable_line` forms
  with their id, listed as `[{id, file, line}]`, and branch probes are
  markers listed in `branches`.
  """
  def forms(forms, include?) do
    Process.put({__MODULE__, :probes}, {0, []})
    Process.put({__MODULE__, :branches}, %{count: 0, probes: [], points: [], seq: 0})
    Process.put({__MODULE__, :sources}, %{})
    Process.put({__MODULE__, :vars}, 0)
    Process.put({__MODULE__, :grammar?}, Enum.any?(forms, &grammar_file?/1))

    try do
      {forms, _file} =
        Enum.map_reduce(forms, nil, fn
          {:attribute, _, :file, {file, _line}} = form, _file ->
            {form, Path.expand(List.to_string(file))}

          {:function, _, _, _, _} = form, file when file != nil ->
            if include?.(file) do
              Process.put({__MODULE__, :file}, file)
              {function(form), file}
            else
              {form, file}
            end

          form, file ->
            {form, file}
        end)

      {_count, probes} = Process.get({__MODULE__, :probes})
      %{probes: branch_probes, points: points} = Process.get({__MODULE__, :branches})

      points =
        points
        |> Enum.sort_by(fn {seq, _point} -> seq end)
        |> Enum.map(fn {_seq, point} -> point end)

      {forms, Enum.reverse(probes), %{probes: Enum.reverse(branch_probes), points: points}}
    after
      for key <- [:probes, :branches, :sources, :vars, :file, :grammar?] do
        Process.delete({__MODULE__, key})
      end
    end
  end

  defp function({:function, anno, name, arity, clauses}) do
    seq = next_seq()
    vars = %{lines: [], bump_lines: [], in_guard: false, guard_test: false}

    munged =
      for {:clause, clause_anno, patterns, guards, body} <- clauses do
        {guards, _vars} = munge_exprs(guards, %{vars | in_guard: true})
        {body, _vars} = munge_body(body, vars)
        {:clause, clause_anno, patterns, guards, body}
      end

    # A function has no keyword: its clauses are written when they have a
    # column.
    written? = column(elem(hd(clauses), 1)) != nil and user_file?()
    munged = clause_arms(seq, elem(hd(clauses), 1), written?, :function, munged, &fun_label/1)
    {:function, anno, name, arity, munged}
  end

  ## Line probes, as sys_coverage places them

  defp munge_body(exprs, vars), do: munge_body(exprs, vars, [], [])

  defp munge_body([expr | exprs], vars0, acc, last_bump_lines) do
    line = :erl_anno.line(expanded_anno(expr))

    if line in vars0.lines do
      {expr, vars1} = munge_expr(expr, vars0)
      new_bumps = new_bumps(vars1, vars0)
      vars2 = %{vars1 | bump_lines: [line | vars0.bump_lines]}
      acc = maybe_fix_last_expr(acc, vars2, last_bump_lines)
      munge_body(exprs, vars2, [expr | acc], new_bumps)
    else
      bump = bump(line)
      {expr, vars1} = munge_expr(expr, %{vars0 | lines: [line | vars0.lines]})
      new_bumps = new_bumps(vars1, vars0)
      vars2 = %{vars1 | bump_lines: subtract(vars1.bump_lines, new_bumps)}
      acc = maybe_fix_last_expr(acc, vars2, last_bump_lines)
      munge_body(exprs, vars2, [expr, bump | acc], new_bumps)
    end
  end

  defp munge_body([], vars, acc, _last_bump_lines), do: {Enum.reverse(acc), vars}

  # When the expression before this one has branches that counted this
  # expression's line, the branches that didn't get a probe of the line at
  # their end, so the line counts once on every path.
  defp maybe_fix_last_expr(acc, vars, last_bump_lines) do
    case for(line <- vars.bump_lines, line in last_bump_lines, do: line) do
      [line] ->
        [last | rest] = acc
        [fix_expr(last, line, bump(line)) | rest]

      _ ->
        acc
    end
  end

  defp fix_expr({:if, anno, clauses}, line, bump),
    do: {:if, anno, fix_clauses(clauses, line, bump)}

  defp fix_expr({:case, anno, expr, clauses}, line, bump),
    do: {:case, anno, fix_expr(expr, line, bump), fix_clauses(clauses, line, bump)}

  defp fix_expr({:receive, anno, clauses}, line, bump),
    do: {:receive, anno, fix_clauses(clauses, line, bump)}

  defp fix_expr({:receive, anno, clauses, timeout, body}, line, bump) do
    {:receive, anno, fix_clauses(clauses, line, bump), fix_expr(timeout, line, bump),
     fix_expr(body, line, bump)}
  end

  defp fix_expr({:try, anno, body, clauses, catch_clauses, after_body}, line, bump) do
    {:try, anno, fix_expr(body, line, bump), fix_clauses(clauses, line, bump),
     fix_clauses(catch_clauses, line, bump), fix_expr(after_body, line, bump)}
  end

  defp fix_expr(list, line, bump) when is_list(list),
    do: Enum.map(list, &fix_expr(&1, line, bump))

  defp fix_expr(tuple, line, bump) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> fix_expr(line, bump) |> List.to_tuple()

  defp fix_expr(other, _line, _bump), do: other

  defp fix_clauses([], _line, _bump), do: []

  defp fix_clauses(clauses, line, bump) do
    if bumps_line?(List.last(clauses), line), do: fix_cls(clauses, line, bump), else: clauses
  end

  defp fix_cls([], _line, _bump), do: []

  defp fix_cls([clause | clauses], line, bump) do
    if bumps_line?(clause, line) do
      Enum.map([clause | clauses], &fix_expr(&1, line, bump))
    else
      {:clause, anno, patterns, guards, body} = clause
      zero = :erl_anno.new(0)
      var = {:var, zero, :"$cover$ #{line}"}
      [last | rest] = Enum.reverse(body)
      body = Enum.reverse(rest, [{:match, zero, var, last}, bump, var])
      [{:clause, anno, patterns, guards, body} | fix_cls(clauses, line, bump)]
    end
  end

  defp bumps_line?({:executable_line, line, _id}, line), do: true
  defp bumps_line?(list, line) when is_list(list), do: Enum.any?(list, &bumps_line?(&1, line))

  defp bumps_line?(tuple, line) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> bumps_line?(line)

  defp bumps_line?(_other, _line), do: false

  defp munge_expr({:match, anno, left, right}, vars0) do
    {left, vars1} = munge_expr(left, vars0)
    {right, vars2} = munge_expr(right, vars1)
    {{:match, anno, left, right}, vars2}
  end

  defp munge_expr({:maybe_match, anno, left, right}, vars0) do
    {left, vars1} = munge_expr(left, vars0)
    {right, vars2} = munge_expr(right, vars1)
    {{:maybe_match, anno, left, right}, vars2}
  end

  defp munge_expr({:tuple, anno, exprs}, vars0) do
    {exprs, vars1} = munge_exprs(exprs, vars0)
    {{:tuple, anno, exprs}, vars1}
  end

  defp munge_expr({:record, anno, name, exprs}, vars0) do
    {exprs, vars1} = munge_exprs(exprs, vars0)
    {{:record, anno, name, exprs}, vars1}
  end

  defp munge_expr({:record, anno, arg, name, exprs}, vars0) do
    {arg, vars1} = munge_expr(arg, vars0)
    {exprs, vars2} = munge_exprs(exprs, vars1)
    {{:record, anno, arg, name, exprs}, vars2}
  end

  defp munge_expr({:record_field, anno, left, right}, vars0) do
    {right, vars1} = munge_expr(right, vars0)
    {{:record_field, anno, left, right}, vars1}
  end

  defp munge_expr({:map, anno, fields}, vars0) do
    {fields, vars1} = munge_exprs(fields, vars0)
    {{:map, anno, fields}, vars1}
  end

  defp munge_expr({:map, anno, arg, fields}, vars0) do
    {arg, vars1} = munge_expr(arg, vars0)
    {fields, vars2} = munge_exprs(fields, vars1)
    {{:map, anno, arg, fields}, vars2}
  end

  defp munge_expr({field, anno, name, value}, vars0)
       when field in [:map_field_assoc, :map_field_exact] do
    {name, vars1} = munge_expr(name, vars0)
    {value, vars2} = munge_expr(value, vars1)
    {{field, anno, name, value}, vars2}
  end

  defp munge_expr({:cons, anno, head, tail}, vars0) do
    {head, vars1} = munge_expr(head, vars0)
    {tail, vars2} = munge_expr(tail, vars1)
    {{:cons, anno, head, tail}, vars2}
  end

  defp munge_expr({:op, anno, op, left, right}, %{in_guard: false, guard_test: false} = vars)
       when op in [:andalso, :orelse] do
    bool_switch(anno, op, left, right, vars)
  end

  defp munge_expr({:op, anno, op, left, right}, vars0) do
    {left, vars1} = munge_expr(left, vars0)
    {right, vars2} = munge_expr(right, vars1)
    {{:op, anno, op, left, right}, vars2}
  end

  defp munge_expr({:op, anno, op, expr}, vars0) do
    {expr, vars1} = munge_expr(expr, vars0)
    {{:op, anno, op, expr}, vars1}
  end

  defp munge_expr({:catch, anno, expr}, vars0) do
    {expr, vars1} = munge_expr(expr, vars0)
    {{:catch, anno, expr}, vars1}
  end

  defp munge_expr({:call, anno, {:remote, remote_anno, module, name}, args}, vars0) do
    {module, vars1} = munge_expr(module, vars0)
    {name, vars2} = munge_expr(name, vars1)
    {args, vars3} = munge_exprs(args, vars2)
    {{:call, anno, {:remote, remote_anno, module, name}, args}, vars3}
  end

  defp munge_expr({:call, anno, fun, args}, vars0) do
    {fun, vars1} = munge_expr(fun, vars0)
    {args, vars2} = munge_exprs(args, vars1)
    {{:call, anno, fun, args}, vars2}
  end

  defp munge_expr({comprehension, anno, expr, qualifiers}, vars0)
       when comprehension in [:lc, :mc] do
    {expr, vars1} = munge_comprehension(expr, vars0)
    {qualifiers, vars2} = munge_qs(qualifiers, vars1, [])
    {{comprehension, anno, expr, qualifiers}, vars2}
  end

  defp munge_expr({:bc, anno, expr, qualifiers}, vars0) do
    {expr, vars1} = munge_expr(block1(expr), vars0)
    {qualifiers, vars2} = munge_qs(qualifiers, vars1, [])
    {{:bc, anno, expr, qualifiers}, vars2}
  end

  defp munge_expr({:block, anno, body}, vars0) do
    {body, vars1} = munge_body(body, vars0)
    {{:block, anno, body}, vars1}
  end

  defp munge_expr({:if, anno, clauses}, vars0) do
    seq = next_seq()
    {munged, vars1} = munge_clauses(clauses, vars0)
    {if_arms(seq, anno, munged), vars1}
  end

  defp munge_expr({:case, anno, expr, clauses}, vars0) do
    seq = next_seq()
    {expr, munged, vars1} = munge_case(expr, clauses, vars0)
    munged = clause_arms(seq, anno, written?(anno, "case"), :case, munged, &clause_label/1)
    {{:case, anno, expr, munged}, vars1}
  end

  defp munge_expr({:receive, anno, clauses}, vars0) do
    seq = next_seq()
    {munged, vars1} = munge_clauses(clauses, vars0)
    munged = clause_arms(seq, anno, written?(anno, "receive"), :receive, munged, &clause_label/1)
    {{:receive, anno, munged}, vars1}
  end

  defp munge_expr({:receive, anno, clauses, timeout, body}, vars0) do
    seq = next_seq()
    {timeout, vars1} = munge_expr(timeout, vars0)
    {munged, vars2} = munge_clauses(clauses, vars1)
    {body, vars3} = munge_body(body, %{vars2 | lines: vars1.lines})
    vars4 = %{vars3 | lines: vars2.lines ++ new_bumps(vars3, vars2)}
    {munged, body} = receive_arms(seq, anno, munged, body)
    {{:receive, anno, munged, timeout, body}, vars4}
  end

  defp munge_expr({:try, anno, body, clauses, catch_clauses, after_body}, vars0) do
    seq = next_seq()
    of_seq = next_seq()
    {body, vars1} = munge_body(body, vars0)
    {clauses, vars2} = munge_clauses(clauses, vars1)
    {catch_clauses, vars3} = munge_clauses(catch_clauses, vars2)
    {after_body, vars4} = munge_body(after_body, vars3)
    {body, clauses, catch_clauses} = try_arms(seq, of_seq, anno, body, clauses, catch_clauses)
    {{:try, anno, body, clauses, catch_clauses, after_body}, vars4}
  end

  defp munge_expr({:maybe, anno, exprs}, vars0) do
    steps = maybe_seqs(exprs)
    {exprs, vars1} = munge_body(exprs, vars0)
    {{:maybe, anno, maybe_steps(exprs, steps)}, vars1}
  end

  defp munge_expr({:maybe, anno, exprs, {:else, else_anno, clauses}}, vars0) do
    seq = next_seq()
    steps = maybe_seqs(exprs)
    {exprs, vars1} = munge_body(exprs, vars0)
    {munged, vars2} = munge_clauses(clauses, vars1)
    munged = clause_arms(seq, anno, written?(anno, "maybe"), :maybe, munged, &clause_label/1)
    {{:maybe, anno, maybe_steps(exprs, steps), {:else, else_anno, munged}}, vars2}
  end

  defp munge_expr({:fun, anno, {:clauses, clauses}}, vars0) do
    seq = next_seq()
    {munged, vars1} = munge_clauses(clauses, vars0)
    munged = clause_arms(seq, anno, written?(anno, "fun"), :fun, munged, &fun_label/1)
    {{:fun, anno, {:clauses, munged}}, vars1}
  end

  defp munge_expr({:named_fun, anno, name, clauses}, vars0) do
    seq = next_seq()
    {munged, vars1} = munge_clauses(clauses, vars0)
    munged = clause_arms(seq, anno, written?(anno, "fun"), :fun, munged, &fun_label/1)
    {{:named_fun, anno, name, munged}, vars1}
  end

  defp munge_expr({:bin, anno, elements}, vars0) do
    {elements, vars1} = munge_exprs(elements, vars0)
    {{:bin, anno, elements}, vars1}
  end

  defp munge_expr({:bin_element, anno, value, size, types}, vars0) do
    {value, vars1} = munge_expr(value, vars0)
    {size, vars2} = munge_expr(size, vars1)
    {{:bin_element, anno, value, size, types}, vars2}
  end

  defp munge_expr(form, vars), do: {form, vars}

  defp munge_case(expr, clauses, vars0) do
    {expr, vars1} = munge_expr(expr, vars0)
    {clauses, vars2} = munge_clauses(clauses, vars1)
    {expr, clauses, vars2}
  end

  # Each clause starts with the lines counted before the construct, and the
  # construct ends with the lines counted in any of its clauses.
  defp munge_clauses(clauses, vars0) do
    {clauses, {vars, lines}} =
      Enum.map_reduce(clauses, {vars0, vars0.lines}, fn clause, {vars, lines} ->
        {:clause, anno, patterns, guards, body} = clause
        {guards, _vars} = munge_exprs(guards, %{vars | in_guard: true})
        {body, body_vars} = munge_body(body, vars)
        new = new_bumps(body_vars, vars)

        {{:clause, anno, patterns, guards, body},
         {%{body_vars | lines: vars0.lines}, new ++ lines}}
      end)

    {clauses, %{vars | lines: lines}}
  end

  defp munge_exprs(exprs, vars), do: munge_exprs(exprs, vars, [])

  defp munge_exprs([expr | exprs], %{in_guard: true} = vars, acc) when is_list(expr) do
    {expr, _vars} = munge_exprs(expr, vars)
    munge_exprs(exprs, vars, [expr | acc])
  end

  defp munge_exprs([expr | exprs], vars0, acc) do
    {expr, vars1} = munge_expr(expr, vars0)
    munge_exprs(exprs, vars1, [expr | acc])
  end

  defp munge_exprs([], vars, acc), do: {Enum.reverse(acc), vars}

  defp munge_comprehension(exprs, vars) when is_list(exprs),
    do: Enum.map_reduce(exprs, vars, &munge_comprehension/2)

  defp munge_comprehension({:map_field_assoc, anno, key, value}, vars),
    do: munge_expr({:map_field_assoc, anno, block(key), block(value)}, vars)

  defp munge_comprehension(expr, vars), do: munge_expr(block1(expr), vars)

  @generators [
    :generate,
    :generate_strict,
    :b_generate,
    :b_generate_strict,
    :m_generate,
    :m_generate_strict
  ]

  defp munge_qs([{generator, anno, pattern, expr} | qualifiers], vars0, acc)
       when generator in @generators do
    {munged, vars1} = munge_expr(expr, vars0)

    munge_qs1(
      qualifiers,
      expanded_anno(expr),
      {generator, anno, pattern, munged},
      vars0,
      vars1,
      acc
    )
  end

  defp munge_qs([{:zip, anno, generators} | qualifiers], vars0, acc) do
    {generators, pre, vars1} = munge_zip(generators, vars0)
    munge_qs1(qualifiers, anno, {:zip, anno, generators}, vars0, vars1, pre ++ acc)
  end

  # A filter that is a guard test is compiled as a guard, where `andalso`
  # and `orelse` can't be expanded.
  defp munge_qs([filter | qualifiers], vars0, acc) do
    guard_test = :erl_lint.is_guard_test(filter)
    {munged, vars1} = munge_expr(filter, %{vars0 | guard_test: guard_test})
    vars1 = %{vars1 | guard_test: vars0.guard_test}
    anno = if guard_test, do: elem(filter, 1), else: expanded_anno(filter)
    munge_qs1(qualifiers, anno, munged, vars0, vars1, acc)
  end

  defp munge_qs([], vars, acc), do: {Enum.reverse(acc), vars}

  defp munge_qs1(qualifiers, anno, qualifier, vars0, vars1, acc) do
    case new_bumps(vars1, vars0) do
      [_] ->
        munge_qs(qualifiers, vars1, [qualifier | acc])

      _ ->
        {true_filter, vars2} = munge_expr(block({:atom, anno, true}), vars1)
        munge_qs(qualifiers, vars2, [qualifier, true_filter | acc])
    end
  end

  defp munge_zip([{generator, anno, pattern, expr} | generators], vars0) do
    {expr, vars1} = munge_expr(expr, vars0)
    first = {generator, anno, pattern, expr}

    {pre, first, vars2} =
      case munge_qs1([], anno, first, vars0, vars1, []) do
        {[{:block, _, _} = block, first], vars2} -> {[block], first, vars2}
        {[first], vars2} -> {[], first, vars2}
      end

    {generators, vars3} =
      Enum.map_reduce(generators, vars2, fn {generator, anno, pattern, expr}, vars ->
        {expr, vars} = munge_expr(expr, vars)
        {{generator, anno, pattern, expr}, vars}
      end)

    {[first | generators], pre, vars3}
  end

  defp block(expr), do: {:block, :erl_anno.new(0), [expr]}

  defp block1({:block, _, _} = expr), do: expr
  defp block1(expr), do: block(expr)

  defp new_bumps(%{lines: new}, %{lines: old}), do: subtract(new, old)

  defp subtract(list, other), do: for(item <- list, item not in other, do: item)

  defp bump(line) do
    {count, probes} = Process.get({__MODULE__, :probes})
    id = count + 1
    file = Process.get({__MODULE__, :file})
    Process.put({__MODULE__, :probes}, {id, [{id, file, line} | probes]})
    {:executable_line, line, id}
  end

  ## andalso and orelse

  # `L andalso R` becomes `case L of true -> R; false -> false; V -> error
  # end`, and `orelse` the same with the `true` and `false` bodies swapped,
  # as sys_coverage expands them. The case has the line of the left
  # operand, once that is expanded.
  defp bool_switch(anno, op, left, right, vars0) do
    seq = next_seq()
    case_anno = expanded_anno(left)
    aux = {:var, case_anno, :"_@cover@bool@#{next_var()}"}

    {on_true, on_false} =
      case op do
        :andalso -> {right, {:atom, case_anno, false}}
        :orelse -> {{:atom, case_anno, true}, right}
      end

    error =
      {:call, case_anno,
       {:remote, case_anno, {:atom, case_anno, :erlang}, {:atom, case_anno, :error}},
       [{:tuple, case_anno, [{:atom, case_anno, :badarg}, aux]}]}

    clauses = [
      {:clause, case_anno, [{:atom, case_anno, true}], [], [on_true]},
      {:clause, case_anno, [{:atom, case_anno, false}], [], [on_false]},
      {:clause, :erl_anno.set_generated(true, case_anno), [aux], [], [error]}
    ]

    {left, clauses, vars1} = munge_case(left, clauses, vars0)
    clauses = bool_arms(seq, anno, op, right, clauses)
    {{:case, case_anno, left, clauses}, vars1}
  end

  # The annotation of an expression outside guards once `andalso` and
  # `orelse` are expanded, which is where sys_coverage reads its line.
  defp expanded_anno({:op, _anno, op, left, _right}) when op in [:andalso, :orelse],
    do: expanded_anno(left)

  defp expanded_anno(expr), do: elem(expr, 1)

  defp next_var do
    count = Process.get({__MODULE__, :vars}) + 1
    Process.put({__MODULE__, :vars}, count)
    count
  end

  ## Branch points

  # The "true" and "false" clauses, in that order, as arms "right operand",
  # at the right operand, and "short-circuit", at the operator, as
  # Cover.Instrument labels `&&` and `||`.
  defp bool_arms(seq, anno, op, right, [on_true, on_false, error]) do
    if written?(anno, Atom.to_string(op)) do
      point = position(anno)
      {right_probe, right_arm} = arm("right operand", position(elem(right, 1)), point)
      {short_probe, short_arm} = arm("short-circuit", point, point)
      add_point(seq, point, op, [right_arm, short_arm])

      case op do
        :andalso -> [prepend(right_probe, on_true), prepend(short_probe, on_false), error]
        :orelse -> [prepend(short_probe, on_true), prepend(right_probe, on_false), error]
      end
    else
      [on_true, on_false, error]
    end
  end

  # A point with an arm for each clause, when there are two or more.
  defp clause_arms(seq, anno, written?, construct, clauses, label) do
    if written? and length(clauses) >= 2 do
      point = position(anno)

      {clauses, arms} =
        Enum.map_reduce(clauses, [], fn clause, arms ->
          {probe, arm} = arm(label.(clause), position(elem(clause, 1)), point)
          {prepend(probe, clause), [arm | arms]}
        end)

      add_point(seq, point, construct, Enum.reverse(arms))
      clauses
    else
      clauses
    end
  end

  # An `if` raises when no guard succeeds, so that is an arm, derived from a
  # probe before the `if`, unless the last guard is `true`.
  defp if_arms(seq, anno, clauses) do
    no_match? = not match?({:clause, _, [], [[{:atom, _, true}]], _}, List.last(clauses))

    if written?(anno, "if") and length(clauses) + if(no_match?, do: 1, else: 0) >= 2 do
      point = {line, column} = position(anno)

      {clauses, arms} =
        Enum.map_reduce(clauses, [], fn {:clause, clause_anno, [], guards, _} = clause, arms ->
          {probe, arm} = arm(guard_label(guards), position(clause_anno), point)
          {prepend(probe, clause), [arm | arms]}
        end)

      arms = Enum.reverse(arms)
      expr = {:if, anno, clauses}

      if no_match? do
        reach = new_branch_probe(line)
        ids = for {_label, _line, _column, {:probe, id}} <- arms, do: id
        no_match = {"no clause matched", line, column, {:derived, reach, ids}}
        add_point(seq, point, :if, arms ++ [no_match])
        {:block, anno, [branch_marker(reach, line), expr]}
      else
        add_point(seq, point, :if, arms)
        expr
      end
    else
      {:if, anno, clauses}
    end
  end

  defp receive_arms(seq, anno, clauses, body) do
    if written?(anno, "receive") and clauses != [] do
      point = position(anno)

      {clauses, arms} =
        Enum.map_reduce(clauses, [], fn clause, arms ->
          {probe, arm} = arm(clause_label(clause), position(elem(clause, 1)), point)
          {prepend(probe, clause), [arm | arms]}
        end)

      {probe, after_arm} = arm("after", point, point)
      add_point(seq, point, :receive, Enum.reverse(arms, [after_arm]))
      {clauses, [probe | body]}
    else
      {clauses, body}
    end
  end

  # The "completed" arm fires after the body returns, so a try whose body
  # only raised shows it untaken.
  defp try_arms(seq, of_seq, anno, body, clauses, catch_clauses) do
    written? = written?(anno, "try")

    {body, catch_clauses} =
      if written? and catch_clauses != [] do
        point = {line, column} = position(anno)
        completed = new_branch_probe(line)
        {last, init} = List.pop_at(body, -1)
        body = init ++ [branch_after(completed, line, last)]

        {catch_clauses, arms} =
          Enum.map_reduce(catch_clauses, [], fn clause, arms ->
            {probe, arm} = arm(catch_label(clause), position(elem(clause, 1)), point)
            {prepend(probe, clause), [arm | arms]}
          end)

        arms = [{"completed", line, column, {:probe, completed}} | Enum.reverse(arms)]
        add_point(seq, point, :try, arms)
        {body, catch_clauses}
      else
        {body, catch_clauses}
      end

    clauses =
      case clauses do
        [{:clause, of_anno, _, _, _} | _] ->
          clause_arms(of_seq, of_anno, written?, :of, clauses, &clause_label/1)

        [] ->
          clauses
      end

    {body, clauses, catch_clauses}
  end

  # The step seqs are taken before the body is instrumented, so a step comes
  # before the constructs inside it.
  defp maybe_seqs(exprs) do
    for {:maybe_match, _, _, _} <- exprs, do: next_seq()
  end

  # A `?=` step whose left side isn't a variable is a point with a "matched"
  # arm probe after it and a "not matched" arm derived from a reach probe on
  # the right side. A last step's value is the maybe's value, so its left
  # side also binds a variable that is returned after the "matched" probe.
  defp maybe_steps(exprs, seqs) do
    {exprs, _seqs} =
      exprs
      |> Enum.with_index(1)
      |> Enum.flat_map_reduce(seqs, fn
        {{:maybe_match, anno, left, right} = step, index}, [seq | seqs] ->
          if written?(anno, "?=") and not match?({:var, _, _}, left) do
            point = {line, column} = position(anno)
            reach = new_branch_probe(line)
            matched = new_branch_probe(line)

            add_point(seq, point, :"?=", [
              {"matched", line, column, {:probe, matched}},
              {"not matched", line, column, {:derived, reach, [matched]}}
            ])

            right = branch_after(reach, line, right)

            if index == length(exprs) do
              var = {:var, anno, :"_@cover@maybe@#{next_var()}"}

              {[
                 {:maybe_match, anno, {:match, anno, left, var}, right},
                 branch_marker(matched, line),
                 var
               ], seqs}
            else
              {[{:maybe_match, anno, left, right}, branch_marker(matched, line)], seqs}
            end
          else
            {[step], seqs}
          end

        {expr, _index}, seqs ->
          {[expr], seqs}
      end)

    exprs
  end

  defp prepend(probe, {:clause, anno, patterns, guards, body}),
    do: {:clause, anno, patterns, guards, [probe | body]}

  # An arm probe and its arm. An arm without a position reports its point's.
  defp arm(label, {nil, _column}, point), do: arm(label, point, point)

  defp arm(label, {line, column}, _point) do
    id = new_branch_probe(line)
    {branch_marker(id, line), {label, line, column, {:probe, id}}}
  end

  defp next_seq do
    state = Process.get({__MODULE__, :branches})
    Process.put({__MODULE__, :branches}, %{state | seq: state.seq + 1})
    state.seq
  end

  defp add_point(seq, {line, column}, construct, arms) do
    file = Process.get({__MODULE__, :file})
    state = Process.get({__MODULE__, :branches})
    point = {seq, {file, line, column, construct, arms}}
    Process.put({__MODULE__, :branches}, %{state | points: [point | state.points]})
  end

  defp new_branch_probe(line) do
    state = Process.get({__MODULE__, :branches})
    id = state.count + 1

    Process.put({__MODULE__, :branches}, %{state | count: id, probes: [{id, line} | state.probes]})

    id
  end

  defp branch_marker(id, line) do
    {:call, line, {:remote, line, {:atom, line, @marker}, {:atom, line, :branch}},
     [{:integer, line, id}]}
  end

  # A branch probe that fires after `expr` is evaluated, returning its value.
  defp branch_after(id, line, expr) do
    {:call, line, {:remote, line, {:atom, line, @marker}, {:atom, line, :branch}},
     [{:integer, line, id}, expr]}
  end

  ## Labels

  defp clause_label({:clause, _anno, patterns, guards, _body}),
    do: with_guards(Enum.map_join(patterns, ", ", &pp/1), guards)

  defp fun_label({:clause, _anno, patterns, guards, _body}),
    do: with_guards("(#{Enum.map_join(patterns, ", ", &pp/1)})", guards)

  # A catch clause's pattern is `{Class, Reason, Stacktrace}`.
  defp catch_label({:clause, _anno, [{:tuple, _, [class, reason, stacktrace]}], guards, _body}) do
    pattern =
      case stacktrace do
        {:var, _, :_} -> "#{pp(class)}:#{pp(reason)}"
        _ -> "#{pp(class)}:#{pp(reason)}:#{pp(stacktrace)}"
      end

    with_guards(pattern, guards)
  end

  # erl_pp prints a guard sequence after "when ".
  defp guard_label(guards),
    do: guards |> :erl_pp.guard() |> one_line() |> String.replace_prefix("when ", "")

  defp with_guards(label, []), do: label
  defp with_guards(label, guards), do: label <> " when " <> guard_label(guards)

  defp pp(expr), do: expr |> :erl_pp.expr() |> one_line()

  # Labels are printed on one line.
  defp one_line(chardata) do
    chardata |> IO.chardata_to_string() |> String.replace(~r/\s*\n\s*/, " ")
  end

  ## Positions

  defp position(anno) do
    line =
      case :erl_anno.line(anno) do
        line when line > 0 -> line
        _ -> nil
      end

    {line, column(anno)}
  end

  defp column(anno) do
    case :erl_anno.column(anno) do
      column when is_integer(column) and column > 0 -> column
      _ -> nil
    end
  end

  # Whether `keyword` is at the location of `anno` in the source, so the
  # user wrote the construct and a macro didn't generate it.
  defp written?(anno, keyword) do
    with true <- user_file?(),
         {line, column} when line != nil and column != nil <- position(anno),
         lines when lines != nil <- source(Process.get({__MODULE__, :file})),
         true <- line <= tuple_size(lines) do
      text = lines |> elem(line - 1) |> characters() |> Enum.drop(column - 1)
      keyword = String.to_charlist(keyword)

      case Enum.split(text, length(keyword)) do
        {^keyword, [next | _]} -> not identifier?(next) or not identifier?(List.last(keyword))
        {^keyword, []} -> true
        _ -> false
      end
    else
      _ -> false
    end
  end

  defp grammar_file?({:attribute, _, :file, {file, _line}}),
    do: Path.extname(List.to_string(file)) in [".xrl", ".yrl"]

  defp grammar_file?(_form), do: false

  # Whether the user wrote the code of the current file: in a module
  # generated from a grammar, only the grammar file.
  defp user_file?() do
    not Process.get({__MODULE__, :grammar?}) or
      Path.extname(Process.get({__MODULE__, :file})) in [".xrl", ".yrl"]
  end

  defp identifier?(char),
    do: char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char in [?_, ?@]

  # The lines of a source file, read once per module.
  defp source(file) do
    sources = Process.get({__MODULE__, :sources})

    case sources do
      %{^file => lines} ->
        lines

      %{} ->
        lines =
          case File.read(file) do
            {:ok, content} -> content |> String.split("\n") |> List.to_tuple()
            {:error, _} -> nil
          end

        Process.put({__MODULE__, :sources}, Map.put(sources, file, lines))
        lines
    end
  end

  # The scanner counts columns in characters, from UTF-8 or, for a file
  # that isn't valid UTF-8, Latin-1.
  defp characters(line) do
    case :unicode.characters_to_list(line) do
      chars when is_list(chars) -> chars
      _ -> :binary.bin_to_list(line)
    end
  end
end
