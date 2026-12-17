# Performance: OTP `cover` versus Elixir-side instrumentation

## Answer

Yes. Compiling Elixir modules with Erlang's `line_coverage` option (a 13-line change to `elixir_erl_compiler`) gives the same executable lines and the same covered counts as `:cover` on the three suites measured, with no cover-compile step at test start and near-zero result collection. Test execution speed is the same as `:cover` in native mode because the JIT runs the same `executable_line` instruction in both cases. End to end it's faster than `mix test --cover` today: wall time drops from 1.04x to 1.21x of a plain `mix test` (native `:cover`) or 1.29x to 1.41x (counters `:cover`) to 0.98x to 1.00x. The price is 2% to 6% more time in `mix compile --force` for the instrumented build, paid when modules recompile, not on every test run.

It can be faster than OTP's native mode at runtime only by changing what is counted: loading the instrumented modules in the JIT's `line` mode (a byte store instead of an atomic add) cut the 18-process microbenchmark from 12.0x to 2.4x of uninstrumented time, at the cost of losing hit counts. On the three real suites the runtime difference between modes was within noise.

## Environment

- Machine: Apple Silicon, 18 cores, macOS (Darwin 27.0.0). Not idle: other agents were compiling. 1-minute load average was 13.06 at the start of run 1 and 24.09 at its end, 5.19 at the start of run 2 and 4.92 at its end (from `uptime`, recorded in `bench/results/run*/env-*.txt`).
- Erlang/OTP 29.2, JIT flavor only (`erl -emu_flavor emu` fails: only `smp` is installed). `code:coverage_support()` is `true`, default `code:get_coverage_mode()` is `none`.
- Elixir 1.22.0-dev built from the prototype worktree `/Users/ericmj/worktrees/elixir-native-coverage`, branch `native-coverage-prototype`, commit `978bcfe33eb369e45e9581d7db655a6da6ee5e86` (parent `09eac83`, origin/main at the time). The modes that don't use the prototype behave as on main, since the change only acts when `line_coverage` is in the compile options.
- Projects, cloned at pinned commits into the bench dir, `MIX_ENV=test`:
  - decimal `ae9c16427f7cd42556606f2be4f0f8515d794619`: 7 modules, 973 executable lines; 340 tests (107 doctests, 41 properties, 192 tests), `--exclude libmpdec`.
  - hex_solver `ae3c0b1f6e669eb1eb9da4da1025051fdac04d8c`: 35 modules, 1,378 lines; 225 tests (83 properties).
  - ecto `379dd0df6289c69bcb7413236d96cb06345f463f`: 102 modules, 6,497 lines; 1,612 tests (97 doctests). No database needed.
- All test runs use `--seed 0` so test order and StreamData inputs are fixed; the covered line counts are identical across runs (except ecto, see Limitations).

## Method

`bench/bench.sh` runs everything. Each project's `mix.exs` is patched to load `bench/cover_bench.exs` and to use `CoverBench` as `test_coverage: [tool: ...]`. `CoverBench.start/2` wraps `Mix.Tasks.Test.Coverage.start/2` and times it; the returned callback times `:cover.analyse(:coverage, :line)` and then Mix's report generation separately. `CoverBench.Formatter` records ExUnit's own suite run time (`:suite_finished` `run` value, microseconds), so test time is measured the same way with and without `--cover`. Wall time is the whole `mix test` process, measured by the shell.

Modes:

| mode | build | what happens |
|---|---|---|
| plain | `_build` | `mix test` |
| cover_native | `_build` | `mix test --cover`, stock `:cover`, which uses JIT native counters (verified: `code:get_coverage(cover_id_line, M)` returns 1,016 / 1,386 / 8,437 entries) |
| cover_counters | `_build` | `mix test --cover` with a `:cover` patched so `has_native_coverage()` returns `false`, which is what non-JIT emulators get (verified: 0 native entries). Needed because this OTP install has no emu flavor. |
| plain_instr | `_build_cov` | `mix test` on the `line_coverage` build, coverage mode `none` |
| elixir_counters | `_build_cov` | `mix test --cover`, VM started with `+JPcover line_counters`, results read with `code:get_coverage(line, M)` |
| elixir_line | `_build_cov` | same with `+JPcover line` (boolean per line) |
| *_s2 | | ecto only, with `+S 2` to approximate a 2-core CI runner |

`_build_cov` is a separate `MIX_BUILD_ROOT`; dependencies are compiled there without the option, the project with `ERL_COMPILER_OPTIONS='[line_coverage]' mix compile --force`. `run_one.sh` aborts if a run recompiles anything.

Repetitions: 10 runs per project and mode (modes interleaved within each repetition), 7 runs for compile times and `_s2` modes, 3 invocations of the microbenchmark (each the median of 7 batches after warmup) and of the phase breakdown. The tables below are run 2 (`bench/results/run2`). Run 1 (`bench/results/run1`, higher machine load, no `_s2`/phase data) gave the same ordering and ratios within a few percent except where noted.

## Part A: baseline, `mix test --cover` with OTP `cover`

All times in ms, median (min-max) of 10 runs.

| project | mode | wall | cover start | test run | analyse | HTML report |
|---|---|---|---|---|---|---|
| decimal | plain | 1297 (1284-1421) | - | 967 (956-1053) | - | - |
| decimal | cover_native | 1574 (1543-1717) | 260.1 (255.6-285.4) | 972 (950-1056) | 1.0 (0.9-1.1) | 8.4 (8.0-9.1) |
| decimal | cover_counters | 1823 (1776-2118) | 394.0 (388.5-442.1) | 1080 (1051-1273) | 0.8 (0.7-0.9) | 8.0 (7.8-13.3) |
| hex_solver | plain | 2357 (2296-2506) | - | 1172 (1114-1280) | - | - |
| hex_solver | cover_native | 2447 (2419-2586) | 131.8 (127.3-146.8) | 1168 (1133-1233) | 3.9 (3.3-9.5) | 15.1 (11.5-28.9) |
| hex_solver | cover_counters | 3048 (2971-3141) | 168.3 (161.8-179.5) | 1677 (1641-1748) | 3.5 (3.1-4.8) | 10.3 (9.0-18.0) |
| ecto | plain | 3371 (3173-4065) | - | 2994 (2814-3436) | - | - |
| ecto | cover_native | 4008 (3775-4422) | 451.2 (392.1-514.3) | 2994 (2856-3288) | 41.8 (31.7-72.0) | 118.0 (96.1-169.4) |
| ecto | cover_counters | 4683 (4399-5180) | 1116.1 (1051.7-1202.9) | 3016 (2793-3361) | 37.6 (27.7-67.6) | 108.3 (65.2-131.9) |
| ecto, `+S 2` | plain_s2 | 6245 (6175-6585) | - | 5926 (5866-6265) | - | - |
| ecto, `+S 2` | cover_native_s2 | 7548 (7496-8804) | 1206.2 (1184.7-1702.4) | 5929 (5882-6485) | 11.5 (11.0-16.5) | 99.5 (97.4-106.4) |

"cover start" is the whole `Mix.Tasks.Test.Coverage.start/2` call: `:cover` server restart plus `:cover.compile_beam/1` on every beam. "analyse" is the first `:cover.analyse(:coverage, :line)` after the suite, which moves counters into ETS and aggregates. "HTML report" is the rest of Mix's report (summary plus a second analyse plus `async_analyse_to_file` per module).

Ratios of medians against plain of the same project:

| project | cover_native wall | cover_native test run | cover_counters wall | cover_counters test run |
|---|---|---|---|---|
| decimal | 1.213 | 1.005 | 1.406 | 1.116 |
| hex_solver | 1.038 | 0.996 | 1.293 | 1.430 |
| ecto | 1.189 | 1.000 | 1.389 | 1.007 |
| ecto `+S 2` | 1.209 | 1.001 | | |

Where cover start goes, sequential CPU time summed over all modules (`bench/cover_phases.exs`, median of 3; `:cover` itself runs modules in parallel, so wall time is lower on many cores):

| project | modules | read abstract code (rebuild from Elixir debug info) | `sys_coverage` transform | `compile:forms` | load |
|---|---|---|---|---|---|
| decimal | 7 | 6 | 2 | 254 | 2 |
| hex_solver | 35 | 14 | 7 | 510 | 10 |
| ecto | 102 | 49 | 24 | 1835 | 37 |

Recompilation is 93% to 96% of the CPU time. Decimal's 260 ms start is one large module (`Decimal`, 254 ms to recompile) that can't be parallelised. On 2 schedulers ecto's start goes from 451 ms to 1,206 ms, close to the 1,835 ms sequential figure divided by 2 plus overhead.

Observations:

- In native mode test execution cost nothing measurable on these suites (test run ratio 0.996 to 1.005). The visible cost is the cover-compile at start: 132 to 451 ms on 18 cores, 1,206 ms for ecto on 2 cores.
- In counters mode test execution costs up to 1.43x (hex_solver) and the start is slower (168 to 1,116 ms), because the `executable_line` forms are rewritten to calls and the bigger code takes longer to compile.
- Analysis plus HTML is small for these sizes: 9 to 160 ms.

### Mix doesn't get `:cover`'s `local_only` mode (bug, verified)

`Mix.Tasks.Test.Coverage.start/2` calls `:cover.local_only()` ([test.coverage.ex:199](/Users/ericmj/worktrees/elixir-native-coverage/lib/mix/lib/mix/tasks/test.coverage.ex:199)), which starts the `:cover` server and sets `local_only` in its state. `cover_compile/1` then calls `:cover.stop()` and `:cover.start()` ([test.coverage.ex:218](/Users/ericmj/worktrees/elixir-native-coverage/lib/mix/lib/mix/tasks/test.coverage.ex:218)), and the new server starts with `local_only = false`. Verified by running the same sequence: `{cover, 'Elixir.Decimal'}` is present in `persistent_term` (distributed counters), and `cover_binary_code_table` holds the 89,020-byte cover-compiled binary; with `local_only` kept, neither is there.

Effect: in counters mode every bump is `counters:add(persistent_term:get({cover, Mod}), I, 1)` instead of `counters:add(Cref, I, 1)` ([cover.erl:2270](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl:2270)). In the microbenchmark below that is 91.0 ms against 37.1 ms for one process (8.3x against 3.4x of plain). In native mode every cover-compiled binary is copied into ETS, which [erlang/otp#10831](https://github.com/erlang/otp/pull/10831) stopped doing in `local_only` mode, so Mix doesn't get that improvement. The `local_only: true` default documented in `mix help test` has no effect.

## Part B: prototype, design 1 (`line_coverage` compile option)

### Change

`lib/elixir/src/elixir_erl_compiler.erl`, `erl_to_core/2`: when `line_coverage` is in the options, run `sys_coverage:module/2` on the forms before `v3_core:module/2` (and before `sys_coverage:beam_debug_info/1` when that option is also set), which is what `compile.erl`'s `{iff,line_coverage,{pass,sys_coverage}}` pass does for Erlang sources. Elixir skips that pass because it goes from forms straight to Core. Diff: 1 file, 13 insertions, 2 deletions. Commit `978bcfe` in `/Users/ericmj/worktrees/elixir-native-coverage`, not pushed.

At runtime nothing is cover-compiled. Modules are loaded in a line coverage mode (`+JPcover line_counters` or `+JPcover line` for the benchmark), and at the end `code:get_coverage(line, Mod)` is called for each module in the compile path, line 0 is dropped, and entries on the same line are merged the way `:cover` does.

### Equivalence with `:cover`

`bench/compare_lines.exs` compares the `{Module, Line}` set `:cover` reports for the plain build with the set `code:get_coverage(line, M)` reports for the `line_coverage` build:

| project | `:cover` lines | prototype lines | only in `:cover` | only in prototype |
|---|---|---|---|---|
| decimal | 973 | 973 | none | none |
| hex_solver | 1378 | 1375 | `HexSolver.Solver` 334, 335, 336 | none |
| ecto | 6497 | 6496 | `Ecto.Query.Builder` 581 | none |

Covered line counts in the suite runs are equal (925, 1,185, 5,589). The missing lines are code the Erlang compiler removed as dead (the `Logger.debug` heredoc in `solver.ex` and an unreachable `escape/5` clause in `builder.ex` that the type checker warns about). `:cover` records every index when it inserts it (its ETS mapping table) and reports such lines as never covered; `code:get_coverage/2` only knows the `executable_line` instructions that survived optimisation. So coverage percentages differ slightly (85.99% against 86.18% for hex_solver). A real implementation that wants `:cover`'s denominators has to record the inserted lines at compile time, for example in a chunk.

### Results

ms, median (min-max) of 10 runs (7 for `_s2`).

| project | mode | wall | start | test run | collect results |
|---|---|---|---|---|---|
| decimal | plain_instr | 1293 (1264-1477) | - | 962 (943-1075) | - |
| decimal | elixir_counters | 1294 (1280-1450) | 0 | 965 (951-1032) | 0.6 (0.5-0.7) |
| decimal | elixir_line | 1291 (1283-1381) | 0 | 959 (952-1027) | 0.6 (0.5-0.7) |
| hex_solver | plain_instr | 2349 (2243-2432) | - | 1170 (1094-1241) | - |
| hex_solver | elixir_counters | 2367 (2293-2535) | 0 | 1205 (1118-1316) | 2.9 (2.6-3.5) |
| hex_solver | elixir_line | 2351 (2305-2510) | 0 | 1174 (1127-1266) | 2.9 (2.6-15.1) |
| ecto | plain_instr | 3475 (3257-3678) | - | 3044 (2876-3205) | - |
| ecto | elixir_counters | 3307 (3194-3561) | 0 | 2926 (2827-3160) | 4.7 (4.2-5.2) |
| ecto | elixir_line | 3288 (3171-3598) | 0 | 2911 (2796-3195) | 4.7 (4.3-5.2) |
| ecto `+S 2` | elixir_counters_s2 | 6258 (6193-6373) | 0 | 5928 (5870-6050) | 3.5 (3.5-3.8) |

"collect results" is `code:get_coverage(line, M)` for every module plus the per-line merge, the counterpart of `:cover`'s "analyse" column (1.0 / 3.9 / 41.8 ms). No HTML is generated in the prototype.

Ratios of medians against plain (same project; `_s2` against plain_s2):

| project | plain_instr wall / test | elixir_counters wall / test | elixir_line wall / test | cover_native wall / test |
|---|---|---|---|---|
| decimal | 0.997 / 0.994 | 0.998 / 0.998 | 0.995 / 0.991 | 1.213 / 1.005 |
| hex_solver | 0.996 / 0.998 | 1.004 / 1.028 | 0.997 / 1.001 | 1.038 / 0.996 |
| ecto | 1.031 / 1.016 | 0.981 / 0.977 | 0.975 / 0.972 | 1.189 / 1.000 |
| ecto `+S 2` | | 1.002 / 1.000 | | 1.209 / 1.001 |

All prototype ratios are within the run-to-run spread of plain (for example ecto plain test run 2,814 to 3,436 ms). In run 1, under higher load, decimal's elixir modes had wall ratios of 1.067 and 1.072 with minima within 6 ms of plain's, which I read as load noise.

Compile cost of the instrumented build, `mix compile --force` of the project (deps excluded), median (min-max) of 7:

| project | plain | line_coverage | ratio |
|---|---|---|---|
| decimal | 648 (647-695) | 671 (661-682) | 1.035 |
| hex_solver | 483 (481-500) | 493 (487-512) | 1.021 |
| ecto | 1004 (997-1077) | 1061 (1044-1068) | 1.057 |

Beam size: decimal 276,208 to 284,716 bytes (+3.1%), hex_solver 446,296 to 458,776 (+2.8%), ecto 2,074,708 to 2,139,592 (+3.1%), all beams of the project summed.

### Microbenchmark

`bench/microbench.exs`: a Decimal workload (parse, mult, add, div, compare, to_string; 20,000 iterations) in 1 process and in 18 processes at once (one per scheduler). ms per batch, median over 3 invocations of each invocation's median of 7 batches (min-max of those medians).

| mode | 1 process | vs plain | 18 processes | vs plain |
|---|---|---|---|---|
| plain | 11.0 (10.9-11.0) | 1.00x | 16.9 (16.2-20.2) | 1.00x |
| cover_native | 11.9 (11.9-12.0) | 1.08x | 203.5 (200.1-219.7) | 12.04x |
| elixir_counters | 13.0 (11.9-13.1) | 1.18x | 209.6 (209.1-217.3) | 12.40x |
| elixir_line | 11.8 (11.5-11.8) | 1.07x | 41.1 (41.0-43.0) | 2.43x |
| cover_counters (as Mix runs it) | 91.0 (90.3-92.4) | 8.27x | 199.6 (195.5-210.4) | 11.81x |
| cover_counters_local | 37.1 (35.9-37.5) | 3.37x | 105.9 (100.1-111.5) | 6.27x |

`cover_native` and `elixir_counters` run the same machine code (one `ldaddal` per executable line into a per-module array, [arm/instr_common.cpp:3201](/Users/ericmj/code/otp/erts/emulator/beam/jit/arm/instr_common.cpp:3201)) and perform the same. With 18 processes on the same lines that atomic add serialises on shared cache lines (runtime.md R2 measured the same effect at 50x to 80x on a tighter loop). The JIT's `line` mode does a plain `strb` instead, which still writes the line but needs no atomic read-modify-write: 2.43x instead of 12.04x. `line` mode only records whether a line ran, so call counts in reports would be gone; Mix's summary only uses covered or not.

### Instrumented beams and the build

- Mix doesn't notice the option. The Elixir compiler's cache key is `{elixirc_options, elixirc_paths, no_optional_deps}` ([compile.elixir.ex:148](/Users/ericmj/worktrees/elixir-native-coverage/lib/mix/lib/mix/tasks/compile.elixir.ex:148)); `ERL_COMPILER_OPTIONS` isn't in it, so toggling it leaves stale beams in either direction. A real implementation needs the option in the cache key (a full project recompile whenever `--cover` is toggled, deps unaffected) or a separate build path.
- A separate build path means compiling dependencies a second time into it (one-off cost) and keeping two incremental builds.
- Third option, measured above as plain_instr: always compile the test environment with `line_coverage`. With coverage mode `none` the loader keeps only a line-table entry for each `executable_line` and emits no code ([asm_load.c:685](/Users/ericmj/code/otp/erts/emulator/beam/jit/asm_load.c:685)), and test time was unchanged (0.994 to 1.016). The costs are 2% to 6% compile time and 3% beam size for every test build, including for users who never run `--cover`, and `executable_line` is in the SSA as a side-effecting instruction, which this measurement doesn't show to matter but which I didn't examine per optimisation.
- The coverage mode has to be set before the project is compiled in the same VM. Verified with decimal: `mix run` with a recompiled `lib/decimal.ex` and `code:set_coverage_mode(line_counters)` called afterwards leaves `Decimal` loaded in mode `none` ("already loaded: true, mode: none"); without a recompile in that VM the module loads lazily in `line_counters`. So `mix test --cover` would call `code:set_coverage_mode/1` before compiling, or purge and reload the project's modules afterwards. The benchmark used `+JPcover` at VM start, which sidesteps this.
- `line_coverage` ends up in the module's stored `compile_opts` (`ERL_COMPILER_OPTIONS` is appended to them, [elixir_erl.erl:156](/Users/ericmj/worktrees/elixir-native-coverage/lib/elixir/src/elixir_erl.erl:156)) and so in the `-compile` attribute of the forms rebuilt from debug info. If `:cover` later cover-compiles such a beam, `compile:forms` runs `sys_coverage` a second time: verified with decimal, 1,868 calls reported against 934 for the plain beam, same 87 covered lines. Consolidated protocols are built from the same `compile_opts` ([elixir_erl.erl:138](/Users/ericmj/worktrees/elixir-native-coverage/lib/elixir/src/elixir_erl.erl:138)), so they get instrumented too. The option would have to be passed without being stored.
- The `core_v1` debug info backend goes through `erl_to_core/2` with the stored options, so tools that ask for Core (Dialyzer does) would see `executable_line` primops. Not tested.

### Design 2 (Elixir-chosen indices), checked from source and with a hand-built module

The JIT accepts any producer-chosen index: the operand is stored as an `unsigned` per line-table slot ([asm_load.c:700](/Users/ericmj/code/otp/erts/emulator/beam/jit/asm_load.c:700)) and returned by `code:get_coverage(cover_id_line, M)`; the validator only requires an integer ([beam_validator.erl:389](/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/compiler-10.0.9/src/beam_validator.erl:389)). A module built from forms with indices 4,000,000,000, 7 and 42 loaded and ran (`bench/idx.erl`; run with `erlc idx.erl && erl -noshell -eval "idx:run(), halt()."`).

But counters are kept per line-table slot, and the loader doesn't add a slot when the location (file and line) equals the previous one ([asm_load.c:343](/Users/ericmj/code/otp/erts/emulator/beam/jit/asm_load.c:343)). In the test module, the function entry and both `case` branches on line 5 shared one counter: `cover_id_line` returned `[{42,6}]` after `f(true), f(true), f(false)`, the index of the last instruction loaded and the sum of all three. So branch or column coverage within one line can't come from native `executable_line` counters; it needs either distinct synthetic locations per counter (which also feed stack traces) or an OTP change to count per instruction. Separate lines, such as a literal-only `else` branch on its own line (README 2.1), would get their own counter if Elixir emitted an `executable_line` with that line. `cover_id_line` also only works in `line_counters` mode, not in `line` mode ([erl_bif_coverage.c:363](/Users/ericmj/code/otp/erts/emulator/beam/erl_bif_coverage.c:363)). I stopped at design 1 as the brief allows; design 2 is not prototyped or measured.

## Reproducing

```sh
BENCH_DIR=/path/to/scratch ELIXIR_BIN=/Users/ericmj/worktrees/elixir-native-coverage/bin \
  /Users/ericmj/code/coverage-research/bench/bench.sh
```

Files in `/Users/ericmj/code/coverage-research/bench/`: `bench.sh` (driver), `setup.sh` (clones at the pinned commits, copies `deps/` from the source checkouts and runs `mix deps.get`, patches `mix.exs`, builds the patched `:cover`, compiles both builds), `run_one.sh` (one `mix test` in one mode), `cover_bench.exs` (coverage tool and formatter), `microbench.exs`, `cover_phases.exs`, `compare_lines.exs`, `summarize.exs`, `idx.erl` (design 2 index check, run by hand), and the raw results of both runs in `results/run1` and `results/run2`. A full run takes about 12 minutes on this machine. Run 2 was produced from an empty `BENCH_DIR`.

## Limitations

- The machine wasn't idle; spreads in the tables are partly load. Ratios near 1.0 within the min-max range of plain should be read as no measurable difference.
- Counters mode uses a patched `:cover` on the JIT, not a non-JIT emulator. The instrumentation is the same code `:cover` generates there, but the surrounding code runs under the JIT, so absolute numbers for real non-JIT platforms would differ.
- ecto has timing-dependent failures in `Ecto.RepoTest` (`prepare_for_query preload ...`, an ETS table owned by another test's repo goes away) in 0 to 7 of 10 runs per mode, including plain. One failing run covered 5,588 lines instead of 5,589. These failures are unrelated to coverage but add noise to ecto's test times.
- The test suites are 1 to 3 s long and don't hammer the same lines from many schedulers, so the contention effect from the microbenchmark doesn't show in them. A long, CPU-bound, highly concurrent suite would show it for both `:cover` native mode and `elixir_counters`, and less for `elixir_line`.
- The prototype only covers measurement. It doesn't do HTML, exports, `mix test.coverage` merging, partitions or umbrellas, and it takes the option from `ERL_COMPILER_OPTIONS` instead of a Mix flag.
- The Elixir test suite wasn't run on the prototype branch; its behaviour without `line_coverage` is unchanged by construction (the new function returns the forms untouched).
