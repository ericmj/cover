# Design draft: an Elixir-native coverage tool

Package name `cover` (free on Hex as of 2026-12-17; the Elixir modules are `Cover.*`, separate from OTP's `:cover` module). Draft of 2026-12-17. Section references like "README 2.2" point to [research/README.md](research/README.md).

## 1. Goals

1. Correct line coverage for Elixir code. Every line the user can see as code either gets a counter or is listed as not instrumentable, and a count belongs to the line that ran. This removes the `cover` problems in README 2.1 to 2.5 and 3.1.
2. No recompilation at test start and no measurable runtime cost for ordinary test suites. The prototype measured 0.98x to 1.00x wall time against plain `mix test` (README 5.2).
3. Works on released Elixir and OTP versions, as a Hex package, plugged in through Mix's existing `test_coverage: [tool: ...]`.
4. Reports people use: HTML, lcov for Codecov and Coveralls, plain text for agents, and an export format for partitioned runs.

Later goals, designed for now but built after line coverage:

5. Branch and region coverage (each `if`/`case`/`cond`/`with`/`&&`/`||` branch, with columns).
6. Coverage of code that runs at compile time: macros, `MACRO-*` helpers and module bodies (README 7).
7. Counts that survive mocking libraries replacing modules (README 9.8). Dropped: of 94 projects run with Cover, only excoveralls mocks its own modules (with Mock), and keeping the counts needs either the mocking libraries to call Cover before they replace a module, or counting every probe with Cover's own counters, a `:counters` call where the VM now counts natively, at a runtime cost to every project.

Non-goals: coverage across distributed nodes, and an interpreter-only (non-JIT) fast path.

## 2. What the user does

```elixir
# mix.exs
def project do
  [test_coverage: [tool: Cover]]
end

defp deps do
  [{:cover, "~> 0.1", only: :test, runtime: false}]
end
```

```
mix cover           # runs the test suite with coverage, writes cover/
mix cover --partitions 4 ...
mix cover.report    # merges partition exports, writes reports
```

`mix test --cover` can't drive this tool on current Elixir, because the instrumentation has to be set up before the VM compiles anything (section 3.1). `mix cover` wraps `mix test` and passes test arguments through.

## 3. Architecture

### 3.1 Instrumentation hook

The tool instruments at compile time, from the expanded Elixir AST, through a parse transform in `ERL_COMPILER_OPTIONS`. README 9.5 has the evidence that this works on unmodified Elixir and why the other hooks (compiler tracers, `@after_compile`, rewriting source) don't.

Constraints that shape the rest of this section:

- `ERL_COMPILER_OPTIONS` is read once per VM and cached (`elixir_erl_compiler.erl:50`), so it has to be in the environment when the VM starts.
- It applies to every module the VM compiles, deps included, so the transform filters by source path and only instruments files under the project root, outside `deps/`.
- Instrumented beams must not mix with plain ones in `_build/test`, or a later plain `mix test` runs instrumented code and Mix can't tell (README 5.4 item 5).

Proposal: `mix cover` starts `mix test` in a child OS process with

- `MIX_BUILD_PATH` (or `MIX_BUILD_ROOT`) pointing at a separate build directory, for example `_build/test/cover`, so instrumented beams live apart and Mix's own staleness tracking works within that directory;
- `ERL_COMPILER_OPTIONS` naming the transform;
- `ERL_LIBS` (or `-pa`) so the transform module loads before anything compiles;
- `ELIXIR_ERL_OPTIONS="+JPcover line_counters"` so instrumented modules load with native counters.

The cost is one extra VM start per run. The first run also compiles deps into the new build directory once. Not yet prototyped; M0 has to confirm that `MIX_BUILD_PATH` keeps deps and the project consistent.

The project's Erlang modules don't go through the transform. As OTP's `cover` does, Cover reads the abstract code in each compiled Erlang beam's debug info, which the compiler saves after the module's own parse transforms ran, adds probes and compiles it again over the beam. A `Mix.Task.Compiler.after_compiler(:erlang, ...)` hook does it before Elixir files compile, and `Cover.start/2` before the tests (NOTES.md, "Erlang modules").

In parallel, propose a supported hook to Elixir: a compile option that names a module receiving the expanded definitions before translation. That removes the parse transform (which Elixir plans to drop in v2.0, `elixir_erl_compiler.erl:62`), the env variable and the child process. The package keeps the parse transform path for older Elixir versions.

### 3.2 Probe placement

Probes go on the expanded Elixir AST (the `elixir_v1` definitions map the transform receives in its options, `elixir_erl.erl:530`), never on Erlang lines. The map carries full metadata, including `->` clause lines and columns.

Probes for line coverage (M0 and M1):

- every clause body: `def`/`defp` clauses, `case`/`receive`/`fn`/`with ... else` `->` clauses, `try` `rescue`/`catch`/`after`/`else` clauses;
- every expression in a block, at the expression's own line;
- `cond`: each condition and each body;
- `if`/`unless`/`&&`/`||` branches as they appear after expansion (they become `case` with `->` clauses whose metadata points at the operator or keyword);
- `for` generators, filters and bodies;
- each pipeline stage, since stages carry their own line metadata after expansion.

Line counting rules, as built in M0 and accepted on 2026-12-17 (details in [NOTES.md](NOTES.md), "Line counting as built"). A line's count is the number of times execution entered it:

- a call on a line that no earlier probe on the same path counted gets a probe after its first argument is evaluated, so a pipeline stage counts once its input exists and a multi-line argument counts when it's reached;
- a branching construct (`case`, `cond`, `try`, `receive`, `with`, `for`, `fn`) starting on such a line gets a probe before it, so the line counts evaluations, not one clause's;
- a `case` whose line comes after its subject's first line (the operator line of a multi-line `&&`/`||`) counts that line once the subject is evaluated, so `end || id(x)` counts every time the `||` runs;
- a probe is skipped when an earlier probe on the same path counted its line, and a probe that runs on every path removes an earlier branch's probe on the same line; a probe inside a branch never removes earlier ones, so a line that ran is never reported as 0;
- macros, default-argument clauses, unreachable functions and the pass-through clause bodies of `||` and `&&` get no probes.
- `__struct__/0,1` get no probes, so the `defstruct` line is not executable. Elixir generates their whole body, `%S{}` literals never call them at runtime, and they're the only functions the compiler may run from a module's in-memory definitions while that module is still compiling (`elixir_map.erl:178`), so a count for them would depend on compile order. Other functions that macros generate keep their probes.

A line's count is the sum of its probes' counters, which stays correct on OTP without https://github.com/erlang/otp/pull/12444, where adjacent probes on one line share a counter.

Each probe gets an id, unique within the module. A side table maps id to `{file, line, column, kind}`. `file` comes from the `:file` metadata where `location: :keep` set it, so code from EEx templates and macros with `keep` is attributed to its own file (README 2.3).

Code generated by macros without `location: :keep` has the caller's line. Those probes are reported on the caller's line, which is what users expect from line coverage. Region reports in M2 can mark them as expansions.

Lines with no probe are reported as not executable, never as uncovered. Literal-only branches (`else: :lit` on its own line) are reported at the line of the `if` or operator, because literals carry no metadata (README 9.1). Fixing that needs parser metadata changes in Elixir (README 9.2). A `->` clause has the position of its `->` in the expanded AST, so its literal body is counted on its own line: Cover parses the clause's source file with a `literal_encoder`, which gives literals a position, finds the written clause by the position of its `->`, and counts a body statement without a line on the line the written body starts on. A clause it can't find there (from a macro, a template, a file that doesn't parse) is counted on the `->` line.

### 3.3 Turning probes into native counters

Inside the transform:

1. Take the definitions map from the `debug_info` option.
2. Insert a marker call `:cover_probe.hit(id)` at each probe site in the Elixir AST.
3. Translate the modified map to Erlang forms with the documented backend callback `elixir_erl:debug_info(erlang_v1, Module, {elixir_v1, Map, Specs}, [])`. It calls the same `dynamic_form/2` that `elixir_erl:compile/2` uses (`elixir_erl.erl:22` and `:169`), except that it passes `nil` for the exports MD5; the transform keeps the original module-info forms and replaces only the function forms.
4. Replace each marker call with an `{executable_line, Anno, Id}` form, the node `sys_coverage` emits and `v3_core` already compiles.
5. Return the forms. Elixir calls the transform twice per module; the second call sees no markers and existing `executable_line` nodes and returns the forms unchanged (README 9.5).

The JIT gives each `executable_line` a counter, and `code:get_coverage(cover_id_line, Mod)` returns `{{Id, Line}, Count}` for each one. On OTP versions without https://github.com/erlang/otp/pull/12444, two probes on the same line that are adjacent in the generated code share one counter. For line coverage that's harmless, because a line only needs any of its probes to be non-zero. Branch coverage (M2) needs separate counters for those probes; see section 6.

Steps 2 to 4 are a design to prototype in M0. The risk is in step 3: whether the forms from `debug_info(erlang_v1, ...)` match what `compile/2` produces for every module, for example modules with `@on_load`, `@compile` options or inlined functions.

### 3.4 Counters

Native `line_counters` by default. They cost nothing measurable in ordinary test suites (0.97x to 1.03x) and need no lookup per probe.

Known cost: CPU-bound code run by many processes at once contends on shared counters (Jason with 18 processes, 14.9x; README 9.6 item 2). Option `counts: false` loads modules in `line` mode instead (a byte store per probe, 1.18x for the same Jason run) and reports covered or not covered, without counts. In `line` mode the VM keeps no probe ids (OTP 27 to 29): `code:get_coverage(cover_id_line, Mod)` raises `badarg`, and `code:get_coverage(line, Mod)` returns `{Line, Covered}` per probe without its file. Collection maps those line numbers through the side table, so a line number that ran in one file of a module is covered in every file of that module with a probe on that line number.

### 3.5 Collection and export

When the tests start, `start/2` resets the counters of every instrumented module (`code:reset_coverage/1`). Without that, calls made while compiling (macros, module attributes, module bodies) would be counted, and which of them ran depends on which files the run recompiled. With compile-time coverage (M3) every run recompiles the project, and the reset is skipped in the only or first partition. Done in the prototype, commit b0a149f.

At the end of the run, the tool's `start/2` callback (called by `mix test` through `test_coverage: [tool: ...]`) returns a function that:

1. calls `code:get_coverage(cover_id_line, Mod)` for each instrumented module (4.7 ms for ecto, README 5.2);
2. maps ids through the side table to `{file, line}` and sums per line;
3. writes an export file instead of reports when `mix test` gives it an export name (a partition of a partitioned run, or `--export-coverage`): `cover/<name>.cover`, `term_to_binary` of the per-module results (`%{module => %{source: file, files: %{file => %{line => count}}}}`) plus the MD5 digest of each source file;
4. otherwise writes reports.

`mix cover.report` merges the exports in the output directory by summing counts per `{module, file, line}`, after checking that each file's digest is the same in every export (exports from different sources aren't mergeable), and writes the reports, threshold included, like `mix test.coverage`.

Where the side table lives: the transform can add a generated function (`__cover__/0`) to the module that returns the table as a literal, so it travels with the beam and needs no extra files. The alternative is a file per module in the build directory. To decide in M0.

### 3.6 Reports

- HTML: one page per module with per-line counts, showing the module's own source file and then the other files it has lines in, as the text report does, and an index with each module's percentage and the total. Static files, no JavaScript.
- lcov `.info`: one `SF` record per source file with the lines of every module that has lines in it, `DA` and `LF`/`LH` records, paths relative to the project root; branch records (`BRDA`) in M2.
- Text: same format as Mix's `--coverage-format text`, so agents' existing grep patterns keep working.
- Summary and threshold in the terminal, with Mix's current options (`summary: [threshold: n]`).

`test_coverage: [format: ...]` selects the reports, like Mix's `:format` (`:html` or `:text`), and also takes `:lcov` and a list, for example `format: [:html, :lcov]`. The default is `:text`. On Elixir 1.21 and later, `mix test --coverage-format html|text` (and so `mix cover --coverage-format ...`) replaces the project's `:format` with that one format, as Mix passes it to the tool. Details in NOTES.md, "Report formats".

## 4. Compatibility

- OTP 27 or later with the JIT (`code:coverage_support/0`). There's no fallback for older OTP or VMs without the JIT.
- Elixir versions: the transform reads the `elixir_v1` map, which is internal. CI runs the fixtures against every supported Elixir version and against Elixir main. Minimum version to be set after M0 shows which versions have the map shape the transform needs.

## 5. Verification

Reuses the proofs of concept in README 6 and `verification/`:

1. Golden fixtures with `# cov: N` annotations and the AST oracle. The fixture set grows with every construct in 3.2. A strict list of expected differences against `:cover` fails the run on new or vanished differences.
2. Generative differential testing: random programs over `if`/`case`/`cond`/`with`/`&&`/`||`/pipes/`fn`, run plain and instrumented. Results and exceptions must be identical, and counts must match the oracle.
3. Report checks: HTML and lcov output compared with the raw counters.
4. Real projects (decimal, hex_solver, ecto, Jason, Bandit at pinned SHAs): same results as plain `mix test`, line counts compared with `:cover` on lines both instrument, timings against README 5.2.
5. Lynx proofs that instrumentation preserves semantics, once Lynx models `executable_line` (README 6 item 5).

## 6. Milestones

**M0: prototype (decides the open technical questions in 3.1, 3.3 and 3.5).** Transform with marker insertion and re-translation, line probes only, native counters, `mix cover` child process with a separate build path, text report. Exit: golden fixtures pass, generative tests find no semantic difference, decimal/hex_solver/ecto run with results equal to plain `mix test`.

**M1: complete line coverage.** HTML, lcov, partitions and merge, thresholds, `counts: false`, CI across Elixir versions. Not necessarily a release: the first release may wait for M2.

**M2: branches and regions** (detailed in `design-m2.md`). Branch probes with columns from the AST. Branch probes are a separate kind in the side table: every branch gets one, without the line-probe skipping rules, and line counts keep summing only line probes, so the line report doesn't change. A branch probe adjacent to a line probe on one line shares its counter on OTP without the fix below, which would corrupt both. Needs separate counters for probes on one line: either OTP with https://github.com/erlang/otp/pull/12444, or own counters for the second and later probe on a line on older OTP (README 9.3).

**M3: compile-time coverage.** Compile-time coverage is opt-in (a flag on `mix cover`), and with it on, `mix cover` recompiles the project's own apps in the coverage build directory on every run (deps aren't instrumented, so recompiling them wouldn't change a count) and skips the reset in 3.5; the documentation says so. A full compile makes the counts repeatable, because the parallel compiler makes a file wait until a module it needs at compile time is compiled and loaded, and the loaded module is the instrumented one. The recompile stays: design 7.5 explains why counts can't be kept per file. With the flag on, macros get probes, except:

- local macro expansion isn't measured: a macro used in the module that defines it, and the local functions it calls, run from the module's in-memory definitions (`elixir_dispatch.erl:78` and `:183`, `elixir_def:local_for`), never the instrumented beam. `defmacrop` gets no probes, since it can only be expanded locally. A public macro used both locally and from other modules counts only the remote expansions; the documentation says so. A compiler tracer could see `{:local_macro, ...}` events and leave such macros out of the percentage when their count is 0 (not built).

## 7. Elixir changes (TODOs)

The package works on current Elixir through the parse transform. Each item below is a change to propose to Elixir that lets the package drop a workaround. The code marks each workaround with a `TODO` naming the item. Items marked dropped stay listed with the reason they were dropped; Cover keeps their workarounds, without a `TODO`.

1. **Supported instrumentation hook.** A compile option naming a module that receives each module's expanded definitions before `elixir_erl` translates them, and returns them with probes. Removes: the parse transform and its dependency on the internal `elixir_v1` map, the `ERL_COMPILER_OPTIONS` cache (`elixir_erl_compiler.erl:50`), re-translating through `debug_info(erlang_v1, ...)` (3.3), and the guard against the transform running twice per module. The parse transform route also ends in Elixir v2.0 (`elixir_erl_compiler.erl:62`).
2. **Mix support for instrumenting test tools.** Let a `test_coverage` tool declare compile-time instrumentation, include it in Mix's compile cache key or build path, and set the coverage mode before compiling. Removes the `mix cover` wrapper, the child VM and the separate build directory (3.1), so `mix test --cover` drives the tool.
3. **Positions for keywords and operands.** The parser records the positions of `else` and of `&&`/`||` operands, and `if`/`unless`/`&&`/`||` copy them to the clauses they generate. Lets literal-only branches be reported on their own line instead of at the `if` or operator (3.2, README 9.2).
4. **Instrumenting definitions before local evaluation (M3).** A hook that runs when definitions are stored, so local macros and the local functions they call are instrumented when the compiler evaluates them from the module's in-memory definitions. Removes the "not measured" exception for local macros in M3.
5. **Compile-time count storage (M3). Dropped.** A place in the compile manifest for per-file data, replaced when that file recompiles, would let `--compile-time` recompile only changed files. The storage alone isn't enough: a function that runs at compile time (a helper a macro calls, a function a module body calls) counts with the VM's counters, which are global per module, and the parallel compiler compiles files concurrently, so its counts can't be split by the file being compiled. Splitting them would need every probe to be an ordinary call that looks up the compiling file, at runtime too, or per-process counters in OTP. `--compile-time` recompiles every file instead.
6. **Marking code a macro generated (M2). Dropped.** A marker on every node `quote` produces, kept through expansion, would let Cover tell code the user wrote from code a macro generated without columns. Cover infers it from columns and `generated: true` (design-m2.md 1), which misses code parsed without `columns: true`: HEEx `{...}` expressions, which phoenix_live_view parses with `Code.string_to_quoted!/2`, and projects whose `parser_options` leave columns out. Marking every node breaks code that matches `[]` metadata on its own `quote` output: phoenix_live_view's engine (`to_safe_match`) stops matching and turns off change tracking for every dynamic expression, ExUnit's formatter broke the same way, and 68 tests of Elixir's standard library compare quoted ASTs that then carry the marker. A marker on fewer nodes, or one the expander puts on what a macro returns, changes metadata that code matches on too. In hexpm it would add 4 branch points, the HEEx `case` expressions parsed without columns that NOTES.md lists, so the column check stays and the gap is documented in NOTES.md.
7. **Position of the macro call (M2).** When expanding a macro call, Elixir records the call's position on the node the macro returns, under a key of its own, not `:column`, so a tool can tell whether the macro call was written by the user. It can't be `:column`: Cover takes a construct without a column to come from `quote`, and a `Logger` call's returned `case` would then get one and become a branch point. With the key, a Kernel `if`/`unless`/`&&`/`||`/`and`/`or` is a point when its call was written, whatever it branches on, so the check of the condition goes away with its gaps (design-m2.md 1): `if true`, `if @flag`, a condition that is a macro call without caller-written arguments, and `<%= if @username do %>` in EEx, whose `if` call keeps its position. It doesn't help where the `if` itself has no written call: a HEEx `{...}` expression parsed without columns, or `:if={...}`, which LiveView turns into an `if` in its own `quote`. The position goes on the returned node only, not on every node as `linify` does with the line, or a Kernel operator inside a macro's `quote` would get one too.

OTP: https://github.com/erlang/otp/pull/12444 (open) gives each probe on one line its own counter, which M2 needs on new OTP versions.

## 8. Decisions (2026-12-17)

1. Name: `cover`.
2. Scope: line coverage first (M0 and M1), branch coverage (M2) afterwards. Whether there's a release between M1 and M2 is open.
3. Hook: the parse transform for now, with the Elixir changes in section 7 as TODOs.
4. Counters reset before the tests unless compile-time coverage is on.
5. Compile-time coverage: opt-in flag, recompiles the project's own apps on every run, documented.
6. `__struct__/0,1` get no probes; other generated functions keep theirs.
7. Local macro expansion isn't measured; `defmacrop` gets no probes so it doesn't lower the percentage; Elixir hook in 7.4.
8. Umbrellas: `mix cover` at the root writes one report for all child apps, with the umbrella's `test_coverage` options (what `mix test --cover --export-coverage default` followed by `mix test.coverage` gives), not one report per app like `mix test --cover`.
9. No `counters` fallback for OTP before 27 or VMs without the JIT: `mix cover` needs native coverage.
10. M2 follows `design-m2.md`, with the recommended option for each of its decisions in section 6, except 7 and 8: branch coverage is always on and uses own counters for branch probes the VM can't count separately, with the cost measured in NOTES.md accepted, and there are no synthetic lines.
11. The summary rows and the total count per source file, after M2: each `{file, line}` once, with the counts of every module that has a probe on it summed. The header is `File`, with paths relative to the project root (the umbrella root in an umbrella). Files without executable lines get no row. `ignore_modules` stays the only way to leave code out; there's no path-based ignore. Lines a kept macro misfiles past the end of the macro's file are dropped. With `counts: false`, template line numbers that collide with the module's own are accepted and documented. The HTML index has one row per file, listing and linking that file's modules. The text report stays per module.
12. After M2, fix the `for` step probes: a later step treated as running on every path removes an earlier step's branch probe on the same line, as `with` did before commit 8c548d1. `cond` conditions don't have this problem: each condition that runs is followed by either its clause's probe or the next condition's, so a line they share is counted on every path that doesn't raise.
