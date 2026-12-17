# Coverage counts lost when a module is reloaded

Question: what's the best way to stop losing coverage counts when a module is reloaded while `cover` (or a future Elixir coverage tool) collects coverage with OTP's native counters? Extends README 2.9, 3.2 item 4, 4.1 ("Limits"), 9.3, 9.4 and 9.6 item 3, and `notes/runtime.md` R3 and R13.

Sources:

- ERTS: OTP checkout `/Users/ericmj/code/otp` at `cca4e72` (master, 30.0-rc0). The coverage code in `erts/emulator/beam/jit/asm_load.c` and `erts/emulator/beam/erl_bif_coverage.c` is the code 29.2 runs (see `notes/primitives-and-prior-art.md`).
- `cover`, `code`, `code_server`: installed OTP 29.2, `/Users/ericmj/.local/share/mise/installs/erlang/29.2/lib/tools-4.2.3/src/cover.erl` (cited as `cover.erl`), `.../lib/kernel-11.0.5/src/code.erl` and `.../code_server.erl`.
- meck 1.2.1 (`/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/scratchpad/runtime/rt/deps/meck/src/`, identical to tag v1.2.1: https://github.com/eproxus/meck/blob/v1.2.1/src/meck_proc.erl).
- Mimic v2.5.0: https://github.com/edgurgel/mimic/blob/v2.5.0/lib/mimic/module.ex and https://github.com/edgurgel/mimic/blob/v2.5.0/lib/mimic/cover.ex.
- Threads, read in full with `gh`: https://github.com/erlang/otp/issues/8661, https://github.com/erlang/otp/pull/8742, https://github.com/erlang/otp/pull/8691, https://github.com/eproxus/meck/issues/248, and the native coverage PR https://github.com/erlang/otp/pull/7856 (its description says nothing about reloads).

Experiments ran on OTP 29.2 with the JIT (`code:coverage_support()` is `true`), aarch64 macOS, in `/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/scratchpad/reload/`. Every script uses the same test module `m.erl` (`f/0`; `start_loop/0`, which spawns a process that sits in a local-recursive `loop/0`; `call/1`, which sends that process a message and waits for the reply). Line numbers in results refer to `m.erl`: line 5 is `f/0`'s body, lines 15, 17, 18 and 24 are only run by the loop process, and lines 11 and 12 (`call/1`) run in the caller. Logs are next to the scripts (`*.log`). "Verified" means reproduced by one of these scripts. "From source" means read in code and not reproduced.

## 1. What happens today

### 1.1 Where native counters live

- The loader allocates one counter array per loaded instance of a module, in `beam_load_prepare_emit` (`asm_load.c:77-135`). Its size is the number of line-table slots (`stp->beam.lines.instruction_count`), and it starts zeroed (`asm_load.c:118-120`). For `line_counters` it also allocates `loc_index_to_cover_id` (`asm_load.c:124-132`). A module compiled with `force_line_counters` always gets `line_counters` (`asm_load.c:83-84`).
- The array is indexed by line-table slot, not by cover id (`asm_load.c:699-710`). The JIT bakes the array's absolute address into the machine code: `mov_imm(TMP1, address)` then `ldaddal` on ARM (`jit/arm/instr_common.cpp:3201-3215`), `lock inc` on x86 (`jit/x86/instr_common.cpp:3349-3355`). So the counter array a piece of code increments is fixed when the code is generated, during `prepare_loading`, before `finish_loading`.
- Ownership moves to the code header (`asm_load.c:1004-1009`, and `asm_load.c:1272-1277` in `beam_load_finalize_code`). The fields are in `BeamCodeHeader` (`beam_code.h:99-103`), one header per instance (`module.h:29-53`: `curr` and `old`).

### 1.2 Reading and resetting

`code:get_coverage/2` and `code:reset_coverage/1` only look at `modp->curr.code_hdr` (`erl_bif_coverage.c:418-426` and `:456-462`). They raise `badarg` if there's no current code, and `cover_id_line` raises `badarg` unless the current code is in `line_counters` mode (`erl_bif_coverage.c:362-367`). No call reads old code's counters.

### 1.3 What a reload does

- `erts_finish_loading` calls `beam_make_current_old` (`beam_load.c:255-262`), which moves the current instance to `old` and fails with `not_purged` if there's old code already (`beam_bif_load.c:2459-2473`). The new instance comes with its own zeroed array.
- `code:load_binary/3` loads with `Purge = true` (`code.erl:667-680`): the code server hard-purges existing old code first (`code_server.erl:324-329`, `do_purge/1` at `code_server.erl:1202`), killing processes that run it. `code:load_file/1` doesn't purge and returns `{error, not_purged}` if there's old code. Verified (`exp_loader.erl`, steps 8 and 9).
- Old code keeps running in processes that were in it (local calls stay in the same instance) and keeps incrementing its own array. Nothing can read that array, and the purge frees it: `erts_internal:purge_module/2` (`beam_bif_load.c:2281`) calls `beam_load_purge_aux` (`asm_load.c:1282-1294`).
- `code:delete/1` makes current code old, so `get_coverage` raises `badarg` until something is loaded again. Loading an uninstrumented beam gives mode `none` and `badarg` for both `line` and `cover_id_line`. Verified (`exp_loader.erl` steps 10 and 11).

Verified on raw loads with no `cover` (`exp_loader.erl`, `loader_exp.log`): `m` compiled with `[line_coverage, force_line_counters]`, `f/0` called 3 times, the loop process `P` sent 2 calls. After `code:load_binary` of the same binary, `module_info(md5)` was unchanged and every counter of the new instance read 0. `P` was still in old code (`erlang:check_process_code/2` true). Five more calls to `P` left lines 17, 18 and 24 at 0 in the new instance; those increments went to the old array. `code:soft_purge/1` returned `false`, `code:purge/1` killed `P`.

### 1.4 What `cover` does in native mode

- Cover-compiling adds `force_line_counters` (`cover.erl:2164`) and loads with `code:load_binary(Module, cover_compiled, Binary)` (`cover.erl:2168`). The binary is deterministic: recompiling the same beam gave an identical binary (`exp_cover.erl recompile_same`).
- Every collection (`analyse`, `export`, `reset`, `flush`) goes through `move_counters/2` (`cover.erl:2323`). `native_move/1` reads `code:get_coverage(cover_id_line, Mod)` and then calls `code:reset_coverage/1` (`cover.erl:2374-2400`), so counts move into cover's ETS collection table, which doesn't depend on the loaded code. A reload therefore loses only what accumulated since the last collection. Verified: with an `analyse` before the reload, the pre-reload counts survived (`cover_exp.log`, `native same_binary`); without one, they were lost (`cover_exp_nocollect.log`).
- Since https://github.com/erlang/otp/pull/8742, a failed `get_coverage` logs "Failed to collect coverage information. Has it been reloaded or unloaded?" and counts 0 (`cover.erl:2376-2383`, `:2402-2415`).
- Cover-compiling a module again clears its data on purpose: `do_compile_beam1` starts with `do_clear(Module)` (`cover.erl:2109-2111`, `do_clear` at `:3016`). That holds in both modes.
- Once `code:which(Mod)` isn't `cover_compiled`, `analyse/2`, `export/2` and `modules/0` treat the module as not compiled and drop its data (`is_loaded/2` at `cover.erl:1964-1972`, `not_loaded/3` at `:3027`, `get_compiled_still_loaded/2` at `:2010-2033`). Verified in both modes (`plain_load` rows below). `export/1` with no module still writes it (README 3.2 item 4, `notes/runtime.md` R3).
- In counters mode the counters are a `counters` ref in `persistent_term` under `{cover, Mod}`, or a literal in local-only mode (`cover.erl:2233-2251`, `patch_code/3` at `:2253`). The ref doesn't belong to any code instance, so it survives reloads and old code keeps adding to it.

### 1.5 What meck does with a cover-compiled module (1.2.1)

On `meck:new(Mod, Opts)` (`meck_proc:init/1`, `meck_proc.erl:241`):

1. `get_cover_state/1` (`meck_proc.erl:480`) starts `cover`, then calls `cover:is_compiled(Mod)`. If that returns `{file, File}`, `meck_cover:dump_coverdata/1` (`meck_cover.erl:51`) runs `cover:export(Path, Mod)`, which collects and resets the native counters and writes `Mod.<ospid>.coverdata` to the current directory.
2. `backup_original/4` (`meck_proc.erl:432`) takes the object code with `code:get_object_code(Mod)` (`meck_code.erl:60`), which reads the beam on the code path, not the cover-compiled code. It renames the module to `Mod_meck_original`, compiles it and loads it. If `Mod` was cover-compiled, it then cover-compiles `Mod_meck_original` through `cover:compile_beams/1`, a private function. To call it, `alter_cover/0` (`meck_cover.erl:73`) recompiles the `cover` module with extra exports and reloads it.
3. The mock is compiled and loaded with `code:load_binary/3` (`meck_proc.erl:262-263`, `meck_code.erl:112`). The cover-compiled instance becomes old code.

On `meck:unload(Mod)` (`terminate/2`, `meck_proc.erl:383`):

1. `export_original_cover/2` (`meck_proc.erl:697`) exports `Mod_meck_original`'s counts and renames them to `Mod`.
2. `cleanup/1` (`meck_proc.erl:717`) purges and deletes `Mod` and `Mod_meck_original`. That frees the old cover-compiled instance's counters and kills processes still in it. Then it calls `cover:reset(Mod_meck_original)`.
3. `restore_original/4` (`meck_proc.erl:659`) cover-compiles `Mod` again from `File`, which clears its cover data (1.4), then imports both files. If `Mod` wasn't cover-compiled, it does nothing, and `terminate/2` calls `code:ensure_loaded(Mod)`, which loads the beam from the code path (`meck_proc.erl:389-395`).

So on the main `cover` node, meck already takes a snapshot before replacing the module and restores it afterwards. It does this by calling cover's API, two of the functions being private.

Mimic (v2.5.0) does the same. `Mimic.Module.replace!/2` (https://github.com/edgurgel/mimic/blob/v2.5.0/lib/mimic/module.ex#L21) checks `:cover.is_compiled/1` and exports the coverdata. The original runs under the name `Mod.Mimic.Original.Module` and is cover-compiled through the same private-function workaround (https://github.com/edgurgel/mimic/blob/v2.5.0/lib/mimic/cover.ex#L18). After the suite, `clear_module_and_import_coverdata!/3` (https://github.com/edgurgel/mimic/blob/v2.5.0/lib/mimic/cover.ex#L31) cover-compiles the module again and imports the files. `Mimic.copy/1` replaces the module on first use and restores it only after the whole suite (https://github.com/edgurgel/mimic/blob/v2.5.0/lib/mimic.ex#L410). Without cover, `clear!/1` purges and deletes the module, and the next call loads it from disk again.

### 1.6 What erlang/otp#8661 was

https://github.com/erlang/otp/issues/8661 (MongooseIM, OTP 27): `cover:export/1` never returned. In the thread, arcusfelis traced it to `code:get_coverage(cover_id_line, mongoose_tcp_listener)` raising `badarg` on a node where the module had been mocked with meck, inside a process cover had spawned, so the caller waited forever. He says it happens when cover runs in distributed mode (`cover:start([Node1, ...])`), that meck "was not correctly restoring the modules in `meck:unload/1`" there, and that running cover `local_only` on each node and importing manually avoids it. https://github.com/eproxus/meck/issues/248 has the meck side and no fix. https://github.com/erlang/otp/pull/8691 (spawn_link) was replaced by https://github.com/erlang/otp/pull/8742 (merged into `maint` 2024-08-28). Björn Gustavsson's description: "Because the current API for `cover` has no good way to report this kind of error, we will fix the issue by logging the failed call using the `logger` module and otherwise ignore the failure. That implies that there will be no coverage information for modules that have been reloaded. That is compatible with the behavior of `cover` prior to Erlang/OTP 27." The issue is still open. arcusfelis's last comment: the best way for meck to support multi-node mocking with cover is "an explicit PR to OTP with missing functionality", because "remote cover nodes not exposing any API to load a mocked version just make stuff worse".

The mechanism, verified with `exp_dist.erl` (`dist_exp.log`): on a node started with `cover:start([N])`, `cover:is_compiled(m)` returns `{error, not_main_node}` and prints `WARNING: remote cover_server received` (the catch-all clause of `remote_process_loop/1`, `cover.erl:1487-1547`). meck takes that as "not cover-compiled" (`meck_proc.erl:482`), so it takes no snapshot, and on unload `code:ensure_loaded/1` loads the plain beam. Afterwards the peer runs uninstrumented `m`, which the main node still lists as compiled there. Result: in native mode the 3 calls made before the mock read as 0, with the warning from PR 8742. In counters mode (OTP 29.2's `cover.erl` with `has_native_coverage()` returning `false`) those 3 calls survived. In both modes the 2 calls after unload aren't counted, because the code isn't instrumented any more.

So the 8661 report has two separate losses: counts accumulated before the mock (lost only in native mode) and everything after unload (lost in both modes, because the plain beam was reloaded). Keeping counters across reloads would fix the first and not the second. Björn's "compatible with the behavior prior to OTP 27" isn't quite what the counters-mode run shows: pre-OTP-27 `cover` used counters mode, which keeps the pre-mock counts (inferred from the counters-mode run on 29.2's code, not run on OTP 26).

## 2. Which scenarios lose data

Results from `exp_cover.erl` (`cover_exp.log`, `cover_exp_nocollect.log`), `exp_meck.erl` (`meck_exp.log`), `exp_dist.erl` (`dist_exp.log`) and `exp_aot.erl` (`aot_meck.log`). "Counters mode" is OTP 29.2's `cover.erl` with `has_native_coverage()` returning `false`, built with `debug_info` into `scratchpad/reload/cover_counters/` so meck's `alter_cover/0` picks it up. "Old code" means the loop process `P`, which keeps running the replaced instance.

| scenario | native mode | counters mode |
|---|---|---|
| `code:load_binary` of the same cover-compiled binary, no collection before it | all counts since the last collection lost (f: 1 instead of 4; loop lines 0 instead of 7) | nothing lost (f 4, loop lines 7) |
| same, with an `analyse` before it | counts up to the `analyse` kept; 5 old-code calls by `P` lost (loop lines stay at 2) | nothing lost |
| `cover:compile_beam` of the same beam again | cover resets by design; `P`'s 5 old-code calls not counted | cover resets by design; `P`'s 5 calls counted (same layout) |
| `cover:compile_beam` of a different version (v2 adds a line to `f/0`) while `P` runs v1 | cover resets; `P`'s calls not counted | `P`'s 5 calls each added to v2 lines 13, 16, 18 and 21 instead of 16, 18, 19 and 25; line 21 (`stop -> ok`, never run) reads 5. Old code indexes the new layout's counters through `persistent_term:get({cover, m})` |
| uninstrumented `m` loaded over it (`Code.compile_string` redefinition, hot upgrade to a plain beam) | `analyse` and `export/2` return `{error, {not_cover_compiled, m}}`; `modules()` is `[]` | same; the `persistent_term` counters still hold the pre-reload counts, and only `export/1` writes them (`notes/runtime.md` R3) |
| meck `new`/`expect`/`unload` with passthrough, local node | everything kept except `P`'s 5 calls in old code; `P` killed by meck's purge | identical: `P`'s calls lost too, because restoring cover-compiles again and `do_clear` drops them |
| meck on a peer node of distributed cover (erlang/otp#8661) | pre-mock 3 calls lost, post-unload 2 not counted, warning logged | pre-mock 3 calls kept, post-unload 2 not counted |
| ahead-of-time instrumented beam (`+line_coverage +force_line_counters` on disk, no `cover`), meck `new`/`unload` | all counts lost: `m` comes back from disk with the same MD5 and zeroed counters (f had 3, reads 0); passthrough calls are counted under `m_meck_original` (which also gets `line_counters`) and freed by the purge | n/a |

Elixir: `Code.compile_string/2` redefinition under `mix test --cover` is `notes/runtime.md` R3. The module disappears from the summary and HTML in both modes, and a native-mode export has zeros. Elixir loads through `code:load_binary/3` (`/Users/ericmj/code/elixir/lib/elixir/src/elixir_module.erl:238`).

Who hits each in practice:

- Erlang users of distributed `cover` who mock with meck on a peer node (MongooseIM, erlang/otp#8661). The trigger is `meck:new/2` plus `meck:unload/1` run on a node other than the cover main node.
- `mix test --cover` and `rebar3 cover` users whose tests redefine a project module (`Code.compile_string/2`, `Code.require_file/2`, `Module.create/3` on an existing name) or load another version of it. The module is dropped from the report in both modes, so native counters aren't what decides the outcome here.
- Tests where a process keeps running a module while meck or Mimic replaces it, for example a `GenServer` started in `setup_all` from a mocked module. Its counts after the replacement are lost in both modes under meck.
- Direct reloads of the identical instrumented binary: no caller found in OTP, meck, Mimic or Mix.
- A future Elixir tool that builds instrumented beams ahead of time and uses native counters: every `meck:new`/`meck:unload` of a project module, and Mimic's replacement of a module on first use, wipe that module's counts since the last read. meck and Mimic only take their snapshot when `:cover.is_compiled/1` says yes, which it won't for a tool that isn't `cover`. Verified for meck (`exp_aot.erl`). For Mimic, from source.

## 3. Candidate solutions

### (a) The loader moves counters to the new instance when the code is identical

Change: in `beam_load_prepare_emit` (`asm_load.c:97-135`), if the current instance of the module has the same MD5 (`stp->beam.checksum`, known at prepare time) and the same coverage mode, reuse its counts. Two variants. Copying values in `erts_finish_loading` (`beam_load.c:255-262`) is simple, but increments that old code makes after the copy are lost. Sharing the array would also keep old-code increments, but the address is baked into the code at prepare time (1.1), so the array needs a reference count: it can't be freed by a purge (`asm_load.c:1282`) while another instance still uses it, and the old instance can be purged between prepare and finish.

Fixes: a direct reload of the identical binary, and with sharing, old-code processes of that binary.

Doesn't fix: anything that loads different code in between. meck and Mimic always do (mock, then a purge, then the original again; verified), so (a) doesn't fix the AOT case in section 2. It also doesn't fix different versions or uninstrumented reloads.

Acceptability: the change is small, but nobody has been found who does direct identical reloads under coverage, so it has no user to justify it. Not recommended.

### (b) The runtime keeps counters in a per-module object that outlives instances

Change: the counter block is keyed by `{Module, MD5, coverage mode}` and owned by the module table entry, or by a separate table, instead of the code header. The loader adopts a matching block at prepare time (`asm_load.c:97-135`) and the purge releases it instead of freeing it (`asm_load.c:1282-1294`, `beam_bif_load.c:2281`). Old and current instances with the same MD5 increment one block. Also needed: a reference count for the prepare/purge race (same as (a)), a lifetime policy (keep only the last block per module, or keep blocks until a new call such as `code:release_coverage/1`), and a decision on what `get_coverage/2` returns when the current code is uninstrumented but a block is retained (today `badarg`, `erl_bif_coverage.c:362-367`). Probably a new BIF or argument to read a retained block. ERTS tests, documentation in `code.erl`.

Fixes: identical reloads; mock-then-restore (A, then M, then A again from disk, the AOT row in section 2), because A's block survives the purge; old-code processes running identical code. With a read call, the counts accumulated before an uninstrumented reload (the 8661 pre-mock counts) could be read too.

Doesn't fix: executions after uninstrumented code is loaded (8661's post-unload calls, `Code.compile_string` without instrumentation); counts of a different version (they stay in that version's block, and the tool has to map them with that version's layout); attribution of meck's `Mod_meck_original` or Mimic's `Mod.Mimic.Original.Module` calls to `Mod`.

Compatibility: counters that survive a purge are a behaviour change. Today `cover` relies on "new instance starts at zero" only through `do_clear` on recompile, and that also clears ETS, so `cover` would still work. Memory: one `Uint` per line-table slot per retained module, for instrumented modules only.

Acceptability: low to medium. Native coverage puts counters in the code header on purpose (https://github.com/erlang/otp/pull/7856), and the OTP team's answer to the only reported case was to log and drop data (https://github.com/erlang/otp/pull/8742). Today's `cover` users would gain almost nothing: on the main node meck and Mimic already take snapshots, recompiling resets by design, and 8661's main loss is uninstrumented code, which (b) doesn't fix. The only clear beneficiary is an ahead-of-time instrumented tool that doesn't exist yet, and the reviewers would ask why it can't use (c) or (e).

### (c) Take a snapshot before the reload

(c1) A hook in the code server or loader that lets a coverage tool read counters before the current instance becomes old. New mechanism in `code_server.erl` (around `handle_call({load_module, ...})`, `code_server.erl:324`). It doesn't see `erlang:load_module/2` or `erlang:finish_loading/1` called directly, doesn't help old-code processes, and adds a callback on every load for every user. It's unlikely to be accepted, and (c2) covers the same cases.

(c2) A public snapshot call that whoever replaces a module calls first. For `cover` this already exists and works on the main node: `cover:export/2` collects and resets the native counters (1.4), and meck and Mimic use it (1.5). What's missing:

- On remote `cover` nodes, `cover:is_compiled/1` returns `{error, not_main_node}`, so meck does nothing (1.6). A meck-side fix using only exported `cover` functions works: on the peer, `Main = cover:get_main_node()` (exported, `cover.erl:199`, `:1144`), then on `Main`: `cover:is_compiled(m)`, `cover:export(F, m)` before the mock (this collects the peer's counters into the main node's table), and after `meck:unload`, `cover:export(F2, m)`, `cover:compile_beam(Beam)` (reloads instrumented code on every node) and `cover:import(F2)`. Verified with `exp_dist_fix.erl` (`dist_fix_exp.log`): `f/0` read 5 for 3 calls before the mock, 1 mocked call and 2 after, and the peer ended with `code:which(m) =:= cover_compiled`. Limits: `compile_beam` reloads `m` on every cover node; passthrough calls on the peer aren't counted unless `Mod_meck_original` is cover-compiled there too, which goes through `compile_beams/1`, the private function; the cover data files must be on a file system the main node can read.
- For a future Elixir tool, the same protocol needs a public call such as `snapshot(module)`, which reads and resets the native counters into storage the tool owns, keyed by `{module, md5}`. Callers:
  - Elixir's own redefinition path. The `:defmodule` compiler tracer event fires before the new code is loaded (`elixir_module.erl:155` traces, `:238` loads), so a package can take the snapshot from a tracer. A tool in the standard library could do it directly in `elixir_module`.
  - meck and Mimic, at the point where they call `cover:export` today (`meck_proc.erl:484`, https://github.com/edgurgel/mimic/blob/v2.5.0/lib/mimic/module.ex#L25-L29), plus a mapping of `Mod_meck_original` and `Mod.Mimic.Original.Module` to `Mod`, which they already do for cover by renaming terms in the coverdata file.

Fixes: everything (b) fixes except old-code processes, with no OTP change and no cost per probe.

Doesn't fix: increments between the snapshot and the load (not measured; meck's `cover:export` at `meck:new` has the same window today); old-code processes; replacements by code nobody told the tool about (a direct `:code.load_binary/3` in a test).

Acceptability: the `cover` part needs no OTP change (meck PR). The Elixir part needs a small hook in meck and Mimic, which already have cover-specific code paths, so the change follows a pattern they accept.

### (d) Fix only in meck

meck already restores cover-compiled modules on the main node, and the counts survive (verified, section 2, both modes). The only losses there are old-code processes, which meck itself kills in `cleanup/1`. For 8661, the meck-only fix is the remote-node sequence under (c2) (verified). It uses only exported `cover` functions, although they reload the module on all nodes. A cleaner version needs `cover` to accept `is_compiled`/`export`/recompile requests from remote nodes, or a call that reloads the cover-compiled binary on one node (`load_compiled/2` exists internally, `cover.erl:1489`, `:1743`). That's the "missing functionality" arcusfelis asks for in 8661. It's a `cover` change, not a loader change, and it follows `cover`'s existing design.

meck can't keep counts for a non-`cover` tool without that tool's API, so for Elixir (d) is the same as (c2).

### (e) The coverage tool uses its own counters (README 9.3)

Each probe becomes `:counters.add(:persistent_term.get(key), id, 1)`. The counters aren't tied to any code instance, so identical reloads, mock-then-restore from disk and old-code processes are all kept, with no OTP change and no cooperation from mocking libraries. Verified for `cover`'s counters mode (section 2: same-binary reload, and old code after recompiling the same beam).

Doesn't fix: uninstrumented reloads (same as everything else).

New problem found: if the key is the module alone, old code of a different version writes into the new version's counters by id, which attributes counts to the wrong lines. Verified: line 21 (`stop -> ok`, never executed) read 5 (section 2, `new_version`). The key has to include a layout id that the compiler embeds as a literal (it can't be the MD5, which depends on the literals), and the tool has to keep each layout's id-to-line map.

Cost (README 9.3, median of 10 test runs, machine not idle): decimal 1.12x, hex_solver 1.43x, ecto 1.01x, against 1.00 to 1.01x for native. Mixing native and own counters per probe (README 9.3) doesn't help here, because the native probes still lose their counts on reload.

## 4. Recommendation

Use (c2): native counters, plus an explicit snapshot that whoever replaces a module calls first. Don't propose a loader change to OTP (9.6 item 3) now.

- For `cover` and erlang/otp#8661: fix it in meck. On a non-main node, detect cover through `cover:get_main_node/0`, take the snapshot on the main node before mocking, and after unload cover-compile again and import (verified sequence in (c2)). If that's too heavy, the `cover` change is to accept those requests from remote nodes, or to add a call that reloads one module's cover-compiled code on one node. Either way no ERTS change, and it fixes both losses in 8661 (pre-mock counts and the uninstrumented code after unload). (a) and (b) fix neither the uninstrumented code nor the hang's cause.
- For an Elixir tool on native counters: a public snapshot/export call, called from a `:defmodule` tracer (or `elixir_module` in the standard library) and from meck and Mimic, with their renamed-original modules mapped back. That's the protocol meck and Mimic already run for `cover`. Remaining losses: old-code processes, and the time between the snapshot and the load.

Runner-up: (b), counters kept per `{Module, MD5}` by the runtime. It's the only fix that also keeps counts from old-code processes and needs no cooperation, but it needs changes in `asm_load.c` (allocation at 97-135, purge at 1282-1294), `beam_bif_load.c:2281`, `erl_bif_coverage.c` and a lifetime policy. It has no current OTP user, and the OTP team chose to drop data in PR 8742. Worth raising on erlang/otp#8661 only if a tool on native counters with (c2) in place shows real losses from old-code processes. (e) is the fallback that works with no one else's changes, at 1.01x to 1.43x per test run, and needs layout-keyed counters to avoid the misattribution in section 2.

## 5. Corrections to the README

- 9.4 and 9.6 item 3 present 8661 as "native counters belong to the loaded instance". On the main node, meck plus native `cover` keeps all counts (verified). 8661 happens on peer nodes, where meck can't see that a module is cover-compiled and reloads the plain beam, so instrumentation is lost after unload in both modes. Keeping counters across reloads would only restore the pre-mock counts.
- 2.9 ("from source, not tested") is now tested: section 2 above.
- 9.3 says counters "keyed by module in `persistent_term` survive a reload of the same instrumented beam". True, but with a different version and old code still running, keying by module alone attributes counts to the wrong lines (section 2).

## Experiment files

All in `/private/tmp/claude-501/-Users-ericmj-code-elixir/e6bad038-0c92-4f9a-ad19-ff4c71085398/scratchpad/reload/`, run with `/Users/ericmj/.local/share/mise/installs/erlang/29.2/bin/erl`:

- `m.erl` (also `v1/m.erl`, `v1/m.beam`), `v2/m.erl` (one extra line in `f/0`), `aot/m.beam` (`+debug_info +line_coverage +force_line_counters`).
- `exp_loader.erl`: raw loader behaviour, no `cover` (`erl -noshell -eval 'exp_loader:main(), halt().'`). Log `loader_exp.log`.
- `exp_cover.erl`: `erl -noshell -run exp_cover main native|counters same_binary|recompile_same|new_version|plain_load [nocollect]`. Logs `cover_exp.log`, `cover_exp_nocollect.log`.
- `exp_meck.erl`: meck on the local node, `-run exp_meck main native|counters`. Log `meck_exp.log`.
- `exp_dist.erl`: the 8661 mechanism with a peer, `erl -sname x -noshell -run exp_dist main native|counters`. Log `dist_exp.log`.
- `exp_dist_fix.erl`: the meck-side sequence for remote nodes, `erl -sname x -noshell -eval 'exp_dist_fix:main().'`. Log `dist_fix_exp.log`.
- `exp_aot.erl`: meck with an ahead-of-time instrumented beam and no `cover`. Log `aot_meck.log`.
- `meck_ebin/`: meck 1.2.1 compiled from the `rt` project's deps. `cover_counters/`: 29.2 `cover.erl` with `has_native_coverage()` returning `false`, built with `debug_info`.
