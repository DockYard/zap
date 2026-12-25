const std = @import("std");
const builtin = @import("builtin");
const ast = @import("ast.zig");
const scope = @import("scope.zig");
const diagnostics = @import("diagnostics.zig");

const MAX_COLLECTOR_AST_WALK_NODES: usize = 1_000_000;
const MAX_COLLECTOR_AST_WALK_DEPTH: usize = 1024;

const CollectorAstWalkBudget = struct {
    nodes: usize = 0,
    depth: usize = 0,
    max_nodes: usize = MAX_COLLECTOR_AST_WALK_NODES,
    max_depth: usize = MAX_COLLECTOR_AST_WALK_DEPTH,

    fn enter(self: *CollectorAstWalkBudget) !void {
        if (self.nodes >= self.max_nodes or self.depth >= self.max_depth) {
            return error.CollectorAstWalkBudgetExceeded;
        }
        self.nodes += 1;
        self.depth += 1;
    }

    fn leave(self: *CollectorAstWalkBudget) void {
        std.debug.assert(self.depth != 0);
        self.depth -= 1;
    }
};

const PatternRowKey = struct {
    name: ast.StringId,
    scopes: []const scope.ScopeId,
};

const PatternRowKeyContext = struct {
    pub fn hash(_: PatternRowKeyContext, key: PatternRowKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&key.name));
        hasher.update(std.mem.sliceAsBytes(key.scopes));
        return hasher.final();
    }

    pub fn eql(_: PatternRowKeyContext, left: PatternRowKey, right: PatternRowKey) bool {
        return left.name == right.name and
            std.mem.eql(scope.ScopeId, left.scopes, right.scopes);
    }
};

const PatternRowBinding = struct {
    binding_id: scope.BindingId,
    fresh_index: usize,
};

const PatternRowBindingMap = std.HashMapUnmanaged(
    PatternRowKey,
    PatternRowBinding,
    PatternRowKeyContext,
    std.hash_map.default_max_load_percentage,
);

const BinaryAuthorityRange = struct {
    start: usize,
    end: usize,
};

const PatternRowContext = struct {
    allocator: std.mem.Allocator,
    first_bindings: PatternRowBindingMap = .empty,
    fresh_binding_count: usize = 0,
    binary_authority_ranges: std.ArrayListUnmanaged(BinaryAuthorityRange) = .empty,
    binary_authority_publication_work: if (builtin.is_test) usize else void =
        if (builtin.is_test) 0 else {},

    fn deinit(self: *PatternRowContext) void {
        self.binary_authority_ranges.deinit(self.allocator);
        self.first_bindings.deinit(self.allocator);
    }

    fn find(self: *const PatternRowContext, key: PatternRowKey) ?PatternRowBinding {
        return self.first_bindings.get(key);
    }

    fn put(
        self: *PatternRowContext,
        key: PatternRowKey,
        binding_id: scope.BindingId,
    ) !void {
        std.debug.assert(self.first_bindings.get(key) == null);
        const fresh_index = self.fresh_binding_count;
        try self.first_bindings.put(self.allocator, key, .{
            .binding_id = binding_id,
            .fresh_index = fresh_index,
        });
        self.fresh_binding_count += 1;
    }

    fn freshBindingCheckpoint(self: *const PatternRowContext) usize {
        return self.fresh_binding_count;
    }

    fn binaryAuthorityCheckpoint(self: *const PatternRowContext) usize {
        return self.binary_authority_ranges.items.len;
    }

    fn containsBinaryAuthority(
        self: *const PatternRowContext,
        fresh_index: usize,
    ) bool {
        var low: usize = 0;
        var high = self.binary_authority_ranges.items.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const range = self.binary_authority_ranges.items[middle];
            if (fresh_index < range.start) {
                high = middle;
            } else if (fresh_index >= range.end) {
                low = middle + 1;
            } else {
                return true;
            }
        }
        return false;
    }

    fn publishFreshBindingsSince(
        self: *PatternRowContext,
        checkpoint: usize,
    ) !void {
        if (checkpoint > self.fresh_binding_count)
            return error.MalformedBinaryAuthorityState;
        if (self.binary_authority_ranges.items.len > 0) {
            const previous = self.binary_authority_ranges.items[
                self.binary_authority_ranges.items.len - 1
            ];
            if (previous.end > checkpoint)
                return error.MalformedBinaryAuthorityState;
        }
        if (checkpoint == self.fresh_binding_count) return;
        try self.binary_authority_ranges.append(self.allocator, .{
            .start = checkpoint,
            .end = self.fresh_binding_count,
        });
        if (builtin.is_test) self.binary_authority_publication_work += 1;
    }

    fn rollbackBinaryAuthorities(
        self: *PatternRowContext,
        checkpoint: usize,
    ) void {
        std.debug.assert(checkpoint <= self.binary_authority_ranges.items.len);
        self.binary_authority_ranges.shrinkRetainingCapacity(checkpoint);
    }
};

// ============================================================
// Declaration collector
//
// Walks the surface AST and:
//   1. Creates scopes for structs, functions, blocks
//   2. Collects type/opaque/struct declarations
//   3. Groups function clauses into families
//   4. Processes alias and import declarations
//   5. Hoists local defs to their enclosing block scope
// ============================================================

pub const Collector = struct {
    allocator: std.mem.Allocator,
    graph: scope.ScopeGraph,
    interner: *const ast.StringInterner,
    errors: std.ArrayList(Error),
    /// Pre-interned StringId for the auto-import struct's name (see
    /// `discovery.kernel_struct_name`). Stored interned because each
    /// per-struct collect pass tests it against the struct's own name
    /// to avoid injecting a self-import. Optional so unit tests that
    /// don't care about auto-import can pass null.
    kernel_name_id: ?ast.StringId,
    /// True only while a staged refresh deliberately re-collects a
    /// substituted declaration into this graph. Desugar reuses unchanged
    /// subtrees of the expanded AST, so a re-collected declaration can
    /// contain nodes that already carry occurrences from the superseded
    /// walk; the refresh walk replaces those records. Outside refresh the
    /// occurrence-conflict invariant stays fully strict — a conflict there
    /// means two walks genuinely disagreed about the same generation.
    occurrence_refresh: bool = false,
    pub const Error = diagnostics.Diagnostic;

    pub fn init(
        allocator: std.mem.Allocator,
        interner: *const ast.StringInterner,
        kernel_name_id: ?ast.StringId,
    ) std.mem.Allocator.Error!Collector {
        return .{
            .allocator = allocator,
            .graph = try scope.ScopeGraph.init(allocator),
            .interner = interner,
            .errors = .empty,
            .kernel_name_id = kernel_name_id,
        };
    }

    pub fn deinit(self: *Collector) void {
        self.graph.deinit();
        self.errors.deinit(self.allocator);
    }

    /// Check if a struct has an explicit `import Kernel` or `import Kernel, except: [...]`.
    fn hasExplicitKernelImport(_: *const Collector, mod: *const ast.StructDecl, kernel_id: ast.StringId) bool {
        for (mod.items) |item| {
            switch (item) {
                .import_decl => |id_decl| {
                    if (id_decl.struct_path.parts.len == 1 and id_decl.struct_path.parts[0] == kernel_id)
                        return true;
                },
                .use_decl => |ud| {
                    if (ud.struct_path.parts.len == 1 and ud.struct_path.parts[0] == kernel_id)
                        return true;
                },
                else => {},
            }
        }
        return false;
    }

    fn addError(self: *Collector, message: []const u8, span: ast.SourceSpan) !void {
        try self.errors.append(self.allocator, .{
            .severity = .@"error",
            .domain = .name,
            .message = message,
            .span = span,
        });
    }

    /// Report that no `kind` is called `name`, where the name is written: in the
    /// declaration at `declaration_span`, which stands in for a name that a macro
    /// wrote.
    fn reportUnknownName(self: *Collector, kind: scope.ScopeGraph.NamedKind, name: ast.StructName, declaration_span: ast.SourceSpan) !void {
        const written_name = try self.formatStructName(name);
        defer self.allocator.free(written_name);
        const message = try std.fmt.allocPrint(self.allocator, "I cannot find a {s} named `{s}`", .{
            if (kind == .protocol) "protocol" else "type",
            written_name,
        });
        errdefer self.allocator.free(message);
        const help = try self.graph.unknownNameHelp(self.allocator, @constCast(self.interner), kind, written_name);
        errdefer if (help) |text| self.allocator.free(text);
        try self.errors.append(self.allocator, .{
            .severity = .@"error",
            .domain = .name,
            .message = message,
            .span = if (name.span.end > name.span.start) name.span else declaration_span,
            .label = "not found",
            .help = help,
        });
    }

    fn enterAstWalkBudget(self: *Collector, budget: *CollectorAstWalkBudget, span: ast.SourceSpan) !void {
        budget.enter() catch |err| switch (err) {
            error.CollectorAstWalkBudgetExceeded => {
                try self.addError(
                    "collector AST traversal budget exceeded while walking macro-expanded syntax",
                    span,
                );
                return err;
            },
        };
    }

    /// True for identifiers that begin with a single underscore (`_foo`)
    /// and are therefore reserved for "intentionally unused" bindings —
    /// not legal as function or macro names.  Double-underscore names
    /// (`__using__`, `__before_compile__`, etc.) are the language-hook
    /// namespace and stay legal.
    fn isReservedUnderscoreName(text: []const u8) bool {
        if (text.len == 0) return false;
        if (text[0] != '_') return false;
        if (text.len >= 2 and text[1] == '_') return false;
        return true;
    }

    fn rejectUnderscoreFunctionName(self: *Collector, name: ast.StringId, span: ast.SourceSpan, kind: []const u8) !bool {
        const text = self.interner.get(name);
        if (!isReservedUnderscoreName(text)) return false;
        const message = try std.fmt.allocPrint(
            self.allocator,
            "{s} `{s}` cannot start with `_` — single-underscore names are reserved for intentionally-unused bindings; rename to `{s}` or, if this is a language hook, use `__{s}__`",
            .{ kind, text, text[1..], text[1..] },
        );
        try self.addError(message, span);
        return true;
    }

    /// True for names inside the compiler-generated helper namespaces.
    /// The compiler mints these from source-derived material (function
    /// name + arity + clause index, or a closure counter), so the exact
    /// names are predictable — a source declaration claiming one breaks
    /// or redirects the generated entity (the P1-02-A helper-prediction
    /// class, demonstrated live: a source `main__1__clause_0` broke a
    /// legitimate multi-clause `main/1`'s compilation). `__for_` is the
    /// for-comprehension helper desugar mints (`__for_{N}`, a private
    /// struct function called by name) and `__fnref_eta_` its
    /// function-reference eta wrapper (`__fnref_eta_{N}_{fn}`); desugar
    /// marks both declarations `.compiler_generated`, which is what admits
    /// them.
    pub fn isGeneratedNamespaceName(text: []const u8) bool {
        if (std.mem.indexOf(u8, text, "__clause_") != null) return true;
        const generated_prefixes = [_][]const u8{ ast.anonymous_function_name_prefix, "__fnref_eta_", "__closure_", "__for_" };
        for (generated_prefixes) |prefix| {
            if (std.mem.startsWith(u8, text, prefix)) return true;
        }
        return false;
    }

    fn rejectGeneratedNamespaceName(self: *Collector, name: ast.StringId, span: ast.SourceSpan, kind: []const u8) !bool {
        const text = self.interner.get(name);
        if (!isGeneratedNamespaceName(text)) return false;
        const message = try std.fmt.allocPrint(
            self.allocator,
            "{s} `{s}` uses a compiler-generated helper namespace — names containing `__clause_` or starting with `__anon_fn_`, `__fnref_eta_`, `__closure_`, or `__for_` are reserved for entities the compiler mints; rename the {s}",
            .{ kind, text, kind },
        );
        try self.addError(message, span);
        return true;
    }

    /// Provenance of an anonymous function's declaration. Its name is
    /// compiler-owned: the parser and the macro-data decoder both mint it
    /// into the anonymous-function namespace and never take a
    /// caller-supplied name, and desugar's rewrites carry provenance (the
    /// per-expansion rename) or set it (the function-reference eta
    /// wrapper). Syntactic position alone admits nothing: an anonymous
    /// declaration under any other name that is not marked
    /// compiler-generated is judged as a source claim, so it cannot occupy
    /// another reserved namespace such as desugar's `__for_N`.
    fn anonymousFunctionOrigin(self: *const Collector, decl: *const ast.FunctionDecl) ast.FunctionDecl.Origin {
        if (decl.origin == .compiler_generated) return .compiler_generated;
        if (std.mem.startsWith(u8, self.interner.get(decl.name), ast.anonymous_function_name_prefix)) return .compiler_generated;
        return .source;
    }

    /// Claim `name` for one type declaration through the scope graph's
    /// type-level name claim (`ScopeGraph.registerType`): exactly one
    /// admitted owner per type-level name, shared with protocols, so a
    /// later union, struct, alias or opaque can never silently replace an
    /// earlier type's or protocol's identity. Returns the new TypeId, or
    /// null when the name is already owned — then nothing was registered
    /// and a located diagnostic that points back at the admitted owner is
    /// recorded.
    fn claimTypeName(
        self: *Collector,
        name: ast.StringId,
        scope_id: scope.ScopeId,
        kind: scope.TypeKind,
        params: []const ast.TypeParam,
        declaration_span: ast.SourceSpan,
    ) !?scope.TypeId {
        switch (try self.graph.registerType(name, scope_id, kind, params, declaration_span)) {
            .registered => |type_id| return type_id,
            .already_defined => |admitted_owner| {
                try self.reportTypeLevelNameConflict(.type, name, declaration_span, admitted_owner);
                return null;
            },
        }
    }

    /// Record that a `claimant` declaration at `declaration_span` was
    /// refused `name` because `admitted_owner` already owns it in the
    /// type-level namespace, pointing back at the owner's declaration.
    fn reportTypeLevelNameConflict(
        self: *Collector,
        claimant: std.meta.Tag(scope.TypeLevelNameOwner),
        name: ast.StringId,
        declaration_span: ast.SourceSpan,
        admitted_owner: scope.TypeLevelNameOwner,
    ) !void {
        const owner_kind: std.meta.Tag(scope.TypeLevelNameOwner) = admitted_owner;
        const message = if (owner_kind == claimant)
            try std.fmt.allocPrint(self.allocator, "{s} '{s}' is already defined", .{ @tagName(claimant), self.interner.get(name) })
        else
            try std.fmt.allocPrint(self.allocator, "{s} '{s}' is already defined as a {s}", .{ @tagName(claimant), self.interner.get(name), @tagName(owner_kind) });
        errdefer self.allocator.free(message);
        try self.addErrorWithFirstDefinition(message, declaration_span, self.graph.typeLevelNameOwnerSpan(admitted_owner));
    }

    /// Record a name-domain error at `span` whose secondary span points
    /// back at the declaration that first claimed the name.
    fn addErrorWithFirstDefinition(self: *Collector, message: []const u8, span: ast.SourceSpan, first_definition_span: ast.SourceSpan) !void {
        const related_spans = try self.allocator.alloc(diagnostics.RelatedSpan, 1);
        errdefer self.allocator.free(related_spans);
        related_spans[0] = .{
            .span = first_definition_span,
            .message = "first defined here",
        };
        try self.errors.append(self.allocator, .{
            .severity = .@"error",
            .domain = .name,
            .message = message,
            .span = span,
            .related_spans = related_spans,
        });
    }

    // ============================================================
    // Top-level collection entry point
    // ============================================================

    pub fn collectProgram(self: *Collector, program: *const ast.Program) !void {
        try self.collectProgramSurface(program);

        // Second pass: resolve struct extends (copy parent fields into children)
        try self.resolveNestedStructExtends();

        // Third pass: resolve struct extends (copy parent function families into children)
        try self.resolveStructExtends(program);

        // Fourth pass: scan struct attributes for `@native_type = "..."`
        // declarations and populate the scope graph's native-type
        // registry. The compiler's runtime-cell dispatch (List, Map,
        // Range, String) reads this registry instead of comparing
        // struct names against hardcoded string literals.
        self.registerNativeTypes();
    }

    pub fn collectProgramSurface(self: *Collector, program: *const ast.Program) !void {
        // Process top-level structs
        for (program.structs) |*mod| {
            try self.collectStruct(mod, self.graph.prelude_scope);
        }

        // Process top-level items (functions, types outside structs)
        // Structs are already processed above via program.structs, skip them here.
        // Top-level attributes are attached to the next definition.
        var pending_top_attrs: std.ArrayList(scope.Attribute) = .empty;
        defer pending_top_attrs.deinit(self.allocator);
        for (program.top_items) |item| {
            switch (item) {
                .attribute => |attr| {
                    try pending_top_attrs.append(self.allocator, .{
                        .name = attr.name,
                        .type_expr = attr.type_expr,
                        .value = attr.value,
                    });
                },
                .struct_decl, .priv_struct_decl => |sd| {
                    // Struct already collected above. Attach pending attributes if any.
                    for (pending_top_attrs.items) |top_attr| {
                        try self.attachTopLevelAttributeToStruct(sd, top_attr);
                    }
                    pending_top_attrs.clearRetainingCapacity();
                },
                .union_decl => |ed| {
                    if (try self.collectUnion(ed, self.graph.prelude_scope)) |type_id| {
                        for (pending_top_attrs.items) |top_attr| {
                            try self.graph.types.items[type_id].attributes.append(self.allocator, top_attr);
                        }
                    }
                    pending_top_attrs.clearRetainingCapacity();
                },
                .protocol, .priv_protocol => |proto| {
                    try self.collectProtocol(proto);
                    for (pending_top_attrs.items) |top_attr| {
                        try self.attachTopLevelAttributeToProtocol(proto, top_attr);
                    }
                    pending_top_attrs.clearRetainingCapacity();
                },
                .function => |func| {
                    try self.collectFunction(func, self.graph.prelude_scope);
                    pending_top_attrs.clearRetainingCapacity();
                },
                .priv_function => |func| {
                    try self.collectFunction(func, self.graph.prelude_scope);
                    pending_top_attrs.clearRetainingCapacity();
                },
                .macro => |mac| {
                    try self.collectMacro(mac, self.graph.prelude_scope);
                    pending_top_attrs.clearRetainingCapacity();
                },
                .priv_macro => |mac| {
                    try self.collectMacro(mac, self.graph.prelude_scope);
                    pending_top_attrs.clearRetainingCapacity();
                },
                .type_decl => |td| {
                    if (try self.collectType(td, self.graph.prelude_scope)) |type_id| {
                        for (pending_top_attrs.items) |top_attr| {
                            try self.graph.types.items[type_id].attributes.append(self.allocator, top_attr);
                        }
                    }
                    pending_top_attrs.clearRetainingCapacity();
                },
                .opaque_decl => |od| {
                    if (try self.collectOpaque(od, self.graph.prelude_scope)) |type_id| {
                        for (pending_top_attrs.items) |top_attr| {
                            try self.graph.types.items[type_id].attributes.append(self.allocator, top_attr);
                        }
                    }
                    pending_top_attrs.clearRetainingCapacity();
                },
                .impl_decl, .priv_impl_decl => |impl_d| {
                    try self.collectImpl(impl_d);
                    pending_top_attrs.clearRetainingCapacity();
                },
                .error_decl, .priv_error_decl => {
                    // `pub error` / `error` declarations are rewritten to
                    // `pub struct + pub impl Error for X` by the
                    // front-end desugar pass (`src/desugar.zig`). The
                    // dedicated `applyErrorDeclDesugar` step in
                    // `src/compiler.zig` runs that rewrite before any
                    // collect pass, so by the time the collector sees a
                    // program every `ErrorDecl` has already been replaced
                    // with a `StructDecl + ImplDecl` pair plus any
                    // surviving `@doc`. Reaching this arm means a unit
                    // skipped the early-desugar — instead of panicking
                    // (which would surface as an unhelpful crash), we
                    // simply ignore the node and let the downstream
                    // desugar-then-final-collect cycle pick it up.
                    pending_top_attrs.clearRetainingCapacity();
                },
            }
        }
    }

    pub fn finalizeCollectedPrograms(self: *Collector, programs: []const ast.Program) !void {
        // Second pass: resolve struct extends (copy parent fields into children)
        try self.resolveNestedStructExtends();

        // Third pass: resolve struct extends (copy parent function families into children)
        for (programs) |program| {
            try self.resolveStructExtends(&program);
        }

        // Fourth pass: see `collectProgram` for rationale.
        self.registerNativeTypes();
    }

    /// Scan all collected struct entries and register any that opt in
    /// to a native type kind via `@native_type = "<kind>"`. The
    /// attribute value must be a string literal whose contents match a
    /// `NativeTypeKind` (`"list"`, `"map"`, `"range"`, `"string"`).
    /// Other values are silently ignored — the user-visible diagnostic
    /// for a misspelled native-type attribute would be that the
    /// corresponding compiler dispatch falls back to a no-op rather
    /// than special-casing the struct, which surfaces as a normal
    /// "no such function" error from the affected call site.
    fn registerNativeTypes(self: *Collector) void {
        const native_type_attr_id = self.interner.lookupExisting("native_type") orelse return;
        for (self.graph.structs.items) |entry| {
            for (entry.attributes.items) |attr| {
                if (attr.name != native_type_attr_id) continue;
                const value = attr.value orelse continue;
                if (value.* != .string_literal) continue;
                const kind_name = self.interner.get(value.string_literal.value);
                const kind = scope.NativeTypeKind.fromName(kind_name) orelse continue;
                if (entry.name.parts.len != 1) continue;
                self.graph.registerNativeType(kind, entry.name.parts[0]);
            }
        }
    }

    fn sameSourceSpan(left: ast.SourceSpan, right: ast.SourceSpan) bool {
        return left.start == right.start and
            left.end == right.end and
            left.source_id == right.source_id;
    }

    fn sameStructName(left: ast.StructName, right: ast.StructName) bool {
        if (left.parts.len != right.parts.len) return false;
        for (left.parts, right.parts) |left_part, right_part| {
            if (left_part != right_part) return false;
        }
        return true;
    }

    fn sameStructDeclIdentity(left: *const ast.StructDecl, right: *const ast.StructDecl) bool {
        return sameStructName(left.name, right.name) and
            sameSourceSpan(left.meta.span, right.meta.span);
    }

    fn sameProtocolDeclIdentity(left: *const ast.ProtocolDecl, right: *const ast.ProtocolDecl) bool {
        return sameStructName(left.name, right.name) and
            sameSourceSpan(left.meta.span, right.meta.span);
    }

    fn attachTopLevelAttributeToStruct(self: *Collector, decl: *const ast.StructDecl, top_attr: scope.Attribute) !void {
        for (self.graph.structs.items) |*mod_entry| {
            if (sameStructDeclIdentity(mod_entry.decl, decl)) {
                try mod_entry.attributes.append(self.allocator, top_attr);
                return;
            }
        }
    }

    fn attachTopLevelAttributeToProtocol(self: *Collector, decl: *const ast.ProtocolDecl, top_attr: scope.Attribute) !void {
        for (self.graph.protocols.items) |*proto_entry| {
            if (sameProtocolDeclIdentity(proto_entry.decl, decl)) {
                try proto_entry.attributes.append(self.allocator, top_attr);
                return;
            }
        }
    }

    // ============================================================
    // Struct collection
    // ============================================================

    fn collectStruct(self: *Collector, mod: *const ast.StructDecl, parent_scope: scope.ScopeId) !void {
        // A struct name segment may not end with `_`. The IR's injective
        // symbol encoding escapes `_` to `__` and joins the struct prefix
        // to the function name with `__`, so a trailing underscore runs
        // into a function name's leading underscores: struct `A__` with
        // function `b` and struct `A` with function `__b` would both
        // encode as `A______b__N`.
        for (mod.name.parts) |part| {
            const segment = self.interner.get(part);
            if (!std.mem.endsWith(u8, segment, "_")) continue;
            const message = try std.fmt.allocPrint(
                self.allocator,
                "struct name segment '{s}' ends with an underscore: a trailing `_` makes the struct's compiled symbols ambiguous with a function name that starts with `_`; rename the struct",
                .{segment},
            );
            errdefer self.allocator.free(message);
            try self.addError(message, mod.meta.span);
            return;
        }
        // Transactional struct-name claim: the canonical struct name is
        // checked BEFORE any scope, type, or registry mutation, and it
        // fires for EVERY struct shape — an empty marker struct is a
        // nominal type with the same claim weight as an item-bearing
        // declaration, so a marker cannot shadow an admitted owner by
        // shape. (The type-level name claim below runs after the struct's
        // scope exists; see there.)
        for (self.graph.structs.items) |existing| {
            if (existing.name.parts.len == mod.name.parts.len) {
                var all_equal = true;
                for (existing.name.parts, mod.name.parts) |a, b| {
                    if (a != b) {
                        all_equal = false;
                        break;
                    }
                }
                if (all_equal) {
                    // Build the full qualified name for the error message
                    var name_parts: std.ArrayListUnmanaged(u8) = .empty;
                    defer name_parts.deinit(self.allocator);
                    for (mod.name.parts, 0..) |part, i| {
                        if (i > 0) try name_parts.appendSlice(self.allocator, ".");
                        try name_parts.appendSlice(self.allocator, self.interner.get(part));
                    }
                    const full_name = name_parts.items;
                    const msg = try std.fmt.allocPrint(self.allocator, "struct '{s}' is already defined", .{full_name});
                    errdefer self.allocator.free(msg);
                    try self.addErrorWithFirstDefinition(msg, mod.meta.span, existing.decl.meta.span);
                    return;
                }
            }
        }

        // The full qualified name (e.g., "Zap.Env"). Any OOM during
        // composition propagates as a hard error so a truncated name never
        // reaches a registry.
        const qualified_name: ?ast.StringId = if (mod.name.parts.len > 0)
            try mod.name.internDotted(self.allocator, @constCast(self.interner))
        else
            null;

        // A protocol owns its name's `Name.function(...)` call namespace —
        // every call through the name is protocol dispatch — so a struct
        // of ANY shape cannot share it: even a function-only struct's
        // functions would be silently unreachable. Checked, like the
        // struct-name claim, before any mutation.
        if (qualified_name) |name_id| {
            if (self.graph.typeLevelNameOwner(name_id)) |owner| {
                if (owner == .protocol) {
                    const message = try std.fmt.allocPrint(self.allocator, "struct '{s}' is already defined as a protocol", .{self.interner.get(name_id)});
                    errdefer self.allocator.free(message);
                    try self.addErrorWithFirstDefinition(message, mod.meta.span, self.graph.typeLevelNameOwnerSpan(owner));
                    return;
                }
            }
        }

        // Data structs and truly empty marker structs are nominal types.
        // Function-only structs remain module-like namespaces and are not
        // registered as value types (which is what lets `pub union Option`
        // and the function-only `pub struct Option` compose under one
        // name).
        const nominal_type_name: ?ast.StringId = if (mod.fields.len > 0 or mod.items.len == 0) qualified_name else null;
        // A nominal struct claims its type-level name (`registerType`,
        // shared with protocols) before the struct is mapped or
        // registered. The claim cannot run before the struct's scope is
        // created: the type entry records that scope as its own, and a
        // scope id exists only once the scope is appended. A refused claim
        // therefore leaves one inert scope behind — no node-scope mapping,
        // no struct-registry entry, no type entry, nothing that resolves
        // into it — and registers nothing else.
        const mod_scope = try self.graph.createScope(parent_scope, .struct_scope);
        if (nominal_type_name) |type_name_id| {
            const claimed = try self.claimTypeName(type_name_id, mod_scope, .{ .struct_type = mod }, &.{}, mod.meta.span);
            if (claimed == null) return;
        }
        try self.graph.node_scope_map.put(scope.ScopeGraph.spanKey(mod.meta.span), mod_scope);
        try self.graph.registerStruct(mod.name, mod_scope, mod);

        // Auto-import Kernel into every struct (Elixir-style).
        // Skip if: (a) this IS Kernel, or (b) struct has an explicit Kernel import.
        if (self.kernel_name_id) |kid| {
            const is_kernel = mod.name.parts.len == 1 and mod.name.parts[0] == kid;
            if (!is_kernel and !self.hasExplicitKernelImport(mod, kid)) {
                const parts = try self.allocator.alloc(ast.StringId, 1);
                parts[0] = kid;

                var imported_scope = scope.ImportedScope{
                    .source_struct = .{ .parts = parts, .span = mod.meta.span },
                    .owns_source_struct_parts = true,
                    .filter = .all,
                    .imported_families = std.AutoHashMap(scope.FamilyKey, scope.FunctionFamilyId).init(self.allocator),
                    .imported_types = std.AutoHashMap(ast.StringId, scope.TypeId).init(self.allocator),
                    // Implicit Elixir-style auto-import: explicit `use`/`import`
                    // declarations in the struct body shadow it for same-named
                    // macros/symbols (see ImportedScope.is_implicit).
                    .is_implicit = true,
                };
                var imported_scope_transferred = false;
                errdefer if (!imported_scope_transferred) imported_scope.deinit(self.allocator);

                try self.graph.getScopeMut(mod_scope).imports.append(self.allocator, imported_scope);
                imported_scope_transferred = true;
            }
        }

        // Track pending attributes to attach to the next function/macro
        var pending_attrs: std.ArrayListUnmanaged(scope.Attribute) = .empty;

        for (mod.items) |item| {
            switch (item) {
                .function => |func| {
                    try self.collectFunctionWithAttrs(func, mod_scope, &pending_attrs);
                    pending_attrs = .empty;
                },
                .priv_function => |func| {
                    try self.collectFunctionWithAttrs(func, mod_scope, &pending_attrs);
                    pending_attrs = .empty;
                },
                .macro => |mac| {
                    try self.collectMacroWithAttrs(mac, mod_scope, &pending_attrs);
                    pending_attrs = .empty;
                },
                .priv_macro => |mac| {
                    try self.collectMacroWithAttrs(mac, mod_scope, &pending_attrs);
                    pending_attrs = .empty;
                },
                .attribute => |attr| {
                    // All attributes inside struct bodies are pending for the next definition
                    try pending_attrs.append(self.allocator, .{
                        .name = attr.name,
                        .type_expr = attr.type_expr,
                        .value = attr.value,
                    });
                },
                .type_decl => |td| {
                    // A `type` alias CONSUMES the attributes queued before it
                    // (its @doc), attaching them to the TYPE entry — without
                    // this they stayed pending and mis-attached to the next
                    // FUNCTION as a duplicate @doc (surfaced by the Server
                    // verdict aliases, docs/server-design.md).
                    if (try self.collectType(td, mod_scope)) |type_id| {
                        for (pending_attrs.items) |pending_attr| {
                            try self.graph.types.items[type_id].attributes.append(self.allocator, pending_attr);
                        }
                    }
                    pending_attrs = .empty;
                },
                .opaque_decl => |od| {
                    if (try self.collectOpaque(od, mod_scope)) |type_id| {
                        for (pending_attrs.items) |pending_attr| {
                            try self.graph.types.items[type_id].attributes.append(self.allocator, pending_attr);
                        }
                    }
                    pending_attrs = .empty;
                },
                .struct_decl => |sd| try self.collectNestedStruct(sd, mod_scope),
                .union_decl => |ed| _ = try self.collectUnion(ed, mod_scope),
                .alias_decl => |ad| try self.collectAlias(ad, mod_scope),
                .import_decl => |id_decl| try self.collectImport(id_decl, mod_scope),
                .use_decl => |ud| {
                    // `use Struct` expands to `import Struct` — collect the import directly
                    const import_decl = try self.allocator.create(ast.ImportDecl);
                    import_decl.* = .{
                        .meta = ud.meta,
                        .struct_path = ud.struct_path,
                        .filter = null, // import all
                    };
                    try self.collectImport(import_decl, mod_scope);
                    if (ud.opts) |options| try self.collectExprScopes(options, mod_scope);
                },
                .struct_level_expr => |expr| {
                    try self.collectExprScopes(expr, mod_scope);
                },
            }
        }

        // Any remaining pending attributes are struct-level (not attached to a function)
        if (pending_attrs.items.len > 0) {
            // Find the struct entry and attach the attributes
            for (self.graph.structs.items) |*mod_entry| {
                if (mod_entry.scope_id == mod_scope) {
                    for (pending_attrs.items) |attr| {
                        try mod_entry.attributes.append(self.allocator, attr);
                    }
                    break;
                }
            }
        }

        // Broadcast each `@available_on` capability gate across every arity of
        // the gated name (now that the full name→arities family set for this
        // struct is collected), so the gate cannot be bypassed via a different
        // arity. A no-op when no member is gated.
        try self.broadcastAvailableOnAcrossArities(mod_scope);
    }

    // ============================================================
    // Function collection — family grouping
    // ============================================================

    fn collectFunctionWithAttrs(
        self: *Collector,
        func: *const ast.FunctionDecl,
        parent_scope: scope.ScopeId,
        pending_attrs: *std.ArrayListUnmanaged(scope.Attribute),
    ) !void {
        try self.collectFunction(func, parent_scope);
        // Attach pending attributes to the family for each clause's arity as
        // written. A `pub fn` item carries exactly one clause (the parser emits
        // one `FunctionDecl` per `pub fn`), so this normally attaches to a
        // single arity; the cross-arity capability broadcast — gating EVERY
        // arity of a name when ANY clause is `@available_on`-gated, so the gate
        // cannot be bypassed by calling a different arity — is a separate
        // struct-scoped post-pass (`broadcastAvailableOnAcrossArities`) that
        // runs after all of the struct's items are collected and the whole
        // name→arities family set is known. Dedup so an attribute the same
        // arity already carries is not appended twice.
        if (pending_attrs.items.len > 0) {
            const parent = self.graph.getScopeMut(parent_scope);
            var visited_families: std.ArrayListUnmanaged(scope.FunctionFamilyId) = .empty;
            defer visited_families.deinit(self.allocator);

            for (func.clauses) |clause| {
                const arity: u32 = @intCast(clause.params.len);
                const key = scope.FamilyKey{ .name = func.name, .arity = arity };
                if (parent.function_families.get(key)) |fid| {
                    if (functionFamilyIdSeen(visited_families.items, fid)) continue;
                    try visited_families.append(self.allocator, fid);

                    const family = self.graph.getFamilyMut(fid);
                    for (pending_attrs.items) |attr| {
                        try self.appendFunctionFamilyAttribute(family, attr, clause.meta.span);
                    }
                }
            }
        }
    }

    fn functionFamilyIdSeen(ids: []const scope.FunctionFamilyId, target: scope.FunctionFamilyId) bool {
        for (ids) |id| {
            if (id == target) return true;
        }
        return false;
    }

    fn macroFamilyIdSeen(ids: []const scope.MacroFamilyId, target: scope.MacroFamilyId) bool {
        for (ids) |id| {
            if (id == target) return true;
        }
        return false;
    }

    /// True when `family` already carries an attribute named `name` — used to
    /// avoid attaching the same attribute twice (e.g. when a function's clauses
    /// repeat an arity, or when the cross-arity `@available_on` broadcast
    /// reaches a family that already declared the gate itself).
    fn familyHasAttribute(family: *const scope.FunctionFamily, name: ast.StringId, interner: *const ast.StringInterner) bool {
        return attributeListHasName(family.attributes.items, name, interner);
    }

    fn macroFamilyHasAttribute(family: *const scope.MacroFamily, name: ast.StringId, interner: *const ast.StringInterner) bool {
        return attributeListHasName(family.attributes.items, name, interner);
    }

    fn attributeListHasName(attributes: []const scope.Attribute, name: ast.StringId, interner: *const ast.StringInterner) bool {
        const target = interner.get(name);
        for (attributes) |existing| {
            if (std.mem.eql(u8, interner.get(existing.name), target)) return true;
        }
        return false;
    }

    fn isDocAttribute(self: *const Collector, name: ast.StringId) bool {
        return std.mem.eql(u8, self.interner.get(name), "doc");
    }

    fn attributeDiagnosticSpan(attr: scope.Attribute, fallback: ast.SourceSpan) ast.SourceSpan {
        return if (attr.value) |value| value.getMeta().span else fallback;
    }

    fn addDuplicateDocError(
        self: *Collector,
        kind: []const u8,
        name: ast.StringId,
        arity: u32,
        attr: scope.Attribute,
        fallback_span: ast.SourceSpan,
    ) !void {
        const msg = try std.fmt.allocPrint(
            self.allocator,
            "duplicate @doc for {s} `{s}/{d}` — document the {s} family once; pattern-matching clauses share that documentation",
            .{ kind, self.interner.get(name), arity, kind },
        );
        try self.addError(msg, attributeDiagnosticSpan(attr, fallback_span));
    }

    fn appendFunctionFamilyAttribute(
        self: *Collector,
        family: *scope.FunctionFamily,
        attr: scope.Attribute,
        fallback_span: ast.SourceSpan,
    ) !void {
        if (!familyHasAttribute(family, attr.name, self.interner)) {
            try family.attributes.append(self.allocator, attr);
            return;
        }
        if (self.isDocAttribute(attr.name)) {
            try self.addDuplicateDocError("function", family.name, family.arity, attr, fallback_span);
        }
    }

    fn appendMacroFamilyAttribute(
        self: *Collector,
        family: *scope.MacroFamily,
        attr: scope.Attribute,
        fallback_span: ast.SourceSpan,
    ) !void {
        if (!macroFamilyHasAttribute(family, attr.name, self.interner)) {
            try family.attributes.append(self.allocator, attr);
            return;
        }
        if (self.isDocAttribute(attr.name)) {
            try self.addDuplicateDocError("macro", family.name, family.arity, attr, fallback_span);
        }
    }

    /// Broadcast every `@available_on` capability gate across ALL arities of
    /// the gated name within `scope_id`. A Zap "multi-clause function" is a set
    /// of separately-declared `pub fn name(...)` items grouped into per-arity
    /// families by name+arity, and `@available_on` is written before just ONE
    /// clause. Gating only that one arity would be unsound: a caller could
    /// reach the feature through a DIFFERENT arity of the same name that the
    /// runtime equally cannot provide on this target. So a gate on any arity of
    /// a name gates every arity of that name in the same struct scope. Copies
    /// the ATTRIBUTE (not a computed marker) so the target-keyed gate pass
    /// (`ctfe.gateAvailableOn`) still recomputes `gated_out` per target.
    ///
    /// Runs once per struct after its item loop, when the full name→arities set
    /// is known. Idempotent: a family that already carries the gate is skipped
    /// (`familyHasAttribute`).
    fn broadcastAvailableOnAcrossArities(self: *Collector, scope_id: scope.ScopeId) !void {
        const parent = self.graph.getScopeMut(scope_id);
        // Collect (name → the `@available_on` attribute to broadcast). The
        // first gate seen for a name wins; a name is not expected to carry
        // conflicting gates on different arities (that would be an author
        // error), and the gate semantics are "all listed caps required" so the
        // first is representative.
        var gated_names: std.ArrayListUnmanaged(struct { name: ast.StringId, attr: scope.Attribute }) = .empty;
        defer gated_names.deinit(self.allocator);
        var it = parent.function_families.iterator();
        while (it.next()) |entry| {
            const fid = entry.value_ptr.*;
            const family = self.graph.getFamily(fid);
            for (family.attributes.items) |attr| {
                if (!std.mem.eql(u8, self.interner.get(attr.name), "available_on")) continue;
                var already = false;
                for (gated_names.items) |g| {
                    if (g.name == entry.key_ptr.name or std.mem.eql(u8, self.interner.get(g.name), self.interner.get(entry.key_ptr.name))) {
                        already = true;
                        break;
                    }
                }
                if (!already) try gated_names.append(self.allocator, .{ .name = entry.key_ptr.name, .attr = attr });
                break;
            }
        }
        // Second pass: copy each gate to every same-name family that lacks it.
        for (gated_names.items) |g| {
            var it2 = parent.function_families.iterator();
            while (it2.next()) |entry| {
                if (entry.key_ptr.name != g.name and !std.mem.eql(u8, self.interner.get(entry.key_ptr.name), self.interner.get(g.name))) continue;
                const family = self.graph.getFamilyMut(entry.value_ptr.*);
                if (familyHasAttribute(family, g.attr.name, self.interner)) continue;
                try family.attributes.append(self.allocator, g.attr);
            }
        }
    }

    fn collectMacroWithAttrs(
        self: *Collector,
        mac: *const ast.FunctionDecl,
        parent_scope: scope.ScopeId,
        pending_attrs: *std.ArrayListUnmanaged(scope.Attribute),
    ) !void {
        try self.collectMacro(mac, parent_scope);
        // Attach pending attributes to the macro family
        // Macro families are stored on the ScopeGraph, indexed via the Scope's macro_families map
        if (pending_attrs.items.len > 0) {
            if (mac.clauses.len > 0) {
                const parent = self.graph.getScopeMut(parent_scope);
                var visited_families: std.ArrayListUnmanaged(scope.MacroFamilyId) = .empty;
                defer visited_families.deinit(self.allocator);

                for (mac.clauses) |clause| {
                    const arity: u32 = @intCast(clause.params.len);
                    const key = scope.FamilyKey{ .name = mac.name, .arity = arity };
                    const mid = parent.macros.get(key) orelse continue;
                    if (macroFamilyIdSeen(visited_families.items, mid)) continue;
                    try visited_families.append(self.allocator, mid);

                    for (pending_attrs.items) |attr| {
                        try self.appendMacroFamilyAttribute(&self.graph.macro_families.items[mid], attr, clause.meta.span);
                        // `@requires` was historically a hand-written
                        // capability declaration. The compiler now infers
                        // each macro's capability set from its call graph
                        // (see `capability_inference.zig`), so the
                        // annotation is no longer meaningful — emit an
                        // error so authors don't write a no-op.
                        const attr_name = self.interner.get(attr.name);
                        if (std.mem.eql(u8, attr_name, "requires")) {
                            const span = if (attr.value) |v| v.getMeta().span else ast.SourceSpan{ .start = 0, .end = 0 };
                            const msg = try std.fmt.allocPrint(
                                self.allocator,
                                "`@requires` is no longer supported — compile-time capabilities are inferred from the macro body's call graph",
                                .{},
                            );
                            try self.addError(msg, span);
                        }
                    }
                }
            }
        }
    }

    fn collectProtocol(self: *Collector, proto: *const ast.ProtocolDecl) !void {
        // A protocol claims its canonical dotted name in the type-level
        // namespace it shares with every type (`registerProtocol`):
        // exactly one admitted owner per name, so a second protocol cannot
        // append a registry entry that name lookups resolve ambiguously,
        // and a protocol and a union, alias, opaque or data struct cannot
        // both answer `:: Name`. As in `collectStruct`, the protocol entry
        // records its own scope, so the scope is created first; a refused
        // claim leaves that scope inert (no node-scope mapping, no registry
        // entry).
        const protocol_name_id = try proto.name.internDotted(self.allocator, @constCast(self.interner));
        // The protocol also owns its name's `Name.function(...)` call
        // namespace, which a struct of any shape already claims (see
        // `collectStruct`); refuse it before any mutation.
        for (self.graph.structs.items) |existing| {
            if (!sameStructName(existing.name, proto.name)) continue;
            const message = try std.fmt.allocPrint(self.allocator, "protocol '{s}' is already defined as a struct", .{self.interner.get(protocol_name_id)});
            errdefer self.allocator.free(message);
            try self.addErrorWithFirstDefinition(message, proto.meta.span, existing.decl.meta.span);
            return;
        }
        const proto_scope = try self.graph.createScope(self.graph.prelude_scope, .struct_scope);
        switch (try self.graph.registerProtocol(protocol_name_id, .{
            .name = proto.name,
            .scope_id = proto_scope,
            .decl = proto,
        })) {
            .registered => {},
            .already_defined => |admitted_owner| {
                try self.reportTypeLevelNameConflict(.protocol, protocol_name_id, proto.meta.span, admitted_owner);
                return;
            },
        }
        try self.graph.node_scope_map.put(scope.ScopeGraph.spanKey(proto.meta.span), proto_scope);
    }

    fn collectImpl(self: *Collector, impl_d: *const ast.ImplDecl) !void {
        const impl_scope = try self.graph.createScope(self.graph.prelude_scope, .struct_scope);
        try self.graph.node_scope_map.put(scope.ScopeGraph.spanKey(impl_d.meta.span), impl_scope);

        // Collect each function in the impl block as a regular function
        for (impl_d.functions) |func| {
            try self.collectFunction(func, impl_scope);
        }

        try self.graph.impls.append(self.allocator, .{
            .protocol_name = impl_d.protocol_name,
            .target_type = impl_d.target_type,
            .scope_id = impl_scope,
            .decl = impl_d,
            .is_private = impl_d.is_private,
        });
    }

    /// Validate that all impl declarations conform to their protocol.
    /// Must be called after all structs have been collected so that
    /// protocols are available for lookup regardless of file order.
    pub fn validateImplConformance(self: *Collector) !void {
        for (self.graph.impls.items) |impl_entry| {
            const impl_d = impl_entry.decl;
            const proto_entry = self.graph.findProtocol(impl_d.protocol_name) orelse {
                try self.reportUnknownName(.protocol, impl_d.protocol_name, impl_d.meta.span);
                continue;
            };
            // The struct of a builtin type, `Integer`, holds only functions.
            if (self.graph.findStructScope(impl_d.target_type) == null and
                (try self.graph.resolveTypeByStructName(self.allocator, @constCast(self.interner), impl_d.target_type)) == null)
            {
                try self.reportUnknownName(.type, impl_d.target_type, impl_d.meta.span);
                continue;
            }

            // Check each required protocol function is provided by the impl
            for (proto_entry.decl.functions) |sig| {
                var found = false;
                for (impl_d.functions) |func| {
                    if (func.name != sig.name) continue;
                    found = true;
                    // Check arity matches
                    if (func.clauses.len > 0) {
                        const impl_arity = func.clauses[0].params.len;
                        if (impl_arity != sig.params.len) {
                            const fn_name = self.interner.get(sig.name);
                            const target_name = try self.formatStructName(impl_d.target_type);
                            defer self.allocator.free(target_name);
                            const proto_name = try self.formatStructName(impl_d.protocol_name);
                            defer self.allocator.free(proto_name);
                            const msg = try std.fmt.allocPrint(
                                self.allocator,
                                "impl {s} for {s}: function '{s}' has arity {d}, protocol requires {d}",
                                .{ proto_name, target_name, fn_name, impl_arity, sig.params.len },
                            );
                            try self.addError(msg, func.meta.span);
                        }
                    }
                    break;
                }
                if (!found) {
                    const fn_name = self.interner.get(sig.name);
                    const target_name = try self.formatStructName(impl_d.target_type);
                    defer self.allocator.free(target_name);
                    const proto_name = try self.formatStructName(impl_d.protocol_name);
                    defer self.allocator.free(proto_name);
                    const msg = try std.fmt.allocPrint(
                        self.allocator,
                        "impl {s} for {s} is missing required function '{s}/{d}'",
                        .{ proto_name, target_name, fn_name, sig.params.len },
                    );
                    try self.addError(msg, impl_d.meta.span);
                }
            }
        }
    }

    /// Rebind already-collected struct function families to the current AST
    /// nodes. Incremental staged expansion reuses the surface graph from the
    /// raw AST, then substitutes cached expanded/desugared AST per struct; the
    /// graph must therefore be refreshed before type checking or HIR reads it.
    ///
    /// A family whose clause references already point at exactly the current
    /// declarations is left untouched: re-collecting the same AST nodes into
    /// the same graph would mint a second set of bindings for the same
    /// pattern nodes and trip the occurrence-conflict invariant. Only
    /// families whose declarations were actually substituted are refreshed,
    /// and those carry fresh AST nodes with no recorded occurrences.
    pub fn refreshStructFunctionDeclarations(self: *Collector, program: *const ast.Program) !void {
        for (program.structs) |*mod| {
            const mod_scope = self.graph.findStructScope(mod.name) orelse continue;

            var current_decls = std.AutoHashMap(
                scope.FamilyKey,
                std.ArrayListUnmanaged(*const ast.FunctionDecl),
            ).init(self.allocator);
            defer {
                var cleanup = current_decls.valueIterator();
                while (cleanup.next()) |decl_list| decl_list.deinit(self.allocator);
                current_decls.deinit();
            }

            for (mod.items) |item| {
                const func = switch (item) {
                    .function, .priv_function => |decl| decl,
                    else => continue,
                };
                const arity: u32 = if (func.clauses.len > 0) @intCast(func.clauses[0].params.len) else 0;
                const key = scope.FamilyKey{ .name = func.name, .arity = arity };
                const entry = try current_decls.getOrPut(key);
                if (!entry.found_existing) entry.value_ptr.* = .empty;
                try entry.value_ptr.append(self.allocator, func);
            }

            var family_iter = current_decls.iterator();
            while (family_iter.next()) |entry| {
                const key = entry.key_ptr.*;
                const decls = entry.value_ptr.items;
                if (self.graph.getScope(mod_scope).function_families.get(key)) |family_id| {
                    if (familyClausesMatchDecls(self.graph.getFamily(family_id), decls)) continue;
                    self.retireFamilyClauseScopes(family_id);
                    self.graph.getFamilyMut(family_id).clauses.clearRetainingCapacity();
                }
                const previous_refresh = self.occurrence_refresh;
                self.occurrence_refresh = true;
                defer self.occurrence_refresh = previous_refresh;
                for (decls) |func| {
                    try self.collectFunction(func, mod_scope);
                }
            }
        }
    }

    /// Retire the function scopes of every clause a family currently
    /// references. Called immediately before a staged refresh replaces the
    /// family's declarations: the superseded walk's bindings must stop
    /// being scope-set resolution candidates, otherwise the fresh walk's
    /// identically-stamped re-collection ties with them and every
    /// reference to those parameters goes ambiguous.
    fn retireFamilyClauseScopes(self: *Collector, family_id: scope.FunctionFamilyId) void {
        for (self.graph.getFamily(family_id).clauses.items) |clause_ref| {
            if (clause_ref.clause_index >= clause_ref.decl.clauses.len) continue;
            const old_scope = clause_ref.decl.clauses[clause_ref.clause_index].meta.scope_id;
            // scope_id 0 is the prelude — the default for a clause that was
            // never collected — and must never be retired.
            if (old_scope != 0) self.graph.retireScope(old_scope);
        }
    }

    /// Whether a function family's clause references are exactly the clauses
    /// of `decls`, in declaration order — the "nothing was substituted" case
    /// staged refresh must leave alone.
    fn familyClausesMatchDecls(
        family: *const scope.FunctionFamily,
        decls: []const *const ast.FunctionDecl,
    ) bool {
        var clause_index: usize = 0;
        for (decls) |decl| {
            for (0..decl.clauses.len) |decl_clause_index| {
                if (clause_index >= family.clauses.items.len) return false;
                const clause_ref = family.clauses.items[clause_index];
                if (clause_ref.decl != decl) return false;
                if (clause_ref.clause_index != decl_clause_index) return false;
                clause_index += 1;
            }
        }
        return clause_index == family.clauses.items.len;
    }

    pub fn refreshImplDeclaration(self: *Collector, impl_entry: *scope.ImplEntry, impl_d: *const ast.ImplDecl) !void {
        // The impl was not substituted: the graph already references exactly
        // this declaration, and re-collecting the same AST nodes would mint
        // duplicate bindings for the same pattern nodes.
        if (impl_entry.decl == impl_d) return;

        var old_family_ids: std.ArrayListUnmanaged(scope.FunctionFamilyId) = .empty;
        defer old_family_ids.deinit(self.allocator);

        {
            const impl_scope = self.graph.getScope(impl_entry.scope_id);
            var family_iter = impl_scope.function_families.iterator();
            while (family_iter.next()) |entry| {
                try old_family_ids.append(self.allocator, entry.value_ptr.*);
            }
        }

        if (self.graph.findStructScope(impl_entry.target_type)) |target_scope_id| {
            var stale_target_keys: std.ArrayListUnmanaged(scope.FamilyKey) = .empty;
            defer stale_target_keys.deinit(self.allocator);

            const target_scope = self.graph.getScope(target_scope_id);
            var target_iter = target_scope.function_families.iterator();
            while (target_iter.next()) |entry| {
                if (functionFamilyIdInSlice(old_family_ids.items, entry.value_ptr.*)) {
                    try stale_target_keys.append(self.allocator, entry.key_ptr.*);
                }
            }

            const target_scope_mut = self.graph.getScopeMut(target_scope_id);
            for (stale_target_keys.items) |key| {
                _ = target_scope_mut.function_families.remove(key);
            }
        }

        for (old_family_ids.items) |family_id| {
            self.retireFamilyClauseScopes(family_id);
            self.graph.getFamilyMut(family_id).clauses.clearRetainingCapacity();
        }
        self.graph.getScopeMut(impl_entry.scope_id).function_families.clearRetainingCapacity();

        impl_entry.protocol_name = impl_d.protocol_name;
        impl_entry.target_type = impl_d.target_type;
        impl_entry.decl = impl_d;
        impl_entry.is_private = impl_d.is_private;
        const previous_refresh = self.occurrence_refresh;
        self.occurrence_refresh = true;
        defer self.occurrence_refresh = previous_refresh;
        for (impl_d.functions) |func| {
            try self.collectFunction(func, impl_entry.scope_id);
        }
    }

    fn functionFamilyIdInSlice(ids: []const scope.FunctionFamilyId, needle: scope.FunctionFamilyId) bool {
        for (ids) |id| {
            if (id == needle) return true;
        }
        return false;
    }

    /// Register impl functions in their target struct's scope so that
    /// calls like Range.next(state) resolve to the impl function.
    /// Must be called after all structs and impls are collected.
    ///
    /// We re-use the FunctionFamilyId already created by `collectImpl` (which
    /// lives in the impl's own scope) and insert it into the target struct's
    /// `function_families` map. Calling `collectFunction` a second time would
    /// create a *parallel* family with new function scopes, clobbering each
    /// clause's `meta.scope_id` to point at the target-scope family — and
    /// silently breaking the impl-scope family in the process.
    pub fn registerImplFunctionsInTargetScopes(self: *Collector) !void {
        for (self.graph.impls.items) |impl_entry| {
            const target_scope = self.graph.findStructScope(impl_entry.target_type) orelse continue;
            const impl_scope_data = self.graph.getScope(impl_entry.scope_id);
            const target_scope_data = self.graph.getScopeMut(target_scope);
            for (impl_entry.decl.functions) |func| {
                const arity: u32 = if (func.clauses.len > 0) @intCast(func.clauses[0].params.len) else 0;
                const key = scope.FamilyKey{ .name = func.name, .arity = arity };
                const family_id = impl_scope_data.function_families.get(key) orelse continue;
                if (target_scope_data.function_families.contains(key)) continue;
                try target_scope_data.function_families.put(key, family_id);
            }
        }
    }

    fn formatStructName(self: *const Collector, name: ast.StructName) ![]const u8 {
        return try name.toDottedString(self.allocator, self.interner);
    }

    pub fn collectFunction(self: *Collector, func: *const ast.FunctionDecl, parent_scope: scope.ScopeId) !void {
        var budget = CollectorAstWalkBudget{};
        try self.collectFunctionBudgeted(func, parent_scope, &budget, func.origin);
    }

    fn collectFunctionBudgeted(
        self: *Collector,
        func: *const ast.FunctionDecl,
        parent_scope: scope.ScopeId,
        budget: *CollectorAstWalkBudget,
        /// `.source` — declared by a program or a macro (source claims on
        /// the generated helper namespaces are rejected).
        /// `.compiler_generated` — minted by the compiler: a declaration
        /// whose own `origin` says so (desugar's `__for_N` helper and
        /// eta wrappers), or an anonymous-function decl under a
        /// compiler-minted name (`anonymousFunctionOrigin`).
        origin: ast.FunctionDecl.Origin,
    ) !void {
        const diagnostic_span = if (func.clauses.len > 0)
            func.clauses[0].meta.span
        else
            ast.SourceSpan{ .start = 0, .end = 0 };
        try self.enterAstWalkBudget(budget, diagnostic_span);
        defer budget.leave();

        // Reject `pub fn _name` / `fn _name` at definition time. Single
        // underscore names are reserved for intentionally-unused bindings
        // (parameters, locals); they aren't legal function names.
        if (func.clauses.len > 0) {
            if (try self.rejectUnderscoreFunctionName(func.name, func.clauses[0].meta.span, "function")) return;
            // Reject SOURCE claims on the compiler-generated helper
            // namespaces: clause entrypoints (`*__clause_*`), anonymous
            // functions (`__anon_fn_*`), eta wrappers (`__fnref_eta_*`),
            // closure structs (`__closure_*`), and for-comprehension
            // helpers (`__for_*`) are minted by the compiler from
            // predictable source-derived material — a source claim breaks
            // or redirects the generated entity (P1-02-A
            // helper-prediction class). Compiler-minted declarations
            // (origin .compiler_generated) own the namespace.
            if (origin == .source) {
                if (try self.rejectGeneratedNamespaceName(func.name, func.clauses[0].meta.span, "function")) return;
            }
        }
        // Iterate by pointer so the `clause.meta.scope_id` write below
        // mutates the actual slice element. With `|clause, idx|` the loop
        // variable is a stack copy, and the mutation is silently discarded
        // — leaving macro-generated test functions with `scope_id = 0`
        // when their synthetic spans collide in `node_scope_map`.
        for (func.clauses, 0..) |*clause, clause_idx| {
            const arity: u32 = @intCast(clause.params.len);
            const key = scope.FamilyKey{ .name = func.name, .arity = arity };

            // Look up existing family in this scope (not parent scopes)
            const parent = self.graph.getScopeMut(parent_scope);
            const family_id = if (parent.function_families.get(key)) |fid|
                fid
            else
                try self.graph.createFamily(parent_scope, func.name, arity, func.visibility);

            // Add clause reference to the family
            try self.graph.getFamilyMut(family_id).clauses.append(self.allocator, .{
                .decl = func,
                .clause_index = @intCast(clause_idx),
            });

            // Create a function scope for each clause
            const fn_scope = try self.graph.createScope(parent_scope, .function);
            // Record scope mapping so the type checker can find it
            try self.graph.node_scope_map.put(scope.ScopeGraph.spanKey(clause.meta.span), fn_scope);
            // Write scope ID directly onto the clause metadata so macro-generated
            // functions (which may have colliding spans) have a reliable fallback.
            // Without this, the default meta.scope_id = 0 (prelude) makes struct-level
            // functions invisible during type inference in macro-generated code.
            @constCast(&clause.meta).scope_id = fn_scope;

            // Parameters share one source-row equality context and are
            // collected sequentially, so completed earlier parameters are
            // visible to explicit pins in later parameters. Each default is
            // walked BEFORE its own parameter's pattern: a default may
            // reference earlier parameters only — never itself or later
            // parameters, which are not yet in the scope at that point.
            var row_context = PatternRowContext{ .allocator = self.allocator };
            defer row_context.deinit();
            for (clause.params) |param| {
                if (param.default) |default_value| {
                    try self.collectExprScopesBudgeted(default_value, fn_scope, budget);
                }
                try self.collectPatternSemanticsBudgeted(
                    param.pattern,
                    fn_scope,
                    &row_context,
                    budget,
                );
            }

            // The clause refinement (`fn f(n) -> T if n > 0`) references
            // the completed parameter row.
            if (clause.refinement) |refinement| {
                try self.collectExprScopesBudgeted(refinement, fn_scope, budget);
            }

            // Collect body statements (hoisting local defs).
            // Bodyless declarations (protocol sigs, forward decls) have no body to collect.
            if (clause.body) |body| {
                try self.collectBlockBudgeted(body, fn_scope, budget);
            }
        }
    }

    // ============================================================
    // Macro collection
    // ============================================================

    fn collectMacro(self: *Collector, mac: *const ast.FunctionDecl, parent_scope: scope.ScopeId) !void {
        var budget = CollectorAstWalkBudget{};
        try self.collectMacroBudgeted(mac, parent_scope, &budget, mac.origin);
    }

    fn collectMacroBudgeted(
        self: *Collector,
        mac: *const ast.FunctionDecl,
        parent_scope: scope.ScopeId,
        budget: *CollectorAstWalkBudget,
        origin: ast.FunctionDecl.Origin,
    ) !void {
        const diagnostic_span = if (mac.clauses.len > 0)
            mac.clauses[0].meta.span
        else
            ast.SourceSpan{ .start = 0, .end = 0 };
        try self.enterAstWalkBudget(budget, diagnostic_span);
        defer budget.leave();

        // Same definition-time rule as `collectFunction`: single-`_`
        // macro names are reserved. Double-underscore stays legal so
        // language-hook macros (`__using__`, `__before_compile__`) can
        // continue to be defined.
        if (mac.clauses.len > 0) {
            if (try self.rejectUnderscoreFunctionName(mac.name, mac.clauses[0].meta.span, "macro")) return;
            // Same generated-namespace rule as `collectFunction` (P1-02-A
            // helper-prediction class), source claims only.
            if (origin == .source) {
                if (try self.rejectGeneratedNamespaceName(mac.name, mac.clauses[0].meta.span, "macro")) return;
            }
        }
        for (mac.clauses, 0..) |*clause, clause_idx| {
            const arity: u32 = @intCast(clause.params.len);
            const key = scope.FamilyKey{ .name = mac.name, .arity = arity };

            const parent = self.graph.getScopeMut(parent_scope);
            const macro_id = if (parent.macros.get(key)) |mid|
                mid
            else
                try self.graph.createMacroFamily(parent_scope, mac.name, arity);

            try self.graph.macro_families.items[macro_id].clauses.append(self.allocator, .{
                .decl = mac,
                .clause_index = @intCast(clause_idx),
            });

            const fn_scope = try self.graph.createScope(parent_scope, .macro_clause);
            try self.graph.node_scope_map.put(scope.ScopeGraph.spanKey(clause.meta.span), fn_scope);
            @constCast(&clause.meta).scope_id = fn_scope;

            // Macro clauses use the same source-row pattern semantics as
            // function clauses. Completed earlier parameters are available
            // to lexical pins in later parameters, while repeated names are
            // equality obligations local to this one clause. Defaults are
            // walked before their own parameter's pattern for the same
            // earlier-parameters-only visibility rule.
            var row_context = PatternRowContext{ .allocator = self.allocator };
            defer row_context.deinit();
            for (clause.params) |param| {
                if (param.default) |default_value| {
                    try self.collectExprScopesBudgeted(default_value, fn_scope, budget);
                }
                try self.collectPatternSemanticsBudgeted(
                    param.pattern,
                    fn_scope,
                    &row_context,
                    budget,
                );
            }

            if (clause.refinement) |refinement| {
                try self.collectExprScopesBudgeted(refinement, fn_scope, budget);
            }

            if (clause.body) |body| {
                try self.collectBlockBudgeted(body, fn_scope, budget);
            }
        }
    }

    // ============================================================
    // Type/opaque/struct collection
    // ============================================================

    /// Register a type alias. Returns null when the name is already owned
    /// (see `claimTypeName`).
    fn collectType(self: *Collector, td: *const ast.TypeDecl, parent_scope: scope.ScopeId) !?scope.TypeId {
        return try self.claimTypeName(td.name, parent_scope, .{ .type_alias = td.body }, td.params, td.meta.span);
    }

    /// Register an opaque type. Returns null when the name is already
    /// owned (see `claimTypeName`).
    fn collectOpaque(self: *Collector, od: *const ast.OpaqueDecl, parent_scope: scope.ScopeId) !?scope.TypeId {
        return try self.claimTypeName(od.name, parent_scope, .{ .opaque_type = od.body }, od.params, od.meta.span);
    }

    /// Register a nested struct's type under its bare name, through the
    /// same type-level name claim as every other type and protocol. An
    /// anonymous nested struct is rejected: no constructor, type
    /// annotation, pattern or `extends` can name it, so it declares no type
    /// identity — and registering it under StringId 0 aliased whatever name
    /// the interner held first. A dotted nested name is rejected too.
    fn collectNestedStruct(self: *Collector, sd: *const ast.StructDecl, parent_scope: scope.ScopeId) !void {
        if (sd.name.parts.len == 0) {
            try self.addError(
                "nested struct declaration needs a name: an anonymous nested struct cannot be constructed, annotated, matched or extended, so it declares no type",
                sd.meta.span,
            );
            return;
        }
        // A nested struct registers its type under one bare name; a dotted
        // nested name has no single segment to register, and registering
        // its first segment made `struct Foo.Bar` claim `Foo`.
        if (sd.name.parts.len > 1) {
            const full_name = try self.formatStructName(sd.name);
            defer self.allocator.free(full_name);
            const message = try std.fmt.allocPrint(
                self.allocator,
                "nested struct '{s}' cannot have a dotted name: a nested struct is named by a single identifier inside its enclosing struct",
                .{full_name},
            );
            errdefer self.allocator.free(message);
            try self.addError(message, sd.meta.span);
            return;
        }
        _ = try self.claimTypeName(sd.name.parts[0], parent_scope, .{ .struct_type = sd }, &.{}, sd.meta.span);
    }

    /// Register a union's type. Returns null when the name is already
    /// owned (see `claimTypeName`).
    fn collectUnion(self: *Collector, ed: *const ast.UnionDecl, parent_scope: scope.ScopeId) !?scope.TypeId {
        return try self.claimTypeName(ed.name, parent_scope, .{ .union_type = ed }, &.{}, ed.meta.span);
    }

    // ============================================================
    // Extends resolution
    // ============================================================

    fn resolveNestedStructExtends(self: *Collector) !void {
        // For each registered type that is a struct with a parent, resolve it
        for (self.graph.types.items) |*type_entry| {
            if (type_entry.kind != .struct_type) continue;
            const sd = type_entry.kind.struct_type;
            const parent_name = sd.parent orelse continue;

            // Find parent type
            const parent_type_id = (try self.graph.resolveTypeByStructName(self.allocator, @constCast(self.interner), parent_name)) orelse {
                try self.reportUnknownName(.struct_with_fields, parent_name, sd.meta.span);
                continue;
            };

            const parent_entry = self.graph.types.items[parent_type_id];
            if (parent_entry.kind != .struct_type) {
                try self.addError(
                    "extends target must be a struct",
                    sd.meta.span,
                );
                continue;
            }

            // Detect cycles: walk the parent chain and check for self-reference
            var visited_parents = std.AutoHashMap(*const ast.StructDecl, void).init(self.allocator);
            defer visited_parents.deinit();
            var ancestor: ?*const ast.StructDecl = parent_entry.kind.struct_type;
            while (ancestor) |struct_decl| {
                if (struct_decl == sd or visited_parents.contains(struct_decl)) {
                    try self.addError(
                        "circular struct inheritance detected",
                        sd.meta.span,
                    );
                    break;
                }
                try visited_parents.put(struct_decl, {});
                ancestor = try self.graph.parentStruct(self.allocator, @constCast(self.interner), struct_decl);
            }
        }
    }

    fn resolveStructExtends(self: *Collector, program: *const ast.Program) !void {
        // For each struct with a parent, copy parent's public function families
        for (program.structs) |*mod| {
            const parent_name = mod.parent orelse continue;
            const parent_sid = self.graph.findStructScope(parent_name) orelse {
                // A nested struct has no functions to copy, and that a type which
                // is no struct has none either, `resolveNestedStructExtends` says.
                if ((try self.graph.resolveTypeByStructName(self.allocator, @constCast(self.interner), parent_name)) == null) {
                    try self.reportUnknownName(.struct_with_fields, parent_name, mod.meta.span);
                }
                continue;
            };

            // Find child struct scope
            var child_scope_id: ?scope.ScopeId = null;
            for (self.graph.structs.items) |mod_entry| {
                if (mod_entry.decl == mod) {
                    child_scope_id = mod_entry.scope_id;
                    break;
                }
            }

            const child_sid = child_scope_id orelse continue;

            // Copy public function families from parent to child
            // First collect family keys to avoid iterator invalidation
            var family_keys: std.ArrayList(scope.FamilyKey) = .empty;
            defer family_keys.deinit(self.allocator);
            var family_ids: std.ArrayList(scope.FunctionFamilyId) = .empty;
            defer family_ids.deinit(self.allocator);
            {
                const parent_scope_data = self.graph.getScope(parent_sid);
                var iter = parent_scope_data.function_families.iterator();
                while (iter.next()) |entry| {
                    try family_keys.append(self.allocator, entry.key_ptr.*);
                    try family_ids.append(self.allocator, entry.value_ptr.*);
                }
            }

            for (family_keys.items, family_ids.items) |family_key, parent_family_id| {
                const parent_family = self.graph.getFamily(parent_family_id);

                // Only copy public functions
                if (parent_family.visibility != .public) continue;

                // Skip if child already has this family (override)
                const child_scope_data = self.graph.getScope(child_sid);
                if (child_scope_data.function_families.get(family_key) != null) continue;

                // Collect clause refs before creating new family (avoids stale pointer)
                var clause_refs: std.ArrayList(scope.FunctionClauseRef) = .empty;
                defer clause_refs.deinit(self.allocator);
                for (parent_family.clauses.items) |clause_ref| {
                    try clause_refs.append(self.allocator, clause_ref);
                }

                // Create a new family in the child scope that references parent clauses
                const new_family_id = try self.graph.createFamily(child_sid, family_key.name, family_key.arity, .public);
                const new_family = self.graph.getFamilyMut(new_family_id);
                for (clause_refs.items) |clause_ref| {
                    try new_family.clauses.append(self.allocator, clause_ref);
                }
            }
        }
    }

    // ============================================================
    // Alias and import collection
    // ============================================================

    fn collectAlias(self: *Collector, ad: *const ast.AliasDecl, parent_scope: scope.ScopeId) !void {
        // alias Foo.Bar.Baz -> Baz (or "as" name)
        const short_name = if (ad.as_name) |as_name|
            as_name.parts[as_name.parts.len - 1]
        else
            ad.struct_path.parts[ad.struct_path.parts.len - 1];

        const full_name = ad.struct_path.parts[ad.struct_path.parts.len - 1];

        try self.graph.getScopeMut(parent_scope).aliases.put(short_name, full_name);
    }

    fn collectImport(self: *Collector, id_decl: *const ast.ImportDecl, parent_scope: scope.ScopeId) !void {
        var imported_scope = scope.ImportedScope{
            .source_struct = id_decl.struct_path,
            .filter = try self.collectImportFilter(id_decl.filter),
            .imported_families = std.AutoHashMap(scope.FamilyKey, scope.FunctionFamilyId).init(self.allocator),
            .imported_types = std.AutoHashMap(ast.StringId, scope.TypeId).init(self.allocator),
        };
        var imported_scope_transferred = false;
        errdefer if (!imported_scope_transferred) imported_scope.deinit(self.allocator);

        try self.graph.getScopeMut(parent_scope).imports.append(self.allocator, imported_scope);
        imported_scope_transferred = true;
    }

    fn collectImportFilter(self: *Collector, filter: ?ast.ImportFilter) !scope.ImportFilter {
        const import_filter = filter orelse return .all;
        return switch (import_filter) {
            .only => |entries| .{ .only = try self.collectImportEntries(entries) },
            .except => |entries| .{ .except = try self.collectImportEntries(entries) },
        };
    }

    fn collectImportEntries(self: *Collector, entries: []const ast.ImportEntry) ![]const scope.ImportEntry {
        var import_entries: std.ArrayList(scope.ImportEntry) = .empty;
        errdefer import_entries.deinit(self.allocator);

        for (entries) |entry| {
            switch (entry) {
                .function => |function| try import_entries.append(self.allocator, .{
                    .name = function.name,
                    .arity = function.arity,
                }),
                .type_import => |name| try import_entries.append(self.allocator, .{
                    .name = name,
                    .arity = null,
                }),
            }
        }
        return try import_entries.toOwnedSlice(self.allocator);
    }

    // ============================================================
    // Block collection — handles local def hoisting
    // ============================================================

    fn stmtDiagnosticSpan(stmt: ast.Stmt) ast.SourceSpan {
        return switch (stmt) {
            .expr => |expr| expr.getMeta().span,
            .assignment => |assignment| assignment.meta.span,
            .function_decl, .macro_decl => |function| if (function.clauses.len > 0)
                function.clauses[0].meta.span
            else
                ast.SourceSpan{ .start = 0, .end = 0 },
            .import_decl => |import_decl| import_decl.meta.span,
            .attribute => |attribute| attribute.meta.span,
        };
    }

    fn blockDiagnosticSpan(stmts: []const ast.Stmt) ast.SourceSpan {
        if (stmts.len == 0) return .{ .start = 0, .end = 0 };
        return stmtDiagnosticSpan(stmts[0]);
    }

    fn collectBlock(self: *Collector, stmts: []const ast.Stmt, parent_scope: scope.ScopeId) anyerror!void {
        var budget = CollectorAstWalkBudget{};
        try self.collectBlockBudgeted(stmts, parent_scope, &budget);
    }

    fn collectBlockBudgeted(
        self: *Collector,
        stmts: []const ast.Stmt,
        parent_scope: scope.ScopeId,
        budget: *CollectorAstWalkBudget,
    ) anyerror!void {
        try self.enterAstWalkBudget(budget, blockDiagnosticSpan(stmts));
        defer budget.leave();

        // First pass: hoist local function declarations
        for (stmts) |stmt| {
            switch (stmt) {
                .function_decl => |func| try self.collectFunctionBudgeted(func, parent_scope, budget, func.origin),
                .macro_decl => |mac| try self.collectMacroBudgeted(mac, parent_scope, budget, mac.origin),
                else => {},
            }
        }

        // Second pass: collect bindings from assignments and expressions
        for (stmts) |stmt| {
            switch (stmt) {
                .assignment => |assign| {
                    try self.collectExprScopesBudgeted(assign.value, parent_scope, budget);
                    try self.collectPatternBindingsBudgeted(assign.pattern, parent_scope, budget);
                },
                .expr => |expr| {
                    try self.collectExprScopesBudgeted(expr, parent_scope, budget);
                },
                .import_decl => |id_decl| {
                    try self.collectImport(id_decl, parent_scope);
                },
                .attribute => |attr| {
                    if (attr.value) |value| try self.collectExprScopesBudgeted(value, parent_scope, budget);
                },
                .function_decl, .macro_decl => {},
            }
        }
    }

    // ============================================================
    // Pattern binding collection
    // ============================================================

    fn collectPatternBindings(self: *Collector, pattern: *const ast.Pattern, scope_id: scope.ScopeId) !void {
        var budget = CollectorAstWalkBudget{};
        var row_context = PatternRowContext{ .allocator = self.allocator };
        defer row_context.deinit();
        try self.collectPatternSemanticsBudgeted(
            pattern,
            scope_id,
            &row_context,
            &budget,
        );
    }

    fn collectPatternBindingsBudgeted(
        self: *Collector,
        pattern: *const ast.Pattern,
        scope_id: scope.ScopeId,
        budget: *CollectorAstWalkBudget,
    ) !void {
        var row_context = PatternRowContext{ .allocator = self.allocator };
        defer row_context.deinit();
        try self.collectPatternSemanticsBudgeted(
            pattern,
            scope_id,
            &row_context,
            budget,
        );
    }

    fn collectPatternSemanticsBudgeted(
        self: *Collector,
        pattern: *const ast.Pattern,
        scope_id: scope.ScopeId,
        row_context: *PatternRowContext,
        budget: *CollectorAstWalkBudget,
    ) !void {
        try self.resolvePatternPinsBudgeted(pattern, scope_id, budget);
        try self.collectPatternBindersBudgeted(
            pattern,
            scope_id,
            row_context,
            budget,
        );
    }

    /// Record a pattern occurrence, superseding a stale record when a
    /// staged refresh is deliberately re-collecting a substituted
    /// declaration (see `occurrence_refresh`).
    fn recordPatternOccurrenceCollected(
        self: *Collector,
        pattern: *const ast.Pattern,
        occurrence: scope.PatternOccurrence,
    ) !void {
        if (self.occurrence_refresh) self.graph.removePatternOccurrence(pattern);
        try self.graph.recordPatternOccurrence(pattern, occurrence);
    }

    /// Record a source-reference occurrence, superseding a stale record
    /// when a staged refresh is deliberately re-collecting a substituted
    /// declaration (see `occurrence_refresh`).
    fn recordReferenceOccurrenceCollected(
        self: *Collector,
        reference: *const ast.Expr,
        binding_id: scope.BindingId,
    ) !void {
        if (self.occurrence_refresh) self.graph.removeReferenceOccurrence(reference);
        try self.graph.recordReferenceOccurrence(reference, binding_id);
    }

    fn resolvePatternPinsBudgeted(
        self: *Collector,
        pattern: *const ast.Pattern,
        scope_id: scope.ScopeId,
        budget: *CollectorAstWalkBudget,
    ) !void {
        try self.enterAstWalkBudget(budget, pattern.getMeta().span);
        defer budget.leave();

        switch (pattern.*) {
            .pin => |pin| {
                switch (self.graph.resolveBindingHygienicStrict(
                    scope_id,
                    pin.name,
                    pin.meta.scopes,
                )) {
                    .resolved => |binding_id| try self.recordPatternOccurrenceCollected(
                        pattern,
                        .{ .lexical_pin = binding_id },
                    ),
                    .absent => try self.addMissingPinError(pin),
                    .ambiguous => |candidate| try self.addAmbiguousBindingError(pin.name, pin.meta, scope_id, candidate),
                }
            },
            .tuple => |tuple_pattern| {
                for (tuple_pattern.elements) |element| {
                    try self.resolvePatternPinsBudgeted(element, scope_id, budget);
                }
            },
            .list => |list_pattern| {
                for (list_pattern.elements) |element| {
                    try self.resolvePatternPinsBudgeted(element, scope_id, budget);
                }
            },
            .list_cons => |list_cons_pattern| {
                for (list_cons_pattern.heads) |head| {
                    try self.resolvePatternPinsBudgeted(head, scope_id, budget);
                }
                try self.resolvePatternPinsBudgeted(list_cons_pattern.tail, scope_id, budget);
            },
            .map => |map_pattern| {
                for (map_pattern.fields) |field| {
                    try self.resolvePatternPinsBudgeted(field.value, scope_id, budget);
                }
            },
            .struct_pattern => |struct_pattern| {
                for (struct_pattern.fields) |field| {
                    try self.resolvePatternPinsBudgeted(field.pattern, scope_id, budget);
                }
            },
            .paren => |paren_pattern| {
                try self.resolvePatternPinsBudgeted(paren_pattern.inner, scope_id, budget);
            },
            .binary => |binary_pattern| {
                for (binary_pattern.segments) |segment| {
                    switch (segment.value) {
                        .pattern => |segment_pattern| try self.resolvePatternPinsBudgeted(
                            segment_pattern,
                            scope_id,
                            budget,
                        ),
                        .expr, .string_literal => {},
                    }
                }
            },
            .tagged_union_variant => |variant_pattern| {
                if (variant_pattern.payload) |payload| {
                    try self.resolvePatternPinsBudgeted(payload, scope_id, budget);
                }
            },
            .wildcard, .bind, .literal => {},
        }
    }

    fn collectPatternBindersBudgeted(
        self: *Collector,
        pattern: *const ast.Pattern,
        scope_id: scope.ScopeId,
        row_context: *PatternRowContext,
        budget: *CollectorAstWalkBudget,
    ) !void {
        try self.enterAstWalkBudget(budget, pattern.getMeta().span);
        defer budget.leave();

        switch (pattern.*) {
            .bind => |bind| {
                if (ast.isDiscardBindName(self.interner.get(bind.name))) {
                    try self.recordPatternOccurrenceCollected(pattern, .discard);
                    return;
                }

                const key = PatternRowKey{
                    .name = bind.name,
                    .scopes = bind.meta.scopes.slice(),
                };
                if (row_context.find(key)) |binding| {
                    try self.recordPatternOccurrenceCollected(
                        pattern,
                        .{ .repeated_bind = binding.binding_id },
                    );
                    return;
                }

                const binding_id = try self.graph.createBindingWithScopes(
                    bind.name,
                    scope_id,
                    .pattern_bind,
                    bind.meta.span,
                    bind.meta.scopes,
                );
                try row_context.put(key, binding_id);
                try self.recordPatternOccurrenceCollected(
                    pattern,
                    .{ .fresh_bind = binding_id },
                );
            },
            .tuple => |tuple_pattern| {
                for (tuple_pattern.elements) |element| {
                    try self.collectPatternBindersBudgeted(
                        element,
                        scope_id,
                        row_context,
                        budget,
                    );
                }
            },
            .list => |list_pattern| {
                for (list_pattern.elements) |element| {
                    try self.collectPatternBindersBudgeted(
                        element,
                        scope_id,
                        row_context,
                        budget,
                    );
                }
            },
            .list_cons => |list_cons_pattern| {
                for (list_cons_pattern.heads) |head| {
                    try self.collectPatternBindersBudgeted(
                        head,
                        scope_id,
                        row_context,
                        budget,
                    );
                }
                try self.collectPatternBindersBudgeted(
                    list_cons_pattern.tail,
                    scope_id,
                    row_context,
                    budget,
                );
            },
            .map => |map_pattern| {
                for (map_pattern.fields) |field| {
                    try self.collectPatternBindersBudgeted(
                        field.value,
                        scope_id,
                        row_context,
                        budget,
                    );
                }
            },
            .struct_pattern => |struct_pattern| {
                for (struct_pattern.fields) |field| {
                    try self.collectPatternBindersBudgeted(
                        field.pattern,
                        scope_id,
                        row_context,
                        budget,
                    );
                }
            },
            .paren => |paren_pattern| {
                try self.collectPatternBindersBudgeted(
                    paren_pattern.inner,
                    scope_id,
                    row_context,
                    budget,
                );
            },
            .binary => |binary_pattern| {
                const authority_checkpoint =
                    row_context.binaryAuthorityCheckpoint();
                defer row_context.rollbackBinaryAuthorities(
                    authority_checkpoint,
                );

                for (binary_pattern.segments) |*segment| {
                    if (self.occurrence_refresh) {
                        self.graph.removeBinarySizeOccurrence(segment);
                    }

                    if (segment.size) |segment_size| {
                        switch (segment_size) {
                            .literal => {},
                            .variable => |variable| {
                                const key = PatternRowKey{
                                    .name = variable.name,
                                    .scopes = variable.meta.scopes.slice(),
                                };
                                if (row_context.find(key)) |binding| {
                                    if (row_context.containsBinaryAuthority(
                                        binding.fresh_index,
                                    )) {
                                        try self.graph.recordBinarySizeOccurrence(
                                            segment,
                                            binding.binding_id,
                                        );
                                    } else {
                                        try self.addMissingBinarySizeBindingError(
                                            variable,
                                        );
                                    }
                                } else {
                                    try self.addMissingBinarySizeBindingError(
                                        variable,
                                    );
                                }
                            },
                        }
                    }

                    const fresh_binding_checkpoint =
                        row_context.freshBindingCheckpoint();
                    switch (segment.value) {
                        .pattern => |segment_pattern| try self.collectPatternBindersBudgeted(
                            segment_pattern,
                            scope_id,
                            row_context,
                            budget,
                        ),
                        .expr, .string_literal => {},
                    }
                    try row_context.publishFreshBindingsSince(
                        fresh_binding_checkpoint,
                    );
                }
            },
            .tagged_union_variant => |variant_pattern| {
                if (variant_pattern.payload) |payload| {
                    try self.collectPatternBindersBudgeted(
                        payload,
                        scope_id,
                        row_context,
                        budget,
                    );
                }
            },
            .wildcard => try self.recordPatternOccurrenceCollected(pattern, .discard),
            .literal, .pin => {},
        }
    }

    fn addMissingPinError(self: *Collector, pin: ast.PinPattern) !void {
        const message = try std.fmt.allocPrint(
            self.allocator,
            "pinned variable `{s}` not found in scope",
            .{self.interner.get(pin.name)},
        );
        try self.addError(message, pin.meta.span);
    }

    fn addAmbiguousBindingError(
        self: *Collector,
        name: ast.StringId,
        meta: ast.NodeMeta,
        scope_id: scope.ScopeId,
        candidate: scope.BindingId,
    ) !void {
        const conflicting = self.graph.findBindingOutsideScopes(
            scope_id,
            meta.scopes,
            name,
            self.graph.bindings.items[candidate].scopes,
        ).?;
        const message = try std.fmt.allocPrint(
            self.allocator,
            "ambiguous reference to `{s}`: eligible bindings have incomparable scope sets",
            .{self.interner.get(name)},
        );
        errdefer self.allocator.free(message);
        const related_spans = try self.allocator.alloc(diagnostics.RelatedSpan, 2);
        errdefer self.allocator.free(related_spans);
        related_spans[0] = .{
            .span = self.graph.bindings.items[candidate].span,
            .message = "candidate binding defined here",
        };
        related_spans[1] = .{
            .span = self.graph.bindings.items[conflicting].span,
            .message = "incomparable binding defined here",
        };
        try self.errors.append(self.allocator, .{
            .severity = .@"error",
            .domain = .name,
            .message = message,
            .span = meta.span,
            .related_spans = related_spans,
            .expansion = meta.expansion,
            .help = "use distinct identifiers or preserve each binding's lexical scope when constructing macro syntax",
        });
    }

    fn addMissingBinarySizeBindingError(
        self: *Collector,
        variable: *const ast.VarRef,
    ) !void {
        const message = try std.fmt.allocPrint(
            self.allocator,
            "binary segment size variable `{s}` is not bound by an earlier segment of this binary pattern",
            .{self.interner.get(variable.name)},
        );
        try self.addError(message, variable.meta.span);
    }

    // ============================================================
    // Expression scope collection
    // ============================================================

    fn collectExprScopes(self: *Collector, expr: *const ast.Expr, parent_scope: scope.ScopeId) anyerror!void {
        var budget = CollectorAstWalkBudget{};
        try self.collectExprScopesBudgeted(expr, parent_scope, &budget);
    }

    fn collectExprScopesBudgeted(
        self: *Collector,
        expr: *const ast.Expr,
        parent_scope: scope.ScopeId,
        budget: *CollectorAstWalkBudget,
    ) anyerror!void {
        try self.enterAstWalkBudget(budget, expr.getMeta().span);
        defer budget.leave();

        switch (expr.*) {
            .var_ref => |vr| {
                // Record which lexical binding is visible at THIS source
                // position. The scope maps only contain bindings collected
                // so far, so resolving here — during the authoritative
                // source-order walk — is what preserves earlier-occurrence
                // identity under sequential rebinding. References that do
                // not name a lexical binding (function references, struct
                // names) resolve absent and are legitimately unrecorded;
                // ambiguity must be rejected here so later consumers
                // cannot reinterpret it as an absent local binding and
                // select a same-named function or struct.
                switch (self.graph.resolveBindingHygienicStrict(
                    parent_scope,
                    vr.name,
                    vr.meta.scopes,
                )) {
                    .resolved => |binding_id| try self.recordReferenceOccurrenceCollected(expr, binding_id),
                    .absent => {},
                    .ambiguous => |candidate| try self.addAmbiguousBindingError(vr.name, vr.meta, parent_scope, candidate),
                }
            },
            .if_expr => |ie| {
                try self.collectExprScopesBudgeted(ie.condition, parent_scope, budget);
                const then_scope = try self.graph.createScope(parent_scope, .block);
                try self.collectBlockBudgeted(ie.then_block, then_scope, budget);
                if (ie.else_block) |else_block| {
                    const else_scope = try self.graph.createScope(parent_scope, .block);
                    try self.collectBlockBudgeted(else_block, else_scope, budget);
                }
            },
            .case_expr => |ce| {
                try self.collectExprScopesBudgeted(ce.scrutinee, parent_scope, budget);
                // Iterate by pointer: `for |clause|` copies each element so
                // any mutation through `&clause.meta` would land on the
                // local copy and never reach the AST stored in the slice.
                // Desugar-generated case clauses share the synthetic span
                // 0:0, which collides in `node_scope_map`, so the only way
                // the type checker can later resolve each clause to its
                // unique scope is through this in-place `meta.scope_id`
                // write.
                for (ce.clauses) |*clause| {
                    try self.collectCaseClauseBudgeted(clause, parent_scope, budget);
                }
            },
            .cond_expr => |cond| {
                for (cond.clauses) |clause| {
                    try self.collectExprScopesBudgeted(clause.condition, parent_scope, budget);
                    const clause_scope = try self.graph.createScope(parent_scope, .block);
                    try self.collectBlockBudgeted(clause.body, clause_scope, budget);
                }
            },
            .receive_expr => |re| {
                // Message-pattern arms carry pattern bindings, so each is a
                // `.case_clause` scope keyed by span (mirrors `.case_expr`).
                for (re.clauses) |*clause| {
                    try self.collectCaseClauseBudgeted(clause, parent_scope, budget);
                }
                if (re.after) |after| {
                    try self.collectExprScopesBudgeted(after.duration, parent_scope, budget);
                    const after_scope = try self.graph.createScope(parent_scope, .block);
                    try self.collectBlockBudgeted(after.body, after_scope, budget);
                }
            },
            .try_rescue => |tr| {
                // The `try` body is its own block scope. Each `rescue` arm is a
                // case-clause scope carrying its pattern bindings (`e` in
                // `e :: IOError -> …`) — mirrors `.case_expr` so the binding +
                // scope discovery the type checker and HIR rely on is in place.
                // `after` is a block scope.
                const body_scope = try self.graph.createScope(parent_scope, .block);
                try self.collectBlockBudgeted(tr.body, body_scope, budget);
                for (tr.rescue_clauses) |*clause| {
                    try self.collectCaseClauseBudgeted(clause, parent_scope, budget);
                }
                if (tr.after_block) |cleanup| {
                    const after_scope = try self.graph.createScope(parent_scope, .block);
                    try self.collectBlockBudgeted(cleanup, after_scope, budget);
                }
            },
            .block => |blk| {
                const blk_scope = try self.graph.createScope(parent_scope, .block);
                // Register block scope in node_scope_map so the TypeChecker's
                // body traversal can enter it for binding type propagation.
                try self.graph.node_scope_map.put(scope.ScopeGraph.spanKey(blk.meta.span), blk_scope);
                const expr_mut: *ast.Expr = @constCast(expr);
                expr_mut.block.meta.scope_id = blk_scope;
                try self.collectBlockBudgeted(blk.stmts, blk_scope, budget);
            },
            .anonymous_function => |anon| {
                try self.collectFunctionBudgeted(anon.decl, parent_scope, budget, self.anonymousFunctionOrigin(anon.decl));
            },
            .call => |c| {
                // Recurse into call arguments to find anonymous functions
                for (c.args) |arg| {
                    try self.collectExprScopesBudgeted(arg, parent_scope, budget);
                }
                try self.collectExprScopesBudgeted(c.callee, parent_scope, budget);
            },
            .binary_op => |bo| {
                try self.collectExprScopesBudgeted(bo.lhs, parent_scope, budget);
                try self.collectExprScopesBudgeted(bo.rhs, parent_scope, budget);
            },
            .unary_op => |uo| {
                try self.collectExprScopesBudgeted(uo.operand, parent_scope, budget);
            },
            .tuple => |tup| {
                for (tup.elements) |elem| {
                    try self.collectExprScopesBudgeted(elem, parent_scope, budget);
                }
            },
            .list => |ll| {
                for (ll.elements) |elem| {
                    try self.collectExprScopesBudgeted(elem, parent_scope, budget);
                }
            },
            .field_access => |fa| {
                try self.collectExprScopesBudgeted(fa.object, parent_scope, budget);
            },
            .map => |mp| {
                if (mp.update_source) |update_source| {
                    try self.collectExprScopesBudgeted(update_source, parent_scope, budget);
                }
                for (mp.fields) |field| {
                    try self.collectExprScopesBudgeted(field.key, parent_scope, budget);
                    try self.collectExprScopesBudgeted(field.value, parent_scope, budget);
                }
            },
            .struct_expr => |se| {
                if (se.update_source) |update_source| {
                    try self.collectExprScopesBudgeted(update_source, parent_scope, budget);
                }
                for (se.fields) |field| {
                    try self.collectExprScopesBudgeted(field.value, parent_scope, budget);
                }
            },
            .range => |rng| {
                try self.collectExprScopesBudgeted(rng.start, parent_scope, budget);
                try self.collectExprScopesBudgeted(rng.end, parent_scope, budget);
                if (rng.step) |step_expr| {
                    try self.collectExprScopesBudgeted(step_expr, parent_scope, budget);
                }
            },
            .pipe => |pipe_expr| {
                try self.collectExprScopesBudgeted(pipe_expr.lhs, parent_scope, budget);
                try self.collectExprScopesBudgeted(pipe_expr.rhs, parent_scope, budget);
            },
            .unwrap => |unwrap_expr| {
                try self.collectExprScopesBudgeted(unwrap_expr.expr, parent_scope, budget);
            },
            .string_interpolation => |interpolation| {
                for (interpolation.parts) |part| {
                    switch (part) {
                        .expr => |part_expr| try self.collectExprScopesBudgeted(part_expr, parent_scope, budget),
                        .literal => {},
                    }
                }
            },
            .list_cons_expr => |cons| {
                try self.collectExprScopesBudgeted(cons.head, parent_scope, budget);
                try self.collectExprScopesBudgeted(cons.tail, parent_scope, budget);
            },
            .panic_expr => |panic_expr| {
                try self.collectExprScopesBudgeted(panic_expr.message, parent_scope, budget);
            },
            .raise_expr => |raise_expr| {
                try self.collectExprScopesBudgeted(raise_expr.value, parent_scope, budget);
            },
            .error_pipe => |error_pipe| {
                try self.collectExprScopesBudgeted(error_pipe.chain, parent_scope, budget);
                switch (error_pipe.handler) {
                    .block => |handler_clauses| {
                        for (handler_clauses) |*clause| {
                            try self.collectCaseClauseBudgeted(clause, parent_scope, budget);
                        }
                    },
                    .function => |handler_expr| try self.collectExprScopesBudgeted(handler_expr, parent_scope, budget),
                }
            },
            .for_expr => |for_expr| {
                try self.collectExprScopesBudgeted(for_expr.iterable, parent_scope, budget);
                const loop_scope = try self.graph.createScope(parent_scope, .block);
                try self.collectPatternBindingsBudgeted(for_expr.var_pattern, loop_scope, budget);
                if (for_expr.filter) |filter_expr| {
                    try self.collectExprScopesBudgeted(filter_expr, loop_scope, budget);
                }
                try self.collectExprScopesBudgeted(for_expr.body, loop_scope, budget);
            },
            .with_expr => |with_expr| {
                // Each step's expression is evaluated before its pattern
                // binds, and every later step sees the earlier bindings, so
                // one sequentially-populated child scope models the chain.
                const with_scope = try self.graph.createScope(parent_scope, .block);
                for (with_expr.steps) |step| {
                    try self.collectExprScopesBudgeted(step.expr, with_scope, budget);
                    try self.collectPatternBindingsBudgeted(step.pattern, with_scope, budget);
                }
                const do_scope = try self.graph.createScope(with_scope, .block);
                try self.collectBlockBudgeted(with_expr.do_body, do_scope, budget);
                if (with_expr.else_clauses) |else_clauses| {
                    for (else_clauses) |*clause| {
                        try self.collectCaseClauseBudgeted(clause, parent_scope, budget);
                    }
                }
            },
            .intrinsic => |intrinsic_expr| {
                for (intrinsic_expr.args) |arg| {
                    try self.collectExprScopesBudgeted(arg, parent_scope, budget);
                }
            },
            .type_annotated => |annotated| {
                try self.collectExprScopesBudgeted(annotated.expr, parent_scope, budget);
            },
            .binary_literal => |binary_literal| {
                for (binary_literal.segments) |segment| {
                    switch (segment.value) {
                        .expr => |segment_expr| try self.collectExprScopesBudgeted(segment_expr, parent_scope, budget),
                        .pattern, .string_literal => {},
                    }
                }
            },
            // Quote bodies are macro-time template syntax: identifiers
            // inside them are not references in the enclosing lexical
            // scope, so walking them would fabricate bindings and
            // occurrences for code that only exists after expansion.
            .quote_expr, .unquote_expr, .unquote_splicing_expr => {},
            // Leaves with no sub-expressions and no lexical identity.
            .int_literal,
            .float_literal,
            .string_literal,
            .atom_literal,
            .bool_literal,
            .nil_literal,
            .struct_ref,
            .attr_ref,
            .function_ref,
            .poison,
            => {},
        }
    }

    /// Collect one case-style clause (case arm, receive arm, rescue arm,
    /// error-pipe handler arm): a dedicated `.case_clause` scope, the
    /// pattern's bindings, the guard — which sees those bindings — and the
    /// body. The span→scope registration and in-place `meta.scope_id`
    /// write mirror `.case_expr` so the type checker and HIR resolve each
    /// clause to its unique scope even when desugar-generated clauses
    /// share the synthetic span 0:0.
    fn collectCaseClauseBudgeted(
        self: *Collector,
        clause: *const ast.CaseClause,
        parent_scope: scope.ScopeId,
        budget: *CollectorAstWalkBudget,
    ) !void {
        const clause_scope = try self.graph.createScope(parent_scope, .case_clause);
        try self.graph.node_scope_map.put(scope.ScopeGraph.spanKey(clause.meta.span), clause_scope);
        @constCast(&clause.meta).scope_id = clause_scope;
        try self.collectPatternBindingsBudgeted(clause.pattern, clause_scope, budget);
        if (clause.guard) |guard_expr| {
            try self.collectExprScopesBudgeted(guard_expr, clause_scope, budget);
        }
        try self.collectBlockBudgeted(clause.body, clause_scope, budget);
    }
};

// ============================================================
// Tests
// ============================================================

const Parser = @import("parser.zig").Parser;

fn makeCollectorTestMeta() ast.NodeMeta {
    return .{ .span = .{ .start = 0, .end = 1 } };
}

test "P1-03-05 hygiene collection rejects ambiguous references and pins" {
    for ([_]bool{ false, true }) |is_pin| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var interner = ast.StringInterner.init(allocator);
        defer interner.deinit();
        const binding_name = try interner.intern("authority");
        var collector = try Collector.init(allocator, &interner, null);
        defer collector.deinit();
        const body_scope = try collector.graph.createScope(collector.graph.prelude_scope, .block);

        const definition_spans = [_]ast.SourceSpan{
            .{ .start = 0, .end = 9, .line = 1, .col = 1, .source_id = 0 },
            .{ .start = 20, .end = 29, .line = 3, .col = 1, .source_id = 0 },
        };
        for ([_][]const scope.ScopeId{ &.{ 1, 2 }, &.{3} }, definition_spans) |scope_ids, definition_span| {
            var binding_scopes = scope.ScopeSet.empty;
            defer binding_scopes.deinit(allocator);
            for (scope_ids) |scope_id| try binding_scopes.add(allocator, scope_id);
            _ = try collector.graph.createBindingWithScopes(
                binding_name,
                body_scope,
                .variable,
                definition_span,
                binding_scopes,
            );
        }

        const expansion = ast.ExpansionInfo{
            .call_site = .{ .start = 0, .end = 10, .line = 1, .col = 1, .source_id = 1 },
            .macro_name = try interner.intern("make_authority"),
        };
        var reference_meta = makeCollectorTestMeta();
        reference_meta.span = .{ .start = 10, .end = 19 };
        reference_meta.expansion = &expansion;
        for ([_]scope.ScopeId{ 1, 2, 3 }) |scope_id| {
            try reference_meta.scopes.add(allocator, scope_id);
        }
        if (is_pin) {
            const pattern = ast.Pattern{ .pin = .{ .meta = reference_meta, .name = binding_name } };
            var budget = CollectorAstWalkBudget{};
            try collector.resolvePatternPinsBudgeted(&pattern, body_scope, &budget);
            try std.testing.expectEqual(null, collector.graph.patternOccurrence(&pattern));
        } else {
            const reference = ast.Expr{ .var_ref = .{ .meta = reference_meta, .name = binding_name } };
            try collector.collectExprScopes(&reference, body_scope);
            try std.testing.expectEqual(null, collector.graph.referenceOccurrence(&reference));
        }

        try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
        try std.testing.expectEqualStrings(
            "ambiguous reference to `authority`: eligible bindings have incomparable scope sets",
            collector.errors.items[0].message,
        );
        try std.testing.expectEqual(reference_meta.span, collector.errors.items[0].span);
        const diagnostic = collector.errors.items[0];
        try std.testing.expectEqual(@as(usize, 2), diagnostic.related_spans.len);
        try std.testing.expectEqual(definition_spans[0], diagnostic.related_spans[0].span);
        try std.testing.expectEqual(definition_spans[1], diagnostic.related_spans[1].span);
        try std.testing.expectEqual(&expansion, diagnostic.expansion);
    }
}

fn makeCollectorDeepParenPattern(
    allocator: std.mem.Allocator,
    interner: *ast.StringInterner,
    depth: usize,
) !*const ast.Pattern {
    const name = try interner.intern("value");
    const meta = makeCollectorTestMeta();
    var current = try allocator.create(ast.Pattern);
    current.* = .{ .bind = .{ .meta = meta, .name = name } };
    for (0..depth) |_| {
        const wrapper = try allocator.create(ast.Pattern);
        wrapper.* = .{ .paren = .{ .meta = meta, .inner = current } };
        current = wrapper;
    }
    return current;
}

fn makeCollectorNestedBinaryPattern(
    allocator: std.mem.Allocator,
    interner: *ast.StringInterner,
    depth: usize,
) !*const ast.Pattern {
    const meta = makeCollectorTestMeta();
    var current = try allocator.create(ast.Pattern);
    current.* = .{ .wildcard = .{ .meta = meta } };

    var level: usize = depth;
    while (level > 0) {
        level -= 1;
        var name_buffer: [32]u8 = undefined;
        const name = try interner.intern(try std.fmt.bufPrint(
            &name_buffer,
            "nested_binding_{d}",
            .{level},
        ));
        const binding = try allocator.create(ast.Pattern);
        binding.* = .{ .bind = .{ .meta = meta, .name = name } };

        const segments = try allocator.alloc(ast.BinarySegment, 2);
        segments[0] = .{
            .meta = meta,
            .value = .{ .pattern = binding },
            .type_spec = .default,
            .endianness = .big,
            .size = null,
        };
        segments[1] = .{
            .meta = meta,
            .value = .{ .pattern = current },
            .type_spec = .default,
            .endianness = .big,
            .size = null,
        };

        const binary = try allocator.create(ast.Pattern);
        binary.* = .{ .binary = .{ .meta = meta, .segments = segments } };
        current = binary;
    }
    return current;
}

fn makeCollectorDeepUnaryExpr(allocator: std.mem.Allocator, depth: usize) !*const ast.Expr {
    const meta = makeCollectorTestMeta();
    var current = try allocator.create(ast.Expr);
    current.* = .{ .int_literal = .{ .meta = meta, .value = 1 } };
    for (0..depth) |_| {
        const wrapper = try allocator.create(ast.Expr);
        wrapper.* = .{ .unary_op = .{ .meta = meta, .op = .not_op, .operand = current } };
        current = wrapper;
    }
    return current;
}

const CollectorImportFilterMode = enum {
    only,
    except,
};

fn collectFilteredImportAllocationFailureImpl(
    allocator: std.mem.Allocator,
    filter_mode: CollectorImportFilterMode,
) !void {
    var interner = ast.StringInterner.init(allocator);
    defer interner.deinit();

    var collector = try Collector.init(allocator, &interner, null);
    defer collector.deinit();

    const source_parts = [_]ast.StringId{10};
    const filter_entries = [_]ast.ImportEntry{
        .{ .function = .{ .name = 20, .arity = 1 } },
        .{ .type_import = 30 },
    };
    const import_filter: ast.ImportFilter = switch (filter_mode) {
        .only => .{ .only = &filter_entries },
        .except => .{ .except = &filter_entries },
    };
    const import_decl = ast.ImportDecl{
        .meta = makeCollectorTestMeta(),
        .struct_path = .{
            .parts = &source_parts,
            .span = .{ .start = 0, .end = 6 },
        },
        .filter = import_filter,
    };

    try collector.collectImport(&import_decl, collector.graph.prelude_scope);

    const imports = collector.graph.getScope(collector.graph.prelude_scope).imports.items;
    try std.testing.expectEqual(@as(usize, 1), imports.len);
    try std.testing.expectEqualSlices(ast.StringId, &source_parts, imports[0].source_struct.parts);

    const entries = switch (filter_mode) {
        .only => switch (imports[0].filter) {
            .only => |entries| entries,
            else => return error.ExpectedOnlyImportFilter,
        },
        .except => switch (imports[0].filter) {
            .except => |entries| entries,
            else => return error.ExpectedExceptImportFilter,
        },
    };
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqual(@as(ast.StringId, 20), entries[0].name);
    try std.testing.expectEqual(@as(?u32, 1), entries[0].arity);
    try std.testing.expectEqual(@as(ast.StringId, 30), entries[1].name);
    try std.testing.expectEqual(@as(?u32, null), entries[1].arity);
}

fn collectImplicitKernelImportAllocationFailureImpl(allocator: std.mem.Allocator) !void {
    var interner = ast.StringInterner.init(allocator);
    defer interner.deinit();

    const kernel_name = try interner.intern("Kernel");
    const user_name = try interner.intern("User");
    const kernel_parts = [_]ast.StringId{kernel_name};
    const user_parts = [_]ast.StringId{user_name};
    const test_meta = makeCollectorTestMeta();

    var structs = [_]ast.StructDecl{
        .{
            .meta = test_meta,
            .name = .{ .parts = &kernel_parts, .span = test_meta.span },
        },
        .{
            .meta = test_meta,
            .name = .{ .parts = &user_parts, .span = test_meta.span },
        },
    };
    const program = ast.Program{
        .structs = &structs,
        .top_items = &.{},
    };

    var collector = try Collector.init(allocator, &interner, kernel_name);
    defer collector.deinit();

    try collector.collectProgram(&program);

    const user_scope_id = collector.graph.findStructScope(structs[1].name) orelse return error.ExpectedUserStructScope;
    const imports = collector.graph.getScope(user_scope_id).imports.items;
    try std.testing.expectEqual(@as(usize, 1), imports.len);
    try std.testing.expect(imports[0].is_implicit);
    try std.testing.expect(imports[0].owns_source_struct_parts);
    try std.testing.expectEqual(@as(usize, 1), imports[0].source_struct.parts.len);
    try std.testing.expectEqual(kernel_name, imports[0].source_struct.parts[0]);
}

fn collectStructExtendsAllocationFailureImpl(allocator: std.mem.Allocator) !void {
    var interner = ast.StringInterner.init(allocator);
    defer interner.deinit();

    const parent_name = try interner.intern("Parent");
    const child_name = try interner.intern("Child");
    const inherited_name = try interner.intern("inherited");
    const own_name = try interner.intern("own");

    const parent_parts = [_]ast.StringId{parent_name};
    const child_parts = [_]ast.StringId{child_name};
    var inherited_clauses = [_]ast.FunctionClause{
        .{
            .meta = .{ .span = .{ .start = 10, .end = 20 } },
            .params = &.{},
            .return_type = null,
            .refinement = null,
            .type_bounds = &.{},
            .body = null,
        },
    };
    var inherited_function = ast.FunctionDecl{
        .meta = .{ .span = .{ .start = 10, .end = 20 } },
        .name = inherited_name,
        .clauses = &inherited_clauses,
        .visibility = .public,
    };
    const parent_items = [_]ast.StructItem{
        .{ .function = &inherited_function },
    };
    // A struct that only holds functions is extended by one that does too.
    var own_clauses = inherited_clauses;
    var own_function = ast.FunctionDecl{
        .meta = .{ .span = .{ .start = 40, .end = 50 } },
        .name = own_name,
        .clauses = &own_clauses,
        .visibility = .public,
    };
    const child_items = [_]ast.StructItem{
        .{ .function = &own_function },
    };
    var structs = [_]ast.StructDecl{
        .{
            .meta = .{ .span = .{ .start = 0, .end = 30 } },
            .name = .{ .parts = &parent_parts, .span = .{ .start = 0, .end = 6 } },
            .items = &parent_items,
        },
        .{
            .meta = .{ .span = .{ .start = 31, .end = 60 } },
            .name = .{ .parts = &child_parts, .span = .{ .start = 31, .end = 36 } },
            .parent = .{ .parts = &parent_parts, .span = .{ .start = 0, .end = 0 } },
            .items = &child_items,
        },
    };
    const program = ast.Program{
        .structs = &structs,
        .top_items = &.{},
    };

    var collector = try Collector.init(allocator, &interner, null);
    defer collector.deinit();

    try collector.collectProgram(&program);
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);

    const parent_scope_id = collector.graph.findStructScope(structs[0].name) orelse return error.ExpectedParentStructScope;
    const child_scope_id = collector.graph.findStructScope(structs[1].name) orelse return error.ExpectedChildStructScope;
    const family_key = scope.FamilyKey{ .name = inherited_name, .arity = 0 };
    const parent_family_id = collector.graph.getScope(parent_scope_id).function_families.get(family_key) orelse return error.ExpectedParentFamily;
    const child_family_id = collector.graph.getScope(child_scope_id).function_families.get(family_key) orelse return error.ExpectedInheritedFamily;

    try std.testing.expect(parent_family_id != child_family_id);
    const child_family = collector.graph.getFamily(child_family_id);
    try std.testing.expectEqual(ast.FunctionDecl.Visibility.public, child_family.visibility);
    try std.testing.expectEqual(@as(usize, 1), child_family.clauses.items.len);
    try std.testing.expectEqual(&inherited_function, child_family.clauses.items[0].decl);
    try std.testing.expectEqual(@as(u32, 0), child_family.clauses.items[0].clause_index);
}

test "Collector.init propagates ScopeGraph prelude allocation OutOfMemory" {
    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });

    try std.testing.expectError(
        error.OutOfMemory,
        Collector.init(failing_allocator.allocator(), &interner, null),
    );
    try std.testing.expect(failing_allocator.has_induced_failure);
}

test "collectImport cleans owned filters when any allocation fails" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        collectFilteredImportAllocationFailureImpl,
        .{CollectorImportFilterMode.only},
    );
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        collectFilteredImportAllocationFailureImpl,
        .{CollectorImportFilterMode.except},
    );
}

test "collectProgram cleans synthesized Kernel import when any allocation fails" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        collectImplicitKernelImportAllocationFailureImpl,
        .{},
    );
}

test "resolveStructExtends cleans temporary lists when any allocation fails" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        collectStructExtendsAllocationFailureImpl,
        .{},
    );
}

fn expectImplConformanceValidationOutOfMemory(source: []const u8, fail_index: usize) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);
    try collector.errors.ensureTotalCapacity(alloc, collector.errors.items.len + 1);

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
    const original_allocator = collector.allocator;
    collector.allocator = failing_allocator.allocator();
    defer collector.allocator = original_allocator;

    try std.testing.expectError(error.OutOfMemory, collector.validateImplConformance());
}

fn expectDuplicateStructDiagnosticNameAssemblyOutOfMemory(source: []const u8, fail_index: usize) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    try std.testing.expectEqual(@as(usize, 2), program.structs.len);

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectStruct(&program.structs[0], collector.graph.prelude_scope);
    try collector.errors.ensureTotalCapacity(alloc, collector.errors.items.len + 1);

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
    const original_allocator = collector.allocator;
    collector.allocator = failing_allocator.allocator();
    defer collector.allocator = original_allocator;

    try std.testing.expectError(
        error.OutOfMemory,
        collector.collectStruct(&program.structs[1], collector.graph.prelude_scope),
    );
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);
}

test "collect simple function" {
    const source =
        \\pub struct Test {
        \\  pub fn add(x :: i64, y :: i64) -> i64 {
        \\    x + y
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    // Should have: prelude scope + struct scope + function scope
    try std.testing.expectEqual(@as(usize, 3), collector.graph.scopes.items.len);
    // Should have 1 function family
    try std.testing.expectEqual(@as(usize, 1), collector.graph.families.items.len);
    // Family should have arity 2
    try std.testing.expectEqual(@as(u32, 2), collector.graph.families.items[0].arity);
    // Should have 2 parameter bindings (x, y)
    try std.testing.expectEqual(@as(usize, 2), collector.graph.bindings.items.len);
}

test "collect struct with functions" {
    const source =
        \\pub struct Math {
        \\  pub fn add(x :: i64, y :: i64) -> i64 {
        \\    x + y
        \\  }
        \\
        \\  pub fn sub(x :: i64, y :: i64) -> i64 {
        \\    x - y
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    // prelude + struct + 2 function scopes
    try std.testing.expectEqual(@as(usize, 4), collector.graph.scopes.items.len);
    // 2 function families
    try std.testing.expectEqual(@as(usize, 2), collector.graph.families.items.len);
    // 1 struct
    try std.testing.expectEqual(@as(usize, 1), collector.graph.structs.items.len);
}

test "collect type declaration" {
    const source =
        \\pub struct Types {
        \\  type Result(a, e) = {:ok, a} | {:error, e}
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    // Should have 1 type registered
    try std.testing.expectEqual(@as(usize, 1), collector.graph.types.items.len);
    try std.testing.expect(collector.graph.types.items[0].kind == .type_alias);
}

test "collect function family grouping" {
    const source =
        \\pub struct Test {
        \\  pub fn factorial(0 :: i64) -> i64 {
        \\    1
        \\  }
        \\
        \\  pub fn factorial(n :: i64) -> i64 {
        \\    n * factorial(n - 1)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    // Both clauses should be in one family (same name, same arity)
    try std.testing.expectEqual(@as(usize, 1), collector.graph.families.items.len);
    // Family should have 2 clauses
    try std.testing.expectEqual(@as(usize, 2), collector.graph.families.items[0].clauses.items.len);
}

test "duplicate @doc on same function family produces error" {
    const source =
        \\pub struct Test {
        \\  @doc = """
        \\    Computes factorial.
        \\    """
        \\
        \\  pub fn factorial(0 :: i64) -> i64 {
        \\    1
        \\  }
        \\
        \\  @doc = """
        \\    Computes factorial differently.
        \\    """
        \\
        \\  pub fn factorial(n :: i64) -> i64 {
        \\    n * factorial(n - 1)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    try std.testing.expect(collector.errors.items.len > 0);
    const err_msg = collector.errors.items[0].message;
    try std.testing.expect(std.mem.indexOf(u8, err_msg, "duplicate @doc") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_msg, "factorial/1") != null);
}

test "duplicate @doc on same macro family produces error" {
    const source =
        \\pub struct Test {
        \\  @doc = """
        \\    Picks an expression.
        \\    """
        \\
        \\  pub macro pick(:ok :: Atom) -> Expr {
        \\    quote { "ok" }
        \\  }
        \\
        \\  @doc = """
        \\    Picks a fallback expression.
        \\    """
        \\
        \\  pub macro pick(_value :: Expr) -> Expr {
        \\    quote { "other" }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    try std.testing.expect(collector.errors.items.len > 0);
    const err_msg = collector.errors.items[0].message;
    try std.testing.expect(std.mem.indexOf(u8, err_msg, "duplicate @doc") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_msg, "pick/1") != null);
}

test "collect case expression creates scopes" {
    const source =
        \\pub struct Test {
        \\  pub fn foo(x :: Atom) -> Nil {
        \\    case x {
        \\      {:ok, v} -> v
        \\      {:error, e} -> e
        \\    }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    // prelude + struct + function + 2 case clause scopes
    try std.testing.expectEqual(@as(usize, 5), collector.graph.scopes.items.len);
    // Parameter x + pattern binds v and e
    try std.testing.expectEqual(@as(usize, 3), collector.graph.bindings.items.len);
}

test "collect local def hoisting" {
    const source =
        \\pub struct Test {
        \\  pub fn outer(x :: i64) -> String {
        \\    pub fn inner(s :: String) -> String {
        \\      s
        \\    }
        \\    inner("ok")
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    // Should have 2 function families (outer and inner)
    try std.testing.expectEqual(@as(usize, 2), collector.graph.families.items.len);
}

test "collect struct declaration" {
    // A data struct declares its fields directly. (The legacy anonymous
    // nested `struct { ... }` form registered under StringId 0, which only
    // coincided with the enclosing struct's name when that name happened
    // to be interned first; it is now rejected — see the RESIDUAL-07 N7
    // test.)
    const source =
        \\pub struct User {
        \\  name :: String
        \\  age :: i64
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    // Should have 1 type registered (struct)
    try std.testing.expectEqual(@as(usize, 1), collector.graph.types.items.len);
    try std.testing.expect(collector.graph.types.items[0].kind == .struct_type);
}

test "collect empty struct declaration registers nominal type" {
    const source =
        \\pub struct Memory.ARC {
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    try std.testing.expectEqual(@as(usize, 1), collector.graph.types.items.len);
    try std.testing.expect(collector.graph.types.items[0].kind == .struct_type);
}

test "collect protocol declaration" {
    const source =
        \\pub protocol Enumerable {
        \\  fn each(collection, callback :: fn(member) -> member) -> collection
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    try std.testing.expectEqual(@as(usize, 1), collector.graph.protocols.items.len);
    const proto = collector.graph.protocols.items[0];
    try std.testing.expectEqual(@as(usize, 1), proto.decl.functions.len);
}

test "collect impl declaration" {
    const source =
        \\pub impl Enumerable for List {
        \\  pub fn each(list :: [member], callback :: fn(member) -> member) -> [member] {
        \\    list
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    try std.testing.expectEqual(@as(usize, 1), collector.graph.impls.items.len);
    const impl_entry = collector.graph.impls.items[0];
    try std.testing.expectEqual(@as(usize, 1), impl_entry.decl.functions.len);
    try std.testing.expectEqual(false, impl_entry.is_private);
}

test "collect protocol and impl together" {
    const source =
        \\pub protocol Printable {
        \\  fn to_string(value) -> String
        \\}
        \\pub impl Printable for List {
        \\  pub fn to_string(list :: [member]) -> String {
        \\    "list"
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    try std.testing.expectEqual(@as(usize, 1), collector.graph.protocols.items.len);
    try std.testing.expectEqual(@as(usize, 1), collector.graph.impls.items.len);

    // Verify protocol lookup works
    const proto_name = collector.graph.protocols.items[0].name;
    try std.testing.expect(collector.graph.findProtocol(proto_name) != null);

    // Verify impl lookup works
    const impl_target = collector.graph.impls.items[0].target_type;
    try std.testing.expect(collector.graph.findImpl(proto_name, impl_target) != null);
}

test "validateImplConformance propagates OutOfMemory while formatting undefined protocol diagnostic" {
    const source =
        \\pub impl MissingProtocol for List {
        \\  pub fn each(list :: [member]) -> [member] {
        \\    list
        \\  }
        \\}
    ;

    try expectImplConformanceValidationOutOfMemory(source, 1);
}

test "validateImplConformance propagates OutOfMemory while formatting arity mismatch diagnostic" {
    const source =
        \\pub protocol Printable {
        \\  fn to_string(value, options) -> String
        \\}
        \\pub impl Printable for List {
        \\  pub fn to_string(list :: [member]) -> String {
        \\    "list"
        \\  }
        \\}
    ;

    try expectImplConformanceValidationOutOfMemory(source, 2);
}

test "validateImplConformance propagates OutOfMemory while formatting missing function diagnostic" {
    const source =
        \\pub protocol Printable {
        \\  fn to_string(value) -> String
        \\}
        \\pub impl Printable for List {
        \\  pub fn other(list :: [member]) -> String {
        \\    "list"
        \\  }
        \\}
    ;

    try expectImplConformanceValidationOutOfMemory(source, 2);
}

test "formatStructName propagates OutOfMemory for dotted names" {
    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();

    const outer = try interner.intern("Outer");
    const inner = try interner.intern("Inner");
    const parts = [_]ast.StringId{ outer, inner };
    const name = ast.StructName{
        .parts = &parts,
        .span = .{ .start = 0, .end = 11 },
    };

    var collector = try Collector.init(std.testing.allocator, &interner, null);
    defer collector.deinit();

    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const original_allocator = collector.allocator;
    collector.allocator = failing_allocator.allocator();
    defer collector.allocator = original_allocator;

    try std.testing.expectError(error.OutOfMemory, collector.formatStructName(name));
}

test "duplicate struct declaration produces error" {
    const source =
        \\pub struct Foo {
        \\  pub fn bar() -> String {
        \\    "hello"
        \\  }
        \\}
        \\pub struct Foo {
        \\  pub fn baz() -> String {
        \\    "world"
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    collector.collectProgram(&program) catch {};

    try std.testing.expect(collector.errors.items.len > 0);
    const err_msg = collector.errors.items[0].message;
    try std.testing.expect(std.mem.indexOf(u8, err_msg, "already defined") != null);
}

test "duplicate dotted struct declaration reports full diagnostic name" {
    const source =
        \\pub struct Foo.Bar {
        \\  pub fn bar() -> String {
        \\    "hello"
        \\  }
        \\}
        \\pub struct Foo.Bar {
        \\  pub fn baz() -> String {
        \\    "world"
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    collector.collectProgram(&program) catch {};

    try std.testing.expect(collector.errors.items.len > 0);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "struct 'Foo.Bar' is already defined") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub struct Foo.Bar", 1), diagnostic.span.start);
    // The diagnostic points back at the admitted struct.
    try std.testing.expectEqual(@as(usize, 1), diagnostic.related_spans.len);
    try std.testing.expectEqualStrings("first defined here", diagnostic.related_spans[0].message);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub struct Foo.Bar", 0), diagnostic.related_spans[0].span.start);
}

test "duplicate dotted struct diagnostic name assembly propagates OutOfMemory" {
    const source =
        \\pub struct Foo.Bar {
        \\  pub fn bar() -> String {
        \\    "hello"
        \\  }
        \\}
        \\pub struct Foo.Bar {
        \\  pub fn baz() -> String {
        \\    "world"
        \\  }
        \\}
    ;

    try expectDuplicateStructDiagnosticNameAssemblyOutOfMemory(source, 0);
}

test "extends cycle through parent chain produces circular inheritance diagnostic" {
    const source =
        \\pub struct A extends B {
        \\}
        \\pub struct B extends C {
        \\}
        \\pub struct C extends B {
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    collector.collectProgram(&program) catch {};

    var saw_cycle = false;
    for (collector.errors.items) |collect_error| {
        if (std.mem.indexOf(u8, collect_error.message, "circular struct inheritance detected") != null) {
            saw_cycle = true;
        }
    }
    try std.testing.expect(saw_cycle);
}

test "P0-07 collector records fresh and repeated row-local binding provenance" {
    const source =
        \\pub struct Identity {
        \\  pub fn same_pair({value, value}) -> Atom {
        \\    :equal
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    const function = program.structs[0].items[0].function;
    const tuple_pattern = function.clauses[0].params[0].pattern.tuple;
    const first_pattern = tuple_pattern.elements[0];
    const repeated_pattern = tuple_pattern.elements[1];

    const first_occurrence = collector.graph.patternOccurrence(first_pattern) orelse
        return error.ExpectedFreshPatternOccurrence;
    const repeated_occurrence = collector.graph.patternOccurrence(repeated_pattern) orelse
        return error.ExpectedRepeatedPatternOccurrence;

    const binding_id = switch (first_occurrence) {
        .fresh_bind => |id| id,
        else => return error.ExpectedFreshPatternOccurrence,
    };
    switch (repeated_occurrence) {
        .repeated_bind => |id| try std.testing.expectEqual(binding_id, id),
        else => return error.ExpectedRepeatedPatternOccurrence,
    }

    try std.testing.expectEqual(@as(usize, 1), collector.graph.bindings.items.len);
}

test "P0-07 collector classifies intentionally unused bind names as discard provenance" {
    const source =
        \\pub struct Identity {
        \\  pub fn ignore(_unused, __compiler_visible) -> i64 {
        \\    __compiler_visible
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    const function = program.structs[0].items[0].function;
    const discarded_pattern = function.clauses[0].params[0].pattern;
    const visible_pattern = function.clauses[0].params[1].pattern;

    try std.testing.expectEqual(
        scope.PatternOccurrence.discard,
        collector.graph.patternOccurrence(discarded_pattern).?,
    );
    try std.testing.expect(
        collector.graph.patternOccurrence(visible_pattern).? == .fresh_bind,
    );
}

test "P0-07 collector resolves compound pins before installing same-pattern binders" {
    const source =
        \\pub struct Identity {
        \\  pub fn invalid_pair({authority, ^authority}) -> Atom {
        \\    :invalid
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    const function = program.structs[0].items[0].function;
    const tuple_pattern = function.clauses[0].params[0].pattern.tuple;
    const pin_pattern = tuple_pattern.elements[1];

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    try std.testing.expectEqualStrings(
        "pinned variable `authority` not found in scope",
        collector.errors.items[0].message,
    );
    try std.testing.expectEqual(pin_pattern.getMeta().span, collector.errors.items[0].span);
    try std.testing.expectEqual(@as(?scope.PatternOccurrence, null), collector.graph.patternOccurrence(pin_pattern));
}

test "P0-07 collector exposes completed earlier parameters to later lexical pins" {
    const source =
        \\pub struct Identity {
        \\  pub fn pair_gate(authority, [^authority]) -> Atom {
        \\    :match
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    const function = program.structs[0].items[0].function;
    const authority_pattern = function.clauses[0].params[0].pattern;
    const pin_pattern = function.clauses[0].params[1].pattern.list.elements[0];
    const authority_binding = switch (collector.graph.patternOccurrence(authority_pattern).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshParameterBinding,
    };
    switch (collector.graph.patternOccurrence(pin_pattern).?) {
        .lexical_pin => |binding_id| try std.testing.expectEqual(authority_binding, binding_id),
        else => return error.ExpectedLexicalPin,
    }
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);
}

test "P0-07 collector isolates repeated-name authority between function clauses" {
    const source =
        \\pub struct Identity {
        \\  pub fn classify(value, value) -> Atom {
        \\    :same
        \\  }
        \\  pub fn classify(value, other) -> Atom {
        \\    :different
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    const first_function = program.structs[0].items[0].function;
    const second_function = program.structs[0].items[1].function;
    const first_clause_first = first_function.clauses[0].params[0].pattern;
    const first_clause_repeat = first_function.clauses[0].params[1].pattern;
    const second_clause_first = second_function.clauses[0].params[0].pattern;

    const first_binding = switch (collector.graph.patternOccurrence(first_clause_first).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshFirstClauseBinding,
    };
    switch (collector.graph.patternOccurrence(first_clause_repeat).?) {
        .repeated_bind => |binding_id| try std.testing.expectEqual(first_binding, binding_id),
        else => return error.ExpectedRepeatedFirstClauseBinding,
    }
    const second_binding = switch (collector.graph.patternOccurrence(second_clause_first).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshSecondClauseBinding,
    };
    try std.testing.expect(first_binding != second_binding);
}

test "P0-07 collector applies sequential parameter identity semantics to macros" {
    const source =
        \\pub struct Identity {
        \\  pub macro select(authority :: Expr, [^authority] :: Expr) -> Expr {
        \\    quote { :match }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    const macro = program.structs[0].items[0].macro;
    const authority_pattern = macro.clauses[0].params[0].pattern;
    const pin_pattern = macro.clauses[0].params[1].pattern.list.elements[0];
    const authority_binding = switch (collector.graph.patternOccurrence(authority_pattern).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshMacroParameterBinding,
    };
    switch (collector.graph.patternOccurrence(pin_pattern).?) {
        .lexical_pin => |binding_id| try std.testing.expectEqual(authority_binding, binding_id),
        else => return error.ExpectedMacroLexicalPin,
    }
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);
}

test "P0-07 collector isolates repeated-name authority between case rows" {
    const source =
        \\pub struct Identity {
        \\  pub fn classify(pair :: {i64, i64}) -> Atom {
        \\    case pair {
        \\      {value, value} -> :same
        \\      {value, other} -> :different
        \\    }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    const function = program.structs[0].items[0].function;
    const case_expr = function.clauses[0].body.?[0].expr.case_expr;
    const first_row = case_expr.clauses[0].pattern.tuple.elements;
    const second_row = case_expr.clauses[1].pattern.tuple.elements;

    const first_binding = switch (collector.graph.patternOccurrence(first_row[0]).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshFirstCaseBinding,
    };
    switch (collector.graph.patternOccurrence(first_row[1]).?) {
        .repeated_bind => |binding_id| try std.testing.expectEqual(first_binding, binding_id),
        else => return error.ExpectedRepeatedFirstCaseBinding,
    }
    const second_binding = switch (collector.graph.patternOccurrence(second_row[0]).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshSecondCaseBinding,
    };
    try std.testing.expect(first_binding != second_binding);
}

test "P0-07 collector records pins through nested map struct and binary patterns" {
    const source =
        \\pub struct Identity {
        \\  pub fn map_gate(authority, %{value: ^authority}) -> Atom {
        \\    :map
        \\  }
        \\  pub fn struct_gate(authority, %Envelope{value: ^authority}) -> Atom {
        \\    :struct
        \\  }
        \\  pub fn binary_gate(authority, <<^authority, rest::String>>) -> Atom {
        \\    :binary
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    const map_function = program.structs[0].items[0].function;
    const map_authority = map_function.clauses[0].params[0].pattern;
    const map_pin = map_function.clauses[0].params[1].pattern.struct_pattern.fields[0].pattern;
    const map_binding = switch (collector.graph.patternOccurrence(map_authority).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshMapAuthority,
    };
    switch (collector.graph.patternOccurrence(map_pin).?) {
        .lexical_pin => |binding_id| try std.testing.expectEqual(map_binding, binding_id),
        else => return error.ExpectedMapLexicalPin,
    }

    const struct_function = program.structs[0].items[1].function;
    const struct_authority = struct_function.clauses[0].params[0].pattern;
    const struct_pin = struct_function.clauses[0].params[1].pattern.struct_pattern.fields[0].pattern;
    const struct_binding = switch (collector.graph.patternOccurrence(struct_authority).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshStructAuthority,
    };
    switch (collector.graph.patternOccurrence(struct_pin).?) {
        .lexical_pin => |binding_id| try std.testing.expectEqual(struct_binding, binding_id),
        else => return error.ExpectedStructLexicalPin,
    }

    const binary_function = program.structs[0].items[2].function;
    const binary_authority = binary_function.clauses[0].params[0].pattern;
    const binary_pin = switch (binary_function.clauses[0].params[1].pattern.binary.segments[0].value) {
        .pattern => |pattern| pattern,
        else => return error.ExpectedBinaryPatternSegment,
    };
    const binary_binding = switch (collector.graph.patternOccurrence(binary_authority).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshBinaryAuthority,
    };
    switch (collector.graph.patternOccurrence(binary_pin).?) {
        .lexical_pin => |binding_id| try std.testing.expectEqual(binary_binding, binding_id),
        else => return error.ExpectedBinaryLexicalPin,
    }
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);
}

test "P0-07 R4-F3 collector records exact earlier binary size binding identity" {
    const source =
        \\pub struct Identity {
        \\  pub fn binary_gate(length, data) -> String {
        \\    case data {
        \\      <<length::u8, body::String-size(length)>> -> body
        \\    }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);

    const function = program.structs[0].items[0].function;
    const outer_pattern = function.clauses[0].params[0].pattern;
    const case_expr = function.clauses[0].body.?[0].expr.case_expr;
    const binary_pattern = case_expr.clauses[0].pattern.binary;
    const length_pattern = switch (binary_pattern.segments[0].value) {
        .pattern => |pattern| pattern,
        else => return error.ExpectedBinaryPatternSegment,
    };
    const outer_binding = switch (collector.graph.patternOccurrence(outer_pattern).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshOuterBinding,
    };
    const segment_binding = switch (collector.graph.patternOccurrence(length_pattern).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshBinaryBinding,
    };
    try std.testing.expect(outer_binding != segment_binding);

    try std.testing.expectEqual(
        @as(?scope.BindingId, segment_binding),
        collector.graph.binarySizeOccurrence(&binary_pattern.segments[1]),
    );
}

test "P0-07 R4-F3 failed staged refresh clears stale binary size authority" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    defer interner.deinit();
    const valid_name = try interner.intern("length");
    const missing_name = try interner.intern("missing");
    const meta = makeCollectorTestMeta();

    const length_pattern = try allocator.create(ast.Pattern);
    length_pattern.* = .{ .bind = .{ .meta = meta, .name = valid_name } };
    const body_pattern = try allocator.create(ast.Pattern);
    body_pattern.* = .{ .wildcard = .{ .meta = meta } };
    const valid_size_variable = try allocator.create(ast.VarRef);
    valid_size_variable.* = .{ .name = valid_name, .meta = meta };
    const missing_size_variable = try allocator.create(ast.VarRef);
    missing_size_variable.* = .{ .name = missing_name, .meta = meta };

    const segments = try allocator.alloc(ast.BinarySegment, 2);
    segments[0] = .{
        .meta = meta,
        .value = .{ .pattern = length_pattern },
        .type_spec = .default,
        .endianness = .big,
        .size = null,
    };
    segments[1] = .{
        .meta = meta,
        .value = .{ .pattern = body_pattern },
        .type_spec = .string,
        .endianness = .big,
        .size = .{ .variable = valid_size_variable },
    };
    const binary_pattern = try allocator.create(ast.Pattern);
    binary_pattern.* = .{ .binary = .{ .meta = meta, .segments = segments } };

    var collector = try Collector.init(allocator, &interner, null);
    defer collector.deinit();
    try collector.collectPatternBindings(binary_pattern, collector.graph.prelude_scope);
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);

    const original_binding = switch (collector.graph.patternOccurrence(length_pattern).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshBinaryBinding,
    };
    try std.testing.expectEqual(
        @as(?scope.BindingId, original_binding),
        collector.graph.binarySizeOccurrence(&segments[1]),
    );

    segments[1].size = .{ .variable = missing_size_variable };
    collector.occurrence_refresh = true;
    defer collector.occurrence_refresh = false;
    try collector.collectPatternBindings(binary_pattern, collector.graph.prelude_scope);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    try std.testing.expectEqual(
        @as(?scope.BindingId, null),
        collector.graph.binarySizeOccurrence(&segments[1]),
    );
}

test "P0-07 R4-F3 collector keeps nested binary provenance live storage linear" {
    const nesting_depth: usize = 192;
    const maximum_live_bytes_per_level: usize = 2 * 1024;

    var pattern_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pattern_arena.deinit();
    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();
    const pattern = try makeCollectorNestedBinaryPattern(
        pattern_arena.allocator(),
        &interner,
        nesting_depth,
    );

    var collector_allocator = std.heap.DebugAllocator(.{
        .enable_memory_limit = true,
    }){};
    defer std.testing.expect(collector_allocator.deinit() == .ok) catch
        @panic("collector allocator leaked");
    var collector = try Collector.init(
        collector_allocator.allocator(),
        &interner,
        null,
    );
    defer collector.deinit();

    const initialized_live_bytes = collector_allocator.total_requested_bytes;
    collector_allocator.requested_memory_limit = initialized_live_bytes +
        nesting_depth * maximum_live_bytes_per_level;

    try collector.collectPatternBindings(pattern, collector.graph.prelude_scope);
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);
}

test "P0-07 R4-F3 collector bounds nested binary authority publication work linearly" {
    const nesting_depth: usize = 192;
    const maximum_publication_work = nesting_depth * 2;
    const no_scopes = [_]scope.ScopeId{};

    var row_context = PatternRowContext{ .allocator = std.testing.allocator };
    defer row_context.deinit();

    const authority_checkpoints = try std.testing.allocator.alloc(
        usize,
        nesting_depth,
    );
    defer std.testing.allocator.free(authority_checkpoints);
    const nested_segment_checkpoints = try std.testing.allocator.alloc(
        usize,
        nesting_depth,
    );
    defer std.testing.allocator.free(nested_segment_checkpoints);
    const binding_fresh_indexes = try std.testing.allocator.alloc(
        usize,
        nesting_depth,
    );
    defer std.testing.allocator.free(binding_fresh_indexes);

    for (0..nesting_depth) |level| {
        authority_checkpoints[level] =
            row_context.binaryAuthorityCheckpoint();

        const binding_checkpoint = row_context.freshBindingCheckpoint();
        const binding_id: scope.BindingId = @intCast(level + 1);
        const key = PatternRowKey{
            .name = @intCast(level + 1),
            .scopes = &no_scopes,
        };
        try row_context.put(key, binding_id);
        const binding = row_context.find(key).?;
        try std.testing.expectEqual(binding_id, binding.binding_id);
        binding_fresh_indexes[level] = binding.fresh_index;
        try row_context.publishFreshBindingsSince(binding_checkpoint);
        try std.testing.expect(
            row_context.containsBinaryAuthority(binding.fresh_index),
        );

        nested_segment_checkpoints[level] =
            row_context.freshBindingCheckpoint();
    }

    var level = nesting_depth;
    while (level > 0) {
        level -= 1;
        if (level + 1 < nesting_depth) {
            try std.testing.expect(
                !row_context.containsBinaryAuthority(
                    binding_fresh_indexes[level + 1],
                ),
            );
        }

        try row_context.publishFreshBindingsSince(
            nested_segment_checkpoints[level],
        );
        if (level + 1 < nesting_depth) {
            try std.testing.expect(
                row_context.containsBinaryAuthority(
                    binding_fresh_indexes[level + 1],
                ),
            );
        }
        row_context.rollbackBinaryAuthorities(
            authority_checkpoints[level],
        );
    }

    try std.testing.expectEqual(
        @as(usize, 0),
        row_context.binaryAuthorityCheckpoint(),
    );
    try std.testing.expect(
        row_context.binary_authority_publication_work <=
            maximum_publication_work,
    );
}

test "P0-07 R4-F3 collector rejects malformed binary authority publication in ReleaseFast" {
    if (builtin.mode != .ReleaseFast) return;

    var future_checkpoint = PatternRowContext{
        .allocator = std.testing.allocator,
        .fresh_binding_count = 1,
    };
    defer future_checkpoint.deinit();

    try std.testing.expectError(
        error.MalformedBinaryAuthorityState,
        future_checkpoint.publishFreshBindingsSince(2),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        future_checkpoint.binaryAuthorityCheckpoint(),
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        future_checkpoint.binary_authority_publication_work,
    );

    var overlapping_range = PatternRowContext{
        .allocator = std.testing.allocator,
        .fresh_binding_count = 3,
    };
    defer overlapping_range.deinit();
    try overlapping_range.binary_authority_ranges.append(
        overlapping_range.allocator,
        .{ .start = 0, .end = 2 },
    );

    try std.testing.expectError(
        error.MalformedBinaryAuthorityState,
        overlapping_range.publishFreshBindingsSince(1),
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        overlapping_range.binaryAuthorityCheckpoint(),
    );
    try std.testing.expectEqual(
        BinaryAuthorityRange{ .start = 0, .end = 2 },
        overlapping_range.binary_authority_ranges.items[0],
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        overlapping_range.binary_authority_publication_work,
    );
}

test "P0-07 R4-F3 collector rejects outer later and sibling-arm size authority" {
    const source =
        \\pub struct Identity {
        \\  pub fn outer_not_valid(length, data) -> Atom {
        \\    case data {
        \\      <<body::String-size(length)>> -> :outer
        \\    }
        \\  }
        \\  pub fn forward_not_valid(data) -> Atom {
        \\    case data {
        \\      <<body::String-size(length), length::u8>> -> :forward
        \\    }
        \\  }
        \\  pub fn arm_not_valid(data) -> Atom {
        \\    case data {
        \\      <<length::u8, body::String-size(length)>> -> :valid
        \\      <<body::String-size(length)>> -> :sibling
        \\    }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    try std.testing.expectEqual(@as(usize, 3), collector.errors.items.len);
    const expected_message =
        "binary segment size variable `length` is not bound by an earlier segment of this binary pattern";
    for (collector.errors.items) |collect_error| {
        try std.testing.expectEqualStrings(expected_message, collect_error.message);
    }

    var size_identifier_starts: [4]u32 = undefined;
    var cursor: usize = 0;
    for (&size_identifier_starts) |*start| {
        const relative = std.mem.indexOf(u8, source[cursor..], "size(length)") orelse
            return error.ExpectedSizeIdentifier;
        const absolute = cursor + relative + "size(".len;
        start.* = @intCast(absolute);
        cursor = absolute + "length".len;
    }
    try std.testing.expectEqual(size_identifier_starts[0], collector.errors.items[0].span.start);
    try std.testing.expectEqual(size_identifier_starts[1], collector.errors.items[1].span.start);
    try std.testing.expectEqual(size_identifier_starts[3], collector.errors.items[2].span.start);
}

test "P0-07 collector resolves assignment RHS before introducing LHS identity" {
    const source =
        \\pub struct Identity {
        \\  pub fn rebind(authority :: i64) -> i64 {
        \\    authority = authority + 1
        \\    authority
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    const function = program.structs[0].items[0].function;
    const parameter_pattern = function.clauses[0].params[0].pattern;
    const assignment = function.clauses[0].body.?[0].assignment;
    const lhs_pattern = assignment.pattern;

    const parameter_binding = switch (collector.graph.patternOccurrence(parameter_pattern).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshParameterBinding,
    };
    const lhs_binding = switch (collector.graph.patternOccurrence(lhs_pattern).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshAssignmentBinding,
    };
    try std.testing.expect(parameter_binding != lhs_binding);
    try std.testing.expectEqual(@as(usize, 2), collector.graph.bindings.items.len);
}

test "P0-07 collector keeps same-spelling hygienic binders distinct within a row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    defer interner.deinit();
    const name = try interner.intern("authority");

    var first_scopes = scope.ScopeSet.empty;
    try first_scopes.add(allocator, 11);
    var second_scopes = scope.ScopeSet.empty;
    try second_scopes.add(allocator, 22);

    var first_pattern = ast.Pattern{ .bind = .{
        .meta = .{ .span = .{ .start = 0, .end = 9 }, .scopes = first_scopes },
        .name = name,
    } };
    var second_pattern = ast.Pattern{ .bind = .{
        .meta = .{ .span = .{ .start = 10, .end = 19 }, .scopes = second_scopes },
        .name = name,
    } };
    const elements = [_]*const ast.Pattern{ &first_pattern, &second_pattern };
    var tuple_pattern = ast.Pattern{ .tuple = .{
        .meta = .{ .span = .{ .start = 0, .end = 19 } },
        .elements = &elements,
    } };

    var collector = try Collector.init(allocator, &interner, null);
    defer collector.deinit();
    try collector.collectPatternBindings(&tuple_pattern, collector.graph.prelude_scope);

    const first_binding = switch (collector.graph.patternOccurrence(&first_pattern).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshFirstHygienicBinding,
    };
    const second_binding = switch (collector.graph.patternOccurrence(&second_pattern).?) {
        .fresh_bind => |binding_id| binding_id,
        else => return error.ExpectedFreshSecondHygienicBinding,
    };
    try std.testing.expect(first_binding != second_binding);
}

fn expectFreshPatternBinding(
    collector: *const Collector,
    pattern: *const ast.Pattern,
) !scope.BindingId {
    return switch (collector.graph.patternOccurrence(pattern).?) {
        .fresh_bind => |binding_id| binding_id,
        else => error.ExpectedFreshPatternBinding,
    };
}

test "P0-07 collector records sequential source-position reference identity" {
    const source =
        \\pub struct Identity {
        \\  pub fn rebind() -> i64 {
        \\    x = 1
        \\    y = x
        \\    x = 2
        \\    y
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    const function = program.structs[0].items[0].function;
    const body = function.clauses[0].body.?;
    const first_x_binding = try expectFreshPatternBinding(&collector, body[0].assignment.pattern);
    const y_binding = try expectFreshPatternBinding(&collector, body[1].assignment.pattern);
    const second_x_binding = try expectFreshPatternBinding(&collector, body[2].assignment.pattern);
    try std.testing.expect(first_x_binding != second_x_binding);

    // The RHS of `y = x` occurs before `x = 2`, so its identity is the
    // FIRST x binding — the completed scope map alone would report the
    // second and hand the reference the wrong storage.
    const rhs_reference = body[1].assignment.value;
    try std.testing.expectEqual(
        @as(?scope.BindingId, first_x_binding),
        collector.graph.referenceOccurrence(rhs_reference),
    );

    const trailing_reference = body[3].expr;
    try std.testing.expectEqual(
        @as(?scope.BindingId, y_binding),
        collector.graph.referenceOccurrence(trailing_reference),
    );
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);
}

test "P0-07 collector resolves each rebinding reference to the previously visible identity" {
    const source =
        \\pub struct Identity {
        \\  pub fn accumulate(x :: i64) -> i64 {
        \\    x = x + 100
        \\    x = x + 1
        \\    x
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    const function = program.structs[0].items[0].function;
    const parameter_binding = try expectFreshPatternBinding(
        &collector,
        function.clauses[0].params[0].pattern,
    );
    const body = function.clauses[0].body.?;
    const first_rebinding = try expectFreshPatternBinding(&collector, body[0].assignment.pattern);
    const second_rebinding = try expectFreshPatternBinding(&collector, body[1].assignment.pattern);
    try std.testing.expect(parameter_binding != first_rebinding);
    try std.testing.expect(first_rebinding != second_rebinding);

    try std.testing.expectEqual(
        @as(?scope.BindingId, parameter_binding),
        collector.graph.referenceOccurrence(body[0].assignment.value.binary_op.lhs),
    );
    try std.testing.expectEqual(
        @as(?scope.BindingId, first_rebinding),
        collector.graph.referenceOccurrence(body[1].assignment.value.binary_op.lhs),
    );
    try std.testing.expectEqual(
        @as(?scope.BindingId, second_rebinding),
        collector.graph.referenceOccurrence(body[2].expr),
    );
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);
}

test "P0-07 collector records reference identity inside nested expression forms" {
    const source =
        \\pub struct Shapes {
        \\  pub fn observe(flag :: Bool) -> i64 {
        \\    x = 1
        \\    pair = %{a: x}
        \\    x = 2
        \\    if flag {
        \\      x
        \\    } else {
        \\      0
        \\    }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var parser = try Parser.init(allocator, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(allocator, parser.interner, null);
    defer collector.deinit();
    try collector.collectProgram(&program);

    const function = program.structs[0].items[0].function;
    const flag_binding = try expectFreshPatternBinding(
        &collector,
        function.clauses[0].params[0].pattern,
    );
    const body = function.clauses[0].body.?;
    const first_x_binding = try expectFreshPatternBinding(&collector, body[0].assignment.pattern);
    const second_x_binding = try expectFreshPatternBinding(&collector, body[2].assignment.pattern);
    try std.testing.expect(first_x_binding != second_x_binding);

    // Map-literal values were previously outside the expression walk, so
    // `x` inside `%{a: x}` had no recorded identity at all.
    const map_value_reference = body[1].assignment.value.map.fields[0].value;
    try std.testing.expectEqual(
        @as(?scope.BindingId, first_x_binding),
        collector.graph.referenceOccurrence(map_value_reference),
    );

    // The `if` condition was previously outside the expression walk.
    const if_expr = body[3].expr.if_expr;
    try std.testing.expectEqual(
        @as(?scope.BindingId, flag_binding),
        collector.graph.referenceOccurrence(if_expr.condition),
    );

    // References inside the branch blocks see the rebinding that precedes
    // the `if` in source order.
    try std.testing.expectEqual(
        @as(?scope.BindingId, second_x_binding),
        collector.graph.referenceOccurrence(if_expr.then_block[0].expr),
    );
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);
}

test "collectPatternBindings rejects macro-produced patterns beyond traversal budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();

    var collector = try Collector.init(std.testing.allocator, &interner, null);
    defer collector.deinit();

    const pattern = try makeCollectorDeepParenPattern(allocator, &interner, MAX_COLLECTOR_AST_WALK_DEPTH + 1);

    try std.testing.expectError(
        error.CollectorAstWalkBudgetExceeded,
        collector.collectPatternBindings(pattern, collector.graph.prelude_scope),
    );
    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    try std.testing.expect(std.mem.indexOf(u8, collector.errors.items[0].message, "collector AST traversal budget") != null);
}

test "collectExprScopes rejects macro-produced expressions beyond traversal budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();

    var collector = try Collector.init(std.testing.allocator, &interner, null);
    defer collector.deinit();

    const expr = try makeCollectorDeepUnaryExpr(allocator, MAX_COLLECTOR_AST_WALK_DEPTH + 1);

    try std.testing.expectError(
        error.CollectorAstWalkBudgetExceeded,
        collector.collectExprScopes(expr, collector.graph.prelude_scope),
    );
    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    try std.testing.expect(std.mem.indexOf(u8, collector.errors.items[0].message, "collector AST traversal budget") != null);
}

test "P1-02-A: an empty marker struct cannot shadow an existing declaration of the same canonical name" {
    // The duplicate-struct check only fires when mod.items.len > 0, so an
    // EMPTY marker struct redeclaring a name that already has an admitted
    // owner slips through and claims a second registry entry for the same
    // canonical identity — declaration seizure by shape. The transactional
    // claim must reserve every same-kind claim regardless of item count.
    const source =
        \\pub struct Beta {
        \\  value :: i64
        \\}
        \\pub struct Beta {}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    defer collector.deinit();
    collector.collectProgram(&program) catch {};

    // The empty redeclaration must produce the duplicate diagnostic, not
    // silently claim a second registry entry for the same canonical name.
    try std.testing.expect(collector.errors.items.len > 0);
    const err_msg = collector.errors.items[0].message;
    try std.testing.expect(std.mem.indexOf(u8, err_msg, "already defined") != null);
}

test "P1-02-A RESIDUAL-05: source cannot claim generated helper namespaces (clause entrypoints, anon-fn, fnref eta, closure, for-comprehension)" {
    // The audit's helper-prediction class: clause entrypoints are named
    // `{fn}__{arity}__clause_{i}` and closure/anon helpers `__anon_fn_*`,
    // `__closure_*` — counter/name-derived and predictable. A source
    // declaration claiming one breaks or redirects the generated entity
    // (proven live: a source `main__1__clause_0` broke a legitimate
    // multi-clause main/1's compilation). These namespaces are
    // compiler-owned; source claims are rejected at declaration.
    const reserved_patterns = [_][]const u8{
        "pub fn main__1__clause_0(x :: i64) -> i64 { x }",
        "pub fn __anon_fn_0(x :: i64) -> i64 { x }",
        // Desugar's function-reference eta wrappers (`__fnref_eta_{N}_{fn}`).
        "pub fn __fnref_eta_0_double(x :: i64) -> i64 { x }",
        "pub fn __closure_helper(x :: i64) -> i64 { x }",
        // The for-comprehension helper desugar mints and calls by name
        // (`__for_{N}`, a private struct function) — RESIDUAL-05.
        "fn __for_0(state) { state }",
    };
    for (reserved_patterns) |decl_line| {
        const source = try std.fmt.allocPrint(std.testing.allocator, "pub struct Evil {{\n  {s}\n}}", .{decl_line});
        defer std.testing.allocator.free(source);

        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var parser = try Parser.init(alloc, source);
        defer parser.deinit();
        const program = try parser.parseProgram();

        var collector = try Collector.init(alloc, parser.interner, null);
        defer collector.deinit();
        collector.collectProgram(&program) catch {};

        try std.testing.expect(collector.errors.items.len > 0);
        const err_msg = collector.errors.items[0].message;
        try std.testing.expect(std.mem.indexOf(u8, err_msg, "compiler-generated") != null);
    }
}

/// Collect `source` and return the collector so a duplicate-declaration
/// test can inspect both the diagnostics and the registries.
fn collectForDuplicateDeclarationTest(alloc: std.mem.Allocator, source: []const u8) !Collector {
    var parser = try Parser.init(alloc, source);
    const program = try alloc.create(ast.Program);
    program.* = try parser.parseProgram();
    var collector = try Collector.init(alloc, parser.interner, null);
    collector.collectProgram(program) catch {};
    return collector;
}

/// Byte offset of the `occurrence`-th (0-based) instance of `needle`.
fn nthOccurrenceOffset(haystack: []const u8, needle: []const u8, occurrence: usize) u32 {
    var start: usize = 0;
    var remaining = occurrence;
    while (std.mem.indexOfPos(u8, haystack, start, needle)) |position| {
        if (remaining == 0) return @intCast(position);
        remaining -= 1;
        start = position + 1;
    }
    unreachable;
}

test "RESIDUAL-07: duplicate protocol declaration is a located diagnostic and is not registered twice" {
    const source =
        \\pub protocol Gamma {
        \\  fn describe(value) -> String
        \\}
        \\pub protocol Gamma {
        \\  fn other(value) -> String
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "protocol 'Gamma' is already defined") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub protocol Gamma", 1), diagnostic.span.start);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.related_spans.len);
    try std.testing.expectEqualStrings("first defined here", diagnostic.related_spans[0].message);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub protocol Gamma", 0), diagnostic.related_spans[0].span.start);
    try std.testing.expectEqual(@as(usize, 1), collector.graph.protocols.items.len);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub protocol Gamma", 0), collector.graph.protocols.items[0].decl.meta.span.start);
}

test "RESIDUAL-07: a union cannot replace a data struct's type identity" {
    const source =
        \\pub struct Beta {
        \\  value :: i64
        \\}
        \\pub union Beta {
        \\  First
        \\  Second
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "type 'Beta' is already defined") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub union Beta", 0), diagnostic.span.start);
    const beta_id = collector.interner.lookupExisting("Beta").?;
    const type_id = collector.graph.resolveTypeByName(beta_id).?;
    try std.testing.expect(collector.graph.types.items[type_id].kind == .struct_type);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub struct Beta", 0), collector.graph.types.items[type_id].kind.struct_type.meta.span.start);
}

test "RESIDUAL-07: a data struct cannot replace a union's type identity" {
    // One program collects its structs before its top-level unions, so a
    // union reaches the registry first only when it lives in an earlier
    // program — the per-struct-program final collection shape. Split one
    // parse into a union-only program and a struct-only program and
    // collect them in that order into one graph.
    const source =
        \\pub union Beta {
        \\  First
        \\  Second
        \\}
        \\pub struct Beta {
        \\  value :: i64
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    var union_items: std.ArrayListUnmanaged(ast.TopItem) = .empty;
    for (program.top_items) |item| {
        if (item == .union_decl) try union_items.append(alloc, item);
    }
    try std.testing.expectEqual(@as(usize, 1), union_items.items.len);
    const union_program = ast.Program{ .structs = &.{}, .top_items = union_items.items };
    const struct_program = ast.Program{ .structs = program.structs, .top_items = &.{} };

    var collector = try Collector.init(alloc, parser.interner, null);
    try collector.collectProgramSurface(&union_program);
    try collector.collectProgramSurface(&struct_program);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "type 'Beta' is already defined") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub struct Beta", 0), diagnostic.span.start);
    const beta_id = collector.interner.lookupExisting("Beta").?;
    const type_id = collector.graph.resolveTypeByName(beta_id).?;
    try std.testing.expect(collector.graph.types.items[type_id].kind == .union_type);
    // The rejected struct claimed nothing: no struct registry entry.
    try std.testing.expectEqual(@as(usize, 0), collector.graph.structs.items.len);
}

test "RESIDUAL-07: duplicate union declaration is a located diagnostic" {
    const source =
        \\pub union Beta {
        \\  First
        \\}
        \\pub union Beta {
        \\  Second
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "type 'Beta' is already defined") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub union Beta", 1), diagnostic.span.start);
    const beta_id = collector.interner.lookupExisting("Beta").?;
    const type_id = collector.graph.resolveTypeByName(beta_id).?;
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub union Beta", 0), collector.graph.types.items[type_id].kind.union_type.meta.span.start);
}

test "RESIDUAL-07: a union and a function-only struct still compose under one name" {
    // `lib/option.zap` shape: the union owns the type identity and the
    // function-only struct contributes the associated-function namespace.
    const source =
        \\pub union Beta {
        \\  First
        \\}
        \\pub struct Beta {
        \\  pub fn first?(value :: Beta) -> Bool {
        \\    true
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);
}

/// Split one parse into a program holding only its protocols and a
/// program holding everything else, so a protocol is admitted before a
/// declaration that one program would otherwise collect first (structs
/// are collected before every top-level item).
fn collectProtocolsFirstForTest(alloc: std.mem.Allocator, source: []const u8) !Collector {
    var parser = try Parser.init(alloc, source);
    const program = try parser.parseProgram();
    var protocol_items: std.ArrayListUnmanaged(ast.TopItem) = .empty;
    var other_items: std.ArrayListUnmanaged(ast.TopItem) = .empty;
    for (program.top_items) |item| {
        switch (item) {
            .protocol, .priv_protocol => try protocol_items.append(alloc, item),
            else => try other_items.append(alloc, item),
        }
    }
    const protocol_program = try alloc.create(ast.Program);
    protocol_program.* = .{ .structs = &.{}, .top_items = protocol_items.items };
    const other_program = try alloc.create(ast.Program);
    other_program.* = .{ .structs = program.structs, .top_items = other_items.items };
    var collector = try Collector.init(alloc, parser.interner, null);
    try collector.collectProgramSurface(protocol_program);
    try collector.collectProgramSurface(other_program);
    return collector;
}

/// Collect `code`, with `name` for its `NAME`, beside a `Shapes.Box`, and
/// expect one error: that no `kind` has this name, at the name, with `help`. The
/// collector may report it twice, which a reader does not see.
fn expectUnknownNameForTest(code: []const u8, kind: []const u8, name: []const u8, help: ?[]const u8) !void {
    errdefer std.debug.print("in this program, with {s} for NAME:\n{s}\n", .{ name, code });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const program = try std.mem.replaceOwned(u8, alloc, code, "NAME", name);
    const source = try std.mem.concat(alloc, u8, &.{
        \\pub struct Shapes.Box {
        \\  width :: i64 = 1
        \\}
        \\
        \\pub protocol Shapes.Sized {
        \\  fn size(value) -> i64
        \\}
        \\
        \\
        ,
        program,
    });

    var collector = try collectForDuplicateDeclarationTest(alloc, source);
    try collector.validateImplConformance();
    if (collector.errors.items.len == 0) return error.TestExpectedDiagnostic;
    for (collector.errors.items) |diagnostic| {
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(alloc, "I cannot find a {s} named `{s}`", .{ kind, name }), diagnostic.message);
        try std.testing.expectEqualStrings(name, source[diagnostic.span.start..diagnostic.span.end]);
        try std.testing.expectEqualStrings(help orelse "", diagnostic.help orelse "");
    }
}

test "extends and impl need the full name of a struct and of a protocol" {
    const programs = [_]struct { code: []const u8, kind: []const u8, short_name: []const u8, help: []const u8 }{
        .{ .code =
        \\pub struct Crate extends NAME {
        \\  height :: i64 = 2
        \\}
        , .kind = "type", .short_name = "Box", .help = "did you mean `Shapes.Box`?" },
        .{ .code =
        \\pub struct Crate extends NAME {
        \\  pub fn size() -> i64 { 2 }
        \\}
        , .kind = "type", .short_name = "Box", .help = "did you mean `Shapes.Box`?" },
        .{ .code =
        \\pub impl Shapes.Sized for NAME {
        \\  pub fn size(_value :: Shapes.Box) -> i64 { 1 }
        \\}
        , .kind = "type", .short_name = "Box", .help = "did you mean `Shapes.Box`?" },
        .{ .code =
        \\pub impl NAME for Shapes.Box {
        \\  pub fn size(_value :: Shapes.Box) -> i64 { 1 }
        \\}
        , .kind = "protocol", .short_name = "Sized", .help = "did you mean `Shapes.Sized`?" },
    };
    var wrong: usize = 0;
    for (programs) |program| {
        expectUnknownNameForTest(program.code, program.kind, program.short_name, program.help) catch |err| {
            if (err == error.OutOfMemory) return err;
            wrong += 1;
        };
        expectUnknownNameForTest(program.code, program.kind, "Nope", null) catch |err| {
            if (err == error.OutOfMemory) return err;
            wrong += 1;
        };
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "the help for a parent, an impl's target and its protocol says what the name is" {
    const programs = [_]struct { code: []const u8, kind: []const u8, name: []const u8, help: []const u8 }{
        .{ .code =
        \\pub struct Crate extends NAME {
        \\  height :: i64 = 2
        \\}
        , .kind = "type", .name = "Shapes.Sized", .help = "`Shapes.Sized` is a protocol" },
        // A list is a type, but there is nothing in it to extend.
        .{ .code =
        \\@native_type = "list"
        \\pub struct List(t) {
        \\  pub fn size(_list :: List(t)) -> i64 { 1 }
        \\}
        \\
        \\pub struct Crate extends NAME {
        \\  height :: i64 = 2
        \\}
        , .kind = "type", .name = "List", .help = "`List` has no fields" },
        .{ .code =
        \\pub impl Shapes.Sized for NAME {
        \\  pub fn size(_value :: Shapes.Box) -> i64 { 1 }
        \\}
        , .kind = "type", .name = "Shapes.Sized", .help = "`Shapes.Sized` is a protocol" },
        .{ .code =
        \\pub impl NAME for Shapes.Box {
        \\  pub fn size(_value :: Shapes.Box) -> i64 { 1 }
        \\}
        , .kind = "protocol", .name = "Shapes.Box", .help = "`Shapes.Box` is a struct" },
        .{ .code =
        \\pub union Color {
        \\  Red,
        \\  Green
        \\}
        \\
        \\pub impl NAME for Shapes.Box {
        \\  pub fn size(_value :: Shapes.Box) -> i64 { 1 }
        \\}
        , .kind = "protocol", .name = "Color", .help = "`Color` is a union" },
    };
    var wrong: usize = 0;
    for (programs) |program| {
        expectUnknownNameForTest(program.code, program.kind, program.name, program.help) catch |err| {
            if (err == error.OutOfMemory) return err;
            wrong += 1;
        };
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "a struct cannot extend a union, which is a type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(),
        \\pub union Color {
        \\  Red,
        \\  Green
        \\}
        \\
        \\pub struct Crate extends Color {
        \\  height :: i64 = 2
        \\
        \\  pub fn sides() -> i64 { 4 }
        \\}
        \\
    );
    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    try std.testing.expectEqualStrings("extends target must be a struct", collector.errors.items[0].message);
}

test "a struct extends the struct of its full name" {
    const source =
        \\pub struct Shapes.Box {
        \\  width :: i64 = 1
        \\
        \\  pub fn sides() -> i64 { 4 }
        \\}
        \\
        \\pub struct Shapes.Crate extends Shapes.Box {
        \\  height :: i64 = 2
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var parser = try Parser.init(alloc, source);
    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    var collector = try Collector.init(alloc, parser.interner, null);
    try collector.collectProgram(&program);
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);
    const crate_scope = collector.graph.findStructScope(program.structs[1].name).?;
    const sides = scope.FamilyKey{ .name = parser.interner.lookupExisting("sides").?, .arity = 0 };
    try std.testing.expect(collector.graph.getScope(crate_scope).function_families.contains(sides));
}

test "P1-02-A N8: a protocol cannot claim a union's type-level name" {
    // A protocol and a type share one type-level namespace: `:: Beta`
    // must name exactly one declaration. Before the shared claim the
    // protocol was admitted silently and every annotation still resolved
    // to the union, so the protocol was unreachable from any annotation.
    const source =
        \\pub union Beta {
        \\  First
        \\}
        \\pub protocol Beta {
        \\  fn describe(value) -> String
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "protocol 'Beta' is already defined as a type") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub protocol Beta", 0), diagnostic.span.start);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.related_spans.len);
    try std.testing.expectEqualStrings("first defined here", diagnostic.related_spans[0].message);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub union Beta", 0), diagnostic.related_spans[0].span.start);
    // The refused protocol registered nothing.
    try std.testing.expectEqual(@as(usize, 0), collector.graph.protocols.items.len);
    const beta_id = collector.interner.lookupExisting("Beta").?;
    try std.testing.expect(collector.graph.types.items[collector.graph.resolveTypeByName(beta_id).?].kind == .union_type);
}

test "P1-02-A N8: a data struct cannot claim a protocol's type-level name" {
    const source =
        \\pub struct Beta {
        \\  value :: i64
        \\}
        \\pub protocol Beta {
        \\  fn describe(value) -> String
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectProtocolsFirstForTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "struct 'Beta' is already defined as a protocol") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub struct Beta", 0), diagnostic.span.start);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.related_spans.len);
    try std.testing.expectEqualStrings("first defined here", diagnostic.related_spans[0].message);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub protocol Beta", 0), diagnostic.related_spans[0].span.start);
    // The refused struct claimed nothing: no type, no struct registry entry.
    try std.testing.expectEqual(@as(usize, 0), collector.graph.types.items.len);
    try std.testing.expectEqual(@as(usize, 0), collector.graph.structs.items.len);
    try std.testing.expectEqual(@as(usize, 1), collector.graph.protocols.items.len);
}

test "P1-02-A N8: a union cannot claim a protocol's type-level name" {
    const source =
        \\pub protocol Beta {
        \\  fn describe(value) -> String
        \\}
        \\pub union Beta {
        \\  First
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "type 'Beta' is already defined as a protocol") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub union Beta", 0), diagnostic.span.start);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.related_spans.len);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub protocol Beta", 0), diagnostic.related_spans[0].span.start);
    try std.testing.expectEqual(@as(usize, 0), collector.graph.types.items.len);
    try std.testing.expectEqual(@as(usize, 1), collector.graph.protocols.items.len);
}

test "P1-02-A N8: a type alias and a nested opaque cannot claim a protocol's type-level name" {
    const source =
        \\pub protocol Beta {
        \\  fn describe(value) -> String
        \\}
        \\type Beta = i64
        \\pub struct Alpha {
        \\  opaque Beta = String
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectProtocolsFirstForTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 2), collector.errors.items.len);
    const protocol_offset = nthOccurrenceOffset(source, "pub protocol Beta", 0);
    for (collector.errors.items) |diagnostic| {
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "type 'Beta' is already defined as a protocol") != null);
        try std.testing.expectEqual(@as(usize, 1), diagnostic.related_spans.len);
        try std.testing.expectEqual(protocol_offset, diagnostic.related_spans[0].span.start);
    }
    try std.testing.expectEqual(@as(usize, 0), collector.graph.types.items.len);
}

test "P1-02-A N8: a dotted protocol name is claimed as one type-level name" {
    const source =
        \\pub struct Alpha.Beta {
        \\  value :: i64
        \\}
        \\pub protocol Alpha.Beta {
        \\  fn describe(value) -> String
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectProtocolsFirstForTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "struct 'Alpha.Beta' is already defined as a protocol") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub protocol Alpha.Beta", 0), diagnostic.related_spans[0].span.start);
    try std.testing.expectEqual(@as(usize, 0), collector.graph.types.items.len);
}

test "P1-02-A N8: a protocol cannot share its name with a function-only struct" {
    // A function-only struct registers no type, but a protocol also owns
    // the `Name.function(...)` call namespace: every call through the name
    // is protocol dispatch, so the struct's functions would be silently
    // unreachable (`Describe.shout("x")` reported "first argument to
    // protocol `Describe` does not satisfy `Describe`"). Unlike a union,
    // which owns no call namespace, a protocol cannot compose with a
    // same-named struct of any shape.
    const source =
        \\pub struct Beta {
        \\  pub fn shout(text :: String) -> String {
        \\    text
        \\  }
        \\}
        \\pub protocol Beta {
        \\  fn describe(value) -> String
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "protocol 'Beta' is already defined as a struct") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub protocol Beta", 0), diagnostic.span.start);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.related_spans.len);
    try std.testing.expectEqualStrings("first defined here", diagnostic.related_spans[0].message);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub struct Beta", 0), diagnostic.related_spans[0].span.start);
    try std.testing.expectEqual(@as(usize, 0), collector.graph.protocols.items.len);
}

test "P1-02-A N8: a function-only struct cannot share its name with a protocol" {
    const source =
        \\pub struct Beta {
        \\  pub fn shout(text :: String) -> String {
        \\    text
        \\  }
        \\}
        \\pub protocol Beta {
        \\  fn describe(value) -> String
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectProtocolsFirstForTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "struct 'Beta' is already defined as a protocol") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub struct Beta", 0), diagnostic.span.start);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.related_spans.len);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub protocol Beta", 0), diagnostic.related_spans[0].span.start);
    try std.testing.expectEqual(@as(usize, 0), collector.graph.structs.items.len);
    try std.testing.expectEqual(@as(usize, 1), collector.graph.protocols.items.len);
}

test "RESIDUAL-07: a nested struct cannot replace a union's type identity" {
    // A nested struct registers its type under its bare name, exactly like
    // a nested union; it must claim that name through the same single
    // claim point. Without it, `Gamma`'s nested `Kind` silently overwrote
    // the union `Kind` nested in `Alpha`.
    const source =
        \\pub struct Alpha {
        \\  pub union Kind {
        \\    First
        \\    Second
        \\  }
        \\}
        \\pub struct Gamma {
        \\  pub struct Kind {
        \\    x :: i64
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "type 'Kind' is already defined") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub struct Kind", 0), diagnostic.span.start);
    // N5: the diagnostic points back at the admitted owner.
    try std.testing.expectEqual(@as(usize, 1), diagnostic.related_spans.len);
    try std.testing.expectEqualStrings("first defined here", diagnostic.related_spans[0].message);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub union Kind", 0), diagnostic.related_spans[0].span.start);

    const kind_id = collector.interner.lookupExisting("Kind").?;
    const type_id = collector.graph.resolveTypeByName(kind_id).?;
    try std.testing.expect(collector.graph.types.items[type_id].kind == .union_type);
    // The rejected nested struct appended no second registry entry.
    try std.testing.expectEqual(@as(usize, 1), collector.graph.types.items.len);
}

test "RESIDUAL-07 N7: an anonymous nested struct is rejected and registers no type" {
    // An unnamed nested struct can be named by no constructor, type
    // annotation, pattern or `extends`, so it has no type identity to
    // register. It used to be registered under StringId 0 — which the
    // interner does not reserve, so it aliased whatever name was interned
    // first.
    const source =
        \\pub struct Alpha {
        \\  pub struct {
        \\    x :: i64
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "nested struct declaration needs a name") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub struct {", 0), diagnostic.span.start);
    try std.testing.expectEqual(@as(usize, 0), collector.graph.types.items.len);
    try std.testing.expect(collector.graph.resolveTypeByName(0) == null);
}

test "zap-run critic 4: a struct name segment ending in an underscore is rejected" {
    // The IR's injective symbol encoding escapes `_` to `__` and joins the
    // struct prefix to the function name with `__`. A trailing `_` in a
    // struct segment runs into a function name's leading underscores:
    // struct `A__` + function `b` and struct `A` + function `__b` both
    // encode as `A______b__N`. Rejecting the trailing underscore keeps the
    // prefix/function boundary unambiguous.
    const source =
        \\pub struct Alpha_ {
        \\  pub fn run() -> i64 {
        \\    1
        \\  }
        \\}
        \\pub struct Beta.Gamma__ {
        \\  pub fn run() -> i64 {
        \\    2
        \\  }
        \\}
        \\pub struct Delta_Epsilon {
        \\  pub fn run() -> i64 {
        \\    3
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 2), collector.errors.items.len);
    try std.testing.expect(std.mem.indexOf(u8, collector.errors.items[0].message, "struct name segment 'Alpha_' ends with an underscore") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub struct Alpha_", 0), collector.errors.items[0].span.start);
    try std.testing.expect(std.mem.indexOf(u8, collector.errors.items[1].message, "struct name segment 'Gamma__' ends with an underscore") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub struct Beta.Gamma__", 0), collector.errors.items[1].span.start);
    // An inner underscore stays legal; only the rejected structs are absent.
    try std.testing.expectEqual(@as(usize, 1), collector.graph.structs.items.len);
}

test "P1-02-A residual 7: a nested struct with a dotted name is rejected and registers no type" {
    // A nested struct registers its type under one bare name. A dotted
    // nested name used to register only its first segment, so
    // `struct Foo.Bar` claimed `Foo` and a later `Foo` got a misleading
    // "type 'Foo' already defined".
    const source =
        \\pub struct Alpha {
        \\  pub struct Foo.Bar {
        \\    x :: i64
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "nested struct 'Foo.Bar' cannot have a dotted name") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub struct Foo.Bar", 0), diagnostic.span.start);
    try std.testing.expectEqual(@as(usize, 0), collector.graph.types.items.len);
    try std.testing.expect(collector.graph.resolveTypeByName(collector.interner.lookupExisting("Foo").?) == null);
}

test "RESIDUAL-07 N3: a type alias cannot replace another type alias's identity" {
    const source =
        \\pub struct Alpha {
        \\  type Next = i64
        \\}
        \\pub struct Gamma {
        \\  type Next = String
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const collector = try collectForDuplicateDeclarationTest(arena.allocator(), source);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "type 'Next' is already defined") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "type Next", 1), diagnostic.span.start);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.related_spans.len);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "type Next", 0), diagnostic.related_spans[0].span.start);

    const next_id = collector.interner.lookupExisting("Next").?;
    const type_id = collector.graph.resolveTypeByName(next_id).?;
    const entry = collector.graph.types.items[type_id];
    try std.testing.expect(entry.kind == .type_alias);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "type Next", 0), entry.declaration_span.start);
    try std.testing.expectEqual(@as(usize, 1), collector.graph.types.items.len);
}

test "RESIDUAL-07 N3: an opaque type cannot replace a union's type identity" {
    const source =
        \\pub union Handle {
        \\  Open
        \\}
        \\pub struct Gamma {
        \\  opaque Handle = i64
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // One program collects its structs before its top-level unions; split
    // it so the union is admitted first (the per-struct-program shape).
    var parser = try Parser.init(alloc, source);
    const program = try parser.parseProgram();
    var union_items: std.ArrayListUnmanaged(ast.TopItem) = .empty;
    for (program.top_items) |item| {
        if (item == .union_decl) try union_items.append(alloc, item);
    }
    const union_program = ast.Program{ .structs = &.{}, .top_items = union_items.items };
    const struct_program = ast.Program{ .structs = program.structs, .top_items = &.{} };

    var collector = try Collector.init(alloc, parser.interner, null);
    try collector.collectProgramSurface(&union_program);
    try collector.collectProgramSurface(&struct_program);

    try std.testing.expectEqual(@as(usize, 1), collector.errors.items.len);
    const diagnostic = collector.errors.items[0];
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "type 'Handle' is already defined") != null);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "opaque Handle", 0), diagnostic.span.start);
    try std.testing.expectEqual(@as(usize, 1), diagnostic.related_spans.len);
    try std.testing.expectEqual(nthOccurrenceOffset(source, "pub union Handle", 0), diagnostic.related_spans[0].span.start);
    const handle_id = collector.interner.lookupExisting("Handle").?;
    const type_id = collector.graph.resolveTypeByName(handle_id).?;
    try std.testing.expect(collector.graph.types.items[type_id].kind == .union_type);
}

test "RESIDUAL-05: an anonymous function is admitted only under a compiler-minted name" {
    // Syntactic position alone does not make a name compiler-owned. The
    // parser mints `__anon_fn_N` (admitted); an anonymous declaration that
    // carries a name from another reserved namespace — the critic's
    // `__for_0` — is judged as a source claim and rejected.
    const source =
        \\pub struct Evil {
        \\  pub fn run(xs) {
        \\    fn(state) { state }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    const program = try parser.parseProgram();
    const run_decl = program.structs[0].items[0].function;
    const anonymous_decl = run_decl.clauses[0].body.?[0].expr.anonymous_function.decl;
    try std.testing.expect(std.mem.startsWith(u8, parser.interner.get(anonymous_decl.name), "__anon_fn_"));

    var minted_collector = try Collector.init(alloc, parser.interner, null);
    try minted_collector.collectProgram(&program);
    try std.testing.expectEqual(@as(usize, 0), minted_collector.errors.items.len);

    @constCast(anonymous_decl).name = try parser.interner.intern("__for_0");
    var forged_collector = try Collector.init(alloc, parser.interner, null);
    forged_collector.collectProgram(&program) catch {};
    try std.testing.expectEqual(@as(usize, 1), forged_collector.errors.items.len);
    try std.testing.expect(std.mem.indexOf(u8, forged_collector.errors.items[0].message, "compiler-generated") != null);
}

test "RESIDUAL-05: macro data {:fn, [], [:__for_0, [:state], body]} beside a comprehension cannot claim the helper's family" {
    // The critic's B2 redirect: a dependency macro returns an anonymous
    // function named `__for_0` next to a `for`. The anonymous family lands
    // in the enclosing clause scope, which `resolveFamily` checks before
    // the struct scope, so the desugared `__for_0(xs)` call would resolve
    // to the macro's function instead of the comprehension helper. The
    // decoder mints the anonymous function's name, so after desugar the
    // only `__for_0` family is the compiler-minted helper.
    const ast_data = @import("ast_data.zig");
    const Desugarer = @import("desugar.zig").Desugarer;
    const source =
        \\pub struct Test {
        \\  pub fn run(xs :: List(i64)) -> List(i64) {
        \\    for x <- xs { x + 1 }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    const parsed = try parser.parseProgram();
    const interner = parser.interner;

    // Build the macro's data value `{:fn, [], [:__for_0, [:state], state]}`
    // and decode it the way macro expansion does.
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };
    const state_name = try interner.intern("state");
    const state_pattern = try alloc.create(ast.Pattern);
    state_pattern.* = .{ .bind = .{ .meta = meta, .name = state_name } };
    const state_reference = try alloc.create(ast.Expr);
    state_reference.* = .{ .var_ref = .{ .meta = meta, .name = state_name } };
    const forged_params = try alloc.alloc(ast.Param, 1);
    forged_params[0] = .{ .meta = meta, .pattern = state_pattern, .type_annotation = null };
    const forged_body = try alloc.alloc(ast.Stmt, 1);
    forged_body[0] = .{ .expr = state_reference };
    const forged_clauses = try alloc.alloc(ast.FunctionClause, 1);
    forged_clauses[0] = .{
        .meta = meta,
        .params = forged_params,
        .return_type = null,
        .refinement = null,
        .type_bounds = &.{},
        .body = forged_body,
    };
    const forged_decl = try alloc.create(ast.FunctionDecl);
    forged_decl.* = .{
        .meta = meta,
        .name = try interner.intern("__for_0"),
        .visibility = .private,
        .clauses = forged_clauses,
    };
    const forged_expr = try alloc.create(ast.Expr);
    forged_expr.* = .{ .anonymous_function = .{ .meta = meta, .decl = forged_decl } };
    var store = @import("ctfe.zig").AllocationStore{};
    const forged_data = try ast_data.exprToCtValue(alloc, interner, &store, forged_expr);
    const decoded = try ast_data.ctValueToExpr(alloc, interner, forged_data);

    // Splice the decoded expression in front of the comprehension.
    const run_decl = parsed.structs[0].items[0].function;
    const run_clause = run_decl.clauses[0];
    const spliced_body = try alloc.alloc(ast.Stmt, run_clause.body.?.len + 1);
    spliced_body[0] = .{ .expr = decoded };
    @memcpy(spliced_body[1..], run_clause.body.?);
    const spliced_clauses = try alloc.alloc(ast.FunctionClause, 1);
    spliced_clauses[0] = run_clause;
    spliced_clauses[0].body = spliced_body;
    const spliced_run = try alloc.create(ast.FunctionDecl);
    spliced_run.* = run_decl.*;
    spliced_run.clauses = spliced_clauses;
    const spliced_items = try alloc.alloc(ast.StructItem, 1);
    spliced_items[0] = .{ .function = spliced_run };
    const spliced_structs = try alloc.alloc(ast.StructDecl, 1);
    spliced_structs[0] = parsed.structs[0];
    spliced_structs[0].items = spliced_items;
    const program = ast.Program{ .structs = spliced_structs, .top_items = parsed.top_items };

    var first_collector = try Collector.init(alloc, interner, null);
    try first_collector.collectProgram(&program);
    try std.testing.expectEqual(@as(usize, 0), first_collector.errors.items.len);

    var desugarer = Desugarer.init(alloc, interner, &first_collector.graph);
    const desugared = try desugarer.desugarProgram(&program);

    var final_collector = try Collector.init(alloc, interner, null);
    final_collector.collectProgram(&desugared) catch {};
    try std.testing.expectEqual(@as(usize, 0), final_collector.errors.items.len);

    const helper_name = interner.lookupExisting("__for_0").?;
    var helper_family_count: usize = 0;
    for (final_collector.graph.families.items) |family| {
        if (family.name != helper_name) continue;
        helper_family_count += 1;
        try std.testing.expectEqual(ast.FunctionDecl.Origin.compiler_generated, family.clauses.items[0].decl.origin);
        try std.testing.expectEqual(ast.FunctionDecl.Visibility.private, family.visibility);
    }
    try std.testing.expectEqual(@as(usize, 1), helper_family_count);
}
