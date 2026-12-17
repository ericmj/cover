# Coverage in Elixir: state, issues, and a native implementation

Status: in progress. Started 2026-12-17.

Environment for every measurement in this document unless a section says otherwise: Elixir 1.21.0-dev built from 6f635d4 (`/Users/ericmj/code/elixir/bin/elixir`), Erlang/OTP 29.2 with the JIT (`code:coverage_support()` returns `true`), macOS (Darwin 27.0.0).

## 1. How coverage is measured today

Elixir doesn't measure coverage itself. `mix test --cover` calls `Mix.Tasks.Test.Coverage.start/2`, which calls `:cover.compile_beam/1` on every `.beam` in the compile path (protocols are taken from the consolidation directory) ([test.coverage.ex:204](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:204)).

For each module, OTP's `cover`:

1. Reads the `abstract_code` chunk with `beam_lib`. Elixir beams don't store that chunk, so `beam_lib` calls `elixir_erl:debug_info(erlang_v1, ...)`, which rebuilds Erlang abstract forms from the stored Elixir definitions map ([elixir_erl.erl:22](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl.erl:22)).
2. Runs `sys_coverage:cover_transform/2`, which walks each clause body and inserts an `executable_line` instruction before every body expression whose line hasn't been bumped yet in the current clause ([sys_coverage.erl:296](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/compiler-10.0.9/src/sys_coverage.erl:296)). Guards and call arguments aren't bumped.
3. Recompiles the forms with `compile:forms/2` plus `force_line_counters` and loads the result. With native coverage the JIT keeps the counters; otherwise each `executable_line` becomes `counters:add/3`.
4. On analysis, keys every counter by `{Module, Function, Arity, Clause, Line}` and, for line-level coverage, merges all counters on a line: the line is covered if any of them is non-zero ([cover.erl:2780](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl:2780)).

The only input is the line number on each Erlang expression. Mix reads `:cover.analyse(:coverage, :line)`, drops line 0, and sums per module.

## 2. Issues found so far

Verified with a test project at `/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/scratchpad/covx` and the per-line dump script `.../scratchpad/annotate.exs` (imports the exported `.coverdata` and prints `:cover.analyse(mod, :calls, :line)` next to each source line).

### 2.1 Literal-only branches have no executable line

Elixir AST literals (atoms, numbers, binaries, lists, 2-tuples) carry no metadata. When a branch body is a bare literal, `elixir_erl` gives it the parent's line, `sys_coverage` sees that line already bumped, and no counter is created. The branch is never reported, covered or not.

Observed: `if x do do_this() else :default end` (the `:default` line has no counter, documented in `mix test.coverage`), and multi-line `x ||\n  :fallback` (no counter on the `:fallback` line, not documented). `&&` and `unless` expand the same way.

`case` and multi-clause `with ... else` work because `elixir_erl_clauses:clauses/2` uses the `->` metadata as the clause annotation. `cond` and `fn` only partly work; see 3.1.

### 2.2 Single-clause `with ... else` loses its line (bug)

[elixir_erl_pass.erl:425](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_pass.erl:425) matches `{'->', _, [[{Var, VarMeta, Kind}], Clause]}` and translates `Clause` with the `with` annotation, discarding the `->` metadata. `else _ -> :error` on its own line got no counter; a two-clause `else` had counters on both lines.

### 2.3 Macro expansions collapse onto the caller's line

Code from a `quote` without `location: :keep` gets the caller's line. `use Covx.Macros` injecting `injected_a/0` and `injected_b/0` produced one line that showed covered when only `injected_a/0` ran, because `merge_dup_lines` marks a line covered if any counter on it fired.

Macros with `location: :keep` from another file (for example `use GenServer`) emit a `-file` attribute pointing to that file, and `sys_coverage` turns instrumentation off for forms after a foreign `-file` attribute. That code isn't measured at all.

### 2.4 Macro bodies count as uncovered

`defmacro` bodies compile to `MACRO-*` functions, which `cover` instruments like any function. They run at compile time, before `cover` starts. `Covx.Macros` reported 0 of 2 lines covered although both macros ran while compiling the test project. The same applies to any function that only runs at compile time.

### 2.5 Multi-line expressions get one counter, which fires before evaluation

The bump is placed before the whole expression and keyed to the outermost call's line. In a pipeline that is the last stage. `plain_pipe(nil)` raised `FunctionClauseError` in its first stage (`String.trim/1`), and the last stage's line still showed as covered; the earlier stage lines had no counter. Arguments split over several lines get no counters.

### 2.6 Line granularity

`x || do_that()` on one line is covered when `do_that()` never runs. `def defaults(a, b \\ 1)` shows the `def` line red until the default-argument clause runs, because the generated clause is placed on that line. There is no branch, condition, or column information anywhere in the pipeline.

### 2.7 Modules without debug info disappear

`:cover.compile_beam/1` returns per-module errors inside its result list. Mix only checks for `{:error, _}` from the whole call ([test.coverage.ex:209](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:209)), so `Covx.NoDebug` (`@compile {:debug_info, false}`) was absent from the report and the totals, with no warning.

### 2.8 Instrumented code goes through a second compiler path

`cover` compiles the rebuilt forms with `compile:forms/2`, which runs `erl_lint` and the Erlang front end. Elixir's normal build goes from forms straight to Core with `v3_core` and skips `erl_lint` ([elixir_erl_compiler.erl:57](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_compiler.erl:57)). Any form Elixir emits that the Erlang front end rejects breaks coverage; [elixir_erl.erl:250](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl.erl:250) already works around one case (generated `-file` attributes). All 102 Mix modules cover-compiled without errors in 273 ms.

### 2.9 Reloaded modules lose counters (from source, not tested)

[cover.erl:2383](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl:2383) logs "Failed to collect coverage information. Has it been reloaded or unloaded?" when a module was replaced, which is what `:meck`-based mocking does.

## 3. More issues

Found by two research passes. Details, repro snippets and observed counts are in [notes/constructs.md](notes/constructs.md) and [notes/runtime.md](notes/runtime.md). Everything here was reproduced in scratch projects under `.../scratchpad/constructs` and `.../scratchpad/runtime` unless marked "from source".

### 3.1 Language constructs

1. **`cond` is wrong in both directions.** The first condition never gets its own counter, and from the second clause on a literal body shares the condition's counter. `cond_lit(3)` showed `x == 1 ->` red and `x == 2 ->\n :two` green, although `:two` never ran. Cause: [elixir_erl_pass.erl:371](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_pass.erl:371) builds nested cases whose falsy clause reuses the outer meta. The first test project in section 2 shows the same thing: `x > 5 -> :medium` counted 1 for `x = 1`.
2. **Single-expression `for` bodies over list generators have no counter** (covers `into:`, `uniq:` and filters). With `for x <- []` the `for` line shows green, and the body and filter lines have no counter at all. The body is wrapped in a `cons` inside an `Enum.reduce` fun annotated with the `for` line ([elixir_erl_for.erl:120](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_for.erl:120)), and `sys_coverage` munges fun clauses against the enclosing set of bumped lines. Multi-expression bodies, `reduce:` and bitstring generators are correct.
3. **`fn` with `->` on the enclosing call's line and a literal/list/2-tuple body** (`Enum.map(xs, fn x -> {:ok, x} end)`, `{:cont, acc}`) has no body counter.
4. **Generated code from compound expressions.** The generative tester (section 6) found `if x do x end && id(x)` reporting the `if` line as 0 calls after running twice, because its only counter belongs to the implicit `else: nil`. It also found `if ... end || id(x)` reporting 1 call on a line where `id(x)` never ran. The repro is in `verification/generative/minimal_repro.ex`.
5. **`EEx.function_from_file`, and any `def` after `@file`, isn't instrumented.** `@file` produces a foreign `-file` attribute ([elixir_erl.erl:246](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl.erl:246)), and `sys_coverage` switches off after it. Phoenix templates compiled this way have no coverage.
6. **`EEx.function_from_string` collapses a template onto one counter**, and heredoc template lines are annotated one line early because the macro passes `line: __ENV__.line` ([eex.ex:160](/Users/ericmj/code/elixir/lib/eex/lib/eex.ex:160)).
7. **Functions generated with unquote fragments** (`for name <- names, do: def unquote(name)()`) share one line, which shows green when one of them ran.
8. **`@derive` implementations are counted on the `defstruct` line**, which stays red unless something used the derived protocol.
9. **Compile-time-purged `Logger` calls** compile to `_ = fn -> ... end` ([logger.ex:1277](/Users/ericmj/code/elixir/lib/logger/lib/logger.ex:1277)), so the line counts as executed although the message is never built.
10. Literal clause and function bodies are counted on the `->` or `def` line, not the line they're written on. Unreachable `defp`s are dropped from the forms, so they don't count (the compiler already warns).

### 3.2 Runtime and Mix

1. **Umbrella `mix test --cover` breaks apps that already ran (Mix bug).** Before each child app, `cover_compile/1` calls `:cover.stop()` ([test.coverage.ex:218](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:218)). That unloads the previous app's cover-compiled code while its processes still run, so funs it created raise `BadFunctionError`. Both apps pass without `--cover`.
2. **`local_only: true` never takes effect (Mix bug).** `start/2` calls `:cover.local_only()`, which starts the cover server in local-only mode ([cover.erl:1147](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl:1147)). `cover_compile/1` then stops that server and starts a new one in the default mode. Measured effect: in counters mode every hit does a `persistent_term` lookup (8.3x slowdown vs 3.4x with local-only, single process). In native mode every cover-compiled binary is also copied into ETS.
3. **Native counters slow down concurrent code.** In a microbenchmark with 18 parallel tasks: no cover about 15 ms, native mode 740 to 1200 ms, counters mode 220 to 310 ms. Sequential: 78 / 99 / 1300 ms. The JIT does an atomic add (`lock inc` on x86, `ldaddal` on ARM) on one counter array that every scheduler shares. `counters:new(_, [write_concurrency])` spreads that across schedulers. Counts are exact in both modes.
4. **Reloaded modules give three different answers in the same run.** A plain `--cover` run drops the module from the summary, the totals and the HTML. Native mode logs a warning and counters mode logs nothing. Exports contain zeros in native mode and the pre-reload counts in counters mode. `:meck` works, but each new/unload cycle costs about twice as much and prints a warning.
5. **Cover-compiling reloads every module.** `@on_load` runs a second time. A NIF module that's already loaded fails cover-compile and disappears from the report without a message. `:code.which/1` returns `:cover_compiled`, which breaks `priv` lookups. ExUnit loses the "Attempted function clauses" section of `FunctionClauseError`.
6. **Processes started before cover-compile run uninstrumented code**, for example servers started by an alias that runs before `test`.
7. **`mix test.coverage` imports exports without checking them.** Counts from an older source land on the wrong lines: comments show as hit, and real lines show as missed. Lines past the end of the file count in the summary but not in the HTML (80% vs 50% in the repro). Leftover partition files are imported too.
8. **Peer nodes.** With `local_only` (in theory the default), peers run uninstrumented code. With `local_only: false`, Mix never starts or flushes cover on the peers, so their counts are lost when they stop.
9. **Partial runs.** `--failed` and `--stale` apply the threshold to the subset and exit with status 3. A run with no stale tests leaves the old report in place.
10. **Line 0.** Native mode never counts line-0 entries (from `__info__/1` and other generated clauses), counters mode does. Mix drops line 0, but cover's own clause, function and module analyses include it: `{1, 10}` for a module Mix shows as 100%.
11. Smaller: `generated: true` is ignored by `sys_coverage`. `:ignore_modules` only filters the report; ignored modules are still instrumented. Old HTML files are never deleted. Beams stripped for releases can't be cover-compiled.

## 4. OTP primitives and prior art

Full report with file:line references and links: [notes/primitives-and-prior-art.md](notes/primitives-and-prior-art.md). The OTP code referenced is master at cca4e72 (30.0-rc0); the coverage code hasn't changed since 29.2. The key behaviour was checked on 29.2 with hand-built forms.

### 4.1 What the VM offers

- **Probes.** `{executable_line, Anno, Id}` is a body expression in Erlang abstract format. `v3_core` accepts it in any body position (otp `lib/compiler/src/v3_core.erl:1136`), so Elixir can emit it in the forms `elixir_erl` produces. Ids are 32-bit unsigned.
- **`line_coverage` does nothing for Elixir today.** `sys_coverage` is an abstract-format pass in `compile.erl` (line 1909), and Elixir compiles `from_core`, which skips it. A module compiled with `@compile :line_coverage` contained no probes. Björn Gustavsson said the same in https://elixirforum.com/t/how-to-enable-the-native-code-coverage-from-otp-27/70128.
- **Modes** (`+JPcover`, `code:set_coverage_mode/1`): `function`, `function_counters`, `line`, `line_counters`. The mode is fixed per module at load time; `force_line_counters` stored in the beam overrides it. `line` is a byte store and only records whether a line ran. `line_counters` does an atomic increment. OTP's only published measurement, compiler self-compile on an M1 Mac: 7.2 s off, 7.2 s `line`, 8.0 s `line_counters` (https://github.com/erlang/otp/pull/7856).
- **Reading counters.** `code:get_coverage(line | function | cover_id_line, Mod)`. Ids only come back with `cover_id_line` in `line_counters` mode. The compiler can duplicate probes, so entries have to be summed by id. Reading and `code:reset_coverage/1` are separate calls, so increments between them are lost.
- **The JIT keeps one counter per line-table slot, not per id.** When a probe has the same `{File, Line}` as the previous line entry, the loader merges it into that entry ([asm_load.c:343](/Users/ericmj/code/otp/erts/emulator/beam/jit/asm_load.c:343)). Two `case` branches on one line gave one counter, and the first id was lost. Probes on different lines are separate. `debug_line` already inserts duplicates (`insert_duplicates`), so per-probe counters on one line would take a small loader change, or a unique synthetic line per probe (this worked in a test, and stack traces kept the real lines in the 3 cases tried).
- **Limits.** No native coverage on the interpreter or without the JIT; probes have to become `counters:add/3` there. Native counters belong to the loaded instance of a module, so reloading loses them; https://github.com/erlang/otp/issues/8661 is a meck reload that made `cover:export/1` hang on OTP 27. Locations have no columns, and a module can reference at most 254 files.

### 4.2 Prior art

Go (block counters inserted by source rewriting, about 3% overhead in `set` mode, https://go.dev/blog/cover) and LLVM (`-C instrument-coverage`, regions with counter expressions and expansion regions for macros, https://llvm.org/docs/CoverageMappingFormat.html) both keep source-span metadata separate from per-run counters, and both measure regions instead of lines. JaCoCo uses bytecode probes with branch coverage and reports under 10% overhead (https://www.jacoco.org/jacoco/trunk/doc/flow.html). coverage.py measures arcs. Every maintained Elixir tool (excoveralls and others) wraps `:cover`.

### 4.3 History

In 2016 both maintainers said `cover` can't be made correct for Elixir (https://github.com/elixir-lang/elixir/issues/4659, https://github.com/elixir-lang/elixir/issues/3847). José Valim asked for a community "cover-like tool" in https://github.com/elixir-lang/elixir/issues/6971 and suggested clause-based coverage in https://github.com/elixir-lang/elixir/issues/11237. At least 12 crashes in cover's form round trip were reported between 2014 and 2026; https://github.com/erlang/otp/issues/11524 is still open on OTP 27.

## 5. Can Elixir implement coverage itself, without losing performance?

Yes. End to end it's faster than `mix test --cover`, because nothing is recompiled at test start. At runtime it runs the same JIT instruction as native `:cover`, so it isn't faster per probe unless it changes what it counts. Method, raw numbers and the patch are in [notes/performance.md](notes/performance.md); `bench/bench.sh` reproduces everything (about 12 minutes).

### 5.1 Prototype

`erl_to_core/2` in `elixir_erl_compiler.erl` runs `sys_coverage:module/2` when `line_coverage` is in the compile options (13 lines added, 2 removed), the same way it already handles `beam_debug_info`. Results come from `code:get_coverage(line, Mod)`. Worktree `/Users/ericmj/worktrees/elixir-native-coverage`, commit 978bcfe33eb369e45e9581d7db655a6da6ee5e86, not pushed.

This prototype uses `sys_coverage`'s line selection, so it has every accuracy problem in sections 2 and 3.1. It measures the cost of compile-time instrumentation; it isn't the proposed design.

### 5.2 Numbers

decimal, hex_solver and ecto at pinned SHAs, OTP 29.2 JIT, 18 cores, 10 runs per mode, medians, ratios against plain `mix test` on the same project. The machine was busy with other agents (load average 5 to 24), so these need a rerun on an idle machine.

| | :cover native | :cover counters | prototype |
|---|---|---|---|
| Wall time, whole `mix test` | 1.04x to 1.21x | 1.29x to 1.41x | 0.98x to 1.00x |
| Start-up recompilation | 132 to 451 ms | 168 to 1,116 ms | none |
| Test run time | 0.97x to 1.03x | | 0.97x to 1.03x |
| Collecting results (ecto) | 41.8 ms analyse + 118 ms HTML | | 4.7 ms `code:get_coverage` |

Compiling with instrumentation: `mix compile --force` 1.02x to 1.06x, beams about 3% larger. On ecto with 2 schedulers, cover start-up took 1,206 ms, 93% to 96% of it recompilation. The prototype found the same lines and counts as `:cover`, except 4 lines (3 in hex_solver, 1 in ecto) in code the compiler deletes as dead: `:cover` reports them as never covered and the prototype drops them.

### 5.3 Where it could be faster than OTP

The runtime cost that matters is contention, not the probe instruction. With 18 processes, native counters (`:cover` or the prototype) ran about 12x slower than uninstrumented, because all schedulers increment the same counters. Two ways to do better:

- Use `line` mode (byte store, 2.4x in the same benchmark) by default and report covered/not covered, with counts as an option. Most reports only need covered/not covered.
- Ask OTP for per-scheduler native counters, as `counters` already does with `write_concurrency`.

### 5.4 Design for the real thing

1. **The Elixir compiler emits the probes**, from the expanded Elixir AST, instead of `sys_coverage` guessing from Erlang lines. Literals can't carry metadata, so the compiler places probes on the constructs that do: each clause (`->`, `def`), each branch of `if`/`unless`/`&&`/`||` (including the implicit `else: nil`), each `cond` condition and body, each `for` body and filter, and each pipeline stage. That fixes 2.1, 2.2, 2.5 and 3.1 items 1 to 4 by construction.
2. **Side table.** Probe id to `{file, line, column, kind, parent}`, stored in a beam chunk or the debug info map. Reports become regions and branches, and `file` can be the template or the macro's file (fixes 2.3, 3.1 items 5 and 6).
3. **Macro-origin probes** are attributed to the macro definition or marked as expansions, like LLVM's expansion regions. `MACRO-*` functions and other compile-time-only code are excluded (2.4).
4. **Unique location per probe.** Until the loader merges by id (a small OTP change at asm_load.c:343), every probe needs a distinct synthetic line so that branches on one source line get separate counters.
5. **Build.** The option goes in Mix's compile cache key, or instrumented beams go to their own build path. The mode has to be set before Mix compiles in the same VM, and `line_coverage` must not end up in the stored `compile_opts` (if it does, `:cover` later counts every call twice: 1,868 vs 934 in the prototype run).
6. **Fallback.** Without the JIT, probes compile to `counters:add/3` with `write_concurrency`.

Mix's own bugs (3.2 items 1, 2, 7, 9) are independent of this and can be fixed in the current `:cover` integration.

## 6. How to make sure a new implementation is correct

Plan and proof-of-concept results: [notes/verification.md](notes/verification.md); code under [verification/](verification/). Timings are single runs on the same environment.

Ranked by value:

1. **Golden fixtures with an AST oracle.** Source files carry expected counts in comments (`# cov: N`, several regions on one line in column order: `# cov: 1 0`). An oracle reparses the source with `literal_encoder` so literals get positions, then instruments every statement, branch body, `->` body, `||`/`&&` operand and pipeline stage. In `verification/golden/golden.exs` it matches all 23 annotated lines. `:cover` differs on 9, each tied to a section of this document in a strict list of expected differences (`known_cover.exs`), so a run fails on a new difference and on a listed one that went away.
2. **Generative differential testing.** `verification/generative/gen.exs` generates random nested `if`/`case`/`||`/`&&`/pipe/`fn` programs and runs each with random inputs: 500 programs × 15 inputs in 5.9 s. It checks that the plain, oracle-instrumented and `:cover` builds return the same values, and compares counts. No semantic difference was found, and it found the two bugs in 3.1 item 4.
3. **Report checks.** `verification/report/check_report.exs` compares the HTML rows and the `lynx -dump` text output with the raw counters. It passes on the 6 covx modules and caught a count edited by hand. (lynx 2.9.3 was installed with `brew install lynx` for this.)
4. **Differential testing against `:cover`**, with the strict expected-differences list from item 1.
5. **Lynx proofs** for the pure parts and a few constructs. On a module instrumented by `sys_coverage`, six laws were proven in 28 ms to 1.3 s each. With probes replaced by `ok`, the instrumented module equals the original for all inputs, exceptions included. With counters modelled as process-dictionary updates, results match and the else-branch counter is 1 exactly when that branch runs. Merge commutativity and associativity took 0.5 s and 0.9 to 1.3 s. Building Lynx's Lean library took 50 s; the toolchain (elan, Lean v4.36.0) was already installed.
   Limits: Lynx can't translate `executable_line` ("unsupported Core expression") or `counters:add/3`. Since e1879d1 Lynx translates the original beam of a cover-compiled module, so under `mix test --cover` laws check uninstrumented code without saying so. Proofs are per module; nothing proves the compiler pass for all programs, and nothing can be proven about the JIT. Checking the native design directly needs an `executable_line` model in Lynx.
6. **Mutation testing** of the instrumentation pass (drop, move or duplicate a probe and check the fixtures fail). Evaluated, not built.

Ground-truth oracles from the VM don't help much. `erl_debugger` line breakpoints work on 29.2 (`+D`, `beam_debug_info`), but `debug_line` positions come from the same `sys_coverage` walk as cover, so they miss the same lines. Call-count tracing and `+JPcover function` are independent but only per function. The independent oracle is the AST one in item 1.

## 7. Compile-time coverage of macros

Projects: `.../scratchpad/ctcov` (macro module plus two callers), compiled with the prototype from 5.1 (`ERL_COMPILER_OPTIONS='[line_coverage]'`, `ELIXIR_ERL_OPTIONS="+JPcover line_counters"`), reading `code:get_coverage(line, Ctcov.Macros)` in the same VM right after `Mix.Task.run("compile")`. Script: `.../scratchpad/ctdump.exs`.

It works on a full compile. The modules the parallel compiler loads for expansion are instrumented, so `MACRO-*` functions and helpers called at compile time count: `checked/2` ran 3 times, its `log: true` branch once, `never_used/1` 0 times, and `helper_at_compile_time/1` twice (called from a `for` in a module body). `:cover` can't do this, because it instruments after compilation.

Incremental compilation breaks it. After editing only `a.ex`, the counts covered only that file's expansions: the `log:` branch and `helper_at_compile_time/1` dropped to 0, because `b.ex` wasn't recompiled. Editing the macro module recompiled all three files (Mix's compile-time dependency tracking), and the full counts came back.

Design consequence: compile-time counts have to be stored per caller file in the compile manifest and replaced when that file recompiles. Mix's existing compile-time dependencies make that sound: when a macro module changes, every file that expanded it recompiles. Native counters are global to the VM, and the parallel compiler expands many files at once in one VM, so they can't tell which caller file a hit came from. Probes in `MACRO-*` functions and other compile-time code would need a per-process probe (process dictionary or an ETS table keyed by the compiling process). That's fine for cost, since macro expansion isn't hot. Code in module bodies compiles to a temporary module that's purged after it runs, so its counters would have to be read before the purge.

## 8. Assumptions in `cover` that Elixir metaprogramming breaks

`sys_coverage` doesn't depend on lines being in order. Counters are keyed by line and the analysis looks them up by line, so out-of-order lines alone are harmless. It does make three assumptions that macros break. Project for both repros: `.../scratchpad/reorder`.

### 8.1 Code on a line appears once per path through a clause

`sys_coverage` keeps the set of lines already bumped in the current clause and doesn't bump them again ([sys_coverage.erl:299](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/compiler-10.0.9/src/sys_coverage.erl:299)). For `try`, the `rescue` clauses start with the lines bumped in the `try` body. That's right for hand-written Erlang, where a later expression on an already-bumped line executes together with the earlier one. A macro that unquotes the same block twice breaks it:

```elixir
defmacro retry_once(do: block) do
  quote do
    try do
      unquote(block)
    rescue
      _ -> unquote(block)
    end
  end
end

def run(agent) do
  Reorder.Macros.retry_once do
    step1(agent)   # raises the first time
    step2()
  end
end
```

`run/1` returned `:step2`, but the `step2()` line showed 0 (red). The copy in the `try` body never reached it, and the copy in `rescue` has no counter because the line was already bumped. `step1(agent)` showed 1 call after running twice. Any macro that duplicates caller code (in `try`/`rescue`, in both branches of a `case`, in a hoisted fun) gets undercounted or false negatives this way.

`sys_coverage` partly handles the related case of code after a `case` on a line already bumped inside a branch (OTP-8188, [sys_coverage.erl:324](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/compiler-10.0.9/src/sys_coverage.erl:324)). The fix only applies when exactly one line is shared, and its comment says funs aren't handled ("a bump inside the body shadows the rest of the line"). Hand-written code rarely hits those limits. Macro output, where many expressions share the caller's line, can. I didn't build a repro for that part.

### 8.2 Every line without a foreign `-file` attribute belongs to the module's source file

`cover` maps all counters to the file named by the first `-file` attribute. Code generated from another source without `@file` keeps line numbers from that source, and they land on unrelated lines of the module's file. Repro:

```elixir
EEx.function_from_string(:def, :page, File.read!("priv/page.eex"), [:assigns])  # 12-line template
def other(x), do: ...     # lines 5-7, tested
def untested(x), do: ...  # lines 9-11, never called
```

The report shows `Reorder.Tpl` at 12 of 12 lines covered. The `x * 2` line of `untested/1`, `end` lines and blank lines all show hits, because the template's line numbers (offset from the call's line) cover lines 4 to 15 of `tpl.ex`, past the end of the 12-line file. The same applies to any macro that turns another file's contents into code (`Code.string_to_quoted!(File.read!(...))`), and to `quote line: n`. With `@file` (as `EEx.function_from_file` does) the code isn't measured at all (3.1 item 5), so neither option gives correct results.

### 8.3 One line is one piece of code

Line-keyed counters merged per line (`merge_dup_lines`) assume the code on a line belongs together. Macro output collapses onto the caller's line (2.3), unquote fragments generate several functions on one line (3.1 item 7), and the line counts as covered when any of it ran.

A design where the Elixir compiler emits probes with a side table (5.4) avoids all three: probes are placed per construct on the expanded AST, duplicated code gets its own probes per copy, and each probe records its own file.

## 9. What an Elixir-native tool fixes, and what it can't

"Tool" below means the design in 5.4: the Elixir compiler emits probes while translating the expanded AST (in `elixir_erl`, where the Elixir metadata is still available), keeps a side table id -> {file, line, column, kind}, collects compile-time counts per source file in the manifest (section 7), and Mix reads counters with `code:get_coverage/2`.

Facts this classification relies on, checked on 6f635d4:

- The compiler parses with columns ([elixir.erl:106](/Users/ericmj/code/elixir/lib/elixir/src/elixir.erl:106)), so calls, variables, operators and `->` have line and column. Pipeline stages keep their own call metadata after `|>` expands.
- Literals have no metadata. `literal_encoder` can wrap them in `{:__block__, meta, [literal]}`, but that changes the AST shape every macro sees, so it can't be the default.
- The parser doesn't record where `else` starts. Even with `token_metadata: true`, `if` only carries `do:` and `end:` positions. `||` records `newlines` but not where its right operand starts.
- `quote` drops columns from its output and, without `location: :keep`, replaces lines with the caller's ([elixir_quote.erl:624](/Users/ericmj/code/elixir/lib/elixir/src/elixir_quote.erl:624)). Where macro output came from inside the macro is lost at expansion time.
- `location: :keep` puts `keep: {file, line}` in metadata, but `elixir_erl:get_ann/1` ignores it ([elixir_erl.erl:48](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl.erl:48)). Erlang annotations only carry line and column, and a file only per function through `-file` attributes. The tool has to read `keep` from the Elixir metadata.
- The JIT merges a probe into the previous line-table entry when the `{file, line}` is the same ([asm_load.c:343](/Users/ericmj/code/otp/erts/emulator/beam/jit/asm_load.c:343)). It only compares with the immediately preceding entry, so it only matters for probes that are adjacent in generated code.

Categories:

- **Tool**: fixed by the tool with no other change.
- **Now**: an Elixir or Mix bug that can be fixed today in the current `:cover` integration.
- **Elixir**: needs a change in the parser, `quote`, Kernel, EEx or Logger, outside the tool.
- **OTP**: needs an ERTS change; the workaround is in brackets.
- **No**: can't be fully fixed; the best result is described.

| Issue | Fix | What it takes |
|---|---|---|
| 2.1 literal-only branches (`if ... else :lit`, `x \|\|\n :lit`, `&&`, `unless`) | Tool for detection, Elixir for the exact line, No in general | The probe sits on the generated clause, so the branch is counted and reported at the `if` keyword or the `\|\|` operator, the way LLVM shows branches at the condition. Putting it on the literal's own line needs the parser to record `else` and operand positions, and `if`/`unless`/`&&`/`\|\|` to copy them to the clauses they generate. For a literal passed to any other macro there's no position to recover. |
| 2.2 one-clause `with ... else` drops its line | Now | `elixir_erl_pass.erl:425` uses the `with` metadata instead of the `->` metadata. One-line fix. |
| 2.3 macro output on the caller's line | Tool for separation, Elixir for the macro's own lines | Each injected function, clause and branch gets its own probe, so `injected_b/0` shows as not run, but all on the `use` line. Mapping back to lines inside the macro needs `quote` to keep origin positions in a separate metadata key. That makes quoted ASTs differ, which breaks code comparing `quote` output, so it would have to be opt-in or kept internal to the compiler. `location: :keep` code from other files is Tool: the side table records the `keep` file. |
| 2.4 macro bodies counted as uncovered | Tool | Compile-time collection (section 7): per-process probes in code that runs at compile time, counts stored per caller file in the manifest. |
| 2.5 one counter per multi-line expression, firing before evaluation | Tool | A probe per call, placed after its arguments are evaluated. Pipeline stages keep their own metadata. Literal arguments have the same limit as 2.1. Costs extra probes; not measured. |
| 2.6 line granularity, `def f(a, b \\ 1)` line | Tool, plus OTP for adjacent probes on one line | Columns exist for calls and operators, so `x \|\| y()` on one line becomes two regions. Distinct counters for probes adjacent on one line need the loader to keep duplicates, as it already does for `debug_line` [or a synthetic line per probe, or own counters for those probes (9.3)]. The default-argument clause is a probe kind the report can show separately. |
| 2.7 modules without debug info dropped | Tool | Instrumentation at compile time doesn't need debug info. Now: Mix could warn. |
| 2.8 second compiler path | Tool | No round trip through Erlang forms and `compile:forms/2`. |
| 2.9, 3.2.4 reloaded modules lose counters | Tool plus meck/Mimic cooperation (9.6 item 3) | Loading a module drops its native counters. The tool exposes a snapshot call, made from a `:defmodule` tracer and by mocking libraries before they replace a module. No OTP change. The three inconsistent answers go away because there is a single collection path. |
| 3.1.1 `cond` false positive and negative | Now, and Tool | `elixir_erl_pass.erl:371` reuses the outer metadata for the falsy clause. The tool puts a probe on each condition and each body. |
| 3.1.2 single-expression `for` body | Tool | A probe in each generated fun body. |
| 3.1.3 `fn` with a literal body on the call's line | Tool, maybe OTP | A probe per fn clause. Whether it gets its own counter depends on what precedes the lambda's code in the line table [synthetic line if not]. |
| 3.1.4 `if ... end && x` miscounts | Tool | Probes on the generated clauses of each construct. |
| 3.1.5 `EEx.function_from_file`, `@file` not measured | Tool | Probes record their file. OTP limits a module to 254 files in the line table, which doesn't matter in practice. |
| 3.1.6 `EEx.function_from_string` collapse, heredoc lines off by one | Elixir (EEx) | EEx has to give each template expression its own line and pass the heredoc's real starting line ([eex.ex:160](/Users/ericmj/code/elixir/lib/eex/lib/eex.ex:160)). |
| 3.1.7 unquote-fragment functions on one line | Tool | A probe per function, reported as several functions at one line. |
| 3.1.8 `@derive` counted on `defstruct` | Tool, Elixir for the right line | The tool can tag derived implementations. Putting them on the `@derive` line needs Kernel to pass that metadata on. |
| 3.1.9 purged `Logger` calls look executed | Elixir (Logger) | `generated: true` can't be used to exclude code, because Kernel marks `if` clauses generated too. Logger needs to mark the purged fn with a dedicated "not executable" metadata key the tool honours. |
| 3.1.10 literal bodies on the `->`/`def` line; unreachable `defp` | Same as 2.1; Tool | The compiler already knows which `defp`s are unreachable and can report them as such. |
| 3.2.1 umbrella `:cover.stop()` | Now | Mix bug in `cover_compile/1`. |
| 3.2.2 `local_only` lost | Now | Mix bug; irrelevant with native probes. |
| 3.2.3 native counters slow under concurrency | OTP, or Tool with own counters (9.3) | Needs per-scheduler or striped native counters in the JIT. Without that, either `line` mode (2.4x in the benchmark, no counts) or own counters with `write_concurrency` (fast under contention, slower sequentially). |
| 3.2.5 cover-compile reloads every module | Tool | No reload: `@on_load`, NIFs, `:code.which/1` and ExUnit's clause blame behave as without coverage. |
| 3.2.6 processes started before cover-compile | Tool | The coverage mode is set at VM start, so modules are instrumented from their first load. |
| 3.2.7 exports merged unchecked | Now, and Tool | Store each module's beam MD5 in the export; refuse or skip a mismatch. |
| 3.2.8 peer nodes | Tool, No for crashed nodes | Instrumented beams run instrumented on peers started with the coverage mode; the tool collects before the peer stops. Counts on a node that crashes or is killed are lost. |
| 3.2.9 partial runs and threshold | Now | Mix policy. |
| 3.2.10 line 0 | Tool | No line-0 probes. |
| 3.2.11 `generated`, `:ignore_modules`, stale HTML, stripped beams | Now, and Tool | |
| 7 compile-time counts and incremental builds | Tool | Per-file counts in the manifest; Mix's compile-time dependencies keep them valid. Module-body code needs its temporary module's counters read before it's purged. |
| 8.1 duplicated unquoted code | Tool | Each copy gets its own probe. |
| 8.2 code generated from another file | Tool when the generator records the file, Elixir (EEx), No in general | EEx can put the template file in metadata when given `file:`. A generator that turns another file into code without recording the file can't be fixed; the tool can at least flag lines past the end of the file. |
| 8.3 one line, several pieces of code | Tool | A probe per region with columns. |
| Reading and resetting counters are separate calls | Not needed | A report reads once at the end. Per-test coverage can read the cumulative counters at test start and end and subtract, with no reset. Concurrent async tests share the counters either way, so per-test attribution only works for synchronous tests. |

### 9.1 What can't be fixed

1. **Positions of literals in arbitrary macro output.** Literals have no metadata, and adding it changes the AST that every macro pattern-matches on. Kernel's own constructs can be fixed (Elixir row above), and the tool can always count the branch and report it at the construct that generated it.
2. **Where macro output came from inside the macro**, for code quoted without `location: :keep`. `quote` discards it. Keeping it means an AST change that's visible to users (`quote` output comparisons), so it could at most be opt-in or compiler-internal.
3. **Code generated from external sources by generators that don't record the file.** No information to recover.
4. **Counts from nodes that crash or are killed** before collection.

Everything else is fixable. Most of it is fixable by the tool alone.

### 9.2 Changes needed outside the tool

- **Elixir, independent of the tool:** fix one-clause `with ... else` (`elixir_erl_pass.erl:425`) and `cond` (`elixir_erl_pass.erl:371`). In Mix: the umbrella `:cover.stop()`, the lost `local_only`, validating exports, the threshold on partial runs, and a warning for modules that couldn't be cover-compiled.
- **Elixir, for the tool:**
  - Probe emission plus the side table in `elixir_erl`.
  - An instrumented build in Mix (compile cache key or separate build path) and compile-time counts in the manifest.
  - Parser positions for `else` and operator operands, propagated by Kernel's `if`/`unless`/`&&`/`||`.
  - EEx line fixes and template file metadata.
  - A metadata key to mark code as not executable, used by Logger.
  - Optionally, opt-in origin tracking in `quote`.
- **OTP, only if the tool uses the JIT's native counters (9.3):**
  - The loader keeps a separate counter per probe id on the same location (asm_load.c:343, as already done for `debug_line`). This is about correct data: without it, branches whose probes are adjacent on one line share a counter. Workaround: a synthetic line per probe.
  - Per-scheduler native counters. Performance only. Trade-off without it: `line` mode, no counts.
  - (Counters across reloads turned out not to need an OTP change; see 9.6 item 3.)

### 9.3 Native counters or our own

The design in 5.4 keeps counters in the VM: the compiler emits `executable_line` probes, the JIT counts them, and `code:get_coverage/2` reads them. That's where all three OTP items come from. The alternative is counters the tool owns: each probe becomes `:counters.add(ref, id, 1)` (or `:atomics`) with ids the compiler allocates.

Own counters remove all three OTP items: every probe has its own index, `counters:new(_, [write_concurrency])` spreads increments across schedulers, and counters keyed by module in `persistent_term` survive a reload of the same instrumented beam.

The cost is the lookup. `:cover` can embed the counters reference as a literal because it compiles at runtime after creating the counters ([cover.erl:2304](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl:2304)). A beam compiled ahead of time can't, so each probe has to fetch the reference, for example `:counters.add(:persistent_term.get({Cov, Mod}), id, 1)`. Because of the Mix `local_only` bug (3.2.2), that's what `:cover`'s counters mode did in the benchmark (5.2), so it's a measurement of this design:

| project | plain test run | own counters (`:cover` counters mode) | native |
|---|---|---|---|
| decimal | 967 ms | 1080 ms (1.12x) | 972 ms (1.01x) |
| hex_solver | 1172 ms | 1677 ms (1.43x) | 1168 ms (1.00x) |
| ecto | 2994 ms | 3016 ms (1.01x) | 2994 ms (1.00x) |

Median of 10 runs, `bench/results/run2`, machine not idle. A single-process microbenchmark gave 8.3x with the lookup and 3.4x with an embedded reference.

The two can be mixed per probe. Native probes go everywhere the JIT gives each one its own counter. Own counters go only where it doesn't: probes adjacent on one line, and code that runs at compile time, which needs per-process attribution anyway (section 7).

### 9.4 The OTP changes also help Erlang's `cover`

All three apply to `cover` on the JIT as it is today, for Erlang code too, with no change to `cover`:

- **Loader merging probes on one line is a bug in `cover`'s results.** Repro in `.../scratchpad/erlcov/sameline.erl`. `f(a) -> one(); f(b) -> two().` is written on one line. `sys_coverage` gives each clause its own probe (ids 2311 and 4), but after loading, `code:get_coverage(cover_id_line, sameline)` has only id 2311. After 3 calls to `f(a)` and 1 to `f(b)`, the id had count 4. `cover:analyse(sameline, calls, clause)` reported clause 1 = 4 and clause 2 = 0. Line-level results are unaffected. Clause- and function-level analyses are wrong for clauses or `sys_coverage`'s OTP-8188 extra probes that end up adjacent on one line.
- **Per-scheduler counters** would remove the slowdown of `line_counters` for CPU-bound code that many processes run at once, for every program run under `cover` (numbers in 9.6 item 2).
- **Keeping counters across reloads** helps less than it looks. https://github.com/erlang/otp/issues/8661 (MongooseIM, OTP 27) happens on peer nodes: there `cover:is_compiled/1` returns `{error, not_main_node}`, so meck takes no snapshot and reloads the plain beam on unload. Keeping counters would only bring back the counts from before the mock; calls after unload aren't counted either way (reproduced, [notes/reload-counters.md](notes/reload-counters.md)). https://github.com/erlang/otp/pull/8742 now logs the failure and drops that module's coverage.

### 9.5 Standard library or Hex package

Outside the Elixir fixes in 9.2, a package can do most of this, with the same runtime performance, but not everything.

**A package has the same information.** The `elixir_v1` debug info chunk contains the expanded Elixir AST with full metadata: `->` clauses with line and column (the one-clause `with ... else` has `{:->, [line: 56, column: 9], ...}`), columns on calls, and `keep`. That's the same input `elixir_erl` translates, so a package reading it at test start can place the same probes as a compiler pass. It can get the Erlang forms through the documented `debug_info(erlang_v1, ...)` backend callback and turn marker calls into `executable_line`, so it can also use native counters. Runtime cost is the same; probes are the same instructions.

**Hooks a package can use:**

- **Compiler tracers and `@after_compile` don't work.** Elixir marks a compiled module available to waiting files (`make_module_available`, [elixir_module.erl:239](/Users/ericmj/code/elixir/lib/elixir/src/elixir_module.erl:239)) before it runs `@after_compile` callbacks and the `on_module` tracer event (:241, :242). In the repro `.../scratchpad/pkgcov`, a tracer cover-compiled each module on `on_module`. In 3 of 3 runs all expansions of `Ctcov.Macros` ran the uninstrumented module first, and every macro line ended at 0.
- **Rewriting source before compiling, as Go's cover does, isn't sound in Elixir.** Probes inserted before expansion become part of the arguments macros receive. That changes what macros pattern-match on, for example query DSLs, `quote`, typespecs and guards. Which positions are evaluated code is only known after expansion.
- **A parse transform in `ERL_COMPILER_OPTIONS` works, with full Elixir metadata.**
  - `elixir_erl:compile/2` appends the env compiler options to every module's compile options ([elixir_erl.erl:154](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl.erl:154)), without the deprecation warning that `@compile {:parse_transform, _}` gets ([elixir_module.erl:291](/Users/ericmj/code/elixir/lib/elixir/src/elixir_module.erl:291)).
  - The transform runs before the binary exists, so before load. Its options include `{debug_info, {elixir_erl, {elixir_v1, Map, Specs}}}` ([elixir_erl.erl:530](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl.erl:530)): the expanded Elixir definitions with all metadata.
  - PoC in `.../scratchpad/pt/cov_pt.erl` on the unmodified Elixir build with `+JPcover line_counters`. It instruments with `sys_coverage` and gave compile-time macro counts identical to the prototype (section 7): 2/3/1/2/0/2. A real package would place its own probes from `Map` instead.
  - Elixir calls the transform twice per module, the second time on forms that already have probes, so it has to skip forms it has already instrumented. Without that every count doubled.
  - A Mix compiler listed before `:elixir` can do the setup and keep per-file compile-time counts in its own manifest.

**What the parse transform route costs a package:**

1. **It depends on mechanisms marked for removal.** Elixir has a TODO to drop parse transform handling in v2.0 ([elixir_erl_compiler.erl:62](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_compiler.erl:62)), and the `elixir_v1` map format is internal. Core would replace this with a supported hook, or own the tool.
2. **The forms go through the Erlang front end** (`compile:noenv_forms/2` with `to_core0`, including `erl_lint`). That's the second compiler path from 2.8, which Elixir's normal build skips. Compile-time cost not measured.
3. **Setup.** `ERL_COMPILER_OPTIONS` is read once per VM and cached ([elixir_erl_compiler.erl:50](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_compiler.erl:50)). It applies to every Elixir and Erlang file compiled in that VM, deps included. So the transform module has to be loadable before deps compile (an archive, or overwriting the cache key from a Mix compiler, which is private), and the coverage mode has to be set at VM start.

The runtime reload issues (3.2.5, 3.2.6) don't apply on this route: beams are instrumented when written.

**Middle ground:** Elixir adds a supported compiler hook that receives the expanded definitions map before translation and can return it with probes, and the tool lives in a package. That keeps the stable contract in core and the reporting outside.

**What doesn't change:** runtime cost, the report, partition exports and umbrella handling. Mix's `test_coverage: [tool: ...]` already lets a package replace the default.

### 9.6 How to send the OTP changes

Three PRs, one per change. They touch different code, have different reviewers and costs, and a problem in one shouldn't hold back the others. OTP takes bug fixes against `maint` and new features against `master`.

1. **Separate counters for probes on one line (bug fix, `maint`). Opened as https://github.com/erlang/otp/pull/12444.**
   - Who hits it: anyone using `cover`'s clause- or function-level analysis, or `code:get_coverage(cover_id_line, _)`, on code with several clauses or `sys_coverage` fix-up probes on one line.
   - Input: `f(a) -> one(); f(b) -> two().` (9.4).
   - Change: in `op_executable_line_II` in `asm_load.c`, add a new line entry when the previous entry already counts a different cover id. Only modules loaded in `line_counters` mode are affected. No emitter changes.
   - Worktree `/Users/ericmj/worktrees/otp-coverage-same-line`, branch `ericmj/erts/coverage-same-line`, commit 166f897d9497225d27189c955de6cc71cecffb29 on upstream `maint` b0d493714cbd (29.2); the first local version was a3661bb, before the review fixes (`cover:reset(M)` in the new `cover_SUITE` case, and a commit-message note on `code:get_coverage(line, M)`). Details: [notes/otp-same-line-fix.md](notes/otp-same-line-fix.md).
   - Tests: new `code_coverage_SUITE:same_line` (kernel) and `cover_SUITE:same_line_clauses` (tools). On the unmodified emulator they fail: `code_coverage_SUITE` 3/4 with cover ids 2, 5 and 9 missing, and `cover_SUITE` 42/43 with clauses reported 4/0 instead of 3/1. With the fix: 4/4 and 43/43.
   - Stack traces: identical across modes `none`, `line` and `line_counters` and between the two emulators. Seven compiler `_cover_SUITE` variants under `+JPcover line_counters` pass (88 cases). In those modules 26 cover ids were lost before the fix, so the line table grew by 26 entries.
   - `code:get_coverage(line, M)` returned repeated lines before the fix too (line 14 twice); the fix adds more of them in `line_counters` mode (`[{4,1},{4,3}]` instead of `[{4,4}]`). `cover`'s results don't change.
   - Wider runs at 166f897 ([notes/otp-same-line-fix.md](notes/otp-same-line-fix.md), "Wider test runs"). arm64: `erl_debugger_SUITE` 27 ok/1 skipped (the skip is hard-coded in the suite), erts `code_SUITE` 29/29, `trace_call_count_SUITE` 10/10, kernel `code_SUITE` 57/57, all of `lib/tools` 143 ok/7 skipped, all 30 compiler `*_cover_SUITE` with `+JPcover line_counters` 517/517. x86-64 (cross-built, JIT, run under Rosetta with `+JMsingle true`): the new tests fail on base and pass with the fix; compiler `*_cover_SUITE` 517/517 on both. `cover_SUITE:distribution_export` fails on both x86-64 builds, base included, and passes when run alone; that build has no crypto, so 6 cases skip, `stop` among them. No test passes on base and fails with the fix.
2. **Per-scheduler native counters (performance, `master`). Confirmed, issue first.** Full report: [notes/contention.md](notes/contention.md); scripts in `bench/contention/`.
   - Mechanism: 18 processes running one instrumented module took 118x the uninstrumented time (1,935 ms against 16.4 ms), growing linearly with the process count. With each process on its own copy of the module (same instruction, separate counters) it was 1.18x, and `line` mode 1.04x. xctrace attributes 98.7% of cycles to backend stalls in the shared case. One shared cache line takes about one atomic add per 5.5 ns for the whole machine, whatever the instruction (`ldaddal`, `ldadd`, `stadd`), so a cheaper instruction wouldn't help. The counters need per-scheduler storage.
   - Real workloads, median of 9 runs against no coverage at the same process count:
     - Jason decode+encode of a 213 KB document: 14.9x with 18 processes, 10.4x with 8, 1.06x with 1. `line` mode at 18: 1.18x.
     - hex_solver resolving 3,000 Hex releases per process: 1.61x with 18, 1.54x with 8, 1.07x with 1. `line` mode at 18: 0.96x.
     - Bandit over loopback HTTP: 1.01x (about 130k req/s in every mode; probably limited by loopback TCP, not profiled).
     - Ordinary test suites (5.2): 0.97x to 1.03x.
   - Who hits it: CPU-bound code that many processes run at once under coverage, such as parallel property tests, `Task.async_stream` over a parser or solver, and load tests.
   - The machine wasn't idle (load 5.7 to 35, much of it the benchmark's own schedulers); every effect is outside the min-max range of its baseline. The earlier 2.4x for `line` mode didn't reproduce.
   - Check before proposing: `counters` with `write_concurrency` still showed contention (267 ms shared against 154 ms per process), possibly 64-byte padding on 128-byte Apple Silicon cache lines. Not verified.
3. **Counters across reloads: don't send.** Full analysis: [notes/reload-counters.md](notes/reload-counters.md).
   - Each loaded instance has its own counter array, and the JIT bakes its address into the code. `cover` moves native counts into its ETS table on every analyse and export, so a reload only loses counts since the last collection.
   - On the main node, meck and Mimic already export before mocking and re-import after unload. In the test only calls from a process still running old code were lost.
   - The #8661 case is peer nodes (9.4). The fix belongs in meck: on a peer, call `cover:get_main_node()`, and on the main node export before mocking, then after unload export, `compile_beam` and import. That sequence was verified (count 5 as expected). No ERTS change.
   - Moving counters to the new instance when the code is identical doesn't help meck, because a mock is loaded and the original purged in between.
   - Runner-up: counters per `{module, MD5}` that outlive instances. It's the only option that also keeps counts from old code and needs no cooperation, but it touches `asm_load.c`, `beam_bif_load.c` and `erl_bif_coverage.c`, has no current user that needs it, and https://github.com/erlang/otp/pull/8742 chose to drop data instead.
   - For the Elixir tool: a public `snapshot(module)` that Elixir calls from a `:defmodule` compiler tracer (which fires before load, `elixir_module.erl:155` against `:238`), and that meck and Mimic call where they call `cover:export` today. Without it, meck new/unload of a module instrumented on disk reloads it with zeroed counters (verified, 3 counts lost).

Items 1 and 2 aren't needed if the Elixir tool uses its own counters (9.3).

### 9.7 Start as a package

Starting as a package lets the probe model, branch reporting and output formats change and break freely while real projects try them, without waiting for Elixir releases. José Valim asked for a community "cover-like tool" in https://github.com/elixir-lang/elixir/issues/6971, so this matches the maintainers' stated preference. What it costs during that phase:

- The hook is the `ERL_COMPILER_OPTIONS` parse transform (9.5). It needs the transform loadable before deps compile (an archive, or overwriting a private cache key) and the coverage mode set at VM start, so installing it is awkward.
- It reads the internal `elixir_v1` map and Kernel's expansion shapes, so it needs CI against each supported Elixir version and main.
- It only gets the parser and Kernel metadata improvements (9.2) once they ship in an Elixir release.

To send to Elixir in parallel: the metadata additions, and a supported instrumentation hook to replace the parse transform route before v2.0 removes it. The tool doesn't need the `with`/`cond` codegen fixes or the Mix fixes (9.8). Moving the tool into core can be decided once the probe model and report format stop changing; with a supported hook, it may not need to.

### 9.8 Decisions (2026-12-17)

- **Single-clause `with ... else` line (2.2): fixing.** One-line change in `elixir_erl_pass.erl:425`, branch `ericmj/with-else-line` in `/Users/ericmj/worktrees/elixir-with-else-line`. The tool doesn't need it (it places probes from the `->` metadata in the expanded AST, which is already correct); it fixes `mix test --cover` today.
- **`cond` codegen (3.1.1): noted, not fixing.** Same reason: only `cover` reads the wrong annotation.
- **Mix `test.coverage` bugs (3.2.1 umbrella `:cover.stop()`, 3.2.2 lost `local_only`, silent per-module compile errors, 3.2.9 threshold on partial runs): noted, not fixing.** All of them are in Mix's default `cover` wrapper, which a tool set with `test_coverage: [tool: ...]` replaces.
- **Mocking libraries: noted, may work on later.** meck (through Mock) and Mimic only snapshot counts when `:cover.is_compiled/1` returns `{file, _}`, so under the new tool each mock of a project module drops its counts since the last read (verified for meck, Mimic from source). They'd need to call the tool's `snapshot(module)`. Patch purges and reloads modules and has no `:cover` calls in its source (GitHub code search, not run), so it probably loses counts under `cover` today too. Mox defines new modules and isn't affected. The erlang/otp#8661 meck fix (https://github.com/erlang/otp/issues/8661) only matters for distributed `cover` and isn't planned.
- **Per-scheduler native counters (9.6 item 2): no issue filed for now.** Ordinary test suites measured 0.97x to 1.03x; only CPU-bound code run by many processes at once is affected.

## 10. Open questions

- Will OTP accept the same-line counter fix (9.6 item 1) and per-scheduler native counters (9.6 item 2)?
- Region/branch reports need columns. Elixir has them in the AST, but the line table doesn't, so they'd live only in the side table.
- Should the test env always compile instrumented? It cost nothing measurable when coverage was off (5.2), and it would remove the separate build.
- The benchmark numbers in 5.2 need a rerun on an idle machine.
