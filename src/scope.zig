const std = @import("std");
const ast = @import("ast.zig");
const ctfe = @import("ctfe.zig");

// ============================================================
// IDs — typed wrappers for type safety
// ============================================================

pub const ScopeId = u32;
pub const BindingId = u32;
pub const FunctionFamilyId = u32;
pub const MacroFamilyId = u32;
pub const TypeId = u32;
/// Index of a protocol in `ScopeGraph.protocols`.
pub const ProtocolId = u32;

pub const HygienicResolution = union(enum) {
    resolved: BindingId,
    absent,
    /// A maximal eligible candidate witnessing the conflict, never a
    /// resolved binding. Error reporting retrieves its competing definition
    /// with findBindingOutsideScopes. Keep the same scalar payload as the
    /// success case so diagnostics do not enlarge every valid lookup result.
    ambiguous: BindingId,
};

pub const PatternOccurrence = union(enum) {
    fresh_bind: BindingId,
    repeated_bind: BindingId,
    lexical_pin: BindingId,
    discard,
};

pub const FamilyKey = struct {
    name: ast.StringId,
    arity: u32,
};

// ============================================================
// ScopeSet — Flatt 2016 "Bindings as Sets of Scopes"
//
// Each identifier (binder or reference) carries a *set* of scopes
// rather than a single owning scope. Macro expansion adds and flips
// scopes asymmetrically: the macro-introduction scope tags template
// identifiers; the macro-use scope is added to user-supplied syntax
// on entry and flipped on exit, so identifiers from the user retain
// their original scope set while identifiers introduced by the macro
// pick up the macro-use scope.
//
// Resolution: among eligible same-named bindings, the winning scope
// set must include every other candidate's set. Cardinality alone
// cannot order incomparable sets. This distinguishes user-supplied
// `tmp` from macro-introduced `tmp` in the canonical swap example.
//
// Representation: sorted ArrayListUnmanaged. Sets are tiny in
// practice (fewer than 8 scopes for typical identifiers); a sorted
// array gives O(n+m) union/intersect with cache-friendly access and
// no allocator overhead per element. The sorted invariant lets `eq`
// run in O(n) and `subsetOf` run in O(n+m).
// ============================================================

pub const ScopeSet = struct {
    items: std.ArrayListUnmanaged(ScopeId) = .empty,

    pub const empty: ScopeSet = .{};

    pub fn deinit(self: *ScopeSet, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
    }

    pub fn isEmpty(self: ScopeSet) bool {
        return self.items.items.len == 0;
    }

    pub fn len(self: ScopeSet) usize {
        return self.items.items.len;
    }

    pub fn contains(self: ScopeSet, scope_id: ScopeId) bool {
        // Binary search the sorted slice.
        var lo: usize = 0;
        var hi: usize = self.items.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const v = self.items.items[mid];
            if (v == scope_id) return true;
            if (v < scope_id) lo = mid + 1 else hi = mid;
        }
        return false;
    }

    /// Take ownership of an unsorted scope list, canonicalizing it in place.
    ///
    /// Sorting once and compacting duplicates avoids the quadratic shifts of
    /// repeated sorted insertion while preserving the list's original capacity
    /// so `deinit` releases the exact allocation that was transferred.
    pub fn fromOwnedUnsorted(
        unsorted: *std.ArrayListUnmanaged(ScopeId),
    ) ScopeSet {
        std.sort.heap(
            ScopeId,
            unsorted.items,
            {},
            std.sort.asc(ScopeId),
        );

        var unique_len: usize = 0;
        for (unsorted.items) |scope_id| {
            if (unique_len == 0 or
                unsorted.items[unique_len - 1] != scope_id)
            {
                unsorted.items[unique_len] = scope_id;
                unique_len += 1;
            }
        }
        unsorted.items = unsorted.items[0..unique_len];

        const result = ScopeSet{ .items = unsorted.* };
        unsorted.* = .empty;
        return result;
    }

    /// Add `scope_id` to the set. Idempotent — re-adding a present
    /// scope is a no-op. Maintains the sorted invariant.
    pub fn add(self: *ScopeSet, allocator: std.mem.Allocator, scope_id: ScopeId) !void {
        const idx = self.lowerBound(scope_id);
        if (idx < self.items.items.len and self.items.items[idx] == scope_id) return;
        try self.items.insert(allocator, idx, scope_id);
    }

    /// Remove `scope_id` from the set. No-op when absent.
    pub fn remove(self: *ScopeSet, scope_id: ScopeId) void {
        const idx = self.lowerBound(scope_id);
        if (idx < self.items.items.len and self.items.items[idx] == scope_id) {
            _ = self.items.orderedRemove(idx);
        }
    }

    /// XOR `scope_id` into the set: present → removed, absent → added.
    /// This is Flatt's "flip-scope" operation. Used at the macro
    /// expansion boundary to give the asymmetric treatment of template
    /// vs user-supplied identifiers.
    pub fn flip(self: *ScopeSet, allocator: std.mem.Allocator, scope_id: ScopeId) !void {
        const idx = self.lowerBound(scope_id);
        if (idx < self.items.items.len and self.items.items[idx] == scope_id) {
            _ = self.items.orderedRemove(idx);
        } else {
            try self.items.insert(allocator, idx, scope_id);
        }
    }

    /// True iff `self ⊆ other`. Both sets are sorted, so a linear
    /// merge-style walk is O(self.len + other.len).
    pub fn subsetOf(self: ScopeSet, other: ScopeSet) bool {
        var i: usize = 0;
        var j: usize = 0;
        const a = self.items.items;
        const b = other.items.items;
        while (i < a.len) {
            if (j >= b.len) return false;
            if (a[i] == b[j]) {
                i += 1;
                j += 1;
            } else if (b[j] < a[i]) {
                j += 1;
            } else {
                return false; // a[i] not in b
            }
        }
        return true;
    }

    /// Set equality. Linear in length.
    pub fn eq(self: ScopeSet, other: ScopeSet) bool {
        const a = self.items.items;
        const b = other.items.items;
        if (a.len != b.len) return false;
        for (a, b) |x, y| {
            if (x != y) return false;
        }
        return true;
    }

    /// Allocate a fresh ScopeSet that is the intersection of `self`
    /// and `other`. Used by the resolver tie-break path.
    pub fn intersect(self: ScopeSet, other: ScopeSet, allocator: std.mem.Allocator) !ScopeSet {
        var result: ScopeSet = .{};
        const a = self.items.items;
        const b = other.items.items;
        var i: usize = 0;
        var j: usize = 0;
        while (i < a.len and j < b.len) {
            if (a[i] == b[j]) {
                try result.items.append(allocator, a[i]);
                i += 1;
                j += 1;
            } else if (a[i] < b[j]) {
                i += 1;
            } else {
                j += 1;
            }
        }
        return result;
    }

    /// Deep-clone the scope set so the result owns its storage.
    pub fn clone(self: ScopeSet, allocator: std.mem.Allocator) !ScopeSet {
        var result: ScopeSet = .{};
        try result.items.appendSlice(allocator, self.items.items);
        return result;
    }

    /// Find the insertion point that preserves sortedness.
    fn lowerBound(self: ScopeSet, scope_id: ScopeId) usize {
        var lo: usize = 0;
        var hi: usize = self.items.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.items.items[mid] < scope_id) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Returns the most specific scope in the set — the largest
    /// ScopeId, which by construction is the most recently created
    /// (and therefore innermost) scope. Used by lowering passes that
    /// want a single scope handle as a fallback resolution.
    pub fn primary(self: ScopeSet) ?ScopeId {
        const items = self.items.items;
        if (items.len == 0) return null;
        return items[items.len - 1];
    }

    pub fn slice(self: ScopeSet) []const ScopeId {
        return self.items.items;
    }
};

// ============================================================
// Scope
// ============================================================

pub const ScopeKind = enum {
    prelude,
    struct_scope,
    function,
    macro_clause,
    block,
    case_clause,
    macro_expansion,
    import,
};

pub const Scope = struct {
    id: ScopeId,
    parent: ?ScopeId,
    kind: ScopeKind,
    bindings: std.AutoHashMap(ast.StringId, BindingId),
    function_families: std.AutoHashMap(FamilyKey, FunctionFamilyId),
    macros: std.AutoHashMap(FamilyKey, MacroFamilyId),
    imports: std.ArrayList(ImportedScope),
    aliases: std.AutoHashMap(ast.StringId, ast.StringId),
    /// True once a staged refresh superseded this scope's declaration walk.
    /// Bindings living in a retired scope (or under one) belong to a
    /// substituted AST generation: scope-set resolution must not present
    /// them as candidates, otherwise the fresh walk's identically-stamped
    /// re-collection of the same declaration is indistinguishable from
    /// them and every reference goes ambiguous.
    retired: bool = false,

    pub fn init(allocator: std.mem.Allocator, id: ScopeId, parent: ?ScopeId, kind: ScopeKind) Scope {
        return .{
            .id = id,
            .parent = parent,
            .kind = kind,
            .bindings = std.AutoHashMap(ast.StringId, BindingId).init(allocator),
            .function_families = std.AutoHashMap(FamilyKey, FunctionFamilyId).init(allocator),
            .macros = std.AutoHashMap(FamilyKey, MacroFamilyId).init(allocator),
            .imports = .empty,
            .aliases = std.AutoHashMap(ast.StringId, ast.StringId).init(allocator),
        };
    }

    pub fn deinit(self: *Scope, allocator: std.mem.Allocator) void {
        self.bindings.deinit();
        self.function_families.deinit();
        self.macros.deinit();
        for (self.imports.items) |*imported_scope| {
            imported_scope.deinit(allocator);
        }
        self.imports.deinit(allocator);
        self.aliases.deinit();
    }
};

// ============================================================
// Imports
// ============================================================

pub const ImportedScope = struct {
    source_struct: ast.StructName,
    owns_source_struct_parts: bool = false,
    filter: ImportFilter,
    imported_families: std.AutoHashMap(FamilyKey, FunctionFamilyId),
    imported_types: std.AutoHashMap(ast.StringId, TypeId),
    /// True for the implicit Elixir-style `Kernel` auto-import that the
    /// collector injects into every struct. Explicit `use`/`import`
    /// declarations are NOT implicit. Macro/symbol resolution prefers
    /// explicit imports over the implicit Kernel one so a struct that
    /// `use`s a library defining a same-named macro (e.g. `use Zest.Case`,
    /// which defines `assert`/`reject`) sees the explicit import win the
    /// tie over any same-named Kernel macro. Without this, the auto-import
    /// — appended first, at scope-collection time, before any `use` in the
    /// struct body — would always out-rank explicit imports.
    is_implicit: bool = false,

    /// Free import-owned storage. `source_struct.parts` normally borrows AST
    /// storage and is only freed for synthesized imports that explicitly mark
    /// ownership.
    pub fn deinit(self: *ImportedScope, allocator: std.mem.Allocator) void {
        if (self.owns_source_struct_parts) {
            allocator.free(self.source_struct.parts);
        }
        self.filter.deinit(allocator);
        self.imported_families.deinit();
        self.imported_types.deinit();
    }
};

pub const ImportFilter = union(enum) {
    all,
    only: []const ImportEntry,
    except: []const ImportEntry,

    /// Free filter-owned entry slices. Entry names are interned ids and remain
    /// owned by the AST/string interner.
    pub fn deinit(self: ImportFilter, allocator: std.mem.Allocator) void {
        switch (self) {
            .all => {},
            .only, .except => |entries| {
                if (entries.len > 0) allocator.free(entries);
            },
        }
    }
};

pub const ImportEntry = struct {
    name: ast.StringId,
    arity: ?u32,
};

// ============================================================
// Function family
// ============================================================

pub const FunctionFamily = struct {
    id: FunctionFamilyId,
    scope_id: ScopeId,
    name: ast.StringId,
    arity: u32,
    clauses: std.ArrayList(FunctionClauseRef),
    visibility: ast.FunctionDecl.Visibility,
    /// Attributes attached to this function (@doc, @deprecated, etc.)
    attributes: std.ArrayListUnmanaged(Attribute) = .empty,
    /// Set by the target-aware CTFE attribute pass when this function's
    /// `@available_on(:cap, …)` (or its enclosing struct's) requires a
    /// capability this build's target lacks. A live reference then resolves
    /// to the `target_capability` diagnostic rather than executing. Null on
    /// native and whenever the target satisfies the requirement.
    gated_out: ?GatedOut = null,

    pub fn init(id: FunctionFamilyId, scope_id: ScopeId, name: ast.StringId, arity: u32, visibility: ast.FunctionDecl.Visibility) FunctionFamily {
        return .{
            .id = id,
            .scope_id = scope_id,
            .name = name,
            .arity = arity,
            .clauses = .empty,
            .visibility = visibility,
            .attributes = .empty,
        };
    }

    pub fn deinit(self: *FunctionFamily, allocator: std.mem.Allocator) void {
        self.clauses.deinit(allocator);
        deinitAttributes(allocator, &self.attributes);
    }
};

pub const FunctionClauseRef = struct {
    decl: *const ast.FunctionDecl,
    clause_index: u32,
};

// ============================================================
// Macro family
// ============================================================

pub const MacroFamily = struct {
    id: MacroFamilyId,
    scope_id: ScopeId,
    name: ast.StringId,
    arity: u32,
    clauses: std.ArrayList(FunctionClauseRef),
    /// Attributes attached to this macro (@doc, @debug, etc.)
    attributes: std.ArrayListUnmanaged(Attribute) = .empty,
    /// Capabilities this macro requires at compile time, populated by
    /// the static inference pass in `capability_inference.zig`. Each
    /// flag is set when the body — or a function/macro it transitively
    /// calls — invokes a capability-bearing intrinsic. The macro
    /// evaluator and CTFE interpreter consult this set to grant the
    /// matching permissions during expansion.
    required_caps: ctfe.CapabilitySet = .{},
    /// Per-family Flatt-2016 macro-introduction scope. Allocated lazily
    /// the first time a macro in this family is expanded, then reused
    /// for every subsequent expansion of any of its clauses. The
    /// asymmetric add/flip plumbing (`MacroEngine.expandMacroCall`)
    /// stamps this scope onto every identifier in the template body
    /// (including identifiers introduced by `quote { ... }`). Per-call
    /// `use_scope` lifetimes live alongside this on the engine, not
    /// here: the use_scope is allocated fresh per macro invocation and
    /// never cached, since two adjacent calls to the same macro must
    /// produce distinguishable scope-set marks for resolution.
    intro_scope: ?ScopeId = null,
    // NOTE: there is deliberately no `gated_out` here. A macro is
    // compile-time-only (it always runs on the host), so a macro-level
    // `@available_on` is a category error rejected by `ctfe.gateAvailableOn`
    // with a precise diagnostic — never silently marked. The capability a
    // macro's EXPANSION needs is gated through the expanded def/`:zig.`
    // reference at name resolution, which is the real safety boundary.

    pub fn init(id: MacroFamilyId, scope_id: ScopeId, name: ast.StringId, arity: u32) MacroFamily {
        return .{
            .id = id,
            .scope_id = scope_id,
            .name = name,
            .arity = arity,
            .clauses = .empty,
        };
    }

    pub fn deinit(self: *MacroFamily, allocator: std.mem.Allocator) void {
        self.clauses.deinit(allocator);
        deinitAttributes(allocator, &self.attributes);
    }
};

// ============================================================
// Binding
// ============================================================

pub const TypeProvenance = struct {
    type_id: u32,
    ownership: ast.Ownership = .shared,
    source_span: ast.SourceSpan,
};

pub const Binding = struct {
    id: BindingId,
    name: ast.StringId,
    scope_id: ScopeId,
    kind: BindingKind,
    span: ast.SourceSpan,
    type_id: ?TypeProvenance = null,
    /// Flatt-2016 hygiene scope set for this binding. Populated by the
    /// collector and macro engine when bindings are introduced; defaults
    /// to the empty set so non-hygiene callsites see the same behaviour
    /// as before. Resolution against this field happens through
    /// `ScopeGraph.resolveBindingByScopes`; the legacy scope-chain
    /// `resolveBinding` ignores it.
    scopes: ScopeSet = .empty,

    pub fn deinit(self: *Binding, allocator: std.mem.Allocator) void {
        self.scopes.deinit(allocator);
    }

    pub fn position(self: *const Binding) VariablePosition {
        return .{ .name = self.name, .source_id = self.span.source_id, .start = self.span.start };
    }
};

/// Where the source binds a variable. A node keeps its span through macro
/// expansion and desugar, so the position finds a variable again in every later
/// collection of the program, each of which gives it a new `BindingId`.
pub const VariablePosition = struct {
    name: ast.StringId,
    source_id: ?u32,
    start: u32,
};

pub const VariableSet = std.AutoArrayHashMapUnmanaged(VariablePosition, void);

pub const BindingKind = enum {
    variable,
    parameter,
    pattern_bind,
};

// ============================================================
// Type registration
// ============================================================

pub const TypeEntry = struct {
    id: TypeId,
    name: ast.StringId,
    scope_id: ScopeId,
    kind: TypeKind,
    params: []const ast.TypeParam,
    /// Where the admitted declaration was written: the "first defined
    /// here" location a refused duplicate claim points back at.
    /// `registerType` always records it; the zero span is the "no known
    /// location" value for entries built directly (unit-test fixtures).
    declaration_span: ast.SourceSpan = .{ .start = 0, .end = 0 },
    /// Type-level attributes (@doc, @deprecated, etc.)
    attributes: std.ArrayListUnmanaged(Attribute) = .empty,

    pub fn deinit(self: *TypeEntry, allocator: std.mem.Allocator) void {
        deinitAttributes(allocator, &self.attributes);
    }
};

/// The declaration that owns a name in the type-level namespace. Types
/// (data and nested structs, unions, aliases, opaques) and protocols share
/// that namespace: a `:: Name` annotation must denote exactly one of them.
pub const TypeLevelNameOwner = union(enum) {
    type: TypeId,
    protocol: ProtocolId,
};

/// Outcome of a type-level name claim (`ScopeGraph.registerType` or
/// `ScopeGraph.registerProtocol`), parameterized by the id the admitted
/// declaration receives.
pub fn TypeLevelNameClaim(comptime RegisteredId: type) type {
    return union(enum) {
        /// The name was free; the declaration now owns it.
        registered: RegisteredId,
        /// Another declaration already owns the name. Nothing was
        /// registered; the payload is the admitted owner.
        already_defined: TypeLevelNameOwner,
    };
}

/// Outcome of `ScopeGraph.registerType`.
pub const TypeClaim = TypeLevelNameClaim(TypeId);

/// Outcome of `ScopeGraph.registerProtocol`.
pub const ProtocolClaim = TypeLevelNameClaim(ProtocolId);

pub const TypeKind = union(enum) {
    type_alias: *const ast.TypeExpr,
    opaque_type: *const ast.TypeExpr,
    struct_type: *const ast.StructDecl,
    union_type: *const ast.UnionDecl,
};

// ============================================================
// Struct registration
// ============================================================

/// Records that a declaration is gated OUT for the current compilation
/// target — present in the scope graph (so name resolution can distinguish
/// "unavailable on this target" from "misspelled"), but unavailable because
/// the target lacks a capability the declaration's `@available_on(:cap, …)`
/// attribute requires. Set by the CTFE attribute pass
/// (`ctfe.evaluateComputedAttributes`, target-aware) when the decl's required
/// capability set is NOT a subset of the target's capability set
/// (`target_caps.capabilitiesForTarget`). Mirrors the `@native` precedent of a
/// "present-but-resolved-specially" marker on a scope entry.
///
/// A `null` `gated_out` (the common case, and ALWAYS on native, where every
/// capability is present) means the decl is fully available — zero behavior
/// change. When set, name resolution emits the distinct `target_capability`
/// diagnostic (naming `missing_cap` and the `@target` guard) instead of the
/// "I cannot find …" / did-you-mean path.
pub const GatedOut = struct {
    /// The first required capability atom (without the leading `:`) that the
    /// target lacks, in `target_caps.TargetCapability` declaration order. The
    /// diagnostic prints this (`needs capability :processes`). Borrowed
    /// static `@tagName` slice — no ownership.
    missing_cap: []const u8,
    /// The compilation target this decl is gated out for, as a human label
    /// (the `-Dtarget=` triple, or a resolved native triple). Borrowed for the
    /// program lifetime; the diagnostic prints it
    /// (`unavailable on \`wasm32-wasi\``).
    target_label: []const u8,
};

/// A compile-time attribute stored on a struct, type, protocol,
/// function, or macro.
///
/// Attributes are append-only at compile time. A single declared
/// `@name = value` produces one row; macros that call
/// `Struct.put_attribute(:name, value)` append additional rows.
/// When `accumulate` is true (set via `Struct.register_attribute`),
/// reads return the full accumulated list; otherwise reads return
/// the latest row's value.
///
/// `computed_value`, when non-null, is an owned deep `ctfe.ConstValue`
/// allocated with the scope graph's allocator. Attribute containers must
/// call `deinit` before discarding a row, and replacements must go
/// through `setComputedValueOwned` so the previous owned value is freed.
pub const Attribute = struct {
    name: ast.StringId,
    type_expr: ?*const ast.TypeExpr = null,
    value: ?*const ast.Expr = null,
    computed_value: ?ctfe.ConstValue = null,
    /// When true, multiple `put_attribute` calls accumulate; reads
    /// see the list of values in append order.
    accumulate: bool = false,

    pub fn deinit(self: *Attribute, allocator: std.mem.Allocator) void {
        self.clearComputedValue(allocator);
    }

    pub fn clearComputedValue(self: *Attribute, allocator: std.mem.Allocator) void {
        if (self.computed_value) |value| {
            ctfe.deinitConstValue(allocator, value);
            self.computed_value = null;
        }
    }

    /// Replace this row's owned computed value, freeing any prior owned
    /// value. Ownership of `value` transfers to the attribute immediately.
    pub fn setComputedValueOwned(
        self: *Attribute,
        allocator: std.mem.Allocator,
        value: ctfe.ConstValue,
    ) void {
        self.clearComputedValue(allocator);
        self.computed_value = value;
    }
};

/// Borrowed view returned from `ScopeGraph.getStructAttribute`.
///
/// `value` borrows stored `Attribute.computed_value` payloads. For
/// accumulating attributes, the top-level `.list` slice is an owned
/// shallow wrapper allocated by `getStructAttribute`; its elements still
/// borrow the stored values. Call `deinit` after importing or inspecting
/// the view. Do not call `ctfe.deinitConstValue` on this view.
pub const AttributeValueView = struct {
    value: ctfe.ConstValue,
    owned_list_wrapper: ?[]const ctfe.ConstValue = null,

    pub fn deinit(self: *AttributeValueView, allocator: std.mem.Allocator) void {
        if (self.owned_list_wrapper) |items| {
            if (items.len > 0) allocator.free(items);
        }
        self.* = .{ .value = .void };
    }
};

fn deinitAttributes(
    allocator: std.mem.Allocator,
    attributes: *std.ArrayListUnmanaged(Attribute),
) void {
    for (attributes.items) |*attr| {
        attr.deinit(allocator);
    }
    attributes.deinit(allocator);
}

pub const StructEntry = struct {
    name: ast.StructName,
    scope_id: ScopeId,
    decl: *const ast.StructDecl,
    /// Struct-level attributes (@doc, @author, etc.)
    attributes: std.ArrayListUnmanaged(Attribute) = .empty,
    /// Set by the target-aware CTFE attribute pass when a struct-level
    /// `@available_on(:cap, …)` requires a capability this build's target
    /// lacks. A struct-level gate gates the whole module: every member
    /// reference resolves to the `target_capability` diagnostic. Null on
    /// native and whenever the target satisfies the requirement.
    gated_out: ?GatedOut = null,

    pub fn deinit(self: *StructEntry, allocator: std.mem.Allocator) void {
        deinitAttributes(allocator, &self.attributes);
    }
};

pub const SourceFileEntry = struct {
    id: u32,
    path: []const u8,
    /// Source bytes for the file. Allows reflection callers to resolve
    /// span byte-offsets to 1-based line numbers without threading
    /// `compiler.SourceUnit` slices through every API. Empty when the
    /// caller registered only the path (legacy entry points).
    source: []const u8 = "",
};

// ============================================================
// Protocol and Impl entries
// ============================================================

pub const ProtocolEntry = struct {
    name: ast.StructName,
    scope_id: ScopeId,
    decl: *const ast.ProtocolDecl,
    attributes: std.ArrayListUnmanaged(Attribute) = .empty,

    pub fn deinit(self: *ProtocolEntry, allocator: std.mem.Allocator) void {
        deinitAttributes(allocator, &self.attributes);
    }
};

pub const ImplEntry = struct {
    protocol_name: ast.StructName,
    target_type: ast.StructName,
    scope_id: ScopeId,
    decl: *const ast.ImplDecl,
    is_private: bool,
};

// ============================================================
// Scope graph — the central store
// ============================================================

/// Compiler-recognised primitive runtime types. Each kind names a
/// runtime container the compiler must lower or dispatch specially
/// (e.g. List for flat-buffer sequence IR, Map for k/v-aware ZIR encoding,
/// Range for `in_range` literal switching, String for the byte-string
/// primitive, Tuple for heterogeneous product helpers). The Zap
/// stdlib structs that back these kinds opt in by writing a
/// `@native_type = "<kind>"` attribute on the struct declaration;
/// the collector scans those attributes and populates
/// `ScopeGraph.native_type_names`. Compiler passes that previously
/// string-compared struct names against hardcoded literals consult
/// the registry instead — that way the "is this struct the runtime
/// List type?" question is answered by the user-visible declaration
/// in `lib/list.zap`, not by a string literal embedded in the
/// compiler.
pub const NativeTypeKind = enum {
    list,
    map,
    range,
    string,
    tuple,

    pub fn fromName(name: []const u8) ?NativeTypeKind {
        if (std.mem.eql(u8, name, "list")) return .list;
        if (std.mem.eql(u8, name, "map")) return .map;
        if (std.mem.eql(u8, name, "range")) return .range;
        if (std.mem.eql(u8, name, "string")) return .string;
        if (std.mem.eql(u8, name, "tuple")) return .tuple;
        return null;
    }
};

pub const ScopeGraph = struct {
    allocator: std.mem.Allocator,
    scopes: std.ArrayList(Scope),
    bindings: std.ArrayList(Binding),
    families: std.ArrayList(FunctionFamily),
    macro_families: std.ArrayList(MacroFamily),
    types: std.ArrayList(TypeEntry),
    structs: std.ArrayList(StructEntry),
    source_files: std.ArrayList(SourceFileEntry),
    protocols: std.ArrayList(ProtocolEntry),
    impls: std.ArrayList(ImplEntry),
    prelude_scope: ScopeId,
    /// Maps (source_id, span.start) → scope_id, so the type checker can
    /// find the scope for function clauses and structs without mutating
    /// the AST. Uses a composite key to prevent collisions between
    /// AST nodes at the same byte offset in different source files.
    node_scope_map: std.AutoHashMap(u64, ScopeId),
    /// Maps type name (StringId) → TypeId for global type resolution.
    /// Written only by `registerType`; disjoint from
    /// `protocol_name_to_id` (see `typeLevelNameOwner`).
    type_name_to_id: std.AutoHashMap(ast.StringId, TypeId),
    /// Maps a protocol's canonical dotted name (StringId) → ProtocolId.
    /// Written only by `registerProtocol`; disjoint from
    /// `type_name_to_id` (see `typeLevelNameOwner`).
    protocol_name_to_id: std.AutoHashMap(ast.StringId, ProtocolId),
    /// Records the canonical semantic provenance of each pattern node in
    /// this exact AST generation. Pattern pointers are never serialized or
    /// reused across recollection because BindingId values are graph-local.
    pattern_occurrences: std.AutoHashMap(*const ast.Pattern, PatternOccurrence),
    /// Records, for each source reference expression in this exact AST
    /// generation, the lexical binding that was visible at that source
    /// position during authoritative source-order collection. A completed
    /// scope's name map only remembers the LATEST same-named binding, so
    /// this map is the only carrier of earlier-occurrence identity under
    /// sequential rebinding. References that do not resolve to a lexical
    /// binding (function references, struct names) are simply absent.
    /// Expression pointers are never serialized or reused across
    /// recollection because BindingId values are graph-local.
    reference_occurrences: std.AutoHashMap(*const ast.Expr, BindingId),
    /// Records the exact earlier-segment binding selected for each dynamic
    /// binary-size reference. The segment pointer identifies the source
    /// occurrence because one segment can carry at most one size reference;
    /// BindingId remains the canonical semantic authority. Like the other
    /// occurrence maps, these pointers and ids are generation-local.
    binary_size_occurrences: std.AutoHashMap(*const ast.BinarySegment, BindingId),
    /// Maps each NativeTypeKind to the StringId of the user-visible
    /// stdlib struct that opts in via `@native_type = "<kind>"`. Empty
    /// when no struct has registered for that kind. See `NativeTypeKind`
    /// for the design rationale.
    native_type_names: std.EnumArray(NativeTypeKind, ?ast.StringId),

    /// Build the composite key for node_scope_map from a SourceSpan.
    /// Encodes source_id in the high 32 bits and span.start in the low 32 bits.
    /// source_id=null maps to 0xFFFFFFFF to avoid colliding with real file IDs.
    pub fn spanKey(span: ast.SourceSpan) u64 {
        const sid: u64 = span.source_id orelse 0xFFFFFFFF;
        return (sid << 32) | @as(u64, span.start);
    }

    pub fn init(allocator: std.mem.Allocator) std.mem.Allocator.Error!ScopeGraph {
        var graph = ScopeGraph{
            .allocator = allocator,
            .scopes = .empty,
            .bindings = .empty,
            .families = .empty,
            .macro_families = .empty,
            .types = .empty,
            .structs = .empty,
            .source_files = .empty,
            .protocols = .empty,
            .impls = .empty,
            .prelude_scope = 0,
            .node_scope_map = std.AutoHashMap(u64, ScopeId).init(allocator),
            .type_name_to_id = std.AutoHashMap(ast.StringId, TypeId).init(allocator),
            .protocol_name_to_id = std.AutoHashMap(ast.StringId, ProtocolId).init(allocator),
            .pattern_occurrences = std.AutoHashMap(*const ast.Pattern, PatternOccurrence).init(allocator),
            .reference_occurrences = std.AutoHashMap(*const ast.Expr, BindingId).init(allocator),
            .binary_size_occurrences = std.AutoHashMap(*const ast.BinarySegment, BindingId).init(allocator),
            .native_type_names = std.EnumArray(NativeTypeKind, ?ast.StringId).initFill(null),
        };
        errdefer graph.deinit();

        // Create prelude scope as scope 0
        const prelude = Scope.init(allocator, 0, null, .prelude);
        try graph.scopes.append(allocator, prelude);
        return graph;
    }

    /// Record the user-visible stdlib struct that opts in to a native
    /// type kind via its `@native_type` attribute. Idempotent — calling
    /// twice with the same name is a no-op; calling twice with
    /// different names keeps the first registration so the compiler
    /// has a stable answer to `nativeTypeStructName`.
    pub fn registerNativeType(self: *ScopeGraph, kind: NativeTypeKind, name: ast.StringId) void {
        const slot = self.native_type_names.getPtr(kind);
        if (slot.*) |_| return;
        slot.* = name;
    }

    /// Return the StringId of the struct registered for `kind`, or
    /// null if no struct has opted in. Used by lookup helpers like
    /// `isNativeTypeName`.
    pub fn nativeTypeStructName(self: *const ScopeGraph, kind: NativeTypeKind) ?ast.StringId {
        return self.native_type_names.get(kind);
    }

    /// True iff `name` (a single-segment struct name's StringId) refers
    /// to the struct registered for `kind`. Replaces the old pattern of
    /// comparing the rendered name against a hardcoded literal like
    /// `"List"`, `"Map"`, `"Range"`, `"String"`.
    pub fn isNativeTypeName(self: *const ScopeGraph, kind: NativeTypeKind, name: ast.StringId) bool {
        const registered = self.nativeTypeStructName(kind) orelse return false;
        return registered == name;
    }

    /// Convenience: identify the native-type kind for a given struct
    /// name, if any. Returns null when the name isn't a registered
    /// native type.
    pub fn classifyNativeType(self: *const ScopeGraph, name: ast.StringId) ?NativeTypeKind {
        for (std.enums.values(NativeTypeKind)) |kind| {
            if (self.native_type_names.get(kind)) |registered| {
                if (registered == name) return kind;
            }
        }
        return null;
    }

    pub fn deinit(self: *ScopeGraph) void {
        for (self.scopes.items) |*s| {
            s.deinit(self.allocator);
        }
        self.scopes.deinit(self.allocator);
        for (self.bindings.items) |*binding| {
            binding.deinit(self.allocator);
        }
        self.bindings.deinit(self.allocator);
        for (self.families.items) |*f| {
            f.deinit(self.allocator);
        }
        self.families.deinit(self.allocator);
        for (self.macro_families.items) |*m| {
            m.deinit(self.allocator);
        }
        self.macro_families.deinit(self.allocator);
        for (self.types.items) |*t| {
            t.deinit(self.allocator);
        }
        self.types.deinit(self.allocator);
        for (self.structs.items) |*s| {
            s.deinit(self.allocator);
        }
        self.structs.deinit(self.allocator);
        self.source_files.deinit(self.allocator);
        for (self.protocols.items) |*p| {
            p.deinit(self.allocator);
        }
        self.protocols.deinit(self.allocator);
        self.impls.deinit(self.allocator);
        self.node_scope_map.deinit();
        self.type_name_to_id.deinit();
        self.protocol_name_to_id.deinit();
        self.pattern_occurrences.deinit();
        self.reference_occurrences.deinit();
        self.binary_size_occurrences.deinit();
    }

    pub fn createScope(self: *ScopeGraph, parent: ?ScopeId, kind: ScopeKind) !ScopeId {
        const id: ScopeId = @intCast(self.scopes.items.len);
        const s = Scope.init(self.allocator, id, parent, kind);
        try self.scopes.append(self.allocator, s);
        return id;
    }

    /// Mark a scope as superseded by a staged refresh. Bindings under it
    /// stop being scope-set resolution candidates; see `Scope.retired`.
    pub fn retireScope(self: *ScopeGraph, scope_id: ScopeId) void {
        self.getScopeMut(scope_id).retired = true;
    }

    /// Whether `scope_id` or any of its ancestors was retired by a staged
    /// refresh.
    pub fn scopeChainRetired(self: *const ScopeGraph, scope_id: ScopeId) bool {
        var current: ?ScopeId = scope_id;
        while (current) |sid| {
            const s = self.getScope(sid);
            if (s.retired) return true;
            current = s.parent;
        }
        return false;
    }

    /// Whether `candidate_scope` encloses `reference_scope` — it is either
    /// `reference_scope` itself or one of its ancestors. This is the "is in
    /// scope at" relation: a reference can only ever name a binding whose
    /// scope encloses the reference's own.
    pub fn scopeEncloses(
        self: *const ScopeGraph,
        candidate_scope: ScopeId,
        reference_scope: ScopeId,
    ) bool {
        var current: ?ScopeId = reference_scope;
        while (current) |sid| {
            if (sid == candidate_scope) return true;
            current = self.getScope(sid).parent;
        }
        return false;
    }

    pub fn getScope(self: *const ScopeGraph, id: ScopeId) *const Scope {
        return &self.scopes.items[id];
    }

    pub fn getScopeMut(self: *ScopeGraph, id: ScopeId) *Scope {
        return &self.scopes.items[id];
    }

    pub fn createBinding(self: *ScopeGraph, name: ast.StringId, scope_id: ScopeId, kind: BindingKind, span: ast.SourceSpan) !BindingId {
        return self.createBindingWithScopes(name, scope_id, kind, span, .empty);
    }

    pub fn recordPatternOccurrence(
        self: *ScopeGraph,
        pattern: *const ast.Pattern,
        occurrence: PatternOccurrence,
    ) (std.mem.Allocator.Error || error{ConflictingPatternOccurrence})!void {
        const entry = try self.pattern_occurrences.getOrPut(pattern);
        if (!entry.found_existing) {
            entry.value_ptr.* = occurrence;
            return;
        }
        if (!std.meta.eql(entry.value_ptr.*, occurrence)) {
            return error.ConflictingPatternOccurrence;
        }
    }

    pub fn patternOccurrence(
        self: *const ScopeGraph,
        pattern: *const ast.Pattern,
    ) ?PatternOccurrence {
        return self.pattern_occurrences.get(pattern);
    }

    /// Record the lexical binding visible at a source reference during
    /// authoritative source-order collection. Re-recording the same
    /// identity is idempotent; a contradiction means two collection walks
    /// disagreed about the same AST generation and must fail loudly
    /// rather than let either walk silently win.
    pub fn recordReferenceOccurrence(
        self: *ScopeGraph,
        reference: *const ast.Expr,
        binding_id: BindingId,
    ) (std.mem.Allocator.Error || error{ConflictingReferenceOccurrence})!void {
        const entry = try self.reference_occurrences.getOrPut(reference);
        if (!entry.found_existing) {
            entry.value_ptr.* = binding_id;
            return;
        }
        if (entry.value_ptr.* != binding_id) {
            return error.ConflictingReferenceOccurrence;
        }
    }

    /// The lexical binding recorded for a source reference, or null when
    /// the reference does not name a lexical binding in this generation.
    pub fn referenceOccurrence(
        self: *const ScopeGraph,
        reference: *const ast.Expr,
    ) ?BindingId {
        return self.reference_occurrences.get(reference);
    }

    /// Record the canonical binding selected for one binary segment's dynamic
    /// size reference. Re-recording the same identity is idempotent; a
    /// contradiction means collection disagreed about one AST generation.
    pub fn recordBinarySizeOccurrence(
        self: *ScopeGraph,
        segment: *const ast.BinarySegment,
        binding_id: BindingId,
    ) (std.mem.Allocator.Error || error{ConflictingBinarySizeOccurrence})!void {
        const entry = try self.binary_size_occurrences.getOrPut(segment);
        if (!entry.found_existing) {
            entry.value_ptr.* = binding_id;
            return;
        }
        if (entry.value_ptr.* != binding_id) {
            return error.ConflictingBinarySizeOccurrence;
        }
    }

    /// Return the exact earlier-segment binding selected for this binary-size
    /// occurrence, or null when the segment has no recorded size authority.
    pub fn binarySizeOccurrence(
        self: *const ScopeGraph,
        segment: *const ast.BinarySegment,
    ) ?BindingId {
        return self.binary_size_occurrences.get(segment);
    }

    /// The variables that the collected program uses: a reference that the
    /// collector resolved names them. That is a read, a lexical pin, a repeat of
    /// the name in its pattern, or the size of a binary segment. The caller owns
    /// the set.
    pub fn usedVariables(self: *const ScopeGraph, allocator: std.mem.Allocator) std.mem.Allocator.Error!VariableSet {
        var used: VariableSet = .empty;
        errdefer used.deinit(allocator);
        var reads = self.reference_occurrences.valueIterator();
        while (reads.next()) |binding_id| try used.put(allocator, self.bindings.items[binding_id.*].position(), {});
        var patterns = self.pattern_occurrences.valueIterator();
        while (patterns.next()) |occurrence| switch (occurrence.*) {
            .lexical_pin, .repeated_bind => |binding_id| try used.put(allocator, self.bindings.items[binding_id].position(), {}),
            .fresh_bind, .discard => {},
        };
        var sizes = self.binary_size_occurrences.valueIterator();
        while (sizes.next()) |binding_id| try used.put(allocator, self.bindings.items[binding_id.*].position(), {});
        return used;
    }

    /// The variables that the collected program binds and never uses, in the
    /// order it binds them. Those of a macro are left out: a macro uses them
    /// through `unquote`, which is not collected. The caller owns the set.
    pub fn unusedVariables(self: *const ScopeGraph, allocator: std.mem.Allocator) std.mem.Allocator.Error!VariableSet {
        var used = try self.usedVariables(allocator);
        defer used.deinit(allocator);
        var unused: VariableSet = .empty;
        errdefer unused.deinit(allocator);
        for (self.bindings.items) |*binding| {
            if (used.contains(binding.position()) or self.isInMacro(binding.scope_id)) continue;
            try unused.put(allocator, binding.position(), {});
        }
        return unused;
    }

    fn isInMacro(self: *const ScopeGraph, scope_id: ScopeId) bool {
        var current: ?ScopeId = scope_id;
        while (current) |id| : (current = self.getScope(id).parent) {
            if (self.getScope(id).kind == .macro_clause) return true;
        }
        return false;
    }

    /// Drop a pattern's recorded occurrence. Only staged refresh
    /// re-collection may use this, immediately before re-recording the
    /// node under its substituted declaration.
    pub fn removePatternOccurrence(
        self: *ScopeGraph,
        pattern: *const ast.Pattern,
    ) void {
        _ = self.pattern_occurrences.remove(pattern);
    }

    /// Drop a source reference's recorded occurrence. Only staged refresh
    /// re-collection may use this, immediately before re-recording the
    /// node under its substituted declaration.
    pub fn removeReferenceOccurrence(
        self: *ScopeGraph,
        reference: *const ast.Expr,
    ) void {
        _ = self.reference_occurrences.remove(reference);
    }

    /// Drop a binary-size occurrence immediately before staged refresh
    /// re-collection records the substituted declaration's authority.
    pub fn removeBinarySizeOccurrence(
        self: *ScopeGraph,
        segment: *const ast.BinarySegment,
    ) void {
        _ = self.binary_size_occurrences.remove(segment);
    }

    /// Create a binding with an explicit hygiene scope set (Flatt 2016).
    /// The set is cloned so callers can free their input. The lexical
    /// `scope_id` is preserved separately for the lexical-chain resolver
    /// (`resolveBinding`); the new `resolveBindingByScopes` consults the
    /// scope set instead.
    pub fn createBindingWithScopes(
        self: *ScopeGraph,
        name: ast.StringId,
        scope_id: ScopeId,
        kind: BindingKind,
        span: ast.SourceSpan,
        scopes: ScopeSet,
    ) !BindingId {
        const id: BindingId = @intCast(self.bindings.items.len);
        var cloned = try scopes.clone(self.allocator);
        var cloned_transferred = false;
        errdefer if (!cloned_transferred) cloned.deinit(self.allocator);

        try self.bindings.append(self.allocator, .{
            .id = id,
            .name = name,
            .scope_id = scope_id,
            .kind = kind,
            .span = span,
            .scopes = cloned,
        });
        cloned_transferred = true;
        try self.getScopeMut(scope_id).bindings.put(name, id);
        return id;
    }

    pub fn createFamily(self: *ScopeGraph, scope_id: ScopeId, name: ast.StringId, arity: u32, visibility: ast.FunctionDecl.Visibility) !FunctionFamilyId {
        const id: FunctionFamilyId = @intCast(self.families.items.len);
        const family = FunctionFamily.init(id, scope_id, name, arity, visibility);
        try self.families.append(self.allocator, family);
        const key = FamilyKey{ .name = name, .arity = arity };
        try self.getScopeMut(scope_id).function_families.put(key, id);
        return id;
    }

    pub fn getFamily(self: *const ScopeGraph, id: FunctionFamilyId) *const FunctionFamily {
        return &self.families.items[id];
    }

    /// Whether any clause of family `id` declares `where` bounds.
    pub fn familyHasTypeBounds(self: *const ScopeGraph, id: FunctionFamilyId) bool {
        for (self.getFamily(id).clauses.items) |clause_ref| {
            if (clause_ref.clause_index >= clause_ref.decl.clauses.len) continue;
            if (clause_ref.decl.clauses[clause_ref.clause_index].type_bounds.len > 0) return true;
        }
        return false;
    }

    pub fn getFamilyMut(self: *ScopeGraph, id: FunctionFamilyId) *FunctionFamily {
        return &self.families.items[id];
    }

    pub fn createMacroFamily(self: *ScopeGraph, scope_id: ScopeId, name: ast.StringId, arity: u32) !MacroFamilyId {
        const id: MacroFamilyId = @intCast(self.macro_families.items.len);
        const family = MacroFamily.init(id, scope_id, name, arity);
        try self.macro_families.append(self.allocator, family);
        const key = FamilyKey{ .name = name, .arity = arity };
        try self.getScopeMut(scope_id).macros.put(key, id);
        return id;
    }

    /// The declaration that owns `name` in the type-level namespace, or
    /// null when the name is free. This is the single ownership authority
    /// every type-level claim consults: types (data and nested structs,
    /// unions, aliases, opaques) and protocols share one namespace, so a
    /// `:: Name` annotation denotes exactly one declaration. The two
    /// indices it reads are disjoint by construction — `registerType` and
    /// `registerProtocol`, their only writers, both refuse a name this
    /// reports as owned.
    pub fn typeLevelNameOwner(self: *const ScopeGraph, name: ast.StringId) ?TypeLevelNameOwner {
        if (self.type_name_to_id.get(name)) |type_id| return .{ .type = type_id };
        if (self.protocol_name_to_id.get(name)) |protocol_id| return .{ .protocol = protocol_id };
        return null;
    }

    /// Where the admitted owner of a type-level name was declared: the
    /// "first defined here" location a refused claim points back at.
    pub fn typeLevelNameOwnerSpan(self: *const ScopeGraph, owner: TypeLevelNameOwner) ast.SourceSpan {
        return switch (owner) {
            .type => |type_id| self.types.items[type_id].declaration_span,
            .protocol => |protocol_id| self.protocols.items[protocol_id].decl.meta.span,
        };
    }

    /// Claim `name` for one type declaration (data and nested structs,
    /// unions, aliases, opaques). Exactly one declaration owns a
    /// type-level name, the first one admitted (`typeLevelNameOwner`): a
    /// later claim — by another type or against a protocol that owns the
    /// name — is refused with the owner and mutates nothing, so a
    /// declaration can never silently replace another's identity.
    pub fn registerType(
        self: *ScopeGraph,
        name: ast.StringId,
        scope_id: ScopeId,
        kind: TypeKind,
        params: []const ast.TypeParam,
        declaration_span: ast.SourceSpan,
    ) !TypeClaim {
        if (self.typeLevelNameOwner(name)) |owner| return .{ .already_defined = owner };
        try self.type_name_to_id.ensureUnusedCapacity(1);
        const id: TypeId = @intCast(self.types.items.len);
        try self.types.append(self.allocator, .{
            .id = id,
            .name = name,
            .scope_id = scope_id,
            .kind = kind,
            .params = params,
            .declaration_span = declaration_span,
            .attributes = .empty,
        });
        self.type_name_to_id.putAssumeCapacityNoClobber(name, id);
        return .{ .registered = id };
    }

    /// Claim `name` — the protocol's canonical dotted name — for one
    /// protocol declaration, in the same type-level namespace as
    /// `registerType`. A name already owned by a type or another protocol
    /// is refused with the owner and nothing is registered.
    pub fn registerProtocol(self: *ScopeGraph, name: ast.StringId, entry: ProtocolEntry) !ProtocolClaim {
        if (self.typeLevelNameOwner(name)) |owner| return .{ .already_defined = owner };
        try self.protocol_name_to_id.ensureUnusedCapacity(1);
        const id: ProtocolId = @intCast(self.protocols.items.len);
        try self.protocols.append(self.allocator, entry);
        self.protocol_name_to_id.putAssumeCapacityNoClobber(name, id);
        return .{ .registered = id };
    }

    /// Look up a type by its interned name string ID.
    pub fn resolveTypeByName(self: *const ScopeGraph, name: ast.StringId) ?TypeId {
        return self.type_name_to_id.get(name);
    }

    /// The type that source means by `name`: the type of that full name, or, for
    /// `Outer.Inner`, the type `Inner` declared in the struct `Outer`, which is
    /// registered as `Inner` alone. The last part of a name never stands for the
    /// whole name, which it can share with any number of other types.
    pub fn resolveTypeByStructName(
        self: *const ScopeGraph,
        allocator: std.mem.Allocator,
        interner: *ast.StringInterner,
        name: ast.StructName,
    ) std.mem.Allocator.Error!?TypeId {
        if (name.parts.len == 0) return null;
        return self.resolveTypeByWrittenName(interner, try name.internDotted(allocator, interner));
    }

    /// `resolveTypeByStructName` for a name that is one text, dots and all, the
    /// way a type annotation has it.
    pub fn resolveTypeByWrittenName(self: *const ScopeGraph, interner: *const ast.StringInterner, name: ast.StringId) ?TypeId {
        if (self.resolveTypeByName(name)) |type_id| return type_id;

        const text = interner.get(name);
        const last_dot = std.mem.lastIndexOfScalar(u8, text, '.') orelse return null;
        const inner_name = interner.lookupExisting(text[last_dot + 1 ..]) orelse return null;
        const nested_type_id = self.resolveTypeByName(inner_name) orelse return null;
        const nested = &self.types.items[nested_type_id];
        for (self.structs.items) |*entry| {
            if (entry.scope_id != nested.scope_id) continue;
            // The type of `Outer` itself is registered in the same scope.
            const is_outer_itself = nested.kind == .struct_type and nested.kind.struct_type == entry.decl;
            const is_named_outer = entry.name.dottedEquals(interner, text[0..last_dot]);
            return if (is_named_outer and !is_outer_itself) nested_type_id else null;
        }
        return null;
    }

    /// The struct that `decl` extends, or null when it extends none, or one that
    /// does not exist, which the collector reports.
    pub fn parentStruct(
        self: *const ScopeGraph,
        allocator: std.mem.Allocator,
        interner: *ast.StringInterner,
        decl: *const ast.StructDecl,
    ) std.mem.Allocator.Error!?*const ast.StructDecl {
        const type_id = (try self.resolveTypeByStructName(allocator, interner, decl.parent orelse return null)) orelse return null;
        return switch (self.types.items[type_id].kind) {
            .struct_type => |parent| parent,
            else => null,
        };
    }

    /// What a name is meant to name, for the message about one that does not. A
    /// struct is meant where its fields are: in a literal, an update, a pattern
    /// and after `extends`.
    pub const NamedKind = enum { type, struct_with_fields, protocol };

    /// What to say about `name`, which names no `kind`: what it names instead,
    /// the full names that end in its last word, or null. The caller owns the
    /// text.
    pub fn unknownNameHelp(
        self: *const ScopeGraph,
        allocator: std.mem.Allocator,
        interner: *ast.StringInterner,
        kind: NamedKind,
        name: []const u8,
    ) std.mem.Allocator.Error!?[]const u8 {
        if (self.whatIsNamed(interner, kind, name)) |what| return try std.fmt.allocPrint(allocator, "`{s}` {s}", .{ name, what });

        const last_word = name[if (std.mem.lastIndexOfScalar(u8, name, '.')) |last_dot| last_dot + 1 else 0..];
        var full_names: std.ArrayListUnmanaged(ast.StringId) = .empty;
        defer full_names.deinit(allocator);
        if (kind != .protocol) {
            for (self.structs.items) |entry| {
                if (endsInWord(interner, entry.name, last_word)) try full_names.append(allocator, try entry.name.internDotted(allocator, interner));
            }
            for (self.types.items) |entry| {
                const type_name = interner.get(entry.name);
                const word_start = if (std.mem.lastIndexOfScalar(u8, type_name, '.')) |last_dot| last_dot + 1 else 0;
                if (!std.mem.eql(u8, type_name[word_start..], last_word)) continue;
                // A struct type is among the structs already.
                if (std.mem.indexOfScalar(ast.StringId, full_names.items, entry.name) == null) try full_names.append(allocator, entry.name);
            }
        }
        for (self.protocols.items) |entry| {
            if (endsInWord(interner, entry.name, last_word)) try full_names.append(allocator, try entry.name.internDotted(allocator, interner));
        }
        if (full_names.items.len == 0) {
            if (kind == .protocol or ast.MacroSpliceKind.fromSyntaxName(name) == null) return null;
            return try std.fmt.allocPrint(allocator, "`{s}` is a kind of syntax, which only a macro takes and returns{s}", .{
                name,
                if (kind == .type) "; write `any` for a value of every type" else "",
            });
        }

        var text: std.ArrayListUnmanaged(u8) = .empty;
        errdefer text.deinit(allocator);
        try text.appendSlice(allocator, "did you mean ");
        for (full_names.items, 0..) |full_name, index| {
            if (index > 0) try text.appendSlice(allocator, if (index + 1 == full_names.items.len) " or " else ", ");
            try text.print(allocator, "`{s}`", .{interner.get(full_name)});
        }
        try text.append(allocator, '?');
        return try text.toOwnedSlice(allocator);
    }

    /// What `name`, which names no `kind`, is instead, or null when nothing has
    /// that name.
    fn whatIsNamed(self: *const ScopeGraph, interner: *const ast.StringInterner, kind: NamedKind, name: []const u8) ?[]const u8 {
        for (self.protocols.items) |entry| {
            if (entry.name.dottedEquals(interner, name)) return "is a protocol";
        }
        const name_id = interner.lookupExisting(name) orelse return null;
        if (self.resolveTypeByWrittenName(interner, name_id)) |type_id| {
            return switch (self.types.items[type_id].kind) {
                .struct_type => "is a struct",
                .union_type => if (kind == .protocol) "is a union" else "is a union, not a struct",
                .type_alias => if (kind == .protocol) "is an alias of a type" else "is an alias of a type, not a struct",
                .opaque_type => if (kind == .protocol) "is an opaque type" else "is an opaque type, not a struct",
            };
        }
        if (!self.isStructOfFunctions(interner, name)) return null;
        return switch (kind) {
            .type => "holds only functions, so no value has that type",
            .struct_with_fields => "has no fields",
            .protocol => "is a struct",
        };
    }

    /// Whether `name` is the full name of a struct that is no type, since it has
    /// no fields.
    pub fn isStructOfFunctions(self: *const ScopeGraph, interner: *const ast.StringInterner, name: []const u8) bool {
        const name_id = interner.lookupExisting(name) orelse return false;
        if (self.resolveTypeByWrittenName(interner, name_id) != null) return false;
        for (self.structs.items) |entry| {
            if (entry.name.dottedEquals(interner, name)) return true;
        }
        return false;
    }

    fn endsInWord(interner: *const ast.StringInterner, name: ast.StructName, word: []const u8) bool {
        return name.parts.len > 0 and std.mem.eql(u8, interner.get(name.parts[name.parts.len - 1]), word);
    }

    pub fn registerStruct(self: *ScopeGraph, name: ast.StructName, scope_id: ScopeId, decl: *const ast.StructDecl) !void {
        try self.structs.append(self.allocator, .{
            .name = name,
            .scope_id = scope_id,
            .decl = decl,
        });
    }

    /// Record the source path assigned to a parser source id. Reflection
    /// APIs use this to answer path-scoped source graph queries without
    /// guessing from struct names.
    pub fn registerSourceFile(self: *ScopeGraph, source_id: u32, path: []const u8) !void {
        try self.registerSourceFileWithContent(source_id, path, "");
    }

    /// Like `registerSourceFile`, but also stashes the source bytes so
    /// reflection callers can compute line numbers from span offsets.
    pub fn registerSourceFileWithContent(
        self: *ScopeGraph,
        source_id: u32,
        path: []const u8,
        source: []const u8,
    ) !void {
        for (self.source_files.items) |*entry| {
            if (entry.id == source_id) {
                entry.path = path;
                if (source.len > 0) entry.source = source;
                return;
            }
        }
        try self.source_files.append(self.allocator, .{
            .id = source_id,
            .path = path,
            .source = source,
        });
    }

    pub fn sourcePathById(self: *const ScopeGraph, source_id: u32) ?[]const u8 {
        for (self.source_files.items) |entry| {
            if (entry.id == source_id) return entry.path;
        }
        return null;
    }

    /// Return the registered source bytes for `source_id`, or an empty
    /// slice when the file was registered without content (older entry
    /// points). Reflection helpers use this to convert span byte offsets
    /// into 1-based line numbers.
    pub fn sourceContentById(self: *const ScopeGraph, source_id: u32) []const u8 {
        for (self.source_files.items) |entry| {
            if (entry.id == source_id) return entry.source;
        }
        return "";
    }

    /// Resolve a clause's owning scope. Prefers `meta.scope_id` (set
    /// directly by the collector — unambiguous even for macro-generated
    /// clauses with synthetic spans) over `node_scope_map` (which keys
    /// on span and collides whenever multiple clauses share the
    /// span 0:0 produced by macro expansion). Source-written clauses
    /// have both consistently set, so the priority change is a no-op
    /// for them and the fix only matters for macro-generated code.
    pub fn resolveClauseScope(self: *const ScopeGraph, meta: ast.NodeMeta) ?ScopeId {
        if (meta.scope_id != 0) return meta.scope_id;
        return self.node_scope_map.get(spanKey(meta.span));
    }

    /// Look up a binding by name, walking up the scope chain.
    pub fn resolveBinding(self: *const ScopeGraph, scope_id: ScopeId, name: ast.StringId) ?BindingId {
        var current: ?ScopeId = scope_id;
        while (current) |sid| {
            const scope = self.getScope(sid);
            if (scope.bindings.get(name)) |bid| {
                return bid;
            }
            current = scope.parent;
        }
        return null;
    }

    /// Resolve an eligible binding whose scope set includes every other
    /// eligible candidate's set. Candidates must be lexically visible and
    /// carry a nonempty subset of the reference's scopes. Incomparable sets
    /// are ambiguous even when their cardinalities differ.
    ///
    /// Bindings with the same winning set retain source-order shadowing:
    /// the most recently collected binding wins. Absence and ambiguity stay
    /// distinct so callers only fall back lexically after genuine absence.
    pub fn resolveBindingByScopesStrict(
        self: *const ScopeGraph,
        scope_id: ScopeId,
        reference_scopes: ScopeSet,
        name: ast.StringId,
    ) HygienicResolution {
        var largest_binding: ?BindingId = null;
        var largest_scopes = ScopeSet.empty;
        var needs_inclusion_proof = false;
        for (self.bindings.items) |*binding| {
            if (!self.bindingMatchesHygienicReference(binding, scope_id, reference_scopes, name)) continue;
            // A greatest set, if one exists, has maximum cardinality.
            // Choose the last maximum so equal-set rebinding keeps the
            // source-order winner. Until incomparable sets appear, the
            // selected set provably includes every candidate seen so far.
            if (binding.scopes.len() >= largest_scopes.len()) {
                if (!needs_inclusion_proof and !largest_scopes.subsetOf(binding.scopes)) {
                    needs_inclusion_proof = true;
                }
                largest_binding = binding.id;
                largest_scopes = binding.scopes;
            } else if (!needs_inclusion_proof and !binding.scopes.subsetOf(largest_scopes)) {
                needs_inclusion_proof = true;
            }
        }
        const binding_id = largest_binding orelse return .absent;

        // Nested sets need only the first scan. After incomparable sets,
        // a later candidate may dominate all of them; prove that before
        // resolving. Equality with the reference set is itself sufficient
        // proof because every eligible candidate is its subset.
        if (needs_inclusion_proof and largest_scopes.len() < reference_scopes.len()) {
            if (self.findBindingOutsideScopes(scope_id, reference_scopes, name, largest_scopes) != null) {
                return .{ .ambiguous = binding_id };
            }
        }
        return .{ .resolved = binding_id };
    }

    /// Find a greatest-cardinality eligible binding not included in the
    /// candidate's scope set, choosing the latest equal-set definition.
    /// Resolution uses this inclusion proof; diagnostics reuse it to name
    /// the competing definition only after resolution has failed.
    pub fn findBindingOutsideScopes(
        self: *const ScopeGraph,
        scope_id: ScopeId,
        reference_scopes: ScopeSet,
        name: ast.StringId,
        candidate_scopes: ScopeSet,
    ) ?BindingId {
        var conflicting_binding: ?BindingId = null;
        var conflicting_scope_count: usize = 0;
        for (self.bindings.items) |*binding| {
            if (binding.name != name or binding.scopes.subsetOf(candidate_scopes)) continue;
            if (self.bindingMatchesHygienicReference(binding, scope_id, reference_scopes, name) and
                binding.scopes.len() >= conflicting_scope_count)
            {
                conflicting_binding = binding.id;
                conflicting_scope_count = binding.scopes.len();
            }
        }
        return conflicting_binding;
    }

    /// Keep candidate selection and the inclusion proof on the same
    /// eligibility contract. Empty marks belong to lexical resolution;
    /// nonempty marks refine lexical visibility without widening it to
    /// sibling expansions or retired scopes.
    fn bindingMatchesHygienicReference(
        self: *const ScopeGraph,
        binding: *const Binding,
        scope_id: ScopeId,
        reference_scopes: ScopeSet,
        name: ast.StringId,
    ) bool {
        return binding.name == name and
            !binding.scopes.isEmpty() and
            !self.scopeChainRetired(binding.scope_id) and
            self.scopeEncloses(binding.scope_id, scope_id) and
            binding.scopes.subsetOf(reference_scopes);
    }

    pub fn resolveBindingByScopes(
        self: *const ScopeGraph,
        scope_id: ScopeId,
        reference_scopes: ScopeSet,
        name: ast.StringId,
    ) ?BindingId {
        return switch (self.resolveBindingByScopesStrict(scope_id, reference_scopes, name)) {
            .resolved => |binding_id| binding_id,
            .absent, .ambiguous => null,
        };
    }

    pub fn resolveBindingHygienicStrict(
        self: *const ScopeGraph,
        scope_id: ScopeId,
        name: ast.StringId,
        reference_scopes: ScopeSet,
    ) HygienicResolution {
        if (reference_scopes.isEmpty()) {
            if (self.resolveBinding(scope_id, name)) |binding_id| {
                return .{ .resolved = binding_id };
            }
            return .absent;
        }

        return switch (self.resolveBindingByScopesStrict(scope_id, reference_scopes, name)) {
            .resolved => |binding_id| .{ .resolved = binding_id },
            .ambiguous => |ambiguity| .{ .ambiguous = ambiguity },
            .absent => if (self.resolveBinding(scope_id, name)) |binding_id|
                .{ .resolved = binding_id }
            else
                .absent,
        };
    }

    /// Hygiene-aware binding resolution that preserves the established
    /// optional API for callers that only need success or failure. Ambiguous
    /// scope-set resolution fails closed and never falls back by source name.
    pub fn resolveBindingHygienic(
        self: *const ScopeGraph,
        scope_id: ScopeId,
        name: ast.StringId,
        reference_scopes: ScopeSet,
    ) ?BindingId {
        return switch (self.resolveBindingHygienicStrict(
            scope_id,
            name,
            reference_scopes,
        )) {
            .resolved => |binding_id| binding_id,
            .absent, .ambiguous => null,
        };
    }

    /// Look up a function family by name and arity, walking up the scope chain.
    /// Also checks imported struct scopes for unqualified access.
    pub fn resolveFamily(self: *const ScopeGraph, scope_id: ScopeId, name: ast.StringId, arity: u32) ?FunctionFamilyId {
        const key = FamilyKey{ .name = name, .arity = arity };
        var current: ?ScopeId = scope_id;
        while (current) |sid| {
            const s = self.getScope(sid);
            if (s.function_families.get(key)) |fid| {
                return fid;
            }
            // Check imported struct scopes
            for (s.imports.items) |imp| {
                // Check pre-populated imported_families
                if (imp.imported_families.get(key)) |fid| {
                    return fid;
                }
                // Also search the source struct's scope directly
                if (self.findStructScope(imp.source_struct)) |mod_scope_id| {
                    const mod_scope = self.getScope(mod_scope_id);
                    if (mod_scope.function_families.get(key)) |fid| {
                        // Check import filter
                        if (self.passesImportFilter(imp.filter, key)) return fid;
                    }
                }
            }
            current = s.parent;
        }
        return null;
    }

    /// Result of `resolveFamilyAllowingDefaults` — the resolved family plus the
    /// declared arity so callers can detect when defaults were used to bridge
    /// a shorter call-site arity.
    pub const ResolvedFamilyWithDefaults = struct {
        family_id: FunctionFamilyId,
        declared_arity: u32,
    };

    /// Look up a function family that can be invoked with `call_arity`
    /// arguments. If no exact-arity family exists, search for a family with
    /// declared_arity > call_arity whose tail parameters (positions
    /// `call_arity..declared_arity-1`) all have default values, in every
    /// clause. The call site is allowed to omit those trailing arguments
    /// because the codegen layer (zir_builder) inlines the constant defaults
    /// when emitting the call.
    ///
    /// Mirrors the resolution path of `resolveFamily` so the same scope
    /// chain (including imports) is searched.
    pub fn resolveFamilyAllowingDefaults(
        self: *const ScopeGraph,
        scope_id: ScopeId,
        name: ast.StringId,
        call_arity: u32,
    ) ?ResolvedFamilyWithDefaults {
        // Exact arity wins — never reinterpret a present family with a
        // different arity even if a longer declared family also has
        // defaults that would technically permit the call.
        if (self.resolveFamily(scope_id, name, call_arity)) |fid| {
            return .{ .family_id = fid, .declared_arity = call_arity };
        }

        var current: ?ScopeId = scope_id;
        while (current) |sid| {
            const s = self.getScope(sid);
            if (self.matchFamilyWithDefaults(s, name, call_arity)) |hit| {
                return hit;
            }
            for (s.imports.items) |imp| {
                if (self.findStructScope(imp.source_struct)) |mod_scope_id| {
                    const mod_scope = self.getScope(mod_scope_id);
                    if (self.matchFamilyWithDefaults(mod_scope, name, call_arity)) |hit| {
                        const filter_key = FamilyKey{ .name = name, .arity = hit.declared_arity };
                        if (self.passesImportFilter(imp.filter, filter_key)) return hit;
                    }
                }
            }
            current = s.parent;
        }
        return null;
    }

    /// Inspect every family registered in `scope` whose name matches
    /// `name` and whose declared arity is greater than `call_arity`,
    /// returning the first family in which every clause's tail
    /// parameters (`call_arity..declared_arity-1`) have default values.
    fn matchFamilyWithDefaults(
        self: *const ScopeGraph,
        scope: *const Scope,
        name: ast.StringId,
        call_arity: u32,
    ) ?ResolvedFamilyWithDefaults {
        var it = scope.function_families.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (key.name != name) continue;
            if (key.arity <= call_arity) continue;
            const family = self.getFamily(entry.value_ptr.*);
            if (allClausesAcceptDefaults(family, call_arity)) {
                return .{ .family_id = entry.value_ptr.*, .declared_arity = key.arity };
            }
        }
        return null;
    }

    fn allClausesAcceptDefaults(family: *const FunctionFamily, call_arity: u32) bool {
        if (family.clauses.items.len == 0) return false;
        for (family.clauses.items) |clause_ref| {
            if (clause_ref.clause_index >= clause_ref.decl.clauses.len) return false;
            const clause = clause_ref.decl.clauses[clause_ref.clause_index];
            if (clause.params.len != family.arity) return false;
            if (call_arity > clause.params.len) return false;
            var idx: usize = call_arity;
            while (idx < clause.params.len) : (idx += 1) {
                if (clause.params[idx].default == null) return false;
            }
        }
        return true;
    }

    /// Look up a macro family by name and arity, walking up the scope chain.
    /// Also checks imported struct scopes.
    pub fn resolveMacro(self: *const ScopeGraph, scope_id: ScopeId, name: ast.StringId, arity: u32) ?MacroFamilyId {
        const key = FamilyKey{ .name = name, .arity = arity };
        var current: ?ScopeId = scope_id;
        while (current) |sid| {
            const s = self.getScope(sid);
            if (s.macros.get(key)) |mid| {
                return mid;
            }
            // Explicit `use`/`import` declarations take precedence over the
            // implicit Kernel auto-import: scan explicit imports first, then
            // the implicit one. This is the generally-correct macro-resolution
            // rule — an explicitly `use`d/`import`ed macro shadows any
            // same-named macro reached only through the implicit Kernel
            // auto-import, even though that auto-import was appended to
            // `s.imports` before the `use`. Example: `use Zest.Case` brings in
            // Zest's `assert`/`reject`, which must win over any same-named
            // Kernel macro a test file would otherwise inherit.
            if (self.resolveMacroFromImports(s, key, false)) |mid| return mid;
            if (self.resolveMacroFromImports(s, key, true)) |mid| return mid;
            current = s.parent;
        }
        return null;
    }

    /// Scan a scope's imports for a macro `key`, considering only imports
    /// whose `is_implicit` matches `implicit`. Returns the first match that
    /// passes the import filter. Splitting explicit (`implicit=false`) from
    /// implicit (`implicit=true`) lets `resolveMacro` give explicit `use`/
    /// `import` precedence over the Kernel auto-import.
    fn resolveMacroFromImports(self: *const ScopeGraph, s: *const Scope, key: FamilyKey, implicit: bool) ?MacroFamilyId {
        for (s.imports.items) |imp| {
            if (imp.is_implicit != implicit) continue;
            if (self.findStructScope(imp.source_struct)) |mod_scope_id| {
                const mod_scope = self.getScope(mod_scope_id);
                if (mod_scope.macros.get(key)) |mid| {
                    if (self.passesImportFilter(imp.filter, key)) return mid;
                }
            }
        }
        return null;
    }

    /// Find a struct's scope by its name.
    pub fn findStructScope(self: *const ScopeGraph, struct_name: ast.StructName) ?ScopeId {
        for (self.structs.items) |mod_entry| {
            // Use stored name (not decl.name) for consistency after remapping
            if (mod_entry.name.parts.len == struct_name.parts.len) {
                var match = true;
                for (mod_entry.name.parts, struct_name.parts) |a, b| {
                    if (a != b) {
                        match = false;
                        break;
                    }
                }
                if (match) return mod_entry.scope_id;
            }
        }
        return null;
    }

    /// Find the StructEntry whose scope is `scope_id`, returning a
    /// mutable pointer so callers can append attributes. Used by macro
    /// intrinsics that have only a ScopeId in hand (the macro engine's
    /// `current_struct_scope`).
    pub fn findStructByScope(self: *ScopeGraph, scope_id: ScopeId) ?*StructEntry {
        for (self.structs.items) |*entry| {
            if (entry.scope_id == scope_id) return entry;
        }
        return null;
    }

    /// Find the `impl` block whose own scope is exactly `scope_id`, returning
    /// a mutable pointer to its registry entry. An impl method's owning
    /// "struct" for naming purposes is the impl's `target_type` (the type the
    /// methods are folded onto in HIR/IR). Used by the raises-row key
    /// derivation so a method declared in a TOP-LEVEL `impl P for T` (e.g. the
    /// synthesized `impl Callable for __closure_N`) resolves to the same
    /// `<T>.<method>/<arity>` key the IR backend queries — a nested impl
    /// inside a `defmodule` already resolves via the struct-scope walk, but a
    /// top-level impl's scope chain never reaches a struct scope.
    pub fn findImplByScope(self: *ScopeGraph, scope_id: ScopeId) ?*ImplEntry {
        for (self.impls.items) |*entry| {
            if (entry.scope_id == scope_id) return entry;
        }
        return null;
    }

    /// Find a StructEntry by name, returning a mutable pointer.
    pub fn findStructEntryByName(self: *ScopeGraph, struct_name: ast.StructName) ?*StructEntry {
        for (self.structs.items) |*entry| {
            if (structNamesMatch(entry.name, struct_name)) return entry;
        }
        return null;
    }

    /// Mark `name` on `mod_entry` as an accumulating attribute. After
    /// this call, `putStructAttribute` appends new values rather than
    /// overwriting; `getStructAttribute` returns the full accumulated
    /// list when read. Idempotent — calling twice with the same name
    /// is a no-op.
    pub fn registerAccumulatingAttribute(
        self: *ScopeGraph,
        mod_entry: *StructEntry,
        name: ast.StringId,
    ) !void {
        // If a row already exists, flip its accumulate flag and ensure
        // any later rows with the same name match.
        var found = false;
        for (mod_entry.attributes.items) |*attr| {
            if (attr.name == name) {
                attr.accumulate = true;
                found = true;
            }
        }
        if (!found) {
            try mod_entry.attributes.append(self.allocator, .{
                .name = name,
                .accumulate = true,
            });
        }
    }

    /// Append `value` as an attribute named `name` on `mod_entry`. If
    /// any existing row with this name has `accumulate=true`, append a
    /// new row tagged accumulate=true. Otherwise, replace any existing
    /// single-value row (write-once-or-overwrite semantics, matching
    /// `@name = value` source declarations).
    pub fn putStructAttribute(
        self: *ScopeGraph,
        mod_entry: *StructEntry,
        name: ast.StringId,
        value: ctfe.ConstValue,
    ) !void {
        var is_accumulating = false;
        for (mod_entry.attributes.items) |attr| {
            if (attr.name == name and attr.accumulate) {
                is_accumulating = true;
                break;
            }
        }

        if (is_accumulating) {
            try mod_entry.attributes.append(self.allocator, .{
                .name = name,
                .computed_value = value,
                .accumulate = true,
            });
            return;
        }

        // Single-value semantics: overwrite the latest row with this
        // name, or append a new one.
        for (mod_entry.attributes.items) |*attr| {
            if (attr.name == name) {
                attr.setComputedValueOwned(self.allocator, value);
                attr.value = null;
                attr.type_expr = null;
                return;
            }
        }
        try mod_entry.attributes.append(self.allocator, .{
            .name = name,
            .computed_value = value,
        });
    }

    /// Read the value of attribute `name` from `mod_entry`. Returns:
    ///   - For accumulating attributes: a list of all values in
    ///     append order (or an empty list if only a register call
    ///     happened and no values were appended).
    ///   - For single-value attributes: the latest value.
    ///   - null when no row with that name exists.
    pub fn getStructAttribute(
        self: *ScopeGraph,
        mod_entry: *const StructEntry,
        name: ast.StringId,
    ) !?AttributeValueView {
        // Decide on shape by inspecting the rows.
        var is_accumulating = false;
        var match_count: usize = 0;
        var latest_value: ?ctfe.ConstValue = null;
        for (mod_entry.attributes.items) |attr| {
            if (attr.name != name) continue;
            match_count += 1;
            if (attr.accumulate) is_accumulating = true;
            if (attr.computed_value) |cv| latest_value = cv;
        }
        if (match_count == 0) return null;

        if (!is_accumulating) {
            const value = latest_value orelse return null;
            return .{ .value = value };
        }

        // Accumulating: collect all computed values into a list.
        var elems: std.ArrayListUnmanaged(ctfe.ConstValue) = .empty;
        errdefer elems.deinit(self.allocator);
        for (mod_entry.attributes.items) |attr| {
            if (attr.name != name) continue;
            if (attr.computed_value) |cv| try elems.append(self.allocator, cv);
        }
        const items = try elems.toOwnedSlice(self.allocator);
        return AttributeValueView{
            .value = .{ .list = items },
            .owned_list_wrapper = items,
        };
    }

    /// Find a protocol by name (matching all parts of StructName).
    pub fn findProtocol(self: *const ScopeGraph, name: ast.StructName) ?*const ProtocolEntry {
        for (self.protocols.items) |*entry| {
            if (structNamesMatch(entry.name, name)) return entry;
        }
        return null;
    }

    /// Find the impl of a given protocol for a given target type.
    pub fn findImpl(self: *const ScopeGraph, protocol_name: ast.StructName, target_type: ast.StructName) ?*const ImplEntry {
        for (self.impls.items) |*entry| {
            if (structNamesMatch(entry.protocol_name, protocol_name) and
                structNamesMatch(entry.target_type, target_type)) return entry;
        }
        return null;
    }

    /// The scope the collector collected the functions of impl `decl` into
    /// (`collectImpl`): the entry registered for `decl` itself, else the
    /// entry for the same protocol and target. A later rewrite of the same
    /// declaration (macro expansion, desugaring) carries a new pointer.
    /// When several entries share the protocol and target (impls of one
    /// parametric protocol at different type arguments), the one whose scope
    /// the collector recorded for `decl`'s span is chosen. Null when nothing
    /// identifies a single entry.
    pub fn implScopeForDecl(self: *const ScopeGraph, decl: *const ast.ImplDecl) ?ScopeId {
        var named_match: ?ScopeId = null;
        var named_match_count: usize = 0;
        for (self.impls.items) |entry| {
            if (entry.decl == decl) return entry.scope_id;
            if (!structNamesMatch(entry.protocol_name, decl.protocol_name)) continue;
            if (!structNamesMatch(entry.target_type, decl.target_type)) continue;
            named_match = entry.scope_id;
            named_match_count += 1;
        }
        if (named_match_count == 1) return named_match;
        if (named_match_count == 0) return null;
        const recorded_scope = self.node_scope_map.get(spanKey(decl.meta.span)) orelse return null;
        for (self.impls.items) |entry| {
            if (entry.scope_id != recorded_scope) continue;
            if (!structNamesMatch(entry.protocol_name, decl.protocol_name)) continue;
            if (!structNamesMatch(entry.target_type, decl.target_type)) continue;
            return recorded_scope;
        }
        return null;
    }

    /// Find ALL impls for a given protocol. Returns matching entries from the impls list.
    pub fn findImplsForProtocol(self: *const ScopeGraph, protocol_name: ast.StructName, allocator: std.mem.Allocator) ![]const *const ImplEntry {
        var results: std.ArrayListUnmanaged(*const ImplEntry) = .empty;
        for (self.impls.items) |*entry| {
            if (structNamesMatch(entry.protocol_name, protocol_name)) {
                try results.append(allocator, entry);
            }
        }
        return try results.toOwnedSlice(allocator);
    }

    fn structNamesMatch(a: ast.StructName, b: ast.StructName) bool {
        if (a.parts.len != b.parts.len) return false;
        for (a.parts, b.parts) |ap, bp| {
            if (ap != bp) return false;
        }
        return true;
    }

    /// Check if a function key passes an import filter.
    pub fn passesImportFilter(self: *const ScopeGraph, filter: ImportFilter, key: FamilyKey) bool {
        _ = self;
        switch (filter) {
            .all => return true,
            .only => |entries| {
                for (entries) |entry| {
                    if (entry.name == key.name) {
                        if (entry.arity == null or entry.arity.? == key.arity) return true;
                    }
                }
                return false;
            },
            .except => |entries| {
                for (entries) |entry| {
                    if (entry.name == key.name) {
                        if (entry.arity == null or entry.arity.? == key.arity) return false;
                    }
                }
                return true;
            },
        }
    }

    /// Collect all binding names visible from a scope, walking up the chain.
    /// Returns a list of interned string IDs (caller must resolve via interner).
    pub fn collectVisibleBindingNames(self: *const ScopeGraph, scope_id: ScopeId, allocator: std.mem.Allocator) ![]ast.StringId {
        var names: std.ArrayList(ast.StringId) = .empty;
        var current: ?ScopeId = scope_id;
        while (current) |sid| {
            const scope = self.getScope(sid);
            var iter = scope.bindings.iterator();
            while (iter.next()) |entry| {
                try names.append(allocator, entry.key_ptr.*);
            }
            current = scope.parent;
        }
        return names.toOwnedSlice(allocator);
    }

    /// Collect all function family names visible from a scope.
    pub fn collectVisibleFunctionNames(self: *const ScopeGraph, scope_id: ScopeId, allocator: std.mem.Allocator) ![]FamilyKey {
        var names: std.ArrayList(FamilyKey) = .empty;
        var current: ?ScopeId = scope_id;
        while (current) |sid| {
            const scope = self.getScope(sid);
            var iter = scope.function_families.iterator();
            while (iter.next()) |entry| {
                try names.append(allocator, entry.key_ptr.*);
            }
            current = scope.parent;
        }
        return names.toOwnedSlice(allocator);
    }
};

// ============================================================
// Tests
// ============================================================

fn putOwnedStructAttributeForTest(
    graph: *ScopeGraph,
    struct_entry: *StructEntry,
    name: ast.StringId,
    value: ctfe.ConstValue,
) !void {
    var transferred = false;
    errdefer if (!transferred) ctfe.deinitConstValue(graph.allocator, value);

    try graph.putStructAttribute(struct_entry, name, value);
    transferred = true;
}

fn appendOwnedComputedStringAttributeForTest(
    allocator: std.mem.Allocator,
    attributes: *std.ArrayListUnmanaged(Attribute),
    name: ast.StringId,
    bytes: []const u8,
) !void {
    const value = try ctfe.exportValue(allocator, .{ .string = bytes });
    var transferred = false;
    errdefer if (!transferred) ctfe.deinitConstValue(allocator, value);

    try attributes.append(allocator, .{
        .name = name,
        .computed_value = value,
    });
    transferred = true;
}

test "ScopeGraph.init creates prelude scope" {
    var graph = try ScopeGraph.init(std.testing.allocator);
    defer graph.deinit();

    try std.testing.expectEqual(@as(ScopeId, 0), graph.prelude_scope);
    try std.testing.expectEqual(@as(usize, 1), graph.scopes.items.len);
    try std.testing.expectEqual(ScopeKind.prelude, graph.getScope(graph.prelude_scope).kind);
    try std.testing.expectEqual(@as(?ScopeId, null), graph.getScope(graph.prelude_scope).parent);
}

test "ScopeGraph.init propagates prelude allocation OutOfMemory" {
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });

    try std.testing.expectError(error.OutOfMemory, ScopeGraph.init(failing_allocator.allocator()));
    try std.testing.expect(failing_allocator.has_induced_failure);
}

test "scope graph basic operations" {
    var graph = try ScopeGraph.init(std.testing.allocator);
    defer graph.deinit();

    // Prelude scope exists
    try std.testing.expectEqual(@as(usize, 1), graph.scopes.items.len);
    try std.testing.expectEqual(ScopeKind.prelude, graph.getScope(0).kind);

    // Create a struct scope
    const mod_scope = try graph.createScope(0, .struct_scope);
    try std.testing.expectEqual(@as(ScopeId, 1), mod_scope);
    try std.testing.expectEqual(@as(?ScopeId, 0), graph.getScope(mod_scope).parent);

    // Create a function scope
    const fn_scope = try graph.createScope(mod_scope, .function);
    try std.testing.expectEqual(@as(ScopeId, 2), fn_scope);
}

test "RESIDUAL-07 N3: registerType is the single type-name claim point: a second owner is refused" {
    var graph = try ScopeGraph.init(std.testing.allocator);
    defer graph.deinit();

    const name: ast.StringId = 7;
    const first_span = ast.SourceSpan{ .start = 10, .end = 20 };
    const second_span = ast.SourceSpan{ .start = 30, .end = 40 };
    const alias_body = ast.TypeExpr{ .never = .{ .meta = .{ .span = first_span } } };
    const other_body = ast.TypeExpr{ .never = .{ .meta = .{ .span = second_span } } };

    const first = try graph.registerType(name, graph.prelude_scope, .{ .type_alias = &alias_body }, &.{}, first_span);
    try std.testing.expect(first == .registered);
    try std.testing.expectEqual(first_span.start, graph.types.items[first.registered].declaration_span.start);

    const second = try graph.registerType(name, graph.prelude_scope, .{ .opaque_type = &other_body }, &.{}, second_span);
    try std.testing.expect(second == .already_defined);
    // The refusal names the admitted owner and mutates nothing.
    try std.testing.expectEqual(TypeLevelNameOwner{ .type = first.registered }, second.already_defined);
    try std.testing.expectEqual(@as(usize, 1), graph.types.items.len);
    try std.testing.expectEqual(@as(?TypeId, first.registered), graph.resolveTypeByName(name));
    try std.testing.expect(graph.types.items[first.registered].kind == .type_alias);
}

test "a struct name is a type's full name, or the name of the struct around it and its own" {
    const allocator = std.testing.allocator;
    var interner = ast.StringInterner.init(allocator);
    defer interner.deinit();
    var graph = try ScopeGraph.init(allocator);
    defer graph.deinit();
    const span = ast.SourceSpan{ .start = 0, .end = 0 };

    const box = try interner.intern("Box");
    const shapes = try interner.intern("Shapes");
    const outer = try interner.intern("Outer");
    const inner = try interner.intern("Inner");
    const names = [_][]const ast.StringId{ &.{ shapes, box }, &.{box}, &.{outer} };
    var decls: [names.len]ast.StructDecl = undefined;
    var type_ids: [names.len]TypeId = undefined;
    var outer_scope: ScopeId = undefined;
    for (names, &decls, &type_ids) |parts, *decl, *type_id| {
        decl.* = .{ .meta = .{ .span = span }, .name = .{ .parts = parts, .span = span } };
        const scope_id = try graph.createScope(graph.prelude_scope, .struct_scope);
        type_id.* = (try graph.registerType(try decl.name.internDotted(allocator, &interner), scope_id, .{ .struct_type = decl }, &.{}, span)).registered;
        try graph.registerStruct(decl.name, scope_id, decl);
        outer_scope = scope_id;
    }
    const inner_decl = ast.StructDecl{ .meta = .{ .span = span }, .name = .{ .parts = &.{inner}, .span = span } };
    const inner_type_id = (try graph.registerType(inner, outer_scope, .{ .struct_type = &inner_decl }, &.{}, span)).registered;

    const cases = [_]struct { parts: []const ast.StringId, expected: ?TypeId }{
        .{ .parts = &.{ shapes, box }, .expected = type_ids[0] },
        .{ .parts = &.{box}, .expected = type_ids[1] },
        .{ .parts = &.{inner}, .expected = inner_type_id },
        .{ .parts = &.{ outer, inner }, .expected = inner_type_id },
        // None of these is a type's name: each only ends in one.
        .{ .parts = &.{ outer, box }, .expected = null },
        .{ .parts = &.{ box, box }, .expected = null },
        .{ .parts = &.{ shapes, inner }, .expected = null },
        .{ .parts = &.{ shapes, outer, inner }, .expected = null },
        .{ .parts = &.{shapes}, .expected = null },
        .{ .parts = &.{}, .expected = null },
    };
    for (cases) |case| {
        const name = ast.StructName{ .parts = case.parts, .span = span };
        try std.testing.expectEqual(case.expected, try graph.resolveTypeByStructName(allocator, &interner, name));
    }
}

/// A bare protocol declaration at `span`. `registerProtocol` takes the
/// canonical name separately, so the declaration's own parts stay empty.
fn protocolDeclForTest(span: ast.SourceSpan) ast.ProtocolDecl {
    return .{
        .meta = .{ .span = span },
        .name = .{ .parts = &.{}, .span = span },
        .functions = &.{},
    };
}

test "P1-02-A N8: a protocol and a type share one type-level name claim (protocol first)" {
    var graph = try ScopeGraph.init(std.testing.allocator);
    defer graph.deinit();

    const name: ast.StringId = 7;
    const protocol_span = ast.SourceSpan{ .start = 10, .end = 20 };
    const union_span = ast.SourceSpan{ .start = 30, .end = 40 };
    const protocol_decl = protocolDeclForTest(protocol_span);
    const protocol_claim = try graph.registerProtocol(name, .{
        .name = protocol_decl.name,
        .scope_id = graph.prelude_scope,
        .decl = &protocol_decl,
    });
    try std.testing.expect(protocol_claim == .registered);
    try std.testing.expectEqual(@as(?TypeLevelNameOwner, .{ .protocol = protocol_claim.registered }), graph.typeLevelNameOwner(name));

    const alias_body = ast.TypeExpr{ .never = .{ .meta = .{ .span = union_span } } };
    const type_claim = try graph.registerType(name, graph.prelude_scope, .{ .type_alias = &alias_body }, &.{}, union_span);
    try std.testing.expect(type_claim == .already_defined);
    try std.testing.expectEqual(TypeLevelNameOwner{ .protocol = protocol_claim.registered }, type_claim.already_defined);
    try std.testing.expectEqual(protocol_span.start, graph.typeLevelNameOwnerSpan(type_claim.already_defined).start);
    // The refused type claim mutated nothing.
    try std.testing.expectEqual(@as(usize, 0), graph.types.items.len);
    try std.testing.expectEqual(@as(?TypeId, null), graph.resolveTypeByName(name));
}

test "P1-02-A N8: a protocol and a type share one type-level name claim (type first)" {
    var graph = try ScopeGraph.init(std.testing.allocator);
    defer graph.deinit();

    const name: ast.StringId = 7;
    const type_span = ast.SourceSpan{ .start = 10, .end = 20 };
    const protocol_span = ast.SourceSpan{ .start = 30, .end = 40 };
    const alias_body = ast.TypeExpr{ .never = .{ .meta = .{ .span = type_span } } };
    const type_claim = try graph.registerType(name, graph.prelude_scope, .{ .type_alias = &alias_body }, &.{}, type_span);
    try std.testing.expect(type_claim == .registered);

    const protocol_decl = protocolDeclForTest(protocol_span);
    const protocol_claim = try graph.registerProtocol(name, .{
        .name = protocol_decl.name,
        .scope_id = graph.prelude_scope,
        .decl = &protocol_decl,
    });
    try std.testing.expect(protocol_claim == .already_defined);
    try std.testing.expectEqual(TypeLevelNameOwner{ .type = type_claim.registered }, protocol_claim.already_defined);
    try std.testing.expectEqual(type_span.start, graph.typeLevelNameOwnerSpan(protocol_claim.already_defined).start);
    // The refused protocol claim mutated nothing.
    try std.testing.expectEqual(@as(usize, 0), graph.protocols.items.len);
    try std.testing.expectEqual(@as(?TypeLevelNameOwner, .{ .type = type_claim.registered }), graph.typeLevelNameOwner(name));

    // A second protocol under a free name is admitted.
    const other_decl = protocolDeclForTest(protocol_span);
    const other_claim = try graph.registerProtocol(8, .{
        .name = other_decl.name,
        .scope_id = graph.prelude_scope,
        .decl = &other_decl,
    });
    try std.testing.expect(other_claim == .registered);
    try std.testing.expectEqual(@as(usize, 1), graph.protocols.items.len);
}

test "scope graph binding resolution" {
    var graph = try ScopeGraph.init(std.testing.allocator);
    defer graph.deinit();

    const mod_scope = try graph.createScope(0, .struct_scope);
    const fn_scope = try graph.createScope(mod_scope, .function);

    const span = ast.SourceSpan{ .start = 0, .end = 1 };
    const name_id: ast.StringId = 42;

    _ = try graph.createBinding(name_id, mod_scope, .variable, span);

    // Resolve from function scope should find binding in struct scope
    const found = graph.resolveBinding(fn_scope, name_id);
    try std.testing.expect(found != null);

    // Resolve non-existent name
    const not_found = graph.resolveBinding(fn_scope, 999);
    try std.testing.expect(not_found == null);
}

fn exerciseCreateBindingWithScopesAllocationFailures(allocator: std.mem.Allocator) !void {
    var graph = try ScopeGraph.init(allocator);
    defer graph.deinit();

    const function_scope = try graph.createScope(graph.prelude_scope, .function);
    var binding_scopes: ScopeSet = .{};
    defer binding_scopes.deinit(allocator);
    try binding_scopes.add(allocator, graph.prelude_scope);
    try binding_scopes.add(allocator, function_scope);

    const binding_id = try graph.createBindingWithScopes(
        42,
        function_scope,
        .pattern_bind,
        .{ .start = 0, .end = 1 },
        binding_scopes,
    );

    try std.testing.expectEqual(@as(BindingId, 0), binding_id);
    try std.testing.expect(graph.bindings.items[binding_id].scopes.eq(binding_scopes));
}

test "P4J2: createBindingWithScopes frees cloned scope set on allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseCreateBindingWithScopesAllocationFailures,
        .{},
    );
}

test "scope graph family creation" {
    var graph = try ScopeGraph.init(std.testing.allocator);
    defer graph.deinit();

    const mod_scope = try graph.createScope(0, .struct_scope);
    const name_id: ast.StringId = 10;

    const fam_id = try graph.createFamily(mod_scope, name_id, 2, .public);

    // Resolve from same scope
    const found = graph.resolveFamily(mod_scope, name_id, 2);
    try std.testing.expectEqual(fam_id, found.?);

    // Different arity should not match
    const wrong_arity = graph.resolveFamily(mod_scope, name_id, 3);
    try std.testing.expect(wrong_arity == null);
}

test "P4J2: putStructAttribute frees overwritten owned computed value" {
    const allocator = std.testing.allocator;
    var graph = try ScopeGraph.init(allocator);
    defer graph.deinit();

    const span = ast.SourceSpan{ .start = 0, .end = 0 };
    const struct_name_id: ast.StringId = 1;
    const attr_name_id: ast.StringId = 2;
    const struct_name = ast.StructName{ .parts = &[_]ast.StringId{struct_name_id}, .span = span };
    var struct_decl = ast.StructDecl{
        .meta = .{ .span = span },
        .name = struct_name,
    };
    const struct_scope = try graph.createScope(graph.prelude_scope, .struct_scope);
    try graph.structs.append(allocator, .{
        .name = struct_name,
        .scope_id = struct_scope,
        .decl = &struct_decl,
    });

    try putOwnedStructAttributeForTest(
        &graph,
        &graph.structs.items[0],
        attr_name_id,
        try ctfe.exportValue(allocator, .{ .string = "first" }),
    );
    try putOwnedStructAttributeForTest(
        &graph,
        &graph.structs.items[0],
        attr_name_id,
        try ctfe.exportValue(allocator, .{ .string = "second" }),
    );

    const stored = graph.structs.items[0].attributes.items[0].computed_value.?;
    try std.testing.expectEqualStrings("second", stored.string);
}

test "P4J2: ScopeGraph.deinit frees owned computed values in every attribute container" {
    const allocator = std.testing.allocator;
    var graph = try ScopeGraph.init(allocator);
    defer graph.deinit();

    const span = ast.SourceSpan{ .start = 0, .end = 0 };
    const struct_name_id: ast.StringId = 10;
    const struct_attr_id: ast.StringId = 11;
    const type_attr_id: ast.StringId = 12;
    const protocol_attr_id: ast.StringId = 13;
    const function_attr_id: ast.StringId = 14;
    const macro_attr_id: ast.StringId = 15;
    const function_name_id: ast.StringId = 16;
    const macro_name_id: ast.StringId = 17;
    const type_name_id: ast.StringId = 18;
    const protocol_name_id: ast.StringId = 19;

    const struct_name = ast.StructName{ .parts = &[_]ast.StringId{struct_name_id}, .span = span };
    var struct_decl = ast.StructDecl{
        .meta = .{ .span = span },
        .name = struct_name,
    };
    const struct_scope = try graph.createScope(graph.prelude_scope, .struct_scope);
    try graph.structs.append(allocator, .{
        .name = struct_name,
        .scope_id = struct_scope,
        .decl = &struct_decl,
    });
    try appendOwnedComputedStringAttributeForTest(allocator, &graph.structs.items[0].attributes, struct_attr_id, "struct");

    var type_expr = ast.TypeExpr{ .name = .{
        .meta = .{ .span = span },
        .name = type_name_id,
        .args = &.{},
    } };
    try graph.types.append(allocator, .{
        .id = 0,
        .name = type_name_id,
        .scope_id = struct_scope,
        .kind = .{ .type_alias = &type_expr },
        .params = &.{},
        .declaration_span = span,
    });
    try appendOwnedComputedStringAttributeForTest(allocator, &graph.types.items[0].attributes, type_attr_id, "type");

    const protocol_name = ast.StructName{ .parts = &[_]ast.StringId{protocol_name_id}, .span = span };
    var protocol_decl = ast.ProtocolDecl{
        .meta = .{ .span = span },
        .name = protocol_name,
        .functions = &.{},
    };
    try graph.protocols.append(allocator, .{
        .name = protocol_name,
        .scope_id = struct_scope,
        .decl = &protocol_decl,
    });
    try appendOwnedComputedStringAttributeForTest(allocator, &graph.protocols.items[0].attributes, protocol_attr_id, "protocol");

    const family_id = try graph.createFamily(struct_scope, function_name_id, 0, .public);
    try appendOwnedComputedStringAttributeForTest(allocator, &graph.getFamilyMut(family_id).attributes, function_attr_id, "function");

    const macro_id = try graph.createMacroFamily(struct_scope, macro_name_id, 0);
    try appendOwnedComputedStringAttributeForTest(allocator, &graph.macro_families.items[macro_id].attributes, macro_attr_id, "macro");
}

test "native type kind name parsing" {
    try std.testing.expectEqual(@as(?NativeTypeKind, .list), NativeTypeKind.fromName("list"));
    try std.testing.expectEqual(@as(?NativeTypeKind, .map), NativeTypeKind.fromName("map"));
    try std.testing.expectEqual(@as(?NativeTypeKind, .range), NativeTypeKind.fromName("range"));
    try std.testing.expectEqual(@as(?NativeTypeKind, .string), NativeTypeKind.fromName("string"));
    try std.testing.expectEqual(@as(?NativeTypeKind, .tuple), NativeTypeKind.fromName("tuple"));
    try std.testing.expectEqual(@as(?NativeTypeKind, null), NativeTypeKind.fromName("List"));
    try std.testing.expectEqual(@as(?NativeTypeKind, null), NativeTypeKind.fromName(""));
    try std.testing.expectEqual(@as(?NativeTypeKind, null), NativeTypeKind.fromName("nope"));
    try std.testing.expectEqual(@as(?NativeTypeKind, null), NativeTypeKind.fromName("vector"));
}

test "ScopeSet add/contains/remove preserves sorted invariant" {
    const alloc = std.testing.allocator;
    var set: ScopeSet = .{};
    defer set.deinit(alloc);

    try std.testing.expect(set.isEmpty());
    try std.testing.expect(!set.contains(5));

    try set.add(alloc, 5);
    try set.add(alloc, 2);
    try set.add(alloc, 7);
    try set.add(alloc, 2); // idempotent

    try std.testing.expectEqual(@as(usize, 3), set.len());
    try std.testing.expect(set.contains(2));
    try std.testing.expect(set.contains(5));
    try std.testing.expect(set.contains(7));
    try std.testing.expect(!set.contains(3));

    // Sorted invariant: items must be in ascending order.
    try std.testing.expectEqualSlices(ScopeId, &[_]ScopeId{ 2, 5, 7 }, set.slice());

    set.remove(5);
    try std.testing.expect(!set.contains(5));
    try std.testing.expectEqualSlices(ScopeId, &[_]ScopeId{ 2, 7 }, set.slice());

    // Remove of absent element is a no-op.
    set.remove(99);
    try std.testing.expectEqual(@as(usize, 2), set.len());
}

test "ScopeSet flip XORs membership" {
    const alloc = std.testing.allocator;
    var set: ScopeSet = .{};
    defer set.deinit(alloc);

    // Flip absent → adds.
    try set.flip(alloc, 10);
    try std.testing.expect(set.contains(10));

    // Flip present → removes.
    try set.flip(alloc, 10);
    try std.testing.expect(!set.contains(10));

    // Mixed: pre-populate, flip selectively.
    try set.add(alloc, 1);
    try set.add(alloc, 3);
    try set.flip(alloc, 2); // adds 2
    try set.flip(alloc, 3); // removes 3
    try std.testing.expectEqualSlices(ScopeId, &[_]ScopeId{ 1, 2 }, set.slice());
}

test "ScopeSet subsetOf and eq" {
    const alloc = std.testing.allocator;
    var a: ScopeSet = .{};
    defer a.deinit(alloc);
    var b: ScopeSet = .{};
    defer b.deinit(alloc);

    // empty ⊆ anything
    try std.testing.expect(a.subsetOf(b));
    try std.testing.expect(b.subsetOf(a));
    try std.testing.expect(a.eq(b));

    try a.add(alloc, 1);
    try a.add(alloc, 3);

    try b.add(alloc, 1);
    try b.add(alloc, 2);
    try b.add(alloc, 3);

    try std.testing.expect(a.subsetOf(b)); // {1,3} ⊆ {1,2,3}
    try std.testing.expect(!b.subsetOf(a)); // {1,2,3} ⊄ {1,3}
    try std.testing.expect(!a.eq(b));

    var c = try a.clone(alloc);
    defer c.deinit(alloc);
    try std.testing.expect(c.eq(a));
    try std.testing.expect(c.subsetOf(a));
    try std.testing.expect(a.subsetOf(c));
}

test "ScopeSet intersect" {
    const alloc = std.testing.allocator;
    var a: ScopeSet = .{};
    defer a.deinit(alloc);
    var b: ScopeSet = .{};
    defer b.deinit(alloc);

    try a.add(alloc, 1);
    try a.add(alloc, 3);
    try a.add(alloc, 5);

    try b.add(alloc, 2);
    try b.add(alloc, 3);
    try b.add(alloc, 5);
    try b.add(alloc, 7);

    var inter = try a.intersect(b, alloc);
    defer inter.deinit(alloc);
    try std.testing.expectEqualSlices(ScopeId, &[_]ScopeId{ 3, 5 }, inter.slice());

    var disjoint: ScopeSet = .{};
    defer disjoint.deinit(alloc);
    try disjoint.add(alloc, 100);

    var inter2 = try a.intersect(disjoint, alloc);
    defer inter2.deinit(alloc);
    try std.testing.expect(inter2.isEmpty());
}

test "ScopeSet primary returns innermost (largest id)" {
    const alloc = std.testing.allocator;
    var set: ScopeSet = .{};
    defer set.deinit(alloc);

    try std.testing.expectEqual(@as(?ScopeId, null), set.primary());

    try set.add(alloc, 5);
    try set.add(alloc, 100);
    try set.add(alloc, 50);
    try std.testing.expectEqual(@as(?ScopeId, 100), set.primary());
}

test "ImportFilter.deinit frees owned filter entry slices" {
    const allocator = std.testing.allocator;

    const only_entries = try allocator.dupe(ImportEntry, &[_]ImportEntry{
        .{ .name = 10, .arity = 1 },
    });
    const only_filter = ImportFilter{ .only = only_entries };
    only_filter.deinit(allocator);

    const except_entries = try allocator.dupe(ImportEntry, &[_]ImportEntry{
        .{ .name = 20, .arity = null },
    });
    const except_filter = ImportFilter{ .except = except_entries };
    except_filter.deinit(allocator);

    const all_filter: ImportFilter = .all;
    all_filter.deinit(allocator);
}

test "Scope.deinit deinitializes imported filters and maps" {
    const allocator = std.testing.allocator;

    var owner_scope = Scope.init(allocator, 1, null, .block);
    defer owner_scope.deinit(allocator);

    const source_parts = [_]ast.StringId{100};
    const filter_entries = try allocator.dupe(ImportEntry, &[_]ImportEntry{
        .{ .name = 101, .arity = 2 },
        .{ .name = 102, .arity = null },
    });

    var imported_scope = ImportedScope{
        .source_struct = .{
            .parts = &source_parts,
            .span = .{ .start = 0, .end = 6 },
        },
        .filter = .{ .only = filter_entries },
        .imported_families = std.AutoHashMap(FamilyKey, FunctionFamilyId).init(allocator),
        .imported_types = std.AutoHashMap(ast.StringId, TypeId).init(allocator),
    };
    var imported_scope_transferred = false;
    errdefer if (!imported_scope_transferred) imported_scope.deinit(allocator);

    try imported_scope.imported_families.put(.{ .name = 103, .arity = 1 }, 1);
    try imported_scope.imported_types.put(104, 2);

    try owner_scope.imports.append(allocator, imported_scope);
    imported_scope_transferred = true;
}

test "Scope.deinit frees synthesized import source parts when owned" {
    const allocator = std.testing.allocator;

    var owner_scope = Scope.init(allocator, 1, null, .block);
    defer owner_scope.deinit(allocator);

    const source_parts = try allocator.dupe(ast.StringId, &[_]ast.StringId{100});
    var imported_scope = ImportedScope{
        .source_struct = .{
            .parts = source_parts,
            .span = .{ .start = 0, .end = 6 },
        },
        .owns_source_struct_parts = true,
        .filter = .all,
        .imported_families = std.AutoHashMap(FamilyKey, FunctionFamilyId).init(allocator),
        .imported_types = std.AutoHashMap(ast.StringId, TypeId).init(allocator),
    };
    var imported_scope_transferred = false;
    errdefer if (!imported_scope_transferred) imported_scope.deinit(allocator);

    try owner_scope.imports.append(allocator, imported_scope);
    imported_scope_transferred = true;
}

test "scope graph native type registry" {
    var graph = try ScopeGraph.init(std.testing.allocator);
    defer graph.deinit();

    const list_name: ast.StringId = 11;
    const map_name: ast.StringId = 12;
    const other_name: ast.StringId = 13;
    const tuple_name: ast.StringId = 16;

    // Lookup before registration returns null.
    try std.testing.expectEqual(@as(?ast.StringId, null), graph.nativeTypeStructName(.list));
    try std.testing.expect(!graph.isNativeTypeName(.list, list_name));
    try std.testing.expectEqual(@as(?ast.StringId, null), graph.nativeTypeStructName(.tuple));

    graph.registerNativeType(.list, list_name);
    graph.registerNativeType(.map, map_name);
    graph.registerNativeType(.tuple, tuple_name);

    try std.testing.expectEqual(list_name, graph.nativeTypeStructName(.list).?);
    try std.testing.expectEqual(map_name, graph.nativeTypeStructName(.map).?);
    try std.testing.expectEqual(tuple_name, graph.nativeTypeStructName(.tuple).?);

    try std.testing.expect(graph.isNativeTypeName(.list, list_name));
    try std.testing.expect(graph.isNativeTypeName(.map, map_name));
    try std.testing.expect(graph.isNativeTypeName(.tuple, tuple_name));
    try std.testing.expect(!graph.isNativeTypeName(.list, map_name));
    try std.testing.expect(!graph.isNativeTypeName(.list, other_name));

    // Registration is first-wins so callers get a stable answer.
    graph.registerNativeType(.list, other_name);
    try std.testing.expectEqual(list_name, graph.nativeTypeStructName(.list).?);
    try std.testing.expect(!graph.isNativeTypeName(.list, other_name));

    // classifyNativeType reverse-lookup.
    try std.testing.expectEqual(NativeTypeKind.list, graph.classifyNativeType(list_name).?);
    try std.testing.expectEqual(NativeTypeKind.map, graph.classifyNativeType(map_name).?);
    try std.testing.expectEqual(NativeTypeKind.tuple, graph.classifyNativeType(tuple_name).?);
    try std.testing.expectEqual(@as(?NativeTypeKind, null), graph.classifyNativeType(other_name));
}

// ============================================================
// resolveBindingByScopes — Flatt-2016 hygiene resolution
//
// These tests build Binding rows directly into a ScopeGraph rather
// than going through the parser/collector, exercising the resolver
// algebra in isolation.
// ============================================================

/// Test helper: append a Binding with an explicit owning scope and scope
/// set onto the graph's bindings list, bypassing scope-table
/// registration. The resolver under test only consults `graph.bindings`,
/// so this is the minimal setup that lets a test assert behaviour against
/// synthetic binding rows. `scope_id` matters because hygiene resolution
/// only considers bindings whose scope encloses the reference's.
fn testAppendBindingWithScopes(
    graph: *ScopeGraph,
    name: ast.StringId,
    scope_id: ScopeId,
    scopes: ScopeSet,
) !BindingId {
    const id: BindingId = @intCast(graph.bindings.items.len);
    var cloned_scopes = try scopes.clone(graph.allocator);
    var cloned_scopes_transferred = false;
    errdefer if (!cloned_scopes_transferred) cloned_scopes.deinit(graph.allocator);

    try graph.bindings.append(graph.allocator, .{
        .id = id,
        .name = name,
        .scope_id = scope_id,
        .kind = .variable,
        .span = .{ .start = 0, .end = 0 },
        .scopes = cloned_scopes,
    });
    cloned_scopes_transferred = true;
    return id;
}

test "resolveBindingByScopes ignores bindings whose scope does not enclose the reference" {
    const alloc = std.testing.allocator;
    var graph = try ScopeGraph.init(alloc);
    defer graph.deinit();

    const name: ast.StringId = 55;

    // Two sibling function scopes under the prelude. Neither encloses the
    // other, so a binding in one is never visible from the other — this is
    // the shape two sibling macro expansions produce.
    const first_scope = try graph.createScope(graph.prelude_scope, .function);
    const second_scope = try graph.createScope(graph.prelude_scope, .function);

    // Both bindings carry a scope set that IS a subset of the reference
    // set below, so only lexical visibility can separate them.
    var stamped: ScopeSet = .{};
    defer stamped.deinit(alloc);
    try stamped.add(alloc, 1);

    const first_binding = try testAppendBindingWithScopes(&graph, name, first_scope, stamped);
    _ = try testAppendBindingWithScopes(&graph, name, second_scope, stamped);

    var reference_scopes: ScopeSet = .{};
    defer reference_scopes.deinit(alloc);
    try reference_scopes.add(alloc, 1);
    try reference_scopes.add(alloc, 2);

    // Referenced from inside the first scope: the sibling's binding is not
    // a candidate at all, so this resolves rather than tying as ambiguous.
    try std.testing.expectEqual(
        @as(?BindingId, first_binding),
        graph.resolveBindingByScopes(first_scope, reference_scopes, name),
    );

    // Referenced from a third sibling that binds nothing: neither binding
    // is visible, so hygiene reports absence and the caller falls back to
    // the lexical chain instead of capturing an unrelated binding.
    const third_scope = try graph.createScope(graph.prelude_scope, .function);
    try std.testing.expectEqual(
        HygienicResolution.absent,
        graph.resolveBindingByScopesStrict(third_scope, reference_scopes, name),
    );
}

test "resolveBindingByScopes shadows between bindings that make the same hygiene claim" {
    const alloc = std.testing.allocator;
    var graph = try ScopeGraph.init(alloc);
    defer graph.deinit();

    const name: ast.StringId = 77;
    const body_scope = try graph.createScope(graph.prelude_scope, .block);

    // `x = 1; x = x + 1; x = x + 1` registers three bindings of one name in
    // one scope, all stamped by the same expansion. Identical scope sets
    // mean identical hygiene claims, so scope sets cannot discriminate them
    // and must not be asked to: choosing between them is ordinary lexical
    // shadowing. Resolution runs during the source-order collection walk,
    // so the bindings that exist at a reference are exactly those that
    // precede it, and the most recent one is the one it names.
    var stamped: ScopeSet = .{};
    defer stamped.deinit(alloc);
    try stamped.add(alloc, 1);

    _ = try testAppendBindingWithScopes(&graph, name, body_scope, stamped);
    _ = try testAppendBindingWithScopes(&graph, name, body_scope, stamped);
    const most_recent = try testAppendBindingWithScopes(&graph, name, body_scope, stamped);

    var reference_scopes: ScopeSet = .{};
    defer reference_scopes.deinit(alloc);
    try reference_scopes.add(alloc, 1);
    try reference_scopes.add(alloc, 2);

    try std.testing.expectEqual(
        @as(?BindingId, most_recent),
        graph.resolveBindingByScopes(body_scope, reference_scopes, name),
    );

    // A strictly more specific claim still wins outright over the whole
    // shadowing chain: hygiene refinement is not weakened by the tie-break.
    var more_specific: ScopeSet = .{};
    defer more_specific.deinit(alloc);
    try more_specific.add(alloc, 1);
    try more_specific.add(alloc, 2);
    const specific_binding = try testAppendBindingWithScopes(&graph, name, body_scope, more_specific);

    try std.testing.expectEqual(
        @as(?BindingId, specific_binding),
        graph.resolveBindingByScopes(body_scope, reference_scopes, name),
    );

    // And a DIFFERENT claim of the same size is still a genuine conflict.
    // Two expansions that stamp incomparable sets have no shadowing
    // relation to fall back on, so this must keep failing closed.
    var rival: ScopeSet = .{};
    defer rival.deinit(alloc);
    try rival.add(alloc, 2);
    try rival.add(alloc, 3);
    _ = try testAppendBindingWithScopes(&graph, name, body_scope, rival);

    var wide_reference: ScopeSet = .{};
    defer wide_reference.deinit(alloc);
    try wide_reference.add(alloc, 1);
    try wide_reference.add(alloc, 2);
    try wide_reference.add(alloc, 3);

    try std.testing.expect(graph.resolveBindingByScopesStrict(body_scope, wide_reference, name) == .ambiguous);
}

test "resolveBindingByScopes returns null when no binding matches name" {
    const alloc = std.testing.allocator;
    var graph = try ScopeGraph.init(alloc);
    defer graph.deinit();

    var binding_scopes: ScopeSet = .{};
    defer binding_scopes.deinit(alloc);
    try binding_scopes.add(alloc, 1);

    _ = try testAppendBindingWithScopes(&graph, 100, 0, binding_scopes);

    var ref_scopes: ScopeSet = .{};
    defer ref_scopes.deinit(alloc);
    try ref_scopes.add(alloc, 1);

    // Different name → no match.
    try std.testing.expectEqual(@as(?BindingId, null), graph.resolveBindingByScopes(0, ref_scopes, 999));
}

test "resolveBindingByScopes picks the binding whose scopes is the largest subset" {
    const alloc = std.testing.allocator;
    var graph = try ScopeGraph.init(alloc);
    defer graph.deinit();

    const name: ast.StringId = 42;

    // Outer binding: {1}
    var outer_scopes: ScopeSet = .{};
    defer outer_scopes.deinit(alloc);
    try outer_scopes.add(alloc, 1);
    const outer_id = try testAppendBindingWithScopes(&graph, name, 0, outer_scopes);

    // Inner binding: {1, 2} — strictly more specific.
    var inner_scopes: ScopeSet = .{};
    defer inner_scopes.deinit(alloc);
    try inner_scopes.add(alloc, 1);
    try inner_scopes.add(alloc, 2);
    const inner_id = try testAppendBindingWithScopes(&graph, name, 0, inner_scopes);

    // Reference inside inner: {1, 2, 3} — both bindings are subsets.
    var ref_scopes: ScopeSet = .{};
    defer ref_scopes.deinit(alloc);
    try ref_scopes.add(alloc, 1);
    try ref_scopes.add(alloc, 2);
    try ref_scopes.add(alloc, 3);

    const resolved = graph.resolveBindingByScopes(0, ref_scopes, name);
    try std.testing.expectEqual(@as(?BindingId, inner_id), resolved);

    // Reference at outer level: {1} — only the outer binding qualifies.
    var outer_ref: ScopeSet = .{};
    defer outer_ref.deinit(alloc);
    try outer_ref.add(alloc, 1);

    try std.testing.expectEqual(@as(?BindingId, outer_id), graph.resolveBindingByScopes(0, outer_ref, name));
}

test "resolveBindingByScopes returns null on ambiguity (tied maximal subsets)" {
    const alloc = std.testing.allocator;
    var graph = try ScopeGraph.init(alloc);
    defer graph.deinit();

    const name: ast.StringId = 7;

    // Two bindings whose scope sets have the same size but cover
    // different scopes. Both are subsets of the reference; neither
    // dominates the other.
    var a_scopes: ScopeSet = .{};
    defer a_scopes.deinit(alloc);
    try a_scopes.add(alloc, 1);

    var b_scopes: ScopeSet = .{};
    defer b_scopes.deinit(alloc);
    try b_scopes.add(alloc, 2);

    _ = try testAppendBindingWithScopes(&graph, name, 0, a_scopes);
    _ = try testAppendBindingWithScopes(&graph, name, 0, b_scopes);

    var ref_scopes: ScopeSet = .{};
    defer ref_scopes.deinit(alloc);
    try ref_scopes.add(alloc, 1);
    try ref_scopes.add(alloc, 2);

    // Ambiguity contract: returns null. Caller is expected to surface
    // a diagnostic with the candidate spans.
    try std.testing.expectEqual(@as(?BindingId, null), graph.resolveBindingByScopes(0, ref_scopes, name));
}

test "P1-03-05 hygiene rejects incomparable scope sets of different sizes" {
    const allocator = std.testing.allocator;
    const binding_name: ast.StringId = 83;
    const candidate_orders = [_][2][]const ScopeId{
        .{ &.{ 1, 2 }, &.{3} },
        .{ &.{3}, &.{ 1, 2 } },
    };

    for (candidate_orders) |candidate_order| {
        var graph = try ScopeGraph.init(allocator);
        defer graph.deinit();
        const body_scope = try graph.createScope(graph.prelude_scope, .block);
        const lexical_binding = try graph.createBinding(
            binding_name,
            body_scope,
            .variable,
            .{ .start = 0, .end = 1 },
        );

        for (candidate_order) |scope_ids| {
            var binding_scopes = ScopeSet.empty;
            defer binding_scopes.deinit(allocator);
            for (scope_ids) |scope_id| try binding_scopes.add(allocator, scope_id);
            _ = try testAppendBindingWithScopes(&graph, binding_name, body_scope, binding_scopes);
        }

        var reference_scopes = ScopeSet.empty;
        defer reference_scopes.deinit(allocator);
        for ([_]ScopeId{ 1, 2, 3 }) |scope_id| try reference_scopes.add(allocator, scope_id);

        try std.testing.expectEqual(
            @as(?BindingId, lexical_binding),
            graph.resolveBinding(body_scope, binding_name),
        );
        try std.testing.expect(graph.resolveBindingByScopesStrict(body_scope, reference_scopes, binding_name) == .ambiguous);
        try std.testing.expect(graph.resolveBindingHygienicStrict(body_scope, binding_name, reference_scopes) == .ambiguous);
        try std.testing.expectEqual(
            @as(?BindingId, null),
            graph.resolveBindingHygienic(body_scope, binding_name, reference_scopes),
        );
    }
}

test "P1-03-05 hygiene agrees with a finite scope inclusion oracle" {
    const allocator = std.testing.allocator;
    const binding_name: ast.StringId = 84;

    // All ordered triples over three scope tokens include unequal-size
    // rivals, later dominating candidates, and equal-set shadowing. The
    // bitmask oracle is independent of ScopeSet's sorted representation:
    // a winner must contain the union of every eligible candidate's set.
    for (1..8) |first_mask| {
        for (1..8) |second_mask| {
            for (1..8) |third_mask| {
                var graph = try ScopeGraph.init(allocator);
                defer graph.deinit();
                const body_scope = try graph.createScope(graph.prelude_scope, .block);
                const candidate_masks = [_]usize{ first_mask, second_mask, third_mask };
                const required_mask = first_mask | second_mask | third_mask;
                var expected_binding: ?BindingId = null;
                var candidate_bindings: [3]BindingId = undefined;

                for (candidate_masks, &candidate_bindings) |candidate_mask, *candidate_binding| {
                    var binding_scopes = ScopeSet.empty;
                    defer binding_scopes.deinit(allocator);
                    for (0..3) |token_index| {
                        if (candidate_mask & (@as(usize, 1) << @intCast(token_index)) != 0) {
                            try binding_scopes.add(allocator, @intCast(token_index + 1));
                        }
                    }
                    const binding_id = try testAppendBindingWithScopes(
                        &graph,
                        binding_name,
                        body_scope,
                        binding_scopes,
                    );
                    candidate_binding.* = binding_id;
                    if (candidate_mask == required_mask) expected_binding = binding_id;
                }

                var reference_scopes = ScopeSet.empty;
                defer reference_scopes.deinit(allocator);
                for ([_]ScopeId{ 1, 2, 3 }) |scope_id| try reference_scopes.add(allocator, scope_id);
                // An extra reference mark prevents an exact-set shortcut,
                // exercising the inclusion proof when a later candidate
                // resolves an earlier conflict without matching the full
                // reference set. Eligibility and the oracle stay unchanged.
                for (0..2) |reference_variant| {
                    if (reference_variant == 1) try reference_scopes.add(allocator, 4);
                    const result = graph.resolveBindingByScopesStrict(body_scope, reference_scopes, binding_name);
                    if (expected_binding) |expected| {
                        try std.testing.expectEqual(HygienicResolution{ .resolved = expected }, result);
                    } else switch (result) {
                        .ambiguous => |candidate| {
                            const conflicting = graph.findBindingOutsideScopes(
                                body_scope,
                                reference_scopes,
                                binding_name,
                                graph.bindings.items[candidate].scopes,
                            ).?;
                            // Check the witness independently with bitmasks:
                            // both sides must be incomparable, maximal, and
                            // the latest binding of their respective set.
                            for ([_]BindingId{ candidate, conflicting }) |witness| {
                                const witness_index = std.mem.indexOfScalar(BindingId, &candidate_bindings, witness).?;
                                const witness_mask = candidate_masks[witness_index];
                                for (candidate_masks, 0..) |candidate_mask, candidate_index| {
                                    if (candidate_mask == witness_mask) {
                                        try std.testing.expect(candidate_index <= witness_index);
                                    } else {
                                        try std.testing.expect(witness_mask & candidate_mask != witness_mask);
                                    }
                                }
                            }
                            const first_mask_value = candidate_masks[std.mem.indexOfScalar(BindingId, &candidate_bindings, candidate).?];
                            const second_mask_value = candidate_masks[std.mem.indexOfScalar(BindingId, &candidate_bindings, conflicting).?];
                            try std.testing.expect(first_mask_value & second_mask_value != first_mask_value);
                            try std.testing.expect(first_mask_value & second_mask_value != second_mask_value);
                        },
                        else => return error.ExpectedAmbiguousBinding,
                    }
                }
            }
        }
    }
}

test "resolveBindingByScopes ignores bindings whose scopes are NOT a subset of the reference" {
    const alloc = std.testing.allocator;
    var graph = try ScopeGraph.init(alloc);
    defer graph.deinit();

    const name: ast.StringId = 13;

    // Binding tagged with a scope that the reference does not carry.
    // This is the macro-introduced-name vs user-reference case: the
    // user reference must not see the macro's hidden binding.
    var hidden_scopes: ScopeSet = .{};
    defer hidden_scopes.deinit(alloc);
    try hidden_scopes.add(alloc, 99);

    _ = try testAppendBindingWithScopes(&graph, name, 0, hidden_scopes);

    // An empty-set binding carries NO hygiene claim: it is plain source
    // and resolves only through the lexical chain. It must not be a
    // scope-set candidate — otherwise a lone same-named source binding
    // anywhere in the graph would capture every stamped reference.
    var plain_scopes: ScopeSet = .{};
    defer plain_scopes.deinit(alloc);
    _ = try testAppendBindingWithScopes(&graph, name, 0, plain_scopes);

    // A binding stamped with a subset of the reference's set IS a
    // candidate and wins.
    var stamped_scopes: ScopeSet = .{};
    defer stamped_scopes.deinit(alloc);
    try stamped_scopes.add(alloc, 1);
    const stamped_id = try testAppendBindingWithScopes(&graph, name, 0, stamped_scopes);

    var ref_scopes: ScopeSet = .{};
    defer ref_scopes.deinit(alloc);
    try ref_scopes.add(alloc, 1);
    try ref_scopes.add(alloc, 2);

    const resolved = graph.resolveBindingByScopes(0, ref_scopes, name);
    try std.testing.expectEqual(@as(?BindingId, stamped_id), resolved);

    // With NO visible binding, the result must be null even though the
    // hidden binding shares the name.
    var graph2 = try ScopeGraph.init(alloc);
    defer graph2.deinit();

    var hidden2: ScopeSet = .{};
    defer hidden2.deinit(alloc);
    try hidden2.add(alloc, 99);
    _ = try testAppendBindingWithScopes(&graph2, name, 0, hidden2);

    try std.testing.expectEqual(@as(?BindingId, null), graph2.resolveBindingByScopes(0, ref_scopes, name));
}

test "P0-07 scope identity substrate distinguishes resolved absent and ambiguous hygiene results" {
    const allocator = std.testing.allocator;
    var graph = try ScopeGraph.init(allocator);
    defer graph.deinit();

    const name: ast.StringId = 71;

    var first_scopes: ScopeSet = .{};
    defer first_scopes.deinit(allocator);
    try first_scopes.add(allocator, 1);
    const first_binding = try testAppendBindingWithScopes(&graph, name, 0, first_scopes);

    var reference_scopes: ScopeSet = .{};
    defer reference_scopes.deinit(allocator);
    try reference_scopes.add(allocator, 1);
    try reference_scopes.add(allocator, 2);

    switch (graph.resolveBindingByScopesStrict(0, reference_scopes, name)) {
        .resolved => |binding_id| try std.testing.expectEqual(first_binding, binding_id),
        else => return error.ExpectedResolvedBinding,
    }
    try std.testing.expectEqual(
        HygienicResolution.absent,
        graph.resolveBindingByScopesStrict(0, reference_scopes, name + 1),
    );

    var second_scopes: ScopeSet = .{};
    defer second_scopes.deinit(allocator);
    try second_scopes.add(allocator, 2);
    _ = try testAppendBindingWithScopes(&graph, name, 0, second_scopes);

    try std.testing.expect(graph.resolveBindingByScopesStrict(0, reference_scopes, name) == .ambiguous);
}

test "P0-07 scope identity substrate falls back lexically only after genuine hygiene absence" {
    const allocator = std.testing.allocator;
    var graph = try ScopeGraph.init(allocator);
    defer graph.deinit();

    const function_scope = try graph.createScope(graph.prelude_scope, .function);
    const name: ast.StringId = 76;
    const lexical_binding = try graph.createBinding(
        name,
        function_scope,
        .variable,
        .{ .start = 0, .end = 1 },
    );

    var reference_scopes: ScopeSet = .{};
    defer reference_scopes.deinit(allocator);
    try reference_scopes.add(allocator, 99);

    switch (graph.resolveBindingHygienicStrict(function_scope, name, reference_scopes)) {
        .resolved => |binding_id| try std.testing.expectEqual(lexical_binding, binding_id),
        else => return error.ExpectedLexicalFallback,
    }
}

test "P0-07 scope identity substrate never falls back lexically after hygiene ambiguity" {
    const allocator = std.testing.allocator;
    var graph = try ScopeGraph.init(allocator);
    defer graph.deinit();

    const function_scope = try graph.createScope(graph.prelude_scope, .function);
    const name: ast.StringId = 81;
    const lexical_binding = try graph.createBinding(
        name,
        function_scope,
        .variable,
        .{ .start = 0, .end = 1 },
    );

    var first_scopes: ScopeSet = .{};
    defer first_scopes.deinit(allocator);
    try first_scopes.add(allocator, 1);
    _ = try testAppendBindingWithScopes(&graph, name, 0, first_scopes);

    var second_scopes: ScopeSet = .{};
    defer second_scopes.deinit(allocator);
    try second_scopes.add(allocator, 2);
    _ = try testAppendBindingWithScopes(&graph, name, 0, second_scopes);

    var reference_scopes: ScopeSet = .{};
    defer reference_scopes.deinit(allocator);
    try reference_scopes.add(allocator, 1);
    try reference_scopes.add(allocator, 2);

    try std.testing.expectEqual(
        @as(?BindingId, lexical_binding),
        graph.resolveBinding(function_scope, name),
    );
    try std.testing.expect(graph.resolveBindingHygienicStrict(function_scope, name, reference_scopes) == .ambiguous);
    try std.testing.expectEqual(
        @as(?BindingId, null),
        graph.resolveBindingHygienic(function_scope, name, reference_scopes),
    );
}

test "P0-07 scope identity substrate records generation-local pattern occurrences" {
    const allocator = std.testing.allocator;
    var graph = try ScopeGraph.init(allocator);
    defer graph.deinit();

    var first_pattern = ast.Pattern{
        .bind = .{
            .meta = .{ .span = .{ .start = 10, .end = 11 } },
            .name = 91,
        },
    };
    var second_pattern = ast.Pattern{
        .pin = .{
            .meta = .{ .span = .{ .start = 12, .end = 14 } },
            .name = 91,
        },
    };

    try graph.recordPatternOccurrence(&first_pattern, .{ .fresh_bind = 3 });
    try graph.recordPatternOccurrence(&second_pattern, .{ .lexical_pin = 3 });

    try std.testing.expectEqual(
        PatternOccurrence{ .fresh_bind = 3 },
        graph.patternOccurrence(&first_pattern).?,
    );
    try std.testing.expectEqual(
        PatternOccurrence{ .lexical_pin = 3 },
        graph.patternOccurrence(&second_pattern).?,
    );
}

test "P0-07 scope identity substrate rejects conflicting occurrence provenance" {
    const allocator = std.testing.allocator;
    var graph = try ScopeGraph.init(allocator);
    defer graph.deinit();

    var pattern = ast.Pattern{
        .bind = .{
            .meta = .{ .span = .{ .start = 20, .end = 21 } },
            .name = 101,
        },
    };

    try graph.recordPatternOccurrence(&pattern, .{ .fresh_bind = 4 });
    try graph.recordPatternOccurrence(&pattern, .{ .fresh_bind = 4 });
    try std.testing.expectError(
        error.ConflictingPatternOccurrence,
        graph.recordPatternOccurrence(&pattern, .{ .repeated_bind = 4 }),
    );
}

test "P0-07 scope identity substrate records generation-local source reference occurrences" {
    const allocator = std.testing.allocator;
    var graph = try ScopeGraph.init(allocator);
    defer graph.deinit();

    var first_reference = ast.Expr{
        .var_ref = .{
            .meta = .{ .span = .{ .start = 30, .end = 31 } },
            .name = 111,
        },
    };
    var second_reference = ast.Expr{
        .var_ref = .{
            .meta = .{ .span = .{ .start = 32, .end = 33 } },
            .name = 111,
        },
    };

    try graph.recordReferenceOccurrence(&first_reference, 7);
    try graph.recordReferenceOccurrence(&second_reference, 9);
    try graph.recordReferenceOccurrence(&second_reference, 9);

    try std.testing.expectEqual(
        @as(?BindingId, 7),
        graph.referenceOccurrence(&first_reference),
    );
    try std.testing.expectEqual(
        @as(?BindingId, 9),
        graph.referenceOccurrence(&second_reference),
    );
    try std.testing.expectError(
        error.ConflictingReferenceOccurrence,
        graph.recordReferenceOccurrence(&second_reference, 7),
    );
}

test "P0-07 R4-F3 scope identity substrate records binary size occurrences" {
    const allocator = std.testing.allocator;
    var graph = try ScopeGraph.init(allocator);
    defer graph.deinit();

    const function_scope = try graph.createScope(graph.prelude_scope, .function);
    const selected_binding = try graph.createBinding(
        121,
        function_scope,
        .pattern_bind,
        .{ .start = 40, .end = 46 },
    );
    const conflicting_binding = try graph.createBinding(
        121,
        function_scope,
        .pattern_bind,
        .{ .start = 50, .end = 56 },
    );

    var wildcard_pattern = ast.Pattern{
        .wildcard = .{ .meta = .{ .span = .{ .start = 60, .end = 61 } } },
    };
    var segment = ast.BinarySegment{
        .meta = .{ .span = .{ .start = 60, .end = 80 } },
        .value = .{ .pattern = &wildcard_pattern },
        .type_spec = .string,
        .endianness = .big,
        .size = null,
    };

    try graph.recordBinarySizeOccurrence(&segment, selected_binding);
    try graph.recordBinarySizeOccurrence(&segment, selected_binding);
    try std.testing.expectEqual(
        @as(?BindingId, selected_binding),
        graph.binarySizeOccurrence(&segment),
    );
    try std.testing.expectError(
        error.ConflictingBinarySizeOccurrence,
        graph.recordBinarySizeOccurrence(&segment, conflicting_binding),
    );

    graph.removeBinarySizeOccurrence(&segment);
    try std.testing.expectEqual(
        @as(?BindingId, null),
        graph.binarySizeOccurrence(&segment),
    );
}
