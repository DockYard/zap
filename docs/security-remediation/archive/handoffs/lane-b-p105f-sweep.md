# Lane B handoff: p105f-sweep (P1-05-F (1c): option_code, how, gate-OFF stale endpoint handle, of_handle docs)

- Program: P1-05-F (closed and total safe-source-to-native primitive boundary), next step (1c).
- Branch: `lane-b-p105f-sweep`, based on 76ad500a (`security/remediation-wave-4-p0-07-pattern-identity` tip; the harness worktree started on main 5669fd28, which lacks the campaign work, so the branch was reset to 76ad500a before any commit). Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-a52a878d553214db4
- Commits:
  - 99535857 `test(socket): red — option code, shutdown direction and stale endpoint handle must be total and gate-agreed (P1-05-F)`
  - ecf08a4e `fix(socket): option code and shutdown direction are total over i64; endpoint leaves agree on a stale handle (P1-05-F)`
- Files: src/runtime.zig, src/runtime/concurrency/abi.zig, src/runtime/concurrency/socket_io.zig, lib/socket.zap, lib/socket/address.zap, lib/socket/datagram.zap, test/socket_leaf_domain_test.zap (new). No spine files, no build.zig. Edits in runtime.zig/abi.zig are confined to the socket option / shutdown / endpoint regions.

## What changed

1. `option_code` (set_option / get_option). Gate-OFF already passed the i64 to `socket_io.optionFromCode(code: i64)`; gate-ON did `@intCast(option_code)` i64 -> i32 into the C ABI first. The C ABI now takes i64 on both externs (runtime.zig) and both exports (abi.zig); both `@intCast`s are gone. `optionFromCode` is the single check of the full value for both gates (existing helper, reused; its doc no longer claims codes are "compiler-trusted", since `Socket.get_option` is public and takes any i64). Out-of-range rule, from the existing docs: `set_option` -> `invalid_argument` (13, `:einval`), `get_option` -> `-1` ("could not be read"). Ownership is still checked first in both gates.
2. `how` (shutdown). Narrowed in BOTH gates, and `shutdownFd(fd, how: i32)` folded every value other than 0/1 onto `both`. `shutdownFd` now takes i64 and is the single check for both gates: 0 read, 1 write, 2 both, anything else returns `.invalid_argument` and shuts nothing down. The C ABI extern/export are i64; both `@intCast`s are gone. Rule chosen to match the option-code refusal and the documented domain (`Socket.shutdown` maps only `:read`/`:write`/`:both` to 0/1/2). `lib/socket.zap` `Socket.shutdown` still maps an unknown direction atom to 2 (`_ -> 2`); not changed (outside the leaf; see findings).
3. Gate-OFF stale endpoint handle. The five gate-OFF endpoint leaves (endpoint, endpoint_v6_word, endpoint_port, endpoint_scope, endpoint_unix_path) used the panicking `gateOffFd`; gate-ON `ownedEndpoint` answers a not-owned handle with null -> `-1` / empty path -> `:unavailable`. New private `SocketRuntime.gateOffOwnedEndpoint(handle_bits, kind) ?SocketEndpoint` (the gate-OFF twin of `ownedEndpoint`, built on the existing `gateOffDomain().fd(...)` + `socket_io.endpointOfKind`) serves all five; each returns exactly what its gate-ON export returns on null. `gateOffFd` itself is unchanged (its other callers are panic-by-contract in both gates).
4. Docs. `Socket.Address.of_handle`, its private `of_unix_handle`, and `Socket.address_of` say every non-zero `which` selects the peer and a not-owned handle is `:unavailable`. Because (3) changes documented behaviour, the "Panics on a stale handle" sentences on `Socket.local_address` / `peer_address` / `peer_port` and `Socket.Datagram.local_address` / `local_port` / `peer_address` now say `:unavailable` (port 0), and the `Socket` / `Socket.Datagram` struct docs name the endpoint reads as the exception to "a stale handle panics loudly". Heredoc rules followed.

## Red evidence (zap built at 99535857's tree: 76ad500a runtime + the new tests)

Command (flags before the path):
`HOME=$W/tmp/lane-home XDG_CACHE_HOME=$W/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=/Users/bcardarella/projects/zig/lib ZAP_LIB_DIR=$W/lib timeout 2400 $W/tmp/lane-install/bin/zap test -Doptimize=<mode> -Druntime-concurrency=<on|off> test/socket_leaf_domain_test.zap`

- on/Debug: exit 1, `** (index_error) integer index out of bounds` in `SocketRuntime.get_option` (the `@intCast(option_code)`), from `Socket.get_option` at code 2^32.
- on/ReleaseFast: exit 1, `25 tests, 9 failures` (33 assertions, 11 failures): get_option 2^32 and i64 extremes (truncated onto nodelay, read 0); set_option 2^32 and i64 extremes (applied to nodelay); all six shutdown refusal tests (-1, 3, 2^32+1, 2^31, below i32 min, i64 extremes all shut something down). The stale-handle tests pass gate-ON.
- off/Debug: exit 1, 13 passes, 1 F (shutdown -1/3 folded to both), then `** (index_error)` in `SocketRuntime.shutdown` at 2^32+1 (the gate-OFF `@intCast(how)`).
- off/ReleaseFast: exit 1, 5 shutdown failures, then `** (runtime_error) zap: Socket operation on a closed or stale Socket handle` in `SocketRuntime.gateOffFd` from `Socket.Address.of_handle` (stale local endpoint).
- Unit test `socket_io: shutdownFd takes the whole i64 direction domain ...`: `zig build test-kernel -Dtest-filter='shutdownFd' <lane flags>` -> compile error `expected type 'i32', found 'i64'` (socket_io.zig:5740) in both the Debug and ReleaseFast test builds.

## Green evidence (at ecf08a4e, zap rebuilt)

- test/socket_leaf_domain_test.zap: on/off x Debug/ReleaseFast, all exit 0, `25 tests, 0 failures` (33 assertions).
- Leak check: `-Dmemory=Memory.Tracking` Debug, gate-OFF and gate-ON: both `25 tests, 0 failures`, no leak report.
- `zig build test-kernel -Dtest-filter='socket' <lane flags> --summary all`: `113 pass, 1 skip (114 total)` in both the Debug and ReleaseFast runs.
- `zig build test-kernel -Dtest-filter='endpoint' <lane flags> --summary all`: `6 pass (6 total)` x 2 (12/12).
- Socket Zest suites (flags before the path): see the table.

| suite | on/Debug | on/ReleaseFast | off/Debug | off/ReleaseFast |
|---|---|---|---|---|
| socket_leaf_domain_test (new) | 25 / 0 | 25 / 0 | 25 / 0 | 25 / 0 |
| socket_test | 10 / 0 | 10 / 0 | 10 / 0 | 10 / 0 |
| socket_address_test | 14 / 0 | 14 / 0 | 14 / 0 | 14 / 0 |
| socket_endpoint_v6_word_test | 16 / 0 | 16 / 0 | 16 / 0 | 16 / 0 |
| socket_datagram_test | 9 / 0 | 9 / 0 | 9 / 0 | 9 / 0 |
| socket_endpoint_kind_test | 15 / 0 | 15 / 0 | 15 / 0 | 15 / 0 |
| concurrency/socket_test (gate-ON suite) | 12 / 0 | 12 / 0 | n/a | n/a |
| concurrency/socket_server_test (gate-ON suite) | 9 / 0 | 9 / 0 | n/a | n/a |

No log shows a `[script-cache hit]`, and the red runs differ by gate and mode, so the `-D` flags took effect.

## New defects / findings

1. **One-off kernel-test hang, not reproduced.** The first `test-kernel -Dtest-filter=socket` run (while my unit test still did three half-closes on one socket and failed with `connection_reset` in that binary) hung for ~19 minutes at 0% CPU in `abi: a handoff survives the SENDER's death ...` at abi.zig:6307 (`zap_proc_run_until_exit(sender_bits)`), seed 0x707a4ed8. That test does not touch options, shutdown or endpoints. I killed it; the rerun after the unit-test fix was green in both modes. Worth watching as a scheduler/handoff flake.
2. **`Socket.shutdown` maps an unknown direction atom to `:both`** (`lib/socket.zap`, `_ -> 2`), so `Socket.shutdown(socket, :wrtie)` closes both sides. The leaf now refuses out-of-domain integers, but the Zap-level atom mapping still folds. Not changed (outside this item); a candidate for the stdlib totality sweep.
3. On macOS a second half-close of the same TCP socket (read, then write, then both) returns ECONNRESET (`connection_reset`); the unit test uses a fresh connection per admitted direction.

## SPINE REQUEST

None.

## Next step

P1-05-F (1c) is done for option_code, how, the gate-OFF stale endpoint handle, and the of_handle docs. Remaining P1-05-F work is the registry (Lane C) and the spine share (Lane A).
