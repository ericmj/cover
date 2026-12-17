# Construct-by-construct line attribution under `cover`

Environment: Elixir build at `/Users/ericmj/code/elixir` (its `ebin`, slightly older than HEAD), Erlang/OTP 29.2 with the JIT. Test project: `/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/scratchpad/constructs` (sources in `lib/`, the calls that ran are in `test/*.exs`).

Method: `MIX_ENV=test mix test --cover --export-coverage default`, then `mix run --no-start annotate.exs`, which imports the `.coverdata`, sums `:cover.analyse(mod, :calls, :line)` over every module compiled from a source file and prints the sum next to each source line. Columns below: count, `!` when the line has a counter that is 0, blank when the line has no counter. `forms.exs`/`lines.exs` in the same directory print the Erlang forms that `cover` instruments (rebuilt through `elixir_erl:debug_info/4`) and every line number present in a function's annotations. `permod.exs` prints per-clause and per-line data for one module.

Classifications: **correct**; **line missing** (code on that line never gets a counter, so it's invisible either way); **false positive** (line shown covered although the code on it didn't run); **false negative** (line shown uncovered although the code on it ran); **wrong line/file** (counter exists, attributed elsewhere).

Issues already in README sections 2.1 to 2.9 are marked "known" and not re-argued.

## New problems

### N1. Single-expression `for` bodies over list generators have no counter (line missing)

```elixir
 2      |   def list(xs) do
 3    1 |     for x <- xs,
 4      |         x > 1 do
 5      |       x * 2
 6      |     end
```

`list([])` ran: line 3 shows covered, line 5 has no counter. Same result for `into: %{}` (comp.ex:11), `uniq: true` (comp.ex:27), a filter that's never true (comp.ex:34, body `Integer.to_string(x)`, a remote call), nested generators (comp.ex:54), `into: ""` (comp.ex:60), `into: some_var` (extra.ex:11), non-guard filters (comp.ex:75), and a literal body (comp.ex:47). The filter lines (comp.ex:4, 33, 75) also never get a counter. With an empty enumerable the `for` line is green and nothing else in the comprehension is reported, so any comprehension with a one-expression body reads as fully covered after it's reached once.

Cause: `elixir_erl_for` builds the per-element work as an `Enum.reduce/3` (or `Enum.map/2`) fun whose clause annotation is the generator's `Ann`, and wraps the body in `{cons, Ann, Body, Acc}` with the `for` line ([elixir_erl_for.erl:129](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_for.erl:129), [:158](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_for.erl:158); the `Enum.map` shortcut at [:120](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_for.erl:120) and [:124](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_for.erl:124) puts the body straight into a fun clause with the `for` annotation; filters become a `case` annotated `Generated` at [:246](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_for.erl:246)). The fun clause's only body expression is that `cons` (or `case`) on the `for` line. `sys_coverage` munges fun clauses with the enclosing clause's bumped lines ([sys_coverage.erl:589](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/compiler-10.0.9/src/sys_coverage.erl:589) calls `munge_clauses/2`, which starts from `Vars#vars.lines`, [:276](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/compiler-10.0.9/src/sys_coverage.erl:276)), the `for` line is already bumped there, so the fun gets no counter at all, and `munge_expr` doesn't bump the body nested inside the `cons`.

Contrast:

- A body with two or more expressions is a `block`, which `munge_body` walks, so `comp_block` (extra.ex:4-5) got counters `0!` on both lines.
- A comprehension whose generators are all bitstring generators and that collects into a list is emitted as an Erlang `lc`. `sys_coverage` wraps the `lc` expression in a block ([sys_coverage.erl:623](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/compiler-10.0.9/src/sys_coverage.erl:623)), so `bits/1` (comp.ex:41) got a correct `0!`.
- `reduce:` clauses carry `->` metadata and are correct (comp.ex:18 `0!`, :21 `1`).
- A nested generator on its own line gets a counter (comp.ex:53 `1`), because the inner `Enum.reduce` call is the outer fun's body expression on a new line.

### N2. `cond`: the first condition never has its own counter, and later clauses' literal bodies show covered when only the condition ran (false positive and false negative)

```elixir
 92    1 |     cond do
 93    0!|       x == 1 ->
 94      |         :one
 96    1 |       x == 2 ->
 97      |         :two
 99    1 |       true ->
100      |         :other
```

`cond_lit(3)` ran, returning `:other`. Line 93 is red although `x == 1` was evaluated there; line 96 is green although `:two` was never returned. With non-literal bodies (extra.ex:120-128, `cond_body_next(7)`), line 121 (`x > 10`, evaluated) has no counter, line 124 (`x > 5`) and 125 are `1`, and line 127 (`true ->`) is `0!` because its counter means "this condition was evaluated".

Cause: `build_cond_clauses/4` ([elixir_erl_pass.erl:371-375](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_pass.erl:371)) turns each clause into a nested `case` annotated with that clause's `->` meta, placed as the body of the previous clause's false branch, and the outermost `case` is re-annotated with the `cond` meta ([elixir_erl_pass.erl:140](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_pass.erl:140)). So the counter on clause N's line (N >= 2) fires when clause N's condition is evaluated, while a literal body on the next line has no annotation of its own and shares that counter. For clause 1, the condition is part of the `cond` line's expression, and the only counter on its `->` line is the body's. A clause line therefore means "condition evaluated" for N >= 2 and "body ran" for N = 1. README 2.1 lists `cond` as working; it only works when bodies aren't literals and when you don't read the first condition line.

### N3. `fn` clauses whose `->` shares the line of the enclosing expression lose literal, list and 2-tuple bodies (line missing)

```elixir
16    1 |     Enum.map(xs, fn x ->
17      |       {x, :seen}
18      |     end)
```

`fn_lit_body([])` ran; the fun never ran but nothing reports that. With a call body (`Integer.to_string(x)`, extra.ex:23) the body line gets its own counter (`0!`), which is correct. This is the normal formatter layout for `Enum.map/reduce/each` callbacks, `Task.async`, `Agent.update`, etc., and the common bodies `{:ok, x}`, `{:cont, acc}`, `[x | acc]`, `:ok` are all literals or 2-tuples/lists without metadata.

Cause: `translate({fn, ...})` annotates each Erlang clause with the `->` meta ([elixir_erl_pass.erl:119-122](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_pass.erl:119)) and `elixir_erl_clauses:clause/6` translates a metadata-less body with that annotation ([elixir_erl_clauses.erl:35](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_clauses.erl:35)). The `->` is on the `Enum.map(` line, which the enclosing function clause already bumped, and `sys_coverage` munges fun clauses with the enclosing bumped-line set ([sys_coverage.erl:589](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/compiler-10.0.9/src/sys_coverage.erl:589), [:276](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/compiler-10.0.9/src/sys_coverage.erl:276)), so the fun body gets no counter. README 2.1 says `fn` works; that holds only when the `fn`/`->` line is new to the enclosing clause (fn_clauses, guards.ex:81-89, `->` on their own lines, were correct).

### N4. `EEx.function_from_file/5` templates are not instrumented (line missing, whole function)

`Cx.Tpl.page/1` (from `lib/page.eex`, misc.ex:194) ran in the test. `:cover.analyse(Cx.Tpl, :calls, :clause)` lists `hello/1` and `__info__/1` only; `page/1` has no counters at all, so it counts neither as covered nor uncovered, and `page.eex` never appears in any report.

Cause: the macro sets `@file file` before the `def` ([eex.ex:208](/Users/ericmj/code/elixir/lib/eex/lib/eex.ex:208)), so `elixir_erl:add_definition/3` emits `-file("lib/page.eex", 0)` before the function ([elixir_erl.erl:246-255](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl.erl:246)), and `sys_coverage` switches instrumentation off for forms after a foreign `-file` ([sys_coverage.erl:259](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/compiler-10.0.9/src/sys_coverage.erl:259)). Same switch as README 2.3's `location: :keep` case, reached here through a user-visible `@file` attribute: any `def` preceded by `@file` is unmeasured. Inferred, not tested: Phoenix's `embed_templates`/`EEx.compile_file` users that set `@file` behave the same.

### N5. `EEx.function_from_string/5`: whole template collapses onto the call line, and template lines are off by one for heredocs (line missing, wrong line)

```elixir
183    1 |   EEx.function_from_string(:def, :hello, """
184      |   <%= if @x do %>
185      |     yes <%= @x %>
186      |   <% else %>
187      |     no
188      |   <% end %>
189      |   <%= for i <- @list do %>
190      |     item <%= i %>
191      |   <% end %>
192      |   """, [:assigns])
```

`hello(x: nil, list: [])` ran (else branch, empty loop). The only counter in `hello/1` is line 183. The truthy branch and the loop body are invisible.

Causes: the engine output is one nested expression: each `<%= %>` becomes `_N = case ... end` whose match is annotated line 0 or the call line, text chunks are binaries with the call line, and the `if` clauses are `generated`. None of the template lines is a body-level expression on a new line, so `sys_coverage` places one bump on the call line. Separately, the macro passes `line: __ENV__.line` ([eex.ex:160](/Users/ericmj/code/elixir/lib/eex/lib/eex.ex:160)), which is the line holding `"""`, so template line 1 (`<%= if @x do %>`, source line 184) is annotated 183, `@x` on source line 185 is annotated 184, the `for` on line 189 is annotated 188 (from `lines.exs`: annotations 183, 184, 188, 189). If a counter did land on a template line it would be one line early.

### N6. Functions generated by unquote fragments share one line (false positive)

```elixir
27      |   for {name, val} <- [gen_a: 1, gen_b: 2] do
28      |     def unquote(name)() do
29    1 |       unquote(val) + Process.get(:z, 0)
30      |     end
31      |   end
```

Only `gen_a/0` ran. Both functions' bodies are on line 29; `cover` merges them and shows the line covered. `gen_b/0` is never reported as unrun. Same merge rule as README 2.3, reached without any macro.

### N7. `@derive` implementations are attributed to the `defstruct` line (wrong line, false negative)

`@derive {Inspect, only: [:a]}` on data.ex:2 produces `Inspect.Cx.S`, whose `inspect/2` counter is on data.ex:3 (the `defstruct` line). The struct was never inspected in the test, so line 3 shows `0!`. The struct's own `__struct__/0,1` are on line 0 (excluded by Mix). Net effect: `defstruct` lines are red whenever a derived protocol function wasn't called, and green when it was, regardless of whether the struct is used.

Cause: `defstruct` calls `Protocol.__derive__(derive, __MODULE__, __ENV__)` ([kernel.ex:5641](/Users/ericmj/code/elixir/lib/elixir/lib/kernel.ex:5641)), which expands `__deriving__` with `env.line` ([protocol.ex:1235](/Users/ericmj/code/elixir/lib/elixir/lib/protocol.ex:1235)).

### N8. Compile-time-purged `Logger` calls count as covered lines (false positive)

With `compile_time_purge_matching: [[level_lower_than: :info]]`, `Logger.debug("debug #{x}")` (misc.ex:10) showed `1`. The call compiles to `_ = fn -> {data, metadata} end` on that line ([logger.ex:1277](/Users/ericmj/code/elixir/lib/logger/lib/logger.ex:1277)), whose creation is bumped; the message is never built. A purged call is reported as an executable, covered statement; in a function that isn't called it is reported as uncovered (misc.ex:21 `0!`) although no test could execute it. Runtime-level filtering is ordinary line granularity: `Logger.info(fn -> ... end)` below `:warning` was correct (misc.ex:11 `1`, :12 `0!`).

### N9. Unreachable private functions are removed from the forms (line missing)

`defp unused_private/1` (misc.ex:119-121) has no counters and isn't in the module. `elixir_erl:split_definition/8` drops definitions listed in `unreachable` ([elixir_erl.erl:211](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl.erl:211)). The compiler warns for the direct case, so the impact is small: dead private code doesn't lower the reported percentage.

### N10. Literal bodies of the first `cond`/`case`/`receive`/`try` clause land on the pattern line (wrong line, mostly harmless)

Every metadata-less clause body is attributed to the `->` line: a `case` clause `_ ->\n nil` counted on the `_ ->` line (data.ex:52), `receive ... after timeout ->\n :timeout` on the `timeout ->` line (flow.ex:10), rescue/catch/else literal bodies on their pattern lines (flow.ex:28, 37, 40; extra.ex:58, 67, 76, 85), a 2-tuple body with a call inside `{:error, Process.get(:b)}` on the `:b ->` line (extra.ex:114, line 115 has no counter), a multi-line guard's literal body on the guard's last line (misc.ex:134). Function bodies that are a literal (`@timeout`, `@list`, `__MODULE__`, `:ok`, `{__ENV__.line, __ENV__.function}`, `{:ok,\n x}`) are attributed to the `def` line (misc.ex:37, 41, 45, 57, 112, 142), and a trailing `:ok` after other statements is attributed to the `def` line too (flow.ex:67, 76; misc.ex:107). Line-level results stay right because the pattern/def line runs iff the body runs; only a tool that wants to highlight the body line is misled.

## Constructs checked, by classification

Source file and line in parentheses; "known" refers to README section 2.x.

| Construct | Result |
| --- | --- |
| `for` list, `into: %{}`, `into: ""`, `into: var`, `uniq:`, filters | line missing for one-expression bodies and all filters (N1) |
| `for` with multi-expression body | correct (extra.ex:4-5) |
| `for` with bitstring generator into a list | correct body counter (comp.ex:41); filter line missing (comp.ex:40) |
| `for ... reduce:` | correct, clause lines from `->` (comp.ex:18, 21, 66, 69) |
| `receive` / `after` with literal and call bodies | correct, literal bodies on pattern line (N10) (flow.ex:3-20, extra.ex:91-94) |
| `try` with `rescue`/`catch`/`else`/`after`, implicit `def ... rescue` | correct, literal bodies on pattern line (N10) (flow.ex:24-63, extra.ex:33-87); `after` literal has no counter, harmless |
| `raise`, `reraise` multi-line | correct (flow.ex:69, 86); one-line `if x, do: raise(...)` is known 2.6 (flow.ex:77) |
| `cond` | N2 |
| `unless ... else` with literals | line missing, known 2.1 (flow.ex:116, 118); with call body correct (flow.ex:124) |
| `and`/`or` multi-line | correct, right operand has its own counter (flow.ex:130, 135) |
| `not`, `in` list, `in` range | correct, single expression (flow.ex:141, 146, 150) |
| `defguard` | macro body line permanently `0!`, known 2.4 (guards.ex:2); `defguardp` emits nothing |
| guards via defguard in heads and bodies | correct (guards.ex:5-13) |
| multi-line heads with guards | correct, counter on body line (guards.ex:17-21) |
| default args, multiple clauses | `def` line red until the default arity runs, known 2.6 (guards.ex:38, 48) |
| captures `&String.upcase/1`, `&local/1`, `&(&1 + 1)` | correct; capture body on the definition line is known 2.6 (guards.ex:55-64) |
| `fn` with `->` on its own lines | correct (guards.ex:81-89) |
| `fn` whose `->` is on the enclosing call's line, literal body | N3 |
| nested `fn` | correct (guards.ex:73-75) |
| one-line multi-clause `fn` | known 2.6 (guards.ex:93) |
| `then`, `tap` with multi-line fn, `then(&(&1 * 2))` | correct (guards.ex:97-107) |
| `dbg` in a pipeline and plain | correct (guards.ex:113, 117) |
| string interpolation over several lines | correct (guards.ex:123, 125); literal `else: "none"` is known 2.1 |
| heredoc with interpolation, `~s` heredoc, `~r` multi-line, `~c` | correct (guards.ex:129-149) |
| bitstrings construct and match, multi-line size | correct (guards.ex:153-173) |
| map update, struct update `%S{s \| ...}` | correct (data.ex:10, 18) |
| struct pattern in head | correct (data.ex:22-26) |
| struct literal `%Cx.S{...}` | correct (data.ex:29) |
| `defstruct` with defaults | `__struct__/0,1` on line 0, excluded; defaults run at compile time |
| `@derive` | N7 |
| `defdelegate` | correct, one counter per delegate line (data.ex:41-42) |
| `defexception` | `exception/1`, `message/1` on the `defexception` line; `%Err{}` expands at compile time so using the struct literal never covers it (data.ex:61, known 2.4 class) |
| `defexception` with `message/1` override | correct (data.ex:69) |
| `defprotocol` (consolidated), `defimpl` with `@fallback_to_any` | correct: `impl_for!` on `defprotocol` line, function on its `def` line, `Any` impl `0!` (data.ex:73-84) |
| `case` with variable and pinned-variable clauses | correct (data.ex:44-53) |
| nested `case` on one line | known 2.6 (data.ex:57) |
| `case` piped into, `with` multi-clause | correct (misc.ex:84-103) |
| `with` success body literal | line missing, known 2.1 (misc.ex:79) |
| `Logger` purged / runtime-filtered | N8 |
| `ExUnit.Assertions.assert`/`refute` in lib code | correct at line level; failure branches on the same line, known 2.6 (misc.ex:25-28) |
| `@attr`, `__MODULE__`, `-1`, `[1, 2]`, 2-tuples as `if` branches | line missing, known 2.1 class; all of these are literals after expansion (misc.ex:51, 53, 149, 157); 3-tuples have metadata and are correct (misc.ex:165) |
| function body that is a literal on its own line | wrong line (def line), N10 |
| `alias`/`require`/`import` in a body | compile to atom literals on the `def` line, harmless (misc.ex:69-73) |
| `if x,\n do: a(),\n else: b()` | correct (extra.ex:99-101) |
| `match?` multi-line | single counter, known 2.5 (extra.ex:105) |
| `quote` in a runtime function | correct (misc.ex:126) |
| unquote fragments generating several `def`s | N6 |
| unreachable `defp` | N9 |
| `EEx.function_from_string` | N5 |
| `EEx.function_from_file` | N4 |
| module defined by a macro on the caller line | correct per function, but all functions share the call line, known 2.3 (gen.ex:14) |
