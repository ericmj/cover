# Runtime and infrastructure issues with `cover` under `mix test --cover`

Scope: what goes wrong at the runtime/infrastructure level when Mix uses OTP's `cover`. Per-construct line attribution is covered elsewhere, and so are the issues already in README sections 1 and 2 (2.1 to 2.9); where a finding here extends one of those it says so.

## Environment and method

- Elixir 1.21.0-dev built from 6f635d4 (`/Users/ericmj/code/elixir/bin/elixir`), Erlang/OTP 29.2 with the JIT (`code:coverage_support()` returns `true`), macOS on an Apple M5 Max with 18 schedulers.
- OTP sources cited as `cover.erl`, `sys_coverage.erl`, `epp.erl` are the installed 29.2 copies (`/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl` and so on). ERTS sources (not installed with 29.2) are cited from the OTP checkout at `/Users/ericmj/code/otp`, which is `OTP-29.1.1-1044-gcca4e72`; behaviour attributed to them was confirmed by experiment on 29.2.
- Experiment projects, all under `/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/scratchpad/runtime/`:
  - `rt/`: single-app project with one module per scenario (`lib/rt/*.ex`) and one test file per scenario (`test/*_test.exs`), run one file at a time, for example `MIX_ENV=test mix test test/reload_test.exs --cover`. Depends on `meck 1.2.1` (test only). `c_src/rt_nif.c` is built to `priv/rt_nif.so`.
  - `umb/`: umbrella with apps `a` and `b` (`b` depends on `a`).
  - `dump.exs`: run as `MIX_ENV=test mix run --no-start ../dump.exs cover/X.coverdata Mod1,Mod2`. Cover-compiles the project the way Mix does, imports a `.coverdata` file, prints per-module covered/not covered (line 0 dropped, Mix's definition), line-0 bumps by function, bumps beyond the source file's last line, and per-line counts for the named modules. Note: cover-compiling in the dump VM runs `@on_load` again, which adds 1 to on_load lines (finding R5).
  - `rawdump.exs`: prints every `{bump, ...}` term in a `.coverdata` file, used to diff two exports.
  - `htmlcmp.exs`: counts `hit`/`miss` rows in each generated HTML file and compares with Mix's printed summary.
  - `cover_counters/cover.beam`: OTP 29.2 `cover.erl` with `has_native_coverage()` changed to return `false`, loaded with `ELIXIR_ERL_OPTIONS='-eval code:load_abs("<abs path>/cover_counters/cover")'`. Used to compare native mode with counters mode on the same build (see R10 for why `+JPcover` can't do this).
- "Verified" means reproduced with the commands described; "from source" means read in code and not reproduced.

## R1. Umbrella `mix test --cover` breaks earlier apps' running processes (bug)

Setup: `umb/`. App `a` starts an Agent whose state holds `fn x -> x + 1 end` created in `A.Holder.initial/0`. `a`'s test calls `A.Holder.call/1` (runs that fun inside the Agent). `b`'s test calls the same function. `MIX_ENV=test mix test --cover` from the umbrella root.

Observation: `a` passes. In `b`'s run the Agent crashes with `(BadFunctionError) function #Function<1.37574411/1 in A.Holder> is invalid, likely because it points to an old version of the code`, `b`'s test fails, and the log shows `Application a exited: shutdown`. Without `--cover` both apps pass.

Cause: Mix runs each umbrella child's `test` task in the same VM. For `b`, `Mix.Tasks.Test.Coverage.cover_compile/1` calls `:cover.stop()` first ([test.coverage.ex:218](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:218)). `cover`'s stop handler calls `reload_originals/1` ([cover.erl:1343](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl:1343)), which for every module of `a` loads the original beam and then purges the cover-compiled version (`do_reload_original/1`, cover.erl:1588). `a`'s application is still running from `a`'s test run, and any fun it created while cover-compiled now points at purged code. Any process executing a local loop in the purged code would be killed by `code:purge/1` the same way.

Status: verified.

## R2. Native coverage counters serialize concurrent code

Setup: `rt/test/bench_test.exs` runs `Rt.Hot.work/1` (an `Enum.reduce` over a range calling a private `step/2` with an `if`) once with 30,000,000 iterations in one process, then 18 tasks of 3,000,000 iterations each in parallel. Three configurations, three runs each, same build, wall time from `:timer.tc`: no cover, `--cover` (native mode, the default on JIT builds), `--cover` with the patched counters-mode `cover`.

Observation (ms, runs 1/2/3):

| mode | sequential, 30M iterations | 18 parallel tasks, 3M iterations each |
|---|---|---|
| no cover | 77 / 84 / 74 | 15 / 15 / 14 |
| native (default) | 92 / 112 / 92 | 788 / 736 / 1198 |
| counters (patched) | 1269 / 1279 / 1350 | 222 / 272 / 313 |

Native mode costs about 1.2x for sequential code and 50x to 80x when the same lines run on 18 schedulers at once. Counters mode costs about 17x sequentially and 15x to 20x in parallel, so on this workload it's faster than native mode under concurrency. An earlier run with 3M sequential iterations showed the same pattern (native parallel 767 to 814 ms against 12 to 16 ms without cover).

Cause (from source, consistent with the numbers): with native coverage the JIT emits one atomic add per `executable_line` into a single per-module counter array, `ldaddal` on ARM64 and `lock inc` on x86-64 ([arm/instr_common.cpp:3201](/Users/ericmj/code/otp/erts/emulator/beam/jit/arm/instr_common.cpp:3201), [x86/instr_common.cpp:3349](/Users/ericmj/code/otp/erts/emulator/beam/jit/x86/instr_common.cpp:3349)). Every scheduler running the same line writes the same cache line. Counters mode uses `counters:new(Size, [write_concurrency])` ([cover.erl:2246](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl:2246)), which keeps per-scheduler slots. Async ExUnit tests and any code using `Task.async_stream`, pools or many processes hit this. The counts themselves are exact in both modes (R20).

Status: verified (timings); cause inferred from JIT source.

## R3. Reloaded modules: three different results from one run (extends README 2.9)

Setup: `rt/test/reload_test.exs` calls `Rt.Reload.a/1`, redefines the module with `Code.compile_string(File.read!("lib/rt/reload.ex"), ...)`, then calls `Rt.Reload.b/1`.

Observation:
- `mix test --cover`, native mode: logs `Module Rt.Reload: Failed to collect coverage information. Has it been reloaded or unloaded?`; `Rt.Reload` is missing from the summary table, from the total, and has no HTML file (an HTML file from an earlier run stays, see R16).
- `mix test --cover`, counters mode: `Rt.Reload` is missing from the summary, total and HTML, with no warning at all.
- `mix test --cover --export-coverage X`: the module is exported. Native mode exports `a/1 line 3 count=0, b/1 line 7 count=0`; counters mode exports `a/1 line 3 count=1, b/1 line 7 count=0`. After `mix test.coverage` the module shows 0% or 50% depending on the mode.

Cause: Mix computes the summary from `:cover.analyse(:coverage, :line)` but keeps only modules returned by `:cover.modules()` ([test.coverage.ex:273](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:273)). `modules` drops and clears every module whose `code:which/1` is no longer `cover_compiled` (`get_compiled_still_loaded/2`, [cover.erl:2010](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl:2010), called from cover.erl:1289), so the module's lines leave both the numerator and denominator. Export uses `State#main_state.compiled`, which still lists the module, and collects through `move_counters/1`. In native mode `native_move/1` calls `code:get_coverage(cover_id_line, Mod)` on the new, uninstrumented code, gets `badarg`, logs the warning and records 0 for every line (cover.erl:2374 to 2400). In counters mode the counter array lives in ETS and survives the reload, so the pre-reload counts are exported.

Status: verified.

## R4. Code running in processes started before cover-compile isn't counted

Setup: `MIX_ENV=test mix do run -e "Rt.Loop.start()" + test test/pre_test.exs --cover --export-coverage pre`. `mix run` starts the application (an Agent holding a fun from `Rt.Holder`, and `Rt.Worker`) and spawns `Rt.Loop`, a process in a `receive` loop that recurses through a private function. This is the shape of a project alias such as `test: ["run priv/seed.exs", "test"]`, or anything else that starts project code in the VM before `mix test` cover-compiles.

Observation: the test sends two messages to the loop process and calls the Agent's fun; both work. The report shows `Rt.Loop.loop/1` lines 9, 11 and 12 as 0 (they ran twice each), and `Rt.Holder` line 16 (the fun body) as 0. `Rt.Worker.handle_call/3`, reached through a remote call from `gen_server`, is counted.

Cause: cover-compiling loads a new version of each module. Processes already executing the old version keep running it until they make a fully qualified call, and funs created before keep pointing at it. Only remote calls reach instrumented code. Mix starts cover after `compile` and before `app.start` ([test.ex:633](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.ex:633)), so this only happens when something earlier in the same VM ran project code; nothing detects or reports it.

Status: verified.

## R5. Cover-compiling reloads every module: `@on_load` runs again, NIF modules can disappear, `:code.which/1` changes

Setup: `rt/lib/rt/onload.ex` (an `@on_load` that increments a counter in `:persistent_term`), `rt/lib/rt/nif.ex` (`@on_load` calling `:erlang.load_nif/2` on a NIF with no `upgrade` callback), `rt/lib/rt/where.ex` (`__MODULE__ |> :code.which() |> Path.dirname()`), `rt/lib/rt/clauses.ex` plus `rt/test/blame_test.exs` (a `FunctionClauseError` in a project module). To get the modules loaded before cover starts, a temporary module evaluated `Rt.OnLoad.times_loaded()` and `Rt.Nif.wrapped(1, 2)` in module attributes at compile time.

Observation:
- When a module was already loaded before cover-compile, its `@on_load` runs twice (`Rt.OnLoad times loaded = 2`). When it wasn't, the on_load runs once, inside the cover-compiled code, and its lines show as covered by the load itself (`Rt.Nif` 50%, `Rt.OnLoad` 75% with no test calling them).
- `Rt.Nif` loaded before cover-compile: `:cover.compile_beam/1` returns `{:error, path}`, the original module stays loaded, and `Rt.Nif` is missing from the summary with no message. The NIF itself keeps working.
- In a cover-compiled module, `:code.which(Rt.Where)` returns `:cover_compiled`; `Path.dirname/1` raises `FunctionClauseError`. Code that finds its priv directory or beam file this way breaks only under `--cover`.
- The same `FunctionClauseError` failure printed without `--cover` lists "Attempted function clauses (showing 2 out of 2)" with the non-matching patterns highlighted; with `--cover` that section is missing.
- `Rt.Nif.add/2`, the `:erlang.nif_error(:not_loaded)` stub replaced by the NIF, is always reported as an uncovered line.

Cause: `do_compile_beam2/6` loads the instrumented binary with `code:load_binary/3` ([cover.erl:2168](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl:2168)), which runs `@on_load`. A NIF library without an `upgrade` callback refuses to load into a second module instance, so the on_load returns an error and the load fails; `do_compile_beam2` returns `error`, and Mix only checks for a top-level `{:error, _}` (README 2.7, [test.coverage.ex:223](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:223)). `code:which/1` returns the tag `cover_compiled` for modules loaded by cover. `Exception.blame_mfa/4` reads debug info from `[_ | _] = path <- :code.which(module)` ([exception.ex:258](/Users/ericmj/code/elixir/lib/elixir/lib/exception.ex:258)) and gives up on the atom. The NIF stub's body never runs once the NIF is loaded.

Status: verified.

## R6. `mix test.coverage` merges exports with no check that they match the current build

Setup A: `rt/`, `MIX_TEST_PARTITION=1` and `2` with `--partitions 2 --cover`, then three comment lines inserted at the top of `lib/rt/hot.ex`, then `mix test.coverage`.

Observation A: `Rt.Hot` reports 57.14% (4 of 7). The HTML marks a comment line (L3), an `end` (L7) and a blank line (L8) as hit, and the three real lines at their new positions (L6, L11, L13) as missed. The correct value is 100% of 4 lines. No warning.

Setup B: export from the unmodified `rt/`, then replace `lib/rt/hot.ex` with a three-line module, then `mix test.coverage`.

Observation B: the summary says `Rt.Hot` 80% (4 of 5); the HTML has one hit row and one miss row (50%). The other three counted lines are past the end of the new file.

Setup C: export `basic` tests as `cover/3.coverdata` and the loop test as `cover/1.coverdata` (simulating a leftover file from an earlier `--partitions 3` run), then `mix test.coverage`.

Observation C: both are imported ("Importing cover results: cover/1.coverdata", "cover/3.coverdata") and summed.

Cause: export writes `{bump, Module, Function, Arity, Clause, Line}` keys and counts with no beam checksum ([cover.erl:2939](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl:2939)). Import adds each count to whatever key matches in the collection table (`insert_in_collection_table/2`, cover.erl:1843), and keys that don't exist in the current build are kept. Mix's summary sums every line except 0; the HTML writer only prints lines up to the source file's end (`print_lines/6`, cover.erl:2796). `mix test.coverage` imports every `*.coverdata` in the output directory ([test.coverage.ex:154](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:154)). Partitions built from different commits, different compile-time config, or an incremental CI cache produce the same mix.

Status: verified.

## R7. EEx templates and `@file` functions are not measured at all

Setup: `rt/lib/rt/tmpl.ex` uses `EEx.function_from_file(:def, :page, "templates/page.eex", [:assigns])` (same mechanism as Phoenix `embed_templates`); `rt/lib/rt/file_attr.ex` has `@file "lib/rt/other_source.txt"` before `from_other/1`; `rt/lib/rt/gen.ex` has a `quote location: :keep` macro used by a module in the same file. `test/basic_test.exs` calls all of them.

Observation: `Rt.Tmpl.page/1` has no bumps (the module reports only `other/1`, never called, so 0%). `Rt.FileAttr.from_other/1` has no bumps; `before/1` and `after_other/1` do. The same-file `location: :keep` function (`keep_fun/1`, line 17) is instrumented and counted.

Cause: Elixir emits a `-file` attribute before each definition whose meta has a `file` entry and moves those definitions to the end of the module ([elixir_erl.erl:247](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl.erl:247)). `sys_coverage` turns instrumentation off after a `-file` attribute naming any file other than the module's main file ([sys_coverage.erl:256](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/compiler-10.0.9/src/sys_coverage.erl:256)). README 2.3 notes this for `location: :keep` macros from other files; it equally removes template code and `@file` functions from the report, so they count neither as covered nor uncovered.

Status: verified.

## R8. Code run on other nodes

Setup: `rt/test/peer_test.exs` starts a `:peer` node with the same code path and calls `Rt.Mocked.real/1` on it via `:erpc`. Variants: default config; `test_coverage: [local_only: false]` plus `:cover.start([node])` in the test, peer stopped without flushing; same plus `:cover.flush([node])` before `:peer.stop/1`.

Observation:
- Default (`local_only: true`): on the peer `:code.which(Rt.Mocked)` is the `.beam` path; the call isn't counted (0%), no warning.
- `local_only: false` with `:cover.start([node])`: the peer runs `cover_compiled` code, but stopping the peer before any analysis loses its counts (0%), no warning.
- With `:cover.flush([node])` before stopping: counted (33.33%).

Cause: Mix calls `:cover.local_only()` by default ([test.coverage.ex:198](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:198)); in that mode `start/1` for nodes returns `{error, local_only}` (cover.erl:1244 to 1253). With `local_only: false` Mix still never calls `:cover.start/1` for nodes or `:cover.flush/1`. Remote counts are only pulled on analyse, flush or stop; a node that goes down is moved to `lost_nodes` (cover.erl:1437) and its unflushed counts are gone. The `mix test` docs for `:local_only` say only to set it to false "if you plan to run coverage across nodes".

Status: verified.

## R9. Partial runs: thresholds on subsets, and no report at all

Setup: `rt/` with `summary: [threshold: 50]`.

Observation:
- A full run with one failing test, then `PASS=1 mix test --failed --cover`: 2 tests pass, coverage 30.51%, "Coverage test failed, threshold not met", exit status 3.
- `mix test --stale --cover` after changing `Rt.Hot`: reruns `basic_test.exs` only and prints a report over all modules (61.02%) as if it were the whole suite.
- `mix test --stale --cover` with nothing stale: "No stale tests", no report, exit 0, and the previous HTML stays in `cover/`.

Cause: Mix cover-compiles every module of the project regardless of which tests run, applies the threshold to whatever ran ([test.coverage.ex:328](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:328)), and only calls the cover callback when tests ran ([test.ex:734](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.ex:734)). Running a single file with `--cover` behaves the same.

Status: verified.

## R10. Native mode and counters mode give different results; `+JPcover` doesn't select the mode

Setup: `rt/` tests `basic`, `loop`, `one_line` with `--seed 0 --max-cases 1 --cover --export-coverage`, once in native mode and once with the patched counters-mode `cover`; `rawdump.exs` on both files and `diff`.

Observation: 323 bumps in each, identical keys. Every difference is a line-0 bump: native mode reports 0 for `Rt.Derived.__struct__/1`, `Rt.Derived.__info__/1` clause 4, `Rt.Size.impl_for/1` clause 2, `Rt.Size.struct_impl_for/1` and others; counters mode reports 1 to 6 for the same keys. R3 lists the other mode difference (reloaded modules in exports). Separately, `erl +JPcover false` still returns `code:coverage_support() = true` and `code:get_coverage_mode() = none`, and cover-compiled code still uses native counters.

Cause: in native mode a counter is reported through the line table; `get_cover_id_line` skips entries whose location is `LINE_INVALID_LOCATION` ([erl_bif_coverage.c:391](/Users/ericmj/code/otp/erts/emulator/beam/erl_bif_coverage.c:391)), and a location is `(File << 24) | Line`, so the main file's line 0 is the invalid location 0 ([beam_code.h:31](/Users/ericmj/code/otp/erts/emulator/beam/beam_code.h:31)). Counters mode replaces each bump with `counters:add/3` and has no line table involved (cover.erl:2253). `cover` chooses the mode with `has_native_coverage() -> code:coverage_support()` (cover.erl:3118), true on every JIT build, and compiles with `force_line_counters`, which loads the module in `line_counters` mode "regardless of the current coverage mode" (compile.erl docs, `force_line_counters`). Comparing the two modes needs a `cover` patched as above or a non-JIT emulator; this OTP install only ships the JIT flavor (`erl -emu_flavor emu` fails). Mix drops line 0, so Mix's own numbers are the same in both modes outside R3; `:cover.analyse/2` at `:clause`, `:function` or `:module` level is not.

Status: verified.

## R11. Line-0 bumps: what produces them, and who sees them

Setup: `dump.exs` over `rt/`; `rt/lib/rt/one_line.ex` with `defmodule Rt.OneLine, do: (def f(x), ...; def g(x), ...)` and `defmodule Rt.TwoLine do def h(x), ...` followed by `def i(x)` on the next line.

Observation: every module has 9 line-0 bumps for `__info__/1`. Structs add `__struct__/0` and `__struct__/1`; protocols add `__protocol__/1`, some `impl_for/1` clauses and `struct_impl_for/1`; implementations add `__impl__/1`. A function clause written on the `defmodule` line gets a line-0 clause annotation, but its body keeps the real line, so `Rt.OneLine` line 1 is still counted (and covered when only `f/1` ran). `:cover.analyse(Rt.OneLine, :coverage, :module)` returns `{1, 10}`: `f/1` is the one covered clause, and the 9 `__info__/1` clauses plus `g/1` are the 10 not covered. Mix reports 100% for the same module.

Cause: `elixir_erl` builds the `__info__/1` clauses with annotation 0 ([elixir_erl.erl:344](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl.erl:344) to 369) and gives annotation 0 to any clause whose line equals the module line ([elixir_erl.erl:270](/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl.erl:270)). Each clause body is a literal at line 0, which `sys_coverage` bumps once per clause. Mix filters line 0 ([test.coverage.ex:342](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:342)) and so does the HTML writer (cover.erl:2756). Tools that use `cover`'s clause, function or module analysis get numbers dominated by generated clauses, and in native mode those clauses never count as covered (R10).

Status: verified.

## R12. `generated: true` is ignored

Setup: `Rt.GenMacros.__using__/1` injects two functions with `quote generated: true`; `Rt.GenUser2` only does `use Rt.GenMacros` and nothing calls it.

Observation: the forms carry `[generated: true, location: 34]`, and the report marks line 34 (`use Rt.GenMacros`) as not covered.

Cause: `sys_coverage` never reads `erl_anno:generated/1` when deciding where to bump (it only sets it on its own helper clause, sys_coverage.erl:204). Elixir's `generated: true` exists to tell tools that code is compiler-generated.

Status: verified.

## R13. meck: works, but costs, prints noise, and leaks into the report

Setup: `rt/test/meck_test.exs` (`:meck.new(Rt.Mocked, [:passthrough])`, expect, unload); `rt/test/meck_leak_test.exs` (a `:no_link` mock never unloaded, and 50 new/expect/unload cycles on `Rt.Hot`).

Observation:
- With a normal new/unload, counts before, during (passthrough) and after the mock are all kept (`real/1` count 2).
- 50 cycles took 585 ms with `--cover` and 278 ms without.
- Every cycle after the first prints `WARNING: Deleting data for module 'Elixir.Rt.Hot' imported from [...]` to stdout.
- With the leaked mock, `Rt.Mocked` disappears from the report (R3 warning), a module `Rt.Mocked_meck_original` appears in the summary at 33.33% with no HTML file, and `Elixir.Rt.Mocked.<os pid>.coverdata` is left in the project root.

Cause: on unload meck exports the coverage of the original and renamed modules to files in the current directory, cover-compiles the original beam again, and imports the files (`restore_original/4`, `rt/deps/meck/src/meck_proc.erl:659`). Each import marks the module as imported; the next cover-compile of the same module prints the warning from `remove_imported/2` with `io:fwrite` ([cover.erl:1935](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl:1935)), which Mix doesn't silence. To call unexported `cover` functions meck recompiles and reloads the `cover` module itself from its abstract code (`alter_cover/0`, `rt/deps/meck/src/meck_cover.erl:73`). In this research, a counters-mode run that included `meck_test.exs` exported 0 for every line except the one meck re-imported. The likely cause (inferred, not traced): `meck_code:beam_file/1` takes the object code from `code:get_object_code(cover)`, which finds the stock `cover.beam` on the code path rather than the patched one loaded with `code:load_abs/1`, so after the first mock the stock native-mode `cover` read native counters from counters-mode code. Without `meck_test.exs` the counters-mode export had real counts (R10); with stock `cover` the reload is the same code with extra exports.

Status: verified.

## R14. `:ignore_modules` is applied only when printing

Setup: `IGNORE=1` adds `ignore_modules: [Rt.Where, ~r/^Rt\.Size/]` to `rt/mix.exs`.

Observation: `:code.which(Rt.Where)` is still `:cover_compiled` during the tests (so R5 applies to ignored modules), and the export contains 68 bumps for the ignored modules.

Cause: `start/2` cover-compiles every beam in the compile path; the ignore list is applied in `generate_cover_results/1` only ([test.coverage.ex:276](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:276)). Regexes are matched against `inspect(mod)` (test.coverage.ex:289), so Elixir modules match without `Elixir.` and Erlang modules match with a leading `:`.

Status: verified.

## R15. Summary and HTML disagree in specific cases

Setup: `htmlcmp.exs` on normal runs, on R6 setup B, and on the R13 leak.

Observation: on normal runs every module's HTML hit/miss count matches the summary percentage. They disagree when the summary counts lines past the end of the source file (R6 B: 80% against 50%) and when a module has no HTML file at all (`Rt.Mocked_meck_original`, R13). The HTML report has no per-module or total percentage and no index page, so it can't be compared without parsing rows.

Cause: Mix starts one `:cover.async_analyse_to_file/3` per module and waits for each process to exit without checking the result ([test.coverage.ex:300](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:300)), so `{error, {no_source_code_found, _}}` from `find_source/2` (cover.erl:2471) goes unreported. The HTML writer drops lines past the end of file (cover.erl:2796) while the summary doesn't.

Status: verified.

## R16. Old HTML files are never removed

Setup: run `basic_test.exs` with `--cover` (writes `cover/Elixir.Rt.Reload.html`), then `reload_test.exs` with `--cover`.

Observation: `Rt.Reload` is not in the second report, but `cover/Elixir.Rt.Reload.html` keeps its earlier timestamp and content next to fresh files. The "No stale tests" case in R9 leaves the whole directory from the previous run.

Cause: `output/2` writes one file per reported module into the output directory and never deletes anything ([test.coverage.ex:292](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:292)).

Status: verified.

## R17. Stripped beams (releases) can't be cover-compiled

Setup: `Mix.Release.strip_beam/1` (the default `strip_beams: true` of `mix release`) on `Elixir.Rt.Hot.beam`, then `:cover.compile_beam/1`.

Observation: the stripped beam keeps `Attr Line Type AtU8 Code StrT ImpT ExpT FunT LitT`; `compile_beam` returns `{:error, {:no_abstract_code, path}}`. With `keep: ["Dbgi"]` it compiles. `CInf` is still stripped, so the source path for the HTML is gone (from source: `find_source/2` uses `module_info(compile)[:source]`).

Cause: `cover` rebuilds code from the debug info chunk (README section 1). Coverage of a release under test (for example a release started on a peer for integration tests) needs a non-default release config.

Status: verified (compile); HTML source lookup from source.

## R18. Runtime-created modules

Setup: `rt/lib/rt/dyn.ex` builds a module with `Module.create/3` from a `quote` in lib code and evaluates another with `Code.eval_string/1`; `rt/test/dyn_test.exs` calls both.

Observation: neither `Rt.Made` nor `Rt.Evaled` appears in the report. `Rt.Dyn` line 6 (the body of the quoted `hello/1`) ran but has no counter, because it's data inside `Rt.Dyn` and executes in `Rt.Made`.

Cause: only beams in the compile path at cover start are instrumented ([test.coverage.ex:202](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:202)).

Status: verified; low impact.

## R19. Dependencies are never measured

Mix passes only `Mix.Project.compile_path/1` of the current project to `start/2` ([test.ex:636](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.ex:636)), and `test.coverage` only the umbrella children's ebin directories ([test.coverage.ex:182](/Users/ericmj/code/elixir/lib/mix/lib/mix/tasks/test.coverage.ex:182)). Path dependencies, including in-repo libraries outside an umbrella, are not instrumented and there is no option to add them; `in_umbrella` siblings are excluded per app (documented in `mix test.coverage`, verified in `umb/`: `A.Lib.used_by_b/1` stays uncovered after `b`'s test calls it).

Status: from source; umbrella case verified.

## R20. Counter consistency under async tests: no problem found

Setup: `rt/test/count_test.exs`, 18 tasks each running `Rt.Hot.work(300_000)`, then `:cover.analyse(Rt.Hot, :calls, :line)`.

Observation: line 7 count is exactly 5,400,000 in both native and counters mode.

Cause: native counters use atomic adds (R2); counters mode uses `counters` with `write_concurrency`. One window exists only while analysis runs concurrently with instrumented code: `native_move/1` reads with `code:get_coverage/2` and then calls `code:reset_coverage/1` (cover.erl:2377 and 2383), so increments in between are lost. Mix analyses after the suite, so only processes still running at that point (timers, unsupervised tasks) can hit it. From source, not reproduced.

Status: counts verified; collection race from source.

## R21. Protocols and consolidation: nothing new beyond existing issues

Setup: `rt/lib/rt/proto.ex` (protocol with `@fallback_to_any true` and a `__deriving__/2` macro, impls for `Map` and `Any`, structs deriving `Rt.Size` and `Inspect`), run with consolidation on and with `CONSOLIDATE=false`.

Observation: consolidated and unconsolidated runs report the same lines for `Rt.Size` (line 1 for dispatch, line 14 for `size/1`, line 5 of `__deriving__` uncovered); only line-0 clause indices differ (`impl_for/1` clauses 2 and 3 against clause 13). Derived impl modules (`Rt.Size.Rt.Derived`, `Inspect.Rt.Derived`) are cover-compiled from the project's ebin and their code is attributed to the `defstruct` line. Mix picks the consolidated beam through `:code.which/1` (test.coverage.ex:239 to 256) and it cover-compiles fine.

Cause: the `__deriving__` body is a macro and is reported uncovered like README 2.4; derived impl attribution is README 2.3. Listed here so the item isn't re-investigated.

Status: verified.
