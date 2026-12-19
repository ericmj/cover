# M0 notes

Results of the M0 prototype defined in `coverage-research/design.md` section 6. Dates are 2026-12-17.

Environment for everything below: Apple M5 Max, 18 cores, 128 GB, macOS (Darwin 27.0.0), Elixir 1.20.5 (compiled with Erlang/OTP 29) and Erlang/OTP 29.2 with the JIT, both from mise. OTP is the stock 29.2 build, without https://github.com/erlang/otp/pull/12444. Other agents were running on the machine the whole time: the 1-minute load average was between 6.3 and 11.9 during every measurement.

## What exists

* `priv/cover_transform.erl`: the parse transform named in `ERL_COMPILER_OPTIONS`. It filters by source path (`COVER_ROOT`, minus `COVER_EXCLUDE`, minus `.exs`) and skips forms that already carry the probe table, then calls `Cover.Transform`. It leaves Erlang modules unchanged.
* `Cover.Transform.erlang_beams/1`: instruments the Erlang modules in a compile path from the abstract code in their beams (see "Erlang modules"). `mix cover` runs it from `Mix.Task.Compiler.after_compiler(:erlang, ...)`, which the hidden `mix cover.erlang` task registers in the child before `mix test`, and `Cover.start/2` runs it again.
* `Cover.Erlang`: places line probes and branch points in the forms of an Erlang module.
* `Cover.Instrument`: places probe markers on the `elixir_v1` definitions.
* `Cover.Transform`: re-translates with `elixir_erl:debug_info(erlang_v1, ...)`, turns markers into `executable_line`, swaps only the function forms into the original forms and adds the probe table attribute.
* `Cover.Collect` and `Cover.Report`: `code:get_coverage(cover_id_line, Mod)`, per-line counts, the text report in the format of OTP cover's text analysis (what Mix's `--coverage-format text` writes), the Mix summary table, and `cover/cover.etf` with the raw counts. `Cover.Report.HTML` and `Cover.Report.Lcov` write the HTML and lcov reports (see "Report formats").
* `Mix.Tasks.Cover` (`mix cover`): runs `mix test --cover` in a child OS process (design 3.1).
* Tests: unit tests of probe placement, the probe table, collection and the reports (`test/instrument_test.exs`, `test/transform_test.exs`, `test/collect_test.exs`, `test/report_test.exs`), golden fixtures with the AST oracle (`test/golden_test.exs`, 3 fixtures), the generative differential test (`test/generative_test.exs`), and `mix cover` end to end on a sample project and an umbrella (`test/mix_cover_test.exs`, `test/fixtures/project`, `test/fixtures/umbrella`). All test modules are async: the end-to-end modules each run `mix` in their own copy of a fixture project.
* `bench/`: setup of decimal, hex_solver and ecto at the pinned SHAs, the `:cover` comparison and its classifier, and the wall time scripts. Raw results are in `bench/results/`.

Usage in a project:

```elixir
def project, do: [test_coverage: [tool: Cover], ...]
def cli, do: [preferred_envs: [cover: :test, "cover.report": :test]]
defp deps, do: [{:cover, path: "...", only: :test, runtime: false}]
```

## Exit criteria

| Criterion | Result |
|---|---|
| Golden fixtures pass | Yes. `basics.ex` (the fixture ported from `verification/golden`), `constructs.ex` and `operators.ex`. The oracle agrees with every annotation, and Cover agrees with every annotated line except a strict list of literal-only bodies (4 + 2 lines, `basics.known.exs` and `operators.known.exs`), which design 3.2 says are counted on the `if`/`||`/`def` line. |
| Generative test: same values and exceptions, counts match the oracle | Yes. 6,300 programs (seed 1 × 300, seeds 2 to 7 × 1,000), 15 inputs each: no semantic difference, no count difference. The test runs 300 programs (seed 1) in `mix test`. |
| decimal, hex_solver, ecto give the same test results under `mix cover` as plain `mix test` | Yes, apart from two failures that also happen without Cover (below). |
| Per-line comparison with `:cover`, differences listed with causes | Every difference is classified, none unexplained. Below. |
| Wall times, median of ≥5 runs | 7 runs each. Below. |

## Test results on the real projects

Test counts are identical in every mode: decimal 358 passed, 53 skipped; hex_solver 225 passed; ecto 1612 passed. Two failures that aren't Cover's show up in some runs of several modes:

* ecto `Ecto.RepoTest` "prepare_for_query" tests fail with "the table identifier does not refer to an existing ETS table". Each test's `setup` runs `_ = PrepareRepo.start_link(...)`, linked to the test process, and ignores `{:error, {:already_started, _}}`. When the test that started the repo exits, the repo and its ETS table can still be stopping while the next test uses it. Plain `mix test test/ecto/repo_test.exs --seed 406742` failed 2 of 4 runs. It fails more often under instrumentation: in the wall time runs, 3 of 7 plain, 3 of 7 `mix test --cover`, 6 of 7 `mix cover`; in the child-only runs, 2 of 7 plain and 5 of 7 child.
* hex_solver property `union/2 with different version` (`test/hex_solver/constraints/version_test.exs:178`) found `Constraint.union(1.0.0-rc.0, 1.0.0-rc)` returning a range instead of a union, in 3 of 12 full-suite `mix test --cover --seed 0` runs. Generated values differ between runs with the same seed. It failed in none of 15 plain runs and none of 15 Cover runs (8 `mix cover`, 7 child only), but nothing in the failure points at a coverage tool: it's an assertion on `Constraint.union/2`'s return value.

## Comparison with `:cover`

Method: `bench/compare.exs`. `:cover` counts are `cover:analyse(Mod, calls, line)` from `mix test --cover --export-coverage` on the plain build; Cover's are `cover/cover.etf` from `mix cover`, on lines of each module's own source file. Both with `--seed 0`. Two `:cover` runs are compared first, and lines whose counts differ between them are listed as nondeterministic and not compared. hex_solver runs with `--exclude property`: with properties, two `:cover` runs with the same seed differed on 828 of 1,372 lines. All three projects have the same modules in both tools (7, 35, 102).

| | decimal | hex_solver | ecto |
|---|---|---|---|
| lines both instrument | 927 | 1,309 | 5,876 |
| same count | 910 | 1,271 | 5,726 |
| nondeterministic between two `:cover` runs | 0 | 0 | 45 |
| different count, both > 0 | 14 | 34 | 102 |
| one tool 0, the other > 0 | 3 | 4 | 3 |
| lines only Cover instruments | 92 | 194 | 1,361 |
| lines only `:cover` instruments | 41 | 63 | 560 |

In all 10 rows where one tool reports 0, it's `:cover` that reports 0 for a line that ran: a `cond` condition evaluated to false (`num == 0 ->`), a call line whose `&` capture never ran (`HexSolver.PartialSolution:184`, where `Enum.reduce/3` ran 922 times), an `or` operator line whose right operand always ran.

Every differing row is assigned a cause by `bench/classify.exs` (source text plus each module's debug info); the "unclassified" group is empty for all three. Raw rows: `bench/results/compare_*.tsv`, grouped with examples: `bench/results/classify_*.txt`.

| Cause | decimal | hex_solver | ecto |
|---|---|---|---|
| The same count on a nearby line: `:cover` counts a 2-tuple, list or literal on its clause's line (it has no line in the expanded AST), Cover on the line where the expression starts (a variable or call in it) | 35 | 81 | 761 |
| A line inside a multi-line expression (call arguments, list or map elements, interpolations): Cover counts calls on lines no earlier probe counted, `:cover` doesn't | 48 | 86 | 731 |
| Pipeline stage: Cover counts it once its input is evaluated, `:cover` counts the whole pipeline on its last line (README 2.5) | 4 | 35 | 165 |
| Macro body, or code a macro generates with the macro's own line (`quote bind_quoted:`): Cover doesn't instrument macros | 7 | 1 | 110 |
| Clause generated for default arguments: Cover skips it, `:cover` counts it on the `def` line | 4 | 12 | 54 |
| Definitions generated by `defstruct`, `defimpl`, `defprotocol`, `use`: Cover counts them on that line, `:cover` doesn't count `defstruct` | 6 | 23 | 45 |
| Clause head line `pattern ->`: Cover counts the clause there when its body is a literal | 14 | 17 | 41 |
| `def` line: `:cover` counts a literal statement (`:ok`) on the clause's line, Cover counts it with the statement before it | 1 | 3 | 27 |
| `cond` condition: Cover counts each evaluation, `:cover` counts the clause body | 12 | 14 | 12 |
| `true ->` in `cond`: no probe on a literal condition, its body's line counts | 14 | 12 | 11 |
| Line with a call and an anonymous function (`&` capture, one-line `fn`): `:cover` counts the function body, Cover counts entries into the line | 0 | 4 | 22 |
| `for` generator line: `:cover` counts once per element, Cover counts evaluations of the enumerable | 0 | 2 | 20 |
| Function inlined with `@compile {:inline, ...}`: `:cover` loses counts | 3 | 0 | 11 |
| `when` line of a multi-line head: `:cover` counts it and the body, Cover only the body | 0 | 0 | 6 |
| Multi-line `and`/`or`: `:cover` counts the operator line only when the right operand doesn't run, Cover counts every evaluation | 0 | 4 | 5 |
| `if`/`case` line whose first clause body has no line: `:cover` counts that body there, Cover counts evaluations | 2 | 0 | 4 |
| `for` line: `:cover` counts the body's runs there (README 3.1 item 2), Cover counts evaluations | 0 | 1 | 1 |

The inlining row was checked against ground truth: in a copy of decimal without `@compile {:inline, adjust_exp: 1}`, BEAM call-count tracing over the same `--seed 0` run counted 13,072 calls to `Decimal.adjust_exp/1`. Cover reports 13,072 on its lines, `:cover` 8,779.

## Wall times

`bench/bench.sh`: whole-command wall time, 7 rounds, each round running plain `mix test`, `mix test --cover` and `mix cover` once per project, so load changes hit every mode. All builds were compiled before the first round. `--seed 0`, full test suites (hex_solver with properties). Raw: `bench/results/wall_times.tsv`, summary by `bench/summarize.exs`.

| project | plain | `mix test --cover` | `mix cover` |
|---|---|---|---|
| decimal | 1.81 s | 2.08 s (1.15x) | 2.09 s (1.16x) |
| hex_solver | 2.47 s | 2.61 s (1.06x) | 2.78 s (1.13x) |
| ecto | 3.27 s | 3.83 s (1.17x) | 3.83 s (1.17x) |

Medians; load average 7.1 to 11.9. `mix test --cover` exits 3 on hex_solver and ecto because their coverage is under Mix's default 90% threshold; the time is the same either way.

`mix cover` isn't faster than `mix test --cover` here, unlike the 0.98x to 1.00x the research prototype measured (README 5.2). The prototype ran `mix test` directly. To separate the parent VM, `bench/child_only.sh` times the child's command with the same environment, without the parent, against plain `mix test` (7 rounds, load 6.3 to 8.1, `bench/results/child_only.tsv`):

| project | plain | child only |
|---|---|---|
| decimal | 1.54 s | 1.65 s (1.07x) |
| hex_solver | 2.44 s | 2.42 s (1.00x) |
| ecto | 3.32 s | 3.50 s (1.05x) |

So the instrumented test run costs 1.00x to 1.07x, and the parent `mix cover` VM (Mix start, project and dep loading, then waiting) adds roughly 0.2 to 0.4 s, which is the extra VM start design 3.1 expected. The two sessions ran at different loads, so the parent cost is an estimate from the difference of the two ratios, not a direct measurement.

Other costs:

* Compiling: ecto `mix compile --force` (project only), 5 interleaved runs each, median 1.03 s plain and 1.25 s with the transform (1.22x), load 7.3 to 7.6 (`bench/results/compile_ecto.tsv`). The transform translates each module a second time and the forms go through `erl_lint` (README 2.8).
* Beam size: total `.beam` bytes of the project's own ebin, plain vs `_build/test/cover`: decimal 260,068 → 281,176 (+8.1%), hex_solver 458,588 → 486,384 (+6.1%), ecto 1,963,616 → 2,102,780 (+7.1%).
* The first `mix cover` compiles every dep into `_build/test/cover` once.

## Answers to the open questions

### Design 3.1: does `MIX_BUILD_PATH` keep deps and the project consistent?

Yes. `MIX_BUILD_PATH=_build/test/cover` gives the child its own deps, project and consolidated protocols, and Mix's staleness tracking works inside it: later runs recompile nothing. The child never compiles into `_build/test/lib` (`test/mix_cover_test.exs` checks it), and `mix test` and `mix compile` without Cover don't touch `_build/test/cover`. Three things in 3.1 didn't work as written:

1. `ERL_LIBS` alone doesn't make the transform available. Mix prunes code paths that aren't deps before compiling (`compile.all.ex:53`), so the child VM loads the module at start with `-s cover_transform config` (in `ELIXIR_ERL_OPTIONS`, or as an `erl.exe` argument on Windows). A loaded module stays loaded after its path is removed.
2. The transform can't be a module of the Cover package (`src/`): when the child compiles the `cover` dep, Mix purges a module before compiling a source file of the same name (`compile.erlang.ex:95`), and then no parse transform is loaded. It lives in `priv/cover_transform.erl`, and `mix cover` compiles it into the child's build.
3. rebar3 doesn't see the child's `ERL_LIBS`: Mix sets `ERL_LIBS=<build>/lib` for it (`deps.compile.ex:357`), and rebar3 inherits `ERL_COMPILER_OPTIONS`, so Erlang deps (ecto's `telemetry`) failed with "undefined parse transform". `mix cover` also copies the transform to `<build>/lib/cover_transform/ebin`.

The build has a stamp with a digest of the transform's source, of `Cover.Transform` and `Cover.Instrument`, and of the coverage mode (`counts`). When it changes, `mix cover` deletes the project's own apps from the build so they're instrumented again.

### Design 3.3: do the forms from `debug_info(erlang_v1, ...)` match what `compile/2` produces?

Yes, for every module tried: all modules of decimal, hex_solver and ecto (including consolidated protocols, `defimpl`, `@compile {:inline, ...}` and `use GenServer`), the fixtures (including `@on_load`), and the 6,300 generated programs. Only the forms of instrumented functions are taken from the re-translation; every other form of the original module is kept, including `__info__/1` with the real exports MD5, attributes, `-file` and specs. The transform checks that every probe placed in the Elixir AST is found exactly once in the translated forms and raises otherwise. That check found the one case where they don't match: Elixir drops unreachable private functions, so those aren't instrumented.

Elixir calls the transform twice per module, the second time on the first call's output, as README 9.5 says. The probe table attribute marks forms already instrumented.

### Design 3.5: where does the side table live?

In a module attribute, `-cover_probes({1, Files, Probes})`, inserted after the `-module` attribute: `Files` is a tuple of source paths (the module's own file first), and element `Id` of `Probes` is `{FileIndex, Line}`. I chose it over a generated `__cover__/0` because it adds no exported function (`module_info(:exports)`, `__info__(:functions)` and `function_exported?/3` don't change), and it can be read from a beam that isn't loaded (`beam_lib:chunks(Beam, [attributes])`), which the report needs for modules no test loaded. It's regenerated with the module, including on protocol consolidation, because the transform runs again then.

Two things about collection the design didn't anticipate:

* `code:get_coverage(cover_id_line, Mod)` returns `[{Id, Count}]`, not `{{Id, Line}, Count}`.
* An id can appear several times: the compiler copies a probe into every caller of an inlined function, and into blocks it duplicates for different paths through a clause (seen in `HexSolver.PackageLister`). Each copy has its own counter, so counts are summed per id. Before that fix, Cover reported 0 for lines that ran 227 times.

`Cover.start/2` loads every instrumented module in the compile path before the tests (`:code.ensure_modules_loaded/1`), after it resets the counters, as `:cover` does when Mix's tool compiles them. A loaded module keeps its instrumented code whatever a test later does to the code path. Mix loads modules at their first call, so without this a module first called after a test puts the plain build ahead on the code path is loaded from there, without counters: ex_doc 0.40.5's `test/ex_doc/cli_test.exs:5` prepends `_build/test/lib/ex_doc/ebin`, and ex_doc's line total was 27.48% under Cover against 90.46% with Mix's tool. `@on_load` functions run then, before the application starts, as with `:cover`; a module that fails to load is loaded again at its first call. Cost: on hexpm, 711 of the 782 instrumented modules weren't loaded yet, and loading them took 106 to 109 ms (3 runs), on top of the 38 to 49 ms walk over the compile path that resetting already does; ExUnit's time for the suite was 79.3 and 89.1 s in two runs before and 80.8 to 86.2 s in four after (load average 6 to 9), and the reports of two runs before and two after differ only in lines that also differ between two runs of the same code (timing-dependent tests). The sample project's 12 modules and the shadow reproduction's 1 load in under 1 ms.

## Line counting as built

A line's count is the number of times execution entered it. This goes beyond the probe list in design 3.2 in ways the golden and generative tests forced:

* A call on a line that no earlier probe on the same path counted gets a probe after its first argument is evaluated (a pipeline stage counts once its input exists; a multi-line argument counts when it's reached). This is the "after" marker `:cover_probe.hit(Id, Expr)`, which becomes `begin V = Expr, executable_line, V end` with a unique variable.
* A branching construct (`case`, `cond`, `try`, `receive`, `with`, `for`, `fn`) that starts on such a line gets a probe before it, so the line counts its evaluations, not one clause's.
* A `case` whose own line comes after its subject's first line (the operator line of a multi-line `&&`/`||`) counts that line once the subject is evaluated. This means `end || id(x)` counts every time the `||` runs, the same as `x || id(x)` on one line (README 2.6); README 3.1 item 4 had called that a false positive. It was needed to count a line once per evaluation when `&&`/`||` nest on one line.
* A probe is skipped when an earlier probe on the same path counted its line. When a probe that runs on every path lands on a line that an earlier branch may have counted, the earlier branch's probe is removed. A probe inside a branch never removes earlier ones, so a line that ran is never reported as 0. The cost is that a line can be counted twice in one evaluation when it has probes in two branches at different nesting levels; the generative test didn't produce such a case after the fixes.
* The clause of `||` and `&&` that passes the left operand through (a body that is Kernel's variable) gets no probe. A body that is another macro's variable gets one: derived `Phoenix.Param` and credo's `use Credo.CLI.Command` generate functions like `def init(exec), do: exec`.
* Macros (unless `mix cover --compile-time`), default-argument clauses and unreachable functions get no probes.

With these rules a line's count is a sum over its probes, which stays correct on OTP without PR 12444, where adjacent probes on one line share a counter.

## Lines in other files

Code from another file, through `location: :keep` or `@file` (which `EEx.function_from_file/5` sets), carries `file: {path, line}` in its definition's metadata, with the path relative to the directory the compiler runs in. Cover expands the path, so the transform's root check includes those files and the probe table stores absolute paths. The clause's `:line` is the caller's line, so the clause's own probe (a literal body) uses the line from `:file`; `@file` without a line gives 0, and then the clause gets no line of its own. Before this, the relative path failed the root check, so such definitions weren't instrumented at all.

These lines count in the summary and the HTML index under the file they're in, each `{file, line}` once however many modules have a probe on it (see "Report formats"), so a template counts in its own row and a kept macro's file once, not once per module that uses it.

Text report format: `<output>/<module>.txt` stays one file per module. It starts with the module's own source file, byte for byte the format of OTP cover's text analysis that Mix's `--coverage-format text` writes ("File generated from <source> by COVER"). Each other file the module has lines in follows, sorted by path, after a blank line, as another section with the same header naming that file. After the file sections, each file with branch points, in the same order, gets a section headed `Branches in <file>` after a blank line, with one line per point sorted by line and column: `12:5 case  {:ok, _}=3 {:error, _}=0`, the point's line and column (`-` without one), its construct, and each arm's label and count. A module without points gets no such section. Why: tools and agents that open `<module>.txt` and read line N of the source after the 4-line header keep working, a grep for `0..|` also finds uncovered lines in templates and kept macros, and the header line names the file each section is from. A file per source file instead would change the per-module layout Mix users expect, and a kept macro file would mix counts of several modules on one line.

## Report formats

`test_coverage: [format: ...]` selects the reports: `:text`, `:html`, `:lcov`, or a list of them, for example `format: [:html, :lcov]`. The default is `:text`, what Cover wrote before the option existed; Mix's own default is `:html`. `cover/cover.etf`, `cover/uncovered.txt` and the summary are written whatever the format. An unknown format or an empty list stops with an error once the tests have run, before any report is written, as Mix does with an unknown `:format`.

Summary: one row per source file with lines, with the header `File` and the path relative to the project root (the umbrella root in an umbrella), sorted by percentage and then path as Mix sorts its modules, and a `Total` row. A file's lines are those of every module with a probe in it (several modules in one file, `defimpl` for several types, a `location: :keep` macro's file, an EEx template), and each `{file, line}` counts once, with the counts of every module that has a probe on it summed. Each branch point counts once in the same way, as in lcov. This is the grouping lcov uses (`Cover.Report.by_file/1`), so the line total is lcov's `sum(LH)/sum(LF)` and the branch total `sum(BRH)/sum(BRF)`. A file without executable lines (only macros, or only a `defstruct`) gets no row. When any module has branch points, the summary has a `Branches` column between `Percentage` and `File`, with the share of arms taken among the file's points, or `-` when it has none. Without branch points the table has Mix's columns. `test_coverage: [ignore_modules: ...]` is the only way to leave code out: the ignored modules' lines and points are dropped before the grouping, so a file whose other modules have no lines gets no row. There is no option to ignore paths. The text report stays per module.

`--coverage-format`: Elixir 1.21 adds `mix test --coverage-format html|text` (in v1.21.0-rc.0, Elixir commit 7dc32ff; not in 1.20.5). Mix puts `format: :html` or `format: :text` into the options it passes to the tool, replacing the project's `:format` (`Mix.Tasks.Test.process_cover_opts/3`). `mix cover` passes its arguments to `mix test`, so on Elixir 1.21 `mix cover --coverage-format html` writes only HTML, even when the project's `:format` also lists lcov. Mix accepts no other value, so lcov can only be selected in `mix.exs`. Elixir 1.20 and older reject the flag as an unknown option. In an umbrella the flag doesn't change the report: the combined report at the root uses the umbrella's `test_coverage` options (see "Umbrella projects"), and the flag only reaches the children, which export results instead of writing reports.

lcov: `cover/lcov.info` has one `SF` record per source file, sorted by path, with a `DA:<line>,<count>` per line that has a probe, in line order, then `LF` (lines with a probe), `LH` (lines with a count above 0) and `end_of_record`. A file with branch points has, ahead of the `DA` records in geninfo's order, a `BRDA:<line>,<block>,<branch>,<taken>` per arm sorted by line, then `BRF` (arms) and `BRH` (arms with a count above 0). `block` numbers the points on a line from 0, by module and then column; `branch` is the arm's index in its point; `taken` is the count, or `-` when every arm of the point is 0 and its line has count 0 or no probe. Points come from every module with lines in the file, as `DA` lines do. A point several modules have (a `defimpl` for several types, a kept macro's code) is one point with each arm's counts summed, as a line's counts are: two points are the same when everything but their counts is, and the n-th of such equal points in one module matches the n-th in another, so equal points within one module stay apart. Its `block` is numbered under the first of those modules. A file without points has no branch records. No `TN` or function records. Paths are relative to the directory the report is written from, the project root (the umbrella root in an umbrella), which is what Codecov and Coveralls expect. A file's lines come from every module with lines in it (several modules in one file, a `location: :keep` macro's file, an EEx template), and counts of the same line in several modules are summed. Lines and branch points past the end of their file are dropped: they're caller code a `location: :keep` macro filed under its own file (see "What doesn't work"). A file that can't be read when the report is written keeps all of them. A file whose modules have no probes (only macros) gets a record with `LF:0`.

HTML: `cover/index.html` has a row per summary row, sorted by path: the file's path, links to the pages of its modules (every module with lines in it, sorted by name), and the percentage the summary shows, then the total. `cover/<module>.html` shows the module's own source file and then each other file it has lines in, sorted by path, the order of the text report, each as a table of line number, count and source line. Lines with a count above 0 are marked covered, lines with 0 uncovered, and lines without a probe have no count. Pages are per module, not per source file as design 3.6 first said, so they match the text report; the percentage on a module's page covers the lines of its own source file. The pages are static, with one inline stylesheet and no JavaScript or external files; source text, paths and module names are HTML-escaped. A source file that can't be read gets its heading without lines, as in the text report. When a module has branch points, its page says which share of the arms in its own source file were taken, and each source table gets a branch column: a line with points shows the arms taken out of the arms of all its points (`3/4`), and a line with an untaken arm is marked partial unless its count is 0, which stays uncovered. A `<details>` row under such a line lists each point, sorted by column, with its construct and position (`line:column`, or the line alone without a column), and each arm with its label, position and count. `index.html` then has a branch column, with `-` for a file without points. A report in which no module has points has none of this.

uncovered.txt: `cover/uncovered.txt` has a block per source file with a line at count 0 or a partial branch point, sorted by path, from `Cover.Report.by_file/1`: a totals line, then `PATH:LINE: uncovered: SOURCE` per line at count 0 and `PATH:LINE: partial: SOURCE  # CONSTRUCT: LABEL=COUNT ...` per line that ran with an arm at 0 (`Cover.Report.Uncovered`). It's there for coding agents, which find gaps with grep. It was measured with 95 headless Claude Code runs (model claude-opus-5-5) on hexpm's report, against the same `cover/` directory without the file: on per-file questions (every line of one file that never ran, the untaken arms in one file, whether a line range ran) the cost per question was 17% to 39% lower, with one grep instead of `ls`, find and awk over `lcov.info`, and 20 of 20 answers were exact. On diff coverage (which changed lines never ran) the cost was the same with and without the file, because the agent's work there is parsing `git diff` and finding untracked files. The `uncovered:` and `partial:` words are what let agents tell lines that never ran apart from lines with an untaken arm: with the same `PATH:LINE:` shape for both, agents in the benchmark fell back to `lcov.info` on diff coverage.

## Umbrella projects

`mix cover` at an umbrella root runs `mix test --cover` in the child VM as for any project. `mix test` recurses into each child app in that VM, and Mix calls the `test_coverage` tool of each child with the child's compile path and the child's `test_coverage` options (`mix/tasks/test.ex`, `do_run/3`), so every child needs `test_coverage: [tool: Cover]`; `mix cover` checks that before starting and names the children without it. The transform's root is the umbrella root and the deps path is the umbrella's, so every child's own `.ex` files are instrumented and deps aren't.

Each child's `Cover.start/2` resets the counters of the modules in its own compile path before its tests and collects them right after, so a module's counts come from its own app's tests: calls from another app's tests aren't counted, which matches what Mix's docs say about `mix test --cover` in umbrellas ("coverage itself is not measured across the projects"). Collection only looks at beams in the child's compile path (with consolidated protocols taken from the child's consolidation path), so a protocol of app A consolidated into app B's consolidation path isn't reported twice.

With `COVER_EXPORT` set (only in umbrellas), the child's callback writes its results to `_build/test/cover/cover_export/<app>.etf` instead of a report. When the child VM exits, `mix cover` merges the exports and writes one report in the umbrella root's `cover/`, with the umbrella's `test_coverage` options, as `mix test.coverage` does with exported coverage. The export directory is emptied before each run, so an app whose tests didn't run (`mix cover apps/a/test`) isn't in the report.

This differs from `mix test --cover` with Mix's own tool in an umbrella: that writes one report per child in `apps/<app>/cover`, each with its own summary and threshold (checked on Elixir 1.20.5 with this repo's umbrella fixture). One report for all children is what `mix test --cover --export-coverage default` followed by `mix test.coverage` gives.

## Threshold

When the total is below `test_coverage: [summary: [threshold: n]]` (default 90), the report prints Mix's "Coverage test failed, threshold not met" message with the coverage and the threshold, and registers `System.at_exit(fn _ -> exit({:shutdown, 3}) end)`, as Mix's tool does (`mix/tasks/test.coverage.ex`). `summary: [branch_threshold: n]`, unset by default, does the same for the branch total, with `Branch coverage:` in place of `Coverage:` in the message; when both totals are below their thresholds, the message lists both. Without branch points in any module there's no branch total and no branch check. `summary: false` turns off both the table and the checks. When tests fail too, the status is 3: `mix test` calls the coverage callback before it registers its own hook for the failures, and `at_exit` hooks run last registered first, so the coverage hook runs last and its status wins. Checked with Mix's own tool on Elixir 1.20.5: `mix test --cover` exits 3 with a failing test and coverage below the threshold. Where the threshold is checked:

* a single project: in the child VM, which exits 3, and `mix cover` exits with the child's status;
* an umbrella: in `mix cover` after merging the children's results, with the umbrella's options; a child status of 2 for failed tests becomes 3 the same way, because `mix cover` exits through `exit({:shutdown, status})` and the hook runs after it.

## `counts: false`

`test_coverage: [counts: false]` makes `mix cover` start the child VM with `+JPcover line` instead of `+JPcover line_counters` (design 3.4). Line probes are the same in both modes, but every branch probe uses a counter of the module's own in `line` mode (design-m2.md 3.3), so switching the option recompiles the project's own apps, not deps. In an umbrella the umbrella's option decides, because the child apps share one VM.

What the VM returns in `line` mode, checked on OTP 27.3.4.18, 28.5 and 29.2 with a module compiled with `line_coverage` and loaded under `+JPcover line`:

* `code:get_coverage(cover_id_line, Mod)` raises `badarg`. In `erts/emulator/beam/erl_bif_coverage.c` it accepts only `line_counters`, and the loader (`jit/asm_load.c`) records the probe id of each `executable_line` only in `line_counters` mode.
* `code:get_coverage(line, Mod)` returns `[{Line, true | false}]`, one entry per probe location, with the line but not the file of the location.
* `code:reset_coverage(Mod)` works.

So collection in `line` mode can't use the probe table's ids. It takes the set of line numbers with a `true` entry and gives each probe count 1 when its line number is in the set, else 0, and a line's value is the maximum over its probes, so 1 or 0. The `executable_line` forms carry the probe's own line (`Cover.Instrument` builds each marker with `line:` set to the probe's line), so the numbers match the table. The test checks this for a module with lines in its own file and in a `location: :keep` file.

The file is lost, so when a module has probes on the same line number in two files (its own file and a kept macro's or a template's) and only one of them ran, both are reported as covered. Reporting neither would report a line that ran as 0; the choice follows the rule in "Line counting as built" that a line that ran is never reported as 0. This is common in modules with templates: a Phoenix module using `embed_templates` has template lines on the same numbers as its own, so lines that never ran show as covered. Because the summary counts per file, those template lines count as covered in their file's row and in the total; this is accepted. Use the default `line_counters` mode when that matters; `counts: false` is for suites slowed down by many processes running the same code (design 3.4). The fixture projects have no such collision; `test/collect_test.exs` pins it on a probe table.

`mix cover.report` with `counts: false` caps each merged line at 1, so a line covered in two partitions is 1, not 2.

## Partitions and merging

`mix test` passes the coverage tool an `:export` name: the project's `test_coverage: [export: name]`, else `--export-coverage name`, else `MIX_TEST_PARTITION` when `--partitions` is above 1 (`mix/tasks/test.ex`). With a name, `Cover.start/2` writes `<output>/<name>.cover` instead of a report, and prints Mix's "Run ... once all exports complete" message naming `mix cover.report`. No summary or threshold runs then, as with Mix's tool. In an umbrella, the children still export to `_build/test/cover/cover_export`, and `mix cover` computes the same name from its own arguments, the environment and the umbrella's `test_coverage`, then writes the merged results of all children to the umbrella's `<output>/<name>.cover`. A partition in which no app has test files writes nothing, because `mix test` returns before calling the coverage callback ("There are no tests to run"), the same as with Mix's tool.

An export is `term_to_binary` of the collected results (`%{modules: ..., not_instrumented: ...}`, the shape `Cover.Collect.collect/2` returns) plus `version: 2` and `digests`, the MD5 of each source file the results have lines in, read when the export is written. The extension is `.cover`, not Mix's `.coverdata`, so `mix test.coverage` doesn't try to import it.

`mix cover.report` reads every `*.cover` in the output directory, sums counts per `{module, file, line}` and arm counts per `{module, file, point, arm}`, matching points by position, construct and arms, and arms by label and position, takes the union of the not-instrumented lists, and writes the report with the project's `test_coverage` options, threshold included, as `mix test.coverage` does. Before merging, it compares the digest of every file across exports and stops with `Can't merge the coverage exports <a> and <b>: they were made from different versions of <file>` when one differs: line numbers of different versions don't match, so their counts can't be summed. With the same digests, it also compares the branch points of each module and file, everything but the counts, and stops with `Can't merge the coverage exports <a> and <b>: they list different branch points of <module> in <file>, for example because they were made by different versions of Elixir or Cover, or with and without --compile-time` when they differ (the same sources compiled with different `Application.compile_env/3` values can also differ), because every point and arm needs a match. The order may differ: postgrex 0.23.1's `name_to_code/1` has 255 clauses generated from a map with atom keys, whose iteration order follows the order the compiler created the atoms in, so each compile lists the arms of its `:def` point in another order. An export whose `version` isn't 2 stops it with a message to run `mix cover` again. `cover/cover.etf` is `%{version: 2, modules: modules}`, each module with `branches`. In an umbrella it runs at the root and reads the root's output directory; `mix test.coverage` reads each child's instead, because Mix's children export to their own directories. With no exports it stops with an error (exit status 1); `mix test.coverage` prints an error and exits 0, which would let a CI job whose exports didn't arrive pass the threshold without a report.

The digests compare sources between exports only. The text report reads the source files when `mix cover.report` runs, so editing a file after the runs misaligns its report without an error. Exports store source paths relative to the project root and `mix cover.report` expands them against its own directory, so partitions that ran in checkouts at different paths merge.

## Compile-time coverage (M3)

`mix cover --compile-time` (design 6, M3, and decisions 4, 5 and 7) removes the flag from the arguments it passes to `mix test` and sets `COVER_COMPILE_TIME=true` for the child, and `COVER_COMPILE_COUNTS=true` unless the run is a partition other than 1. With it:

* `Cover.Instrument` gives `defmacro` definitions probes like functions, including a `:def` branch point for a macro with several clauses. `defmacrop` never gets probes.
* `Cover.start/2` doesn't reset the native counters or zero the own counters when `COVER_COMPILE_COUNTS` is set, so the counts include every call to instrumented code since the child VM started: macros, and the functions that module bodies, module attributes and macros call. A module body or a module attribute's expression isn't a definition and gets no probe of its own. Every partition compiles the project and counts the same calls while compiling, so only partition 1 keeps them, and `mix cover.report` counts them once.
* The transform creates each module's own counters when it builds the probe table, before the module is loaded, so branch arms counted by own counters include calls made while compiling; without the flag, `Cover.start/2` zeroes them. If the counters were created only by `Cover.start/2`, `__cover_hit__` would drop the hits made while compiling, and every arm of a macro's `if` would report 0 while its lines were covered.
* `mix cover` removes the build directories of the project's own apps on every run, so Mix compiles every file again. The parallel compiler makes a file wait until a module it needs at compile time is compiled and loaded, and the module it loads is the instrumented one, so a full compile counts the same calls each time. The flag is one of the build stamp's inputs, so a run without it after one with it compiles the apps again without probes in macros.

Checked with `test/fixtures/project` (Elixir 1.20.5, OTP 29.2): `Sample.UsesMacros` expands `Sample.Macros.double/1` twice and `Sample.LocalMacros.triple/1` once, so their body lines count 2 and 1. `Sample.LocalMacros.sixfold/1`, which expands `triple/1` in its own module, doesn't add to it. `Sample.Helper.double/1`, called to compute `Sample.Constants`'s module attribute, counts 1 (0 without the flag). Two runs with the flag give the same counts, and a run without it reports the macro lines as not executable.

## Branch coverage (M2): instrumentation and measurements

Built as design-m2.md sections 1 to 3 and 3.5 say, with the reports of section 4 merged from their own branch. Only control flow the user wrote is a branch point, recognised by columns (design-m2.md 1): a construct without `:column` came from `quote`, and a Kernel `if`/`unless`/`&&`/`||`/`and`/`or` is a point only when the expression it branches on (the condition, the left operand) has a column on itself or a node inside it, and its expanded `case` has no `generated: true`. So a `Logger` call, the functions `defprotocol` and `defimpl` generate, the `case`/`cond`/`with`/`receive`/`try`/`fn`/`def` a project's own macros generate (including `quote location: :keep`), and Kernel operators a macro's `quote` applies to its own code (`generated_call() or other_call()`, LiveView's change tracking) have no branch points; their lines keep their line probes. A Kernel operator from a macro whose condition the caller wrote (`if unquote(user_expr)`) is a point. In the expanded `case` subject, a comparison (`x > 0` as `:erlang.>/2`), a variable, a remote call, a pipe and a tuple of variables keep their columns on Elixir 1.17.3, 1.19.5 and 1.20.5, and a literal has none. Checked on Elixir 1.17.3, 1.19.5 and 1.20.5: every `case`, `cond`, `with`, `receive`, `try`, `fn` and `def` clause the compiler parses has a column, and none produced by `quote` has one. Branch probes are placed in `Cover.Instrument` after the line probes of the code around them, so line probes are unchanged: every `# cov:` annotation of the golden fixtures passes as before, and decimal's and hex_solver's (`--exclude property`) per-line counts in `cover/cover.etf` are identical to main's (`--seed 0`). ecto's differ on 45 lines between main and this branch, and on 232 lines between two runs of main.

Verification, all on Elixir 1.20.5 with OTP 29.2:

* Golden: `test/fixtures/golden/branches.ex` has a function per row of design-m2.md section 1 with `# br:` annotations. In every fixture Cover's points match the AST oracle's in construct, arm counts and arm lines (columns where Cover has one); the 3 remaining differences are branch points of multi-line `if`/`||` with 4 arms whose body is a literal, reported on the construct's line, listed in the `.known.exs` files.
* Generative: 8,300 programs (seed 1 × 300, seeds 2 to 9 × 1,000) with `cond`, `with` (bare-variable steps, `else`), `and`/`or`, multi-clause `fn`, `try`/`catch` and `receive ... after 0`, in three builds each: default, every branch probe forced own, and `counts: false`. No difference in values, line counts or arm counts (in `counts: false`, against the oracle's counts capped at 1).
* `test/counters_test.exs`: a one-line `if` and two `case` clauses on one line give separate arm counts with counters of the module's own.

Environment for the numbers below: the machine of "Wall times" (Apple M5 Max, 18 cores, 128 GB, Darwin 27.0.0), Elixir 1.20.5, stock OTP 29.2 unless stated, 2026-12-17 and 18. Other agents were running: the 1-minute load average was 12.3 to 66.1 during the runs, given per table. "Base" is Cover's main at 1aec369, whose `lib/` is this branch's base; each checkout has its own work directory prepared by its own `bench/setup.sh`.

Wall time, `bench/versions.sh`, 7 rounds, each running plain `mix test`, `mix cover` with main and `mix cover` with this branch once per project, `--seed 0`, full suites. Raw: `bench/results/m2_wall_times.tsv`, summary by `bench/summarize.exs`. Exit status 3 in `mix cover` runs is the coverage threshold; ecto's test failures are the `Ecto.RepoTest` race described above.

| project | plain | main `mix cover` | this branch `mix cover` | this branch / main, per round |
|---|---|---|---|---|
| decimal | 1.63 s | 1.99 s | 1.93 s | median 1.01, 0.90 to 2.42 |
| hex_solver | 2.43 s | 2.77 s | 3.14 s | median 1.12, 1.09 to 1.18 |
| ecto | 3.40 s | 4.14 s | 3.85 s | median 1.02, 0.68 to 1.25 |

Medians; load 12.3 to 24.1. hex_solver is slower in all 7 rounds. To separate own counters from branch probes in general, `bench/fixed_otp.sh` adds runs on the OTP build with the fix, where every branch probe is native (7 rounds, load 14.1 to 21.4, `bench/results/m2_fixed_otp.tsv`): plain 2.42 s, main 2.74 s, this branch 3.10 s on stock OTP, main 2.74 s and this branch 2.75 s on the fixed OTP. So hex_solver's extra time is the own counters' (3.2: a local call, a `persistent_term` lookup and a `counters:add/3` per evaluation).

Jason, `bench/jason.sh`: the workload of coverage-research's `bench/contention/jason_load.exs` (README 9.6 item 2) with Jason 1.4.5 as the project, so `mix cover` instruments it: 18 processes each decode and re-encode a 213 KB document 50 times at once, timed inside the test. 3 rounds of every mode, 3 measurements per run. Raw: `bench/results/m2_jason.csv`.

| mode | median | min | max | / plain | load |
|---|---|---|---|---|---|
| plain `mix test` | 249 ms | 221 ms | 273 ms | 1.00x | 28.5 to 63.8 |
| main `mix cover` | 2,340 ms | 2,250 ms | 2,402 ms | 9.41x | 28.5 to 59.6 |
| this branch `mix cover` | 4,299 ms | 4,179 ms | 4,475 ms | 17.29x | 28.5 to 57.1 |
| main, `counts: false` | 311 ms | 269 ms | 385 ms | 1.25x | 31.2 to 65.1 |
| this branch, `counts: false` | 1,335 ms | 1,177 ms | 1,485 ms | 5.37x | 38.8 to 66.1 |

`counts: false` exists for this workload (design 3.4), and every branch probe uses an own counter in it (design-m2.md 3.3); the 18 processes contend on those counters although they're created with `write_concurrency`, as README 9.6 item 2 found for `counters` (possibly 64-byte padding on 128-byte cache lines, not verified).

Beam size (`.beam` bytes of the project's ebin in `_build/test/cover`) and branch probes, from the probe tables of this branch's build:

| project | main | this branch | points | branch probes | own |
|---|---|---|---|---|---|
| decimal | 281,276 | 395,812 (+40.7%) | 324 | 1,125 | 909 (80.8%) |
| hex_solver | 487,004 | 594,624 (+22.1%) | 428 | 1,054 | 804 (76.3%) |
| ecto | 2,104,888 | 2,606,120 (+23.8%) | 1,562 | 4,204 | 2,280 (54.2%) |
| Jason | 444,568 | 852,912 (+91.9%) | 145 | 3,400 | 3,198 (94.1%) |

Most of the growth is the probe table: in decimal the `Attr` chunk goes from 13,284 to 111,051 bytes and `Code` from 51,424 to 66,890. Jason's decoder has functions of dozens of clauses that macros generate on one line, so 145 points have 3,400 arms, nearly all on lines with other probes. These measurements were taken before branch points were limited to control flow the user wrote, which leaves out macro-generated clauses like those.

## Erlang modules

Cover instruments an Erlang module after Mix compiled it, as OTP's `cover` does (`do_compile_beam1/4` to `do_compile_beam2/6`, `lib/tools/src/cover.erl:2114-2166` at OTP cca4e72). `Cover.Transform.erlang_beams/1` reads each beam in the compile path whose `compile_info` source is an `.erl` file, whose attributes have no probe table and whose debug info is `{debug_info_v1, erl_abstract_code, {Forms, Options}}`. `Forms` is the abstract code `save_abstract_code` stored after `transform_module` ran every parse transform and removed their `-compile` attributes (`compile.erl:1907` and `:2355`), so the forms are the ones `sys_coverage` instruments for the `line_coverage` option, and a module's own transforms (`ms_transform`, transforms built on `erl_syntax`) never see a probe. `Options` are the options `cleanup_compile_options/1` kept for compiling the forms again, without parse transforms and macros; `erl_abstract_code` compiles them the same way for `core_v1`. The module is instrumented when its first `-file` attribute is an `.erl` file that passes the root check, which leaves out forms a tool such as meck compiles from an Elixir module's debug info. The new beam comes from `compile:noenv_forms/2` with the saved options, which never include the report options, the `compile_info` source (which `compile:forms/2` would set to the current directory) and `{debug_info, {erl_abstract_code, {Forms, Options}}}`, so its debug info is the one the old beam had, without probes. It replaces the old file with the old file's modification time, and a loaded module is purged and loaded from it. The table, the native/own split and `'__cover_hit__'/1` are the ones Elixir modules get, so collection and the reports read both alike. A beam without abstract code (`erlc_options: [debug_info: false]`, `{debug_info_v1, erl_abstract_code, {none, Options}}`) is listed in the warning as compiled without debug info, and another Erlang module without a table as outside the instrumented directories. That includes a module from a deterministic build (`erlc_options: [:deterministic]`): it has no `compile_info` source, and its `-file` attribute names the source without its directory (`compile.erl:1989`), so its path can't be found.

`mix cover` runs `mix do cover.erlang + test --cover ...` in the child. `cover.erlang` registers `Mix.Task.Compiler.after_compiler(:erlang, ...)`, which Mix keeps on the current project (`Mix.ProjectStack.prepend_after_compiler/2`, `project_stack.ex:176`) and calls after `compile.erlang` (`task.compiler.ex:300`, Elixir 1.20.5), before `compile.elixir`, so Elixir code that calls the project's Erlang modules while it compiles runs them instrumented. `Cover.start/2` calls `erlang_beams/1` again and skips the beams that have a table. In an umbrella, Mix compiles each child inside `Mix.Project.in_project/4`, which pushes a project entry without the hook, so the children's Erlang modules are instrumented only by `Cover.start/2`: a fixture child whose Elixir module calls `alpha_erl:one/0` in a module attribute reported 0 for it under `--compile-time`, and 1 for the function its test called. A project `test` alias still runs, since `mix do` runs `test` through `Mix.Task.run/2`.

Mix decides what `compile.erlang` recompiles from the modification times of the `.erl` file and its includes against the beam's (`Mix.Utils.stale?/2` in `Mix.Compilers.Erlang.extract_entries/5` and `compile.erlang.ex:243`), and it sets the beam's to the time the compile started (`File.touch!(output, timestamp)`). Keeping that time on the rewritten beam leaves the decision unchanged. On the fixture project, `mix cover` twice recompiled nothing the second time; after editing `sample_erl.erl` it compiled 1 `.erl` and 1 `.ex` file (the module attribute that calls `sample_erl:one/0`) and reported the new code instrumented; after deleting `sample_ms.erl` Mix removed its beam and compiled 1 `.ex` file. `MIX_ENV=test mix compile` without Cover compiled the same files in the same three steps.

Line probes are a port of OTP's `sys_coverage` (`lib/compiler/src/sys_coverage.erl` at OTP cca4e72), which `cover` and the `line_coverage` option use: a probe before each body expression on a line no earlier probe on the path counted, clauses that start with the lines counted before their construct, `andalso`/`orelse` outside guards and guard-test filters expanded into a `case`, and the OTP-8188 fix that adds a probe of a line to the branches that didn't count it when the next expression is on that line. One detail mattered on real code: `sys_coverage` expands `andalso`/`orelse` before placing probes, so a body expression `(case ... end) orelse X` has the line of its left operand. Reading the line of the `orelse` operator instead moved one probe in mint's `mint_shims.erl` (line 217 to 220). `sys_coverage` only instruments the module's own file; Cover follows `-file` attributes and instruments a function when its file passes the root check, so functions in a project `.hrl` and leex/yecc actions are filed under those files. `test/erlang_test.exs` compiles one source twice, instrumented from its beam and with `line_coverage` (`compile:noenv_forms/2`), runs both and requires equal per-line counts, also for a module whose two-clause `ets:fun2ms/1` fun `ms_transform` turns into a match specification. A clause the compiler proves dead (a `try ... of` clause the called function can't return) keeps its probe in Cover's table and has no `executable_line` left in the `line_coverage` beam, so the corpus avoids dead code; `cover`, which Mix uses, lists such lines with 0 as Cover does.

Branch points follow design-m2 section 1 with Erlang's constructs, named after the syntax: `function` (each clause, labelled `(Args) when Guards`), `case`, `if` (each guard, and "no clause matched" derived from a reach probe before the `if` unless the last guard is `true`, as Elixir's `cond`), `receive` (each clause, `after`), `try` with `catch` clauses ("completed", an after-probe on the body's last expression, and each clause, labelled `Class:Reason[:Stack]`), `of` (`try ... of`, at its first clause, as Elixir's `try ... else`), `fun`, `?=` (a `maybe` step with a pattern: "matched" after it, "not matched" derived from a reach probe on the right side, as Elixir's `<-`), `maybe` (its `else` clauses, as Elixir's `with ... else`) and `andalso`/`orelse` (the clauses of the expanded `case`, labelled "right operand" and "short-circuit" as Elixir's `&&`/`||` are, in that order). A last `?=` step's value is the value of the `maybe`, so its pattern also binds a variable (`Pattern = V ?= Expr`) that is returned after the "matched" probe. Labels are `erl_pp` output on one line.

Erlang has no column-less `quote`, but the preprocessor gives a macro body's tokens locations inside the call (`?LOG_INFO(...)` expands to a `case` whose tokens all have the location of the macro's name, and a body token after an argument gets the argument's last location). So a construct is written, and a point, when its keyword (`case`, `if`, `receive`, `try`, `fun`, `maybe`, `?=`, `andalso`, `orelse`) is at its line and column in the source file, read once per module. A function's clauses are written when they have a column. Without columns nothing is a point, as for Elixir code parsed without columns. In a module with a `-file` attribute naming an `.xrl` or `.yrl` file, only code filed under that file (the actions) is a point, so the state functions leex and yecc generate (`yystate/7`, `yeccpars2_N`, `yeccgoto_*`), whose clauses have columns because Mix compiles the `.erl` from text, and the code from `leexinc.hrl` and `yeccpre.hrl` have none; their line probes are unchanged.

On real code (OTP 29.2, Elixir 1.20.5, the same seed for every run): plug at d3c95ac and mint at aee0420, each with Cover as a path dependency, run with plain `mix test`, with `mix test --cover` exporting Mix's `:cover` data, and with `mix cover`. Lines compared per line with `cover:analyse(Module, calls, line)` on the imported coverdata against `cover/cover.etf`:

| File | Executable lines (Mix, Cover) | Covered (Mix, Cover) | Lines whose count differs | Points, arms, arms taken |
|---|---|---|---|---|
| plug `src/plug_multipart.erl` | 137, 137 | 62, 62 | 0 | 42, 107, 46 |
| mint `src/mint_shims.erl` | 88, 88 | 77, 77 | 0 | 24, 68, 57 |

The same tests failed in each project's three runs except plug's 3 `Plug.SSLTest` tests, which fail only under `mix cover` because they hard-code `_build/test/lib/plug` (see below). mint's 7 failures in all three runs are integration tests against httpbin.org and protocol selection over the network.

## What doesn't work, or isn't done

* yecc writes each action into a function after `-file("x.yrl", L)` whose head is on line L+1, its stack match on L+2, the `[begin` on L+3 and the action on L+4, the rule's line. Following `-file` puts probes on L+2 and L+3, which hold other rules or declarations: in a grammar with rules on lines 4 to 7, parsing `[5]` counts line 4's rule 2 although it never reduced. leex writes its actions on the rule's line with only the head before it, so `.xrl` lines are right.
* Literal-only bodies of `if`/`unless`/`&&`/`||` and `def` (`else :default`, a literal `def` body after a multi-line guard) are counted on the line of their clause, as design 3.2 says. A `->` clause's literal body is counted on its own line, which Cover reads from the source file. The known-difference lists in `test/fixtures/golden/*.known.exs` pin these lines (`TODO` for design 7.3).
* Modules compiled without debug info aren't instrumented: Elixir passes `{debug_info, {elixir_erl, none}}` to the transform, so there are no definitions to read. (`mix test` compiles test files without debug info, which the tests had to turn back on for fixtures.) Such modules, Erlang modules compiled without debug info and modules from files the transform excluded (Erlang modules from outside the project among them) are missing from the report and the totals; when results are generated, Cover prints a warning listing every module in the compile path without a probe table and why, except modules whose source file is in a dependency (the mocks `Mox.defmock/2` defines). Collection looks only at beams in the compile path, taking a protocol's beam from the consolidation path when it was consolidated (as Mix does), so consolidated protocols from Elixir and deps aren't listed.
* Code a macro generates with the macro's own line (`quote bind_quoted:` assignments) is counted on the macro's line at runtime, for example `Decimal` line 244 with 15,333.
* `__struct__/0,1` aren't instrumented, so a `defstruct` line isn't executable (design 3.2).
* In a definition from a `location: :keep` macro, code the macro takes from the caller with `unquote` keeps the caller's line numbers but is filed under the macro's file, so its counts land on unrelated lines of the macro's file. Lines and points past the end of the macro's file are dropped from lcov, the summary and the HTML index. When Elixir rewrites the lines of a kept definition, it drops the per-node file (`elixir_quote:linify/3` with `keep`, `lib/elixir/src/elixir_quote.erl:81` in Elixir 1.20.5), so the transform can't tell the two apart. Fixing it needs Elixir to keep the file per node.
* `mix cover` needs `test_coverage: [tool: Cover]` and `preferred_envs: [cover: :test]` (and `"cover.report": :test` for `mix cover.report`, because Cover is a test-only dependency). `mix test --cover` with `tool: Cover` stops with a message pointing to `mix cover`, because the VM isn't in `line_counters` or `line` mode.
* The child inherits `MIX_BUILD_PATH`, `ERL_COMPILER_OPTIONS`, `ELIXIR_ERL_OPTIONS` (on Windows, `ERL_AFLAGS` with the user's `ELIXIR_ERL_OPTIONS` and without Cover's flags) and `COVER_*`, so a test that starts `mix` or `elixir` in a subprocess gets them too. `MIX_BUILD_PATH` also reaches Mix in the test VM: elixir_make 0.10.1's tests run a fixture project with `Mix.Project.in_project`, which builds into the parent's `_build/test/cover`, and 3 of its 21 tests fail. phoenix 1.8.19's `phx.digest` test calls `Mix.Project.build_structure()` from a temporary project with its own `priv`, which repoints the parent's `_build/test/cover/lib/phoenix/priv` link at that directory; the test then deletes it, and 74 later tests that read templates fail in that run (with a relative build path, as under plain `mix test`, the link goes into the temporary project). decimal, hex_solver and ecto do neither. Removing the separate build path needs Mix support (design 7.2).
* On Windows, `mix cover` passes the user's `ELIXIR_ERL_OPTIONS` to the child in `ERL_AFLAGS`, which erl splits with its own rules (`build_args_from_string` in `erts/etc/common/erlexec.c`): an unquoted `\` escapes the next character and `'` starts a quoted string. `-pa C:\tools\ebin` reaches the child as `C:toolsebin`; paths written with `/` or in double quotes reach it unchanged. Keeping cmd.exe's rules would need Cover to split the variable itself.
* Tests that hard-code `_build/test` paths fail, because the child's build is `_build/test/cover`. plug 1.20.6's `test/plug/ssl_test.exs` writes `_build/test/lib/plug/abcdef` and expects `Plug.SSL.configure(..., otp_app: :plug)` to find it under `Application.app_dir(:plug)`; 3 tests fail.
* A module that a mocking library unloads loses the counts recorded before it was unloaded. meck purges the mock when it's unloaded (`meck_proc:restore_original/4`), and the next call loads the module again from the code path with new counters. For `:cover`, meck exports the cover data before mocking and imports it afterwards, so Mix's tool keeps them. excoveralls 0.18.5 (`mock` 0.3.8): Cover 51.79% against Mix 83.79%, with 185 lines where `:cover` has a count above 0 and Cover 0. Reproduction: call a function, then `:meck.new(Mod, [:passthrough])` and `:meck.unload(Mod)`; Cover reports the function 0. A test that purges and reloads a module (`:code.purge/1`, `:code.delete/1`, then a call) has the same effect. When the module is loaded again without its probe table (a test recompiling it, as mime's tests do with `Code.compile_file/1`, or reloading it after putting the plain build ahead on the code path), the report has the lines of its beam in the compile path, each with count 0. In the third dogfood run (94 projects, Cover d982288), 3 projects use meck, Mock or Mimic, and only excoveralls mocks its own modules; httpoison and finch copy dependencies with Mimic, and hexpm uses Mox. Design goal 7 is dropped (design.md section 1).
* A project that sets `applications:` in `def application` (bunt 1.0.0) fails to compile under `mix cover`. Mix removes the code paths of the apps not listed there before compiling, Cover's among them, so the transform can't call `Cover.Transform`:

  ```
  ** (CompileError) .: error in parse transform 'cover_transform':
  exception error: undefined function 'Elixir.Cover.Transform':transform/3
  ```

  `mix test` also calls the `test_coverage` tool after that, so any tool from a dependency (ExCoveralls too) is undefined then. Use `extra_applications:`, which Elixir recommends, instead.
* HEEx tag lines are counted once per dynamic attribute: LiveView's engine generates a `changed_assign?` branch for each dynamic attribute with the tag's line, and each branch has a probe on it. In hexpm, `diff_live.html.heex` line 57 (an `<option :for={...}>` tag) has three such probes and counts 1116, while its attribute and content lines count 372. Whether a line is covered isn't affected.
* Elixir 1.20.5's `mix test` has no `--coverage-format`; `test_coverage: [format: ...]` selects the reports (see "Report formats").
* Before Elixir 1.20, `if`, `unless`, `and`, `or`, `!` and `!!` whose condition returns a boolean (a comparison, a type check such as `is_nil/1`, `not`) arrive as `case cond do false -> ...; true -> ... end` without the `type_check: {:case, op}` marker 1.20 adds: `elixir_expand:expand_case/5` rewrites their clauses (`lib/elixir/src/elixir_expand.erl:775` at v1.19.5), and a written `case` has the same shape. Cover reports them as `:case` points with a `false` and a `true` arm, in that order. The counts are correct; the construct and labels differ from 1.20, an `if` lists its false arm first, and `!` on a boolean is a point. With other conditions the shape names the operator, as design-m2.md 1 says, except that `if c, do: true, else: false`, `if c, do: false, else: true` and the same `unless` forms have the shape of `!!c` and `!c` and get no point (`test/fixtures/golden/branches.ex` pins an `if` and an `unless` form).
* A Kernel `if`, `unless`, `&&`, `||`, `and` or `or` the user wrote is no branch point when what it branches on has no column after expansion: a literal (`if true`), a module attribute (`if @flag` expands to its value), an alias, a macro call without caller-written arguments (`if debug?()` or `if M.enabled?(:k)` where these are macros returning quoted code), and conditions in templates. phoenix_live_view parses HEEx `{...}` expressions and attribute values without columns, and Phoenix's EEx and HEEx engines rewrite `@assign` into code without one, so `{if @open, do: ...}`, `:if={@a && @b}` and `<%= if @username do %>` have no point. hexpm (`mix cover --seed 0`, Elixir 1.20.5, OTP 29.2, 2026-12-18) has 6,077 points with 80.13% of 14,618 arms covered, against 8,309 points and 72.10% of 19,082 arms before this rule. Of the 2,232 points removed, 365 are on a line holding their operator, nearly all in `~H`, `.heex` and `.eex` templates; the other 1,867 are on lines without it (macro output such as LiveView's change tracking). A Kernel operator a macro generates whose condition the caller passed in (`if unquote(expr)`) is a point on the macro call's line, and so is one a macro builds by parsing source with `Code.string_to_quoted!(..., columns: true)`. Recording the macro call's position (design 7.7) fixes the written conditions without a column outside templates and `<%= if ... %>` in EEx; HEEx `{...}` expressions and `:if={...}` would also need Elixir to mark the code macros generate, which design 7.6 drops.
* A template that `EEx.function_from_string/5` compiles from a string defined elsewhere (a module attribute) is numbered from the call's line by default (unless the caller passes `line:`), so its lines and branch points land on unrelated lines of the file, or past its end. OTP's `:cover` shows the same offset.
* Code that is parsed without columns has no branch points for its `case`, `cond`, `with`, `receive`, `try` and multi-clause `fn`, because without a column it can't be told apart from `quote` output. phoenix_live_view parses HEEx `{...}` expressions and attribute values that way (`Code.string_to_quoted!` without `columns: true`; block expressions like `<%= case x do %>` do get columns), so `class={case @status do ... end}` has no point, and neither has an `if` there. A project whose `elixirc_options: [parser_options: ...]` leaves out `columns: true` has no such points anywhere. hexpm has four such HEEx `case` expressions (`sso/authorize.html.heex:27`, `members_tab.ex:207`, `versions.html.heex:23`, `user/show.html.heex:31`). Elixir marking the code macros generate would fix it, and design 7.6 drops that change.
* Before Elixir 1.20, Kernel's `if`, `unless`, `&&`, `||`, `and` and `or` cases carry no `generated: true` even when a macro generated them with `quote generated: true`, so those whose condition the caller passed in are still branch points there. From 1.20 on Elixir marks them and they aren't points.

* A macro expanded in the module that defines it isn't counted, with `--compile-time` too: Elixir expands it, and runs the local functions it calls, from the module's in-memory definitions (`elixir_dispatch.erl:78` and `:183`, `elixir_def:local_for`), never the instrumented beam. A public macro used in its own module and in others counts only the expansions in other modules; its lines show 0 when only its own module uses it. `defmacrop` gets no probes for that reason (design 7.4). The common case is `Record.defrecord/2`, whose record macros are public and on the call's line: dns_cluster 0.3.1's `Record.defrecord(:hostent, ...)` (`lib/dns_cluster/resolver.ex:5`) is used only in its own module, so with `--compile-time` that line is executable at 0 and the total drops from 73.75% to 72.84%.
* With `--compile-time`, every run compiles every file of the project's own apps again. Compiling only changed files would need the counts of each compiled file kept apart, and a function that runs at compile time (a helper a macro calls, a function a module body calls) counts with the VM's counters, which are global per module, while the parallel compiler compiles files concurrently, so its counts can't be split by file.
* With `--compile-time`, only compiles in the child VM count. protobuf 0.17.1's `test` alias runs `mix escript.build` through `Mix.shell().cmd/2` before the tests. That OS process compiles `lib/` into the coverage build with the transform, counts the macro expansions in its own VM and exits, and the child VM has nothing stale to compile, so `lib/protobuf/wire/types.ex`'s macros count only their expansions in `test/` (`wire_varint` 5, its uses in `test/`, against 23 expansions in `lib/`). Counting them would need collecting the counts of other OS processes.
* With `--compile-time` before Elixir 1.20, a macro whose body is only a `quote` is counted on its `defmacro` line: `quote` expands to a tuple without a line, and a statement without a line is counted on its clause's line. On 1.17 the `quote` line isn't executable; on 1.18 and 1.19 the call to `:elixir_quote.shallow_validate_ast/1` inside the tuple has the `quote`'s line, so both lines count. From 1.20 the expansion is a call to `:elixir_quote.validate_quote/1` with the `quote`'s line, and only that line counts.

## Workarounds and the Elixir changes they wait for

Each is marked in the code with a `TODO` naming the design section 7 item:

* 7.1 (supported instrumentation hook): the parse transform (`priv/cover_transform.erl`), the second-call check, re-translation through `debug_info(erlang_v1, ...)` (`lib/cover/transform.ex`), the build preparation for `ERL_LIBS` and rebar3 (`lib/mix/tasks/cover.ex`), and the tests overriding Elixir's cached `ERL_COMPILER_OPTIONS` (`test/support/helpers.ex`).
* 7.2 (Mix support for instrumenting test tools): the child VM, the separate build path and passing `+JPcover line_counters` to the child's VM (`lib/mix/tasks/cover.ex`).
* 7.3 (positions for keywords and operands): literal bodies of `if`/`unless`/`&&`/`||` and `def` counted on their clause's line (`lib/cover/instrument.ex`).
* 7.4 (instrumenting definitions before local evaluation): `defmacrop` without probes (`lib/cover/instrument.ex`).
* 7.7 (columns from the macro call): the column check on what a Kernel `if`/`unless`/`&&`/`||`/`and`/`or` branches on (`lib/cover/instrument.ex`).

## Supported versions

Cover needs Elixir 1.17 or later on Erlang/OTP 27 or later (`elixir: "~> 1.17"` in mix.exs). `.github/workflows/ci.yml` runs `mix compile --warnings-as-errors` and `mix test` (golden, generative and `mix cover` end to end) on every pair below, on ubuntu-24.04 with `erlef/setup-beam`, and `mix format --check-formatted` on Elixir 1.20 with OTP 29 only, because the formatter's output differs between Elixir versions. The matrix is every released Elixir minor that supports OTP 27 or later, with each OTP version from 27 up that the minor supports (`lib/elixir/pages/references/compatibility-and-deprecations.md` in Elixir), and Elixir main. setup-beam resolves each entry to the latest patch release; the versions in the first green run (https://github.com/ericmj/cover/actions/runs/50129235935, 2026-12-17) are in parentheses.

| Elixir | OTP |
|---|---|
| 1.17 (1.17.3) | 27 (27.3.4.21) |
| 1.18 (1.18.6) | 27 |
| 1.19 (1.19.7) | 27, 28 (28.5.0.10) |
| 1.20 (1.20.5) | 27, 28, 29 (29.2) |
| main (1.22.0-dev f44e5f7) | 29 |

Why these minimums:

* OTP 27: `code:coverage_support/0`, `code:set_coverage_mode/1`, the `line_counters` mode and `code:get_coverage(cover_id_line, Mod)` first appear in OTP 27.0. There's no fallback for older OTP (design decision 9), so Elixir 1.17 and 1.18 on OTP 25 and 26, and Elixir 1.19 on OTP 26, aren't supported.
* Elixir 1.17: the oldest minor that runs on OTP 27. Elixir 1.16 and older support OTP 26 at most, so they're excluded by the OTP requirement, not by the definitions map.

The `elixir_v1` definitions map has the shape the transform needs on every version from 1.17 to main. The differences found, and what was changed for them:

* Elixir 1.17 doesn't put `default: true` in the metadata of the `super` call a default-argument clause makes (1.18.2 and later do). `Cover.Instrument` now recognizes those clauses by the `super` call having more arguments than the clause, which holds on every version: a `super` the user writes must have the clause's arity (`elixir_expand:resolve_super/3`). `Golden.Overridden` in `test/fixtures/golden/constructs.ex` checks that a user's `super` keeps its probe.
* Elixir 1.17 reads `ERL_COMPILER_OPTIONS` on every compile instead of caching it in the `elixir_erl_compiler` persistent term. `mix cover` sets the variable for the whole child VM, so it works unchanged; the test helper now sets the variable as well as the cache.
* Mix before 1.19 loads every `*_test.exs` under `test/` and has no `test_load_filters`, so the fixture projects' test files end in `_tests.exs` (`test/fixtures/project/test/sample_tests.exs`, and `alpha_tests.exs` and `beta_tests.exs` in the umbrella fixture) and each fixture project sets `test_pattern` and `test_load_filters` for them.
* ExUnit's summary line differs in 1.19 and 1.20, so `test/mix_cover_test.exs` no longer matches it.

Not in the matrix: Elixir 1.21, which has only a release candidate (v1.21.0-rc.0, 2026-11-30). Add it with OTP 27, 28 and 29 when 1.21.0 is released.

## Rerunning

```console
mix test                                        # fixtures, generative (300 programs), mix cover end to end
GEN_PROGRAMS=1000 GEN_SEED=2 mix test test/generative_test.exs
WORK_DIR=/some/dir bench/setup.sh               # clones and compiles decimal, hex_solver, ecto
WORK_DIR=/some/dir ROUNDS=7 bench/bench.sh > wall_times.tsv && elixir bench/summarize.exs wall_times.tsv
WORK_DIR=/some/dir ROUNDS=7 bench/child_only.sh > child_only.tsv && elixir bench/summarize.exs child_only.tsv
(cd /some/main/checkout && WORK_DIR=/base/dir bench/setup.sh)
BASE_WORK_DIR=/base/dir WORK_DIR=/some/dir ROUNDS=7 bench/versions.sh > m2_wall_times.tsv
BASE_COVER_PATH=/some/main/checkout BASE_WORK_DIR=/base/dir WORK_DIR=/some/dir bench/jason.sh > m2_jason.csv

cd /some/dir/decimal
MIX_ENV=test mix test --cover --export-coverage a --seed 0
MIX_ENV=test mix test --cover --export-coverage b --seed 0
COVER_TOOL=cover MIX_ENV=test mix cover --seed 0
elixir COVER/bench/compare.exs cover/a.coverdata cover/b.coverdata > compare.tsv
elixir COVER/bench/classify.exs compare.tsv _build/test/lib/decimal/ebin
```

For hex_solver add `--exclude property` to the three test commands.
