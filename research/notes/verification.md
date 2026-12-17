# Verifying an Elixir-native coverage implementation

Status: plan plus proofs of concept, 2026-12-17.

Environment for every result below unless stated: Elixir 1.21.0-dev (6f635d4) at `/Users/ericmj/code/elixir/bin`, Erlang/OTP 29.2 with the JIT, macOS (Darwin 27.0.0), 18 cores. Lynx at commit b2d6fb4, copied (without `.git`) to `/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/scratchpad/verify/lynx`. Lean `leanprover/lean4:v4.36.0` through elan (already installed from Homebrew at `/opt/homebrew/bin/elan`, toolchain already in `~/.elan/toolchains`). Timings are single runs, not benchmarks.

PoC code is under `/Users/ericmj/code/coverage-research/verification/`.

## 1. What "correct" means

The design under test: the Elixir compiler emits counters (OTP `executable_line` with Elixir-chosen indices, or equivalent) per clause, branch and expression, plus a side table `index -> {file, line, column, kind}`, and a report generator reads counters plus side table.

Properties, each with the technique that checks it best:

| # | Property | Primary check |
|---|---|---|
| P1 | Instrumented code has the same results, exceptions, side effects and evaluation order as uninstrumented code | generative differential (5), Lynx per module (1) |
| P2 | No false positives: a counter only fires if its region ran | AST oracle (2) via golden (4) and generative (5) |
| P3 | No false negatives: every region that can run has a counter, and it fires when the region runs | same as P2, plus a static check that every region in the side table maps to a counter |
| P4 | Counts are exact | oracle comparison per region (2, 4, 5) |
| P5 | Merge of partitions is associative, commutative, has identity; merging rejects counters from different module versions | Lynx (1) on the pure merge, plus property tests |
| P6 | Aggregation (regions to lines, branches, functions, totals) is a function of the raw data only | property tests, Lynx for the core fold |
| P7 | Reports (HTML, text, LCOV) agree with the raw data | report checker with a text browser (6) |
| P8 | Differences from `:cover` are only the intended ones | differential with an expected-differences list (3) |

## 2. Recommended strategy, ranked by value per effort

1. **Golden fixtures plus an AST-level oracle (techniques 2 and 4).** Cheapest, catches every bug class in the README section 2 list, and becomes the regression suite. PoC works.
2. **Generative differential testing (5).** Random nested programs, oracle versus instrumentation, plus semantic equivalence against the plain build. In the PoC it found two cover problems that weren't on the README list in about 4 seconds. PoC works.
3. **Report checker (6).** Parse the HTML table and render the page with `lynx -dump`, then assert both agree with raw counters. A tampered count was caught. PoC works.
4. **Differential against `:cover` with a strict expected-differences list (3).** Useful during the transition and to document each intentional divergence. The golden runner already does it.
5. **Lynx proofs (1).** Kernel-checked proofs for the pure parts (merge, aggregation) and per-module semantic equivalence of instrumented code. The proofs worked, but only for small modules, and only after modelling the counters as process dictionary updates. Lynx can't translate `executable_line` or `counters:add/3` today. Use it for the merge/aggregate library and a few tricky constructs. It can't serve as the main correctness argument.
6. **Mutation testing of the instrumentation pass (5b).** Use it to measure how strong suites 1 to 4 are once the pass exists. Not built.

`erl_debugger` line breakpoints were evaluated as an oracle and rejected: see section 4.

## 3. Lynx (technique 1)

### What Lynx is and how it reads code

Lynx translates Core Erlang (from a BEAM's debug info via `backend.debug_info(:core_v1, ...)`, or Core given directly) into Lean definitions. A law is an Elixir or Erlang predicate, `requires`/`ensures`, proved in Lean and checked by the kernel. Proofs may not use `sorry` or untrusted axioms. Pure functions become `Except Exception Term`. Code using the process dictionary becomes `Lynx.Result` (a state/resumable monad), and its laws are stated through `Lynx.sequential`.

Commit e1879d1 "Translate cover-compiled modules from their BEAM file" (`lib/lynx/translation.ex`, the `:cover_compiled` branch) means: when `:code.which/1` returns `:cover_compiled`, Lynx translates the **original** BEAM it finds on the code path. Under `mix test --cover`, Lynx laws keep working, but they verify the uninstrumented code. Nothing about the instrumented code is checked.

### What Lynx does with counters

Built `CovSmall` (`verification/lynx/equivalence/cov_small.ex`) with `elixirc`, took its Erlang forms the way cover does (`beam_lib` abstract code, which calls `elixir_erl:debug_info`), ran `sys_coverage:cover_transform/2` with my own index function, and produced four renamed copies (`instrument.exs`):

| Variant | Counter form | Lynx result |
|---|---|---|
| `cov_small_line` | `executable_line` kept (native coverage) | translation error: `unsupported Core expression: ( primop 'executable_line' (11) ...)`. Lynx's `prim_op/4` in `src/lynx_core_to_leanj.erl` has no clause for it |
| `cov_small_ctr` | `counters:add(persistent_term:get(Key), I, 1)` (non-native cover) | translation error: `unsupported built-in function :counters.add/3`. A `cutoff` would make every path end in `exhausted`, so no law reaching it could be proven |
| `cov_small_pd` | `cov_rt:bump(I)`, a counter kept in the process dictionary (`cov_rt.erl`) | translates (sequential embedding). Laws proven, below |
| `cov_small_erased` | `executable_line` replaced by the atom `ok` | translates. The compiler drops the atom, so the Lean definitions are identical to the original's |

So Lynx doesn't ignore `executable_line`: it rejects it. To verify a native design directly, Lynx would need a model of `executable_line` as an effect, for example a counter map in `Lynx.Environment` bumped by a `Result` step. That would be a Lynx feature, not something the coverage project can add.

### Laws proven

`verification/lynx/equivalence/cov_laws.erl` + `proofs.exs`, run with `verify.exs` (`Lynx.verify/3`, `cache: false`). All six verified, kernel-checked, no `sorry`:

| Law | Statement (for every term `x`) | Proof time |
|---|---|---|
| `classify_erased` | `CovSmall.classify(x) =:= cov_small_erased:classify(x)` | 28 ms |
| `pick_erased` | same for `pick/1` (a `case`) | 34 ms |
| `chain_erased` | same for `chain/1` (pipeline whose first stage raises `FunctionClauseError` for non-integers), comparing `{ok, V}` or `{error, Reason}` | 61 ms |
| `classify_pd` | original result `=:=` result of the copy with counters as process dictionary effects | 399 ms |
| `chain_pd` | same for `chain/1`, including the exception path | 1220 ms |
| `classify_count` | after `classify(x)` from an empty dictionary, the clause counter is 1 and the else-branch counter is 1 exactly when `x > 0` is false | 1265 ms |

Whole law module: 1552 ms of Lean work, 2.9 s wall for the `verify.exs` run (translation of all dependencies included). The expected-failure variants fail in under 10 ms at translation.

Proof technique: case-split on the comparison `x > 0` (by unfolding `Erlang.erlang.«>/2»` to `Term.compare`) or on the constructor of `x`, `simp` with the translated definitions, then alternate `simp [get, set, ...]` and `cbv` until the process dictionary steps with concrete keys evaluate. The proofs unfold runtime definitions, which Lynx's docs advise against (they change when Lynx's model changes).

The pipeline bug (README 2.5) shows up as a concrete counterexample: `cov_small_pd:chain(:nope)` raises in `step1/1`, yet counter 10 (the whole pipeline, keyed to the last stage's line) is 1 and `step2/1`'s counter is 0. It's checked by running the code at the end of `verify.exs`, since Lynx's own guidelines put concrete counterexamples in ordinary tests.

### Merge laws proven

`verification/lynx/merge_laws.exs` (`Lynx.Case`). Counters of one module version as a dense integer list, `merge/2` adds elementwise:

| Law | Statement | Proof time |
|---|---|---|
| `merge_comm(l, r)` | integer lists of equal length: `merge(l, r) === merge(r, l)` | 471 to 688 ms |
| `merge_assoc(a, b, c)` | integer lists, pairwise equal length: `merge(merge(a, b), c) === merge(a, merge(b, c))` | 891 to 1321 ms |

Both by induction with `«merge/2».induct`, proving totality alongside equality, since a law about `=:=` needs both sides to return.

### Setup it needed

- `lake --dir Lean build Lynx Lynx.Runner` once in the copy: 220 jobs, 50 s wall, 220 s user. No Mathlib or other Lake dependencies.
- `mix compile` in the copy (its `compile` alias runs Lake again, which is a no-op).
- Laws run with `mix run <file>` from the Lynx copy, with `PATH=/Users/ericmj/code/elixir/bin:$PATH`.

### What Lynx can and can't prove here

Can:
- Laws about the pure library parts: merge (done), totals, line/branch aggregation over a side table, LCOV line formatting. These are ordinary recursive Elixir functions over lists, maps and binaries.
- Per-module equivalence of instrumented and original code for every input, when counters are modelled as an effect Lynx supports. Exceptions are part of the result, so the exception paths are covered too (`chain_pd`).
- Per-module counter exactness: "counter k is n after calling f(x)" for every x (`classify_count`).
- A model of the instrumentation pass, if written as a pure Elixir function over a small AST datatype with an Elixir interpreter for it. Then `eval(erase(instrument(e))) == eval(e)` could be proven by induction over `e` for all programs of that datatype. That proves a model of the pass, not the compiler.

Can't:
- Anything about `executable_line` or `counters` as they are: both fail translation.
- A statement over all programs about the real compiler pass. Laws quantify over inputs to compiled code, and each instrumented module needs its own proof.
- Whether the JIT and BEAM implement `executable_line` counting correctly. The Lean model ends at Core Erlang.
- Laws that compare maps, pids or references by order, or that depend on stack traces (Lynx models stack traces as `[]`).
- Large real modules cheaply. Each proof needs hand-written tactics matched to the generated Lean, and proofs break when Elixir or OTP change their code generation (Lynx docs, "Proofs and versions").

## 4. Ground-truth oracles (technique 2)

### erl_debugger: works, not independent

Built by a subagent: `verification/debugger/{fixture.ex,calls.exs,oracle.exs}`, run with `/Users/ericmj/code/elixir/bin/elixir --erl "+D" oracle.exs` from that directory.

- `erl_debugger` (kernel) needs the VM started with `+D`. Without it `erl_debugger:supported()` is false. Modules need `beam_debug_info` (`@compile :beam_debug_info` or `ERL_COMPILER_OPTIONS=beam_debug_info`). `breakpoints/1` lists breakable lines, `breakpoint/3` toggles one, each hit sends `{breakpoint, Pid, MFA, Line, Resume}` and pauses the process until resumed.
- It observes lines only (no columns, no clauses). The `debug_line` instructions are placed by `sys_coverage:beam_debug_info/1`, the same `munge_body` logic as cover's `executable_line` (sys_coverage.erl:296). So it misses the same lines cover misses (literal branches, single-clause `with ... else`, guards, multi-line list elements). The one difference: it also bumps non-atomic call arguments, which fire outside-in before evaluation, so in `pipe(nil)` all three stage lines fire although only `String.trim/1` ran.
- Rough cost for 1000 runs of the call set, one sample: 516 to 615 µs plain, 8.6 to 9.4 ms with breakpoints, 0.56 to 0.83 ms under cover.
- Trace sessions (`trace:session_create/3`, `trace:function/4` with `call_count`) give exact per-function counts. Useful as a function-level oracle, but they can't tell clauses or lines apart.

Conclusion: usable to check counting at points where both tools place counters. It can't detect the missing-region bugs because it shares the placement code.

### AST-level oracle: works and is independent of compiler placement

`verification/oracle/ast_oracle.exs`. Re-parses the source with `Code.string_to_quoted!(columns: true, literal_encoder: &{:ok, {:__block__, &2, [&1]}})`, which gives literals a position (the information the compiler loses in README 2.1). It inserts an ETS counter keyed `{line, column}` at the start of every statement, `do`/`else` body, `->` clause body, right operand of `||`/`&&`/`and`/`or`, and pipeline stage (the stage counter fires after its input is evaluated, so a stage that is never entered stays 0). Guards and patterns are left alone. Then it removes the literal wrappers and compiles the result.

Limits: region rules are mine (arguments and nested sub-expressions aren't regions yet). It is itself an instrumentation, so P1 must also hold for it (the generative run checks that). It works from source, so it sees macro call sites, not macro expansions. It doesn't use the compiler's line metadata, so its bugs are unlikely to be the same as the compiler-side tool's bugs. It's an oracle for "where should counters be and how often should they fire" at source level.

The new tool must solve the same problem the oracle solves with `literal_encoder`: the compiler never sees literal positions. Its region positions have to come from the enclosing `do:`/`else:` keyword or `->` metadata, which the parser keeps.

## 5. Differential testing against cover (technique 3)

Encode expected differences as a strict list: each entry is a line (or region) with the reason, and the run fails both on an unlisted difference and on a listed line that no longer differs. That's the "strict xfail" rule, so fixing a bug forces the list to shrink. PoC: `verification/golden/known_cover.exs`, used by `golden.exs`.

During the transition the comparison should be at line level (cover can't do better): a line's expected value is its first region's count, a line without regions expects no counter. Cover sums every counter on a line for `:calls` (`merge_dup_lines`, cover.erl:2780), so exact counts are only comparable on lines where both sides have one counter. After the native tool replaces cover, the differential target becomes the previous release of the native tool, and the list records intentional changes between versions.

## 6. Golden fixtures (technique 4)

Format (`verification/golden/fixture.ex`): a trailing comment on the line where a region starts.

```elixir
if x do # cov: 2
  do_this() # cov: 2
else
  :default # cov: 0
end
x || other() # cov: 1 0
```

- `# cov: N` is the number of times the region starting on that line ran.
- Several regions on one line are listed in column order (`# cov: 1 0`).
- A line without an annotation must have no region.
- A driver module in the same file (`FixtureCalls.run/0`) makes the calls. Its lines aren't checked.

Possible extensions, not built: `# cov: 1@5 0@10` for explicit columns, `# branch: 1/2` for branch totals, `# cov: -` to assert a line is deliberately not instrumented (for example compile-time-only code, README 2.4).

Runner `golden.exs` output (run `/Users/ericmj/code/elixir/bin/elixir golden.exs` from `verification/golden/`): the oracle matches all 23 annotated lines exactly. Cover differs on 9 lines, all listed with their README section: 2.1 literal branches (lines 10, 30, 45/48), 2.2 single-clause `with/else` (41), 2.5 pipelines (22 to 25). Line 34 (`x || other()`) agrees at line level although cover can't show that `other()` didn't run (2.6). The run exits 0 with "every cover difference is listed".

## 7. Generative and mutation testing (technique 5)

### Generative PoC

`verification/generative/gen.exs`. Plain `:rand` (no StreamData, so no shrinking; the runner prints the smallest failing program per class instead). It generates bodies of 1 to 2 statements of depth 1 to 4 from `if` (with and without `else`), 3-clause `case`, `||`, `&&`, pipelines through `id/1` and a guarded `check/1` that raises for non-integers, and `Enum.map` with an `fn`. It prints them with `Macro.to_string/1` so layouts vary, and runs each on 15 input pairs. Per program it compares the plain build, the AST-oracle build and the cover build.

Results (500 programs, seed 2, 5.9 s wall; 300 programs, seed 1, 3.7 s):

| Class | seed 2 lines | Meaning |
|---|---|---|
| P1 semantics | 0 | plain, oracle and cover results agree on every input |
| p2_false_positive | 60 | oracle has regions on the line, none ran, cover counts > 0 |
| p4_false_negative | 13 | an oracle region on the line ran, cover counts 0 |
| info_missing_counter | 486 | oracle region ran, cover has no counter (2.1, 2.5 style) |
| info_counter_without_region | 167 | cover counter where the oracle defines no region (arguments) |
| info_count_differs | 90 | one oracle region, cover's line sum differs |

The two "p" classes reduce to two cover problems that aren't on the README list. Minimal reproduction: `verification/generative/minimal_repro.ex`, with `M.g(1); M.g(2); M.h(1)` under `:cover.compile_beam/1`. Result: `[{3, 0}, {4, 2}, {5, 2}, {9, 1}, {13, 1}, {16, 2}]` (line, calls).

- False negative on an `if` line. In `g/1`, `if x do x end && id(x)` spans lines 3 to 5. The statement's counter goes on line 5 (the `&&` operator's line), and the only counter on line 3 belongs to the implicit `else: nil` branch. Line 3 reports 0 calls although the `if` ran twice.
- False positive on an operator line. In `h/1`, `if ... end || id(x)` ends on line 13. The `||` itself is counted on line 13, so line 13 shows 1 call although `id(x)` never ran (the left side is always truthy).

The generator gives the native tool a ready harness: swap cover for the new counters and the side table, and compare per region instead of per line, which removes the noisy "info" classes. Next steps: StreamData generators with shrinking, more constructs (`with`, `cond`, `try/rescue/after`, `receive` with timeouts, guards with `when` on multiple lines, macros with `location: :keep`, comprehensions, default arguments, multi-clause anonymous functions), and running inputs in spawned processes to check that counters from other processes are counted.

### Mutation testing (evaluation only)

Mutate the instrumentation pass, not the program: drop one counter, move a counter after its expression instead of before, swap two indices, reuse one index for two regions, key a region to its parent's line, skip a clause kind. Each mutant is a plausible implementation bug, and suites 1 to 4 should kill all of them. Survivors show what the fixtures and generators don't cover. It's easiest once the pass exists as an Elixir module with one function per region kind, so mutants can be applied as small patches or flags. For OTP cover today, the same mutations could be applied to the `sys_coverage:cover_transform/2` output (the `instrument.exs` pipeline already has the forms in hand), but that only tests the test suite against cover.

## 8. Report verification (technique 6)

Neither `lynx` nor `w3m` was installed. I installed **lynx 2.9.3 with `brew install lynx`** (`/opt/homebrew/bin/lynx`). Nothing else was installed.

`verification/report/check_report.exs` runs inside a project after `mix test --cover --export-coverage default`. It imports the coverdata, cover-compiles the beams, and for each module checks:

1. every HTML table row (`<tr class="hit|miss">`, `id="L<n>"`, `<td class="hits">`) against `:cover.analyse(mod, :calls, :line)` summed per line: no class means no counter, `miss` means 0 (rendered as `:-(`), `hit` means the count
2. the `lynx -dump -nolist -width=300` text: every covered line renders as `<line>  <count>  <source>` with the raw count, and the number of `:-(` markers equals the number of missed lines

On a copy of the covx project (6 modules), both checks pass. Changing one count in `Elixir.Covx.Sample.html` from 1 to 2 made both fail: `{Covx.Sample, :html, 38, {"hit", "2"}, 1}` and `{Covx.Sample, :text_counts, [{38, [text: 2, data: 1]}]}`.

The text rendering is fragile: cover renders the miss marker in `<pre style="display: inline;">`, which lynx shows as a block, so a missed line's source text ends up on a separate line outside the table layout. Text assertions should be kept to what a reader needs (counts next to line numbers, miss markers, totals). Structure should be checked on the parsed HTML, and the generator should emit stable class names. The same two-layer approach applies to LCOV (parse `DA:`/`BRDA:` records and compare with raw data).

## 9. Rerunning

```console
# Lynx (from the Lynx copy, after `lake --dir Lean build Lynx Lynx.Runner` and `mix compile`)
export PATH=/Users/ericmj/code/elixir/bin:$PATH
elixir /Users/ericmj/code/coverage-research/verification/lynx/equivalence/instrument.exs
mix run /Users/ericmj/code/coverage-research/verification/lynx/equivalence/verify.exs
LYNX_DEBUG=lean LYNX_CACHE=0 mix run /Users/ericmj/code/coverage-research/verification/lynx/merge_laws.exs

# debugger oracle
cd /Users/ericmj/code/coverage-research/verification/debugger && /Users/ericmj/code/elixir/bin/elixir --erl "+D" oracle.exs

# golden fixtures + differential against cover
cd /Users/ericmj/code/coverage-research/verification/golden && /Users/ericmj/code/elixir/bin/elixir golden.exs

# generative
cd /Users/ericmj/code/coverage-research/verification/generative && /Users/ericmj/code/elixir/bin/elixir gen.exs 500 2 2>/dev/null

# report check (inside a project, after mix test --cover --export-coverage default)
MIX_ENV=test mix run /Users/ericmj/code/coverage-research/verification/report/check_report.exs
```

`instrument.exs` and `verify.exs` write `ebin/` and `lean_out/` next to themselves, and `oracle.exs` writes `_beam/`. They were deleted after the runs above.
