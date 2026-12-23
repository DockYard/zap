# Lane B handoff: kind-nan (P1-05-F `kind` totality + CD-22 NaN reflexivity)

- Programs: P1-05-F (closed and total safe-source-to-native primitive boundary), the `kind` follow-up from critic-ipv6; CD-22 (recursive-struct box equality), the NaN reflexivity follow-up.
- Branch: `lane-b-kind-nan`, based on 888c41ca (`lane-b-p105f-ipv6` tip). Worktree: /Users/bcardarella/projects/zap/.claude/worktrees/agent-ad9d2292724d2b867
- Commits:
  - 4f32ee30 `test: red — endpoint kind must be total over i64 (P1-05-F) and boxed NaN equality must not depend on box identity (CD-22)`
  - ec9dabfe `fix: endpoint kind is total over i64 (P1-05-F); boxed-struct equality has no address shortcut (CD-22)`
- Files: src/runtime.zig, src/runtime/concurrency/abi.zig, src/runtime/concurrency/socket_io.zig, test/socket_endpoint_kind_test.zap (new), test/struct_test.zap. No spine files, no lib/ change, no build.zig change.

## Item 1: `kind` totality (P1-05-F)

Defect: `Socket.Address.of_handle(handle_bits, which :: i64)` passes `which` to five leaves (`endpoint`, `endpoint_v6_word`, `endpoint_port`, `endpoint_scope`, `endpoint_unix_path`). Gate-ON, each did `@intCast(kind)` i64 -> i32 into the C ABI before any check. Gate-OFF compared the full i64 (`kind == 0`). Result: |kind| >= 2^31 trapped in safe modes, and truncated in fast modes, where 2^32 and the i64 minimum became 0 and read the LOCAL endpoint while gate-OFF read the PEER.

Fix:
- New `socket_io.endpointOfKind(fd, kind: i64) SocketEndpoint`: `kind == 0` gives local, every other i64 gives peer. This is the ONE check of the full value, shared by `abi.zig` `ownedEndpoint` (gate-ON) and the five `runtime.zig` gate-OFF paths. It replaces six copies of `if (kind == 0) localAddress(fd) else peerAddress(fd)`. Before writing it I searched for an existing helper: `nameAddress(fd, NameKind)` is private and takes an enum, so the new helper wraps it via `localAddress`/`peerAddress`.
- C ABI `kind` widened i32 -> i64 on all five `runtime.zig` externs, all five `abi.zig` exports, and `ownedEndpoint`. The gate-ON wrappers forward `kind` unnarrowed. No other caller of these externs exists in src/ or tools/.
- The contract is unchanged ("0 local, else peer", as already documented on every leaf). Gate-OFF behaviour was already this, so the gates now agree.

Red evidence (zap built at 4f32ee30's tree, i.e. 888c41ca runtime + the new tests). Command, flags before the path:
`HOME=$W/tmp/lane-home XDG_CACHE_HOME=$W/tmp/lane-home/cache ZAP_ZIG_LIB_DIR=/Users/bcardarella/projects/zig/lib ZAP_LIB_DIR=$W/lib timeout 2400 $W/tmp/lane-install/bin/zap test -Doptimize=<mode> -Druntime-concurrency=<on|off> test/socket_endpoint_kind_test.zap`
- on/Debug: exit 1, `** (index_error) integer index out of bounds` in `zap_runtime.SocketRuntime.endpoint` (the `@intCast(kind)`), from `Socket.Address.of_handle` at kind 2^32.
- on/ReleaseFast: exit 1, `15 tests, 6 failures`: 2^32 and the i64 extremes test (which holds i64 min, truncating to 0) for each of v4 / v6 / Unix read the local side.
- off/Debug, off/ReleaseFast: exit 0, 15/0 (gate-OFF already judged the full i64; the suite pins that the gates agree).
- Unit test `socket_io: endpointOfKind reads the local endpoint for kind 0 and the peer for every other i64`: `zig build test-kernel -Dtest-filter='endpointOfKind'` gave a compile error `use of undeclared identifier 'endpointOfKind'` in both the Debug and ReleaseFast test builds.

Green evidence (at ec9dabfe, zap rebuilt):
- test/socket_endpoint_kind_test.zap: all 8 runs, on/off x Debug/ReleaseSafe/ReleaseFast/ReleaseSmall, exit 0, `15 tests, 0 failures`.
- `zig build test-kernel -Dtest-filter='endpoint' <lane flags> --summary all`: 6/6 Debug + 6/6 ReleaseFast (12/12). This was 5+5 before; the new endpointOfKind test is the extra one.

Optional sweep sites, NOT changed because they are not the same shape: `@intCast(option_code)` (runtime.zig `SocketRuntime.set_option` / `get_option`, ~7991/8019, i64 -> i32 into `zap_socket_set_option` / `zap_socket_get_option`), and `@intCast(how)` (runtime.zig `SocketRuntime.shutdown` ~8618 gate-ON and ~8625 gate-OFF into `socket_io.shutdownFd(fd, how: i32)`). These need their own out-of-domain contract: an unknown option code, or an invalid `how`, needs an error reason. They are not a binary local/peer selector, and `how` narrows in BOTH gates. Hand them to the P1-05-F sweep.

## Item 2: CD-22 NaN reflexivity

Defect: `RecursiveStructBoxWalk.beginComparison` returned equal when the two boxes had the same address. `valuesEqual` on floats is IEEE, so NaN != NaN, and a by-value struct holding NaN is unequal even to itself. Through a box, though, a shared chain (`y = x` under the default manager shares the box) answered EQUAL, while a cloned box (Memory.Tracking clones on share) or an independently built copy answered UNEQUAL. The same held per node, so two heads sharing a NaN-holding tail box compared equal.

Fix: remove the address shortcut (beginComparison no longer checks `left == right`), and update the docs on `valuesEqual` and `beginComparison`. Why removal rather than a comptime gate on "no float reachable":
1. A comptime reachability test cannot be sound. Floats can sit behind type-erased storage (`ProtocolBox` / `*anyopaque` existentials, `Term`) that comptime cannot see through, so the gate would either be wrong or have to give up on every such field.
2. Removal is the simplest correct option, and it matches the collections: `List.equals` / `Map.equals` have no identity shortcut either.
3. Cost: comparing a shared chain with itself is now O(n) instead of O(1). That is the same cost as comparing two equal independent chains, and the walk is still iterative, so stack use stays constant.
`valueHashSeeded` never used addresses, so equality and hashing still agree.

Red evidence (zap built at 4f32ee30's tree):
- `zap test -Doptimize=Debug test/struct_test.zap`: exit 1, `53 tests, 3 failures`. All 3 new NaN tests failed: shared chain equal to itself; shared chain under `!=`; two chains sharing a NaN tail.
- `zap test -Doptimize=Debug -Dmemory=Memory.Tracking test/struct_test.zap`: exit 0, `53 tests, 0 failures`. The managers disagreed, which is the defect.
- `zig build test -Dtest-filter='CD-22' <lane flags> --summary all`: runtime step `6 pass, 1 fail (7 total)`. The failure is `CD-22 valuesEqual of boxes holding NaN does not depend on box identity`, at the by-value self comparison `!valuesEqual(left_nodes[0], left_nodes[0])` (src/runtime.zig:31757). The nodes are deliberately in mutable arrays. A first draft used comptime-known `const` nodes, and Zig interned the two identical NaN tails at ONE address, so even the "independent" comparison hit the shortcut.

Green evidence (at ec9dabfe):
- struct_test: default 53/0, Memory.Tracking 53/0.
- structural_equality_test: default 22/0, Memory.Tracking 22/0.
- `zig build test -Dtest-filter='CD-22'`: both runtime steps `7 pass (7 total)`. That includes the 1,000,000-node chain test (`CD-22 valuesEqual and valueHashSeeded walk long recursive chains in bounded stack`): constant stack, under 1s.

## Socket suites (at ec9dabfe, -Doptimize=Debug, flags before the path)

| gate | suite | result |
|---|---|---|
| on | socket_endpoint_kind_test (new) | 15 / 0 (all 8 gate x mode runs) |
| on | socket_endpoint_v6_word_test | 16 / 0 |
| on | socket_address_test | 14 / 0 |
| on | socket_datagram_test | 9 / 0 |
| on | socket_recv_arena_test | 2 / 0 |
| on | socket_test | 10 / 0 |
| on | socket_xfold_uaf_test | 3 / 0 |
| on | concurrency/socket_datagram_test | 10 / 0 |
| on | concurrency/socket_handoff_test | 1 / 0 |
| on | concurrency/socket_server_protocol_test | 2 / 0 |
| on | concurrency/socket_server_test | 9 / 0 |
| on | concurrency/socket_test | 12 / 0 |
| on | concurrency/tls_server_test | 4 / 0 on 3 reruns; 1st run 4 / 1 (flake, see below) |
| off | socket_address_test | 14 / 0 |
| off | socket_datagram_test | 9 / 0 |
| off | socket_recv_arena_test | 2 / 0 |
| off | socket_test | 10 / 0 |
| off | socket_xfold_uaf_test | 3 / 0 |

I did not re-run the suites that fail to compile on the IPv6 baseline (socket_stream_test x2, tls_test, concurrency/tls_identity_test, the two manifest suites). They were recorded there as pre-existing compile-time failures in compiler-generated code, and this change does not touch their diagnostics.

## New defects / findings

1. **Flake, concurrency/tls_server_test**: on the first run, "N clients each complete a TLS 1.3 handshake ... leak-exact" failed at tls_server_test.zap:252 with `total = 3`, `client_count = 4`. The next 3 reruns were 4/0. The test does not use the endpoint accessors. It looks like a timing-dependent client-completion count and is worth its own item.
2. **`zig build test -Dtest-filter=...` noise in a lane worktree**: `ledger_commit_set_gate_test` ("the ACTIVE commit set is anchored to the BRANCH TIP") fails in this worktree at both red and green. That is expected on a lane branch whose tip is not in the ledger. One red run also failed `cache_correctness_test` ("manifest cache invalidates dependency edits", BoolDepTest rejection failed); it passed in the green run. Neither filter-excluded tool test involves this change.
3. The brief's `zig build test-kernel -Dtest-filter='CD-22'` selects nothing: the CD-22 tests live in src/runtime.zig, which is outside the kernel root (concurrency.zig). They run under `zig build test -Dtest-filter='CD-22'`.
4. A `test` block with an undeclared identifier breaks the `zap` exe build too (AstGen checks test bodies), so a red unit test that names a not-yet-existing function blocks building the red zap binary. I built the red zap with that unit test set aside, then committed it with the other reds.

## Next step

- Orchestrator: land 4f32ee30 + ec9dabfe. Record P1-05-F `kind` as total over i64 in the five endpoint leaves (both gates, one check). Record CD-22 NaN reflexivity as fixed (no address shortcut; manager-independent).
- P1-05-F sweep: the `option_code` and `how` casts listed above.
