# OTP fix: one counter per cover id for `executable_line` on the same line

Worktree: `/Users/ericmj/worktrees/otp-coverage-same-line`
Branch: `ericmj/erts/coverage-same-line` (local only, not pushed)
Base: upstream `maint` at `b0d493714cbd45b771eab468c65e0c700262db3e` (OTP_VERSION 29.2, fetched 2026-12-17)
Commit: `a3661bb6d5b5c75fc347101404f8e38757339930` "erts: Keep a counter per cover id for executable_line on the same line"

Build: `./configure --with-ssl=/opt/homebrew/opt/openssl@3 --without-javac --without-wx --without-odbc && make -j10`, all under `nice -n 10`, on aarch64 macOS (JIT). `debugger`, `et`, `observer` and `reltool` have untracked `SKIP` files because `debugger` fails to compile without `wx` (`behaviour wx_object undefined`). None of the suites below use them.

## The change

`erts/emulator/beam/jit/asm_load.c`, `op_executable_line_II` in `beam_load_emit_op` (16 lines changed). Before, the loader always called `add_line_entry(stp, Loc, 0)`, which reuses the previous line entry when its location is equal, and then wrote the probe's cover id into `loc_index_to_cover_id[slot]`, overwriting the id already there. Now it passes `insert_duplicates = 1` when the module has a `loc_index_to_cover_id` array (that is, it was loaded in `line_counters` mode), the previous entry is a coverage slot (`line_coverage_valid[prev]`), and that slot's cover id differs from this probe's id. Everything else is unchanged:

* `line` mode stores no ids, so merged probes there still mean "this line ran". Unchanged.
* `none`, `function`, `function_counters`: `loc_index_to_cover_id` is NULL, so the line table is built exactly as before.
* Two probes with the same cover id still merge. Their summed count is what `cover` computes anyway (`cover.erl` `native_move` sums by id).
* A probe that follows a plain `line` or `func_line` entry with the same location still reuses that entry, as before, because that entry isn't a coverage slot.

Why the table can't overflow: every `executable_line` is counted in the line chunk's `instruction_count` (`beam_dict:line/3` increments `num_lines` for each), and the line table, `coverage` and `line_coverage_valid` arrays are all sized by `instruction_count`. At most one entry per instruction is added.

Why stack traces are unchanged: an inserted entry always has the same location as the entry before it. `lookup_loc` (`beam_ranges.c:331`) finds the entry whose `[pos, next pos)` range holds the pc, so splitting one range into two with the same location returns the same location for every pc. `debug_line` already inserts duplicates the same way (`asm_load.c`, `insert_duplicates = 1` for `op_i_debug_line_IIt`). `erts_find_next_code_for_line` (used by `erl_debugger` line breakpoints) can now visit one more address on such a line, but it skips addresses that aren't breakpoint sites and checks breakpoint state before installing, so nothing changes there. The x86 and arm emitters are not touched: `emit_coverage` takes a slot index, and only the index differs.

`code:get_coverage(line, M)` in `line_counters` mode now returns two entries for a line whose probes were split, for example `[{4,1},{4,3}]` instead of `[{4,4}]`. It already returned repeated lines before this change whenever another line entry sat between two probes on the same line: the unmodified build returned `{14,1}` and `{14,3}` for the `fixup` repro below. `cover` sums by id and coalesces lines (OTP commit `c8256ac`), so its line-level results are identical before and after (checked, see below). The docs say "for each executable line"; I did not change the BIF to merge by line.

## Repro, before and after

Scratch files in `/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/scratchpad/sameline/`. "Before" is the unmodified maint emulator kept as `bin/aarch64-apple-darwin27.0.0/beam.orig.smp` and selected with `erl -emu_type orig`; "after" is the rebuilt `beam.smp`. Same compiled BEAM files for both.

`same_line.erl` compiled with `line_coverage`, loaded in `line_counters`, `F(a)` 3 times and `F(b)` once for `clauses`, `branches`, `fixup`:

* before: `cover_id_line [{1,4},{3,4},{4,4},{6,4},{8,1},{7,3},{9,3},{10,9},{11,3},{12,4}]` (ids 2 and 5 missing)
* after: `cover_id_line [{2,1},{1,3},{3,4},{5,1},{4,3},{6,4},{8,1},{7,3},{9,3},{10,9},{11,3},{12,4}]`

Same module with `cover:compile_module/1`, `cover:analyse(M, calls, clause)`:

* before: `{same_line,clauses,1,1} = 4`, `{same_line,clauses,1,2} = 0`
* after: `{same_line,clauses,1,1} = 3`, `{same_line,clauses,1,2} = 1`
* `cover:analyse(M, calls, line)` identical before and after.

## Tests added

`lib/kernel/test/code_coverage_SUITE.erl`, new case `same_line`: a module with two function clauses on one line, two case clauses on one line, and a case whose first clause gets an OTP-8188 extra bump for the next line. Compiled with `line_coverage`, loaded in `line_counters`, checks the exact sorted `cover_id_line` list (ids 1..11).

`lib/tools/test/cover_SUITE.erl`, new case `same_line_clauses`: `cover:compile` of a module with two clauses on one line and a two-clause function whose second clause starts on the line that the first clause's OTP-8188 bump counts. Checks `cover:analyse(M, calls, clause)`. Case clauses on one line inside one function clause get the same cover id from `cover` (`counter_index` keys on `{M,F,A,Clause,Line}`), so that shape can't fail through `cover` and is only tested in the kernel suite.

Before (unmodified emulator, test release with `beam.orig.smp`, `ARGS="-suite ... -emu_type orig"`):

* `code_coverage_SUITE`: 3 ok, 1 failed of 4. `same_line` failed with `{badmatch,[{1,4},{3,4},{4,4},{6,4},{7,1},{8,4},{10,9},{11,3}]}` (ids 2, 5 and 9 missing; id 8 counts its own 3 calls plus the extra bump's 1).
* `cover_SUITE`: 42 ok, 1 failed of 43. `same_line_clauses` failed with `clauses/1` clause 1 = 4, clause 2 = 0, `fixup/1` clause 2 = 5 (expected 3, 1, 1).

After (fixed emulator):

* `code_coverage_SUITE`: 4 ok, 0 failed of 4.
* `cover_SUITE`: 43 ok, 0 failed of 43.

No pre-existing failures: every other case in both suites passed on the unmodified emulator too.

## Stack traces and other suites

* Direct check (`st.erl`/`strun.erl` in the scratch dir): a `line_coverage` module with errors raised in two clauses on one line, case clauses on one line, an OTP-8188 fix-up line, and a line with several calls. Stack traces were identical in modes `none`, `line` and `line_counters`, and identical between the unmodified and fixed emulators. Only `cover_id_line` differed.
* `lib/compiler` `_cover_SUITE` variants (compiled with `+line_coverage` by the compiler test Makefile), run with `+JPcover line_counters` on the fixed emulator: `beam_except` 5/5, `lc` 11/11, `zlc` 13/13, `mc` 7/7, `float` 9/9, `trycatch` 28/28, `fun` 15/15 ok. Several of these assert `{line,N}` in stack traces. I confirmed that `ct_run` forwards `+JPcover` (a one-case suite asserting `code:get_coverage_mode() =:= line_counters` passed) and that these suite modules load in `line_counters` mode.
* In those 7 modules, the fixed emulator has 2019 coverage slots and 1998 distinct ids; the unmodified one has 1993 and 1972. So 26 ids were lost before, and the line table grew by 26 entries across 7 modules. The 21 slots in excess of distinct ids are compiler-duplicated probes, the same before and after.
* `erts/emulator` `exception_SUITE`: 16/16 ok on the fixed emulator. It isn't compiled with `line_coverage`, so it loads in mode `none` and doesn't reach the changed code; it's a general loader sanity run only.
* There is no `line_number_SUITE` in this tree.

Not run: the full kernel, tools, compiler and emulator test suites; `erl_debugger_SUITE` (the debugger interaction is argued from the code above, not tested); x86-64 (the change is in shared loader code, no emitter changed).

## Wider test runs

Run 2026-12-17, 15:50 to 16:12. While these ran, the branch commit was amended twice (reflog 16:08) to `166f897`; the only difference from `a3661bb` is `cover:reset()` changed to `cover:reset(M)` at the end of `cover_SUITE:same_line_clauses` (`git diff --stat a3661bb 166f897`: 1 file, 1 line). The C change is identical, so no emulator was rebuilt. Everything below ran against `a3661bb`'s files except the `cover_SUITE` reruns marked "at 166f897".

### Builds

* arm64 fix and arm64 base: the existing build in `/Users/ericmj/worktrees/otp-coverage-same-line` (see above). Base is `beam.orig.smp`, selected with `-emu_type orig`. No arm64 suite failed, so no arm64 base run was needed.
* x86-64: new worktree `/Users/ericmj/worktrees/otp-coverage-same-line-x86`, detached. Built at `b0d49371`, `beam.smp` copied to `beam.orig.smp` (sha1 `3c5668cb`), then `git checkout --detach a3661bb` and `make` again, which recompiled only `asm_load.o` and relinked `beam.smp` (sha1 `7db955ce`). Later moved to `166f897` (test file only). Same `SKIP` files as the arm64 tree (`debugger`, `et`, `observer`, `reltool`, `jinterface`).

x86-64 configure and build, from the normal arm64 shell (no `arch -x86_64`), all under `nice -n 10`:

```
CC="clang -arch x86_64" CXX="clang++ -arch x86_64" ./configure \
  --build=x86_64-apple-darwin27.0.0 --host=x86_64-apple-darwin27.0.0 \
  --without-ssl --without-javac --without-wx --without-odbc --without-crypto
ERL_ZFLAGS="+JMsingle true" make -j8
```

`configure` reports `FLAVORS='emu jit'`, `JIT_ENABLED='yes'`, "cross compiling... no" (x86-64 test programs run under Rosetta 2). `erlang:system_info(emu_flavor)` is `jit` and `system_architecture` is `"x86_64-apple-darwin27.0.0"` for both `beam.smp` and `beam.orig.smp`.

Things that failed on the way, and what was done:

* `arch -x86_64 ./configure` fails: "C compiler cannot create executables", because `/Library/Developer/CommandLineTools/usr/lib/libxcrun.dylib` has only `arm64,arm64e` slices, so `clang` can't run as an x86-64 process. Fixed by running the arm64 toolchain with `-arch x86_64` and passing `--build/--host`.
* The x86-64 JIT under Rosetta 2 crashes with the default dual-mapped JIT memory. `erl -noshell -noinput -eval ...` either printed `assertion failed [block != nullptr]: BasicBlock requested for unrecognized address (BuilderBase.h:550 block_for_offset)` (a Rosetta assertion) or kernel failed to boot with `user_drv` terminating on `undef` in `prim_tty:isatty/1`, about 11 s per attempt. The x86-64 interpreter (`beam.emu`, built only for this check and then deleted) booted fine. With `+JMsingle true` (single-mapped RWX JIT memory) the JIT boots in 0.16 s. Every x86-64 build step and test run used `ERL_ZFLAGS="+JMsingle true"` (`ERL_ZFLAGS` rather than `ERL_AFLAGS`, because `test_server` strips `ERL_AFLAGS` from peer nodes). This changes only how JIT memory is mapped, not what the loader emits.
* Sub-makes in the x86-64 tree guess `TARGET` as `aarch64-apple-darwin27.0.0`, so test runs export `TARGET=x86_64-apple-darwin27.0.0`.
* `ts:install()` and `ts:compile_datadirs` run `configure`/`make` from the x86-64 emulator, so `/usr/bin/make` and `/usr/bin/clang` start as x86-64 processes and hit the same `libxcrun` error. Test runs put a directory of wrappers (`exec /usr/bin/arch -arm64 /usr/bin/<tool> "$@"` for `make`, `cc`, `clang`, `ld`, `ar` etc.) first in `PATH`, with `CC="clang -arch x86_64"`.
* Docker: `docker run --rm --platform linux/amd64 alpine uname -m` prints `x86_64`, but it wasn't needed.
* No `crypto` on x86-64 (no x86-64 OpenSSL here), so `cover_SUITE` skips 6 cases on x86-64.

### Commands

Each run is `make test ARGS="-suite <suites>"` in the application directory, with `ERL_TOP` set and `CT_NODENAME` set to a unique name so runs could overlap (the default `test_server` name allows one `ct_run` at a time). Scripts: `scratchpad/wider/run.sh` (one suite per `make test`) and `scratchpad/wider/runmany.sh` (all suites in one `make test`); logs and per-run `summary.txt` in `scratchpad/wider/<label>/` under `/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/`.

* Compiler `_cover_SUITE` runs: all 30 generated `*_cover_SUITE` modules, `ERL_ZFLAGS="+JPcover line_counters"` (plus `+JMsingle true` on x86-64). A one-case suite (`scratchpad/wider/modecheck/mode_SUITE.erl`) run through `ct_run` with the same `ERL_ZFLAGS` confirmed `code:get_coverage_mode() =:= line_counters` and, via `lsof`, that the node ran `beam.smp` or `beam.orig.smp` as intended on x86-64.
* Base runs: `-emu_type orig` added to `ERL_ZFLAGS`, so peer nodes started by the tests also get the base emulator. For kernel and tools, which test from a release, `beam.orig.smp` was copied into the release's `erts-17.1.3/bin` after the fix run created it.
* Durations are wall time of the whole `make test`, including the release step for kernel and tools and test compilation. Other runs were going at the same time (load average 8 to 15 on 18 cores).

### Results

arm64 fix (`+JPcover` not set unless stated, so modules load in mode `none`):

| Suite | ok | failed | skipped | wall |
|---|---|---|---|---|
| erts/emulator `erl_debugger_SUITE` | 27 | 0 | 1 | 11 s |
| erts/emulator `code_SUITE` | 29 | 0 | 0 | 54 s |
| erts/emulator `trace_call_count_SUITE` | 10 | 0 | 0 | 11 s |
| erts/emulator `exception_SUITE` | 16 | 0 | 0 | 9 s |
| kernel `code_coverage_SUITE` | 4 | 0 | 0 | 38 s |
| kernel `code_SUITE` | 57 | 0 | 0 | 95 s |
| tools, whole directory (`tools.spec`) | 143 | 0 | 7 | 102 s |
| tools `cover_SUITE` at 166f897 | 43 | 0 | 0 | 31 s |
| compiler 30 `*_cover_SUITE`, `+JPcover line_counters` | 517 | 0 | 0 | 51 s |

`erl_debugger_SUITE` lives in `erts/emulator/test`, not kernel. The skipped case is `test_bps_work_with_large_number_of_live_xregs`, hard-coded `{skip, "+beam_debug_info is currently blocking inline annotations"}`. Its test modules are compiled with `[beam_debug_info]` and not `line_coverage`, and the suite runs in coverage mode `none`, so it doesn't reach the changed branch (`loc_index_to_cover_id` is NULL). No existing suite loads a module with both `debug_line` and `executable_line` in `line_counters` mode.

Tools whole directory, per suite (ok/failed/skipped): `cover_SUITE` 43/0/0, `cprof_SUITE` 3/0/0, `crashdump_SUITE` 1/0/0, `emacs_SUITE` 1/0/5 ("Old or no emacs found"), `eprof_SUITE` 4/0/0, `fprof_SUITE` 9/0/1 (`cpu_create_file_slow`, "not_supported"), `lcnt_SUITE` 6/0/1 ("Lock counting is not enabled"), `make_SUITE` 9/0/0, `prof_bench_SUITE` 1/0/0, `tags_SUITE` 4/0/0, `tools_SUITE` 2/0/0, `tprof_SUITE` 23/0/0, `xref_SUITE` 37/0/0.

The 30 compiler suites: `andor` 10, `apply` 4, `beam_block` 8, `beam_except` 5, `beam_jump` 7, `beam_reorder` 2, `beam_ssa` 18, `beam_type` 40, `beam_utils` 19, `bif` 9, `bs_bincomp` 16, `bs_construct` 15, `bs_match` 78, `bs_size_expr` 5, `bs_utf` 8, `core_fold` 27, `float` 9, `fun` 15, `guard` 37, `lc` 11, `map` 63, `match` 24, `maybe` 2, `mc` 7, `misc` 6, `overridden_bif` 1, `receive` 16, `record` 14, `trycatch` 28, `zlc` 13, all passing, on every build below too.

x86-64 (ok/failed/skipped, wall):

| Suite | x86-64 base (b0d49371) | x86-64 fix |
|---|---|---|
| erts/emulator `exception_SUITE` | 16/0/0, 12 s | 16/0/0, 19 s |
| compiler 30 `*_cover_SUITE`, `+JPcover line_counters` | 517/0/0, 49 s | 517/0/0, 56 s |
| kernel `code_coverage_SUITE` | 3/1/0, 29 s | 4/0/0, 39 s |
| tools `cover_SUITE` (a3661bb) | 35/2/6, 37 s | 36/1/6, 36 s |
| tools `cover_SUITE` at 166f897 | 35/2/6, 35 s | 36/1/6, 35 s |

Base failures on x86-64, the new tests, with the same values as the arm64 "before" run above:

* `code_coverage_SUITE:same_line`: `{badmatch,[{1,4},{3,4},{4,4},{6,4},{7,1},{8,4},{10,9},{11,3}]}`.
* `cover_SUITE:same_line_clauses`: `{badmatch,{ok,[{{same_line_clauses,clauses,1,1},4},{{same_line_clauses,clauses,1,2},0},{{same_line_clauses,fixup,1,1},4},{{same_line_clauses,fixup,1,2},5},{{same_line_clauses,one,0,1},6},{{same_line_clauses,two,0,1},2}]}}`.

Both pass on the x86-64 fix build.

`cover_SUITE:distribution_export` fails on both x86-64 base and fix with `{badmatch,{ok,[]}}` at `cover_SUITE.erl:556` (`{ok,[_]} = cover:start([N1])`); the log says `Could not start cover on 'cover_SUITE-distribution_export-4-...': {error,{already_started,...}}`. Run alone (`-case distribution_export`) it passes on x86-64 base, x86-64 fix and arm64 fix. It sits in the `StartStop` list after `start, compile, analyse, misc, stop, distribution`, and on x86-64 `compile`, `analyse`, `misc`, `stop` and `distribution` are skipped for lack of crypto, so `stop` never runs; that's the likely cause (inferred, not traced). It isn't caused by the fix.

No failure passes on base and fails with the fix, on either architecture.
