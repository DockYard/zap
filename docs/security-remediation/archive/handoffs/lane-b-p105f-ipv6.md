# Lane B handoff: p105f-ipv6 (P1-05-F leaf: IPv6 endpoint word totality)

- Program: P1-05-F ("Closed and total safe-source-to-native primitive boundary"), next_steps item (1), the Lane B share.
- Branch: `lane-b-p105f-ipv6`, based on fbb41980. Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-abef04b8ea4aee0f7
- Commits:
  - b6bec2bb `test(socket): red — IPv6 endpoint word accessors must refuse out-of-domain indices (P1-05-F)`
  - 888c41ca `fix(socket): IPv6 endpoint word leaves are total over the i64 index domain (P1-05-F)`
- Files: src/runtime.zig, src/runtime/concurrency/abi.zig, src/runtime/concurrency/socket_io.zig, test/socket_endpoint_v6_word_test.zap (new). No spine files, no lib/ change, no build.zig change.

## Defect (pre-fix)

The Zap-facing leaves `:zig.SocketRuntime.endpoint_v6_word(handle_bits, kind, word_index :: i64)` and `:zig.SocketRuntime.recv_peer_v6_word(word_index :: i64)` take an `i64` word index, so their declared Zap domain is every `i64`. The only lib callers (`Socket.Address.of_handle` in lib/socket/address.zap and `Socket.Datagram.recv_peer_address` in lib/socket/datagram.zap) pass 0..3, but nothing stops another index. Before the fix, every leaf narrowed the index before checking it:
- gate-ON: `runtime.zig` `@intCast(word_index)` i64 -> i32 into the C ABI, then `abi.zig` `@intCast(word_index)` i32 -> usize into `endpointV6Word`;
- gate-OFF: `runtime.zig` `@intCast(word_index)` i64 -> usize;
- `socket_io.endpointV6Word(endpoint, word_index: usize)` then indexed `endpoint.v6[word_index * 4 ..+3]` of a `[16]u8` with no bound check of its own.

## Fix

- `socket_io.endpointV6Word(endpoint, word_index: i64)` now takes the caller's original `i64` and checks it once, before any narrowing, with `std.math.cast(u2, word_index) orelse return -1`. It handles the whole `i64` domain: 0..3 read the address (the `u2` keeps `base + 3 <= 15` by type), and every other index returns `-1`. This is the ONE validation point. I searched for a shared helper first; the existing helper is `std.math.cast`, which the P0-03 checked-narrowing code also uses. The runtime.zig `checked*` helpers panic and are private to other seams, so they don't fit.
- The C ABI `zap_socket_endpoint_v6_word` / `zap_socket_recv_peer_v6_word` `word_index` parameter is widened from i32 to i64, on both the `runtime.zig` extern declaration and the `abi.zig` export. The gate-ON wrapper now forwards the index as received, and the gate-OFF wrapper passes it straight to `endpointV6Word`. No leaf narrows the index anywhere.
- Error contract: an out-of-domain index returns the existing `-1` "no IPv6 word" sentinel, which the Zap decoders already treat as not-IPv6 (`Socket.Address.of_handle` / `Socket.Datagram.recv_peer_address`). The leaf just refuses. Lib policy is unchanged and needed no change, because lib only asks for words 0..3.

## Red evidence (at b6bec2bb, zap built from that commit)

Zest suite `test/socket_endpoint_v6_word_test.zap`: 16 tests. It covers both accessors over live ::1 endpoints, with indices 0..3 (sanity) and -1, 4, i32 min, i32 max, 2^32+3, i64 min, i64 max.

Command, one per (gate, mode). The -D flags MUST come before the path; see the gotcha below:
`HOME=$W/tmp/lane-home XDG_CACHE_HOME=$W/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=/Users/bcardarella/projects/zig/lib ZAP_LIB_DIR=$W/lib timeout 1200 $W/tmp/lane-install/bin/zap test -Doptimize=<mode> -Druntime-concurrency=<on|off> test/socket_endpoint_v6_word_test.zap`

All 8 runs exit=1. The first in-domain test passes, then the suite dies on the first out-of-domain index:
- on/Debug, on/ReleaseSafe: `panic: integer does not fit in destination type` at abi.zig:4338 `@intCast(word_index)` (index -1).
- on/ReleaseFast, on/ReleaseSmall: `** (bus_error)` at socket_io.zig:1811 (`endpoint.v6[base]`, a wild read for index -1).
- off/Debug, off/ReleaseSafe: `** (index_error) integer index out of bounds` in runtime.zig `SocketRuntime.endpoint_v6_word` (index -1).
- off/ReleaseFast, off/ReleaseSmall: tests "index -1" and "index 4" FAIL (wrong value returned, not -1), then `** (segmentation_fault)` at socket_io.zig:1811 on the i32 minimum.
- Wrong-word probe (a scratch test, not committed, ReleaseFast): gate-ON `endpoint_v6_word(4) = 0` (read past the 16-byte address), `endpoint_v6_word(2^32+3) = 1` (truncated onto word 3 and returned its value), and the same for `recv_peer_v6_word`. Exit 0, so the wrong words went through silently. Gate-OFF: `endpoint_v6_word(4) = 0`, then a bus error on 2^32+3.

Unit test (socket_io.zig, `socket_io: endpointV6Word takes the whole i64 index domain, ...`):
`zig build test-kernel -Dtest-filter='endpointV6Word takes the whole i64' <lane -D flags>` -> compile error `expected type 'usize', found 'i64'` (socket_io.zig:5678) in both the Debug and the ReleaseFast test builds. The usize parameter cannot express the declared domain.

## Green evidence (at 888c41ca, zap rebuilt)

- Zest suite, same command, all 8 (gate x mode) combinations, on/off x Debug/ReleaseSafe/ReleaseFast/ReleaseSmall: exit=0, `16 tests, 0 failures`, `22 assertions, 0 failures` in each.
- `zig build test-kernel -Dtest-filter='endpoint' <flags> --summary all`: 5/5 pass in Debug + 5/5 in ReleaseFast (10/10).
- `zig build test-kernel -Dtest-filter='socket' <flags> --summary all`: 111 pass, 1 skip, in each of Debug and ReleaseFast (222/224, 2 skipped). The skip is the Linux-only `socket_io: decodeUnixPath reconstructs a Linux abstract name with the @ prefix`. runtime.zig has no socket unit tests.

## Socket-related Zap suites (at 888c41ca, -Doptimize=Debug, flags before the path)

Selection: every test/ suite that mentions local_address / peer_address / ip6 / endpoint / Socket.Address.

| gate | suite | result |
|---|---|---|
| on | test/socket_endpoint_v6_word_test.zap (new) | 16 tests, 0 failures |
| on | test/socket_address_test.zap | 14 / 0 |
| on | test/socket_datagram_test.zap | 9 / 0 |
| on | test/socket_recv_arena_test.zap | 2 / 0 |
| on | test/socket_stream_test.zap | exit 134, pre-existing (see below) |
| on | test/socket_test.zap | 10 / 0 |
| on | test/socket_xfold_uaf_test.zap | 3 / 0 |
| on | test/tls_test.zap | exit 1, pre-existing |
| on | test/concurrency/socket_datagram_test.zap | 10 / 0 |
| on | test/concurrency/socket_handoff_test.zap | 1 / 0 |
| on | test/concurrency/socket_server_protocol_test.zap | 2 / 0 |
| on | test/concurrency/socket_server_test.zap | 9 / 0 |
| on | test/concurrency/socket_stream_test.zap | exit 134, pre-existing |
| on | test/concurrency/socket_test.zap | 12 / 0 |
| on | test/concurrency/tls_identity_test.zap | exit 1, pre-existing |
| on | test/concurrency/tls_server_test.zap | 4 / 0 |
| on | manifest: test/concurrency/socket_stream_protocol_test (+fixtures) | exit 1, pre-existing |
| on | manifest: test/concurrency/socket_use_test (+fixtures) | exit 1, pre-existing |
| off | test/socket_address_test.zap | 14 / 0 |
| off | test/socket_datagram_test.zap | 9 / 0 |
| off | test/socket_recv_arena_test.zap | 2 / 0 |
| off | test/socket_stream_test.zap | exit 134, pre-existing |
| off | test/socket_test.zap | 10 / 0 |
| off | test/socket_xfold_uaf_test.zap | 3 / 0 |
| off | test/tls_test.zap | exit 1, pre-existing |

Every suite that compiles passes (17 of 25 runs, 0 test failures). The 8 non-green runs all fail at COMPILE time, in compiler-generated code, with diagnostics that never mention the changed functions:
- socket_stream_test (both gates) and concurrency/socket_stream_test: fork `Sema.resolveInst` null unwrap through `resolveType -> zirFunc -> resolveStructLayout`. The ledger already catalogues this for socket_stream_test as pre-existing (owners CD-03 / CD-20).
- tls_test and concurrency/tls_identity_test: `ProtocolBoxVTableHeader` vs `ErrorVTable_for_ArgumentError` mismatch, plus missing `Kernel.abort_recoverable_raise__0`. Ledger: tls_test is pre-existing, owned by P0-01 / CD-16.
- the manifest suites socket_use_test and socket_stream_protocol_test: `ProtocolBoxVTableHeader` vs `Socket_StreamVTable_for_*` mismatch (CD-16 family; socket_stream_protocol_test also reports missing impl members `close__1` / `recv__3` / `send__3`).
- Baseline check: zap built from fbb41980 runtime sources reproduces the SAME failure for concurrency/tls_identity_test (exit 1, same two errors, same struct ordinal 37117), concurrency/socket_stream_test (exit 134, same Sema panic), and the manifest suites socket_use_test (exit 1, same error, same ordinal 37777) and socket_stream_protocol_test (exit 1, same 5 compilation errors). So none of these comes from this change.

## New defects / findings

1. **`kind` narrowed before validation in the endpoint leaves (same P1-05-F totality class, not fixed: outside the briefed item).** src/runtime.zig `SocketRuntime.endpoint` / `endpoint_v6_word` / `endpoint_port` / `endpoint_scope` / `endpoint_unix_path` (gate-ON paths around lines 8684, 8707, 8727, 8744, 8766 at 888c41ca) do `@intCast(kind)` from the Zap `i64` to the ABI's `i32`. If |kind| >= 2^31 this traps in Debug/ReleaseSafe and is UB in ReleaseFast/ReleaseSmall. For example kind = 2^32 truncates to 0 and reads the LOCAL endpoint, while gate-OFF compares `kind == 0` as i64 and reads the PEER, so the two gates disagree. Fix in the same shape: widen the ABI `kind` to i64 (abi.zig exports + `ownedEndpoint`), and keep the `kind == 0` test on the unnarrowed value.
2. **Gotcha in lane-common's suite command:** `zap test test/<suite>.zap -Doptimize=Debug` forwards every argument AFTER the path to the test binary (src/main.zig `cmdTestScript` parses build overrides only from `args[0..test_arg_index]`). So `-Doptimize=` and `-Druntime-concurrency=` written after the path are silently ignored. The run uses the single-file defaults (Debug, gate ON), and the script cache key does not change, which shows as `[script-cache hit]` across "different" modes. Put the -D flags before the path. Other lanes' per-mode evidence gathered with the documented command may all be gate-ON Debug.
3. Observation, not investigated: in single-file `zap test`, a test that panics or faults aborted the whole run (exit 1, no supervisor summary), even though Phase B isolation is documented as on by default (`ZAP_ZEST_NO_ISOLATE` unset).

## Next step

- Orchestrator: land b6bec2bb + 888c41ca and record P1-05-F item (1) Lane B share as done for `word_index`. The `kind` narrowing (finding 1) is the remaining Lane B leaf-totality gap in the same accessor family, and it needs its own item.
- Lane C (registry) / Lane A (spine) shares of P1-05-F are unaffected.
