# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- BEAM-style concurrency runtime behind a compile-time gate
  (`runtime_concurrency: true` in `Zap.Manifest`, or
  `-Druntime-concurrency=on` on `zap build`/`zap run`/script mode). Gate-off
  binaries contain none of the runtime — no kernel object, no scheduler
  threads, no safepoint instructions — and are byte-identical to
  pre-concurrency output.
- Lightweight processes scheduled M:N over CPU cores:
  `Process.spawn`/`send`/`receive` with per-process mailboxes,
  `receive ... after` timeouts, and preemptive scheduling via
  compiler-emitted cooperative safepoints.
- Typed pids and message unions: `Pid(M)` handles make an ill-typed send a
  compile error at the send site; `receive` over a message union is
  exhaustiveness-checked, and unexpected dynamic messages dead-letter instead
  of crashing the program.
- Request/response and workers: `Process.call`/`Process.reply` typed
  synchronous calls and `Task.async`/`Task.await` one-shot monitored workers.
- Fault tolerance: links, monitors, `trap_exit`, `spawn_link`/`spawn_monitor`,
  named processes with send-by-name, and OTP-style supervisors
  (`Supervisor`) with restart strategies, restart intensity, and shutdown
  protocols — implemented in pure Zap.
- Per-spawn memory managers: every process owns its own heap, and each spawn
  site can choose its manager at compile time. The roster: `Memory.ARC`
  (default, atomic refcounting), `Memory.Arena` (bulk-freed, with automatic
  receive-loop reset and `Process.hibernate` for bounded servers),
  `Memory.ORC` (ARC plus a per-process Bacon–Rajan cycle collector),
  `Memory.GC` (conservative per-process mark-sweep), and
  `Memory.Tracking`/`Memory.NoOp`/`Memory.Leak` for diagnostics. The chosen
  reclamation model is monomorphized into spawn-reachable code, so hot
  allocation paths carry no per-allocation dispatch.
- O(1) large-payload message moves: `Process.send_move` transfers a large
  uniquely-owned flat `List`/`Map`'s backing region between process heaps in
  constant time (a 1 MB map round trip measures ~255 ns moved vs ~5.2 ms
  copied), degrading transparently to copy where a move is unsound.
- `Blob`: the sanctioned shared immutable byte tier — atomically refcounted,
  deeply immutable, shared by pointer across processes — with an atom-keyed
  global registry (`Blob.put_global`/`get_global`/`fetch_global`), copy-out
  slices, and loud generation-validated misuse panics. Sent strings at or
  above 64 KiB promote to the blob tier automatically (one copy, then ~42 ns
  flat re-sends).
- `Process.blocking`: the dirty-scheduler escape hatch — moves a blocking FFI
  or long CPU-bound call onto a dedicated blocking-pool thread so it cannot
  stall a scheduler core.
- Observability: `RuntimeInfo` process listing (state, mailbox depth, heap
  bytes), per-core scheduler utilization and run-queue depths, dead-letter
  telemetry, optional zero-cost-when-off message-flow tracing
  (`runtime_tracing: true` / `-Druntime-tracing=on`, ~10–15 ns per event when
  on), and built-in deadlock and starvation detectors
  (`ZAP_DEADLOCK_ACTION=stop|panic` opts into fail-fast).
- Platform capability gate for gate-on builds: aarch64/x86_64 on
  macOS and Linux. macOS on Apple Silicon is validated end-to-end; Linux is
  compile-validated (`x86_64-linux-gnu` kernel object + final link) with
  execution validation pending the Linux CI leg. Unsupported gate-on targets
  (wasm32, 32-bit ARM, riscv64, Windows) are rejected at compile time with an
  actionable diagnostic. Gate-off builds keep the full pre-existing
  cross-target matrix, including `wasm32-wasi` and `x86_64-windows-gnu`.
- New manifest fields `runtime_concurrency` and `runtime_tracing`, with
  matching CLI overrides `-Druntime-concurrency=on|off` and
  `-Druntime-tracing=on|off`.
- User-facing concurrency guide (`docs/guides/concurrency.md`) covering the
  runtime surface plus the FFI safety contract, the message-versioning
  posture, and the preemption-latency bounds; curated benchmark results
  published in-repo (`docs/benchmarks.md`, raw ledger
  `docs/concurrency-bench-results.md`).

### Changed

- `zig build` now fails with a hard configure error when the Zig fork's
  standard library cannot be found, naming the expected path and the explicit
  outs (`-Dzig-fork-root=...`, `-Dzig-lib-dir=...`). Previously it silently
  fell back to the building Zig's own stdlib, which could embed the wrong
  standard library into the compiler. `zig build setup` on a fresh checkout
  is unaffected.
- Exit-signal delivery under memory pressure now panics instead of silently
  dropping the signal (guaranteed-or-panic). A dropped exit/`DOWN` signal
  could previously leave supervisors and monitors waiting forever; a runtime
  that cannot deliver exit signals has lost supervision soundness.
- zap unpacks its embedded Zig library into
  `~/.cache/zap/embedded-zig-lib-v1`. Earlier builds used
  `~/.cache/zap/zig-lib` and `~/.cache/zap/embedded-zig-lib`, about 290 MB
  each. zap does not delete those, because an older zap may still compile from
  them. Delete them by hand once no such zap is left.
- zap needs less memory to compile a program with many functions: 1.2 GB instead of
  1.6 for one with 2,000 small ones.
- A project with many files is built from nothing in less than half the time, and
  needs much less memory: 32 s of processor time instead of 79, and 2.1 GB instead of
  11.8, for 2,000 small functions in 57 files, in Debug. Projects that could not be
  built for lack of memory can be now. (#726, #727, #728, #490)
- A build reports the type errors of all structs. It ended at the first struct that
  had one, so the errors of the others only showed after that was repaired. (#726)
- A function that gives nil on one way has to say so in its result. With
  `-> [i64]`, the body `case seed { 0 -> nil  _ -> [seed] }` is an error now.
  Write `-> [i64] | nil`; the function returned an empty list for nil. The same
  holds for an `if` without `else` and a `cond` without `true ->`, which give nil
  when nothing fits. (#608)
- A program built with ReleaseSafe looks at the reference count before a list or
  map changes in place because the compiler said that nothing else refers to it.
  If something does, the program stops and reports a compiler bug, instead of
  going on with a changed value. ReleaseFast and ReleaseSmall do not look. (#543)
- Some programs that compiled by mistake are errors now. In most of them a value
  had no type, or the wrong one, and nobody was told:
  - A way through a branch that raises says nothing about the others. If it came
    first, the value of the branch passed for every type. A `found` that gets a `7`
    behind such a way is an `i64` now, as with `found = 7`; write `(7 :: u8)` where a
    `u8` is wanted. The result of a function that returns a `u8` does not fit where
    an `i64` is wanted, with or without such a way. (#608)
  - What a macro gets is checked like other code, such as the body of a `test`.
    The guard of an arm, the type of a `rescue` arm and that of the variable of a
    `for` were dropped there. A test may now fail to compile, or fail, because
    one of them is wrong: correct it. (#458)
  - The last word of a type's name no longer stands for the type. With a struct
    `Shapes.Box`, write `box :: Shapes.Box`, not `box :: Box`; the same in
    fields, results, type arguments, `raises`, `rescue`, `extends`, `impl` and
    the signatures of a protocol. (#511)
  - A struct that holds only functions is no type. Write `value :: i64`, not
    `value :: Integer`. As the type argument of a generic struct,
    `Length(Meters)`, use a union or a struct with a field instead. (#511)
  - A name that nothing has is an error in the signatures of a protocol and in
    the header of an `impl`, too, whether anything uses them or not. (#511)
  - `List` and `Map` alone are no types. Write `[i64]` or `List(i64)`, and
    `%{Atom => i64}` or `Map(Atom, i64)`. (#511)
  - `Expr`, `Pat`, `Type`, `Decl`, `Ident` and `Block` are kinds of syntax only
    in the signature of a macro. An ordinary function that takes every value
    says `value :: any`. A type of your own may have one of these names, except
    `Type`, which the library has. (#585)
  - A struct literal or update names its struct in full. For a `Shapes.Box`,
    write `%Shapes.Box{box | height: 3}`, not `%Box{box | height: 3}`. An
    unknown name is an error, and no longer a value without a type. (#459)
  - A struct update sets only fields that the struct has, and each of them once.
    Leave out the others; they did nothing. If it names type arguments, they are
    those of the value: `%Slot(i64){slot | value: 3}`. (#459)
  - The guard of an arm in a macro has to be `true` or `false` when the macro
    runs. It cannot ask for a value that only the running program has: put the
    `case` into the `quote` for that. (#458)
  - A function that a macro declares belongs to the block of the macro. Call it
    in the same `quote`, or let the macro declare it in the body of a struct.
    (#458)
  - An `import` with `only:` or `except:` that a macro adds imports just what it
    says. Name the other functions there as well, or leave the filter out.
    (#458)
- zap no longer keeps evaluated functions in `.zap-cache/ctfe`. Nothing reads
  or deletes that directory any more, so an old one can be deleted by hand.

### Fixed

- `Option(user-struct)` values miscompiled (or crashed the compiler) in
  gate-on builds; option specialization payloads are now importable across
  struct boundaries.
- A function inside a function that uses a list from around it takes its own
  arguments like any other function. A list that was passed to it could be
  released twice. A `unique` parameter, a call of the function to itself, and a
  list as an argument beside a `unique` one from around it did not compile. When
  such a function changes a list from around it and nothing uses that list
  afterwards, the list may now change in place; it was copied. (#619, #127)
- A function inside a function that uses a value from around it cannot be used yet
  in a function that is written before it, in one inside of it or as a step before
  `~>`. The compiler says so and names the place. That was an internal error,
  except in two cases that are refused now as well: in a function that nothing
  calls, and as a step before `~>` with a default for the argument that the pipe
  passes. That step took the piped value and the value from around it for each
  other, which is right only where it makes no difference, as in
  `number + limit`. (#619, #127)
- In the release modes a list or map stays as it is when a copy of it changes.
  When a function had returned, stored or captured a list, a later `List.set` on
  the original could change that one too, and the same with maps. (#543)
- In the release modes a call does all that the called function does when that
  function calls the runtime to change a list or map. In
  `:zig.List.set(values, index, value + 1)` the `+ 1` could be lost. (#571)
- A program that was built again after an edit does not free a list twice. The
  build daemon compiles only some functions again, and these did not know which
  lists the others take over: they went on using such a list and released it as
  well. (#242)
- After an edit that takes a function or a macro away, or gives a function another
  name, the build daemon no longer loses what else has changed in that file.
  `zap build` left the old program and reported success, also when a call to the
  old name was still there. (#489)
- Types that differ only in the elements of a list or a map, in how their parts
  are joined, in `usize` and `u64`, or in the tag of a tuple could count as one
  type. A struct that called a generic function for two of them did not compile
  (`List.push` for `[[i64]]` and for `[[String]]`), or both calls ran the
  function of one. Leak reports now name an instance of a parametric type as it
  is written, `Option(String)`.
- Lists, maps and strings stay as they are while a program can still use them,
  and are released when it no longer can. Some were changed or freed too early,
  and others stayed for good:
  - a value whose last use stands in one arm of an `if` or a `case`, or that an
    arm makes (#550, #566);
  - a list in a tuple, in a union, or in a value that may be nil (#549, #567,
    #484);
  - the value of a `try` when nothing is raised (#630);
  - what a closure captured, when the closure leaves the arm in which it was
    made, and a closure that another closure returns (#565, #618);
  - what a function that calls itself in its last step makes for its next round
    (#111, #621);
  - a protocol value or a closure that comes out of a branch or a struct, a
    struct that is passed as a protocol value, and a list that a method gets
    through a protocol value (#660, #655, #657);
  - a list or a map that `List.new_filled` puts into every place (#624);
  - a list or a map that the arm of a `case` gives a second name (#676).
- A protocol value stays what it was for everybody who has it. A method that
  uses its receiver up, as `Enumerable.next` does, changed it for all of them.
  (#659, #509)
- An empty map takes its type from the place where it goes, as an empty list does:
  as the result of a function, in a field or its default, in a tuple or a list, and
  where there may be nil. So does a name for an empty list or map, `words = %{}`,
  in the first place that wants the value. (#674)
- An empty list or map that nothing tells a type can be an argument of a generic
  function: `List.push(empty, 7)` after `empty = []`, or `List.last([[]])`. (#674)
- A number literal takes the type that is wanted on each way through an `if`, a
  `case` or a `try`, whatever the other ways give, and in `[1 | rest]`, and where a
  `u8 | nil` is wanted. (#608, #115)
- A number literal that comes out of an `if` or a `case` and gets a name can be
  compared: `size = if wide { 7 } else { 8 }`, then `size == 7`. (#608)
- Nil stays nil beside a value. An `if` or a `case` that gives a list on one way
  and nil on another gave an empty list for nil, and an empty list that was
  passed to a parameter `[i64] | nil` arrived as nil. (#608, #115)
- A function can be missing: `(fn(i64) -> i64) | nil` can be a parameter, a
  result, a field and the value of a branch. (#608)
- A number or a string can be passed to a parameter `i64 | nil` or
  `String | nil`. (#115)
- The clauses of a function can bind a list and a number in the same place.
  (#593)
- A pattern can take a list, a map, a struct or a protocol value out of a map.
  (#677)
- A pattern in the head of a function can take a struct with type arguments
  apart, such a struct can be updated, and its literal needs no type arguments
  where the fields tell them. (#549, #565)
- A union without payloads can be a field, the element of a tuple, and a value
  that may be nil, and can be compared with `==` there. A protocol can have a
  method with a tuple in its signature. (#481, #73)

[Unreleased]: https://github.com/DockYard/zap/commits/main
