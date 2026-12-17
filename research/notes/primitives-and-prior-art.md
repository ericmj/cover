# OTP coverage primitives, prior art, and existing discussion

Sources: OTP checkout `/Users/ericmj/code/otp` on `master` at `cca4e72` (`OTP_VERSION` 30.0-rc0), and the installed Erlang/OTP 29.2 at `/Users/ericmj/.local/share/mise/installs/erlang/29.2` (compiler-10.0.9, tools-4.2.3, erts-17.1.3). `sys_coverage.erl` is byte-identical between the two. The loader code for `executable_line` in `erts/emulator/beam/jit/asm_load.c` was last changed in `c8256ac` (2024-02-21), so master line numbers describe 29.2 too. All `file:line` references are to the master checkout unless the path says otherwise.

Behaviour marked "verified" was checked on OTP 29.2 (JIT, aarch64 macOS) with small scripts that build Erlang abstract forms by hand, compile them with `compile:forms(Forms, [binary, no_lint])`, and load them: `/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/scratchpad/el/t.erl` and `/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/scratchpad/el/t2.erl` (run with `erlc t.erl && erl -noshell -s t main -s init stop`), plus `/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/scratchpad/el/lc.exs` for the Elixir check (run with `/Users/ericmj/code/elixir/bin/elixir lc.exs`).

## 1. OTP native coverage primitives

### 1.1 The `executable_line` instruction

`executable_line Location Index` is generic BEAM opcode 183, added in OTP 27 (`lib/compiler/src/genop.tab:700-702`).

How it gets into code:

* In Erlang abstract format it is the body expression `{executable_line, Anno, Index}`. `erl_lint` accepts it (`lib/stdlib/src/erl_lint.erl:3355`), `erl_expand_records` passes it through (`lib/stdlib/src/erl_expand_records.erl:634`), and `erl_pp` prints it as `beam_instruction:executable_line(Line, Index)` (`lib/stdlib/src/erl_pp.erl:858`).
* `v3_core` turns it into the Core primop `executable_line(Index)`, annotated with the location from `Anno` and the current `-file` (`lib/compiler/src/v3_core.erl:1136-1140`, `lineno_anno/2` at `v3_core.erl:4977-4981`). `debug_line` takes the same path.
* `sys_core_fold` deletes no primop except `build_stacktrace` in effect context (`lib/compiler/src/sys_core_fold.erl:372-376`). In SSA `executable_line` isn't side-effect-free, so the optimizer keeps it.
* Codegen emits `{executable_line, Location, Index}`. `Location` comes from the instruction's `location` annotation (`lib/compiler/src/beam_ssa_codegen.erl:2387-2389`), and `line/1` only carries `{File, Line}` (`beam_ssa_codegen.erl:3083-3086`). No column reaches the BEAM file.
* `beam_validator` only checks that `Index` is an integer (`lib/compiler/src/beam_validator.erl:415`).
* `beam_asm` encodes `[LocationIndex, Index]` (`lib/compiler/src/beam_asm.erl:660-662`). `LocationIndex` indexes the module's line table, which is keyed by `{FileIndex, Line}` (`lib/compiler/src/beam_dict.erl:214-236`).
  * Emitting any `executable_line` sets the `BEAMFILE_EXECUTABLE_LINE` bit in the line-table chunk header.
  * The `force_line_counters` compile option also sets `BEAMFILE_FORCE_LINE_COUNTERS` (`beam_asm.erl:325-347`).
* `beam_z` never removes `executable_line` as a redundant line instruction (`lib/compiler/src/beam_z.erl:130`).
* `beam_ssa_share` keeps the location of `executable_line` in its canonical form. Two blocks are only shared if they have the same location and the same Index (`lib/compiler/src/beam_ssa_share.erl:291-312`).
* `beam_ssa_opt` has a special case so that an `executable_line` between a tuple construction and an `update_record` doesn't block merging them (`lib/compiler/src/beam_ssa_opt.erl:553-559`). This shows the probe can get in the way of optimizations that need adjacent instructions.
* `cover.erl` says "`executable_line` line instructions can become duplicated, making it necessary to consolidate all entries having the same cover id" (`tools-4.2.3/src/cover.erl:2386-2388`). The compiler copies code in some places, and a copied probe keeps its Index. One example, inferred and not checked here: the `after` body of a `try` exists on both the normal and the exception path.

`Index` means nothing to the compiler or to the JIT's counting. It is an opaque cover id. The loader stores it only in `line_counters` mode, and only `code:get_coverage(cover_id_line, M)` returns it. `cover` assigns ids per `{Module, Function, Arity, Clause, Line}` (`cover.erl:2215-2227`).

Range of `Index` (verified):

* The loader stores it in an `unsigned` (32-bit) array (`asm_load.c:124-131`, `asm_load.c:701-706`).
* `0` and `4294967295` round-trip. `4294967296` came back as `0`, and `-1` came back as `65535`.
* The spec of `code:get_coverage/2` says `CoverId :: pos_integer()` (`lib/kernel/src/code.erl`).

A producer can choose any id in `1..4294967295`.

### 1.2 How the JIT counts: per line-table slot, not per Index and not per line

At load time (`erts/emulator/beam/jit/asm_load.c:83-136`) each module gets a coverage mode:

* If `BEAMFILE_FORCE_LINE_COUNTERS` is set, the mode is `line_counters`, whatever the global mode is. This is what `cover` uses.
* If the module has no `executable_line` and the global mode is `line` or `line_counters`, the mode is `none`.
* Otherwise the module gets the global `erts_coverage_mode`.

For `line` and `line_counters` the loader allocates one array entry per line-table *instruction* (`beam.lines.instruction_count`): a byte in `line` mode, a `Uint` in `line_counters` mode. It also allocates a `line_coverage_valid` byte array, and in `line_counters` mode only, the `loc_index_to_cover_id` array.

When the loader sees `executable_line` (`asm_load.c:685-711`):

1. It calls `add_line_entry(stp, Loc, 0)`. With `insert_duplicates = 0` no new entry is created when the previous line entry *in code order* has the same location (`asm_load.c:318-355`, check on line 343).
2. The counter slot is `current_li - 1`. That is either the new entry or the previous one.
3. It marks the slot valid and writes `loc_index_to_cover_id[slot] = Index`, overwriting any earlier id.
4. It emits an increment of that slot.

`line` and `func_line` instructions also add line entries: `func_line` always, `line` with the same dedup rule. So a probe can also share the slot of a preceding `func_line` or `line` entry with the same location. `debug_line` is added with `insert_duplicates = 1`, with the comment "Each i_debug_line is a distinct instrumentation point" (`asm_load.c:722-730`).

Consequences, verified with `t.erl` (`P(Line, Id)` is `{executable_line, Line, Id}`):

| Input | `get_coverage(line)` | `get_coverage(cover_id_line)` |
|---|---|---|
| `case X of true -> P(5,101), a; false -> P(5,202), b end`, all on line 5, called with `true, true, false` | `[{5,3}]` | `[{202,3}]`. Both branches share one slot and id 101 is lost. |
| Same, with the branches on lines 6 and 7 | `[{6,2},{7,1}]` | `[{101,2},{202,1}]` |
| `P(5,1), P(5,2), X` on line 5, called once | `[{5,2}]` | `[{2,2}]`. One execution is counted twice. |
| Same-line branches as in row 1, but the `true` branch calls `erlang:display/1` on line 9 between the probes; called with `true, false, false` | `[{5,1},{5,2}]` | `[{101,1},{202,2}]` |

So the JIT counts per slot. Two probes get separate counters only if their locations differ, or if an entry with a different location is laid out between them. `get_coverage(line)` returns one entry per slot, so the same line can appear more than once, and that is why `cover` merges by line. When the same Index ends up in two slots (compiler duplication), the consumer has to sum by id. `cover` does that with `sofs` (`cover.erl:2374-2400`).

Location limits:

* `MAKE_LOCATION` packs the file index into 8 bits and the line into 24 bits. The file index must be `< 255` and the line `< 16777215`. Otherwise the location becomes `LINE_INVALID_LOCATION` (`erts/emulator/beam/beam_code.h:30-41`).
* `get_line_coverage` and `get_cover_id_line` skip slots with an invalid location (`erl_bif_coverage.c:325` and `:391`).

As a result, counts for code from the 255th and later distinct `-file` in a module are silently dropped.

### 1.3 Machine code per mode

`emit_executable_line` emits nothing (`erts/emulator/beam/jit/x86/beam_asm_module.cpp:552-554`, and `erts/emulator/beam/jit/arm/beam_asm_module.cpp:626`). The loader emits the increment through `emit_coverage`:

* x86-64 (`erts/emulator/beam/jit/x86/instr_common.cpp:3349-3367`): `mov RET, imm64` (the slot address), then:
  * in `line` mode, a plain byte store. That is `mov byte [RET], RETb` (2 bytes, storing the non-zero low byte of the address), or `mov byte [RET], 1` when that byte is 0.
  * in `line_counters` mode, `lock inc qword [RET]`.
* AArch64 (`erts/emulator/beam/jit/arm/instr_common.cpp:3201-3229`): `mov_imm TMP1, addr`, then:
  * in `line` mode, `strb`.
  * in `line_counters` mode, `ldaddal` (LSE, acquire-release ordering), or an `ldaxr/add/stlxr/cbnz` loop on CPUs without LSE.
* `function` and `function_counters` use the same byte store or atomic increment, one slot per function, emitted at the `i_test_yield` at function entry (`asm_load.c:757-771`).

Cost implications (inferred from the emitted code, not measured):

* `line` costs one unconditional store per probe execution.
* `line_counters` costs one atomic read-modify-write per execution. On AArch64 it uses acquire-release ordering, which a counter doesn't need.
* A module's counters are one contiguous array. Hot probes running on several schedulers write the same cache lines in both modes, because a plain store also invalidates other cores' copies.
* A module loaded in mode `none` gets no increment code. Its `executable_line` instructions still create line entries, and they still constrained the optimizer at compile time.

### 1.4 The BIFs

All are in `erts/emulator/beam/erl_bif_coverage.c`. They are documented in `lib/kernel/src/code.erl`, in the "Native Coverage Support" moduledoc section (around `code.erl:242-312`) and in the function docs (around `code.erl:2170-2290`).

* `code:coverage_support/0` (`erl_bif_coverage.c:39-47`) returns `true` only when the VM is built with `BEAMASM` (the JIT).
  * On the interpreter it returns `false`, and every other coverage BIF raises `badarg`.
  * The interpreter's loader deletes the instruction (`erts/emulator/beam/emu/ops.tab:103`, `executable_line _Id _Line => _`).
  * The JIT only exists for x86-64 and AArch64 (`erts/emulator/beam/jit/{x86,arm}`).
* `code:set_coverage_mode/1` (`:49-97`) sets the global `erts_coverage_mode` and returns the old one.
  * It only affects modules loaded afterwards. It takes no lock and doesn't touch loaded code.
  * Modes: `none | function | function_counters | line | line_counters`.
* `code:get_coverage_mode/0` (`:99-120`) returns the global mode. `get_coverage_mode/1` (`:122-160`) returns the mode the module was loaded with.
* `code:get_coverage(function, M)` (`:163-279`) returns booleans in `function`, `line` and `line_counters` modes and counts in `function_counters` mode.
  * In the line modes a function counts as covered if any valid slot in its line-table range is non-zero.
  * `module_info/0,1` are skipped.
* `code:get_coverage(line, M)` (`:283-342`) returns `[{Line, Bool | Count}]`, one entry per valid slot, without the file. Counts are capped at `MAX_SMALL`.
* `code:get_coverage(cover_id_line, M)` (`:346-404`) returns `[{CoverId, Count}]`, one entry per valid slot.
  * It only works in `line_counters` mode (verified: `badarg` in `line` mode).
  * The docs say it "is used by the cover tool".
* `code:reset_coverage/1` (`:443-484`) zeroes the module's array with `memset`. Reading and resetting are two separate calls, so increments that happen between them are lost. `cover` has this race in `native_move` (`cover.erl:2374-2384`).

`+JPcover true|false|function|function_counters|line|line_counters` sets the initial global mode (`erts/emulator/beam/erl_init.c:1773-1790`, docs in `erts/doc/references/erl_cmd.md:723-760`). `true` means `line_counters` and `false` means `none`. It has existed since OTP 27.0.

### 1.5 Limits

* **Interpreter builds**, and any platform without the JIT, have no native coverage (`erl_bif_coverage.c:39-47`, `emu/ops.tab:103`).
  * There a producer has to replace the probes with ordinary code. `cover` does this when native support is missing (`cover.erl:2270-2283`, counters created at `:2240`).
  * The replacement is `counters:add(persistent_term:get({cover, M}), Index, 1)`, or `counters:add(Cref, Index, 1)`, on a `write_concurrency` counters array.
* **Modules loaded before the mode is set** keep the mode they were loaded with.
  * Verified: a module loaded under `none`, followed by `set_coverage_mode(line_counters)`, still reports `get_coverage_mode(M) = none`, and `get_coverage(line, M)` raises `badarg`.
  * The docs say reloading is the only way to change it.
  * `force_line_counters` is the exception, because it is stored in the BEAM file. Verified: such a module counts even when the global mode is `none`.
* **Switching the mode at runtime** works, but only for modules loaded afterwards.
* **Hot code loading resets counters.**
  * The new version starts with zeroed counters. Verified: the count was `0` right after reloading a module that had a count of `1`.
  * The BIFs only read `modp->curr`. Counts made by processes still running the old version, and everything counted before the reload, can't be read.
  * The counters are freed together with the code (`asm_load.c:241-253`). This is the `:meck` problem from the README.
* **`line` mode loses the Index.** It has no `loc_index_to_cover_id` array (`asm_load.c:124-131`), so ids are only available with atomic counters.
* **Locations are coarse.** They hold line numbers only, with no columns and one file index each. A module can reference at most 254 files and lines up to about 16.7M.

### 1.6 Can Elixir emit `executable_line` itself?

Yes. Elixir compiles forms straight to Core with `v3_core:module/2`, then calls `compile:noenv_forms(Core, [from_core, ...])` (`/Users/ericmj/code/elixir/lib/elixir/src/elixir_erl_compiler.erl:61-118`).

* `v3_core` accepts `{executable_line, Anno, Index}` in any body position (`v3_core.erl:1136`).
* The parse-transform path goes through `erl_lint`, which also accepts it.
* Everything after Core handles the primop and sets the line-table flags: `beam_core_to_ssa`, the SSA passes, codegen and `beam_asm`.

Elixir already does the equivalent for `beam_debug_info`. `requires_abstract_format/2` detects the option and calls `sys_coverage:beam_debug_info(Forms)` before `v3_core` (`elixir_erl_compiler.erl:67-69`, `:78-85`).

`line_coverage` is *not* handled today.

* In `compile.erl` the `sys_coverage` pass is an abstract-format pass (`lib/compiler/src/compile.erl:1909`, `{iff,line_coverage,{pass,sys_coverage}}`). Elixir compiles `from_core`, which skips all abstract-format passes.
* Verified with `lc.exs`: an Elixir module with `@compile [:line_coverage]` contains 0 `executable_line` instructions, the same as without the option.
* A `line_coverage` clause next to `beam_debug_info` that calls `sys_coverage:module(Forms, Opts)` would give `cover`'s line semantics at native speed without recompiling. It would keep every line-selection problem of `sys_coverage` listed in README section 2.

Probes chosen by Elixir itself (branch, clause or expression coverage) run on the native counters at JIT speed under these constraints:

1. **Ids only come back in `line_counters` mode** (atomic increments), through `get_coverage(cover_id_line, M)`. The consumer has to sum the entries by id.
2. **Probes that share `{File, Line}` and are adjacent in code order share one counter** (see the table in 1.2). Branches on one source line, such as `if x, do: a(), else: b()` or `x || y`, are the common case for branch coverage. There are two ways around it:
   * Give each probe a unique synthetic line in its annotation, for example lines from 8,388,608 upwards, and map them back to real source spans in a side table.
     * The slot then identifies the probe even in the cheaper `line` mode. `get_coverage(line, M)` returns `{ProbeLine, Bool}` per probe; verified with `t2.erl`, which returned `[{1000002,true},{1000001,true}]`.
     * Stack traces kept the real lines in the three failure cases tested: `badmatch`, `badarith` and `case_clause` right after a synthetic-line probe. Each instruction that can raise has its own `line` instruction, and that entry isn't deduplicated against the synthetic one. Three cases aren't a proof.
     * The compiler supports this. Since [erlang/otp#8907](https://github.com/erlang/otp/pull/8907) (commit `31221a1`, "Option `line_coverage`: don't alter line numbers in exceptions", 2024), `beam_z` resets its previous-location tracking after every `executable_line` (`beam_z.erl:130`). The `line` instruction after a probe is therefore never dropped as redundant, and the loader sees it with the probe's location as the previous entry.
     * Tools that read the line table directly, such as `erl_debugger` and `perf` maps, would see the synthetic lines.
     * The 24-bit line limit caps a module at about 8.4M probes in that range.
   * Ask OTP to add `executable_line` entries with `insert_duplicates = 1` in the line modes, as `debug_line` already does (`asm_load.c:722-730`). Every probe would get its own slot, which would also fix the double count for back-to-back probes.
3. **Probes are side-effecting instructions.**
   * A probe placed after a call in tail position turns the tail call into a body call. Probes have to go at the start of each successor body.
   * A probe in a branch that only returns a literal forces the compiler to keep code it could otherwise fold into a `select_val` or a literal return. Not measured.
4. **Probes must stay out of rebuilt debug info.** If probes are added in `elixir_erl_pass`, they must not appear in the forms that `elixir_erl:debug_info(erlang_v1, ...)` rebuilds. Otherwise `cover` would see two kinds of `executable_line`.
5. **The mode has to be in place before the first load.** Elixir loads modules into the compiling VM as it compiles them, so either `set_coverage_mode/1` runs before any instrumented module loads, or the BEAMs are compiled with `force_line_counters`. With `force_line_counters`, counters also accumulate while code runs at compile time (macros, module bodies). The consumer then has to decide whether to reset before the tests run (README issue 2.4).
6. **Interpreter builds need a fallback** that rewrites probes to `counters:add/3` or `:atomics.add/3`.

### 1.7 `debug_line` and `erl_debugger` (OTP 28) as a ground-truth oracle

How the compiler emits `debug_line`:

* The `beam_debug_info` option expands to `[beam_debug_info, no_copt, no_bsm_opt, no_bool_opt, no_share_opt, no_recv_opt, no_ssa_opt, no_throw_opt]` (`compile.erl:1302-1304`), so the code is compiled without optimizations.
* The pass is `sys_coverage:beam_debug_info/1` (`compile.erl:2828-2829`, `sys_coverage.erl:57-58`). It runs the same `munge` walk as `cover`, with `debug_line` as the bump instruction.
* It also adds a function-entry `debug_line` through a fake first clause (`sys_coverage.erl:228-247`), which `v3_core` picks up (`v3_core.erl:400-420`).

How the loader handles it:

* `debug_line` becomes `i_debug_line` plus a line-breakpoint trampoline, but only when line-breakpoint instrumentation is on (`erts/emulator/beam/jit/x86/ops.tab:96-99`).
* It also works on the interpreter (`emu/ops.tab:105-110`).
* Each instance gets its own line entry (`asm_load.c:722-730`).
* The JIT aligns the trampoline to 8 bytes so it can be patched atomically (`x86/instr_common.cpp:3369-3387`).

The runtime API:

* The emulator flag `+D` enables the debugger, and `+Dibpl true|false` toggles line-breakpoint instrumentation (`erl_init.c:1654-1672`).
* The API is in `lib/kernel/src/erl_debugger.erl`, marked EXPERIMENTAL in its moduledoc:
  * `supported/0`
  * `toggle_instrumentations/1`, which only affects future loads
  * `register/1`
  * `breakpoint(Module, Line, Flag)`
  * `breakpoints/1,3`, which list the lines that can take a breakpoint
  * events of the form `{debugger_event, Session, {breakpoint, Pid, MFA, Line, Resume}}`
* A process that hits a breakpoint stays suspended until `Resume()` runs.

Using it as an oracle:

1. Set a breakpoint on every line returned by `breakpoints/1`.
2. On each event, record `{M, Line}`, clear that breakpoint, and resume.
3. Each line suspends its process once, so the overhead grows with the number of distinct lines, not with the number of executions.

Limits:

* It only answers "was line L reached at least once".
* The candidate lines come from the same `sys_coverage` walk as `cover`. It can check reachability but not line selection.
* The code is compiled without optimizations, so it isn't the code the tests normally run.
* Processes the debugger depends on (I/O, logger) must not be instrumented, or the debugger deadlocks.

Independent function-level oracles:

* `+JPcover function` with `code:get_coverage(function, M)`. It instruments function entry and doesn't use `executable_line`.
* `erlang:trace_pattern/3` with `call_count`, which also works on the interpreter.

## 2. Prior art in other ecosystems

A subagent compiled this section from the linked pages. Links are next to the claims they support.

### Go `cover`

* **Unit:** statements, counted per block. A block is roughly a basic block, "typically bounded by brace brackets". ([go.dev/blog/cover](https://go.dev/blog/cover))
* **Instrumentation:** source rewriting. `cmd/cover` inserts `GoCover.Count[n] = 1` style statements before compiling. ([go.dev/blog/cover](https://go.dev/blog/cover))
* **Go 1.20 redesign:** `cmd/cover` still rewrites source, but the compiler now emits the metadata into read-only data and groups the counters. The design doc says doing everything in the compiler would mean keeping brace and position information that could slow compilation even with coverage off. ([design doc 51430](https://go.googlesource.com/proposal/+/master/design/51430-revamp-code-coverage.md))
* **Modes:** `-covermode=set|count|atomic`. `set` is the default, `atomic` is the default under `-race`, and `atomic` is "significantly more expensive". ([cmd/go testing flags](https://pkg.go.dev/cmd/go#hdr-Testing_flags))
* **Overhead:** a `set` probe "compiles to a single 'move' instruction" and adds "only about 3% when running a typical (more realistic) test". ([go.dev/blog/cover](https://go.dev/blog/cover)) The redesign doc's "Preliminary Results" section says "No data available yet". ([design doc 51430](https://go.googlesource.com/proposal/+/master/design/51430-revamp-code-coverage.md))
* **Formats:** a text profile from `-coverprofile`, `go tool cover -func` and `-html`. Since 1.20, `go build -cover` writes binary data files to `GOCOVERDIR`, which `go tool covdata percent|textfmt|merge` reads; `textfmt` converts them to the legacy text format. ([go.dev/doc/build-cover](https://go.dev/doc/build-cover))
* **Metadata vs counters:** `covmeta.<hash>` is written once per build and holds per-function units with file, start and end line/column, and statement count. `covcounters.<hash>.<pid>.<nanotime>` is written on every run, and runs merge across processes and GOOS/GOARCH. ([design doc 51430](https://go.googlesource.com/proposal/+/master/design/51430-revamp-code-coverage.md))
* **Flushing:** data is only flushed on normal exit. A run that panics or dies on a signal loses its data. ([go.dev/doc/build-cover](https://go.dev/doc/build-cover))

### Rust `-C instrument-coverage` (LLVM source-based coverage)

* **Units:** function, instantiation, line and region. One line can hold several regions, for example `x || (y && z)`. ([rustc book](https://doc.rust-lang.org/rustc/instrument-coverage.html))
* **Levels:** `-Zcoverage-options=block|branch|condition`, with `block` as the default. ([unstable book](https://doc.rust-lang.org/beta/unstable-book/compiler-flags/coverage-options.html))
* **MC/DC:** added in 2024 and removed in August 2025 as a maintenance burden ([rust-lang/rust#144999](https://github.com/rust-lang/rust/pull/144999)). A 2026 project goal plans to re-implement it ([project goal](https://rust-lang.github.io/rust-project-goals/2026/mcdc-coverage-support.html)).
* **Instrumentation:** a MIR pass builds a graph of coverage blocks and emits `llvm.instrprof.increment` ([rustc dev guide](https://rustc-dev-guide.rust-lang.org/llvm-coverage-instrumentation.html)).
* **Counter placement:** only some nodes get a physical counter. The rest get counter expressions (sums and differences of other counters), chosen with Knuth and Stevenson's "Optimal measurement points for program frequency counts" (1973), and no physical counter is placed on hot loop-back nodes. ([node_flow.rs](https://github.com/rust-lang/rust/blob/master/compiler/rustc_mir_transform/src/coverage/counters/node_flow.rs), [counters.rs](https://github.com/rust-lang/rust/blob/master/compiler/rustc_mir_transform/src/coverage/counters.rs))
* **Overhead:** neither the rustc docs nor the Clang docs give a figure against an uninstrumented build. The only numbers found compare LLVM's single-byte counters with 8-byte counters. Single-byte counters were faster on Dhrystone: 3% (x86-32), 5% (x86-64), 62% (ARMv7) and 42% (AArch64). They were 7% slower on CoreMark x86-64, because single-byte mode can't derive counts by subtraction and needs extra counters. ([LLVM RFC](https://discourse.llvm.org/t/rfc-single-byte-counters-for-source-based-code-coverage/75685))
* **Formats:** `.profraw` is merged by `llvm-profdata` into `.profdata`. `llvm-cov show` renders text or HTML, and `llvm-cov export` writes JSON or LCOV ([llvm-cov](https://llvm.org/docs/CommandGuide/llvm-cov.html)). grcov can also write Cobertura, coveralls and markdown ([grcov](https://github.com/mozilla/grcov)).
* **Coverage map:**
  * The map is embedded in the binary. Each region is encoded as delta line start, column start, line count and column end, and "gap" regions only count toward a line when no other region is on it.
  * Macro expansions get their own file id, linked from the call site by an expansion region.
  * Unused functions get dummy records so they show up as uncovered.
  * ([CoverageMappingFormat](https://llvm.org/docs/CoverageMappingFormat.html))
* **Constant-folded branches:** Clang doesn't track branches whose condition is constant-folded. ([Clang docs](https://clang.llvm.org/docs/SourceBasedCodeCoverage.html))
* **Continuous mode:** `%c` mmaps the counters so the data survives a crash. ([rustc book](https://doc.rust-lang.org/rustc/instrument-coverage.html))

### JaCoCo (JVM)

* **Units:** instructions (C0), branches (C1, only `if`/`switch`, not exception edges), lines, methods, classes and cyclomatic complexity. Lines need debug info. ([counters](https://www.jacoco.org/jacoco/trunk/doc/counters.html))
* **Instrumentation:** bytecode probes inserted with ASM ([implementation](https://www.jacoco.org/jacoco/trunk/doc/implementation.html)).
  * Probes only go at method exits and on edges whose target has more than one incoming edge. Everything else is inferred.
  * A probe is 4 instructions that set one slot of a per-class `boolean[]`, so there are no counts.
  * At a conditional jump, the condition is inverted and followed by the probe and a GOTO.
  * ([flow analysis](https://www.jacoco.org/jacoco/trunk/doc/flow.html))
* **Overhead:** instrumented classes grow "by about 30%" and execution overhead "typically is less than 10%". ([flow analysis](https://www.jacoco.org/jacoco/trunk/doc/flow.html))
* **Formats:** a binary `.exec` file, reported as HTML, XML or CSV. The subagent listed these from memory and didn't fetch a page that confirms them. ([docs index](https://www.jacoco.org/jacoco/trunk/doc/))
* **Modes:** an on-the-fly agent at class load, or offline instrumentation. ([offline](https://www.jacoco.org/jacoco/trunk/doc/offline.html))
* **Implicit exceptions:** an exception thrown between two probes leaves the lines before it marked uncovered. Extra probes before lines with calls reduce this. ([flow analysis](https://www.jacoco.org/jacoco/trunk/doc/flow.html))
* **Generated-code filters:** many bytecode-pattern filters recognise compiler-generated code: try-with-resources, string switch, `finally`, Kotlin `when`/inline/coroutines/default arguments, and annotations whose name contains "Generated". This is the closest analogue to macro-generated code in Elixir. ([changes](https://www.jacoco.org/jacoco/trunk/doc/changes.html))

### coverage.py

* **Units:** lines, plus arcs (from-line, to-line pairs) in `--branch` mode. ([branch](https://coverage.readthedocs.io/en/latest/branch.html))
* **How it measures:** the possible arcs come statically from the AST, and the executed arcs are recorded at runtime. A possible arc that never ran is a partial branch. ([how it works](https://coverage.readthedocs.io/en/latest/howitworks.html))
* **Cores:** `ctrace` (C `sys.settrace`), `pytrace`, and `sysmon` (PEP 669 `sys.monitoring`). `sysmon` is the default on 3.14+, and on 3.12/3.13 it has no branch support. ([config](https://coverage.readthedocs.io/en/latest/config.html))
* **Why `sysmon` is cheap:** the callback returns `DISABLE` after the first hit, and that location then runs at full speed. ([PEP 669](https://peps.python.org/pep-0669/))
* **Overhead:**
  * The author estimates "often lower than 5%" and names no benchmark. ([blog](https://nedbatchelder.com/blog/202312/coveragepy_with_sysmonitoring.html))
  * A user measured Pillow's test suite (hyperfine, 2 runs): line coverage took about 80 s with settrace and about 38 s with sysmon, and there was no uninstrumented baseline. ([post](https://hackers.pub/@hugovk@mastodon.social/0195a9d7-f222-74f1-969c-a34e2ac32292/quotes))
  * SlipCover, which rewrites bytecode and removes probes after they fire, reports a 1.1x to 3.4x speedup over coverage.py on CPython 3.10. ([slipcover](https://github.com/plasma-umass/slipcover/))
* **Formats:** text, markdown, HTML, Cobertura-style XML, JSON and LCOV, with data stored in SQLite. ([config](https://coverage.readthedocs.io/en/latest/config.html))
* **Expected-arc adjustments:** the static model knows idioms such as `while True:`, and `# pragma: no branch` changes the expected arc set. ([branch](https://coverage.readthedocs.io/en/latest/branch.html))

### V8 / Node.js block coverage

* **Units:** function, or block. A block is a source range that can be as small as one expression. ([v8.dev](https://v8.dev/blog/javascript-code-coverage))
* **Instrumentation:** VM-native counters. ([v8.dev](https://v8.dev/blog/javascript-code-coverage))
  * Best-effort mode reuses the invocation counters V8 already keeps.
  * Precise block mode has the parser record source ranges. The interpreter then emits `IncBlockCounter` bytecodes at the start of each branch and after statements, which handles non-local exits.
* **Overhead:** best-effort mode adds none. Precise mode keeps feedback vectors alive and, with counts on, disables the optimizing compiler. No numbers are published. ([v8.dev](https://v8.dev/blog/javascript-code-coverage))
* **Formats:** the Inspector returns nested byte-offset ranges with counts ([v8.dev](https://v8.dev/blog/javascript-code-coverage)). `NODE_V8_COVERAGE=dir` writes JSON ([Node CLI](https://nodejs.org/api/cli.html)), and c8 converts it to Istanbul reports such as LCOV and HTML ([c8](https://github.com/bcoe/c8)).
* **Gaps:** in best-effort mode, functions the GC frees lose their counts. c8 `--all` adds files that were never loaded as 0%. ([c8](https://github.com/bcoe/c8))

### Erlang ecosystem (OTP cover, rebar3, covertool)

* **Unit:** executable lines, counted. ([cover](https://www.erlang.org/doc/apps/tools/cover.html), [code](https://www.erlang.org/doc/apps/kernel/code.html))
* **Instrumentation:** the abstract-code rewrite described in section 1, with native JIT counters on OTP 27+ ([OTP 27 highlights](https://www.erlang.org/news/170)).
* **Overhead:** no numbers are published. The docs only say `function` mode "has almost negligible overhead". ([code](https://www.erlang.org/doc/apps/kernel/code.html))
* **Formats:** annotated `.COVER.out` or HTML, and `.coverdata` export/import, which sums imported data. ([cover](https://www.erlang.org/doc/apps/tools/cover.html))
* **rebar3:** `--cover` writes `.coverdata`, and `rebar3 cover` merges it into HTML ([docs](https://rebar3.org/docs/testing/coverage/)). The provider uses `cover:compile_beam`, `cover:import` and `cover:analyze_to_file` ([rebar_prv_cover.erl](https://github.com/erlang/rebar3/blob/main/apps/rebar/src/rebar_prv_cover.erl)).
* **covertool:** converts `.coverdata` to Cobertura XML for rebar and Mix. The repository is archived. ([covertool](https://github.com/covertool/covertool))

### Elixir tools

* **`mix test --cover`** uses `:cover.local_only/0`, `:cover.compile_beam/1`, `:cover.export/1` and `:cover.import/1`, and renders HTML or text with `:cover.async_analyse_to_file`. ([test.coverage.ex](https://github.com/elixir-lang/elixir/blob/main/lib/mix/lib/mix/tasks/test.coverage.ex))
* **excoveralls** uses `:cover.compile_beam_directory`, `:cover.analyse(mod, :calls, :line)` and `.coverdata` import ([cover.ex](https://github.com/parroty/excoveralls/blob/master/lib/excoveralls/cover.ex)). It outputs coveralls.io JSON, HTML, JSON, XML, Cobertura and LCOV, with LCOV marked experimental ([excoveralls](https://github.com/parroty/excoveralls)).
* **Other `:cover` wrappers:** [ex_integration_coveralls](https://github.com/yeshan333/ex_integration_coveralls), [excov](https://github.com/mrinalwadhwa/excov), [spry_cov](https://github.com/tiagoefmoraes/spry_cov), [cobertura_cover](https://github.com/PSPDFKit-labs/cobertura_cover) and [six](https://github.com/typicalpixel/six). six's README says `:cover` counts `defmodule`, `use`, `alias` and similar lines as executable.
* **excoverage** is the only Elixir tool found that doesn't use `:cover`. It rewrites source AST with `Macro.prewalk` to measure function coverage, its line and branch support was never finished, and its only release is 0.1.0 from 2018. ([hex](https://hex.pm/packages/excoverage), [code_parser.ex](https://github.com/RJSkorski/excoverage/blob/master/lib/code_parser.ex))
* **Other BEAM languages:** Gleam has no official tool. The third-party glcov runs `cover` and maps lines back to `.gleam` files, and uses c8 with source maps for the JS target ([glcov](https://github.com/meillaya/glcov)). No dedicated LFE coverage tool was found.

### Comparison

| Tool | Unit | Instrumentation | Published overhead | Formats |
|---|---|---|---|---|
| Go cover | statement/block | source rewrite plus compiler metadata | ~3% in `set` mode on a typical test; `atomic` "significantly more expensive" | text profile, HTML, func, binary covmeta/covcounters |
| Rust/LLVM | function, line, region, branch, condition | MIR pass to LLVM intrinsics, with counter expressions | none against uninstrumented; 1-byte vs 8-byte counters differ by -7% to +62% | profraw/profdata, text, HTML, JSON, LCOV |
| JaCoCo | instruction, branch, line, method | bytecode edge probes into a `boolean[]` | <10% time, ~30% class size | exec, HTML, XML, CSV |
| coverage.py | line, arc | settrace, or sys.monitoring with DISABLE | "often lower than 5%" (author, no benchmark) | text, HTML, XML, JSON, LCOV |
| V8/Node | function, block | VM counters plus `IncBlockCounter` bytecode | none in best-effort mode; none published for precise | Inspector JSON, Istanbul via c8 |
| OTP cover and its wrappers | executable line (counts) | abstract-code rewrite; native JIT counters on OTP 27+ | none published | .coverdata, text/HTML; Cobertura, LCOV, coveralls via wrappers |

Notes for Elixir:

* Go and LLVM keep static metadata (source spans per counter) separate from the run's counters. That allows merging across processes and partitions by hashing the metadata.
* LLVM and JaCoCo cut the number of physical counters by deriving the rest from flow, either with counter expressions or by inferring from probes.
* coverage.py's `sysmon` and SlipCover show the "set once, then disable" approach. BEAM can't remove a probe from loaded code, but `line` mode's single byte store is the equivalent of Go's `set` mode.
* LLVM handles macros by giving each expansion its own file id and linking it to the call site with an expansion region.

## 3. Existing discussion in the Elixir and Erlang projects

A subagent compiled this section. It used `gh issue view`, `gh pr view` and `gh api` read-only, read forum threads, and ran `git log` on the local checkouts. It only describes the outcome of items it read. Commit hashes such as `940bca6` are elixir-lang/elixir commits (https://github.com/elixir-lang/elixir/commit/940bca6). Raw dumps are in `/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/scratchpad/{ex,otp,exc}/`. I spot-checked two of its claims against the OTP source, the overhead numbers in the commit message of `141a287` and the change in `31221a1`, and both match.

### 3.1 Inaccurate lines (literals, if/else, default arguments, `with`, `||`)

- **Literals have no line.** https://github.com/elixir-lang/elixir/issues/4659 (studzien, 2016): `def to_integer('0'), do: 0` emits `{integer,0,0}`. Closed. josevalim: "The integer 42 in Erlang AST is represented as `{integer, Line, 42}`. In Elixir AST it is simply `42`" and "I would rather have a cover that understands Elixir semantics than complicate the generation of Elixir -> Erlang AST with the only purpose of making cover happier."
- **Default arguments.** https://github.com/elixir-lang/elixir/issues/3847 (sunaku, 2015): in a multi-line `def arg2(a1 \\ 1,\n a2 \\ 2)`, the intermediate arity never runs. Closed as unfixable.
  - ericmj: "we will never get it working 100% until a coverage tool is written with Elixir in my mind. The coverage tool for Erlang simply makes assumptions that are not valid for Elixir code."
  - Same cause, in excoveralls: https://github.com/parroty/excoveralls/issues/121 (zfletch, 2017, open) and https://github.com/parroty/excoveralls/issues/27 (flupke, 2015, closed 2020).
  - Again in https://github.com/elixir-lang/elixir/issues/14424 (dennym, 2025, `create_user(attrs \\ %{})` from `phx.gen.context`). josevalim said the line is uncovered unless the default arity is called.
- **Calls wrapped in literals.** https://github.com/elixir-lang/elixir/issues/10847 (pmonson711, 2021): lines like `{:ok, hello()}` and `[hello()]` couldn't be covered. Fixed the same day by `940bca6`, "Add line numbers of first expression to lists".
  - Forum origin: https://elixirforum.com/t/surprising-lines-missing-from-coverage-results/38571. José said tuples and lists can be fixed and bare atoms can't. A user reported `if`/`unless` else branches and `with` bodies still missing on 1.12.
- **Partial lines and literal returns.** https://github.com/elixir-lang/elixir/issues/11237 (SophisticaSean, 2021), duplicate https://github.com/elixir-lang/elixir/issues/11244.
  - Trigger: `user["name"] || []` shows 100% coverage, and `nil -> []` in a `case` is never marked.
  - Closed and locked. josevalim: "A pattern is not a executable line of code nor is an Elixir AST literal". He pointed to clause-based coverage as something the community could build.
  - Docs followed in `3b32bd1`.
- **Literal-return complaints in excoveralls**, all open: https://github.com/parroty/excoveralls/issues/146, https://github.com/parroty/excoveralls/issues/49, https://github.com/parroty/excoveralls/issues/272.
  - A forum workaround wraps literals in a test-only macro: https://elixirforum.com/t/save-my-from-myself-code-coverage-misses-lines-that-return-a-literal/24931 (scouten, 2019).
- **Closed as expected behaviour:** https://github.com/elixir-lang/elixir/issues/8796 (implicit `with` else, 2019) and https://github.com/elixir-lang/elixir/issues/9186 (right side of `and` on a new line, 2019).
- **Documented limitations.** The `mix test.coverage` docs now list them (commits `74d6183`, `c994915`): literals and patterns aren't executable, the `if ... else :default` branch is never covered, `||` is a single line, and branch coverage isn't supported.

### 3.2 Bugs in cover itself that Elixir users hit

- **Whole clause shown uncovered.** https://github.com/elixir-lang/elixir/issues/13863 (albertored, 2024), reproduced in Erlang as https://github.com/erlang/otp/issues/8867.
  - Trigger: a first clause with a `"bar" <> _` binary prefix match and an `in` guard. The whole second clause shows uncovered.
  - Fixed by bjorng in https://github.com/erlang/otp/pull/8919 (OTP 27.2).
  - Duplicates: https://github.com/elixir-lang/elixir/issues/13945, https://github.com/erlang/otp/issues/8679, https://elixirforum.com/t/code-coverage-incorrect-for-function-with-multiple-clauses/66367.
- **Same-line functions under native coverage.** https://github.com/erlang/otp/issues/8159 (josevalim, 2024): two functions on the same line are order dependent.
  - Found through https://github.com/elixir-lang/elixir/pull/13353, where `defprotocol` showed an uncovered line on OTP 27.
  - Fixed by https://github.com/erlang/otp/pull/8182 (commit `c8256ac`), which added `cover_id_line` and coalescing per line.
- **Numbered variables.** https://github.com/erlang/otp/issues/11524 (halostatue, 2026), open on OTP 27.
  - Variables generated for `andalso`/`orelse` collide with Elixir's `_1`-style variables (from `&1`, `in` with 3 or more literals, `@derive`, Ecto `redact: true`). `compile:forms` then fails and cover crashes with a badmatch.
  - Fixed on OTP 28+ by commit `9def2260d1` (part of https://github.com/erlang/otp/pull/9334), with no backport. One commenter reports 58 of 2,285 modules failing on 27.3.4.14.
  - Elixir side: https://github.com/elixir-lang/elixir/issues/15442 and https://github.com/elixir-lang/elixir/issues/15546, both closed as an Erlang bug.
- **`-feature` not carried over.** https://github.com/erlang/otp/issues/12433 (garazdawi, 2026-12-16), open: cover recompiles forms without the `-feature` enablement, so it crashes on `compr_assign`.

### 3.3 Crashes from rebuilding and recompiling Elixir forms

At least 12 distinct crashes in the cover compile step have been reported:

- `try` followed by an expression: https://github.com/elixir-lang/elixir/issues/2797, fixed in https://github.com/erlang/otp/pull/516.
- A function named `clauses`: https://github.com/elixir-lang/elixir/issues/10666, fixed in https://github.com/erlang/otp/pull/2997.
- Annotations with line -1: https://github.com/elixir-lang/elixir/issues/5257 (fixed by `93ca080`) and https://github.com/elixir-lang/elixir/issues/6015 (fixed by `863a485`).
- A `with` annotation crashing `epp`: https://github.com/elixir-lang/elixir/issues/9152, fixed by `6c30171`.
- Generic `{badmatch,error}` with no module name, because cover drops compile errors:
  - https://github.com/elixir-lang/elixir/issues/9460 (fixed by `a7150c1`)
  - https://github.com/elixir-lang/elixir/issues/12377 (an invalid `@spec`, fixed by `aae95da`; josevalim's debugging advice was to patch cover.erl with `erlang:display`)
  - https://github.com/elixir-lang/elixir/issues/12597 (fixed by `d4d7c8b`)
- Warnings in cover-generated code under `warnings_as_errors`: https://github.com/erlang/otp/issues/4091.
- rebar3 can't cover-compile Elixir beams without the Elixir backend loaded: https://github.com/erlang/otp/issues/4353. https://github.com/erlang/otp/pull/4535 turned the crash into a clean error.
- https://github.com/erlang/otp/issues/11524 and https://github.com/erlang/otp/issues/12433 from 3.2.

### 3.4 Macros, `use`, `defguard`, `defstruct`, compile-time code

- **`defguard`.** https://github.com/elixir-lang/elixir/issues/12420 (2023). josevalim: "defguard is a macro, so it is expanded at compile time and therefore not covered except if invoked/expanded on tests." Only documented, in `c994915`.
- **`defstruct`.** https://github.com/elixir-lang/elixir/issues/13761 (liamwhite, 2024): `defstruct` showed 50% because of the `__struct__` clauses. Fixed by `6b15b09`, which removed line information from struct definitions.
- **Macros in excoveralls.** https://github.com/parroty/excoveralls/issues/59 (open). josevalim (2025): "Cover is not going to track any code before your tests start running (and that's where most macro expansion happens)".
  - Related, all open: https://github.com/parroty/excoveralls/issues/132 (`defdelegate`), https://github.com/parroty/excoveralls/issues/136 (`defguard`), https://github.com/parroty/excoveralls/issues/90 (a struct-only module has 0 relevant lines), https://github.com/parroty/excoveralls/issues/288 (HEEx templates).
- **`use`-injected functions.** https://elixirforum.com/t/why-is-defmodule-line-marked-as-executable-on-mix-test-cover/59138 (2023): injected functions are attributed to the `defmodule`/`use` line, so a module with only `use X` shows 50%.
  - Similar: https://elixirforum.com/t/does-excoveralls-evaluate-code-in-quote-blocks-included-via-use/30102 and https://elixirforum.com/t/test-coverage-for-structs-and-mocks/55026.
- **Erlang macros.** https://github.com/erlang/otp/issues/7531 (2023): a multi-line `?LOG_WARNING` shows its last line red, because the macro's `case` has a `false` clause on that line. bjorng: not a bug.

### 3.5 Missing modules, protocols, lost chunks

- **Consolidated protocols.**
  - `f8b4479` (2021) made sure protocols in the current project are consolidated with `--cover`. Its reference https://securityboulevard.com/2021/03/how-i-sped-up-one-of-our-test-suites-by-17-5x-by-explicitly-defining-elixir-protocol-implementations/ reports about 6 min with coverage vs about 20 s after a workaround.
  - https://github.com/elixir-lang/elixir/pull/10790 fixed stale consolidated beams.
  - https://github.com/parroty/excoveralls/issues/314 (open): `__protocol__(:impls)` returns `:not_consolidated` under partitions.
- **Cover-compiled modules lose their beam chunks.**
  - https://github.com/elixir-lang/elixir/issues/10502: `Mix.Tasks.Xref.calls()` crashed. josevalim: "if the modules are cover compiled, we can't read their contents". `83ffc52` fixed the crash.
  - https://github.com/elixir-lang/elixir/pull/14343 (2025): ExUnit's FunctionClauseError messages break under cover.
- **Stale beams.** https://github.com/elixir-lang/elixir/issues/14189 (2025): stale `.beam` files without source get cover-compiled and crash it. Closed.
- **Startup code.** https://github.com/elixir-lang/elixir/issues/2213 (2014): code that ran while apps started went uncovered. Fixed in `0117ea1` by starting cover earlier. Compile-time code is still invisible.
- **App named `tools`.** https://github.com/elixir-lang/elixir/issues/11300: an umbrella child named `tools` shadows OTP's tools app.

### 3.6 Reloading and mocking

- **Export hangs after a reload.** https://github.com/erlang/otp/issues/8661 (open): on OTP 27, `cover:export/1` never returns after meck reloads a module, because native coverage data belongs to the loaded instance. https://github.com/erlang/otp/pull/8742 now logs the failure and drops that module's coverage, which matches the behaviour before OTP 27.
- **Native mode ties counters to a module.** https://github.com/rabbitmq/horus/issues/20 (2024): code copied into another module can't count toward the original. https://github.com/erlang/otp/issues/8214, which asked for an opt-out from native mode, was closed by its reporter.
- **excoveralls with mocks**, both open: https://github.com/parroty/excoveralls/issues/75 (a `*_meck_original` module crashes the report) and https://github.com/parroty/excoveralls/issues/308 (tests using `Mock` get killed).

### 3.7 Performance

- **OTP's own numbers** come from the commit message of `141a287` in https://github.com/erlang/otp/pull/7856. The compiler was built with `line_coverage` and timed on `compilation_SUITE:self_compile/1`, taking the shortest of several runs.
  - 2017 Intel iMac: 11.5 s with `+JPcover false`, 11.5 s with `line`, 12.4 s with `line_counters`.
  - M1 MacBook Pro: 7.2 s, 7.2 s and 8.0 s.
  - The commit's conclusion: `line` overhead is negligible, and `line_counters` overhead is under 10% on this benchmark.
  - Commit `5705b2a8a2` measured the compiler test suite under cover at 4m28s native vs 5m34s with the old counters (M1).
- **Elixir and native coverage.** https://elixirforum.com/t/how-to-enable-the-native-code-coverage-from-otp-27/70128 (2025): cover compilation took about 7 s locally and about 1 min extra on CI.
  - josevalim: native coverage speeds up test execution, but not compilation or reporting.
  - bjorng: the Elixir compiler doesn't run `sys_coverage`, which matches section 1.6.
  - In https://github.com/erlang/otp/pull/10832 (closed), bjorng said cover runs `sys_coverage` itself.
- **Speedups to cover's export and import:** https://github.com/erlang/otp/pull/10831 (josevalim, 2026, merged) stopped storing bytecode in `local_only` mode.
- **Elixir report generation:**
  - https://github.com/elixir-lang/elixir/pull/13596: parallel HTML, 4 s to 1.2 s on 1k modules.
  - https://github.com/elixir-lang/elixir/pull/15911 and https://github.com/elixir-lang/elixir/pull/15916: aggregation went from 438 ms to 20.5 ms on a synthetic 10k modules × 1k lines.

### 3.8 Partitions and umbrellas

- **Cross-app coverage in umbrellas.**
  - https://github.com/parroty/excoveralls/issues/23 (open): per-app runs miss coverage from other apps.
  - https://groups.google.com/g/elixir-lang-core/c/8wX8i5sEtFg (Myron Marston, 2016).
  - https://github.com/elixir-lang/elixir/issues/6971 (2017). josevalim: "if the discussion eventually goes towards evaluating a solution from scratch, then I would prefer if the community developed a new cover-like tool."
- **Cover DB not reset between umbrella apps.** https://github.com/elixir-lang/elixir/issues/8086, fixed by https://github.com/elixir-lang/elixir/pull/8176.
- **Partition export/import.** https://github.com/elixir-lang/elixir/pull/9880 (2020) added `.coverdata` export/import and `mix test.coverage`.
- **Other partition and umbrella requests:**
  - https://github.com/elixir-lang/elixir/issues/11783 (umbrella-root runs ignore children's `ignore_modules`; works as documented)
  - https://github.com/elixir-lang/elixir/issues/14402 (skip cover on `--max-failures`; declined)
  - https://github.com/parroty/excoveralls/issues/248 (excoveralls can't merge partitions; open)
- **Stale imported data.** https://github.com/erlang/otp/issues/8191 (open): imported coverdata isn't invalidated when the source changes.

### 3.9 Branch and clause coverage requests

- https://github.com/elixir-lang/elixir/issues/11237 is the main request (see 3.1). josevalim suggested clause-based coverage.
- https://elixirforum.com/t/code-coverage-tools-for-elixir/18102: replies argue that BEAM has no statements and that clauses are the natural unit.
- https://elixirforum.com/t/partial-line-test-coverage-in-elixir/42335, linked from #11244, returns 404 and wasn't read.

### 3.10 OTP design history

- **https://github.com/erlang/otp/pull/7856** (bjorng, Nov 2023, OTP 27) added native coverage.
  - Commit `d8ad1b0` adds the `sys_coverage` pass and `line_coverage`.
  - `141a287` adds the runtime, based partly on earlier work by Robin Morisset (Meta).
  - The API lives in `code`.
- **https://github.com/erlang/otp/pull/7943**: cover uses `force_line_counters` and needs no `+JPcover`.
- **Follow-ups:**
  - https://github.com/erlang/otp/pull/8907: exception line numbers (see 1.6)
  - https://github.com/erlang/otp/pull/8970: `line_coverage` works in `-compile()`
  - https://github.com/erlang/otp/pull/9034: Dialyzer crashed on the primop
  - https://github.com/erlang/otp/pull/9617: wrong `coverage_mode()` type
- **https://github.com/erlang/otp/pull/9334** (OTP 28) added `beam_debug_info`, `debug_line` and the `DbgB` chunk for WhatsApp's edb.
  - https://github.com/erlang/otp/pull/9604 added `+D` and `erl_debugger`.
  - https://github.com/erlang/otp/issues/10557: invalid DbgB references could segfault under `+D`. Fixed for OTP 29 in https://github.com/erlang/otp/pull/10735.
