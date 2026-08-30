# `std.Options.debug_io` cannot create atomic files — blocks `zig build test`

Date: 2026-08-30
Status: **open blocker**, pre-existing, outside the task-474 boundary

## Symptom

With `zig build test` finally compiling (commit `9cc42b5c`), **107 tests fail**,
31 of them naming `Io.File.Atomic` directly. Every trace funnels through:

```
Io.Threaded.atomicFileInit
  -> Io.File.Atomic.preparePortable (Atomic.zig:514)
    -> allocator.alignedAlloc
      -> error.OutOfMemory
```

Affected families: `main.test.manifest eval cache *`, `main.test.manifest
daemon *`, `main.test.manifest snapshot *`, `cache_correctness_test`.

## Root cause

`std.Options.debug_io` resolves to `Io.Threaded.global_single_threaded`, whose
backing value is `Threaded.init_single_threaded` — and that constant sets:

```zig
.allocator = .failing,
```

`Threaded.atomicFileInit` calls `File.Atomic.preparePortable(t.allocator, ...)`,
which must allocate. So **every atomic file creation performed through
`debug_io` fails unconditionally with `OutOfMemory`** on any platform that takes
the portable path (macOS does).

## Standalone reproduction

Touches no Zap code:

```zig
test "createFileAtomic through debug_io" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try tmp.dir.createFileAtomic(std.Options.debug_io, "probe.bin", .{ .replace = true });
}
```

→ `error.OutOfMemory`.

## Why it is pre-existing, not a regression

`build_cache.writeFileAtomic` passed `std.Options.debug_io` to
`createFileAtomic` at HEAD too. The 2026-08-30 `OwnedResult` adaptation changed
which API is called, not which `Io` is used. The failures were invisible only
because `zig build test` could not compile: before commit `4735bfe4`,
`src/main.zig` discarded a non-void `OwnedResult`, so `main_tests` never built.

## Why this is the wrong `Io`

`debug_io` is documented as the instance `std.debug` uses for printing, stack
traces, and debug-info loading, deliberately "independent from the
application's `Io` instance". It is a debug singleton that intentionally cannot
allocate. Using it for the build cache, the memory-manager driver, and the ZIR
backend's sidecar writes is a misuse — those are ordinary application
filesystem operations and should carry Zap's real `global_io`.

## Correct fix (not yet done)

Thread Zap's real `Io` through the application filesystem paths instead of
`std.Options.debug_io`:

- `src/build_cache.zig` — `writeFileAtomic`, and the readers beside it
- `src/memory/driver.zig` — the manager validation sidecar writer
- `src/zir_backend.zig` — `writeSymbolTableSidecar`, artifact copies

Each currently hardcodes `std.Options.debug_io`; they need an `Io` parameter
supplied by their callers. This is a real cross-cutting change and belongs in
its own program with its own red-first checkpoint.

Do **not** work around it by giving `init_single_threaded` a real allocator —
the `.failing` allocator is deliberate, and `debug_io` staying allocation-free
is what makes it safe for `std.debug` to use while debugging an `Io`
implementation.

## Impact on the campaign

P0-07 closure requires a full sequential `zig build test`. That gate cannot go
green until this is fixed, so this blocks P0-07 closure even though it is
unrelated to pattern identity.
