//! Reversible mangled-symbol ↔ Zap-symbol side table.
//!
//! Phase 0 deliverable of the Zap error-system roadmap
//! (`docs/error-system-research-brief.md` §VIII Phase 0). Maps every
//! Zig-mangled symbol emitted by the ZIR backend back to its
//! authoritative Zap struct + function + arity, and records the native
//! module each symbol is emitted in. Consumed by the
//! Phase-2 crash printer (so the async-signal-safe stack walker can
//! print `IO.puts/1` instead of `IO.puts__1`) and by external tooling
//! (`zap-addr2line`, debugger pretty-printers, profiler post-mortems).
//!
//! Two reversibility requirements drive the design:
//!
//! 1. **Symbolize.** Given a mangled name produced by the linker
//!    (typically `<Struct>.<local_name>` for nested functions or
//!    `main` for the entry point), the consumer must recover the
//!    Zap-qualified name. The table is built keyed by mangled
//!    string, so lookup is O(1) after one hashmap construction.
//!
//! 2. **De-symbolize.** Given a Zap-qualified name (e.g. for a
//!    `where breakpoint` request from a debugger plugin), the
//!    consumer must recover its mangled names: every specialization
//!    of a generic function has the generic's Zap name and a symbol
//!    of its own. We persist the Zap → mangled direction in the same
//!    table so a single load serves both queries — there is no second
//!    source of truth to drift.
//!
//! The persisted format is a small, fixed-layout binary blob so it
//! can be (a) written to a sidecar file alongside the artifact and
//! (b) embedded as a `linksection("__DATA,__zap_symbols")` byte
//! array by a future phase without re-encoding.
//!
//! Format (little-endian throughout; integers are `u32` unless
//! stated):
//!
//! ```
//! offset 0:   magic   = "ZSYM"        (4 bytes)
//! offset 4:   version = 2u32          (4 bytes)
//! offset 8:   entry_count: u32        (4 bytes)
//! offset 12:  blob_size:   u32        (4 bytes)
//! offset 16:  string_blob: [blob_size]u8  (NUL-separated strings;
//!                                          a single shared blob keeps
//!                                          duplicate struct names
//!                                          de-duplicated)
//! offset 16 + blob_size:
//!             entries: [entry_count] PackedEntry
//!
//! PackedEntry (36 bytes, fixed):
//!   mangled_offset:    u32  // byte offset into string_blob
//!   mangled_length:    u32
//!   zap_struct_offset: u32  // declaring struct source name; 0xFFFFFFFF if top-level
//!   zap_struct_length: u32  // 0 if no struct prefix
//!   zap_local_offset:  u32  // function source name, no arity
//!   zap_local_length:  u32
//!   zap_arity:         u32
//!   zap_module_offset: u32  // emitting native module; 0xFFFFFFFF if top-level
//!   zap_module_length: u32  // 0 if emitted at top level
//! ```
//!
//! Version 2 appended the two `zap_module` fields: a version-1 entry named
//! only the declaring struct, so a selected rebuild could not tell which
//! module re-emitted a specialization placed in its calling struct.
//!
//! Entries are sorted by mangled name (deterministic across builds
//! given identical inputs — required for content-addressed caching
//! and golden tests). Duplicate mangled names are an error caught
//! at table-finalize time.

const std = @import("std");

/// Magic bytes written at the start of every encoded table. Used by
/// readers to validate they have the right blob and not, say, a
/// truncated DWARF section.
pub const magic: [4]u8 = .{ 'Z', 'S', 'Y', 'M' };

/// Bumped on any backwards-incompatible layout change. Readers must
/// reject blobs whose version differs from the one they were
/// compiled against — there is no on-disk forward-compat policy yet.
pub const format_version: u32 = 2;

/// Bytes before the string blob: the magic and three `u32`s.
const header_size: usize = magic.len + @sizeOf(u32) * 3;

/// One entry in the in-memory builder. Built up incrementally during
/// ZIR emission, sorted and serialized to the persistent format by
/// `Builder.encode`.
pub const Entry = struct {
    /// The Zig-mangled symbol name as it appears in the produced
    /// binary (the linker symbol the OS loader / DWARF resolver
    /// returns from a `dladdr` / `addr2line` call). For top-level
    /// non-namespaced functions this is the bare function name
    /// (`main`); for namespaced functions it is
    /// `<struct_path>.<local_name>` (e.g. `IO.puts__1`,
    /// `Zest_Runtime.run__0`). Always non-empty.
    mangled: []const u8,
    /// The native module the function is emitted in (the packed symbol
    /// prefix `Tool.Entry__Point` its mangled name is built from), or
    /// `null` for a function emitted in the root module: a top-level
    /// function, or the entry function (`App.main`), which keeps a
    /// declaring struct but is emitted in the root. This is
    /// the name incremental selection keys on, so
    /// `Builder.adoptFromSidecar` decides by it which baseline entries a
    /// selected rebuild re-emitted. It differs from `zap_struct` for a
    /// specialization the monomorphizer placed in its calling struct.
    zap_module: ?[]const u8,
    /// The source name of the Zap struct that declares the function, or
    /// `null` for a top-level function. Multi-segment struct paths use
    /// `.` separators and keep their underscores (`Tool.Entry_Point`,
    /// never the packed symbol prefix `Tool.Entry__Point`). A
    /// specialization of `Mapper.pick_first` emitted in `UseSite` is
    /// declared by `Mapper`, so a crash trace prints
    /// `Mapper.pick_first/2`, never a `UseSite` function `UseSite` does
    /// not define.
    zap_struct: ?[]const u8,
    /// The function's source name, unmangled and without arity
    /// (`blow_up` and `<>`, never the packed `blow__up__0` or
    /// `_lt_gt__2`). The arity travels in its own field so consumers
    /// can format `Struct.name/arity` without re-parsing.
    zap_local: []const u8,
    /// The Zap function's declared arity. Required so the printer
    /// can disambiguate overloaded clauses (`Foo.bar/0` vs
    /// `Foo.bar/2`) that mangle to distinct Zig names.
    zap_arity: u32,
};

fn containsModuleName(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |candidate| {
        if (std.mem.eql(u8, candidate, needle)) return true;
    }
    return false;
}

/// Incrementally constructs a `SymbolTable` during ZIR emission.
/// `Builder.record` is called once per emitted function; `encode`
/// writes the final binary blob.
pub const Builder = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    pub fn init(allocator: std.mem.Allocator) Builder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Builder) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.mangled);
            if (entry.zap_module) |module_name| self.allocator.free(module_name);
            if (entry.zap_struct) |struct_name| self.allocator.free(struct_name);
            self.allocator.free(entry.zap_local);
        }
        self.entries.deinit(self.allocator);
    }

    /// Record one symbol mapping. The builder takes a copy of every
    /// string slice — callers may pass transient memory (typically
    /// `ir.Function` fields which the IR allocator owns) and free
    /// them as soon as the call returns.
    pub fn record(self: *Builder, entry: Entry) !void {
        std.debug.assert(entry.mangled.len > 0);
        std.debug.assert(entry.zap_local.len > 0);
        const mangled_copy = try self.allocator.dupe(u8, entry.mangled);
        errdefer self.allocator.free(mangled_copy);
        const module_copy = try self.dupeOptional(entry.zap_module);
        errdefer if (module_copy) |module_name| self.allocator.free(module_name);
        const struct_copy = try self.dupeOptional(entry.zap_struct);
        errdefer if (struct_copy) |struct_name| self.allocator.free(struct_name);
        const local_copy = try self.allocator.dupe(u8, entry.zap_local);
        errdefer self.allocator.free(local_copy);
        try self.entries.append(self.allocator, .{
            .mangled = mangled_copy,
            .zap_module = module_copy,
            .zap_struct = struct_copy,
            .zap_local = local_copy,
            .zap_arity = entry.zap_arity,
        });
    }

    fn dupeOptional(self: *Builder, bytes: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
        const present = bytes orelse return null;
        return try self.allocator.dupe(u8, present);
    }

    /// Adopt entries from a previously-encoded sidecar blob that the
    /// current selected-incremental rebuild did NOT re-emit. Phase 0
    /// Gap B: the daemon's selected-update path only collects entries
    /// for the native modules in `selected_modules` (plus the synthetic
    /// root when `include_root` is true); writing the encoded builder
    /// verbatim would replace the on-disk sidecar with a strict subset
    /// and erase every unchanged module's entries. This method reads the
    /// baseline blob and adopts every entry whose `zap_module` -- the
    /// module the entry was emitted in, never the struct that declares
    /// it -- is NOT in `selected_modules` (and, for a top-level entry
    /// whose `zap_module` is null, only when `include_root` is false).
    /// A specialization the monomorphizer placed in its calling struct
    /// therefore goes with that calling module, whichever struct
    /// declares it. The adopted entries keep the baseline's
    /// authoritative fields.
    ///
    /// A null `baseline` is a valid first-build state and is a
    /// no-op. A non-null but corrupt blob (bad magic, unsupported
    /// version, truncated) bubbles up the underlying `Reader.ParseError`
    /// so the caller can fall back to writing only the rebuild's
    /// entries (i.e. invalidating the stale sidecar) instead of
    /// silently producing a half-decoded result.
    pub fn adoptFromSidecar(
        self: *Builder,
        baseline: ?[]const u8,
        selected_modules: []const []const u8,
        include_root: bool,
    ) (Reader.ParseError || error{OutOfMemory})!void {
        const blob = baseline orelse return;
        const reader = try Reader.init(blob);
        var index: u32 = 0;
        while (index < reader.entry_count) : (index += 1) {
            const view = reader.entry(index);
            if (view.zap_module) |existing_module| {
                // Drop baseline entries for any module the rebuild
                // re-emitted — the rebuild is authoritative for those.
                if (containsModuleName(selected_modules, existing_module)) continue;
            } else {
                // Top-level entries have a null `zap_module`; the
                // rebuild owns them when `include_root` is true.
                if (include_root) continue;
            }
            try self.record(.{
                .mangled = view.mangled,
                .zap_module = view.zap_module,
                .zap_struct = view.zap_struct,
                .zap_local = view.zap_local,
                .zap_arity = view.zap_arity,
            });
        }
    }

    /// Sort entries by mangled name and serialize to the persistent
    /// binary format. Returns an owned `[]u8` containing the full
    /// blob (magic + header + string blob + packed entries). Caller
    /// is responsible for freeing.
    ///
    /// Detects duplicate mangled names and returns
    /// `error.DuplicateMangledName`; that condition indicates the
    /// monomorphization pass produced two specializations that
    /// collide at the linker level — a bug worth surfacing rather
    /// than silently overwriting.
    pub fn encode(self: *Builder) ![]u8 {
        const gpa = self.allocator;

        // Sort entries lexicographically by mangled name so the
        // serialized blob is deterministic across builds.
        std.sort.pdq(Entry, self.entries.items, {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                return std.mem.order(u8, a.mangled, b.mangled) == .lt;
            }
        }.lessThan);

        // Detect collisions in the sorted list.
        for (self.entries.items, 0..) |entry, idx| {
            if (idx == 0) continue;
            if (std.mem.eql(u8, entry.mangled, self.entries.items[idx - 1].mangled)) {
                return error.DuplicateMangledName;
            }
        }

        // Build the string blob. De-duplicate strings so each unique
        // byte sequence is stored once — the struct path "Zest_Runtime"
        // is shared by dozens of test entries in a typical build.
        var blob: std.ArrayListUnmanaged(u8) = .empty;
        defer blob.deinit(gpa);
        var offsets = std.StringHashMap(u32).init(gpa);
        defer offsets.deinit();

        const internString = struct {
            fn call(
                blob_ref: *std.ArrayListUnmanaged(u8),
                offsets_ref: *std.StringHashMap(u32),
                allocator: std.mem.Allocator,
                s: []const u8,
            ) !u32 {
                if (offsets_ref.get(s)) |existing| return existing;
                const off: u32 = @intCast(blob_ref.items.len);
                try blob_ref.appendSlice(allocator, s);
                try offsets_ref.put(s, off);
                return off;
            }
        }.call;

        const PackedEntry = extern struct {
            mangled_offset: u32,
            mangled_length: u32,
            zap_struct_offset: u32,
            zap_struct_length: u32,
            zap_local_offset: u32,
            zap_local_length: u32,
            zap_arity: u32,
            zap_module_offset: u32,
            zap_module_length: u32,
        };

        // The on-disk entry layout `Reader.entry` and the runtime crash
        // printer (`ZapSymbolReader.entry`) decode field by field.
        comptime {
            std.debug.assert(@sizeOf(PackedEntry) == Reader.packed_entry_size);
            std.debug.assert(@offsetOf(PackedEntry, "mangled_offset") == 0);
            std.debug.assert(@offsetOf(PackedEntry, "mangled_length") == 4);
            std.debug.assert(@offsetOf(PackedEntry, "zap_struct_offset") == 8);
            std.debug.assert(@offsetOf(PackedEntry, "zap_struct_length") == 12);
            std.debug.assert(@offsetOf(PackedEntry, "zap_local_offset") == 16);
            std.debug.assert(@offsetOf(PackedEntry, "zap_local_length") == 20);
            std.debug.assert(@offsetOf(PackedEntry, "zap_arity") == 24);
            std.debug.assert(@offsetOf(PackedEntry, "zap_module_offset") == 28);
            std.debug.assert(@offsetOf(PackedEntry, "zap_module_length") == 32);
        }

        var packed_entries = try gpa.alloc(PackedEntry, self.entries.items.len);
        defer gpa.free(packed_entries);

        for (self.entries.items, 0..) |entry, idx| {
            const m_off = try internString(&blob, &offsets, gpa, entry.mangled);
            const s_off: u32 = if (entry.zap_struct) |s|
                try internString(&blob, &offsets, gpa, s)
            else
                std.math.maxInt(u32);
            const s_len: u32 = if (entry.zap_struct) |s| @intCast(s.len) else 0;
            const l_off = try internString(&blob, &offsets, gpa, entry.zap_local);
            const module_offset: u32 = if (entry.zap_module) |module_name|
                try internString(&blob, &offsets, gpa, module_name)
            else
                std.math.maxInt(u32);
            const module_length: u32 = if (entry.zap_module) |module_name| @intCast(module_name.len) else 0;
            packed_entries[idx] = .{
                .mangled_offset = m_off,
                .mangled_length = @intCast(entry.mangled.len),
                .zap_struct_offset = s_off,
                .zap_struct_length = s_len,
                .zap_local_offset = l_off,
                .zap_local_length = @intCast(entry.zap_local.len),
                .zap_arity = entry.zap_arity,
                .zap_module_offset = module_offset,
                .zap_module_length = module_length,
            };
        }

        const entries_bytes: usize = packed_entries.len * @sizeOf(PackedEntry);
        const total: usize = header_size + blob.items.len + entries_bytes;
        const out = try gpa.alloc(u8, total);
        errdefer gpa.free(out);
        @memcpy(out[0..magic.len], &magic);
        std.mem.writeInt(u32, out[magic.len..][0..4], format_version, .little);
        std.mem.writeInt(u32, out[magic.len + 4 ..][0..4], @intCast(self.entries.items.len), .little);
        std.mem.writeInt(u32, out[magic.len + 8 ..][0..4], @intCast(blob.items.len), .little);
        @memcpy(out[header_size..][0..blob.items.len], blob.items);
        const entries_dst = out[header_size + blob.items.len ..][0..entries_bytes];
        @memcpy(entries_dst, std.mem.sliceAsBytes(packed_entries));
        return out;
    }
};

/// Reader for the persistent format. Owns its backing bytes by
/// reference only — does not allocate. Lookup operations return
/// slices into the caller-owned blob.
pub const Reader = struct {
    bytes: []const u8,
    entry_count: u32,
    string_blob: []const u8,
    /// Byte offset into `bytes` where the packed entry table starts.
    /// Entries are decoded on demand via `std.mem.readInt` from this
    /// offset so the reader makes no alignment assumptions about the
    /// backing buffer (the sidecar file is loaded by callers via
    /// `Dir.readFile` -> `[]u8` whose alignment is host-dependent).
    entries_offset: usize,

    /// Width of one packed entry on disk. Hand-computed instead of
    /// `@sizeOf(extern struct { ... })` so the on-disk encoding
    /// stays decoupled from the in-memory packing of any struct
    /// the host might use to describe the entry.
    const packed_entry_size: usize = @sizeOf(u32) * 9;

    pub const ParseError = error{
        BadMagic,
        UnsupportedVersion,
        TruncatedBlob,
    };

    /// Decode the header and validate the blob's structure. Returns
    /// a `Reader` whose lifetime is tied to `bytes` — the caller
    /// must keep the backing buffer alive for the reader's lifetime.
    pub fn init(bytes: []const u8) ParseError!Reader {
        if (bytes.len < header_size) return error.TruncatedBlob;
        if (!std.mem.eql(u8, bytes[0..magic.len], &magic)) return error.BadMagic;
        const version = std.mem.readInt(u32, bytes[magic.len..][0..4], .little);
        if (version != format_version) return error.UnsupportedVersion;
        const entry_count = std.mem.readInt(u32, bytes[magic.len + 4 ..][0..4], .little);
        const blob_size = std.mem.readInt(u32, bytes[magic.len + 8 ..][0..4], .little);
        const entries = entriesRange(usize, blob_size, entry_count) orelse return error.TruncatedBlob;
        if (bytes.len < entries.end) return error.TruncatedBlob;
        return .{
            .bytes = bytes,
            .entry_count = entry_count,
            .string_blob = bytes[header_size..entries.start],
            .entries_offset = entries.start,
        };
    }

    /// Where the packed entries behind a header with these counts start and
    /// end, or null when that does not fit in `Size`, the host's `usize`. The
    /// counts are untrusted, and a 32-bit `usize` (`wasm32`) that wrapped here
    /// would pass the bounds check.
    fn entriesRange(comptime Size: type, blob_size: u32, entry_count: u32) ?struct { start: Size, end: Size } {
        const start = std.math.add(Size, header_size, blob_size) catch return null;
        const entries_bytes = std.math.mul(Size, entry_count, packed_entry_size) catch return null;
        const end = std.math.add(Size, start, entries_bytes) catch return null;
        return .{ .start = start, .end = end };
    }

    /// Resolve a packed string reference into a slice of the blob.
    ///
    /// os-seam--01 (audit RT-08): the `.zap-symbols` sidecar is fully
    /// untrusted on-disk input, so the per-entry `(offset, length)` string
    /// references are attacker-controlled. Validate both against the blob
    /// bounds BEFORE slicing, computing the end with WIDENED `usize`
    /// arithmetic so the `offset + length` sum cannot wrap in `u32`. An
    /// out-of-range reference resolves to an empty string rather than reading
    /// out of bounds (a bounds-check panic / DoS in safe builds, or an
    /// adjacent-memory disclosure in ReleaseFast). This body is kept
    /// byte-identical to the runtime mirror `ZapSymbolReader.stringAt` in
    /// `src/runtime.zig`; `tools/zap_symbol_abi_drift_test.zig` asserts the two
    /// stay in lockstep so the hardening cannot drift again.
    fn stringAt(self: Reader, offset: u32, length: u32) []const u8 {
        if (length == 0) return "";
        const end = @as(usize, offset) + @as(usize, length);
        if (offset > self.string_blob.len or end > self.string_blob.len) return "";
        return self.string_blob[offset..end];
    }

    /// One decoded entry. All slices reference `Reader.string_blob`.
    pub const View = struct {
        mangled: []const u8,
        zap_module: ?[]const u8,
        zap_struct: ?[]const u8,
        zap_local: []const u8,
        zap_arity: u32,
    };

    /// Decode entry at `index`. Indices are 0-based and dense in
    /// the range `[0, entry_count)`. Reads u32 fields one at a time
    /// via `std.mem.readInt` so the backing buffer's alignment is
    /// irrelevant.
    pub fn entry(self: Reader, index: u32) View {
        const offset = self.entries_offset + @as(usize, index) * packed_entry_size;
        const mangled_offset = std.mem.readInt(u32, self.bytes[offset + 0 ..][0..4], .little);
        const mangled_length = std.mem.readInt(u32, self.bytes[offset + 4 ..][0..4], .little);
        const zap_struct_offset = std.mem.readInt(u32, self.bytes[offset + 8 ..][0..4], .little);
        const zap_struct_length = std.mem.readInt(u32, self.bytes[offset + 12 ..][0..4], .little);
        const zap_local_offset = std.mem.readInt(u32, self.bytes[offset + 16 ..][0..4], .little);
        const zap_local_length = std.mem.readInt(u32, self.bytes[offset + 20 ..][0..4], .little);
        const zap_arity = std.mem.readInt(u32, self.bytes[offset + 24 ..][0..4], .little);
        const zap_module_offset = std.mem.readInt(u32, self.bytes[offset + 28 ..][0..4], .little);
        const zap_module_length = std.mem.readInt(u32, self.bytes[offset + 32 ..][0..4], .little);
        const zap_struct: ?[]const u8 = if (zap_struct_length == 0)
            null
        else
            self.stringAt(zap_struct_offset, zap_struct_length);
        const zap_module: ?[]const u8 = if (zap_module_length == 0)
            null
        else
            self.stringAt(zap_module_offset, zap_module_length);
        return .{
            .mangled = self.stringAt(mangled_offset, mangled_length),
            .zap_module = zap_module,
            .zap_struct = zap_struct,
            .zap_local = self.stringAt(zap_local_offset, zap_local_length),
            .zap_arity = zap_arity,
        };
    }

    /// Find an entry by its mangled name. O(log n) — the on-disk
    /// table is sorted by `mangled`. Returns `null` when not found.
    pub fn findByMangled(self: Reader, mangled: []const u8) ?View {
        var lo: u32 = 0;
        var hi: u32 = self.entry_count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const v = self.entry(mid);
            switch (std.mem.order(u8, v.mangled, mangled)) {
                .eq => return v,
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return null;
    }

    /// Find an entry by Zap-qualified name `struct + "." + local + "/" + arity`.
    /// Linear scan — used by tooling, not by the hot crash printer.
    /// Returns the first matching entry; a generic function has one for
    /// each of its specializations.
    pub fn findByZap(
        self: Reader,
        zap_struct: ?[]const u8,
        zap_local: []const u8,
        zap_arity: u32,
    ) ?View {
        var i: u32 = 0;
        while (i < self.entry_count) : (i += 1) {
            const v = self.entry(i);
            if (v.zap_arity != zap_arity) continue;
            if (!std.mem.eql(u8, v.zap_local, zap_local)) continue;
            switch (matchOptional(v.zap_struct, zap_struct)) {
                true => return v,
                false => {},
            }
        }
        return null;
    }

    fn matchOptional(a: ?[]const u8, b: ?[]const u8) bool {
        if (a == null and b == null) return true;
        if (a == null or b == null) return false;
        return std.mem.eql(u8, a.?, b.?);
    }
};

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "Builder.encode + Reader.init round-trip a small table" {
    var builder = Builder.init(std.testing.allocator);
    defer builder.deinit();

    try builder.record(.{ .mangled = "main", .zap_module = null, .zap_struct = null, .zap_local = "main", .zap_arity = 1 });
    try builder.record(.{ .mangled = "IO.puts__1", .zap_module = "IO", .zap_struct = "IO", .zap_local = "puts", .zap_arity = 1 });
    try builder.record(.{ .mangled = "Zest_Runtime.run__0", .zap_module = "Zest_Runtime", .zap_struct = "Zest_Runtime", .zap_local = "run", .zap_arity = 0 });

    const blob = try builder.encode();
    defer std.testing.allocator.free(blob);

    const reader = try Reader.init(blob);
    try std.testing.expectEqual(@as(u32, 3), reader.entry_count);

    // Mangled-name lookup recovers the Zap-qualified name.
    const io = reader.findByMangled("IO.puts__1") orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("IO", io.zap_struct.?);
    try std.testing.expectEqualStrings("puts", io.zap_local);
    try std.testing.expectEqual(@as(u32, 1), io.zap_arity);

    // Reverse lookup: Zap-qualified -> mangled.
    const reverse = reader.findByZap("Zest_Runtime", "run", 0) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Zest_Runtime.run__0", reverse.mangled);

    // The entry-point case carries no struct prefix.
    const main_entry = reader.findByMangled("main") orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(main_entry.zap_struct == null);
    try std.testing.expectEqualStrings("main", main_entry.zap_local);
    try std.testing.expectEqual(@as(u32, 1), main_entry.zap_arity);

    // Missing entry returns null.
    try std.testing.expect(reader.findByMangled("does_not_exist") == null);
    try std.testing.expect(reader.findByZap("Missing", "fn", 0) == null);
}

test "Builder round-trips monomorphized parametric function names" {
    // The monomorphizer produces specialization names like
    // `Demo_unbox__i64` and `Demo_unbox__String` (one per concrete
    // parametric instantiation). Each lands in the symbol-table as a
    // distinct entry whose mangled name carries the per-instantiation
    // suffix and whose Zap-local name reconstructs the source
    // function (`unbox`) plus the original arity. The sidecar must
    // round-trip every distinct specialization — collapsing them
    // would erase the per-instantiation provenance the Phase-2 crash
    // printer needs to render `Demo.unbox/1 (i64)` vs
    // `Demo.unbox/1 (String)`.
    var builder = Builder.init(std.testing.allocator);
    defer builder.deinit();

    try builder.record(.{ .mangled = "Demo.unbox(i64)", .zap_module = "Demo", .zap_struct = "Demo", .zap_local = "unbox", .zap_arity = 1 });
    try builder.record(.{ .mangled = "Demo.unbox(String)", .zap_module = "Demo", .zap_struct = "Demo", .zap_local = "unbox", .zap_arity = 1 });
    try builder.record(.{ .mangled = "Demo.use_int__0", .zap_module = "Demo", .zap_struct = "Demo", .zap_local = "use_int", .zap_arity = 0 });
    try builder.record(.{ .mangled = "Demo.use_str__0", .zap_module = "Demo", .zap_struct = "Demo", .zap_local = "use_str", .zap_arity = 0 });

    const blob = try builder.encode();
    defer std.testing.allocator.free(blob);

    const reader = try Reader.init(blob);
    try std.testing.expectEqual(@as(u32, 4), reader.entry_count);

    // Both specializations of `unbox` are independently recoverable
    // by their mangled per-instantiation name.
    const i64_view = reader.findByMangled("Demo.unbox(i64)") orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Demo", i64_view.zap_struct.?);
    try std.testing.expectEqualStrings("unbox", i64_view.zap_local);
    try std.testing.expectEqual(@as(u32, 1), i64_view.zap_arity);

    const str_view = reader.findByMangled("Demo.unbox(String)") orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Demo", str_view.zap_struct.?);
    try std.testing.expectEqualStrings("unbox", str_view.zap_local);
    try std.testing.expectEqual(@as(u32, 1), str_view.zap_arity);

    // The Phase-2 printer's reverse lookup by Zap-qualified name +
    // arity returns the FIRST matching specialization. That's
    // expected (linear-scan semantics) — callers that need to find
    // ALL specializations iterate `reader.entry(i)` directly.
    const first = reader.findByZap("Demo", "unbox", 1) orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(
        std.mem.eql(u8, first.mangled, "Demo.unbox(i64)") or
            std.mem.eql(u8, first.mangled, "Demo.unbox(String)"),
    );
}

test "Builder.encode emits entries sorted by mangled name" {
    var builder = Builder.init(std.testing.allocator);
    defer builder.deinit();

    // Insert in a deliberately non-sorted order to exercise the
    // pdq-sort path in encode.
    try builder.record(.{ .mangled = "Z.last__0", .zap_module = "Z", .zap_struct = "Z", .zap_local = "last", .zap_arity = 0 });
    try builder.record(.{ .mangled = "A.first__1", .zap_module = "A", .zap_struct = "A", .zap_local = "first", .zap_arity = 1 });
    try builder.record(.{ .mangled = "M.middle__2", .zap_module = "M", .zap_struct = "M", .zap_local = "middle", .zap_arity = 2 });

    const blob = try builder.encode();
    defer std.testing.allocator.free(blob);

    const reader = try Reader.init(blob);
    try std.testing.expectEqual(@as(u32, 3), reader.entry_count);
    try std.testing.expectEqualStrings("A.first__1", reader.entry(0).mangled);
    try std.testing.expectEqualStrings("M.middle__2", reader.entry(1).mangled);
    try std.testing.expectEqualStrings("Z.last__0", reader.entry(2).mangled);
}

test "Builder.encode detects duplicate mangled names" {
    var builder = Builder.init(std.testing.allocator);
    defer builder.deinit();

    try builder.record(.{ .mangled = "Foo.bar__1", .zap_module = "Foo", .zap_struct = "Foo", .zap_local = "bar", .zap_arity = 1 });
    try builder.record(.{ .mangled = "Foo.bar__1", .zap_module = "Foo", .zap_struct = "Foo", .zap_local = "bar", .zap_arity = 1 });

    try std.testing.expectError(error.DuplicateMangledName, builder.encode());
}

test "Reader.init rejects truncated blob, bad magic, wrong version" {
    try std.testing.expectError(error.TruncatedBlob, Reader.init(""));
    try std.testing.expectError(error.TruncatedBlob, Reader.init("ZSYM"));

    const fake_bad_magic = [_]u8{ 'X', 'X', 'X', 'X', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectError(error.BadMagic, Reader.init(&fake_bad_magic));

    var fake_bad_version: [16]u8 = undefined;
    @memcpy(fake_bad_version[0..4], &magic);
    std.mem.writeInt(u32, fake_bad_version[4..][0..4], 999, .little);
    std.mem.writeInt(u32, fake_bad_version[8..][0..4], 0, .little);
    std.mem.writeInt(u32, fake_bad_version[12..][0..4], 0, .little);
    try std.testing.expectError(error.UnsupportedVersion, Reader.init(&fake_bad_version));
}

test "a header whose counts do not fit a 32-bit usize is refused" {
    // Header counts whose table would end past 4 GiB: the start of the entries
    // wraps, then their size, then the sum of both.
    const wrapping_counts = [_]struct { blob_size: u32, entry_count: u32 }{
        .{ .blob_size = std.math.maxInt(u32), .entry_count = 0 },
        .{ .blob_size = 0, .entry_count = std.math.maxInt(u32) / Reader.packed_entry_size + 1 },
        .{ .blob_size = std.math.maxInt(u32) - header_size - Reader.packed_entry_size + 1, .entry_count = 1 },
    };
    for (wrapping_counts) |counts| {
        try std.testing.expect(Reader.entriesRange(u32, counts.blob_size, counts.entry_count) == null);
        var header: [header_size]u8 = undefined;
        @memcpy(header[0..magic.len], &magic);
        std.mem.writeInt(u32, header[magic.len..][0..4], format_version, .little);
        std.mem.writeInt(u32, header[magic.len + 4 ..][0..4], counts.entry_count, .little);
        std.mem.writeInt(u32, header[magic.len + 8 ..][0..4], counts.blob_size, .little);
        try std.testing.expectError(error.TruncatedBlob, Reader.init(&header));
    }

    const largest = Reader.entriesRange(u32, std.math.maxInt(u32) - header_size - Reader.packed_entry_size, 1).?;
    try std.testing.expectEqual(std.math.maxInt(u32) - Reader.packed_entry_size, largest.start);
    try std.testing.expectEqual(std.math.maxInt(u32), largest.end);
}

// ---------------------------------------------------------------------------
// os-seam--01 (audit RT-08): the canonical `Reader.stringAt` must validate
// every per-entry (offset, length) string reference against the string blob
// bounds BEFORE slicing. The `.zap-symbols` sidecar is fully untrusted on-disk
// input (a planted sidecar inside a third-party crash bundle symbolized with
// `zap addr2line`); an out-of-range offset/length must yield a clean empty
// string, never an out-of-bounds read or a `u32` wrap. This brings the
// canonical reader to parity with the hardened runtime mirror in
// `src/runtime.zig` (`ZapSymbolReader.stringAt`), and the
// `tools/zap_symbol_abi_drift_test.zig` cross-check asserts the two stay in
// lockstep so the hardening cannot silently drift again.
// ---------------------------------------------------------------------------

/// Offset within an encoded blob to the first packed entry's start. Mirrors
/// `Reader.init`'s `header_size + blob_size`.
fn testEntriesOffset(blob: []const u8) usize {
    const blob_size = std.mem.readInt(u32, blob[magic.len + 8 ..][0..4], .little);
    return header_size + blob_size;
}

test "Reader.stringAt rejects an out-of-range string offset (os-seam--01)" {
    var builder = Builder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.record(.{ .mangled = "IO.puts__1", .zap_module = "IO", .zap_struct = "IO", .zap_local = "puts", .zap_arity = 1 });

    const blob = try builder.encode();
    defer std.testing.allocator.free(blob);

    // Corrupt entry 0's mangled_offset (field 0 of the packed entry) to point
    // far past the string blob. Pre-fix, `stringAt` slices
    // `string_blob[offset .. offset+length]` with no bounds check -> OOB read
    // (bounds-check panic in safe builds, adjacent-memory read in ReleaseFast).
    const entry0 = testEntriesOffset(blob);
    std.mem.writeInt(u32, blob[entry0 + 0 ..][0..4], 0xFFFF_0000, .little);

    const reader = try Reader.init(blob);
    // Must not panic / OOB. The corrupt reference resolves to an empty string.
    const view = reader.entry(0);
    try std.testing.expectEqualStrings("", view.mangled);
    // The intact local name still decodes correctly.
    try std.testing.expectEqualStrings("puts", view.zap_local);
}

test "Reader.stringAt rejects an out-of-range string length (os-seam--01)" {
    var builder = Builder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.record(.{ .mangled = "IO.puts__1", .zap_module = "IO", .zap_struct = "IO", .zap_local = "puts", .zap_arity = 1 });

    const blob = try builder.encode();
    defer std.testing.allocator.free(blob);

    // Corrupt entry 0's mangled_length (field 1, byte offset +4) so
    // offset(valid) + length runs past the blob end.
    const entry0 = testEntriesOffset(blob);
    std.mem.writeInt(u32, blob[entry0 + 4 ..][0..4], 0x0010_0000, .little);

    const reader = try Reader.init(blob);
    const view = reader.entry(0);
    try std.testing.expectEqualStrings("", view.mangled);
    try std.testing.expectEqualStrings("puts", view.zap_local);
}

test "Reader.stringAt does not u32-wrap on offset+length (os-seam--01)" {
    var builder = Builder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.record(.{ .mangled = "IO.puts__1", .zap_module = "IO", .zap_struct = "IO", .zap_local = "puts", .zap_arity = 1 });

    const blob = try builder.encode();
    defer std.testing.allocator.free(blob);

    // offset = 1 (in-range), length = 0xFFFF_FFFF. A naive `offset + length`
    // computed in u32 wraps to 0 (ReleaseFast) — which would pass a
    // `offset + length > blob.len` check and slice a backwards/huge range.
    // Widened `usize` arithmetic must reject this as out of range.
    const entry0 = testEntriesOffset(blob);
    std.mem.writeInt(u32, blob[entry0 + 0 ..][0..4], 1, .little);
    std.mem.writeInt(u32, blob[entry0 + 4 ..][0..4], 0xFFFF_FFFF, .little);

    const reader = try Reader.init(blob);
    const view = reader.entry(0);
    try std.testing.expectEqualStrings("", view.mangled);
}

test "Reader.stringAt rejects an out-of-range struct reference and findByMangled stays safe (os-seam--01)" {
    var builder = Builder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.record(.{ .mangled = "Demo.run__0", .zap_module = "Demo", .zap_struct = "Demo", .zap_local = "run", .zap_arity = 0 });
    try builder.record(.{ .mangled = "IO.puts__1", .zap_module = "IO", .zap_struct = "IO", .zap_local = "puts", .zap_arity = 1 });

    const blob = try builder.encode();
    defer std.testing.allocator.free(blob);

    // Corrupt the FIRST sorted entry's zap_struct_offset (field 2, byte +8)
    // and zap_struct_length (field 3, byte +12) so the struct reference is
    // out of range while its length is non-zero (so the null short-circuit is
    // not taken). Entries are sorted by mangled name; "Demo.run__0" sorts
    // before "IO.puts__1", so entry 0 is Demo.
    const entry0 = testEntriesOffset(blob);
    std.mem.writeInt(u32, blob[entry0 + 8 ..][0..4], 0xDEAD_0000, .little);
    std.mem.writeInt(u32, blob[entry0 + 12 ..][0..4], 4, .little);

    const reader = try Reader.init(blob);
    // The binary search reads every probed entry's `mangled` via stringAt; the
    // corrupt struct reference on entry 0 must not OOB during the walk.
    const view = reader.entry(0);
    try std.testing.expect(view.zap_struct != null);
    try std.testing.expectEqualStrings("", view.zap_struct.?);
    // The intact second entry still resolves end-to-end.
    const io = reader.findByMangled("IO.puts__1") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("IO", io.zap_struct.?);
}

test "Reader decodes from a byte-aligned buffer regardless of alignment" {
    // Phase-2's crash printer maps the sidecar file via mmap, which
    // hands back a page-aligned buffer; tooling like \`zap-addr2line\`
    // reads the file into an arena-allocated \`[]u8\` whose alignment
    // is host-dependent. Exercise the by-offset decoder against a
    // deliberately byte-aligned buffer to make sure no future change
    // re-introduces a pointer-cast that would crash on those callers.
    var builder = Builder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.record(.{ .mangled = "Mod.fn__1", .zap_module = "Mod", .zap_struct = "Mod", .zap_local = "fn", .zap_arity = 1 });

    const blob = try builder.encode();
    defer std.testing.allocator.free(blob);

    // Allocate a byte slice and offset by one to force misalignment.
    const padded = try std.testing.allocator.alloc(u8, blob.len + 1);
    defer std.testing.allocator.free(padded);
    @memcpy(padded[1..], blob);

    const reader = try Reader.init(padded[1..]);
    const v = reader.findByMangled("Mod.fn__1") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Mod", v.zap_struct.?);
    try std.testing.expectEqualStrings("fn", v.zap_local);
    try std.testing.expectEqual(@as(u32, 1), v.zap_arity);
}

// ---------------------------------------------------------------------------
// Selected-incremental rebuild merge — Phase 0 Gap B
// ---------------------------------------------------------------------------
//
// The daemon's selected-update path only emits ZIR for the changed structs
// (plus, optionally, the synthetic root). The driver's in-memory builder
// therefore only collects symbol-table entries for those selected structs
// — a `Builder.encode()` from that driver would replace the on-disk
// sidecar with a strict *subset* of the real symbol set and erase every
// unchanged struct's entries from view. Phase-2's crash printer would
// then degrade to mangled symbols for every previously-built struct.
//
// `Builder.adoptFromSidecar` reads the prior sidecar and adopts every
// entry of a module (`zap_module`, null for the root's) that is NOT in
// the just-rebuilt selection — those entries are unchanged and remain
// authoritative. The selected build's freshly-recorded
// entries are kept in place. After this call, `encode()` produces a
// merged sidecar that is byte-deterministic and complete with respect
// to the unchanged baseline plus the selected rebuild.

test "Builder.adoptFromSidecar carries forward unchanged-struct entries" {
    // Baseline sidecar: full build covering three structs.
    var baseline = Builder.init(std.testing.allocator);
    defer baseline.deinit();
    try baseline.record(.{ .mangled = "Alpha.do__1", .zap_module = "Alpha", .zap_struct = "Alpha", .zap_local = "do", .zap_arity = 1 });
    try baseline.record(.{ .mangled = "Beta.run__0", .zap_module = "Beta", .zap_struct = "Beta", .zap_local = "run", .zap_arity = 0 });
    try baseline.record(.{ .mangled = "Gamma.work__2", .zap_module = "Gamma", .zap_struct = "Gamma", .zap_local = "work", .zap_arity = 2 });
    try baseline.record(.{ .mangled = "main", .zap_module = null, .zap_struct = "Gamma", .zap_local = "main", .zap_arity = 1 });
    const baseline_blob = try baseline.encode();
    defer std.testing.allocator.free(baseline_blob);

    // Selected rebuild that only re-emitted Beta. The driver collected
    // a single fresh entry for Beta — Alpha, Gamma, and the root
    // entry-point are untouched.
    var rebuilt = Builder.init(std.testing.allocator);
    defer rebuilt.deinit();
    try rebuilt.record(.{ .mangled = "Beta.run__0", .zap_module = "Beta", .zap_struct = "Beta", .zap_local = "run", .zap_arity = 0 });

    const selected_structs = [_][]const u8{"Beta"};
    try rebuilt.adoptFromSidecar(baseline_blob, &selected_structs, false);

    const merged_blob = try rebuilt.encode();
    defer std.testing.allocator.free(merged_blob);

    const reader = try Reader.init(merged_blob);
    try std.testing.expectEqual(@as(u32, 4), reader.entry_count);
    // Beta came from the new driver build (re-recorded), Alpha/Gamma/main
    // were adopted from the baseline sidecar.
    try std.testing.expect(reader.findByMangled("Alpha.do__1") != null);
    try std.testing.expect(reader.findByMangled("Beta.run__0") != null);
    try std.testing.expect(reader.findByMangled("Gamma.work__2") != null);
    try std.testing.expect(reader.findByMangled("main") != null);
}

test "Builder.adoptFromSidecar drops every entry from selected structs" {
    // Baseline has two functions in Beta. The rebuild dropped one of
    // them (renamed/deleted) and kept the other. The merged sidecar
    // must reflect the rebuild's view of Beta — the dropped function
    // must NOT be carried forward from the prior sidecar.
    var baseline = Builder.init(std.testing.allocator);
    defer baseline.deinit();
    try baseline.record(.{ .mangled = "Alpha.keep__0", .zap_module = "Alpha", .zap_struct = "Alpha", .zap_local = "keep", .zap_arity = 0 });
    try baseline.record(.{ .mangled = "Beta.stale__1", .zap_module = "Beta", .zap_struct = "Beta", .zap_local = "stale", .zap_arity = 1 });
    try baseline.record(.{ .mangled = "Beta.survivor__2", .zap_module = "Beta", .zap_struct = "Beta", .zap_local = "survivor", .zap_arity = 2 });
    const baseline_blob = try baseline.encode();
    defer std.testing.allocator.free(baseline_blob);

    var rebuilt = Builder.init(std.testing.allocator);
    defer rebuilt.deinit();
    try rebuilt.record(.{ .mangled = "Beta.survivor__2", .zap_module = "Beta", .zap_struct = "Beta", .zap_local = "survivor", .zap_arity = 2 });
    // Beta.stale was renamed/removed in this rebuild — must vanish.

    const selected_structs = [_][]const u8{"Beta"};
    try rebuilt.adoptFromSidecar(baseline_blob, &selected_structs, false);

    const merged_blob = try rebuilt.encode();
    defer std.testing.allocator.free(merged_blob);

    const reader = try Reader.init(merged_blob);
    try std.testing.expectEqual(@as(u32, 2), reader.entry_count);
    try std.testing.expect(reader.findByMangled("Alpha.keep__0") != null);
    try std.testing.expect(reader.findByMangled("Beta.survivor__2") != null);
    try std.testing.expect(reader.findByMangled("Beta.stale__1") == null);
}

test "Builder.adoptFromSidecar honors include_root flag for entry-point entries" {
    // When the synthetic root was part of the selected rebuild, the
    // baseline's root entries (those with a null `zap_module`, like the
    // entry function `Alpha.main`) must be dropped — the rebuild speaks
    // authoritatively for them. When the root was NOT in the rebuild,
    // they must be adopted, even if the struct that declares them was.
    var baseline = Builder.init(std.testing.allocator);
    defer baseline.deinit();
    try baseline.record(.{ .mangled = "Alpha.fn__0", .zap_module = "Alpha", .zap_struct = "Alpha", .zap_local = "fn", .zap_arity = 0 });
    try baseline.record(.{ .mangled = "main", .zap_module = null, .zap_struct = "Alpha", .zap_local = "main", .zap_arity = 1 });
    const baseline_blob = try baseline.encode();
    defer std.testing.allocator.free(baseline_blob);

    // Case 1: include_root = true and the rebuild re-emitted main.
    {
        var rebuilt = Builder.init(std.testing.allocator);
        defer rebuilt.deinit();
        try rebuilt.record(.{ .mangled = "main", .zap_module = null, .zap_struct = "Alpha", .zap_local = "main", .zap_arity = 1 });

        const selected_structs = [_][]const u8{};
        try rebuilt.adoptFromSidecar(baseline_blob, &selected_structs, true);

        const merged_blob = try rebuilt.encode();
        defer std.testing.allocator.free(merged_blob);
        const reader = try Reader.init(merged_blob);
        try std.testing.expectEqual(@as(u32, 2), reader.entry_count);
        try std.testing.expect(reader.findByMangled("Alpha.fn__0") != null);
        try std.testing.expect(reader.findByMangled("main") != null);
    }

    // Case 2: include_root = false — adopt the baseline's `main` entry
    // because the rebuild did not touch the root.
    {
        var rebuilt = Builder.init(std.testing.allocator);
        defer rebuilt.deinit();

        const selected_structs = [_][]const u8{"Alpha"};
        try rebuilt.adoptFromSidecar(baseline_blob, &selected_structs, false);

        const merged_blob = try rebuilt.encode();
        defer std.testing.allocator.free(merged_blob);
        const reader = try Reader.init(merged_blob);
        try std.testing.expectEqual(@as(u32, 1), reader.entry_count);
        // Alpha was selected but the rebuild recorded nothing — the
        // old Alpha entry must have been dropped (the rebuild is
        // authoritative for selected structs). main was untouched and
        // must remain.
        try std.testing.expect(reader.findByMangled("Alpha.fn__0") == null);
        try std.testing.expect(reader.findByMangled("main") != null);
    }
}

test "an entry round-trips the module it is emitted in apart from the struct that declares it" {
    // A specialization of `Mapper.pick_first` the monomorphizer placed in
    // its calling struct is emitted in `UseSite` but declared by `Mapper`.
    var builder = Builder.init(std.testing.allocator);
    defer builder.deinit();
    try builder.record(.{ .mangled = "UseSite.Mapper_colonpick__first(i64)__2", .zap_module = "UseSite", .zap_struct = "Mapper", .zap_local = "pick_first", .zap_arity = 2 });
    try builder.record(.{ .mangled = "Tool.Entry__Point.run__all__2", .zap_module = "Tool.Entry__Point", .zap_struct = "Tool.Entry_Point", .zap_local = "run_all", .zap_arity = 2 });
    // The program's entry function: a struct declares it, the root module
    // emits it.
    try builder.record(.{ .mangled = "main", .zap_module = null, .zap_struct = "Tool.Entry_Point", .zap_local = "main", .zap_arity = 1 });
    try builder.record(.{ .mangled = "run__script__0", .zap_module = null, .zap_struct = null, .zap_local = "run_script", .zap_arity = 0 });

    const blob = try builder.encode();
    defer std.testing.allocator.free(blob);
    const reader = try Reader.init(blob);

    const specialization = reader.findByMangled("UseSite.Mapper_colonpick__first(i64)__2") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("UseSite", specialization.zap_module orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("Mapper", specialization.zap_struct orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("pick_first", specialization.zap_local);

    const underscored = reader.findByMangled("Tool.Entry__Point.run__all__2") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Tool.Entry__Point", underscored.zap_module orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("Tool.Entry_Point", underscored.zap_struct orelse return error.TestUnexpectedResult);

    const entry_function = reader.findByMangled("main") orelse return error.TestUnexpectedResult;
    try std.testing.expect(entry_function.zap_module == null);
    try std.testing.expectEqualStrings("Tool.Entry_Point", entry_function.zap_struct orelse return error.TestUnexpectedResult);

    const top_level = reader.findByMangled("run__script__0") orelse return error.TestUnexpectedResult;
    try std.testing.expect(top_level.zap_module == null);
    try std.testing.expect(top_level.zap_struct == null);
}

test "Builder.adoptFromSidecar decides by the module an entry is emitted in, not the struct that declares it" {
    // Incremental selection names native modules (`ir.Function.struct_name`).
    // A cross-struct specialization belongs to its calling module, and an
    // underscored struct's module is its packed prefix (`Foo__Bar`), so
    // deciding by the declaring struct's source name would adopt a stale
    // copy beside the rebuilt one, or keep one the rebuild dropped.
    var baseline = Builder.init(std.testing.allocator);
    defer baseline.deinit();
    try baseline.record(.{ .mangled = "UseSite.Mapper_colonpick__first(i64)__2", .zap_module = "UseSite", .zap_struct = "Mapper", .zap_local = "pick_first", .zap_arity = 2 });
    try baseline.record(.{ .mangled = "UseSite.use__int__0", .zap_module = "UseSite", .zap_struct = "UseSite", .zap_local = "use_int", .zap_arity = 0 });
    try baseline.record(.{ .mangled = "Foo__Bar.stale__0", .zap_module = "Foo__Bar", .zap_struct = "Foo_Bar", .zap_local = "stale", .zap_arity = 0 });
    try baseline.record(.{ .mangled = "Mapper.keep__0", .zap_module = "Mapper", .zap_struct = "Mapper", .zap_local = "keep", .zap_arity = 0 });
    const baseline_blob = try baseline.encode();
    defer std.testing.allocator.free(baseline_blob);

    var rebuilt = Builder.init(std.testing.allocator);
    defer rebuilt.deinit();
    try rebuilt.record(.{ .mangled = "UseSite.Mapper_colonpick__first(i64)__2", .zap_module = "UseSite", .zap_struct = "Mapper", .zap_local = "pick_first", .zap_arity = 2 });
    try rebuilt.record(.{ .mangled = "UseSite.use__int__0", .zap_module = "UseSite", .zap_struct = "UseSite", .zap_local = "use_int", .zap_arity = 0 });

    const selected_modules = [_][]const u8{ "UseSite", "Foo__Bar" };
    try rebuilt.adoptFromSidecar(baseline_blob, &selected_modules, false);

    const merged_blob = try rebuilt.encode();
    defer std.testing.allocator.free(merged_blob);
    const reader = try Reader.init(merged_blob);
    try std.testing.expectEqual(@as(u32, 3), reader.entry_count);
    try std.testing.expect(reader.findByMangled("UseSite.Mapper_colonpick__first(i64)__2") != null);
    try std.testing.expect(reader.findByMangled("UseSite.use__int__0") != null);
    try std.testing.expect(reader.findByMangled("Mapper.keep__0") != null);
    try std.testing.expect(reader.findByMangled("Foo__Bar.stale__0") == null);
}

test "Builder.adoptFromSidecar tolerates empty / missing baseline blob" {
    var rebuilt = Builder.init(std.testing.allocator);
    defer rebuilt.deinit();
    try rebuilt.record(.{ .mangled = "Beta.run__0", .zap_module = "Beta", .zap_struct = "Beta", .zap_local = "run", .zap_arity = 0 });

    // A null baseline (no prior sidecar) is a valid first-build state;
    // the merge degrades to a pass-through. The resulting blob should
    // contain exactly what the rebuild collected.
    const selected_structs = [_][]const u8{"Beta"};
    try rebuilt.adoptFromSidecar(null, &selected_structs, false);

    const merged_blob = try rebuilt.encode();
    defer std.testing.allocator.free(merged_blob);
    const reader = try Reader.init(merged_blob);
    try std.testing.expectEqual(@as(u32, 1), reader.entry_count);
    try std.testing.expect(reader.findByMangled("Beta.run__0") != null);
}

test "Builder.adoptFromSidecar rejects a corrupt baseline blob" {
    var rebuilt = Builder.init(std.testing.allocator);
    defer rebuilt.deinit();
    try rebuilt.record(.{ .mangled = "Beta.run__0", .zap_module = "Beta", .zap_struct = "Beta", .zap_local = "run", .zap_arity = 0 });

    // A baseline with bad magic must fail the merge — the caller's
    // contract is to invalidate (delete) the sidecar in that case
    // rather than silently lose entries.
    const garbage = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const selected_structs = [_][]const u8{"Beta"};
    try std.testing.expectError(error.BadMagic, rebuilt.adoptFromSidecar(&garbage, &selected_structs, false));
}
