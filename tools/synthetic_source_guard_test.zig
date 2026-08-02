const std = @import("std");

// P0-08 reintroduction guard + zero-callers gate (security remediation
// Wave 1).
//
// The typed-ZIR migration eliminates the synthetic-source boundary
// outright: no Zap-controlled byte may ever be reinterpreted as backend
// token structure. Every name and payload crosses the C-ABI as
// length-delimited ZIR string-table data or as structured type/decl
// references. There is no escaping-only patch, no generated-source
// fallback, and no coexistence.
//
// This guard fails the build if any identifier of the deleted text
// boundary reappears anywhere under `src/` (recursively — `src/memory`,
// `src/runtime`, `src/runtime_os`, `src/test_reductions`, and any
// future nesting): the reparsed-source C-ABI entry, the text renderers
// whose output was fed to `std.zig.Ast.parse` with full compiler
// authority, and the synthetic-source debug dump.
//
// Exact-name policy: every pattern is the exact, complete identifier of
// a deleted function, extern, or mechanism — never a substring of a
// living name (e.g. the path-based `zir_compilation_add_struct` entry
// stays, and no forbidden pattern is a prefix or suffix of it), so a
// plain byte-substring scan is precise: a match can only mean the
// deleted boundary itself reappeared, never a false positive on an
// adjacent living identifier. New patterns MUST preserve that property.
// This file lives in `tools/` precisely so the scan of `src/` never
// matches the guard's own pattern table.

const ForbiddenPattern = struct {
    value: []const u8,
    reason: []const u8,
};

const forbidden_patterns = [_]ForbiddenPattern{
    .{
        .value = "zir_compilation_add_struct_source",
        .reason = "reparsed synthetic-source C-ABI boundary — Zap-controlled bytes were written to disk and re-parsed with full compiler authority; deleted, zero callers permitted",
    },
    .{
        .value = "addStructSource",
        .reason = "any source-buffer registration entry (the fork-side impl name included) must not be referenced from Zap",
    },
    .{
        .value = "appendZigIdentifier",
        .reason = "unescapable @\"...\" text renderer — quoted-atom bytes terminate the identifier and inject declarations (V223/V226)",
    },
    .{
        .value = "renderSpecializationSourceFileBody",
        .reason = "family-1 text renderer (specialization union/enum typedefs) — replaced by typed union_decl/enum_decl emissions",
    },
    .{
        .value = "emitSpecializationSourceFile",
        .reason = "family-1 text emission entry — replaced by typed union_decl/enum_decl emissions",
    },
    .{
        .value = "emitProtocolVTableSourceFile",
        .reason = "family-2 text emission entry (protocol vtable struct type) — replaced by typed struct/fn-ptr/comptime-decl emissions",
    },
    .{
        .value = "emitProtocolVTableInstanceSourceFile",
        .reason = "family-3 text emission entry (vtable instance + callconv adapters) — replaced by typed func_ex/const-decl emissions",
    },
    .{
        .value = "appendZigTypeForVTable",
        .reason = "raw type-string interpolation into the Zig token stream — payload types are structured ZIR type references now",
    },
    .{
        .value = "appendVTableReturnType",
        .reason = "raw signature-text interpolation — vtable slot types are typed fn-ptr emissions now",
    },
    .{
        .value = "ZAP_DUMP_SOURCES",
        .reason = "synthetic-source debug dump env — the typed path emits no source text to dump",
    },
    .{
        .value = "dumpSyntheticSourceIfRequested",
        .reason = "synthetic-source debug dump helper — deleted with the text boundary",
    },
};

const GuardFailure = error{
    ForbiddenSyntheticSourcePattern,
    MissingPathBasedRegistration,
};

test "P0-08: no synthetic-source text boundary identifier appears in src/" {
    const allocator = std.testing.allocator;

    var src_dir = try std.Io.Dir.cwd().openDir(std.Options.debug_io, "src", .{ .iterate = true });
    defer src_dir.close(std.Options.debug_io);

    // Recursive walk: the guard covers every `*.zig` under `src/` at any
    // depth (`src/memory/**`, `src/runtime/**`, `src/runtime_os/**`,
    // `src/test_reductions/**`, and any future nesting) — a top-level-only
    // scan would let the deleted boundary hide in a subdirectory.
    var walker = try src_dir.walk(allocator);
    defer walker.deinit();

    while (try walker.next(std.Options.debug_io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;

        const source = try entry.dir.readFileAlloc(std.Options.debug_io, entry.basename, allocator, .limited(64 * 1024 * 1024));
        defer allocator.free(source);

        for (forbidden_patterns) |forbidden| {
            if (std.mem.indexOf(u8, source, forbidden.value)) |index| {
                const location = lineAndColumn(source, index);
                std.debug.print(
                    "P0-08 reintroduction guard: forbidden synthetic-source pattern in src/{s}:{d}:{d}: \"{s}\" ({s})\n",
                    .{ entry.path, location.line, location.column, forbidden.value, forbidden.reason },
                );
                return GuardFailure.ForbiddenSyntheticSourcePattern;
            }
        }
    }
}

test "P0-08 zero-callers gate: backend registers runtime modules only via path-based add_struct" {
    // The backend's trusted runtime modules (zap_runtime,
    // zap_atom_interner, zap_socket_table, zap_socket_io,
    // zap_manager_registry) must reach the compilation exclusively
    // through the path-based registration entry for trusted,
    // driver-validated on-disk sources. The source-buffer variant is
    // deleted; the path-based entry must remain in use.
    const allocator = std.testing.allocator;

    var src_dir = try std.Io.Dir.cwd().openDir(std.Options.debug_io, "src", .{});
    defer src_dir.close(std.Options.debug_io);

    const backend_source = try src_dir.readFileAlloc(std.Options.debug_io, "zir_backend.zig", allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(backend_source);

    const path_based_entry = "zir_compilation_add_struct(";
    if (std.mem.indexOf(u8, backend_source, path_based_entry) == null) {
        std.debug.print(
            "P0-08 zero-callers gate: src/zir_backend.zig no longer registers runtime modules via the path-based {s} entry\n",
            .{path_based_entry},
        );
        return GuardFailure.MissingPathBasedRegistration;
    }
}

const SourceLocation = struct {
    line: usize,
    column: usize,
};

fn lineAndColumn(source: []const u8, index: usize) SourceLocation {
    var line: usize = 1;
    var column: usize = 1;
    for (source[0..index]) |byte| {
        if (byte == '\n') {
            line += 1;
            column = 1;
        } else {
            column += 1;
        }
    }
    return .{ .line = line, .column = column };
}
