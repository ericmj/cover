# M2 design: branch coverage

Based on `cover` main at df7deb6 and Elixir 1.20.5 (`/Users/ericmj/code/elixir` at 4a28692). "Design 3.2" means `design.md`. Nothing here changes a decision in design 8; owner choices are in section 6.

## 1. Branch points and arms

A **branch point** is one decision in the source. Its **arms** are the outcomes, and each arm has a count. A count comes either from a **branch probe**, a new probe kind, or it's **derived** as `reach − sum(other arms)`, where `reach` is a branch probe that fires once the decision's input has been evaluated. A point with fewer than two reported arms is dropped (a one-clause `case`; a `with` step with a bare-variable left side, compiled as `=`, `elixir_erl_pass.erl:450`).

Branch probes go in the same traversal of `Cover.Instrument` as line probes, but they never read or write `seen`, are never skipped, and `remove_probes/3` never removes them. An **arm probe** is the first statement of the arm's body, ahead of any line probe there. A **reach probe** is an after-probe (`:cover_probe.hit(id, expr)`) around the input. Definitions without line probes (macros, default-argument clauses, `__struct__/0,1`, unreachable functions) get none.

Only control flow the user wrote is a point. A `case`, `cond`, `with`, `receive`, `try`, multi-clause `fn` or clause of a multi-clause `def`/`defp` without `:column` in its metadata came from `quote` (a macro, `location: :keep` included), because the parser gives every node it produces a column and `quote` gives none; it gets no point and no branch probes. Kernel's `if`/`unless`/`&&`/`||`/`and`/`or` never have a column: they expand to a `case` from Kernel's own `quote`, with only the caller's line copied (`elixir_dispatch.erl:276` → `elixir_quote:linify_with_context_counter/3`), so one the user wrote and one in a macro's `quote` look the same. Such a `case` is a point when the user wrote what it branches on, the `if`/`unless` condition or the left operand of `&&`/`||`/`and`/`or`, which is the `case`'s subject: the subject or a node inside it has `:column` (so `{a, b}` and `[x]` with a written variable count). A comparison (expanded to `:erlang.>/2`), a variable, a remote call and a pipe keep their columns in the subject on Elixir 1.17.3, 1.19.5 and 1.20.5. A `case` with `generated: true`, Elixir's marker for code a macro generated with `quote generated: true` (set on Kernel's cases from Elixir 1.20), isn't a point either. So `generated_call() or other_call()` in a macro's `quote` isn't a point, and `if unquote(user_expr)` in one is, because the user wrote the condition. A condition the user wrote that has no column isn't a point: a literal (`if true`), a module attribute (`if @flag` expands to its value), an alias, a macro call without caller-written arguments (`if debug?()` where `debug?` is a macro), and a template condition the engine rewrites without columns (a HEEx `{...}` expression or attribute value, `@assign` in EEx and HEEx). This leaves out, for example, the `case` every `Logger` call expands to and the functions `defprotocol` and `defimpl` generate, the `case`/`cond`/`with`/`receive`/`try`/`fn`/`def` a project's own macros generate, and the `or` chains of LiveView's change tracking. Code parsed without columns is treated as `quote` output: HEEx `{...}` expressions and attribute values, which LiveView parses without `columns: true`, and projects whose `parser_options` leave out `columns: true`. Line probes don't change.

Kernel's `if`/`unless`/`&&`/`||`/`and`/`or` arrive as `case`. Elixir 1.20 marks them with `type_check: {:case, op}` (`kernel.ex:2084`, `:4055`, `:4381`). Elixir 1.17 to 1.19 don't, so there they're recognised by shape: a first clause `x when :erlang.orelse(x =:= false, x =:= nil)` with `x` in the `Kernel` context, and a bare `x` body for `&&` (first) or `||` (second). `if` and `unless` can't be told apart by shape, so arms are labelled "truthy"/"falsy" everywhere.

Arm probes report the `->` (or clause) line and column; an arm without a position reports its point's.

| Construct | Point at | Arms | Arms Elixir generates |
|---|---|---|---|
| `case` | `case` | each clause | no-match: hidden |
| function clauses (≥2 of one `def`/`defp`) | first clause | each clause | no-match: hidden |
| `fn` (≥2 clauses) | `fn` | each clause | no-match: hidden |
| `if`/`unless` | case line, no column | truthy, falsy clause | `if` without `else` gets a `nil` falsy body (`kernel.ex:4049`): shown (decision 1) |
| `&&`/`\|\|` | operator line, no column | right operand, short-circuit (the pass-through body `x` becomes `hit; x`) | none |
| `and`/`or` | operator line, no column | `false` and `true` clauses | `badbool` clause (`kernel.ex:2073`): hidden |
| `!`, `!!` | not a point | | |
| `cond` | `cond` | each clause body | `erlang:error(cond_clause)` when the last condition isn't a truthy atom (`elixir_erl_pass.erl:138`): shown as "no clause matched" (decision 1), derived from a reach probe on the last condition |
| `with`, each `<-` step | `<-` | matched: arm probe before the next step or the `do` body; not matched: derived from a reach probe on the right side | without `else`, the clause returning the value (`elixir_erl_pass.erl:418`): shown |
| `with ... else` | `with` | each `else` clause | `WithClauseError` (`:430`): hidden |
| `receive` | `receive` | each clause, `after` | none |
| `try` with `rescue`/`catch` | `try` | completed (after-probe on the `do` value), each `rescue`/`catch` clause | none (decision 2) |
| `try ... else` | first `else` clause | each clause | `TryClauseError`: hidden |
| guards, `for` | not points: guards can't hold probes; `for` filters live in code `elixir_erl_for` generates | | |

A derived arm is clamped at 0, because counters are read one after another while processes that outlive the suite may still increment them.

## 2. Columns

The parser runs with columns (`elixir.erl:106`), so `case`, `cond`, `with`, `receive`, `try`, `fn`, `def` clauses, `<-` and `->` (`build_op/3`, `elixir_parser.yrl:763`) carry `column` in the definitions map.

What's missing:

- Kernel's `if`/`unless`/`&&`/`||`/`and`/`or` arrive with the caller's line and no column. Macro output gets only `line` from the call (`elixir_dispatch.erl:276` → `elixir_quote:linify_with_context_counter/3`, `elixir_quote.erl:95`), and `quote` drops columns.
- Literal bodies (`else: :lit`, `-> :ok`) have no position (design 3.2, README 9.1).

Without a column Cover reports `column: nil`: lcov has no column field, HTML shows the point on its line, text prints `line:-`. Design 7.3 fixes both if, besides the `else` and operand positions, `linify` copies the call's column onto the generated case.

## 3. Counters

### 3.1 Which probes are native

Line probes stay native, unchanged. A branch probe is native when all of these hold:

1. the VM runs in `line_counters` mode (`counts: true`);
2. the VM gives each probe on a line its own counter (detected, 3.4), or no other probe in the module has the same line number.

Every other branch probe uses an own counter. In (2), the first probe on a line number in id order stays native, and line probes come first. The JIT merges a probe into the previous line-table entry only when the `{file, line}` is the same (`asm_load.c:343`). Keying on the line number alone, across the whole module, never allows two native probes at one location, whatever the code generator's adjacency. Because no branch probe shares a native counter, line counts stay the sum of line probes and don't change.

### 3.2 Own counters

The transform adds one local, unexported function to the module:

```erlang
'__cover_hit__'(I) ->
    case persistent_term:get({'Elixir.Cover', ?MODULE, Hash}, undefined) of
        undefined -> ok;
        Ref -> counters:add(Ref, I, 1)
    end.
```

An own probe's marker becomes `'__cover_hit__'(K)`, with `K` dense from 1 within the module. The after-probe form becomes `begin V = Expr, '__cover_hit__'(K), V end`. `Hash` is `erlang:phash2` of the probe table, written as a literal. A recompiled module with a different layout then finds no counters and counts nothing, where an out-of-range index would raise `badarg` in user code.

Where the reference lives: in `persistent_term`, one key per module. `Cover.start/2` creates `counters:new(OwnCount, [write_concurrency])` for every module in the compile path whose table has own probes, read from the beam with `beam_lib`, before anything loads. `mix test` calls `start/2` before `app.start` (`mix/tasks/test.ex:606`), and modules load lazily, so counters must exist for modules not loaded yet. A new key doesn't trigger the global process scan that replacing one does. If a key exists already, reset sets each index to 0 with `counters:put/3`. Before `start/2` the key is absent, so compile-time hits are dropped, as the reset in design 3.5 does for native counters. M3 has to create the counters earlier.

Collection: `counters:get(Ref, K)` for each own probe; 0 when the key is absent.

Cost: per evaluation, a local call, a `persistent_term` lookup and a per-scheduler add. README 9.3 measured own counters on every probe at 1.01x to 1.43x; here only shared-line branch probes are own (all branch probes in `counts: false`). M2's exit criteria add wall time on decimal, hex_solver, ecto and the Jason 18-process run (README 9.6), beam size, and the share of own branch probes.

### 3.3 `counts: false`

In `line` mode the VM keeps no ids, and probes on one line merge (`code:get_coverage(line, M)` returns `{Line, Covered}`), so a native branch probe can't be told apart from a line probe. In this mode every branch probe is own, using the same `counters` mechanism, and the report caps arm counts at 1 after computing derived arms. Flags (`atomics` check-then-set) would avoid contention but break derived arms (`1 − 1` when both outcomes happened). The build then depends on the mode, so the build stamp (NOTES, "Answers to the open questions") includes `counts`. Switching the option recompiles the project's own apps, not deps.

### 3.4 Detecting https://github.com/erlang/otp/pull/12444

The check is behavioural, because the PR is unmerged and has no version yet. Before starting the child, `mix cover`:

1. calls `code:set_coverage_mode(line_counters)`;
2. compiles from forms the shape that `code_coverage_SUITE:same_line` tests: `f(a) -> one(); f(b) -> two().` on one line, with `executable_line` ids 1 and 2;
3. loads it, calls `f(a)` twice and `f(b)` once, and reads `code:get_coverage(cover_id_line, M)`;
4. restores the mode and purges the module.

`[{1,2},{2,1}]` means separate counters. `[{1,3}]` means merged. Anything else stops `mix cover` with an error. The result goes to the child as `COVER_SAME_LINE_COUNTERS=1|0` and into the build stamp, so an OTP patch upgrade that keeps `otp_release` at "29" (which Mix doesn't recompile for) still re-instruments. With the fix, every branch probe in `counts: true` is native and `'__cover_hit__'` isn't generated.

### 3.5 Probe table and collected results

Table version 2: `{2, Files, Probes, Points, OwnCount, Hash}`.

- Element `Id` of `Probes` is `{line, FileIndex, Line}`, `{branch, native}` or `{branch, K}`.
- `Points` holds `{FileIndex, Line, Column | nil, Construct, Arms}`. Each arm is `{Label, Line, Column | nil, Source}`, where `Source` is `{probe, Id}` or `{derived, ReachId, [Id]}`.

Version 1 tables are rejected. `Cover.Collect` returns each module as `%{source, files, branches}`, where `branches` is `%{file => [%{line, column, construct, arms: [%{label, line, column, count}]}]}` in table order. Native counts are summed by id, as today.

## 4. Reports

**lcov.** Per `SF` record, in geninfo's order: `BRDA:<line>,<block>,<branch>,<taken>` sorted by line, then `BRF` (arms) and `BRH` (arms with count > 0), then `DA`/`LF`/`LH`. `line` is the point's line, `block` numbers the points on that line from 0 (by module, then column), `branch` is the arm index, and `taken` is the count, or `-` when every arm is 0 and the point's line has count 0 or no probe. Points come from every module with lines in the file, as `DA` lines do.

**What the services do with `BRDA`.** Codecov counts a line with some arms untaken as a "partial", not a hit, in the coverage ratio (https://community.codecov.io/t/coverage-seems-to-be-off/2077). So `BRDA` lowers a project's Codecov percentage when arms are untested, with line coverage unchanged. A `partials_as_hits` option appears in Codecov's code (https://codspeed.io/codecov/umbrella/branches/vlad-ko%3Afeature%2Fimplement-partials-as-hits-lcov); I found no documentation that it applies to lcov. Coveralls shows branch totals, and counts them in the aggregate as `(lines hit + branches hit) / (relevant lines + relevant branches)` only when the repository setting "Branch coverage: include in aggregate %" is on (https://github.com/lemurheavy/coveralls-public/issues/1632, settings at https://docs.coveralls.io/app-ui). The release notes have to say this.

**HTML.**

- Each source table gets a branch cell per line with `taken/total` over the points on that line. A line with an untaken arm is marked partial.
- A `<details>` element under the line lists each point's construct and position, and each arm's label, position and count. No JavaScript is needed.
- `index.html` gets a branch percentage per module and a total.

**Text.** The per-line layout stays byte for byte OTP cover's, so readers of line N and `0..|` greps keep working. Branch data goes in a section appended after the module's file sections: a `Branches in <file>` header, then one line per point, for example `12:5 case  {:ok, _}=3 {:error, _}=0`. Decision 3.

**Summary.** `| Percentage | Branches | Module |`, where `Branches` is the module's branch percentage over its own source file (as for lines), or `-` when it has no points. Decision 4.

**Threshold.** `summary: [threshold: n]` stays a line threshold. A new `summary: [branch_threshold: n]`, unset by default, fails with the same message format ("Branch coverage: … Threshold: …") and exit status 3. Decision 5.

**`cover.etf` and exports.** Both move to `version: 2` with `branches` in each module. `mix cover.report` sums arm counts per `{module, file, point index}` after the digest check. It raises when two exports list different points or arm counts for a file with the same digest, because they were then made by different Cover versions. It rejects version 1 exports with a message to re-run. With `counts: false`, merged arms are capped at 1.

## 5. Verification

**Golden fixtures.** A new annotation, `# br: [3 0] [1 -]`, gives one bracket per point that starts on the line, in column order, with the arm counts in arm order. The existing `# cov:` annotations must all pass unchanged; that's the check that branch probes don't change line counts. New fixture `branches.ex` covers each row of the table in section 1, including one-line `if`, `cond` with and without `true ->`, `with` with and without `else`, `and`/`or`, `receive ... after`, `try` with `rescue`/`catch`/`else`, and multi-clause `fn` and `def`. Position differences (literal arms, Kernel constructs without columns) go in `*.known.exs`.

**AST oracle.** It counts arms in the unexpanded source, where `literal_encoder` gives every node a position: a counter in each clause body, `if`/`unless` always given an `else`, `&&`/`||`/`and`/`or` rewritten to a `case`, and `with` steps given matched and not-matched counters through a renamed copy of the pattern (fine in test code). Points are matched by `{line, construct, ordinal on the line}`; columns are compared only where Cover has one.

**Generative test.** The generator adds `cond` (with and without `true`), `with` (with and without `else`, bare-variable steps), `and`/`or`, multi-clause `fn`, `try` with `rescue`/`catch`, and `receive ... after 0` after sends to `self()`. Each program must give identical values and exceptions, line counts equal to the oracle's (the existing check) and arm counts equal to the oracle's, also when every branch probe is forced own (internal transform option) and in `counts: false`, where arms must equal `min(oracle, 1)`.

**Counter unit test.** A module with a one-line `if` and two `case` clauses on one line, loaded in `line_counters`, must give separate arm counts. It runs with `COVER_SAME_LINE_COUNTERS=0`, and with 1 where 3.4 detects the fix: only locally, on the OTP build at `/Users/ericmj/worktrees/otp-coverage-same-line`, since CI has no OTP with the PR.

## 6. Decisions

The recommended option of each was accepted (design.md decision 10), except that 7 and 8 were decided after the measurements in NOTES.md ("Branch coverage (M2)"), which put own counters above design goal 2: hex_solver 1.12x main's `mix cover`, the Jason 18-process run 1.84x, and 4.3x with `counts: false`.

1. **Which arms Elixir or macros generate are shown.** (a) The false outcomes of `if` without `else`, `with` steps without `else` and `cond` without a truthy last condition, with pattern no-matches (`case`, function clauses, `fn`, `with ... else`, `try ... else`) hidden; (b) none; (c) all, including no-match crashes. Recommend (a). These are the false outcomes branch coverage exists to report; a pattern no-match is usually an intended crash and would be a permanent missed arm. Cost of (a): a `cond` whose last condition is exhaustive but not `true` shows an uncoverable arm. Decided later: control flow a macro generates isn't a point at all, so only control flow the user wrote is (section 1); a Kernel `if`/`unless`/`&&`/`||`/`and`/`or` counts as written when the expression it branches on has a column.

2. **`try` "completed" arm.** Include it, or report only `rescue`/`catch` clauses. Recommend including it, so a `try` tested only on its raising path shows a missed arm.

3. **Text report branch data.** (a) A section appended to `<module>.txt`; (b) a separate `<module>.branches.txt`; (c) none. Recommend (a). It leaves each file section's OTP layout untouched.

4. **Summary table.** Add a `Branches` column (recommended), or keep Mix's two-column table and print a branch total line under it.

5. **Branch threshold.** `summary: [branch_threshold: n]`, unset by default (recommended), or no branch threshold in M2.

6. **Branches in `counts: false`.** (a) Every branch probe own, with `counts` added to the build stamp, so toggling the option recompiles the project's apps (recommended). (b) No branch data in `counts: false`; the build stays mode-independent.

7. **Own counters or synthetic lines.** README 4.1: a unique synthetic line per probe also gives separate native counters at no runtime cost, and works in `line` mode, but stack traces were checked in only three cases and a leaked synthetic line shows users a wrong line. Decided: own counters, no synthetic lines, with the measured cost accepted.

8. **Branch coverage on by default.** Always on in M2, or opt-in with `test_coverage: [branches: true]`, which would add a third build-stamp input. Decided: always on, with no option, although the measurements show a cost.
