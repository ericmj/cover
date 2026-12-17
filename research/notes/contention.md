# Native coverage counters under concurrency

Question: does `cover` on the JIT (native `line_counters`) slow down code that runs on many schedulers at once because every scheduler increments the same counter memory, and how much does that cost on real workloads?

Answer: yes. The slowdown comes from all cores doing atomic adds on the same cache line. With the same instruction on separate memory (one module copy per process) the cost stays at 1.18x at 18 processes, against 118x on shared memory. Hardware counters show 98.7% of cycles stalled in the backend in the shared case. Relaxed atomics (`ldadd`, `stadd`) contend exactly as much as the `ldaddal` the JIT emits, so only per-scheduler (or per-core) storage fixes it. A plain byte store (`line` mode) doesn't contend.

On real workloads the cost depends on how CPU-bound and how concurrent the instrumented code is. With 18 processes: Jason decode+encode 14.9x, hex_solver resolution 1.61x, Bandit under HTTP load 1.01x (no measurable cost). With 1 process: 1.06x and 1.07x. The three test suites in `performance.md` (decimal, hex_solver, ecto) showed 0.97x to 1.03x.

## Environment

- Machine: Apple M5 Max, 6 Super + 12 Performance cores (18 schedulers by default), 128-byte cache lines (`hw.cachelinesize`), 128 GB, macOS 27.0.1 (Darwin 27.0.0).
- Erlang/OTP 29.2, erts 17.1.3, JIT, mise install `/Users/ericmj/.local/share/mise/installs/erlang/29.2`.
- Elixir 1.21.0-dev (6f635d4), the build in `/Users/ericmj/code/elixir/bin`.
- hex_solver `ae3c0b1f6e669eb1eb9da4da1025051fdac04d8c` (MIX_ENV=test), bandit `76301e30dba3121cb7dc432b346152c34bf116ec` (MIX_ENV=prod, Jason 1.4.5 from hex_solver's deps, thousand_island 1.5.0, plug 1.19.2), cloned and compiled in the scratchpad by `bench/contention/setup.sh`, deps copied from the local checkouts.
- Hardware counters: `xctrace` 27.3 from `/Applications/Xcode.app` (already installed), "CPU Counters" template, default Guided / "CPU Bottlenecks" configuration. No root needed. The template can't be switched to specific PMU events from the command line, so only the four bottleneck categories are available.
- Results: `bench/contention/results/run1/` (raw CSVs, `summary.md`, `load.txt`, `ps.txt`, `env.txt`). Reproduce with `bench/contention/setup.sh` then `bench/contention/run_all.sh` (about 30 minutes plus load waits).

## Machine load

The machine wasn't idle. `run_all.sh` waited for the 1-minute load average to drop below 3 before each batch, with a 1,200 s budget for the whole run. It waited 720 s before the first batch (which started at 2.94) and used the rest before round 2; every later batch ran without waiting.

| batch | start (UTC) | load average 1 / 5 / 15 min |
|---|---|---|
| micro round 1 | 14:03:59 | 2.94 / 5.20 / 5.88 |
| micro round 2 | 14:14:21 | 5.66 / 7.51 / 7.55 |
| micro round 3 | 14:16:30 | 21.25 / 12.25 / 9.37 |
| hwc | 14:18:31 | 23.97 / 15.34 / 10.91 |
| jason rounds 1, 2, 3 | 14:22:14, 14:22:55, 14:23:30 | 10.73, 11.51, 13.40 (1 min) |
| hex_solver rounds 1, 2, 3 | 14:24:06, 14:26:01, 14:27:48 | 16.55, 34.78, 28.06 |
| bandit rounds 1, 2, 3 | 14:29:34, 14:30:51, 14:32:09 | 29.34, 24.99, 25.53 |
| atomics (C) | 14:34:40 | 8.69 / 19.12 / 17.76 |

After the first batch these load averages mostly measure the benchmark itself: every batch runs up to 18 busy schedulers, and the 1-minute average carries the previous batch. `ps.txt` has the top CPU users every 30 s (46 samples, 14:11 to 14:34). The largest processes that weren't the benchmark were 1Password (up to 2.7 cores in some samples), fseventsd (about 1 core, 14:11 to 14:14), xctrace (the hardware-counter recording itself, up to 2.7 cores), and a `rebar3` from another session (1.0 to 1.7 cores at 14:24 to 14:25, during jason round 3 and hex_solver round 1). No OTP build (cc, clang, make) showed up in any sample above 50%. So the noise in the tables is real but small next to the effects: every ratio discussed below is outside the min-max range of its baseline.

## 1. Microbenchmark

### Method

`bench/contention/micro.erl`. Kernel `hot_native.erl`: a tail-recursive loop calling a two-clause function, 3 executable lines per iteration (lines 12, 13 and 16 or 18). A 64-line `pad/1` makes each module's coverage array larger than several cache lines. Each process runs `run(5_000_000, 0)`, so 15M probes per process. One batch spawns N processes, releases them together and measures wall time until the last finishes. Per VM: one warm-up batch and 5 measured batches per (layout, N). One VM per mode per round, modes interleaved, 3 rounds: 15 samples per cell.

Modes:

- `none`: compiled without `line_coverage`.
- `line`: compiled with `line_coverage`, loaded after `code:set_coverage_mode(line)` (JIT emits `strb`).
- `line_counters`: same, loaded in `line_counters` (JIT emits `ldaddal`, [arm/instr_common.cpp:3201](/Users/ericmj/code/otp/erts/emulator/beam/jit/arm/instr_common.cpp:3201)). Same instruction `cover` gets through `force_line_counters`.
- `cnt_wc`: `hot_cnt.erl`, the same kernel with `counters:add(C, I, 1)` at the same 3 places, `C` passed as an argument (no lookup), `counters:new(5, [write_concurrency])`.
- `cnt_atomics`: same with `counters:new(5, [])`.

Layouts:

- `shared`: all processes run `hot_native_1` (one coverage array) or use one counters reference.
- `copies`: process K runs its own copy `hot_native_K` (its own coverage array, loaded separately) or its own counters reference. Same machine code, separate memory. This is the control.

Sanity: after each `line_counters` VM, `code:get_coverage(line, hot_native_1)` for line 13 was exactly 1,140,000,000, the number of iterations run on that module. Shared counters in `cnt_*` were exactly 990,000,000.

### Results

ms per batch, median (min-max) of 15, ratio = median / median of `none` with the same layout and N.

shared:

| N | none | line | line_counters | cnt_wc | cnt_atomics |
|---|---|---|---|---|---|
| 1 | 9.0 (7.8-10.5) | 9.3 (8.6-11.5) 1.04x | 12.2 (12.0-14.0) 1.36x | 91.5 (89.7-171.7) 10.20x | 103.1 (101.2-109.9) 11.50x |
| 2 | 10.1 (8.5-13.5) | 12.3 (11.1-13.7) 1.22x | 220.1 (115.2-244.1) 21.85x | 95.8 (91.2-109.4) 9.51x | 757.8 (702.5-959.3) 75.23x |
| 4 | 10.1 (8.2-10.8) | 11.1 (10.2-19.6) 1.09x | 499.2 (428.0-534.9) 49.19x | 98.6 (95.3-139.7) 9.72x | 1677.6 (1642.7-1873.5) 165.33x |
| 8 | 11.6 (10.3-12.4) | 13.5 (11.6-19.2) 1.16x | 1057.9 (955.8-1186.2) 91.42x | 159.3 (129.6-173.8) 13.77x | 4147.4 (3712.0-4614.4) 358.40x |
| 18 | 16.4 (12.8-18.5) | 17.0 (15.4-30.3) 1.04x | 1934.6 (1914.9-2103.6) 117.83x | 267.2 (170.3-296.5) 16.27x | 8198.9 (7064.0-9865.9) 499.39x |

copies:

| N | none | line | line_counters | cnt_wc | cnt_atomics |
|---|---|---|---|---|---|
| 1 | 10.4 (8.8-34.4) | 8.6 (8.3-11.5) 0.83x | 12.1 (11.8-12.5) 1.16x | 96.8 (88.4-108.8) 9.27x | 102.8 (100.0-114.1) 9.84x |
| 2 | 10.4 (9.5-15.7) | 11.2 (9.6-12.3) 1.08x | 12.6 (12.5-13.0) 1.22x | 100.7 (91.4-113.0) 9.71x | 109.2 (104.2-159.8) 10.52x |
| 4 | 10.9 (9.3-12.0) | 11.2 (9.8-12.0) 1.03x | 12.7 (12.5-13.6) 1.17x | 101.3 (94.3-108.3) 9.33x | 141.2 (117.5-150.3) 13.00x |
| 8 | 12.0 (11.1-13.2) | 12.5 (11.1-13.8) 1.04x | 14.9 (14.4-17.5) 1.24x | 126.5 (110.8-143.0) 10.55x | 193.9 (149.1-307.0) 16.17x |
| 18 | 14.2 (12.7-15.9) | 14.2 (13.6-24.9) 1.00x | 16.8 (15.9-22.2) 1.18x | 153.7 (134.8-178.9) 10.79x | 366.8 (343.3-374.9) 25.74x |

Reading:

- `line_counters` shared vs copies at 18 processes: 1,935 ms vs 16.8 ms, same instruction, only the memory differs. With shared counters the batch time grows linearly with N (220, 499, 1,058, 1,935 ms for 2, 4, 8, 18): the increments are serialised. 18 × 15M = 270M increments in 1.935 s is 140M increments/s for the whole machine, about 7 ns each.
- With separate arrays `line_counters` costs 1.16x to 1.24x at every N: that's the uncontended cost of the instruction in this tight loop.
- `line` (byte store) doesn't contend: 1.04x to 1.22x shared, 0.83x to 1.08x copies.
- `cnt_atomics` contends like native counters and is slower overall (499x at 18). `cnt_wc` costs about 10x at N=1 (the `counters:add/3` call, not the add) and grows to 16x shared vs 11x copies at 18. The remaining shared/copies gap (267 vs 154 ms) is consistent with the write_concurrency layout putting one 64-byte block per scheduler: `ERTS_CACHE_LINE_SIZE` defaults to 64 ([configure.ac:313](/Users/ericmj/code/otp/erts/configure.ac:313), [erl_bif_counters.c:50](/Users/ericmj/code/otp/erts/emulator/beam/erl_bif_counters.c:50)), so on 128-byte lines two schedulers share a line. Inferred from source; I didn't check which value this OTP build was configured with.
- `cnt_atomics` copies still grows to 25.7x at 18: each process's `counters:new(5, [])` is a 40-byte atomics array, and separate small arrays can sit on the same cache line. This control is weaker than the native one.

### Hardware counters

`bench/contention/hwc.sh`: one VM running only 18 processes × 3 batches of 2M iterations, recorded with `xctrace record --template 'CPU Counters'`, then the `CounterMetricByThread` table exported and summarised by `hwc.py` (duration-weighted share of cycles per category across all threads of the VM, including boot). One recording per configuration.

| mode | layout | thread time | useful | processing bottleneck | delivery bottleneck | discarded |
|---|---|---|---|---|---|---|
| none | shared | 1,029 ms | 39.5% | 12.3% | 37.2% | 11.0% |
| none | copies | 1,011 ms | 39.4% | 12.8% | 35.9% | 11.9% |
| line | shared | 1,132 ms | 41.7% | 16.1% | 31.1% | 11.1% |
| line | copies | 1,116 ms | 41.7% | 11.9% | 35.8% | 10.6% |
| line_counters | shared | 80,668 ms | 0.6% | 98.7% | 0.5% | 0.2% |
| line_counters | copies | 1,151 ms | 44.8% | 12.6% | 31.6% | 11.0% |
| cnt_wc | shared | 6,195 ms | 53.8% | 37.2% | 6.6% | 2.4% |
| cnt_wc | copies | 4,193 ms | 81.4% | 5.3% | 9.7% | 3.7% |
| cnt_atomics | shared | 161,770 ms | 1.9% | 94.3% | 0.4% | 3.5% |
| cnt_atomics | copies | 6,120 ms | 49.9% | 37.0% | 5.9% | 7.1% |

"Processing bottleneck" is Apple's category for cycles where instructions wait in the backend (memory, atomics). With shared native counters the schedulers spend 70x more thread time and 98.7% of their cycles there; with copies the profile is the same as without coverage. The category mapping (`[Useful, Processing, Delivery, Discarded]`) is read from the table definition in the trace's table of contents (`areaGraphSepcIndexTometricIndex`), not from documentation.

### The probe instruction outside the VM

`bench/contention/atomics.c`: T threads each run 10M probes on one shared 8-byte counter or on their own counter 128 bytes apart, with 0 or 10 dependent multiply-adds between probes. ns per probe per thread (wall time / 10M), median of 3 invocations.

10 multiply-adds between probes (about 9 ns of work per probe):

| layout | instruction | 1 | 2 | 4 | 8 | 18 threads |
|---|---|---|---|---|---|---|
| shared | none | 9.03 | 9.45 | 9.60 | 9.59 | 11.73 |
| shared | strb | 9.01 | 9.38 | 9.47 | 9.58 | 10.41 |
| shared | stadd | 9.04 | 11.22 | 22.93 | 50.29 | 98.94 |
| shared | ldadd | 9.14 | 11.19 | 23.11 | 50.17 | 99.59 |
| shared | ldaddal | 9.07 | 11.16 | 22.98 | 50.60 | 99.09 |
| own | ldaddal | 9.05 | 9.32 | 9.53 | 9.62 | 10.47 |

With 0 multiply-adds the shared atomic rows are the same at 2 or more threads (10.5, 22.8, 50, 100 ns) and 1.6 ns at 1 thread; `strb` shared stays at 0.7 to 0.8 ns. Full table in `results/run1/summary.md`.

At 18 threads one shared line sustains one atomic add every 5.5 ns for the whole machine (18 threads × 1 add per 99 ns), whatever the instruction: dropping acquire/release (`ldadd`) or the return value (`stadd`, which some ARM cores can execute in the cache) changes nothing on this CPU. So changing the instruction the JIT emits doesn't fix it; the counters have to be on different cache lines per core. A plain byte store to a shared line costs nothing measurable here, which is why `line` mode doesn't contend.

## 2. Real workloads

Common method: `bench/contention/cov_mode.exs` instruments the project's modules in one of four modes before the workload starts:

- `none`.
- `cover`: `:cover.compile_beam/1` on every module of the app, what `mix test --cover` does. Asserted `code:get_coverage_mode(M) == line_counters` for every module.
- `line`: the module's abstract code compiled with `line_coverage` and loaded in `line` mode (modules with no executable lines load in `none`). Same executable lines as `cover`: checked for Jason, 669 lines in both, none only in one.
- `cover_counters`: `:cover` with `has_native_coverage/0` patched to `false` and `local_only`, so probes are `counters:add(Cref, I, 1)` with a literal `write_concurrency` reference (what `cover` does without the JIT). Asserted no native counters remain. Included as the only existing per-scheduler counter implementation; its cost includes a remote call per probe, so it is an upper bound for what native per-scheduler counters would cost.

Each mode prints the number of executable lines that ran: identical across the three coverage modes (Jason 81, hex_solver 711, Bandit 242), so all modes executed the same instrumented code. 3 rounds, modes interleaved within a round, fresh VM per mode. Ratios are median / median of `none` with the same N.

### Jason

`jason_load.exs`, run in the hex_solver checkout (Jason 1.4.5 is its test dependency). Instrumented: Jason's 27 modules, as when Jason's own suite runs with coverage. Input: the first 300 packages (by name) of hex_solver's `test/fixtures/registry.json` re-encoded, 213,142 bytes. Each of N processes does 50 × `Jason.decode!/1 |> Jason.encode!/1`. ms until the last process finishes, median (min-max) of 9 (3 rounds × 3 reps).

| N | none | cover | line | cover_counters |
|---|---|---|---|---|
| 1 | 135 (124-157) | 143 (138-158) 1.06x | 151 (137-157) 1.12x | 513 (475-540) 3.80x |
| 8 | 185 (176-225) | 1933 (1880-2753) 10.43x | 213 (191-234) 1.15x | 777 (719-876) 4.20x |
| 18 | 240 (216-345) | 3572 (3396-5151) 14.87x | 284 (257-315) 1.18x | 1076 (933-1121) 4.48x |

Throughput at 18 processes: 900 documents (192 MB) in 240 ms without coverage, 3,572 ms with `cover`.

### hex_solver

`hex_solver_load.exs`, MIX_ENV=test. Instrumented: the 35 modules of the hex_solver app (lib plus test/support, as Mix would cover-compile them). Each of N processes loads the whole registry from `registry.json` into its process dictionary with the test suite's `HexSolver.Registry.Process` (calls `HexSolver.Requirement.to_constraint!/1` for every dependency of every release), then resolves the same 3,000 real Hex releases (the integration test's input, `:rand` seeded so the list is fixed) with `HexSolver.Solver.run/4`. Both phases timed separately, ms until the last process finishes, median (min-max) of 9.

Resolution:

| N | none | cover | line | cover_counters |
|---|---|---|---|---|
| 1 | 604 (585-724) | 645 (605-698) 1.07x | 615 (587-778) 1.02x | 829 (781-855) 1.37x |
| 8 | 801 (721-923) | 1234 (1173-1317) 1.54x | 795 (736-847) 0.99x | 1044 (1015-1089) 1.30x |
| 18 | 1053 (955-1393) | 1696 (1685-1825) 1.61x | 1014 (912-1101) 0.96x | 1389 (1281-2035) 1.32x |

Registry load:

| N | none | cover | line | cover_counters |
|---|---|---|---|---|
| 1 | 994 (966-1153) | 1036 (972-1106) 1.04x | 996 (953-1124) 1.00x | 1150 (1085-1219) 1.16x |
| 8 | 1368 (1286-1517) | 1913 (1835-2022) 1.40x | 1408 (1302-1445) 1.03x | 1528 (1505-1688) 1.12x |
| 18 | 1979 (1626-2441) | 2648 (2528-2729) 1.34x | 1834 (1725-1936) 0.93x | 1940 (1828-2931) 0.98x |

### Bandit

`bandit_server.exs` + `loadgen.erl`, driven by `bandit_run.sh`. Server: MIX_ENV=prod, `+S 12`, Bandit's 77 modules instrumented (as when Bandit's own suite runs with coverage), a plug returning a 17-byte JSON body. Client: a separate VM with `+S 6`, 256 keep-alive HTTP/1.1 connections on loopback, each sending `GET /` and reading the whole response before the next request. 3 s warm-up, then 3 windows of 5 s per server start. Requests/s, median (min-max) of 9 windows.

| mode | req/s | vs none |
|---|---|---|
| none | 129,548 (122,702-132,345) | 1.00x |
| cover | 131,311 (124,806-132,501) | 1.01x |
| line | 130,258 (123,806-131,063) | 1.01x |
| cover_counters | 130,882 (124,602-132,555) | 1.01x |

No measurable difference. During a smoke test with the same settings, `ps` showed the server VM at about 7.2 cores of 12 and the client at 3.5 of 6, and moving schedulers between them (server 8, client 10) changed throughput by about 4% (124,800 to 129,500 req/s, medians of 2 windows). Neither VM was saturated, so the limit is most likely the loopback TCP path rather than Bandit's code (inferred, not profiled), and 242 covered lines per request at about 130k requests/s don't reach the contention rate of the CPU-bound workloads.

## Conclusions

1. **Mechanism confirmed.** Native `line_counters` costs 1.2x in a tight loop when each process has its own counter memory and 118x at 18 processes when they share it; the hardware counters put 98.7% of cycles in backend stalls in the shared case only. Outside the VM, one cache line takes one atomic add per about 5.5 ns for the whole machine regardless of memory ordering or the instruction form.
2. **Real workloads.** The cost scales with how much CPU time many processes spend in the same instrumented functions: Jason at 18 processes 14.9x (10.4x at 8), hex_solver 1.61x (1.54x at 8), Bandit over loopback HTTP 1.01x. The test suites in `performance.md` were 0.97x to 1.03x. With 1 process `cover` costs 1.04x to 1.07x on these workloads.
3. **Who hits it.** Code under `cover` where many processes run the same CPU-bound functions at once for a while: parallel property tests or benchmarks over a parser, encoder or solver, `Task.async_stream` over CPU work, load tests run with coverage. Typical test suites with short, varied tests and I/O-bound servers don't.
4. **Fix shape.** Changing `ldaddal` to a relaxed or store-only atomic doesn't help on this CPU. Counters need per-scheduler (or per-core) storage, padded to the real cache line (128 bytes on Apple Silicon; write_concurrency `counters` assume 64 by default), summed on read. Memory: `line_counters` uses 8 bytes per executable-line entry; ecto had 8,437 native entries (`performance.md`), 67 KB, about 1.3 MB with 19 copies. The `copies` layout shows the expected cost: 1.16x to 1.24x in the tight loop at any N.
5. **Without an OTP change**, `line` mode avoids the contention (0.83x to 1.22x in the microbenchmark, 1.18x Jason and 0.96x hex_solver at 18 processes) but has no hit counts. `counters` with write_concurrency avoids most of it but costs 3.8x on Jason at 1 process because of the call per probe.

## Limitations

- Not an idle machine (see Machine load). Effects measured here are far outside the spread, but small ratios (under about 1.1x) shouldn't be read as precise.
- One CPU (Apple M5 Max, ARM64 with LSE). The x86 JIT emits `lock inc` ([x86/instr_common.cpp:3349](/Users/ericmj/code/otp/erts/emulator/beam/jit/x86/instr_common.cpp:3349)), which also needs exclusive ownership of the line, so the same effect is expected there, but it wasn't measured.
- The README's earlier figure of 2.4x for `line` mode at 18 processes (Decimal microbenchmark, `performance.md`) didn't reproduce in these kernels (1.04x microbenchmark, 1.18x Jason). Not investigated.
- `cover_counters` isn't a model of native per-scheduler counters (it adds a remote call per probe). The `copies` layout in the microbenchmark is the closer model; no real workload was run with per-scheduler native counters because they don't exist.
- Hardware counters: only Apple's four bottleneck categories, one recording per configuration, and the recording includes VM boot.
- Bandit's numbers measure Bandit under a loopback load generator on the same machine; a network-bound or more CPU-heavy plug would sit somewhere between Bandit and Jason.
