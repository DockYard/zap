const std = @import("std");
const ast = @import("ast.zig");

// ============================================================
// Desugaring pass
//
// Runs after macro expansion, before name resolution.
// Transforms syntactic sugar into core forms:
//
//   1. Pipe `x |> f(y)` → `f(x, y)`
//   2. Unwrap `expr!` → `case expr do {:ok, v} -> v; {:error, e} -> panic(e) end`
//   3. String interpolation `"hello #{name}"` → `"hello " <> to_string(name)`
// ============================================================

const scope_mod = @import("scope.zig");

pub const Desugarer = struct {
    allocator: std.mem.Allocator,
    interner: *ast.StringInterner,
    graph: ?*const scope_mod.ScopeGraph = null,
    /// This instance's synthesized-name counters, used ONLY when
    /// `shared_counters` is null (the single-pass / unit-test path).
    own_counters: SharedCounters = .{},
    /// Optional SHARED synthesized-name counters that persist ACROSS the
    /// staged desugar passes of one compilation. In the project/daemon
    /// (`zap test`) pipeline a fresh `Desugarer` is created per struct,
    /// per graph impl and for the top-level program; without shared
    /// counters each pass restarts at 0, so two passes that each
    /// synthesize a name both emit `__closure_0` / `__for_0` / ... — a
    /// NAME COLLISION across the shared compilation. When non-null,
    /// `counters` hands out THESE so every synthesized name stays unique
    /// program-wide.
    shared_counters: ?*SharedCounters = null,
    /// The `__for_N` helper functions lifted out of the functions of the
    /// container being desugared: a struct, the struct a `pub error`
    /// generates, or the program's top level. Each container opens its own
    /// list (`openHelperContainer`), desugars its functions, emits the
    /// helpers it collected beside them, and restores the enclosing list
    /// (`closeHelperContainer`), so a helper always lands in the container
    /// of the function that calls it.
    pending_helpers: std.ArrayList(*const ast.FunctionDecl) = .empty,
    /// Current struct scope during desugaring — used for import resolution.
    current_struct_scope: ?scope_mod.ScopeId = null,
    /// Set while desugaring inside a `macro` / `priv_macro` declaration's
    /// body. Macro bodies are compile-time templates evaluated by the
    /// macro engine (`src/macro_eval.zig`), so constructs that would
    /// normally be lowered to runtime helpers — `for` comprehensions in
    /// particular — must NOT be lifted out as `__for_N` private
    /// functions. The macro engine handles `for` directly via
    /// `forComprehensionIntrinsic`. Lifting would emit a runtime helper
    /// whose body still references comptime-only intrinsics (`elem`,
    /// `list_at`, etc.), tripping spurious "function not found"
    /// diagnostics during type-checking.
    in_macro_body: bool = false,
    /// Synthesized `struct __closure_N { <captures> }` declarations,
    /// produced when a capturing closure literal appears in an escaping
    /// position (struct-field value, collection element, or `fn`-typed
    /// return tail). Flushed into `program.structs` at the end of
    /// `desugarProgram` so `buildStructPrograms` discovers them — the same
    /// mechanism `desugarErrorDecls` uses for its generated structs.
    pending_closure_structs: std.ArrayList(ast.StructDecl) = .empty,
    /// Synthesized `pub impl Callable({...}, R) for __closure_N` top items,
    /// emitted alongside each `__closure_N` struct and flushed into
    /// `program.top_items` at the end of `desugarProgram`.
    pending_closure_impls: std.ArrayList(ast.TopItem) = .empty,
    /// Set while desugaring an expression that occupies an ESCAPING
    /// position — a struct-literal field value, a list/map element, or
    /// the `fn`-typed tail/return expression of a function. A capturing
    /// closure literal seen with this flag set is rewritten into a boxed
    /// `Callable` existential (`%__closure_N{captures}` + `impl Callable`);
    /// a capturing closure seen WITHOUT this flag (e.g. a direct call
    /// argument consumed by the callee) is left untouched for the existing
    /// #201 `make_closure`/`call_closure` direct path.
    ///
    /// This flag alone is the RETURN-TAIL / capturing-only signal: a
    /// non-capturing closure in a position that sets ONLY this flag (the
    /// `fn`-typed return tail) stays a bare fn-ptr (Gap E's zero-overhead
    /// direct return). A non-capturing closure flowing into a BOXED slot
    /// (field value, map value, collection element) DOES box — those
    /// positions additionally set `closure_escapes_boxed_slot` /
    /// `closure_escapes_collection`, which force the box regardless of
    /// captures (the slot's declared type is the boxed `Callable` and a
    /// bare fn-ptr cannot fit it). The escape-driven box-vs-direct
    /// representation decision is Phase 3.
    closure_escapes: bool = false,
    /// Set while desugaring an expression that occupies a HETEROGENEOUS
    /// COLLECTION element position (a list/tuple element or a map value).
    /// A closure literal there is boxed as `Callable` REGARDLESS of
    /// whether it captures, because the collection needs one uniform
    /// element representation: a `[fn(i64) -> i64]` mixing a non-capturing
    /// literal and a capturing `make_adder(5)` must store both as boxed
    /// `Callable` so the element type is homogeneous. (A `fn`-typed
    /// field/map value is the same boxed-representation case — see
    /// `closure_escapes_boxed_slot`. Only the `fn`-typed RETURN-TAIL keeps
    /// the capturing-only rule, so a non-capturing returned closure stays
    /// on Gap E's direct bare-fn-ptr path.)
    closure_escapes_collection: bool = false,
    /// Set while desugaring an expression that occupies a BOXED-SLOT
    /// position whose declared type IS the boxed `Callable({A}, R)`
    /// representation of `fn(A) -> R`: a struct-literal field value or a
    /// map value. A closure literal there is boxed as `Callable`
    /// REGARDLESS of whether it captures, exactly as a collection element
    /// is — the slot has ONE representation (the `ProtocolBox`) and a bare
    /// fn-ptr cannot fit it. A non-capturing closure gets an EMPTY-env
    /// `__closure_N` + `impl Callable` (a `ProtocolBox` whose `call` slot
    /// is the code and whose `data_ptr` is null/empty — trivial drop).
    ///
    /// DISTINCT from `closure_escapes`, which ALSO covers the `fn`-typed
    /// RETURN-TAIL position: a non-capturing closure RETURNED directly
    /// stays a bare fn-ptr (Gap E's zero-overhead direct return), so the
    /// return-tail position sets ONLY `closure_escapes`, never this flag.
    /// The boxed-slot positions (field value, map value) set BOTH.
    closure_escapes_boxed_slot: bool = false,
    /// In-scope binding type annotations (binding name -> declared
    /// `TypeExpr`), maintained while walking a function body. A capturing
    /// closure's synthesized struct types each capture field from this
    /// map — e.g. capturing `n` inside `fn make(n :: i64)` gives the
    /// closure struct field `n :: i64` (a concrete type the codegen can
    /// lay out), instead of the un-resolvable `any`. Populated from
    /// parameter annotations and from typed `name :: T = v` bindings.
    capture_type_env: std.AutoHashMapUnmanaged(ast.StringId, *const ast.TypeExpr) = .empty,

    /// The names that the statements so far have given to values, the newest
    /// last, and whether the value is a closure.
    names: std.ArrayListUnmanaged(struct { name: ast.StringId, is_closure: bool }) = .empty,

    /// The monotonic counters behind every name desugar synthesizes. One
    /// compilation threads ONE instance through all of its staged
    /// `Desugarer`s (`initWithSharedCounters`), so the names are unique
    /// within that compilation. They are NOT unique across compilations:
    /// a daemon or incremental recompile starts again at 0 while cache-hit
    /// programs keep the names an earlier compilation minted, which only
    /// container-scoped names (`__for_N`, cached together with their
    /// struct and its impls) tolerate; a global `__closure_N` can collide.
    pub const SharedCounters = struct {
        /// Synthesized closure structs (`__closure_N`): every generated
        /// `Callable` impl target name must be globally unique regardless
        /// of which struct/function the closure literal appeared in (one
        /// file's capturing `__closure_0{n}` would otherwise mismatch
        /// another's empty `__closure_0{}`).
        closure: u32 = 0,
        /// Lifted comprehension helpers (`__for_N`): the struct, its
        /// impls and the top level are desugared by different passes, and
        /// two helpers of one name and arity in one container would fuse
        /// into one function.
        for_comprehension: u32 = 0,
        /// Eta-expanded function-reference wrappers
        /// (`etaExpandFunctionRefArg`). Every `&Struct.fn/arity` argument
        /// gets its own uniquely-named forwarding wrapper: a shared
        /// constant name would make every wrapper in a struct collide into
        /// one function-group name at HIR/IR level, silently collapsing all
        /// function-reference arguments in that struct onto whichever
        /// reference was processed last (a wrong-code bug, not a
        /// diagnostic).
        function_reference_wrapper: u32 = 0,
        /// Parser-synthesized anonymous-function renames (`__anon_fn_N`).
        /// The parser's own counter is per-PARSE, so a MACRO whose quote
        /// body contains an anonymous function (e.g. `Task.async`'s worker
        /// wrapper in `lib/task.zap`) clones ONE parsed decl — and ONE
        /// name — into every expansion site. Without a per-expansion
        /// rename, every expansion emits an identically-named function and
        /// the ZIR builder's name-keyed deduplication silently fuses them —
        /// every `Task.async` in a file would spawn the FIRST expansion's
        /// worker (a wrong-code bug, not a diagnostic).
        anonymous_function: u32 = 0,
    };

    pub fn init(allocator: std.mem.Allocator, interner: *ast.StringInterner, graph: ?*const scope_mod.ScopeGraph) Desugarer {
        return .{
            .allocator = allocator,
            .interner = interner,
            .graph = graph,
        };
    }

    /// Like `init`, but threads SHARED synthesized-name counters that
    /// persist across the staged desugar passes of one compilation so
    /// every synthesized name stays globally unique program-wide (no
    /// cross-pass collisions in the project/daemon pipeline). The caller
    /// owns the counters and reuses them for every staged `Desugarer` of
    /// one compilation.
    pub fn initWithSharedCounters(
        allocator: std.mem.Allocator,
        interner: *ast.StringInterner,
        graph: ?*const scope_mod.ScopeGraph,
        shared_counters: *SharedCounters,
    ) Desugarer {
        return .{
            .allocator = allocator,
            .interner = interner,
            .graph = graph,
            .shared_counters = shared_counters,
        };
    }

    /// The synthesized-name counters in effect: the SHARED ones when
    /// present (the project/daemon staged pipeline, where each pass gets a
    /// fresh `Desugarer`), else this instance's own (single-pass /
    /// unit-test path).
    fn counters(self: *Desugarer) *SharedCounters {
        return self.shared_counters orelse &self.own_counters;
    }

    /// Return the current value of `counter` and advance it.
    fn takeNextIndex(counter: *u32) u32 {
        const index = counter.*;
        counter.* += 1;
        return index;
    }

    // ============================================================
    // Program desugaring
    // ============================================================

    /// Walk `program.top_items` once and replace every
    /// `error_decl` / `priv_error_decl` with the desugared
    /// `struct_decl + impl_decl` pair, consuming any preceding
    /// `@code Zxxxx` attribute in the stream. The generated struct is
    /// also appended to `program.structs` so `buildStructPrograms` (in
    /// `src/compiler.zig`) routes the impl onto the right struct and
    /// the struct's HIR/IR emission picks up the auto-generated body.
    /// All other top items are preserved byte-identical. Used by
    /// `applyErrorDeclDesugar` in `src/compiler.zig` to ensure no
    /// collect/HIR pass sees a raw `ErrorDecl` — the rewrite is the
    /// *only* `pub error`-aware step in the pipeline.
    ///
    /// This is intentionally narrower than `desugarProgram` because
    /// the broader desugar must run AFTER macro expansion (a macro
    /// could synthesize pipes or interpolations that desugar handles);
    /// the error rewrite runs BEFORE collect so the scope-graph
    /// surface matches the canonical struct/impl form. The rewrite is
    /// purely structural: the error's methods and overrides keep their
    /// bodies as written, and the post-expansion `desugarProgram`
    /// desugars them in their containers (the generated struct and the
    /// generated impl), so a `for` a macro expansion produces inside an
    /// override is lowered like any other.
    pub fn desugarErrorDecls(self: *Desugarer, program: *ast.Program) !void {
        var new_top_items: std.ArrayList(ast.TopItem) = .empty;
        var new_structs: std.ArrayList(ast.StructDecl) = .empty;
        var has_error_decl = false;
        for (program.top_items) |item| {
            switch (item) {
                .error_decl, .priv_error_decl => |err_decl| {
                    has_error_decl = true;
                    const pending_code = try self.takePendingCodeAttribute(&new_top_items);
                    try self.desugarErrorDecl(err_decl, item == .priv_error_decl, pending_code, &new_top_items, &new_structs);
                },
                else => try new_top_items.append(self.allocator, item),
            }
        }
        if (!has_error_decl) {
            // No allocations needed: the input was already free of
            // error declarations, leave it untouched so we don't churn
            // the allocator on the common case.
            new_top_items.deinit(self.allocator);
            new_structs.deinit(self.allocator);
            return;
        }
        program.top_items = try new_top_items.toOwnedSlice(self.allocator);
        // Append the freshly-desugared structs to `program.structs` so
        // `buildStructPrograms` discovers them alongside any
        // parser-emitted `pub struct` decls.
        if (new_structs.items.len > 0) {
            const combined = try self.allocator.alloc(ast.StructDecl, program.structs.len + new_structs.items.len);
            @memcpy(combined[0..program.structs.len], program.structs);
            @memcpy(combined[program.structs.len..], new_structs.items);
            program.structs = combined;
            new_structs.deinit(self.allocator);
        }
    }

    pub fn desugarProgram(self: *Desugarer, program: *const ast.Program) !ast.Program {
        var new_structs: std.ArrayList(ast.StructDecl) = .empty;
        for (program.structs) |mod| {
            try new_structs.append(self.allocator, try self.desugarStruct(&mod));
        }

        // Most items pass through untouched (or recurse into nested
        // desugar). `error_decl` / `priv_error_decl` items should have
        // been removed by the earlier `desugarErrorDecls` pass run from
        // `compiler.applyErrorDeclDesugar`; if any survive (e.g. a
        // macro re-emitted a `pub error` after that pass), we run the
        // rewrite again so downstream HIR never sees one.
        //
        // The top level is the container of top-level functions: the
        // `__for_N` helpers lifted out of them are emitted as top-level
        // private functions beside them.
        const enclosing_helpers = self.openHelperContainer();
        defer self.closeHelperContainer(enclosing_helpers);
        var new_top_items: std.ArrayList(ast.TopItem) = .empty;
        var i: usize = 0;
        while (i < program.top_items.len) : (i += 1) {
            const item = program.top_items[i];
            switch (item) {
                .error_decl, .priv_error_decl => |err_decl| {
                    const pending_code = try self.takePendingCodeAttribute(&new_top_items);
                    var generated_items: std.ArrayList(ast.TopItem) = .empty;
                    defer generated_items.deinit(self.allocator);
                    try self.desugarErrorDecl(err_decl, item == .priv_error_decl, pending_code, &generated_items, null);
                    for (generated_items.items) |generated_item| {
                        try new_top_items.append(self.allocator, try self.desugarGeneratedErrorItem(generated_item));
                    }
                },
                else => try new_top_items.append(self.allocator, try self.desugarTopItem(item)),
            }
        }
        for (self.pending_helpers.items) |helper| {
            try new_top_items.append(self.allocator, .{ .priv_function = helper });
        }

        // Flush every synthesized closure struct + `impl Callable`
        // accumulated while walking the program. The structs join
        // `program.structs` so `buildStructPrograms` routes their
        // generated `call` method onto the right struct; the impls join
        // `top_items` so the collector registers them. Append-after so a
        // closure synthesized inside the last user struct/function is
        // still flushed.
        for (self.pending_closure_structs.items) |closure_struct| {
            try new_structs.append(self.allocator, closure_struct);
        }
        for (self.pending_closure_impls.items) |closure_impl| {
            try new_top_items.append(self.allocator, closure_impl);
        }
        self.pending_closure_structs.clearRetainingCapacity();
        self.pending_closure_impls.clearRetainingCapacity();

        return .{
            .structs = try new_structs.toOwnedSlice(self.allocator),
            .top_items = try new_top_items.toOwnedSlice(self.allocator),
        };
    }

    /// Desugar one item `desugarErrorDecl` generated for a `pub error` that
    /// reached `desugarProgram`: the generated struct as a struct (the
    /// container of the error's own methods) and the generated impl as an
    /// impl (the container of the overrides). Generated attributes pass
    /// through.
    fn desugarGeneratedErrorItem(self: *Desugarer, item: ast.TopItem) !ast.TopItem {
        return switch (item) {
            .struct_decl => |decl| .{ .struct_decl = try self.create(ast.StructDecl, try self.desugarStruct(decl)) },
            .priv_struct_decl => |decl| .{ .priv_struct_decl = try self.create(ast.StructDecl, try self.desugarStruct(decl)) },
            else => try self.desugarTopItem(item),
        };
    }

    /// Remove and return any `@code` attribute item that sits at the tail
    /// of the already-emitted top-item list (interspersed with `@doc`
    /// and other attribute items that should remain). Called when a
    /// `pub error` / `error` declaration is about to be desugared, so
    /// the `@code Zxxxx` value can be threaded into the generated
    /// `code/1` impl method instead of leaking onto the desugared
    /// `pub struct`'s attribute set. `@doc` attributes are left in
    /// place so the collector still attaches them to the generated
    /// struct via its normal scan-for-preceding-`@doc` path.
    fn takePendingCodeAttribute(
        self: *Desugarer,
        emitted: *std.ArrayList(ast.TopItem),
    ) !?*const ast.AttributeDecl {
        // Scan from the end backwards. An `@code` attribute must appear
        // contiguously next to the error decl, only separated by other
        // attribute items (typically `@doc`). Any non-attribute item
        // breaks the scan — `@code` can only modify the next decl.
        var index: isize = @as(isize, @intCast(emitted.items.len)) - 1;
        while (index >= 0) : (index -= 1) {
            const candidate = emitted.items[@intCast(index)];
            if (candidate != .attribute) return null;
            const attr = candidate.attribute;
            if (std.mem.eql(u8, self.interner.get(attr.name), "code")) {
                _ = emitted.orderedRemove(@intCast(index));
                return attr;
            }
        }
        return null;
    }

    // ============================================================
    // pub error → pub struct + pub impl Error desugar
    // ============================================================

    /// Rewrite a `pub error Name { ... }` (or `error Name { ... }`)
    /// declaration into a `pub struct Name { ... }` (or non-`pub` struct)
    /// plus a matching `pub impl Error for Name { ... }` (or non-`pub`
    /// impl). The two generated items are appended to `out` in source
    /// order so any preceding `@doc` attribute in the stream still
    /// attaches to the generated struct via the existing
    /// `attachTopLevelAttributeToStruct` path in `src/collector.zig`.
    ///
    /// Auto-injected fields (only when the user did not declare them):
    /// - `message :: String = "<TypeName>"` — every error has a
    ///   presentable message; default is the bare type name.
    /// - `cause :: Option(Error) = Option.None` — the causal chain.
    ///   Phase 1.2.5.e: now actually injected, backed by Phase 1.2.5's
    ///   protocol existentials machinery (ProtocolBox + per-impl
    ///   vtable adapters + protocol_dispatch). The default value uses
    ///   the canonical `Option.None` struct_ref shape so HIR's
    ///   tagged-union-variant-from-struct_ref path resolves the
    ///   parametric `Option(Error)` instantiation from the field's
    ///   declared type.
    ///
    /// Auto-generated impl methods (only when the user did not supply
    /// an inline override of the same name and arity):
    /// - `message/1` returns `self.message`.
    /// - `kind/1` returns the snake-cased type name as an atom.
    /// - `source/1` returns `self.cause` (Phase 1.2.5.e).
    /// - `code/1` returns `Option.Some(:Zxxxx)` if `@code Zxxxx` was
    ///   set, else `Option.None`.
    ///
    /// User-defined inline methods whose name+arity match a protocol
    /// method become the body of the impl method, overriding the
    /// auto-generated default. The auto-injected `message` field is
    /// still synthesized for uniform struct shape; the user's `message/1`
    /// method overrides what `Error.message(self)` returns. User
    /// methods whose name+arity do NOT match a protocol method stay on
    /// the struct as ordinary `pub fn` members (callable as
    /// `Foo.foo(...)`).
    fn desugarErrorDecl(
        self: *Desugarer,
        err_decl: *const ast.ErrorDecl,
        is_private: bool,
        code_attr: ?*const ast.AttributeDecl,
        out: *std.ArrayList(ast.TopItem),
        out_structs: ?*std.ArrayList(ast.StructDecl),
    ) !void {
        const interner_mut: *ast.StringInterner = self.interner;

        // ----- 1. Identify which protocol methods the user overrode.
        const proto_method_names = [_][]const u8{ "message", "kind", "source", "code" };
        var user_overrides: [proto_method_names.len]?*const ast.FunctionDecl = .{ null, null, null, null };
        var non_proto_items: std.ArrayList(ast.StructItem) = .empty;
        for (err_decl.items) |item| {
            switch (item) {
                .function => |func| {
                    if (matchedProtocolMethod(&proto_method_names, func, interner_mut)) |idx| {
                        user_overrides[idx] = func;
                    } else {
                        try non_proto_items.append(self.allocator, .{ .function = func });
                    }
                },
                // A private function with a protocol-method name does not
                // override the protocol method (the impl expects a
                // `pub fn`): the user explicitly opted out of visibility,
                // so it stays a struct member and the matching
                // auto-generated impl method still fires.
                .priv_function => |func| try non_proto_items.append(self.allocator, .{ .priv_function = func }),
                .attribute => |attr| try non_proto_items.append(self.allocator, .{ .attribute = attr }),
                else => {
                    // The parser already rejected nested struct / union /
                    // type / alias / import items inside an error body,
                    // so reaching here means the parser surface drifted.
                    @panic("desugarErrorDecl received an unexpected struct-item kind from a pub error body");
                },
            }
        }

        // ----- 2. Build the generated struct fields list.
        //
        // The auto-injected field set is:
        //   - `message :: String = "<TypeName>"` — every error has a
        //     presentable message; default is the bare type name.
        //   - `cause :: Option(Error) = Option.None` — the causal
        //     chain. Stored as a `protocol_box(Error)` payload thanks
        //     to Phase 1.2.5's protocol existentials machinery
        //     (ProtocolBox + per-impl vtable adapters), which closes
        //     the parametric-union substitution gap that gated Phase
        //     1.2's omission of this field. The default value uses the
        //     canonical `Option.None` struct_ref shape so HIR's
        //     tagged-union-variant-from-struct_ref path infers the
        //     `Option(Error)` instantiation from the field's declared
        //     type via context-driven inference.
        //
        // User declarations always win. If the user already declared
        // `message` or `cause`, we keep their version verbatim and skip
        // the auto-injection for that field.
        var fields: std.ArrayList(ast.StructFieldDecl) = .empty;
        var has_message_field = false;
        var has_cause_field = false;
        const message_name = try interner_mut.intern("message");
        const cause_name = try interner_mut.intern("cause");
        for (err_decl.fields) |field| {
            try fields.append(self.allocator, field);
            if (field.name == message_name) has_message_field = true;
            if (field.name == cause_name) has_cause_field = true;
        }
        if (!has_message_field) {
            const default_msg_text = try err_decl.name.joinedWith(self.allocator, self.interner, ".");
            defer self.allocator.free(default_msg_text);
            const default_msg_id = try interner_mut.intern(default_msg_text);
            const default_expr = try self.create(ast.Expr, .{
                .string_literal = .{
                    .meta = .{ .span = err_decl.meta.span },
                    .value = default_msg_id,
                },
            });
            const string_type_id = try self.nativeTypeName(.string, "String");
            const string_type = try self.create(ast.TypeExpr, .{
                .name = .{
                    .meta = .{ .span = err_decl.meta.span },
                    .name = string_type_id,
                    .args = &.{},
                },
            });
            try fields.append(self.allocator, .{
                .meta = .{ .span = err_decl.meta.span },
                .name = message_name,
                .type_expr = string_type,
                .default = default_expr,
            });
        }
        if (!has_cause_field) {
            const cause_type = try self.buildOptionOfErrorType(err_decl.meta.span);
            const cause_default = try self.buildOptionNoneExpr(err_decl.meta.span);
            try fields.append(self.allocator, .{
                .meta = .{ .span = err_decl.meta.span },
                .name = cause_name,
                .type_expr = cause_type,
                .default = cause_default,
            });
        }

        // ----- 3. Emit the generated struct declaration.
        const generated_items = try non_proto_items.toOwnedSlice(self.allocator);
        const generated_fields = try fields.toOwnedSlice(self.allocator);
        const struct_value: ast.StructDecl = .{
            .meta = err_decl.meta,
            .name = err_decl.name,
            .parent = null,
            .type_params = err_decl.type_params,
            .items = generated_items,
            .fields = generated_fields,
            .is_private = is_private,
        };
        const struct_decl = try self.create(ast.StructDecl, struct_value);
        if (is_private) {
            try out.append(self.allocator, .{ .priv_struct_decl = struct_decl });
        } else {
            try out.append(self.allocator, .{ .struct_decl = struct_decl });
        }
        if (out_structs) |list| {
            try list.append(self.allocator, struct_value);
        }

        // ----- 4. Build the four protocol-method bodies.
        var impl_fns: std.ArrayList(*const ast.FunctionDecl) = .empty;
        try impl_fns.append(self.allocator, try self.buildErrorImplMethod(
            err_decl,
            "message",
            user_overrides[0],
            .read_message_field,
        ));
        try impl_fns.append(self.allocator, try self.buildErrorImplMethod(
            err_decl,
            "kind",
            user_overrides[1],
            .return_kind_atom,
        ));
        try impl_fns.append(self.allocator, try self.buildErrorImplMethod(
            err_decl,
            "source",
            user_overrides[2],
            // Phase 1.2.5.e: with `cause :: Option(Error)` now
            // auto-injected (Phase 1.2.5's protocol existentials
            // machinery closed the parametric-union substitution gap),
            // the auto-generated `source/1` returns `self.cause`. The
            // user can still override by declaring their own inline
            // `pub fn source(self) -> Option(Error)`.
            .read_cause_field,
        ));
        try impl_fns.append(self.allocator, try self.buildErrorImplMethod(
            err_decl,
            "code",
            user_overrides[3],
            ErrorImplMethodKind{ .return_code_option = code_attr },
        ));

        // ----- 5. Emit the generated impl declaration. The `Error`
        // protocol has no type-parameter header, so `protocol_type_args`
        // is empty.
        const error_proto_name_id = try interner_mut.intern("Error");
        const error_proto_parts = try self.allocSlice(ast.StringId, &.{error_proto_name_id});

        const target_type_name = err_decl.name;
        const impl_decl = try self.create(ast.ImplDecl, .{
            .meta = err_decl.meta,
            .protocol_name = .{ .parts = error_proto_parts, .span = err_decl.meta.span },
            .protocol_type_args = &.{},
            .target_type = target_type_name,
            .type_params = err_decl.type_params,
            .functions = try impl_fns.toOwnedSlice(self.allocator),
            .is_private = is_private,
        });
        if (is_private) {
            try out.append(self.allocator, .{ .priv_impl_decl = impl_decl });
        } else {
            try out.append(self.allocator, .{ .impl_decl = impl_decl });
        }
    }

    const ErrorImplMethodKind = union(enum) {
        /// Method returns `self.message` (the auto-injected `message` field).
        read_message_field,
        /// Method returns `self.cause` (the auto-injected `cause`
        /// field, type `Option(Error)`). Phase 1.2.5.e default for
        /// `source/1` — with protocol existentials in place, the
        /// `Option(Error)` field stores a `protocol_box(Error)` and
        /// the dispatch path (Phase 1.2.5.d) handles `Error.kind(...)`
        /// on the inner value.
        read_cause_field,
        /// Method returns the snake-cased type-name atom literal.
        return_kind_atom,
        /// Method returns `Option.Some(:Zxxxx)` if a `@code` attribute
        /// was set on the declaration, else `Option.None`. The
        /// attribute pointer is the parser-captured `@code` decl whose
        /// value is a string-literal Expr holding the `Zxxxx` text.
        return_code_option: ?*const ast.AttributeDecl,
    };

    /// Build one of the four auto-generated `Error` impl methods. When
    /// `user_override` is supplied (the user wrote an inline method with
    /// the same name and arity inside the `pub error` body), the
    /// user's body is reused; otherwise a default body is synthesized
    /// according to `kind`.
    fn buildErrorImplMethod(
        self: *Desugarer,
        err_decl: *const ast.ErrorDecl,
        comptime method_name_text: []const u8,
        user_override: ?*const ast.FunctionDecl,
        kind: ErrorImplMethodKind,
    ) !*const ast.FunctionDecl {
        const interner_mut: *ast.StringInterner = self.interner;
        const method_name_id = try interner_mut.intern(method_name_text);
        const meta = err_decl.meta;

        // Method signature: `pub fn <name>(self :: <TypeName>) -> <ReturnType>`.
        // For parametric errors the receiver carries the type-vars as
        // applied type args, e.g. `self :: DeserializeError(T)`.
        //
        // The default `kind/1` and `code/1` bodies return a constant
        // (the snake-cased type-name atom; `Option.Some(:Zxxxx)` /
        // `Option.None`) and never read the receiver, so binding it as
        // `self` would trip the unused-binding check (fatal under
        // `zap test`). Name the receiver `_self` for those constant-
        // returning kinds; `message/1` and `source/1` read a field so
        // they keep `self`. (The user-override path below builds its own
        // param list from the user's pattern, so this only governs the
        // default-body shape.)
        const default_body_reads_self = switch (kind) {
            .read_message_field, .read_cause_field => true,
            .return_kind_atom, .return_code_option => false,
        };
        const self_name = try interner_mut.intern(if (default_body_reads_self) "self" else "_self");
        const receiver_type = try self.buildSelfReceiverType(err_decl);
        const self_param: ast.Param = .{
            .meta = .{ .span = meta.span },
            .pattern = try self.create(ast.Pattern, .{
                .bind = .{ .meta = .{ .span = meta.span }, .name = self_name },
            }),
            .type_annotation = receiver_type,
            .ownership = .shared,
            .ownership_explicit = false,
            .default = null,
        };
        const params = try self.allocSlice(ast.Param, &.{self_param});

        const return_type = try self.buildErrorImplReturnType(method_name_text, meta);

        // Body: either reuse the user's body, or generate the default
        // shape for `kind`.
        const body: []const ast.Stmt = blk: {
            if (user_override) |func| {
                // The user wrote `pub fn <name>(... :: <Type>) -> ...`.
                // We reuse the body verbatim — including its return type
                // — but rebuild the param list to bind `self` so the
                // generated method has the canonical shape. We accept
                // any single-arg signature the user wrote; the
                // statically-typed receiver binding from the impl-level
                // is what the rest of the compiler needs to see.
                if (func.clauses.len == 0 or func.clauses[0].body == null) {
                    @panic("desugarErrorDecl: inline Error protocol-method override has no body");
                }
                const user_clause = func.clauses[0];
                // Preserve the user's own parameter pattern so any name
                // they used (e.g. `e`, `self`) resolves inside their
                // body; we still re-annotate it with the receiver type
                // so the impl's signature is uniform.
                const user_param = user_clause.params[0];
                const rebound_param: ast.Param = .{
                    .meta = user_param.meta,
                    .pattern = user_param.pattern,
                    .type_annotation = receiver_type,
                    .ownership = user_param.ownership,
                    .ownership_explicit = user_param.ownership_explicit,
                    .default = null,
                };
                const overridden_params = try self.allocSlice(ast.Param, &.{rebound_param});
                const clauses = try self.allocator.alloc(ast.FunctionClause, 1);
                clauses[0] = .{
                    .meta = user_clause.meta,
                    .params = overridden_params,
                    .return_type = user_clause.return_type orelse return_type,
                    .refinement = user_clause.refinement,
                    .type_bounds = user_clause.type_bounds,
                    .body = user_clause.body.?,
                };
                return try self.create(ast.FunctionDecl, .{
                    .meta = meta,
                    .name = method_name_id,
                    .name_expr = null,
                    .clauses = clauses,
                    .visibility = .public,
                });
            }

            const stmt = try self.allocator.alloc(ast.Stmt, 1);
            stmt[0] = .{ .expr = try self.buildErrorImplDefaultBodyExpr(err_decl, kind, meta) };
            break :blk stmt;
        };

        const clauses = try self.allocator.alloc(ast.FunctionClause, 1);
        clauses[0] = .{
            .meta = meta,
            .params = params,
            .return_type = return_type,
            .refinement = null,
            .type_bounds = &.{},
            .body = body,
        };
        return try self.create(ast.FunctionDecl, .{
            .meta = meta,
            .name = method_name_id,
            .name_expr = null,
            .clauses = clauses,
            .visibility = .public,
        });
    }

    /// Build the AST `TypeExpr` for `self`'s declared type — the error
    /// type itself, with applied type-args matching the declaration's
    /// type-params so a parametric error desugars to `self :: Foo(T)`.
    fn buildSelfReceiverType(self: *Desugarer, err_decl: *const ast.ErrorDecl) !*const ast.TypeExpr {
        const meta = err_decl.meta;
        var args = std.ArrayList(*const ast.TypeExpr).empty;
        for (err_decl.type_params) |type_param| {
            const arg = try self.create(ast.TypeExpr, .{
                .name = .{
                    .meta = .{ .span = meta.span },
                    .name = type_param,
                    .args = &.{},
                },
            });
            try args.append(self.allocator, arg);
        }
        // The FULL (possibly dotted) error name — `Framer.Error` must
        // reference `Framer.Error`, never its bare last part: for a
        // namespaced error the last part alone can resolve to an UNRELATED
        // declaration (`Framer.Error`'s last part is the `Error` PROTOCOL,
        // which silently shadowed the generated impl's self type).
        const joined_name_text = try err_decl.name.joinedWith(self.allocator, self.interner, ".");
        defer self.allocator.free(joined_name_text);
        const type_name = try self.interner.intern(joined_name_text);
        return try self.create(ast.TypeExpr, .{
            .name = .{
                .meta = .{ .span = meta.span },
                .name = type_name,
                .args = try args.toOwnedSlice(self.allocator),
            },
        });
    }

    /// Build the return-type `TypeExpr` for a protocol method by name.
    fn buildErrorImplReturnType(self: *Desugarer, method_name_text: []const u8, meta: ast.NodeMeta) !*const ast.TypeExpr {
        const interner_mut: *ast.StringInterner = self.interner;
        if (std.mem.eql(u8, method_name_text, "message")) {
            const string_type_id = try self.nativeTypeName(.string, "String");
            return try self.create(ast.TypeExpr, .{
                .name = .{
                    .meta = .{ .span = meta.span },
                    .name = string_type_id,
                    .args = &.{},
                },
            });
        }
        if (std.mem.eql(u8, method_name_text, "kind")) {
            const atom_name_id = try interner_mut.intern("Atom");
            return try self.create(ast.TypeExpr, .{
                .name = .{
                    .meta = .{ .span = meta.span },
                    .name = atom_name_id,
                    .args = &.{},
                },
            });
        }
        if (std.mem.eql(u8, method_name_text, "source")) {
            return try self.buildOptionOfErrorType(meta.span);
        }
        if (std.mem.eql(u8, method_name_text, "code")) {
            return try self.buildOptionOfAtomType(meta.span);
        }
        @panic("buildErrorImplReturnType called with an unknown protocol method name");
    }

    /// Build a body expression for one of the four default protocol
    /// methods, parameterised by `kind`.
    fn buildErrorImplDefaultBodyExpr(self: *Desugarer, err_decl: *const ast.ErrorDecl, kind: ErrorImplMethodKind, meta: ast.NodeMeta) !*const ast.Expr {
        const interner_mut: *ast.StringInterner = self.interner;
        switch (kind) {
            .read_message_field => {
                const self_name = try interner_mut.intern("self");
                const message_field = try interner_mut.intern("message");
                const self_ref = try self.create(ast.Expr, .{
                    .var_ref = .{ .meta = .{ .span = meta.span }, .name = self_name },
                });
                return try self.create(ast.Expr, .{
                    .field_access = .{
                        .meta = .{ .span = meta.span },
                        .object = self_ref,
                        .field = message_field,
                    },
                });
            },
            .read_cause_field => {
                const self_name = try interner_mut.intern("self");
                const cause_field = try interner_mut.intern("cause");
                const self_ref = try self.create(ast.Expr, .{
                    .var_ref = .{ .meta = .{ .span = meta.span }, .name = self_name },
                });
                return try self.create(ast.Expr, .{
                    .field_access = .{
                        .meta = .{ .span = meta.span },
                        .object = self_ref,
                        .field = cause_field,
                    },
                });
            },
            .return_kind_atom => {
                const type_name = err_decl.name.parts[err_decl.name.parts.len - 1];
                const type_name_text = interner_mut.get(type_name);
                const snake = try snakeCaseDecl(self.allocator, type_name_text);
                defer self.allocator.free(snake);
                const atom_id = try interner_mut.intern(snake);
                return try self.create(ast.Expr, .{
                    .atom_literal = .{ .meta = .{ .span = meta.span }, .value = atom_id },
                });
            },
            .return_code_option => |attr_opt| {
                if (attr_opt) |attr| {
                    if (attr.value) |value_expr| {
                        if (value_expr.* == .string_literal) {
                            const code_atom_id = value_expr.string_literal.value;
                            const code_atom = try self.create(ast.Expr, .{
                                .atom_literal = .{
                                    .meta = .{ .span = meta.span },
                                    .value = code_atom_id,
                                },
                            });
                            return try self.buildOptionSomeCall(meta.span, code_atom);
                        }
                    }
                }
                return try self.buildOptionNoneExpr(meta.span);
            },
        }
    }

    /// Build a `TypeExpr` for `Option(Error)`.
    fn buildOptionOfErrorType(self: *Desugarer, span: ast.SourceSpan) !*const ast.TypeExpr {
        const interner_mut: *ast.StringInterner = self.interner;
        const option_id = try interner_mut.intern("Option");
        const error_id = try interner_mut.intern("Error");
        const error_arg = try self.create(ast.TypeExpr, .{
            .name = .{
                .meta = .{ .span = span },
                .name = error_id,
                .args = &.{},
            },
        });
        const args = try self.allocSlice(*const ast.TypeExpr, &.{error_arg});
        return try self.create(ast.TypeExpr, .{
            .name = .{
                .meta = .{ .span = span },
                .name = option_id,
                .args = args,
            },
        });
    }

    /// Build a `TypeExpr` for `Option(Atom)`.
    fn buildOptionOfAtomType(self: *Desugarer, span: ast.SourceSpan) !*const ast.TypeExpr {
        const interner_mut: *ast.StringInterner = self.interner;
        const option_id = try interner_mut.intern("Option");
        const atom_id = try interner_mut.intern("Atom");
        const atom_arg = try self.create(ast.TypeExpr, .{
            .name = .{
                .meta = .{ .span = span },
                .name = atom_id,
                .args = &.{},
            },
        });
        const args = try self.allocSlice(*const ast.TypeExpr, &.{atom_arg});
        return try self.create(ast.TypeExpr, .{
            .name = .{
                .meta = .{ .span = span },
                .name = option_id,
                .args = args,
            },
        });
    }

    /// Build the expression `Option.None`. The shape mirrors the
    /// canonical parser AST for the same surface text — a two-part
    /// `struct_ref` whose parts are `[Option, None]` — so HIR's
    /// tagged-union-variant-from-struct_ref path handles it
    /// (including context-driven inference of the parametric
    /// instantiation from the surrounding expected-type stack). The
    /// alternate `field_access(struct_ref([Option]), None)` shape that
    /// earlier desugar passes used skips that inference and lowers as
    /// a bare enum literal — a u32 tag — which fails to coerce
    /// against a `union(enum)` Option specialization at the use site.
    fn buildOptionNoneExpr(self: *Desugarer, span: ast.SourceSpan) !*const ast.Expr {
        const interner_mut: *ast.StringInterner = self.interner;
        const option_id = try interner_mut.intern("Option");
        const none_id = try interner_mut.intern("None");
        const parts = try self.allocSlice(ast.StringId, &.{ option_id, none_id });
        return try self.create(ast.Expr, .{
            .struct_ref = .{
                .meta = .{ .span = span },
                .name = .{ .parts = parts, .span = span },
            },
        });
    }

    /// Build a call expression `Option.Some(<payload>)`. The callee
    /// uses the canonical parser shape — a two-part `struct_ref` with
    /// parts `[Option, Some]` — so HIR's call-with-tagged-union-variant
    /// path matches at line `.call =>` in `buildExpr` (which is where
    /// context-driven inference of the parametric instantiation from
    /// `expected_type_stack` lives).
    fn buildOptionSomeCall(self: *Desugarer, span: ast.SourceSpan, payload: *const ast.Expr) !*const ast.Expr {
        const interner_mut: *ast.StringInterner = self.interner;
        const option_id = try interner_mut.intern("Option");
        const some_id = try interner_mut.intern("Some");
        const parts = try self.allocSlice(ast.StringId, &.{ option_id, some_id });
        const callee = try self.create(ast.Expr, .{
            .struct_ref = .{
                .meta = .{ .span = span },
                .name = .{ .parts = parts, .span = span },
            },
        });
        const args = try self.allocSlice(*const ast.Expr, &.{payload});
        return try self.create(ast.Expr, .{
            .call = .{
                .meta = .{ .span = span },
                .callee = callee,
                .args = args,
            },
        });
    }

    /// Give the container about to be desugared its own empty helper list
    /// and return the enclosing container's list, which
    /// `closeHelperContainer` restores.
    fn openHelperContainer(self: *Desugarer) std.ArrayList(*const ast.FunctionDecl) {
        const enclosing_helpers = self.pending_helpers;
        self.pending_helpers = .empty;
        return enclosing_helpers;
    }

    /// Drop the finished container's helper list (its helpers have been
    /// emitted) and restore the enclosing container's list.
    fn closeHelperContainer(self: *Desugarer, enclosing_helpers: std.ArrayList(*const ast.FunctionDecl)) void {
        self.pending_helpers.deinit(self.allocator);
        self.pending_helpers = enclosing_helpers;
    }

    fn desugarStruct(self: *Desugarer, mod: *const ast.StructDecl) !ast.StructDecl {
        const enclosing_helpers = self.openHelperContainer();
        defer self.closeHelperContainer(enclosing_helpers);
        // Set current struct scope for import resolution
        if (self.graph) |g| {
            self.current_struct_scope = g.findStructScope(mod.name);
        }
        defer self.current_struct_scope = null;
        var new_items: std.ArrayList(ast.StructItem) = .empty;
        for (mod.items) |item| {
            try new_items.append(self.allocator, try self.desugarStructItem(item));
        }
        // Append helper functions generated by for comprehensions
        for (self.pending_helpers.items) |helper| {
            try new_items.append(self.allocator, .{ .priv_function = helper });
        }
        try self.appendSynthesizedRunIfNeeded(mod, &new_items);
        return .{
            .meta = mod.meta,
            .name = mod.name,
            .parent = mod.parent,
            // `type_params` MUST flow through — desugarStruct's job is to
            // rewrite items (lift for-comprehension helpers, synthesize
            // the `run/0` helper for struct-level expressions, etc.),
            // NOT to strip declaration-level metadata. Without this
            // pass-through, `pub struct Box(T) { ... }` would emerge
            // from the desugar phase with an empty type_params slice,
            // and the type-checker's `registerUserTypes` would treat it
            // as a concrete non-parametric struct — every `T` inside
            // the body would then be reported as "I cannot find a type
            // named T". Surfaced by Phase 1.2's Test G `pub error
            // DeserializeError(T)` and by `zap run` + parametric struct
            // fixtures in script mode (the harness path that runs
            // `desugarProgram`).
            .type_params = mod.type_params,
            .type_param_defaults = mod.type_param_defaults,
            .items = try new_items.toOwnedSlice(self.allocator),
            .fields = mod.fields,
            .is_private = mod.is_private,
        };
    }

    fn appendSynthesizedRunIfNeeded(
        self: *Desugarer,
        mod: *const ast.StructDecl,
        items: *std.ArrayList(ast.StructItem),
    ) !void {
        const run_name = try self.interner.intern("run");
        var struct_level_exprs: std.ArrayList(*const ast.Expr) = .empty;

        for (items.items) |item| {
            switch (item) {
                .function => |func| {
                    if (self.functionHasArity(func, run_name, 0)) return;
                },
                .priv_function => |func| {
                    if (self.functionHasArity(func, run_name, 0)) return;
                },
                .struct_level_expr => |expr| try struct_level_exprs.append(self.allocator, expr),
                else => {},
            }
        }

        if (struct_level_exprs.items.len == 0) return;

        const statements = try self.allocator.alloc(ast.Stmt, struct_level_exprs.items.len);
        for (struct_level_exprs.items, 0..) |expr, index| {
            statements[index] = .{ .expr = expr };
        }

        const string_type_name = try self.nativeTypeName(.string, "String");
        const return_type = try self.create(ast.TypeExpr, .{
            .name = .{
                .meta = mod.meta,
                .name = string_type_name,
                .args = &.{},
            },
        });

        const clauses = try self.allocator.alloc(ast.FunctionClause, 1);
        clauses[0] = .{
            .meta = mod.meta,
            .params = &.{},
            .return_type = return_type,
            .refinement = null,
            .type_bounds = &.{},
            .body = statements,
        };

        const run_decl = try self.create(ast.FunctionDecl, .{
            .meta = mod.meta,
            .name = run_name,
            .name_expr = null,
            .clauses = clauses,
            .visibility = .public,
        });
        try items.append(self.allocator, .{ .function = run_decl });
    }

    fn functionHasArity(self: *const Desugarer, func: *const ast.FunctionDecl, name: ast.StringId, arity: usize) bool {
        _ = self;
        if (func.name != name) return false;
        for (func.clauses) |clause| {
            if (clause.params.len == arity) return true;
        }
        return false;
    }

    /// The name of the struct that provides the native type `kind`, or
    /// `default_name` in a program without the library that declares it.
    fn nativeTypeName(self: *Desugarer, kind: scope_mod.NativeTypeKind, default_name: []const u8) !ast.StringId {
        if (self.graph) |graph| {
            if (graph.nativeTypeStructName(kind)) |name| return name;
        }
        return self.interner.intern(default_name);
    }

    fn desugarTopItem(self: *Desugarer, item: ast.TopItem) !ast.TopItem {
        return switch (item) {
            .function => |func| .{ .function = try self.desugarFunctionDecl(func) },
            .priv_function => |func| .{ .priv_function = try self.desugarFunctionDecl(func) },
            .impl_decl => |impl| .{ .impl_decl = try self.desugarImplDecl(impl) },
            .priv_impl_decl => |impl| .{ .priv_impl_decl = try self.desugarImplDecl(impl) },
            .macro => |mac| .{ .macro = try self.desugarMacroDecl(mac) },
            .priv_macro => |mac| .{ .priv_macro = try self.desugarMacroDecl(mac) },
            else => item,
        };
    }

    /// Desugar an `impl` block. The impl is the container of its methods:
    /// the `__for_N` helpers lifted out of them become private functions
    /// of the impl, where their bare `__for_N(...)` calls resolve (the
    /// impl's scope, not the target struct's).
    fn desugarImplDecl(self: *Desugarer, impl: *const ast.ImplDecl) !*const ast.ImplDecl {
        const enclosing_helpers = self.openHelperContainer();
        defer self.closeHelperContainer(enclosing_helpers);
        // The impl's own scope is the scope its methods resolve bare names
        // in (the collector collects them there), so a bare `&f/n` naming a
        // sibling impl function eta-expands exactly as it does in a struct.
        const enclosing_struct_scope = self.current_struct_scope;
        defer self.current_struct_scope = enclosing_struct_scope;
        self.current_struct_scope = if (self.graph) |graph| graph.implScopeForDecl(impl) else null;
        var functions: std.ArrayList(*const ast.FunctionDecl) = .empty;
        for (impl.functions) |function| {
            try functions.append(self.allocator, try self.desugarFunctionDecl(function));
        }
        try functions.appendSlice(self.allocator, self.pending_helpers.items);
        var desugared = impl.*;
        desugared.functions = try functions.toOwnedSlice(self.allocator);
        return self.create(ast.ImplDecl, desugared);
    }

    fn desugarStructItem(self: *Desugarer, item: ast.StructItem) !ast.StructItem {
        return switch (item) {
            .function => |func| .{ .function = try self.desugarFunctionDecl(func) },
            .priv_function => |func| .{ .priv_function = try self.desugarFunctionDecl(func) },
            .macro => |mac| .{ .macro = try self.desugarMacroDecl(mac) },
            .priv_macro => |mac| .{ .priv_macro = try self.desugarMacroDecl(mac) },
            .struct_level_expr => |expr| .{ .struct_level_expr = try self.desugarExpr(expr) },
            else => item,
        };
    }

    /// Desugar a macro declaration. Identical to `desugarFunctionDecl`
    /// except for setting `in_macro_body` so that nested `for`
    /// comprehensions are not lifted into `__for_N` private functions.
    /// Macro bodies are compile-time templates evaluated by the macro
    /// engine; the `for` is handled by `forComprehensionIntrinsic` in
    /// `src/macro_eval.zig`, so a runtime helper would be both useless
    /// and a source of spurious "function not found" diagnostics for
    /// the comptime-only intrinsics in the body.
    fn desugarMacroDecl(self: *Desugarer, mac: *const ast.FunctionDecl) !*const ast.FunctionDecl {
        const prev = self.in_macro_body;
        self.in_macro_body = true;
        defer self.in_macro_body = prev;
        return self.desugarFunctionDecl(mac);
    }

    // ============================================================
    // Function declaration desugaring
    // ============================================================

    fn desugarFunctionDecl(self: *Desugarer, func: *const ast.FunctionDecl) !*const ast.FunctionDecl {
        var new_clauses: std.ArrayList(ast.FunctionClause) = .empty;
        for (func.clauses) |clause| {
            // The tail (result) expression of a clause whose declared
            // return type is a `fn`-type is an escaping position: a
            // capturing closure returned there outlives the frame and must
            // box as `Callable`. When the tail is in fact a capturing
            // closure, also rewrite the `fn(A) -> B` return type to
            // `Callable({A}, B)` so the boxed value type-checks against the
            // return slot and `maybeBoxAsProtocol` auto-boxes it. A
            // non-capturing tail closure keeps the bare `fn`-type (Gap E's
            // direct return path) — its return type is left unchanged.
            //
            // A `type`-alias-named return type (`type Adder = fn(i64) -> i64`)
            // is the SAME first-class-closure position as a literal `fn`
            // return: resolve the annotation through any alias chain to the
            // underlying `fn(P...) -> R` and treat it identically, so a
            // capturing closure returned through an alias boxes too.
            const resolved_return_fn: ?*const ast.TypeExpr = if (clause.return_type) |rt|
                self.resolveFunctionTypeThroughAlias(rt)
            else
                null;
            const return_is_fn = resolved_return_fn != null;
            // In a union the function stands for itself, boxed: the declared
            // type stays as it is.
            const returns_function_or_other = if (clause.return_type) |rt| self.isUnionWithFunction(rt) else false;
            // Record this clause's parameter type annotations into the
            // capture-type environment so a closure nested in the body can
            // type a captured parameter concretely. Save/restore around
            // the body so the bindings don't leak to sibling clauses or
            // the enclosing scope.
            const saved_capture_env = try self.capture_type_env.clone(self.allocator);
            defer {
                self.capture_type_env.deinit(self.allocator);
                self.capture_type_env = saved_capture_env;
            }
            for (clause.params) |param| {
                try self.recordParamCaptureTypes(param.pattern, param.type_annotation);
            }
            const body = if (clause.body) |b|
                if (returns_function_or_other)
                    try self.desugarBlockInBoxedSlot(b)
                else
                    try self.desugarFunctionClauseBody(b, return_is_fn)
            else
                null;
            // When the tail boxed, rewrite the return annotation to the
            // `Callable({A}, B)` existential. Build it from the RESOLVED
            // function type (an alias node is not a `.function`), so an
            // aliased `fn`-return boxes identically to a literal one.
            const return_type = if (return_is_fn and body != null and self.tailIsBoxedClosure(body.?))
                try self.callableTypeFromFunctionType(resolved_return_fn.?)
            else
                clause.return_type;
            try new_clauses.append(self.allocator, .{
                .meta = clause.meta,
                .params = clause.params,
                .return_type = return_type,
                .refinement = if (clause.refinement) |r| try self.desugarExpr(r) else null,
                .type_bounds = clause.type_bounds,
                .body = body,
                // Carry the declared `raises` row through desugar unchanged:
                // type expressions in the row are not rewritten by desugar
                // (mirrors `return_type`), so pass the slice by reference.
                .raises = clause.raises,
            });
        }
        // Copy the whole declaration so every field desugar does not
        // rewrite — the macro-time name expression and provenance
        // included — survives.
        var desugared_decl = func.*;
        desugared_decl.clauses = try new_clauses.toOwnedSlice(self.allocator);
        return try self.create(ast.FunctionDecl, desugared_decl);
    }

    /// Desugar a function clause body, marking the tail (result)
    /// expression as escaping when `return_is_fn` so a capturing closure
    /// returned directly is boxed as `Callable`. Only the final statement
    /// — and only when it is a bare expression statement — is the result
    /// position; every earlier statement desugars in the ambient
    /// (non-escaping) context.
    fn desugarFunctionClauseBody(self: *Desugarer, stmts: []const ast.Stmt, return_is_fn: bool) anyerror![]const ast.Stmt {
        return self.desugarStmts(stmts, if (return_is_fn) .escaping else .plain);
    }

    /// True iff the body's tail (result) statement is a
    /// `%__closure_N{...}` construction synthesized by the escaping-closure
    /// desugar — i.e. the closure was boxed as a `Callable`. Used to decide
    /// whether the clause's `fn`-typed return annotation should be rewritten
    /// to `Callable`.
    fn tailIsBoxedClosure(self: *const Desugarer, stmts: []const ast.Stmt) bool {
        if (stmts.len == 0) return false;
        const tail = stmts[stmts.len - 1];
        if (tail != .expr) return false;
        return self.exprIsSynthesizedClosureStruct(tail.expr);
    }

    // ============================================================
    // Block desugaring
    // ============================================================

    fn desugarBlock(self: *Desugarer, stmts: []const ast.Stmt) anyerror![]const ast.Stmt {
        return self.desugarStmts(stmts, .plain);
    }

    /// Where the result of a block goes, if it is an expression.
    const ResultPosition = enum {
        /// Nowhere that matters for a closure.
        plain,
        /// Out of a function whose result is a function (`closure_escapes`).
        escaping,
        /// Into a boxed slot (`closure_escapes_boxed_slot`).
        boxed_slot,
    };

    fn desugarStmts(self: *Desugarer, stmts: []const ast.Stmt, result: ResultPosition) anyerror![]const ast.Stmt {
        const names_before = self.names.items.len;
        defer self.names.shrinkRetainingCapacity(names_before);
        const new_stmts = try self.allocator.alloc(ast.Stmt, stmts.len);
        for (stmts, new_stmts, 0..) |stmt, *new_stmt, index| {
            const is_result = index + 1 == stmts.len;
            const name: ?ast.StringId = if (stmt == .assignment and stmt.assignment.pattern.* == .bind) stmt.assignment.pattern.bind.name else null;
            const is_closure_literal = name != null and isClosureLiteral(stmt.assignment.value);
            const names_so_far: BranchWays = .{ .desugarer = self, .closure = null };
            const is_closure = name != null and names_so_far.givesClosure(stmt.assignment.value, &.{});
            new_stmt.* = if (is_result and stmt == .expr)
                .{ .expr = switch (result) {
                    .plain => try self.desugarExpr(stmt.expr),
                    .escaping => try self.desugarExprEscaping(stmt.expr),
                    .boxed_slot => try self.desugarExprEscapingBoxedSlot(stmt.expr),
                } }
            else if (is_closure_literal and self.goesIntoBoxedSlot(name.?, stmts[index + 1 ..], result == .boxed_slot))
                // It is one value for all who use its name, so it is boxed here.
                .{ .assignment = try self.create(ast.Assignment, .{
                    .meta = stmt.assignment.meta,
                    .pattern = stmt.assignment.pattern,
                    .value = try self.desugarExprEscapingBoxedSlot(stmt.assignment.value),
                }) }
            else
                try self.desugarStmt(stmt);
            if (name) |given| try self.names.append(self.allocator, .{ .name = given, .is_closure = is_closure });
        }
        return new_stmts;
    }

    /// Whether the closure `name` goes where it has to be boxed: in `stmts`, or as
    /// their result if that goes to a boxed slot. These are the positions of
    /// `closure_escapes_boxed_slot` where a type or nil asks for the box.
    fn goesIntoBoxedSlot(self: *const Desugarer, name: ast.StringId, stmts: []const ast.Stmt, result_in_slot: bool) bool {
        for (stmts, 0..) |stmt, index| {
            switch (stmt) {
                .expr => |expr| if (self.putsIntoBoxedSlot(name, expr, result_in_slot and index + 1 == stmts.len)) return true,
                .assignment => |assignment| {
                    if (self.putsIntoBoxedSlot(name, assignment.value, false)) return true;
                    if (assignment.pattern.* != .bind) continue;
                    const given = assignment.pattern.bind.name;
                    // The closure goes where a second name for it goes.
                    if (isOnlyName(assignment.value, name) and self.goesIntoBoxedSlot(given, stmts[index + 1 ..], result_in_slot)) return true;
                    // From here on the name stands for something else.
                    if (given == name) return false;
                },
                .function_decl => |function| if (self.functionPutsIntoBoxedSlot(name, function)) return true,
                .attribute => |attribute| if (attribute.value) |value| {
                    if (self.putsIntoBoxedSlot(name, value, false)) return true;
                },
                .macro_decl, .import_decl => {},
            }
        }
        return false;
    }

    fn functionPutsIntoBoxedSlot(self: *const Desugarer, name: ast.StringId, function: *const ast.FunctionDecl) bool {
        for (function.clauses) |clause| {
            const body = clause.body orelse continue;
            const is_parameter = for (clause.params) |param| {
                if (param.pattern.* == .bind and param.pattern.bind.name == name) break true;
            } else false;
            const result_in_slot = if (clause.return_type) |return_type| self.isUnionWithFunction(return_type) else false;
            if (!is_parameter and self.goesIntoBoxedSlot(name, body, result_in_slot)) return true;
        }
        return false;
    }

    /// `goesIntoBoxedSlot` for one expression, whose value goes to a boxed slot if
    /// `in_slot`.
    fn putsIntoBoxedSlot(self: *const Desugarer, name: ast.StringId, expr: *const ast.Expr, in_slot: bool) bool {
        switch (expr.*) {
            .var_ref => |reference| return in_slot and reference.name == name,
            .type_annotated => |annotated| return self.putsIntoBoxedSlot(name, annotated.expr, in_slot or self.isUnionWithFunction(annotated.type_expr)),
            .block => |block| return self.goesIntoBoxedSlot(name, block.stmts, in_slot),
            .case_expr => |case| {
                if (self.putsIntoBoxedSlot(name, case.scrutinee, false)) return true;
                const arms_in_slot = in_slot or self.meetsNil(case.clauses, name);
                for (case.clauses) |clause| {
                    if (clause.guard) |guard| if (self.putsIntoBoxedSlot(name, guard, false)) return true;
                    if (self.goesIntoBoxedSlot(name, clause.body, arms_in_slot)) return true;
                }
                return false;
            },
            .call => |call| {
                if (self.putsIntoBoxedSlot(name, call.callee, false)) return true;
                for (call.args, 0..) |arg, index| {
                    const annotation = self.calleeParamTypeAnnotation(call.callee, @intCast(call.args.len), index);
                    if (self.putsIntoBoxedSlot(name, arg, annotation != null and self.isUnionWithFunction(annotation.?))) return true;
                }
                return false;
            },
            .struct_expr => |literal| {
                if (literal.update_source) |source| if (self.putsIntoBoxedSlot(name, source, false)) return true;
                // A closure captures the value as it is. The struct of one is here
                // already if the program was desugared before (`compileForCtfe`).
                const takes_boxes = !self.exprIsSynthesizedClosureStruct(expr);
                for (literal.fields) |field| if (self.putsIntoBoxedSlot(name, field.value, takes_boxes)) return true;
                return false;
            },
            .list => |list| return self.anyPutsIntoBoxedSlot(name, list.elements, true),
            .list_cons_expr => |cons| return self.anyPutsIntoBoxedSlot(name, &.{ cons.head, cons.tail }, true),
            .map => |map| {
                if (map.update_source) |source| if (self.putsIntoBoxedSlot(name, source, false)) return true;
                for (map.fields) |field| if (self.anyPutsIntoBoxedSlot(name, &.{ field.key, field.value }, true)) return true;
                return false;
            },
            .tuple => |tuple| return self.anyPutsIntoBoxedSlot(name, tuple.elements, false),
            .binary_op => |operation| return self.anyPutsIntoBoxedSlot(name, &.{ operation.lhs, operation.rhs }, false),
            .unary_op => |operation| return self.putsIntoBoxedSlot(name, operation.operand, false),
            .field_access => |access| return self.putsIntoBoxedSlot(name, access.object, false),
            .pipe => |pipe| return self.anyPutsIntoBoxedSlot(name, &.{ pipe.lhs, pipe.rhs }, false),
            .unwrap => |unwrap| return self.putsIntoBoxedSlot(name, unwrap.expr, false),
            .raise_expr => |raise| return self.putsIntoBoxedSlot(name, raise.value, false),
            .error_pipe => |error_pipe| return self.putsIntoBoxedSlot(name, error_pipe.chain, false),
            .try_rescue => |rescue| {
                if (self.goesIntoBoxedSlot(name, rescue.body, in_slot)) return true;
                for (rescue.rescue_clauses) |clause| if (self.goesIntoBoxedSlot(name, clause.body, in_slot)) return true;
                return if (rescue.after_block) |after| self.goesIntoBoxedSlot(name, after, false) else false;
            },
            .anonymous_function => |anonymous| return self.functionPutsIntoBoxedSlot(name, anonymous.decl),
            else => return false,
        }
    }

    fn anyPutsIntoBoxedSlot(self: *const Desugarer, name: ast.StringId, exprs: []const *const ast.Expr, in_slot: bool) bool {
        for (exprs) |expr| if (self.putsIntoBoxedSlot(name, expr, in_slot)) return true;
        return false;
    }

    fn desugarStmt(self: *Desugarer, stmt: ast.Stmt) anyerror!ast.Stmt {
        return switch (stmt) {
            .expr => |expr| .{ .expr = try self.desugarExpr(expr) },
            .assignment => |assign| .{
                .assignment = try self.create(ast.Assignment, .{
                    .meta = assign.meta,
                    .pattern = assign.pattern,
                    .value = try self.desugarExpr(assign.value),
                }),
            },
            .function_decl => |func| .{ .function_decl = try self.desugarFunctionDecl(func) },
            .macro_decl => |mac| .{ .macro_decl = try self.desugarMacroDecl(mac) },
            .import_decl => stmt,
            .attribute => |attr| .{
                .attribute = try self.create(ast.AttributeDecl, .{
                    .meta = attr.meta,
                    .name = attr.name,
                    .type_expr = attr.type_expr,
                    .value = if (attr.value) |value| try self.desugarExpr(value) else null,
                }),
            },
        };
    }

    // ============================================================
    // Expression desugaring
    // ============================================================

    fn desugarExpr(self: *Desugarer, expr: *const ast.Expr) anyerror!*const ast.Expr {
        switch (expr.*) {
            // Pipe: desugared during macro expansion (Kernel.|> macro)
            .pipe => |pe| {
                const lhs = try self.desugarExpr(pe.lhs);
                const rhs = try self.desugarExpr(pe.rhs);
                return try self.create(ast.Expr, .{
                    .pipe = .{ .meta = pe.meta, .lhs = lhs, .rhs = rhs },
                });
            },

            // Unwrap: expr! → optional force-unwrap (panics if nil)
            // String interpolation: "hello #{name}" → "hello " <> to_string(name)
            .string_interpolation => |si| {
                return self.desugarStringInterpolation(&si);
            },

            // Recurse into compound expressions
            .binary_op => |bo| {
                const new_lhs = try self.desugarExpr(bo.lhs);
                const new_rhs = try self.desugarExpr(bo.rhs);
                // `value in collection` desugars to `Membership.member?(collection, value)`
                // so the in operator dispatches through the protocol like every
                // other type-polymorphic operation. The HIR builder rewrites
                // the protocol call to the matching impl based on `collection`'s
                // inferred type. `value not in collection` is the same
                // membership call wrapped in `not`. Note arg order:
                // collection first, then value.
                if (bo.op == .in_op or bo.op == .not_in_op) {
                    const membership_call = try self.buildStructCall("Membership", "member?", &.{ new_rhs, new_lhs }, bo.meta);
                    if (bo.op == .in_op) return membership_call;
                    return try self.create(ast.Expr, .{
                        .unary_op = .{
                            .meta = bo.meta,
                            .op = .not_op,
                            .operand = membership_call,
                        },
                    });
                }
                return try self.create(ast.Expr, .{
                    .binary_op = .{
                        .meta = bo.meta,
                        .op = bo.op,
                        .lhs = new_lhs,
                        .rhs = new_rhs,
                    },
                });
            },
            .unary_op => |uo| {
                return try self.create(ast.Expr, .{
                    .unary_op = .{
                        .meta = uo.meta,
                        .op = uo.op,
                        .operand = try self.desugarExpr(uo.operand),
                    },
                });
            },
            .call => |call| {
                const call_arity: u32 = @intCast(call.args.len);
                var new_args: std.ArrayList(*const ast.Expr) = .empty;
                for (call.args, 0..) |arg, arg_index| {
                    // A function reference passed as a call argument is a
                    // callable value: eta-expand it into a forwarding
                    // anonymous function (see `etaExpandFunctionRefArg`).
                    // Every other argument desugars normally.
                    if (arg.* == .function_ref) {
                        const forwarding = try self.etaExpandFunctionRefArg(arg.function_ref);
                        const annotation = self.calleeParamTypeAnnotation(call.callee, call_arity, arg_index);
                        const is_boxed = forwarding.* == .anonymous_function and annotation != null and self.isUnionWithFunction(annotation.?);
                        try new_args.append(self.allocator, if (is_boxed)
                            try self.desugarEscapingClosure(forwarding.anonymous_function)
                        else
                            forwarding);
                    } else if (arg.* == .anonymous_function and
                        self.paramAnnotationRequiresClosureBox(self.calleeParamTypeAnnotation(call.callee, call_arity, arg_index)))
                    {
                        // A closure-literal argument whose callee parameter is
                        // a bare generic type-variable (not a `fn(A) -> R`
                        // function type) flows into a `Callable` existential
                        // after unification (e.g. `Map.get(m, k, default ::
                        // value)` with `value` = `Callable`), and so does one
                        // for a function or something else (`(fn(i64) -> i64) |
                        // nil`). The box decision
                        // is syntactic (pre-unification), so it keys on the
                        // parameter annotation shape: box the closure here,
                        // exactly as a boxed-slot field/map value does, so the
                        // call passes a `ProtocolBox` rather than a bare
                        // fn-ptr. A `fn`-typed combinator callback (`Enum.map`'s
                        // `fn(element) -> mapped`) keeps the direct #201/Gap E
                        // path (its annotation is `.function`).
                        try new_args.append(self.allocator, try self.desugarExprEscapingBoxedSlot(arg));
                    } else {
                        try new_args.append(self.allocator, try self.desugarExpr(arg));
                    }
                }
                const desugared_args = try new_args.toOwnedSlice(self.allocator);

                // Elixir-style import resolution: bare calls like `sleep(150)`
                // are rewritten to qualified calls `Kernel.sleep(150)` when the
                // function is found in an imported struct (including auto-imported
                // Kernel). This happens at the AST level, before HIR lowering.
                if (call.callee.* == .var_ref) {
                    const name = call.callee.var_ref.name;
                    const arity: u32 = @intCast(call.args.len);
                    if (self.resolveImportedStruct(name, arity)) |mod_name| {
                        // Rewrite: var_ref("sleep") → field_access(struct_ref("Kernel"), "sleep")
                        const mod_ref_expr = try self.create(ast.Expr, .{
                            .struct_ref = .{
                                .meta = call.meta,
                                .name = mod_name,
                            },
                        });
                        const qualified_callee = try self.create(ast.Expr, .{
                            .field_access = .{
                                .meta = call.meta,
                                .object = mod_ref_expr,
                                .field = name,
                            },
                        });
                        return try self.create(ast.Expr, .{
                            .call = .{
                                .meta = call.meta,
                                .callee = qualified_callee,
                                .args = desugared_args,
                            },
                        });
                    }
                }

                const callee = try self.desugarExpr(call.callee);
                return try self.create(ast.Expr, .{
                    .call = .{
                        .meta = call.meta,
                        .callee = callee,
                        .args = desugared_args,
                    },
                });
            },
            .anonymous_function => |anon| {
                // A capturing closure literal in an ESCAPING position
                // (struct-field value, collection element, `fn`-typed
                // return tail) is rewritten into a boxed `Callable`
                // existential: a synthesized `struct __closure_N` holding
                // the captures + `impl Callable({params}, ret)` whose
                // `call` method is the body, and the literal becomes a
                // `%__closure_N{captures}` construction. This is the
                // currently-failing case (a capture-environment struct
                // cannot fit a bare `fn`-ptr slot). Non-capturing closures
                // and capturing closures consumed as direct call arguments
                // stay on the existing #201/Gap E direct path.
                // Box decision (escape-driven representation):
                //   - a HETEROGENEOUS-COLLECTION element → box regardless
                //     of capture (uniform element representation);
                //   - a BOXED-SLOT field/map value → box regardless of
                //     capture (the slot's type IS the boxed `Callable`;
                //     a non-capturing closure becomes an EMPTY-env box);
                //   - any other ESCAPING position (the `fn`-typed
                //     RETURN-TAIL) → box only when it CAPTURES (Gap E keeps
                //     a non-capturing returned closure as a bare fn-ptr).
                // Everything else (direct call argument, non-escaping
                // local) → the #201/Gap E direct path, untouched.
                const box_in_collection = self.closure_escapes_collection;
                const box_in_boxed_slot = self.closure_escapes_boxed_slot;
                const box_capturing_slot = self.closure_escapes and try self.closureLiteralCaptures(anon.decl);
                if (box_in_collection or box_in_boxed_slot or box_capturing_slot) {
                    return try self.desugarEscapingClosure(anon);
                }
                // The closure's OWN body is not an escaping context for the
                // expressions inside it; reset the flags while recursing so
                // a non-escaping inner closure is not spuriously boxed.
                const position = self.leaveEscapingPosition();
                defer self.returnToPosition(position);
                return try self.create(ast.Expr, .{
                    .anonymous_function = .{
                        .meta = anon.meta,
                        .decl = try self.desugarFunctionDecl(try self.uniquifyAnonymousFunctionDecl(anon.decl)),
                    },
                });
            },
            // if_expr and cond_expr are expanded to case by the
            // macro engine (Kernel macros / special forms) before desugaring.
            // They should not reach this point.
            .case_expr => |ce| {
                // All arms give their value to one place. Where nil and a
                // function meet in it, the function has to be boxed: only the
                // box has one type for every function.
                const in_boxed_slot = self.closure_escapes_boxed_slot or self.meetsNil(ce.clauses, null);
                var new_clauses: std.ArrayList(ast.CaseClause) = .empty;
                for (ce.clauses) |clause| {
                    try new_clauses.append(self.allocator, .{
                        .meta = clause.meta,
                        .pattern = clause.pattern,
                        .type_annotation = clause.type_annotation,
                        .guard = if (clause.guard) |g| try self.desugarExpr(g) else null,
                        .body = if (in_boxed_slot)
                            try self.desugarBlockInBoxedSlot(clause.body)
                        else
                            try self.desugarBlock(clause.body),
                    });
                }
                return try self.create(ast.Expr, .{
                    .case_expr = .{
                        .meta = ce.meta,
                        .scrutinee = try self.desugarExpr(ce.scrutinee),
                        .clauses = try new_clauses.toOwnedSlice(self.allocator),
                        // Carry the P2-J4 `receive` marker through the
                        // rebuild so the type checker still applies the
                        // message-union exhaustiveness rules downstream.
                        .receive_lowering = ce.receive_lowering,
                    },
                });
            },
            .block => |blk| {
                return try self.create(ast.Expr, .{
                    .block = .{
                        .meta = blk.meta,
                        .stmts = if (self.closure_escapes_boxed_slot)
                            try self.desugarBlockInBoxedSlot(blk.stmts)
                        else
                            try self.desugarBlock(blk.stmts),
                    },
                });
            },

            // Error pipe: pass through to HIR builder. Transform function handlers
            // into block handlers so the handler call is a top-level expression.
            .error_pipe => |ep| {
                const chain = try self.desugarExpr(ep.chain);
                const handler: ast.ErrorHandler = switch (ep.handler) {
                    .function => |func| blk: {
                        // ~> handle_error() → ~> { __err -> handle_error(__err) }
                        // The unmatched value is injected as the first argument.
                        const desugared_func = try self.desugarExpr(func);
                        const err_name = try self.interner.intern("__err");
                        const err_ref = try self.create(ast.Expr, .{
                            .var_ref = .{ .meta = ep.meta, .name = err_name },
                        });

                        // Inject __err as first argument into the handler call
                        const call_expr = if (desugared_func.* == .call) ce: {
                            const call = desugared_func.call;
                            var new_args: std.ArrayList(*const ast.Expr) = .empty;
                            try new_args.append(self.allocator, err_ref);
                            for (call.args) |arg| {
                                try new_args.append(self.allocator, arg);
                            }
                            break :ce try self.create(ast.Expr, .{
                                .call = .{
                                    .meta = call.meta,
                                    .callee = call.callee,
                                    .args = try new_args.toOwnedSlice(self.allocator),
                                },
                            });
                        } else
                            // Bare function ref: wrap as call with __err
                            try self.create(ast.Expr, .{
                                .call = .{
                                    .meta = ep.meta,
                                    .callee = desugared_func,
                                    .args = try self.allocSlice(*const ast.Expr, &.{err_ref}),
                                },
                            });

                        const body = try self.allocSlice(ast.Stmt, &.{.{ .expr = call_expr }});
                        const pattern = try self.create(ast.Pattern, .{
                            .bind = .{ .meta = ep.meta, .name = err_name },
                        });
                        const clauses = try self.allocSlice(ast.CaseClause, &.{
                            .{ .meta = ep.meta, .pattern = pattern, .type_annotation = null, .guard = null, .body = body },
                        });
                        break :blk .{ .block = clauses };
                    },
                    .block => |clauses| blk: {
                        var new_clauses: std.ArrayList(ast.CaseClause) = .empty;
                        for (clauses) |clause| {
                            try new_clauses.append(self.allocator, .{
                                .meta = clause.meta,
                                .pattern = clause.pattern,
                                .type_annotation = clause.type_annotation,
                                .guard = if (clause.guard) |guard| try self.desugarExpr(guard) else null,
                                .body = try self.desugarBlock(clause.body),
                            });
                        }
                        break :blk .{ .block = try new_clauses.toOwnedSlice(self.allocator) };
                    },
                };
                return try self.create(ast.Expr, .{
                    .error_pipe = .{
                        .meta = ep.meta,
                        .chain = chain,
                        .handler = handler,
                    },
                });
            },

            // Map update: %{map | key: val, ...} → Updatable.update chains.
            // Routed through the protocol so any user type implementing
            // `Updatable.update/3` can opt in to the `%{x | k: v}` syntax.
            // The HIR builder rewrites the protocol call to the concrete
            // impl based on `result`'s inferred type.
            .map => |me| {
                if (me.update_source) |source| {
                    var result = try self.desugarExpr(source);
                    for (me.fields) |field| {
                        result = try self.buildStructCall("Updatable", "update", &.{
                            result,
                            try self.desugarExpr(field.key),
                            // A map VALUE is a boxed-`Callable` slot:
                            // an inline closure literal there boxes
                            // regardless of capture (same rule as a
                            // struct field / collection element).
                            try self.desugarExprEscapingBoxedSlot(field.value),
                        }, me.meta);
                    }
                    return result;
                }
                // A plain map literal `%{k => v}`: recurse into each
                // key/value so transformations inside (pipes, interpolation,
                // a closure literal needing if->case lowering, …) are not
                // lost. A map VALUE is a boxed-`Callable` slot — an inline
                // closure literal there boxes regardless of capture (a bare
                // fn-ptr cannot fit the value's `ProtocolBox` slot), exactly
                // like a struct-field value or a collection element. Keys
                // desugar in the ambient (non-escaping) context.
                var new_fields: std.ArrayList(ast.MapField) = .empty;
                for (me.fields) |field| {
                    try new_fields.append(self.allocator, .{
                        .key = try self.desugarExpr(field.key),
                        .value = try self.desugarExprEscapingBoxedSlot(field.value),
                    });
                }
                return try self.create(ast.Expr, .{
                    .map = .{
                        .meta = me.meta,
                        .update_source = null,
                        .fields = try new_fields.toOwnedSlice(self.allocator),
                    },
                });
            },

            // For comprehension → block with recursive helper function + call
            .for_expr => |fe| {
                return self.desugarForExpr(&fe);
            },

            // List cons expression → recurse into head and tail
            .list_cons_expr => |lce| {
                // A list cons stores both head and tail into the list — an
                // escaping position for a capturing closure head.
                return try self.create(ast.Expr, .{
                    .list_cons_expr = .{
                        .meta = lce.meta,
                        .head = try self.desugarExprEscapingCollection(lce.head),
                        .tail = try self.desugarExprEscapingCollection(lce.tail),
                    },
                });
            },

            // Struct expression: desugar update syntax %Name{old | field: val}
            .struct_expr => |se| {
                // Struct-field values are an escaping position: a capturing
                // closure stored in a `fn`-typed field must box as
                // `Callable` so the field can carry the captured
                // environment (a bare `fn`-ptr cannot).
                var new_fields: std.ArrayList(ast.StructField) = .empty;
                for (se.fields) |field| {
                    try new_fields.append(self.allocator, .{
                        .name = field.name,
                        // A struct-field value is a BOXED-SLOT position: a
                        // `fn`-typed field stores the boxed `Callable`
                        // representation, so a closure literal here boxes
                        // regardless of capture (a bare fn-ptr cannot fit
                        // the `ProtocolBox` slot).
                        .value = try self.desugarExprEscapingBoxedSlot(field.value),
                    });
                }

                if (se.update_source) |source| {
                    const desugared_source = try self.desugarExpr(source);
                    return try self.desugarStructUpdate(se, desugared_source, new_fields.items);
                }

                return try self.create(ast.Expr, .{
                    .struct_expr = .{
                        .meta = se.meta,
                        .struct_name = se.struct_name,
                        // Explicit type arguments at the literal
                        // (`%Box(i64){...}`) MUST flow through the
                        // desugar — they drive per-instantiation
                        // monomorphization at the type-checker layer.
                        // The desugar's job here is to rewrite the
                        // `update_source` and the field VALUES; the
                        // `(i64)` header is preserved verbatim.
                        // Dropping it silently turned `%Box(i64){...}`
                        // into `%Box{...}` (provided_arity == 0) and
                        // every parametric field reported as
                        // `expects {type_var}` because the
                        // SubstitutionMap had no binding for the
                        // formal type-var.
                        .type_args = se.type_args,
                        .type_args_parens_present = se.type_args_parens_present,
                        .update_source = null,
                        .fields = try new_fields.toOwnedSlice(self.allocator),
                    },
                });
            },

            .range => |re| {
                // Rewrite `start..end[..step]` into `%Range{start: ..., end: ..., step: ...}`.
                // Range is a Zap struct (lib/range.zap); the compiler doesn't need
                // a dedicated AST shape — desugaring it here keeps HIR oblivious to
                // the struct's identity. Step validation (must be > 0) lives in
                // the type checker since this rewrite always runs before that pass.
                const new_start = try self.desugarExpr(re.start);
                const new_end = try self.desugarExpr(re.end);
                const step_expr: *const ast.Expr = if (re.step) |s|
                    try self.desugarExpr(s)
                else
                    try self.create(ast.Expr, .{
                        .int_literal = .{ .meta = re.meta, .value = 1 },
                    });

                const interner_mut: *ast.StringInterner = @constCast(self.interner);
                const range_name = try interner_mut.intern("Range");
                const start_name = try interner_mut.intern("start");
                const end_name = try interner_mut.intern("end");
                const step_name = try interner_mut.intern("step");

                const fields = try self.allocator.alloc(ast.StructField, 3);
                fields[0] = .{ .name = start_name, .value = new_start };
                fields[1] = .{ .name = end_name, .value = new_end };
                fields[2] = .{ .name = step_name, .value = step_expr };

                const parts = try self.allocator.alloc(ast.StringId, 1);
                parts[0] = range_name;

                return self.create(ast.Expr, .{
                    .struct_expr = .{
                        .meta = re.meta,
                        .struct_name = .{ .parts = parts, .span = re.meta.span },
                        .update_source = null,
                        .fields = fields,
                    },
                });
            },

            // ----- Compound expressions: recurse so transformations
            //       (pipe rewriting, string interpolation, etc.) inside
            //       compound shapes are not silently lost.

            .tuple => |te| {
                var new_elements: std.ArrayList(*const ast.Expr) = .empty;
                for (te.elements) |elem| {
                    try new_elements.append(self.allocator, try self.desugarExpr(elem));
                }
                return try self.create(ast.Expr, .{
                    .tuple = .{
                        .meta = te.meta,
                        .elements = try new_elements.toOwnedSlice(self.allocator),
                    },
                });
            },
            .list => |le| {
                // List elements are an escaping position: a value stored
                // in a list outlives the expression that produced it, so a
                // capturing closure element must box as `Callable`. This is
                // the canonical heterogeneous-collection case
                // (`[fn(i64) -> i64]`).
                var new_elements: std.ArrayList(*const ast.Expr) = .empty;
                for (le.elements) |elem| {
                    try new_elements.append(self.allocator, try self.desugarExprEscapingCollection(elem));
                }
                return try self.create(ast.Expr, .{
                    .list = .{
                        .meta = le.meta,
                        .elements = try new_elements.toOwnedSlice(self.allocator),
                    },
                });
            },
            .field_access => |fa| {
                return try self.create(ast.Expr, .{
                    .field_access = .{
                        .meta = fa.meta,
                        .object = try self.desugarExpr(fa.object),
                        .field = fa.field,
                    },
                });
            },
            .unwrap => |uw| {
                return try self.desugarUnwrap(try self.desugarExpr(uw.expr), uw.meta);
            },
            // `try_rescue` survives desugar like `case`: the
            // node stays intact so the type-checker can compute its
            // exhaustiveness, discharge the rescued error types from the
            // enclosing `raises` row, and so HIR can perform the
            // error-union/handler lowering (which needs `ret`/error-return
            // terminators that surface AST cannot express). Only the
            // sub-expressions/statements are desugared here.
            .try_rescue => |tr| {
                var new_clauses: std.ArrayList(ast.CaseClause) = .empty;
                for (tr.rescue_clauses) |clause| {
                    try new_clauses.append(self.allocator, .{
                        .meta = clause.meta,
                        .pattern = clause.pattern,
                        .type_annotation = clause.type_annotation,
                        .guard = if (clause.guard) |g| try self.desugarExpr(g) else null,
                        .body = try self.desugarBlock(clause.body),
                    });
                }
                const new_after: ?[]const ast.Stmt = if (tr.after_block) |cleanup|
                    try self.desugarBlock(cleanup)
                else
                    null;
                return try self.create(ast.Expr, .{
                    .try_rescue = .{
                        .meta = tr.meta,
                        .body = try self.desugarBlock(tr.body),
                        .rescue_clauses = try new_clauses.toOwnedSlice(self.allocator),
                        .after_block = new_after,
                    },
                });
            },
            .with_expr => |we| {
                // `with` is fully desugared to nested `case` during macro
                // expansion (src/macro.zig `withToNestedCase`), so it
                // normally never reaches the desugarer. This arm keeps the
                // exhaustive switch total and stays correct if the
                // desugarer is ever run on un-expanded AST: recurse into
                // the step exprs, the do-body, and the else-clause bodies,
                // rebuilding a well-formed `with_expr`.
                var new_steps: std.ArrayList(ast.WithStep) = .empty;
                for (we.steps) |step| {
                    try new_steps.append(self.allocator, .{
                        .meta = step.meta,
                        .pattern = step.pattern,
                        .type_annotation = step.type_annotation,
                        .expr = try self.desugarExpr(step.expr),
                    });
                }
                const new_else: ?[]const ast.CaseClause = if (we.else_clauses) |clauses| blk: {
                    var new_clauses: std.ArrayList(ast.CaseClause) = .empty;
                    for (clauses) |clause| {
                        try new_clauses.append(self.allocator, .{
                            .meta = clause.meta,
                            .pattern = clause.pattern,
                            .type_annotation = clause.type_annotation,
                            .guard = if (clause.guard) |g| try self.desugarExpr(g) else null,
                            .body = try self.desugarBlock(clause.body),
                        });
                    }
                    break :blk try new_clauses.toOwnedSlice(self.allocator);
                } else null;
                return try self.create(ast.Expr, .{
                    .with_expr = .{
                        .meta = we.meta,
                        .steps = try new_steps.toOwnedSlice(self.allocator),
                        .do_body = try self.desugarBlock(we.do_body),
                        .else_clauses = new_else,
                    },
                });
            },
            .panic_expr => |pe| {
                return try self.create(ast.Expr, .{
                    .panic_expr = .{
                        .meta = pe.meta,
                        .message = try self.desugarExpr(pe.message),
                    },
                });
            },
            .raise_expr => |re| {
                // Phase 1.4 `raise <value>` lowering: rewrite to a call of
                // `Kernel.do_raise(<value>)`, the Error-aware abort. The
                // `do_raise/1` family (lib/kernel.zap) is multi-clause:
                //
                //   * `do_raise(message :: String)` — the `raise "string"`
                //     shorthand path: wraps the message in
                //     `%RuntimeError{message: ...}` and recurses. This lives
                //     in Zap (not the desugar) so it handles ANY String-typed
                //     value (`raise "x" <> y`, `raise some_string`), not just
                //     bare string literals.
                //   * `do_raise(error_value :: Error)` — extracts
                //     `Error.message`/`Error.kind` and aborts non-zero.
                //
                // Building the call here in desugar — BEFORE the type-checker
                // runs — lets it resolve through the normal call-inference +
                // multi-clause-dispatch + monomorphization path (synthesising
                // it post-typecheck in HIR would leave the callee untyped and
                // fall back to a closure call). The `raise_expr` wrapper
                // survives only so the type-checker can record the raised
                // error type into the enclosing function's inferred `raises`
                // row; HIR lowers it transparently.
                const desugared_value = try self.desugarExpr(re.value);
                // IDEMPOTENCY: this arm rewrites `raise <value>` to
                // `raise_expr{ value = Kernel.do_raise(<error>) }`. The rewrite
                // MUST be a fixpoint: if the desugar runs more than once over
                // the same tree (the manifest-CTFE frontend re-desugars a
                // program the collection pass already lowered, unlike the
                // staged per-struct path), the value is ALREADY a
                // `Kernel.do_raise(<error>)` call. Re-wrapping it would nest
                // `Kernel.do_raise(Kernel.do_raise(<error>))` — whose inner
                // call returns `Never`, so the outer `do_raise(error :: Error)`
                // clause then rejects the `Never` argument. Detect the lowered
                // shape and pass it through untouched so both frontends agree.
                if (isDoRaiseCall(desugared_value, self.interner)) {
                    return try self.create(ast.Expr, .{
                        .raise_expr = .{
                            .meta = re.meta,
                            .value = desugared_value,
                        },
                    });
                }
                // Eagerly normalise the raised value to a concrete
                // `%RuntimeError{message: ...}` when it is a `String` message,
                // so `raise` always carries an `Error` value (the type-checker
                // then records `RuntimeError` — not `String` — in the inferred
                // `raises` row, and the recoverable/propagating lowering boxes
                // a real `Error`).
                //
                //   * `wrap_string` (the parenthesised `raise("<string>")`
                //     spelling): the value is ALWAYS a `String` message —
                //     literal, interpolation, concat, or variable — so wrap it
                //     regardless of syntactic shape. This is what makes the
                //     stdlib's `raise("..." <> path)` sites catchable instead
                //     of an uncatchable direct abort.
                //   * bare `raise <value>`: only a string LITERAL /
                //     interpolation is wrapped; any other value may already be
                //     a concrete `Error` (`raise %IOError{}` / `raise err`) and
                //     is passed through untouched.
                const error_value: *const ast.Expr = if (re.wrap_string)
                    try self.wrapStringInRuntimeError(desugared_value, re.meta)
                else switch (desugared_value.*) {
                    .string_literal, .string_interpolation => try self.wrapStringInRuntimeError(desugared_value, re.meta),
                    else => desugared_value,
                };
                const do_raise_call = try self.buildDoRaiseCall(error_value, re.meta);
                return try self.create(ast.Expr, .{
                    .raise_expr = .{
                        .meta = re.meta,
                        .value = do_raise_call,
                    },
                });
            },
            .type_annotated => |ta| {
                return try self.create(ast.Expr, .{
                    .type_annotated = .{
                        .meta = ta.meta,
                        .expr = if (self.isUnionWithFunction(ta.type_expr))
                            try self.desugarExprEscapingBoxedSlot(ta.expr)
                        else
                            try self.desugarExpr(ta.expr),
                        .type_expr = ta.type_expr,
                    },
                });
            },

            // ----- Leaf nodes — no recursion, no transformation.
            //       Listed explicitly so adding a new Expr variant
            //       triggers a switch-exhaustiveness compile error here
            //       and forces a deliberate decision instead of silently
            //       falling through `else => return expr`.

            .int_literal,
            .float_literal,
            .string_literal,
            .atom_literal,
            .bool_literal,
            .nil_literal,
            .var_ref,
            .struct_ref,
            .intrinsic,
            .attr_ref,
            .binary_literal,
            .function_ref,
            // Poison sentinel (Phase 4.b): a leaf parse-error placeholder —
            // pass it through untouched (the compile is already failing).
            .poison,
            => return expr,

            // ----- Macro-internal AST nodes — these are placeholders
            //       inside `quote { ... }` bodies and should NEVER be
            //       desugared. The macro engine consumes them.

            .quote_expr,
            .unquote_expr,
            .unquote_splicing_expr,
            => return expr,

            // ----- Control-flow forms expanded to `case` by the macro
            //       engine before desugaring runs. Reaching this point
            //       indicates a pipeline ordering bug, not a normal
            //       desugaring case — keep them passthrough as a
            //       defensive measure but flag for future tightening.

            .if_expr,
            .cond_expr,
            .receive_expr,
            => return expr,
        }
    }

    /// Expand struct update syntax: %Name{old | x: new_x}
    /// Looks up the struct definition to get all field names, then generates
    /// a complete struct init where unchanged fields use old.field_name.
    // ============================================================
    // Escaping closure → `struct __closure_N` + `impl Callable` desugar
    //
    // A capturing closure literal in an escaping position (struct-field
    // value, collection element, `fn`-typed return tail) is rewritten into
    // a boxed `Callable` existential. This mirrors the `pub error` desugar
    // (`desugarErrorDecl`): a synthesized struct + impl pair joins the
    // program, and the surface expression becomes a struct construction
    // that downstream HIR/IR auto-boxes (`maybeBoxAsProtocol`) wherever it
    // flows into a `protocol_box(Callable)` slot.
    //
    //   fn(x :: i64) -> i64 { x + n }      # captures `n`
    //
    // becomes
    //
    //   struct __closure_N { n :: i64 }
    //   pub impl Callable({i64}, i64) for __closure_N {
    //     fn call(self :: __closure_N, args :: {i64}) -> i64 {
    //       x = args.0          # one prelude binding per closure param
    //       x + self.n          # captures rewritten to self.<field>
    //     }
    //   }
    //
    // and the literal becomes `%__closure_N{ n: n }`. Capture-field
    // ordering is the deterministic first-reference order of the free
    // variables in the body (see `collectClosureCaptures`).
    // ============================================================

    /// Desugar an expression that occupies an escaping position. Sets the
    /// `closure_escapes` flag for the duration of the recursion so a
    /// capturing closure literal directly in this position is boxed as
    /// `Callable`, then restores the previous flag.
    fn desugarExprEscaping(self: *Desugarer, expr: *const ast.Expr) anyerror!*const ast.Expr {
        const saved = self.closure_escapes;
        self.closure_escapes = true;
        defer self.closure_escapes = saved;
        return self.desugarExpr(expr);
    }

    /// Desugar an expression in a BOXED-SLOT position — a struct-literal
    /// field value or a map value whose declared type is the boxed
    /// `Callable({A}, R)` representation of `fn(A) -> R`. A closure literal
    /// here is boxed as `Callable` regardless of capture (the slot has one
    /// representation, the `ProtocolBox`; a bare fn-ptr cannot fit it),
    /// exactly as a collection element is. Sets both `closure_escapes` and
    /// `closure_escapes_boxed_slot`; restores both afterward.
    fn desugarExprEscapingBoxedSlot(self: *Desugarer, expr: *const ast.Expr) anyerror!*const ast.Expr {
        const saved = self.closure_escapes;
        const saved_boxed_slot = self.closure_escapes_boxed_slot;
        self.closure_escapes = true;
        self.closure_escapes_boxed_slot = true;
        defer {
            self.closure_escapes = saved;
            self.closure_escapes_boxed_slot = saved_boxed_slot;
        }
        return self.desugarExpr(expr);
    }

    /// Where a closure goes, as the three flags say it.
    const EscapingPosition = struct { escapes: bool, collection: bool, boxed_slot: bool };

    /// Takes the flags off for a part of the program whose value does not go where
    /// the value around it goes. Returns them for `returnToPosition`.
    fn leaveEscapingPosition(self: *Desugarer) EscapingPosition {
        defer {
            self.closure_escapes = false;
            self.closure_escapes_collection = false;
            self.closure_escapes_boxed_slot = false;
        }
        return .{ .escapes = self.closure_escapes, .collection = self.closure_escapes_collection, .boxed_slot = self.closure_escapes_boxed_slot };
    }

    fn returnToPosition(self: *Desugarer, position: EscapingPosition) void {
        self.closure_escapes = position.escapes;
        self.closure_escapes_collection = position.collection;
        self.closure_escapes_boxed_slot = position.boxed_slot;
    }

    fn isClosureLiteral(expr: *const ast.Expr) bool {
        return switch (expr.*) {
            .anonymous_function => true,
            .type_annotated => |annotated| isClosureLiteral(annotated.expr),
            else => false,
        };
    }

    fn isOnlyName(expr: *const ast.Expr, name: ast.StringId) bool {
        return switch (expr.*) {
            .var_ref => |reference| reference.name == name,
            .type_annotated => |annotated| isOnlyName(annotated.expr, name),
            else => false,
        };
    }

    /// Whether some way through `clauses` gives a closure and another one nil, as
    /// far as the source shows it. `closure` is one more name for a closure.
    fn meetsNil(self: *const Desugarer, clauses: []const ast.CaseClause, closure: ?ast.StringId) bool {
        var ways: BranchWays = .{ .desugarer = self, .closure = closure };
        for (clauses) |clause| ways.add(clause.body);
        return ways.give_closure and ways.give_nil;
    }

    const BranchWays = struct {
        desugarer: *const Desugarer,
        closure: ?ast.StringId,
        give_closure: bool = false,
        give_nil: bool = false,

        /// Adds the way that goes through `stmts`.
        fn add(self: *BranchWays, stmts: []const ast.Stmt) void {
            if (stmts.len == 0 or stmts[stmts.len - 1] != .expr) return;
            const result = stmts[stmts.len - 1].expr;
            switch (result.*) {
                .nil_literal => self.give_nil = true,
                .block => |block| self.add(block.stmts),
                .case_expr => |inner| for (inner.clauses) |clause| self.add(clause.body),
                else => if (self.givesClosure(result, stmts)) {
                    self.give_closure = true;
                },
            }
        }

        /// Whether `expr`, which stands behind `stmts`, is a closure or a name for
        /// one.
        fn givesClosure(self: *const BranchWays, expr: *const ast.Expr, stmts: []const ast.Stmt) bool {
            return switch (expr.*) {
                .var_ref => |reference| self.isClosure(reference.name, stmts),
                .type_annotated => |annotated| self.givesClosure(annotated.expr, stmts),
                else => isClosureLiteral(expr),
            };
        }

        /// Whether `name` is a closure behind `stmts`, or before them.
        fn isClosure(self: *const BranchWays, name: ast.StringId, stmts: []const ast.Stmt) bool {
            var index = stmts.len;
            while (index > 0) {
                index -= 1;
                if (stmts[index] != .assignment) continue;
                const assignment = stmts[index].assignment;
                if (assignment.pattern.* == .bind and assignment.pattern.bind.name == name) return self.givesClosure(assignment.value, stmts[0..index]);
            }
            if (self.closure == name) return true;
            const names = self.desugarer.names.items;
            index = names.len;
            while (index > 0) {
                index -= 1;
                if (names[index].name == name) return names[index].is_closure;
            }
            return false;
        }
    };

    /// Desugars a block whose result goes to a boxed slot
    /// (`closure_escapes_boxed_slot`). Its other statements do not.
    fn desugarBlockInBoxedSlot(self: *Desugarer, stmts: []const ast.Stmt) anyerror![]const ast.Stmt {
        const position = self.leaveEscapingPosition();
        defer self.returnToPosition(position);
        return self.desugarStmts(stmts, .boxed_slot);
    }

    /// Desugar an expression in a heterogeneous-collection element
    /// position (list/tuple element, map value). A closure literal here is
    /// boxed as `Callable` regardless of capture so the collection's
    /// element type is uniform. Restores both escape flags afterward.
    fn desugarExprEscapingCollection(self: *Desugarer, expr: *const ast.Expr) anyerror!*const ast.Expr {
        const saved = self.closure_escapes;
        const saved_collection = self.closure_escapes_collection;
        self.closure_escapes = true;
        self.closure_escapes_collection = true;
        defer {
            self.closure_escapes = saved;
            self.closure_escapes_collection = saved_collection;
        }
        return self.desugarExpr(expr);
    }

    /// True iff `expr` is a `%__closure_N{...}` construction synthesized by
    /// `desugarEscapingClosure`. Recognized by the `__closure_` name
    /// prefix on a single-part struct reference.
    fn exprIsSynthesizedClosureStruct(self: *const Desugarer, expr: *const ast.Expr) bool {
        if (expr.* != .struct_expr) return false;
        const name = expr.struct_expr.struct_name;
        if (name.parts.len != 1) return false;
        return std.mem.startsWith(u8, self.interner.get(name.parts[name.parts.len - 1]), "__closure_");
    }

    /// Build the `Callable({P0, P1, ...}, R)` type expression that a boxed
    /// closure's slot must carry, from the closure's `fn(P0, P1) -> R` type
    /// expression. The argument tuple is the closure's parameter types
    /// (the empty tuple `{}` for a zero-arg closure — a genuine
    /// zero-element tuple distinct from `void`).
    fn callableTypeFromFunctionType(self: *Desugarer, fn_type: *const ast.TypeExpr) !*const ast.TypeExpr {
        const ft = fn_type.function;
        return self.buildCallableTypeExpr(ft.params, ft.return_type, fn_type.getMeta().span);
    }

    /// Construct a `Callable({args...}, result)` type expression. `args` is
    /// the closure parameter type list packed into a brace-tuple; `result`
    /// is the closure return type.
    fn buildCallableTypeExpr(
        self: *Desugarer,
        args: []const *const ast.TypeExpr,
        result: *const ast.TypeExpr,
        span: ast.SourceSpan,
    ) !*const ast.TypeExpr {
        const interner_mut: *ast.StringInterner = self.interner;
        const callable_id = try interner_mut.intern("Callable");
        const args_tuple = try self.create(ast.TypeExpr, .{
            .tuple = .{ .meta = .{ .span = span }, .elements = try self.allocSlice(*const ast.TypeExpr, args) },
        });
        const type_args = try self.allocSlice(*const ast.TypeExpr, &.{ args_tuple, result });
        return try self.create(ast.TypeExpr, .{
            .name = .{ .meta = .{ .span = span }, .name = callable_id, .args = type_args },
        });
    }

    /// Syntactic free-variable test: does the closure literal reference any
    /// value binding from an enclosing scope (a capture)? A closure with no
    /// captures is a bare code pointer with no environment to manage, so it
    /// stays on the direct path (Gap E / #201) and is never boxed.
    ///
    /// Conservative and sound: collects the closure's bound names (its
    /// parameters and its own `=` assignment bindings) and walks the body
    /// for `var_ref`s outside that set. Module/struct references are dotted
    /// (`Foo.bar`) or bare calls the desugar rewrites to `Kernel.bar`, so a
    /// surviving bare lowercase `var_ref` is a genuine captured value
    /// (Zap requires module qualification for cross-module functions).
    fn closureLiteralCaptures(self: *Desugarer, decl: *const ast.FunctionDecl) !bool {
        var captures: std.ArrayList(ast.StringId) = .empty;
        defer captures.deinit(self.allocator);
        try self.collectClosureCaptures(decl, &captures);
        return captures.items.len > 0;
    }

    /// Record a parameter's declared type into the capture-type
    /// environment, keyed by the bound name. Only a simple `bind` pattern
    /// (the common case `name :: Type`) contributes a typed entry;
    /// destructuring patterns bind component names whose individual types
    /// aren't directly available, so they are left to fall back to `any`.
    fn recordParamCaptureTypes(
        self: *Desugarer,
        pattern: *const ast.Pattern,
        type_annotation: ?*const ast.TypeExpr,
    ) !void {
        const ann = type_annotation orelse return;
        switch (pattern.*) {
            .bind => |b| try self.capture_type_env.put(self.allocator, b.name, ann),
            .paren => |p| try self.recordParamCaptureTypes(p.inner, ann),
            else => {},
        }
    }

    /// Collect the free variables (captures) of a closure literal in
    /// deterministic first-reference order. A name is a capture iff it is
    /// referenced by a `var_ref` in the body and is neither one of the
    /// closure's parameters nor a name the body itself binds via `=`.
    /// Names already collected are skipped so each capture appears once.
    fn collectClosureCaptures(
        self: *Desugarer,
        decl: *const ast.FunctionDecl,
        captures: *std.ArrayList(ast.StringId),
    ) !void {
        if (decl.clauses.len == 0) return;
        const clause = decl.clauses[0];
        // Names bound inside the closure (not captures): its parameters
        // plus any locals it binds via `=`. Built per-closure.
        var bound = std.AutoHashMap(ast.StringId, void).init(self.allocator);
        defer bound.deinit();
        for (clause.params) |param| {
            try self.collectPatternBindings(param.pattern, &bound);
        }
        const body = clause.body orelse return;
        for (body) |stmt| {
            try self.collectStmtBoundNames(stmt, &bound);
        }
        for (body) |stmt| {
            try self.collectStmtCaptures(stmt, &bound, captures);
        }
    }

    /// Record every binding name introduced by a pattern (a `bind`, or the
    /// sub-patterns of tuple/list/cons/struct/binary/paren/pin patterns).
    fn collectPatternBindings(
        self: *Desugarer,
        pattern: *const ast.Pattern,
        bound: *std.AutoHashMap(ast.StringId, void),
    ) anyerror!void {
        switch (pattern.*) {
            .bind => |b| try bound.put(b.name, {}),
            .wildcard, .literal => {},
            .tuple => |t| for (t.elements) |sub| try self.collectPatternBindings(sub, bound),
            .list => |l| for (l.elements) |sub| try self.collectPatternBindings(sub, bound),
            .list_cons => |lc| {
                for (lc.heads) |sub| try self.collectPatternBindings(sub, bound);
                try self.collectPatternBindings(lc.tail, bound);
            },
            .map => |m| for (m.fields) |field| try self.collectPatternBindings(field.value, bound),
            .struct_pattern => |sp| for (sp.fields) |field| try self.collectPatternBindings(field.pattern, bound),
            .pin => {},
            .paren => |p| try self.collectPatternBindings(p.inner, bound),
            .binary => |bp| for (bp.segments) |seg| {
                if (seg.value == .pattern) try self.collectPatternBindings(seg.value.pattern, bound);
            },
            .tagged_union_variant => |tv| if (tv.payload) |payload| try self.collectPatternBindings(payload, bound),
        }
    }

    /// Record names a statement binds: assignment LHS patterns and nested
    /// closure-free `=` bindings. (A nested closure introduces its own
    /// scope; its parameters are not visible to the outer body, so they
    /// are not added here — only the outer assignment LHS names are.)
    fn collectStmtBoundNames(
        self: *Desugarer,
        stmt: ast.Stmt,
        bound: *std.AutoHashMap(ast.StringId, void),
    ) anyerror!void {
        switch (stmt) {
            .assignment => |assign| try self.collectPatternBindings(assign.pattern, bound),
            else => {},
        }
    }

    /// Walk a statement collecting captured `var_ref`s (those outside
    /// `bound`).
    fn collectStmtCaptures(
        self: *Desugarer,
        stmt: ast.Stmt,
        bound: *std.AutoHashMap(ast.StringId, void),
        captures: *std.ArrayList(ast.StringId),
    ) anyerror!void {
        switch (stmt) {
            .expr => |e| try self.collectExprCaptures(e, bound, captures),
            .assignment => |assign| try self.collectExprCaptures(assign.value, bound, captures),
            else => {},
        }
    }

    /// Walk an expression collecting captured `var_ref`s. A bare
    /// `var_ref` whose name is not in `bound` is appended to `captures`
    /// (once). Nested closures are walked with their own parameters added
    /// to a forked `bound` set so the inner closure's params do not count
    /// as outer captures, while a free variable the inner closure pulls
    /// from the OUTER scope is still recorded as an outer capture.
    fn collectExprCaptures(
        self: *Desugarer,
        expr: *const ast.Expr,
        bound: *std.AutoHashMap(ast.StringId, void),
        captures: *std.ArrayList(ast.StringId),
    ) anyerror!void {
        switch (expr.*) {
            .var_ref => |vr| {
                if (bound.contains(vr.name)) return;
                for (captures.items) |existing| {
                    if (existing == vr.name) return;
                }
                try captures.append(self.allocator, vr.name);
            },
            .binary_op => |bo| {
                try self.collectExprCaptures(bo.lhs, bound, captures);
                try self.collectExprCaptures(bo.rhs, bound, captures);
            },
            .unary_op => |uo| try self.collectExprCaptures(uo.operand, bound, captures),
            .call => |call| {
                try self.collectExprCaptures(call.callee, bound, captures);
                for (call.args) |arg| try self.collectExprCaptures(arg, bound, captures);
            },
            .field_access => |fa| try self.collectExprCaptures(fa.object, bound, captures),
            .pipe => |pe| {
                try self.collectExprCaptures(pe.lhs, bound, captures);
                try self.collectExprCaptures(pe.rhs, bound, captures);
            },
            .unwrap => |uw| try self.collectExprCaptures(uw.expr, bound, captures),
            .tuple => |te| for (te.elements) |elem| try self.collectExprCaptures(elem, bound, captures),
            .list => |le| for (le.elements) |elem| try self.collectExprCaptures(elem, bound, captures),
            .list_cons_expr => |lce| {
                try self.collectExprCaptures(lce.head, bound, captures);
                try self.collectExprCaptures(lce.tail, bound, captures);
            },
            .map => |me| {
                if (me.update_source) |src| try self.collectExprCaptures(src, bound, captures);
                for (me.fields) |field| {
                    try self.collectExprCaptures(field.key, bound, captures);
                    try self.collectExprCaptures(field.value, bound, captures);
                }
            },
            .struct_expr => |se| {
                if (se.update_source) |src| try self.collectExprCaptures(src, bound, captures);
                for (se.fields) |field| try self.collectExprCaptures(field.value, bound, captures);
            },
            .range => |re| {
                try self.collectExprCaptures(re.start, bound, captures);
                try self.collectExprCaptures(re.end, bound, captures);
                if (re.step) |s| try self.collectExprCaptures(s, bound, captures);
            },
            .if_expr => |ie| {
                try self.collectExprCaptures(ie.condition, bound, captures);
                for (ie.then_block) |stmt| try self.collectStmtCaptures(stmt, bound, captures);
                if (ie.else_block) |eb| for (eb) |stmt| try self.collectStmtCaptures(stmt, bound, captures);
            },
            .case_expr => |ce| {
                try self.collectExprCaptures(ce.scrutinee, bound, captures);
                for (ce.clauses) |clause| {
                    if (clause.guard) |g| try self.collectExprCaptures(g, bound, captures);
                    for (clause.body) |stmt| try self.collectStmtCaptures(stmt, bound, captures);
                }
            },
            .block => |blk| for (blk.stmts) |stmt| try self.collectStmtCaptures(stmt, bound, captures),
            .anonymous_function => |anon| {
                // Walk the nested closure with its parameters added to a
                // forked bound set so its own params are not outer
                // captures, but free variables it pulls from the outer
                // scope still register as outer captures.
                if (anon.decl.clauses.len == 0) return;
                const inner = anon.decl.clauses[0];
                var inner_bound = try bound.clone();
                defer inner_bound.deinit();
                for (inner.params) |param| try self.collectPatternBindings(param.pattern, &inner_bound);
                if (inner.body) |inner_body| {
                    for (inner_body) |stmt| try self.collectStmtBoundNames(stmt, &inner_bound);
                    for (inner_body) |stmt| try self.collectStmtCaptures(stmt, &inner_bound, captures);
                }
            },
            .type_annotated => |ta| try self.collectExprCaptures(ta.expr, bound, captures),
            .error_pipe => |ep| try self.collectExprCaptures(ep.chain, bound, captures),
            .try_rescue => |tr| {
                for (tr.body) |stmt| try self.collectStmtCaptures(stmt, bound, captures);
                for (tr.rescue_clauses) |clause| {
                    for (clause.body) |stmt| try self.collectStmtCaptures(stmt, bound, captures);
                }
                if (tr.after_block) |after| for (after) |stmt| try self.collectStmtCaptures(stmt, bound, captures);
            },
            .raise_expr => |re| try self.collectExprCaptures(re.value, bound, captures),
            // Literals, struct/function/attr references, intrinsics, quote
            // forms, and poison carry no captured value variables.
            else => {},
        }
    }

    /// Rewrite a capturing closure literal into a boxed `Callable`
    /// existential: synthesize `struct __closure_N { <captures> }` +
    /// `pub impl Callable({params}, ret) for __closure_N { fn call(...) }`,
    /// register both with the program, and return the
    /// `%__closure_N{ field: capturedVar, ... }` construction expression.
    fn desugarEscapingClosure(self: *Desugarer, anon: ast.AnonymousFunctionExpr) anyerror!*const ast.Expr {
        const interner_mut: *ast.StringInterner = self.interner;
        const decl = anon.decl;
        const span = anon.meta.span;
        if (decl.clauses.len == 0) {
            @panic("desugarEscapingClosure: closure literal has no clause");
        }
        const clause = decl.clauses[0];

        // ----- 1. Determine captures (deterministic first-reference order).
        var captures: std.ArrayList(ast.StringId) = .empty;
        defer captures.deinit(self.allocator);
        try self.collectClosureCaptures(decl, &captures);

        // ----- 2. Resolve param types and the return type. A closure
        // literal carries `:: T` annotations on every parameter and a
        // `-> R` return type (the surface form `fn(x :: A) -> R { ... }`).
        // When an annotation is absent we fall back to `any` so the impl is
        // still well-formed; the type checker then refines via inference.
        const param_types = try self.allocator.alloc(*const ast.TypeExpr, clause.params.len);
        for (clause.params, 0..) |param, idx| {
            param_types[idx] = param.type_annotation orelse try self.anyTypeExpr(span);
        }
        const return_type = clause.return_type orelse try self.anyTypeExpr(span);

        // ----- 3. Synthesize the closure struct name `__closure_N`.
        const closure_index = takeNextIndex(&self.counters().closure);
        const struct_name_text = try std.fmt.allocPrint(self.allocator, "__closure_{d}", .{closure_index});
        const struct_name_id = try interner_mut.intern(struct_name_text);
        const struct_name: ast.StructName = .{
            .parts = try self.allocSlice(ast.StringId, &.{struct_name_id}),
            .span = span,
        };

        // ----- 4. Build the struct's capture fields (one per captured
        // variable, in capture order). Each field's type is the captured
        // binding's type; the desugar cannot resolve types, so each field
        // is annotated `any` and the type checker infers the concrete
        // capture type from the construction site's argument. Deterministic
        // ordering is the capture-collection order.
        const fields = try self.allocator.alloc(ast.StructFieldDecl, captures.items.len);
        for (captures.items, 0..) |capture_name, idx| {
            // Type each capture field from the enclosing scope's declared
            // type for that binding when known (a concrete type the
            // codegen can lay out); fall back to `any` otherwise (the
            // type checker then backfills the field type from the single
            // construction site — see `backfillClosureFieldType`).
            const field_type = self.capture_type_env.get(capture_name) orelse try self.anyTypeExpr(span);
            fields[idx] = .{
                .meta = .{ .span = span },
                .name = capture_name,
                .type_expr = field_type,
                .default = null,
            };
        }

        // ----- 5. Build the `call` method body:
        //   - one prelude binding `p_i = args.<i>` per closure parameter,
        //     so the original body's parameter references resolve unchanged;
        //   - the original body with captured `var_ref`s rewritten to
        //     `self.<field>` (params are already in scope via the prelude).
        const args_name_id = try interner_mut.intern("args");
        const self_name_id = try interner_mut.intern("self");
        var capture_set = std.AutoHashMap(ast.StringId, void).init(self.allocator);
        defer capture_set.deinit();
        for (captures.items) |capture_name| try capture_set.put(capture_name, {});

        var call_body: std.ArrayList(ast.Stmt) = .empty;
        // Prelude: bind each parameter name to its tuple slot. Only
        // `bind`-pattern params get a prelude binding; a non-bind param
        // pattern (destructuring) is bound directly against the tuple slot
        // value via an assignment whose LHS is the original pattern.
        for (clause.params, 0..) |param, idx| {
            const slot = try self.tupleIndexAccess(args_name_id, idx, span);
            try call_body.append(self.allocator, .{
                .assignment = try self.create(ast.Assignment, .{
                    .meta = .{ .span = span },
                    .pattern = param.pattern,
                    .value = slot,
                }),
            });
        }
        const original_body = clause.body orelse &[_]ast.Stmt{};
        for (original_body) |stmt| {
            try call_body.append(self.allocator, try self.rewriteCaptureStmt(stmt, self_name_id, &capture_set));
        }

        // ----- 6. The `call` method signature:
        //   pub fn call(self :: __closure_N, args :: {P0, P1, ...}) -> R
        const self_type = try self.create(ast.TypeExpr, .{
            .name = .{ .meta = .{ .span = span }, .name = struct_name_id, .args = &.{} },
        });
        const args_tuple_type = try self.create(ast.TypeExpr, .{
            .tuple = .{ .meta = .{ .span = span }, .elements = try self.allocSlice(*const ast.TypeExpr, param_types) },
        });
        const self_param: ast.Param = .{
            .meta = .{ .span = span },
            .pattern = try self.create(ast.Pattern, .{ .bind = .{ .meta = .{ .span = span }, .name = self_name_id } }),
            .type_annotation = self_type,
            .ownership = .shared,
            .ownership_explicit = false,
            .default = null,
        };
        const args_param: ast.Param = .{
            .meta = .{ .span = span },
            .pattern = try self.create(ast.Pattern, .{ .bind = .{ .meta = .{ .span = span }, .name = args_name_id } }),
            .type_annotation = args_tuple_type,
            .ownership = .shared,
            .ownership_explicit = false,
            .default = null,
        };
        const call_name_id = try interner_mut.intern("call");
        const call_clauses = try self.allocator.alloc(ast.FunctionClause, 1);
        // The synthesized `call` method BODY is a fresh function body, NOT
        // the outer escaping position that triggered this boxing. Reset the
        // escape flags while desugaring it so an inner closure bound to a
        // LOCAL inside the body (`adder = fn(y){...}; adder(x)`) is NOT
        // spuriously boxed by the OUTER closure's still-set
        // `closure_escapes`/`closure_escapes_boxed_slot`/`..._collection`
        // flags — it stays on the #201/Gap E direct path (its own position
        // inside the method body re-derives whether it escapes). Without the
        // reset the inner closure boxed to a `__closure_N` while its
        // direct-call site expected a `{call_fn, env}` struct, a
        // representation mismatch ("no field 'call_fn' in struct
        // '__closure_N'").
        const position = self.leaveEscapingPosition();
        const desugared_call_body = try self.desugarBlock(try call_body.toOwnedSlice(self.allocator));
        self.returnToPosition(position);
        call_clauses[0] = .{
            .meta = .{ .span = span },
            .params = try self.allocSlice(ast.Param, &.{ self_param, args_param }),
            .return_type = return_type,
            .refinement = null,
            .type_bounds = clause.type_bounds,
            .body = desugared_call_body,
            .raises = clause.raises,
        };
        const call_decl = try self.create(ast.FunctionDecl, .{
            .meta = .{ .span = span },
            .name = call_name_id,
            .name_expr = null,
            .clauses = call_clauses,
            .visibility = .public,
        });

        // ----- 7. Emit the synthesized struct declaration into the
        // pending list (flushed into `program.structs`).
        const struct_value: ast.StructDecl = .{
            .meta = .{ .span = span },
            .name = struct_name,
            .parent = null,
            .type_params = &.{},
            .items = &.{},
            .fields = fields,
            .is_private = false,
        };
        try self.pending_closure_structs.append(self.allocator, struct_value);

        // ----- 8. Emit the `pub impl Callable({...}, R) for __closure_N`.
        const callable_proto_id = try interner_mut.intern("Callable");
        const callable_proto_parts = try self.allocSlice(ast.StringId, &.{callable_proto_id});
        const proto_args_tuple = try self.create(ast.TypeExpr, .{
            .tuple = .{ .meta = .{ .span = span }, .elements = try self.allocSlice(*const ast.TypeExpr, param_types) },
        });
        const proto_type_args = try self.allocSlice(*const ast.TypeExpr, &.{ proto_args_tuple, return_type });
        const impl_fns = try self.allocator.alloc(*const ast.FunctionDecl, 1);
        impl_fns[0] = call_decl;
        const impl_decl = try self.create(ast.ImplDecl, .{
            .meta = .{ .span = span },
            .protocol_name = .{ .parts = callable_proto_parts, .span = span },
            .protocol_type_args = proto_type_args,
            .target_type = struct_name,
            .type_params = &.{},
            .functions = impl_fns,
            .is_private = false,
        });
        try self.pending_closure_impls.append(self.allocator, .{ .impl_decl = impl_decl });

        // ----- 9. Build the `%__closure_N{ field: capturedVar, ... }`
        // construction expression. Each field value is a `var_ref` to the
        // captured variable in the ENCLOSING scope (where the closure
        // literal appeared), so the capture is read at construction time.
        const struct_fields = try self.allocator.alloc(ast.StructField, captures.items.len);
        for (captures.items, 0..) |capture_name, idx| {
            struct_fields[idx] = .{
                .name = capture_name,
                .value = try self.create(ast.Expr, .{
                    .var_ref = .{ .meta = .{ .span = span }, .name = capture_name },
                }),
            };
        }
        return try self.create(ast.Expr, .{
            .struct_expr = .{
                .meta = .{ .span = span },
                .struct_name = struct_name,
                .type_args = &.{},
                .type_args_parens_present = false,
                .update_source = null,
                .fields = struct_fields,
            },
        });
    }

    /// Build an `any` type expression at `span`.
    fn anyTypeExpr(self: *Desugarer, span: ast.SourceSpan) !*const ast.TypeExpr {
        const interner_mut: *ast.StringInterner = self.interner;
        const any_id = try interner_mut.intern("any");
        return try self.create(ast.TypeExpr, .{
            .name = .{ .meta = .{ .span = span }, .name = any_id, .args = &.{} },
        });
    }

    /// Build the tuple-slot access expression `args.<index>` — a
    /// `field_access` whose field name is the decimal index, matching how
    /// tuple element access is written and lowered (`tuple.0`, `tuple.1`).
    fn tupleIndexAccess(self: *Desugarer, tuple_name: ast.StringId, index: usize, span: ast.SourceSpan) !*const ast.Expr {
        const interner_mut: *ast.StringInterner = self.interner;
        const index_text = try std.fmt.allocPrint(self.allocator, "{d}", .{index});
        defer self.allocator.free(index_text);
        const index_field_id = try interner_mut.intern(index_text);
        const tuple_ref = try self.create(ast.Expr, .{
            .var_ref = .{ .meta = .{ .span = span }, .name = tuple_name },
        });
        return try self.create(ast.Expr, .{
            .field_access = .{ .meta = .{ .span = span }, .object = tuple_ref, .field = index_field_id },
        });
    }

    /// Rewrite every captured `var_ref` in a statement to `self.<name>`,
    /// leaving all other structure intact. Used to lower a closure body
    /// into its `Callable.call` method, where captures live on the
    /// `self` receiver as fields.
    fn rewriteCaptureStmt(
        self: *Desugarer,
        stmt: ast.Stmt,
        self_name: ast.StringId,
        capture_set: *const std.AutoHashMap(ast.StringId, void),
    ) anyerror!ast.Stmt {
        return switch (stmt) {
            .expr => |e| .{ .expr = try self.rewriteCaptureExpr(e, self_name, capture_set) },
            .assignment => |assign| .{
                .assignment = try self.create(ast.Assignment, .{
                    .meta = assign.meta,
                    .pattern = assign.pattern,
                    .value = try self.rewriteCaptureExpr(assign.value, self_name, capture_set),
                }),
            },
            else => stmt,
        };
    }

    /// Rewrite captured `var_ref`s in an expression to `self.<name>` field
    /// accesses. Recurses through the full expression surface. Nested
    /// closures are walked so a capture shared with an inner closure is
    /// also rewritten (the inner closure, if it escapes, is independently
    /// desugared on a later pass over the rewritten body).
    fn rewriteCaptureExpr(
        self: *Desugarer,
        expr: *const ast.Expr,
        self_name: ast.StringId,
        capture_set: *const std.AutoHashMap(ast.StringId, void),
    ) anyerror!*const ast.Expr {
        switch (expr.*) {
            .var_ref => |vr| {
                if (!capture_set.contains(vr.name)) return expr;
                const self_ref = try self.create(ast.Expr, .{
                    .var_ref = .{ .meta = vr.meta, .name = self_name },
                });
                return try self.create(ast.Expr, .{
                    .field_access = .{ .meta = vr.meta, .object = self_ref, .field = vr.name },
                });
            },
            .binary_op => |bo| return try self.create(ast.Expr, .{
                .binary_op = .{
                    .meta = bo.meta,
                    .op = bo.op,
                    .lhs = try self.rewriteCaptureExpr(bo.lhs, self_name, capture_set),
                    .rhs = try self.rewriteCaptureExpr(bo.rhs, self_name, capture_set),
                },
            }),
            .unary_op => |uo| return try self.create(ast.Expr, .{
                .unary_op = .{
                    .meta = uo.meta,
                    .op = uo.op,
                    .operand = try self.rewriteCaptureExpr(uo.operand, self_name, capture_set),
                },
            }),
            .call => |call| {
                const new_args = try self.allocator.alloc(*const ast.Expr, call.args.len);
                for (call.args, 0..) |arg, idx| {
                    new_args[idx] = try self.rewriteCaptureExpr(arg, self_name, capture_set);
                }
                return try self.create(ast.Expr, .{
                    .call = .{
                        .meta = call.meta,
                        .callee = try self.rewriteCaptureExpr(call.callee, self_name, capture_set),
                        .args = new_args,
                    },
                });
            },
            .field_access => |fa| return try self.create(ast.Expr, .{
                .field_access = .{
                    .meta = fa.meta,
                    .object = try self.rewriteCaptureExpr(fa.object, self_name, capture_set),
                    .field = fa.field,
                },
            }),
            .pipe => |pe| return try self.create(ast.Expr, .{
                .pipe = .{
                    .meta = pe.meta,
                    .lhs = try self.rewriteCaptureExpr(pe.lhs, self_name, capture_set),
                    .rhs = try self.rewriteCaptureExpr(pe.rhs, self_name, capture_set),
                },
            }),
            .unwrap => |uw| return try self.create(ast.Expr, .{
                .unwrap = .{ .meta = uw.meta, .expr = try self.rewriteCaptureExpr(uw.expr, self_name, capture_set) },
            }),
            .tuple => |te| {
                const new_elements = try self.allocator.alloc(*const ast.Expr, te.elements.len);
                for (te.elements, 0..) |elem, idx| new_elements[idx] = try self.rewriteCaptureExpr(elem, self_name, capture_set);
                return try self.create(ast.Expr, .{ .tuple = .{ .meta = te.meta, .elements = new_elements } });
            },
            .list => |le| {
                const new_elements = try self.allocator.alloc(*const ast.Expr, le.elements.len);
                for (le.elements, 0..) |elem, idx| new_elements[idx] = try self.rewriteCaptureExpr(elem, self_name, capture_set);
                return try self.create(ast.Expr, .{ .list = .{ .meta = le.meta, .elements = new_elements } });
            },
            .list_cons_expr => |lce| return try self.create(ast.Expr, .{
                .list_cons_expr = .{
                    .meta = lce.meta,
                    .head = try self.rewriteCaptureExpr(lce.head, self_name, capture_set),
                    .tail = try self.rewriteCaptureExpr(lce.tail, self_name, capture_set),
                },
            }),
            .map => |me| {
                const new_fields = try self.allocator.alloc(ast.MapField, me.fields.len);
                for (me.fields, 0..) |field, idx| new_fields[idx] = .{
                    .key = try self.rewriteCaptureExpr(field.key, self_name, capture_set),
                    .value = try self.rewriteCaptureExpr(field.value, self_name, capture_set),
                };
                return try self.create(ast.Expr, .{
                    .map = .{
                        .meta = me.meta,
                        .update_source = if (me.update_source) |src| try self.rewriteCaptureExpr(src, self_name, capture_set) else null,
                        .fields = new_fields,
                    },
                });
            },
            .struct_expr => |se| {
                const new_fields = try self.allocator.alloc(ast.StructField, se.fields.len);
                for (se.fields, 0..) |field, idx| new_fields[idx] = .{
                    .name = field.name,
                    .value = try self.rewriteCaptureExpr(field.value, self_name, capture_set),
                };
                return try self.create(ast.Expr, .{
                    .struct_expr = .{
                        .meta = se.meta,
                        .struct_name = se.struct_name,
                        .type_args = se.type_args,
                        .type_args_parens_present = se.type_args_parens_present,
                        .update_source = if (se.update_source) |src| try self.rewriteCaptureExpr(src, self_name, capture_set) else null,
                        .fields = new_fields,
                    },
                });
            },
            .range => |re| return try self.create(ast.Expr, .{
                .range = .{
                    .meta = re.meta,
                    .start = try self.rewriteCaptureExpr(re.start, self_name, capture_set),
                    .end = try self.rewriteCaptureExpr(re.end, self_name, capture_set),
                    .step = if (re.step) |s| try self.rewriteCaptureExpr(s, self_name, capture_set) else null,
                },
            }),
            .if_expr => |ie| return try self.create(ast.Expr, .{
                .if_expr = .{
                    .meta = ie.meta,
                    .condition = try self.rewriteCaptureExpr(ie.condition, self_name, capture_set),
                    .then_block = try self.rewriteCaptureBlock(ie.then_block, self_name, capture_set),
                    .else_block = if (ie.else_block) |eb| try self.rewriteCaptureBlock(eb, self_name, capture_set) else null,
                },
            }),
            .case_expr => |ce| {
                const new_clauses = try self.allocator.alloc(ast.CaseClause, ce.clauses.len);
                for (ce.clauses, 0..) |clause, idx| new_clauses[idx] = .{
                    .meta = clause.meta,
                    .pattern = clause.pattern,
                    .type_annotation = clause.type_annotation,
                    .guard = if (clause.guard) |g| try self.rewriteCaptureExpr(g, self_name, capture_set) else null,
                    .body = try self.rewriteCaptureBlock(clause.body, self_name, capture_set),
                };
                return try self.create(ast.Expr, .{
                    .case_expr = .{
                        .meta = ce.meta,
                        .scrutinee = try self.rewriteCaptureExpr(ce.scrutinee, self_name, capture_set),
                        .clauses = new_clauses,
                        // Preserve the P2-J4 `receive` marker across the
                        // capture rewrite (see the main desugar pass).
                        .receive_lowering = ce.receive_lowering,
                    },
                });
            },
            .block => |blk| return try self.create(ast.Expr, .{
                .block = .{ .meta = blk.meta, .stmts = try self.rewriteCaptureBlock(blk.stmts, self_name, capture_set) },
            }),
            .anonymous_function => |anon| {
                // Rewrite captures the inner closure shares from the outer
                // scope. The inner closure's own params shadow; a captured
                // name that the inner closure rebinds as a param must NOT
                // be rewritten there. Fork the capture set minus the inner
                // params.
                if (anon.decl.clauses.len == 0) return expr;
                const inner = anon.decl.clauses[0];
                var inner_captures = try capture_set.clone();
                defer inner_captures.deinit();
                for (inner.params) |param| try self.removePatternBindingsFromSet(param.pattern, &inner_captures);
                const new_body: ?[]const ast.Stmt = if (inner.body) |b|
                    try self.rewriteCaptureBlock(b, self_name, &inner_captures)
                else
                    null;
                const new_clauses = try self.allocator.alloc(ast.FunctionClause, anon.decl.clauses.len);
                new_clauses[0] = .{
                    .meta = inner.meta,
                    .params = inner.params,
                    .return_type = inner.return_type,
                    .refinement = inner.refinement,
                    .type_bounds = inner.type_bounds,
                    .body = new_body,
                    .raises = inner.raises,
                };
                for (anon.decl.clauses[1..], 1..) |c, idx| new_clauses[idx] = c;
                // Copy the whole declaration so every field this rewrite
                // does not touch — provenance included — survives.
                var rewritten_decl = anon.decl.*;
                rewritten_decl.clauses = new_clauses;
                const new_decl = try self.create(ast.FunctionDecl, rewritten_decl);
                return try self.create(ast.Expr, .{
                    .anonymous_function = .{ .meta = anon.meta, .decl = new_decl },
                });
            },
            .type_annotated => |ta| return try self.create(ast.Expr, .{
                .type_annotated = .{
                    .meta = ta.meta,
                    .expr = try self.rewriteCaptureExpr(ta.expr, self_name, capture_set),
                    .type_expr = ta.type_expr,
                },
            }),
            .raise_expr => |re| return try self.create(ast.Expr, .{
                .raise_expr = .{ .meta = re.meta, .value = try self.rewriteCaptureExpr(re.value, self_name, capture_set), .wrap_string = re.wrap_string },
            }),
            // Literals, references that cannot name a captured value
            // (struct_ref, function_ref, attr_ref), intrinsics, quote
            // forms, error-pipe/try-rescue (not produced inside a closure
            // body before this pass), and poison are returned unchanged.
            else => return expr,
        }
    }

    /// Rewrite captures in a statement block.
    fn rewriteCaptureBlock(
        self: *Desugarer,
        stmts: []const ast.Stmt,
        self_name: ast.StringId,
        capture_set: *const std.AutoHashMap(ast.StringId, void),
    ) anyerror![]const ast.Stmt {
        const new_stmts = try self.allocator.alloc(ast.Stmt, stmts.len);
        for (stmts, 0..) |stmt, idx| {
            new_stmts[idx] = try self.rewriteCaptureStmt(stmt, self_name, capture_set);
        }
        return new_stmts;
    }

    /// Remove every binding a pattern introduces from a capture set — used
    /// so a nested closure's own parameters shadow outer captures of the
    /// same name during capture rewriting.
    fn removePatternBindingsFromSet(
        self: *Desugarer,
        pattern: *const ast.Pattern,
        set: *std.AutoHashMap(ast.StringId, void),
    ) anyerror!void {
        switch (pattern.*) {
            .bind => |b| _ = set.remove(b.name),
            .wildcard, .literal => {},
            .tuple => |t| for (t.elements) |sub| try self.removePatternBindingsFromSet(sub, set),
            .list => |l| for (l.elements) |sub| try self.removePatternBindingsFromSet(sub, set),
            .list_cons => |lc| {
                for (lc.heads) |sub| try self.removePatternBindingsFromSet(sub, set);
                try self.removePatternBindingsFromSet(lc.tail, set);
            },
            .map => |m| for (m.fields) |field| try self.removePatternBindingsFromSet(field.value, set),
            .struct_pattern => |sp| for (sp.fields) |field| try self.removePatternBindingsFromSet(field.pattern, set),
            .pin => {},
            .paren => |p| try self.removePatternBindingsFromSet(p.inner, set),
            .binary => |bp| for (bp.segments) |seg| {
                if (seg.value == .pattern) try self.removePatternBindingsFromSet(seg.value.pattern, set);
            },
            .tagged_union_variant => |tv| if (tv.payload) |payload| try self.removePatternBindingsFromSet(payload, set),
        }
    }

    /// Write an update (`%Name{source | field: value}`) out as a literal that
    /// sets every field of the struct: the new values as they are written, which
    /// is the order they run in, then copies of the source's other fields. An
    /// update of a struct that is not found stays an update, which the type
    /// checker refuses.
    fn desugarStructUpdate(
        self: *Desugarer,
        original: ast.StructExpr,
        source: *const ast.Expr,
        override_fields: []const ast.StructField,
    ) anyerror!*const ast.Expr {
        var literal = original;
        const struct_decl = (try self.findStructDecl(original.struct_name)) orelse {
            literal.update_source = source;
            literal.fields = override_fields;
            return try self.create(ast.Expr, .{ .struct_expr = literal });
        };

        const declared = try self.collectAllStructFields(struct_decl);
        defer declared.deinit(self.allocator);

        var all_fields: std.ArrayList(ast.StructField) = .empty;
        errdefer all_fields.deinit(self.allocator);
        try all_fields.appendSlice(self.allocator, override_fields);
        for (declared.fields) |field| {
            const is_set = for (override_fields) |override| {
                if (override.name == field.name) break true;
            } else false;
            if (is_set) continue;
            try all_fields.append(self.allocator, .{
                .name = field.name,
                .value = try self.create(ast.Expr, .{
                    .field_access = .{ .meta = original.meta, .object = source, .field = field.name },
                }),
            });
        }

        literal.update_source = null;
        literal.fields = try all_fields.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(literal.fields);
        return try self.create(ast.Expr, .{ .struct_expr = literal });
    }

    const CollectedStructFields = struct {
        fields: []const ast.StructFieldDecl,
        is_owned: bool,

        fn borrowed(fields: []const ast.StructFieldDecl) CollectedStructFields {
            return .{ .fields = fields, .is_owned = false };
        }

        fn owned(fields: []const ast.StructFieldDecl) CollectedStructFields {
            return .{ .fields = fields, .is_owned = true };
        }

        fn deinit(self: CollectedStructFields, allocator: std.mem.Allocator) void {
            if (self.is_owned) allocator.free(self.fields);
        }
    };

    /// The declaration of the struct that source means by `struct_name`.
    fn findStructDecl(self: *const Desugarer, struct_name: ast.StructName) !?*const ast.StructDecl {
        const graph = self.graph orelse return null;
        const type_id = (try graph.resolveTypeByStructName(self.allocator, self.interner, struct_name)) orelse return null;
        return switch (graph.types.items[type_id].kind) {
            .struct_type => |struct_decl| struct_decl,
            else => null,
        };
    }

    /// Collect ALL fields for a struct, including inherited fields from
    /// the extends chain. Returns fields in order: parent fields first,
    /// then own fields (matching the TypeStore's field ordering). A field that
    /// the struct declares again is the parent's.
    fn collectAllStructFields(self: *const Desugarer, decl: *const ast.StructDecl) !CollectedStructFields {
        const graph = self.graph orelse return CollectedStructFields.borrowed(decl.fields);
        const parent_decl = (try graph.parentStruct(self.allocator, self.interner, decl)) orelse
            return CollectedStructFields.borrowed(decl.fields);

        const inherited = try self.collectAllStructFields(parent_decl);
        defer inherited.deinit(self.allocator);
        var fields: std.ArrayList(ast.StructFieldDecl) = .empty;
        errdefer fields.deinit(self.allocator);
        try fields.appendSlice(self.allocator, inherited.fields);
        for (decl.fields) |field| {
            const is_inherited = for (inherited.fields) |inherited_field| {
                if (inherited_field.name == field.name) break true;
            } else false;
            if (!is_inherited) try fields.append(self.allocator, field);
        }
        return CollectedStructFields.owned(try fields.toOwnedSlice(self.allocator));
    }

    // ============================================================
    // Unwrap desugaring: expr! → case expr { {:ok, v} -> v, {:error, e} -> panic(e) }
    // ============================================================

    fn desugarUnwrap(self: *Desugarer, inner: *const ast.Expr, meta: ast.NodeMeta) !*const ast.Expr {
        const v_name = try self.interner.intern("__unwrap_val");
        const e_name = try self.interner.intern("__unwrap_err");
        const ok_name = try self.interner.intern("ok");
        const error_name = try self.interner.intern("error");

        // Pattern {:ok, v}
        const ok_pattern = try self.create(ast.Pattern, .{
            .tuple = .{
                .meta = meta,
                .elements = try self.allocSlice(*const ast.Pattern, &.{
                    try self.create(ast.Pattern, .{ .literal = .{ .atom = .{ .meta = meta, .value = ok_name } } }),
                    try self.create(ast.Pattern, .{ .bind = .{ .meta = meta, .name = v_name } }),
                }),
            },
        });

        // Pattern {:error, e}
        const error_pattern = try self.create(ast.Pattern, .{
            .tuple = .{
                .meta = meta,
                .elements = try self.allocSlice(*const ast.Pattern, &.{
                    try self.create(ast.Pattern, .{ .literal = .{ .atom = .{ .meta = meta, .value = error_name } } }),
                    try self.create(ast.Pattern, .{ .bind = .{ .meta = meta, .name = e_name } }),
                }),
            },
        });

        // Body for ok: v
        const ok_body = try self.allocSlice(ast.Stmt, &.{
            .{ .expr = try self.create(ast.Expr, .{ .var_ref = .{ .meta = meta, .name = v_name } }) },
        });

        // Body for error: panic(e)
        const e_ref = try self.create(ast.Expr, .{ .var_ref = .{ .meta = meta, .name = e_name } });
        const error_body = try self.allocSlice(ast.Stmt, &.{
            .{ .expr = try self.create(ast.Expr, .{
                .panic_expr = .{ .meta = meta, .message = e_ref },
            }) },
        });

        const clauses = try self.allocSlice(ast.CaseClause, &.{
            .{ .meta = meta, .pattern = ok_pattern, .type_annotation = null, .guard = null, .body = ok_body },
            .{ .meta = meta, .pattern = error_pattern, .type_annotation = null, .guard = null, .body = error_body },
        });

        return try self.create(ast.Expr, .{
            .case_expr = .{
                .meta = meta,
                .scrutinee = inner,
                .clauses = clauses,
            },
        });
    }

    // ============================================================
    // String interpolation desugaring
    // ============================================================

    fn desugarStringInterpolation(self: *Desugarer, si: *const ast.StringInterpolation) !*const ast.Expr {
        var result: ?*const ast.Expr = null;

        for (si.parts) |part| {
            const part_expr: *const ast.Expr = switch (part) {
                .literal => |str_id| try self.create(ast.Expr, .{
                    .string_literal = .{ .meta = si.meta, .value = str_id },
                }),
                .expr => |expr| blk: {
                    const desugared = try self.desugarExpr(expr);
                    // Wrap in `Stringable.to_string(value)` — the
                    // protocol's HIR-level dispatch picks the right
                    // per-type impl (Integer, Atom, Bool, Float,
                    // String, or any user impl) at compile time based
                    // on `value`'s static type. The protocol struct
                    // name is the only stdlib name the desugarer
                    // hardcodes here, mirroring how `for` desugars
                    // through `Enumerable.next`.
                    break :blk try self.buildStructCall("Stringable", "to_string", &.{desugared}, si.meta);
                },
            };

            if (result) |prev| {
                result = try self.create(ast.Expr, .{
                    .binary_op = .{
                        .meta = si.meta,
                        .op = .concat,
                        .lhs = prev,
                        .rhs = part_expr,
                    },
                });
            } else {
                result = part_expr;
            }
        }

        return result orelse try self.create(ast.Expr, .{
            .string_literal = .{
                .meta = si.meta,
                .value = try self.interner.intern(""),
            },
        });
    }

    // ============================================================
    // For comprehension desugaring
    //
    // for x <- iterable { body }
    // →
    // {
    //   fn __for_N(state, built) {
    //     case Enumerable.next(state) {
    //       {:cont, x, next_state} -> __for_N(next_state, List.push(built, body))
    //       {:done, _, _} -> built
    //     }
    //   }
    //   __for_N(iterable, [])
    // }
    //
    // The `Enumerable.next/1` call is rewritten to the matching impl's
    // `T.next(state)` at HIR build time via protocol dispatch
    // (see `HirBuilder.protocolDispatchStruct`). This is the single,
    // type-driven dispatch path — no AST-shape special-casing here.
    // Strings remain a separate path because they iterate by byte index
    // rather than through Enumerable.
    // ============================================================

    /// Resolution shape for a for-loop's destructuring slot. When the
    /// loop variable carries a type annotation, the destructure target
    /// becomes an internal bind and a type-asserted rebinding is
    /// prepended to the loop body — pushing the annotation through the
    /// same `pattern = (value :: T)` path that any user-written
    /// destructuring assignment uses. When no annotation is present, the
    /// user's pattern slots in directly with no extra binding.
    const LoopBind = struct {
        /// Pattern that goes into the cons head, cont tuple, or string
        /// per-byte slot.
        pattern: *const ast.Pattern,
        /// Statements prepended to the loop body (empty when no
        /// annotation was given).
        pre_body: []const ast.Stmt,
    };

    fn buildLoopBind(self: *Desugarer, fe: *const ast.ForExpr, meta: ast.NodeMeta) !LoopBind {
        if (fe.var_type_annotation) |ta| {
            const raw_name = try self.internLoopVariable("element");
            const raw_pat = try self.create(ast.Pattern, .{
                .bind = .{ .meta = meta, .name = raw_name },
            });
            const raw_ref = try self.create(ast.Expr, .{
                .var_ref = .{ .meta = meta, .name = raw_name },
            });
            const annotated = try self.create(ast.Expr, .{
                .type_annotated = .{ .meta = meta, .expr = raw_ref, .type_expr = ta },
            });
            const assign = try self.create(ast.Assignment, .{
                .meta = meta,
                .pattern = fe.var_pattern,
                .value = annotated,
            });
            return .{
                .pattern = raw_pat,
                .pre_body = try self.allocSlice(ast.Stmt, &.{.{ .assignment = assign }}),
            };
        }
        return .{
            .pattern = fe.var_pattern,
            .pre_body = &.{},
        };
    }

    /// Build the body-statement slice for a loop arm: optional
    /// type-asserted rebinding followed by the arm's expression.
    fn loopArmBody(self: *Desugarer, pre_body: []const ast.Stmt, body_expr: *const ast.Expr) ![]const ast.Stmt {
        if (pre_body.len == 0) {
            return try self.allocSlice(ast.Stmt, &.{.{ .expr = body_expr }});
        }
        var stmts: std.ArrayList(ast.Stmt) = .empty;
        try stmts.appendSlice(self.allocator, pre_body);
        try stmts.append(self.allocator, .{ .expr = body_expr });
        return try stmts.toOwnedSlice(self.allocator);
    }

    fn desugarForExpr(self: *Desugarer, fe: *const ast.ForExpr) !*const ast.Expr {
        // Inside a macro body, leave the `for` expression intact: the
        // macro engine evaluates it directly via
        // `forComprehensionIntrinsic` in `src/macro_eval.zig`. Lifting
        // it into a runtime `__for_N` helper would emit a private
        // function whose body still references compile-time intrinsics
        // (`elem`, `list_at`, etc.), which the type checker
        // would then flag as missing functions. We still recurse into
        // the iterable, filter, and body so any nested non-for
        // desugaring (string interpolation, pipes the macro engine
        // already handled, etc.) still applies.
        if (self.in_macro_body) {
            const iterable = try self.desugarExpr(fe.iterable);
            const filter = if (fe.filter) |f| try self.desugarExpr(f) else null;
            const body = try self.desugarExpr(fe.body);
            return try self.create(ast.Expr, .{
                .for_expr = .{
                    .meta = fe.meta,
                    .var_pattern = fe.var_pattern,
                    .var_type_annotation = fe.var_type_annotation,
                    .iterable = iterable,
                    .filter = filter,
                    .body = body,
                },
            });
        }

        // All iterables route through the Enumerable protocol. The HIR
        // builder's `protocolDispatchStruct` rewrites `Enumerable.next(state)`
        // to `T.next(state)` based on `state`'s inferred type at HIR build
        // time. Strings dispatch through `lib/string/enumerable.zap` — the
        // earlier hand-rolled byte-index loop was deleted in favour of the
        // unified protocol path so every container iterates the same way.
        return self.desugarForEnumerable(fe);
    }

    /// The name of a variable that the helper of a `for` has for itself. It has a
    /// space in it, so no program can write it: the body of the `for` stands in
    /// the helper and sees the variables around the `for`, whatever their names.
    fn internLoopVariable(self: *Desugarer, comptime name: []const u8) !ast.StringId {
        return self.interner.intern("__for " ++ name);
    }

    /// Desugar for comprehension via the Enumerable protocol. Generates
    /// a recursive helper that scrutinises `Enumerable.next(state)`,
    /// branches on the `{:cont, val, next_state}` / `{:done, _, _}`
    /// shape and carries the list that it has built so far:
    ///
    ///   fn __for_N(state :: unique, built) {
    ///     case Enumerable.next(state) {
    ///       {:cont, x, next_state} -> __for_N(next_state, List.push(built, body))
    ///       {:done, _, _} -> built
    ///     }
    ///   }
    ///
    ///   __for_N(iterable, [])
    ///
    /// Every call of itself is in tail position, so it runs as a loop and an
    /// iteration of any length needs no more stack than a short one. The
    /// `:cont` arm comes first: only its call of the helper tells the type
    /// checker what the list holds, which the `:done` arm then returns.
    ///
    /// The `Enumerable.next/1` invocation lowers to the matching impl's
    /// `T.next/1` at HIR build time (`HirBuilder.protocolDispatchStruct`),
    /// based on the state's inferred type. This keeps the desugar pass
    /// type-agnostic — list, range, map, and user-defined Enumerables all
    /// share the same generated shape.
    fn desugarForEnumerable(self: *Desugarer, fe: *const ast.ForExpr) !*const ast.Expr {
        const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };

        const name_str = try std.fmt.allocPrint(self.allocator, "__for_{d}", .{takeNextIndex(&self.counters().for_comprehension)});
        const helper_name = try self.interner.intern(name_str);
        const state_name = try self.internLoopVariable("state");
        const next_state_name = try self.internLoopVariable("next state");
        const built_name = try self.internLoopVariable("built");

        const state_ref = try self.create(ast.Expr, .{ .var_ref = .{ .meta = meta, .name = state_name } });
        const next_state_ref = try self.create(ast.Expr, .{ .var_ref = .{ .meta = meta, .name = next_state_name } });
        const helper_ref = try self.create(ast.Expr, .{ .var_ref = .{ .meta = meta, .name = helper_name } });

        // Build `Enumerable.next(state)`. The HIR builder rewrites this
        // protocol call to the concrete impl's `T.next(state)` based on
        // the state's inferred type.
        const next_call = try self.buildStructCall("Enumerable", "next", &.{state_ref}, meta);

        // Step: __for_N(next_state, List.push(built, body(x)))
        const body = try self.desugarExpr(fe.body);
        const list_struct = self.interner.get(try self.nativeTypeName(.list, "List"));
        const pushed_on = try self.create(ast.Expr, .{ .var_ref = .{ .meta = meta, .name = built_name } });
        const pushed = try self.buildStructCall(list_struct, "push", &.{ pushed_on, body }, meta);
        var step = try self.create(ast.Expr, .{
            .call = .{ .meta = meta, .callee = helper_ref, .args = try self.allocSlice(*const ast.Expr, &.{ next_state_ref, pushed }) },
        });

        // Filter: an element that it refuses leaves the list as it is.
        if (fe.filter) |filter| {
            const fd = try self.desugarExpr(filter);
            const unchanged = try self.create(ast.Expr, .{ .var_ref = .{ .meta = meta, .name = built_name } });
            const skip = try self.create(ast.Expr, .{
                .call = .{ .meta = meta, .callee = helper_ref, .args = try self.allocSlice(*const ast.Expr, &.{ next_state_ref, unchanged }) },
            });
            step = try self.create(ast.Expr, .{
                .case_expr = .{ .meta = meta, .scrutinee = fd, .clauses = try self.allocSlice(ast.CaseClause, &.{
                    .{ .meta = meta, .pattern = try self.create(ast.Pattern, .{ .literal = .{ .bool_lit = .{ .meta = meta, .value = true } } }), .type_annotation = null, .guard = null, .body = try self.allocSlice(ast.Stmt, &.{.{ .expr = step }}) },
                    .{ .meta = meta, .pattern = try self.create(ast.Pattern, .{ .literal = .{ .bool_lit = .{ .meta = meta, .value = false } } }), .type_annotation = null, .guard = null, .body = try self.allocSlice(ast.Stmt, &.{.{ .expr = skip }}) },
                }) },
            });
        }

        // Tuple pattern: {:done, _, _} -> built
        const result = try self.create(ast.Expr, .{ .var_ref = .{ .meta = meta, .name = built_name } });
        const done_atom = try self.create(ast.Pattern, .{ .literal = .{ .atom = .{ .meta = meta, .value = try self.interner.intern("done") } } });
        const wildcard1 = try self.create(ast.Pattern, .{ .wildcard = .{ .meta = meta } });
        const wildcard2 = try self.create(ast.Pattern, .{ .wildcard = .{ .meta = meta } });
        const done_pat = try self.create(ast.Pattern, .{
            .tuple = .{ .meta = meta, .elements = try self.allocSlice(*const ast.Pattern, &.{ done_atom, wildcard1, wildcard2 }) },
        });

        // Tuple pattern: {:cont, <user-pattern>, next_state} -> step
        // When no annotation is present, the user's pattern slots
        // directly into the second tuple element. With `:: T`, the slot
        // becomes an internal bind and the cont-arm body opens with a
        // type-asserted re-binding through the standard assignment
        // pipeline (see buildLoopBind).
        const cont_atom = try self.create(ast.Pattern, .{ .literal = .{ .atom = .{ .meta = meta, .value = try self.interner.intern("cont") } } });
        const loop_bind = try self.buildLoopBind(fe, meta);
        const val_bind = loop_bind.pattern;
        const next_bind = try self.create(ast.Pattern, .{ .bind = .{ .meta = meta, .name = next_state_name } });
        const cont_pat = try self.create(ast.Pattern, .{
            .tuple = .{ .meta = meta, .elements = try self.allocSlice(*const ast.Pattern, &.{ cont_atom, val_bind, next_bind }) },
        });

        const case_expr = try self.create(ast.Expr, .{
            .case_expr = .{
                .meta = meta,
                .scrutinee = next_call,
                .clauses = try self.allocSlice(ast.CaseClause, &.{
                    .{ .meta = meta, .pattern = cont_pat, .type_annotation = null, .guard = null, .body = try self.loopArmBody(loop_bind.pre_body, step) },
                    .{ .meta = meta, .pattern = done_pat, .type_annotation = null, .guard = null, .body = try self.allocSlice(ast.Stmt, &.{.{ .expr = result }}) },
                }),
            },
        });

        // Leave return type unannotated — the type checker propagates the
        // body's `[BodyType]` shape via inferred_signatures so the helper
        // matches whatever element type the comprehension body produces.
        const clause = ast.FunctionClause{
            .meta = meta,
            .params = try self.allocSlice(ast.Param, &.{
                // `next` consumes the state and returns the next one, so the
                // helper owns it: nothing else would release it between two steps.
                .{
                    .meta = meta,
                    .pattern = try self.create(ast.Pattern, .{ .bind = .{ .meta = meta, .name = state_name } }),
                    .type_annotation = null,
                    .ownership = .unique,
                    .ownership_explicit = true,
                },
                .{ .meta = meta, .pattern = try self.create(ast.Pattern, .{ .bind = .{ .meta = meta, .name = built_name } }), .type_annotation = null },
            }),
            .return_type = null,
            .refinement = null,
            .type_bounds = &.{},
            .body = try self.allocSlice(ast.Stmt, &.{.{ .expr = case_expr }}),
        };

        const func_decl = try self.create(ast.FunctionDecl, .{
            .meta = meta,
            .name = helper_name,
            .clauses = try self.allocSlice(ast.FunctionClause, &.{clause}),
            .visibility = .private,
            // `__for_` is a reserved compiler namespace; this provenance
            // is what admits the helper past the collector's source-claim
            // rejection in every later collection of the desugared items.
            .origin = .compiler_generated,
        });
        try self.pending_helpers.append(self.allocator, func_decl);

        // Call: __for_N(iterable, [])
        const iterable = try self.desugarExpr(fe.iterable);
        const nothing_built = try self.create(ast.Expr, .{ .list = .{ .meta = meta, .elements = &.{} } });
        return try self.create(ast.Expr, .{
            .call = .{ .meta = fe.meta, .callee = helper_ref, .args = try self.allocSlice(*const ast.Expr, &.{ iterable, nothing_built }) },
        });
    }

    // ============================================================
    // Import resolution (Elixir-style)
    //
    // Resolves bare function calls against the current struct's
    // imports. If `name/arity` is found in an imported struct
    // (including auto-imported Kernel), returns the source struct
    // name so the call can be rewritten as a qualified call.
    // ============================================================

    fn resolveImportedStruct(self: *const Desugarer, name: ast.StringId, arity: u32) ?ast.StructName {
        const graph = self.graph orelse return null;
        const mod_scope_id = self.current_struct_scope orelse return null;
        const scope = graph.getScope(mod_scope_id);

        // Check if the function is defined locally in this struct — if so,
        // don't rewrite (local definitions shadow imports).
        const key = scope_mod.FamilyKey{ .name = name, .arity = arity };
        if (scope.function_families.get(key) != null) return null;

        // Check imports (includes auto-imported Kernel)
        for (scope.imports.items) |imp| {
            if (graph.findStructScope(imp.source_struct)) |imp_scope_id| {
                const imp_scope = graph.getScope(imp_scope_id);
                if (imp_scope.function_families.get(key) != null) {
                    if (graph.passesImportFilter(imp.filter, key)) {
                        return imp.source_struct;
                    }
                }
            }
        }
        return null;
    }

    /// Resolve the declared type annotation of parameter `param_index` of the
    /// function the call `callee` targets, when statically resolvable from the
    /// scope graph. Handles a qualified callee `Mod.fn(...)`
    /// (`field_access(struct_ref(Mod), fn)`) and a bare/imported callee
    /// `fn(...)` (`var_ref` resolved through this struct's imports). Returns
    /// `null` when the callee is dynamic (a value call, a closure, an unknown
    /// function) or the parameter has no annotation — the caller then leaves
    /// the argument on its default desugaring path.
    ///
    /// Used by the `.call` arm to decide whether a closure-literal argument
    /// must box: a closure value type-checks ONLY against a `fn(A) -> R`
    /// parameter (the `#201`/Gap E direct path — annotation is `.function`) or
    /// a `Callable` existential (the boxed path). A parameter annotated as a
    /// bare GENERIC TYPE VARIABLE (e.g. `Map.get`'s `default :: value`, where
    /// `value` unifies to the map's `Callable` value type only AFTER
    /// unification — too late for the desugar's syntactic box decision) is
    /// therefore the boxed case. The box decision keys on this annotation
    /// SHAPE so it survives the desugar (pre-unification) without forcing the
    /// direct-path combinator callbacks (`Enum.map`'s `fn(element) -> mapped`)
    /// to box.
    fn calleeParamTypeAnnotation(
        self: *const Desugarer,
        callee: *const ast.Expr,
        arg_count: u32,
        param_index: usize,
    ) ?*const ast.TypeExpr {
        const graph = self.graph orelse return null;

        const target_scope_id: scope_mod.ScopeId = switch (callee.*) {
            .field_access => |fa| blk: {
                // Qualified `Mod.method` — the object must be a struct
                // reference naming the owning module.
                if (fa.object.* != .struct_ref) return null;
                break :blk graph.findStructScope(fa.object.struct_ref.name) orelse return null;
            },
            .var_ref => |vr| blk: {
                // Bare call — defined locally in this struct, or imported.
                const local_scope_id = self.current_struct_scope orelse return null;
                const key = scope_mod.FamilyKey{ .name = vr.name, .arity = arg_count };
                if (graph.getScope(local_scope_id).function_families.get(key) != null) {
                    break :blk local_scope_id;
                }
                const source_struct = self.resolveImportedStruct(vr.name, arg_count) orelse return null;
                break :blk graph.findStructScope(source_struct) orelse return null;
            },
            else => return null,
        };

        const method_name: ast.StringId = switch (callee.*) {
            .field_access => |fa| fa.field,
            .var_ref => |vr| vr.name,
            else => return null,
        };

        const key = scope_mod.FamilyKey{ .name = method_name, .arity = arg_count };
        const family_id = graph.getScope(target_scope_id).function_families.get(key) orelse return null;
        const family = graph.getFamily(family_id);
        if (family.clauses.items.len == 0) return null;
        const decl = family.clauses.items[0].decl;
        if (decl.clauses.len == 0) return null;
        const params = decl.clauses[0].params;
        if (param_index >= params.len) return null;
        return params[param_index].type_annotation;
    }

    /// True iff the declared parameter type annotation is one a closure value
    /// can only satisfy by BOXING into a `Callable` existential — i.e. NOT a
    /// `fn(A) -> R` function type (the direct `#201`/Gap E path) and NOT
    /// absent. A bare generic type-variable annotation (`.name` /
    /// `.variable`) that a closure flows into can only unify to `Callable`
    /// (a closure cannot inhabit a concrete non-function type), so the closure
    /// argument must box. A `.function` annotation keeps the direct path. One
    /// for a function or something else holds a `Callable`.
    fn paramAnnotationRequiresClosureBox(self: *const Desugarer, annotation: ?*const ast.TypeExpr) bool {
        const ann = annotation orelse return false;
        return switch (ann.*) {
            .function => false,
            .name, .variable => true,
            else => self.isUnionWithFunction(ann),
        };
    }

    /// Whether `annotation` is a function or something else, like
    /// `(fn(i64) -> i64) | nil`. The value has one type for all of it, in which
    /// a function is a boxed `Callable`.
    fn isUnionWithFunction(self: *const Desugarer, annotation: *const ast.TypeExpr) bool {
        const resolved = self.resolveTypeThroughAlias(annotation) orelse return false;
        if (resolved.* != .union_type) return false;
        for (resolved.union_type.members) |member| {
            if (self.resolveFunctionTypeThroughAlias(member) != null) return true;
        }
        return false;
    }

    /// Resolve a declared type annotation through any chain of `type` aliases
    /// to the underlying `fn(P...) -> R` function-TYPE expression, returning
    /// it (or null when the annotation does not name — directly or through
    /// aliases — a function type). A `type Adder = fn(i64) -> i64` return
    /// annotation is the same first-class-closure position as a literal
    /// `fn(i64) -> i64` annotation: a capturing closure returned through it
    /// escapes the frame and must box as `Callable`. The desugar runs before
    /// type resolution, so it consults the scope graph's `type_alias` table
    /// directly (the collector registers `TypeKind.type_alias = td.body`).
    /// A depth bound guards against cyclic aliases (the type checker emits the
    /// clean cycle diagnostic; the desugar must merely not loop). Parameterized
    /// aliases (`type Wrap(t) = fn(t) -> t`) are intentionally NOT followed for
    /// the box decision: substituting `args` into the body is the type
    /// checker's job, and the closure boxing for such a position is already
    /// driven by the parameter/generic-default path.
    fn resolveFunctionTypeThroughAlias(self: *const Desugarer, annotation: *const ast.TypeExpr) ?*const ast.TypeExpr {
        const resolved = self.resolveTypeThroughAlias(annotation) orelse return null;
        return if (resolved.* == .function) resolved else null;
    }

    /// What `annotation` says behind parentheses and the names of `type`
    /// aliases. Null for an alias that goes round in a circle.
    fn resolveTypeThroughAlias(self: *const Desugarer, annotation: *const ast.TypeExpr) ?*const ast.TypeExpr {
        var current = annotation;
        var depth: usize = 0;
        while (depth < 32) : (depth += 1) {
            switch (current.*) {
                .paren => |paren| current = paren.inner,
                .name => |n| {
                    // Only a BARE alias reference (no type arguments) maps to
                    // a non-parameterized alias body we can follow verbatim.
                    if (n.args.len != 0) return current;
                    const graph = self.graph orelse return current;
                    const type_id = graph.resolveTypeByName(n.name) orelse return current;
                    if (type_id >= graph.types.items.len) return current;
                    switch (graph.types.items[type_id].kind) {
                        .type_alias => |body| current = body,
                        else => return current,
                    }
                },
                else => return current,
            }
        }
        return null;
    }

    // ============================================================
    // Allocation helpers
    // ============================================================

    /// Wrap a `String`-valued expression in a `%RuntimeError{message: ...}`
    /// struct literal. Backs the Phase 1.4 `raise "string"` shorthand: the
    /// `raise_expr` desugar normalises a bare string value into a concrete
    /// `RuntimeError` Error value so the rest of the pipeline sees a uniform
    /// `raise <Error>` shape. `RuntimeError` is the stdlib default error
    /// type defined in `lib/error.zap`.
    fn wrapStringInRuntimeError(self: *Desugarer, string_value: *const ast.Expr, meta: ast.NodeMeta) !*const ast.Expr {
        const runtime_error_name = try self.interner.intern("RuntimeError");
        const message_field_name = try self.interner.intern("message");

        const parts = try self.allocSlice(ast.StringId, &.{runtime_error_name});
        const fields = try self.allocSlice(ast.StructField, &.{
            .{ .name = message_field_name, .value = string_value },
        });

        return try self.create(ast.Expr, .{
            .struct_expr = .{
                .meta = meta,
                .struct_name = .{ .parts = parts, .span = meta.span },
                .update_source = null,
                .fields = fields,
            },
        });
    }

    /// True when `expr` is an already-lowered `Kernel.do_raise(<error>)` call
    /// — a single-argument call whose callee is `field_access(_, do_raise)`.
    /// Used by the `raise_expr` desugar to stay idempotent: a raise whose
    /// value is already `do_raise(...)` has been lowered by a prior desugar
    /// pass and must not be wrapped again (which would nest
    /// `do_raise(do_raise(...))`). Matching on the `do_raise` field name (not
    /// the `Kernel` receiver) keeps it robust to how the receiver is spelled.
    fn isDoRaiseCall(expr: *const ast.Expr, interner: *const ast.StringInterner) bool {
        if (expr.* != .call) return false;
        const call = expr.call;
        if (call.args.len != 1) return false;
        if (call.callee.* != .field_access) return false;
        return std.mem.eql(u8, interner.get(call.callee.field_access.field), "do_raise");
    }

    /// Build the `Kernel.do_raise(<error_value>)` call that backs the
    /// Phase 1.4 `raise` keyword. `do_raise/1` (lib/kernel.zap) is the
    /// Error-aware abort: it extracts `Error.message`/`Error.kind` from the
    /// value and aborts non-zero. Constructed in desugar so the call is
    /// type-checked and monomorphized through the normal path.
    fn buildDoRaiseCall(self: *Desugarer, error_value: *const ast.Expr, meta: ast.NodeMeta) !*const ast.Expr {
        return self.buildStructCall("Kernel", "do_raise", &.{error_value}, meta);
    }

    /// Build `Name.function(args...)` for the struct or protocol `struct_name`,
    /// a name of one word.
    fn buildStructCall(
        self: *Desugarer,
        struct_name: []const u8,
        function_name: []const u8,
        args: []const *const ast.Expr,
        meta: ast.NodeMeta,
    ) !*const ast.Expr {
        // The name must be a `struct_ref`, not a `var_ref`, so call
        // resolution treats the call as a static struct function call
        // rather than a dynamic field access (which would lower to a
        // `call_closure` and fail to emit).
        const parts = try self.allocSlice(ast.StringId, &.{try self.interner.intern(struct_name)});
        const struct_ref = try self.create(ast.Expr, .{
            .struct_ref = .{ .meta = meta, .name = .{ .parts = parts, .span = meta.span } },
        });
        const callee = try self.create(ast.Expr, .{
            .field_access = .{ .meta = meta, .object = struct_ref, .field = try self.interner.intern(function_name) },
        });
        return try self.create(ast.Expr, .{
            .call = .{ .meta = meta, .callee = callee, .args = try self.allocSlice(*const ast.Expr, args) },
        });
    }

    // ============================================================
    // Function-reference → callable closure (eta-expansion)
    //
    // A named function reference (`&Struct.fn/n` or bare `&fn/n`) passed as
    // a call argument denotes a *callable value* — `Enum.map(list, &parse/1)`
    // is `Enum.map(list, fn(x) { parse(x) })`. Without this rewrite the
    // reference lowers to the reflective first-class `Function` struct
    // (`{struct, name, arity}` from `lib/function.zap`), which carries no
    // function pointer and so cannot be invoked through the `call_closure`
    // path the higher-order callee uses. Worse, its struct type fails to
    // unify with the callback's `fn(a) -> b` parameter ("expects callable,
    // got Function").
    //
    // The fix eta-expands the reference into an anonymous function whose
    // body forwards to the referenced function:
    //
    //   &Struct.fn/2  →  fn(__fnref_arg_0 :: P0, __fnref_arg_1 :: P1) -> R {
    //                       Struct.fn(__fnref_arg_0, __fnref_arg_1)
    //                    }
    //
    // The synthetic parameter and return type annotations are copied
    // verbatim from the referenced function's declared clause signature
    // (resolved through the scope graph the desugarer already holds), so
    // the closure type-checks exactly like a hand-written one, the
    // monomorphizer specialises the forwarded call normally, and — crucially
    // for effect-polymorphism — a `raises` row on the referenced function
    // flows through the forwarded call into the enclosing function's row,
    // catchable by a surrounding `try`/`rescue` with NO per-error-type
    // specialisation of the combinator.
    //
    // This rewrite fires only in argument position (a `function_ref` that is
    // a direct element of a `CallExpr.args`). A reference used reflectively
    // — returned where the `Function` struct is expected, bound to a
    // `Function`-typed name — is not a call argument and keeps the struct
    // shape (the `.function_ref` passthrough below and in `inferExpr`).
    // ============================================================

    /// Locate the declared `FunctionClause` a function reference resolves to,
    /// using the scope graph. Mirrors the resolution the type checker and
    /// HIR builder perform: an explicit `&Struct.fn/n` resolves in the named
    /// struct's scope; a bare `&fn/n` resolves in the current struct scope
    /// and then through its imports (auto-imported Kernel included). Returns
    /// `null` when the target cannot be resolved here (e.g. an external or
    /// not-yet-collected function) — the caller then leaves the reference
    /// untouched so the normal pipeline reports any genuine error.
    fn resolveFunctionRefClause(self: *const Desugarer, fr: ast.FunctionRefExpr) ?ast.FunctionClause {
        const graph = self.graph orelse return null;
        const lookup_arity: u32 = fr.arity;
        const key = scope_mod.FamilyKey{ .name = fr.function, .arity = lookup_arity };

        if (fr.struct_name) |struct_name| {
            const struct_scope_id = graph.findStructScope(struct_name) orelse return null;
            const struct_scope = graph.getScope(struct_scope_id);
            const family_id = struct_scope.function_families.get(key) orelse return null;
            return clauseFromFamily(graph, family_id);
        }

        const current_scope_id = self.current_struct_scope orelse return null;
        const current_scope = graph.getScope(current_scope_id);
        if (current_scope.function_families.get(key)) |family_id| {
            return clauseFromFamily(graph, family_id);
        }
        for (current_scope.imports.items) |imp| {
            if (graph.findStructScope(imp.source_struct)) |imp_scope_id| {
                const imp_scope = graph.getScope(imp_scope_id);
                if (imp_scope.function_families.get(key)) |family_id| {
                    if (graph.passesImportFilter(imp.filter, key)) {
                        return clauseFromFamily(graph, family_id);
                    }
                }
            }
        }
        return null;
    }

    fn clauseFromFamily(graph: *const scope_mod.ScopeGraph, family_id: scope_mod.FunctionFamilyId) ?ast.FunctionClause {
        const family = graph.getFamily(family_id);
        if (family.clauses.items.len == 0) return null;
        const clause_ref = family.clauses.items[0];
        if (clause_ref.clause_index >= clause_ref.decl.clauses.len) return null;
        return clause_ref.decl.clauses[clause_ref.clause_index];
    }

    /// Eta-expand a function reference used in argument position into an
    /// anonymous function that forwards to the referenced function. Returns
    /// the original `function_ref` expression untouched when the referenced
    /// clause cannot be resolved here (external/uncollected) so the rest of
    /// the pipeline still sees a well-formed reference.
    fn etaExpandFunctionRefArg(self: *Desugarer, fr: ast.FunctionRefExpr) !*const ast.Expr {
        const clause = self.resolveFunctionRefClause(fr) orelse
            return self.create(ast.Expr, .{ .function_ref = fr });
        // A bounded function is not a function value: leave the reference for
        // the type checker to reject rather than wrap it in a closure whose
        // type would lose the bound.
        if (clause.type_bounds.len != 0) return self.create(ast.Expr, .{ .function_ref = fr });

        const arity: usize = fr.arity;
        if (clause.params.len < arity) {
            return self.create(ast.Expr, .{ .function_ref = fr });
        }

        const meta = fr.meta;

        // Build the synthetic parameter list and the forwarding call's
        // argument list in lockstep: param `__fnref_arg_i :: <declared Pi>`
        // and argument `var_ref(__fnref_arg_i)`.
        const params = try self.allocator.alloc(ast.Param, arity);
        const forward_args = try self.allocator.alloc(*const ast.Expr, arity);
        for (0..arity) |idx| {
            const param_name_text = try std.fmt.allocPrint(self.allocator, "__fnref_arg_{d}", .{idx});
            const param_name = try self.interner.intern(param_name_text);
            const bind_pattern = try self.create(ast.Pattern, .{
                .bind = .{ .meta = meta, .name = param_name },
            });
            params[idx] = .{
                .meta = meta,
                .pattern = bind_pattern,
                .type_annotation = clause.params[idx].type_annotation,
                .ownership = clause.params[idx].ownership,
                .ownership_explicit = clause.params[idx].ownership_explicit,
                .default = null,
            };
            forward_args[idx] = try self.create(ast.Expr, .{
                .var_ref = .{ .meta = meta, .name = param_name },
            });
        }

        // Reconstruct the forwarding callee exactly as the reference named
        // it: an explicit struct qualifier becomes
        // `field_access(struct_ref(Struct), fn)`; a bare reference becomes
        // `var_ref(fn)` so the `.call` desugar arm's import resolution
        // qualifies it the same way a hand-written bare call would.
        const forward_callee = if (fr.struct_name) |struct_name| blk: {
            const struct_ref = try self.create(ast.Expr, .{
                .struct_ref = .{ .meta = meta, .name = struct_name },
            });
            break :blk try self.create(ast.Expr, .{
                .field_access = .{ .meta = meta, .object = struct_ref, .field = fr.function },
            });
        } else try self.create(ast.Expr, .{
            .var_ref = .{ .meta = meta, .name = fr.function },
        });

        const forward_call = try self.create(ast.Expr, .{
            .call = .{ .meta = meta, .callee = forward_callee, .args = forward_args },
        });

        const body_stmts = try self.allocSlice(ast.Stmt, &.{.{ .expr = forward_call }});
        const synthetic_clause = ast.FunctionClause{
            .meta = meta,
            .params = params,
            .return_type = clause.return_type,
            .refinement = null,
            .type_bounds = &.{},
            .body = body_stmts,
            .raises = clause.raises,
        };
        // The wrapper name must be UNIQUE PER REFERENCE (see
        // `SharedCounters.function_reference_wrapper`): the referenced
        // function's name is folded in (identifier-safe characters only)
        // for debuggability, and the counter guarantees uniqueness even
        // for operator references or repeated references to the same
        // target.
        const wrapper_name_text = blk: {
            var buffer: std.ArrayListUnmanaged(u8) = .empty;
            errdefer buffer.deinit(self.allocator);
            try buffer.appendSlice(self.allocator, "__fnref_eta_");
            try buffer.print(self.allocator, "{d}_", .{takeNextIndex(&self.counters().function_reference_wrapper)});
            for (self.interner.get(fr.function)) |character| {
                if (std.ascii.isAlphanumeric(character) or character == '_') {
                    try buffer.append(self.allocator, character);
                }
            }
            break :blk try buffer.toOwnedSlice(self.allocator);
        };
        defer self.allocator.free(wrapper_name_text);
        const decl = try self.create(ast.FunctionDecl, .{
            .meta = meta,
            .name = try self.interner.intern(wrapper_name_text),
            .clauses = try self.allocSlice(ast.FunctionClause, &.{synthetic_clause}),
            .visibility = .private,
            // `__fnref_eta_` is a reserved compiler namespace; this
            // provenance is what admits the wrapper in every later
            // collection of the desugared items.
            .origin = .compiler_generated,
        });

        // The forwarding body still needs its own desugaring (e.g. bare-call
        // import qualification). Route it through `desugarFunctionDecl` so
        // the synthetic anonymous function is indistinguishable from a
        // user-written one downstream.
        return self.create(ast.Expr, .{
            .anonymous_function = .{
                .meta = meta,
                .decl = try self.desugarFunctionDecl(decl),
            },
        });
    }

    /// Re-name a parser-synthesized anonymous function (`__anon_fn_N`) with
    /// a desugar-unique suffix. The parser mints `__anon_fn_N` once per
    /// PARSE, so a macro whose quote contains an anonymous function clones
    /// the same decl — and the same name — into every expansion site; two
    /// expansions in one struct would then emit two functions under one
    /// symbol and the ZIR builder's name-keyed deduplication silently fuses
    /// them (see `SharedCounters.anonymous_function`). The rename keeps the
    /// `__anon_fn_` prefix (the anonymous-function recognizers key on it)
    /// and is safe because downstream references to the closure are by
    /// function-group ID; the name only becomes the emitted symbol. A decl
    /// whose name is not parser-synthesized (an eta wrapper, a named local
    /// fn) passes through untouched.
    fn uniquifyAnonymousFunctionDecl(self: *Desugarer, decl: *const ast.FunctionDecl) !*const ast.FunctionDecl {
        const original_name = self.interner.get(decl.name);
        if (!std.mem.startsWith(u8, original_name, ast.anonymous_function_name_prefix)) return decl;
        const unique_name_text = try std.fmt.allocPrint(
            self.allocator,
            "{s}__x{d}",
            .{ original_name, takeNextIndex(&self.counters().anonymous_function) },
        );
        defer self.allocator.free(unique_name_text);
        // Copy the whole declaration so every field the rename does not
        // touch — provenance included — survives.
        var renamed_decl = decl.*;
        renamed_decl.name = try self.interner.intern(unique_name_text);
        return try self.create(ast.FunctionDecl, renamed_decl);
    }

    fn create(self: *Desugarer, comptime T: type, value: T) !*const T {
        const ptr = try self.allocator.create(T);
        ptr.* = value;
        return ptr;
    }

    fn allocSlice(self: *Desugarer, comptime T: type, items: []const T) ![]const T {
        const slice = try self.allocator.alloc(T, items.len);
        @memcpy(slice, items);
        return slice;
    }
};

// ============================================================
// Helpers for the `pub error` desugar
// ============================================================

/// Return the index of the protocol method whose name matches `func`'s
/// name AND whose arity is 1 (every `Error` protocol method takes a
/// single receiver). `null` when no match. The arity check matters
/// because user inline methods can share a name with a protocol method
/// at a different arity and still belong on the struct as ordinary
/// helpers — only an exact name+arity match is treated as a protocol
/// override.
fn matchedProtocolMethod(
    proto_method_names: []const []const u8,
    func: *const ast.FunctionDecl,
    interner: *const ast.StringInterner,
) ?usize {
    const fn_name = interner.get(func.name);
    for (proto_method_names, 0..) |proto_name, idx| {
        if (!std.mem.eql(u8, fn_name, proto_name)) continue;
        for (func.clauses) |clause| {
            if (clause.params.len == 1) return idx;
        }
    }
    return null;
}

/// Convert a PascalCase identifier to a snake_case form suitable for
/// an atom literal:
///
/// - `ParseError` → `parse_error`
/// - `IOError` → `io_error`
/// - `XMLParser` → `xml_parser`
/// - `HTTP2Connection` → `http2_connection`
/// - `URLEncoded` → `url_encoded`
/// - `Foo` → `foo`
///
/// Rule: insert an underscore between
///   (a) a lowercase or digit and a following uppercase letter, OR
///   (b) two uppercase letters when the second is followed by a
///       lowercase letter (treats runs of uppercase as a single word
///       except for the last upper-then-lower transition).
///
/// The caller owns the returned slice.
fn snakeCaseDecl(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    for (name, 0..) |c, idx| {
        const prev: ?u8 = if (idx == 0) null else name[idx - 1];
        const next: ?u8 = if (idx + 1 >= name.len) null else name[idx + 1];
        const is_upper = c >= 'A' and c <= 'Z';
        if (is_upper and idx > 0) {
            const prev_is_lower_or_digit = if (prev) |p| (p >= 'a' and p <= 'z') or (p >= '0' and p <= '9') else false;
            const prev_is_upper = if (prev) |p| (p >= 'A' and p <= 'Z') else false;
            const next_is_lower = if (next) |n| (n >= 'a' and n <= 'z') else false;
            const needs_underscore = prev_is_lower_or_digit or (prev_is_upper and next_is_lower);
            if (needs_underscore) try buf.append(allocator, '_');
        }
        if (is_upper) {
            try buf.append(allocator, c - 'A' + 'a');
        } else {
            try buf.append(allocator, c);
        }
    }
    return buf.toOwnedSlice(allocator);
}

test "snakeCaseDecl handles canonical PascalCase shapes" {
    const cases = [_][2][]const u8{
        .{ "ParseError", "parse_error" },
        .{ "IOError", "io_error" },
        .{ "XMLParser", "xml_parser" },
        .{ "HTTP2Connection", "http2_connection" },
        .{ "URLEncoded", "url_encoded" },
        .{ "Foo", "foo" },
        .{ "A", "a" },
        .{ "AB", "ab" },
        .{ "ABc", "a_bc" },
        .{ "TimeoutError", "timeout_error" },
        .{ "DeserializeError", "deserialize_error" },
        .{ "KeyError", "key_error" },
        .{ "NotConnected", "not_connected" },
        .{ "OuterError", "outer_error" },
        .{ "InternalIce", "internal_ice" },
    };
    for (cases) |pair| {
        const got = try snakeCaseDecl(std.testing.allocator, pair[0]);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(pair[1], got);
    }
}

// ============================================================
// Tests
// ============================================================

const Parser = @import("parser.zig").Parser;

test "pipe is desugared during macro expansion, not desugar" {
    // Pipe desugaring now happens in the macro engine (Phase 4).
    // The desugar pass just passes pipe nodes through.
    const source =
        \\pub struct Test {
        \\  pub fn foo(x) {
        \\    x |> bar(1)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    const desugared = try desugarer.desugarProgram(&program);

    // Pipe should still be a pipe (desugar doesn't transform it anymore)
    const func = desugared.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expectEqual(@as(usize, 1), body.len);
    try std.testing.expect(body[0].expr.* == .pipe);
}

test "desugar no-op on simple expressions" {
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

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    const desugared = try desugarer.desugarProgram(&program);

    try std.testing.expectEqual(@as(usize, 1), desugared.structs.len);
    const func = desugared.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expect(body[0].expr.* == .binary_op);
}

test "for inside macro body is not lifted into __for_N helper" {
    // Regression: a `for` comprehension inside a macro body was being
    // lifted out into a `__for_N` private function whose body still
    // referenced compile-time intrinsics (`elem`, `list_at`,
    // etc.). The type checker would then fail to find those names and
    // emit spurious "I cannot find a function named ..." warnings.
    // Macro bodies are evaluated by the macro engine, which handles
    // `for` directly via `forComprehensionIntrinsic`, so the lift is
    // both unnecessary and harmful.
    const source =
        \\pub struct Test {
        \\  pub macro do_thing(body :: Expr) -> Expr {
        \\    _stmts = elem(body, 2)
        \\    _xs = for _s <- _stmts, elem(_s, 0) == :setup { _s }
        \\    quote { unquote_splicing(_xs) }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    const desugared = try desugarer.desugarProgram(&program);

    // No item should be a generated `__for_N` helper. The single item
    // in the struct must be the macro itself.
    const items = desugared.structs[0].items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expect(items[0] == .macro);

    // The for expression should remain as a `for_expr` node inside the
    // macro body's let-binding right-hand side, not be replaced by a
    // call to a generated helper.
    const macro_body = items[0].macro.clauses[0].body.?;
    // Body shape: [_stmts = elem(...), _xs = for ..., quote { ... }]
    try std.testing.expect(macro_body.len >= 2);
    const xs_assign = macro_body[1].assignment;
    try std.testing.expect(xs_assign.value.* == .for_expr);
}

/// How many closures desugaring `source` turns into structs of their own, which
/// are what a box holds.
fn boxedClosuresForTest(alloc: std.mem.Allocator, source: []const u8) !usize {
    const Collector = @import("collector.zig").Collector;
    var parser = try Parser.init(alloc, source);
    const program = try parser.parseProgram();
    var collector = try Collector.init(alloc, parser.interner, null);
    try collector.collectProgram(&program);
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);
    var desugarer = Desugarer.init(alloc, parser.interner, &collector.graph);
    var count: usize = 0;
    for ((try desugarer.desugarProgram(&program)).structs) |declaration| {
        const name = parser.interner.get(declaration.name.parts[declaration.name.parts.len - 1]);
        if (std.mem.startsWith(u8, name, "__closure_")) count += 1;
    }
    return count;
}

test "a closure is boxed where it may be nil instead, and one that only helps there is not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const closure = "fn(number :: i64) -> i64 { number + seed }";
    const plain = "fn(number :: i64) -> i64 { number * 2 }";
    inline for (.{
        .{ 1, "work = case seed { 0 -> nil\n_ -> " ++ closure ++ " }" },
        .{ 1, "work = case seed { 0 -> " ++ plain ++ "\n_ -> nil }" },
        .{ 2, "work = case seed { 0 -> nil\n1 -> " ++ plain ++ "\n_ -> case seed { 2 -> " ++ closure ++ "\n_ -> nil } }" },
        .{ 1, "work = case seed { 0 -> nil\n_ -> { add = " ++ closure ++ "\nadd } }" },
        .{ 1, "work = case seed { 0 -> nil\n_ -> { double = " ++ plain ++ "\n" ++ closure ++ " } }" },
        .{ 1, "told(" ++ closure ++ ")" },
        .{ 1, "told(&double/1)" },
        .{ 1, "told_by_name(" ++ closure ++ ")" },
        .{ 1, "(" ++ closure ++ " :: (fn(i64) -> i64) | nil)" },
        // The name of a closure takes the closure there.
        .{ 1, "add = " ++ closure ++ "\nwork = case seed { 0 -> nil\n_ -> add }" },
        .{ 1, "add = " ++ closure ++ "\nadd(5)\ntold(add)" },
        .{ 1, "add = " ++ closure ++ "\ntwice = fn(number :: i64) -> Bool { told(add) }" },
        .{ 1, "add = " ++ closure ++ "\ndouble = " ++ plain ++ "\ndouble(add(5))\nall = [add]" },
        // So does a second name for it.
        .{ 1, "add = " ++ closure ++ "\nagain = add\nwork = case seed { 0 -> nil\n_ -> again }" },
        .{ 1, "add = " ++ closure ++ "\nwork = case seed { 0 -> nil\n_ -> { again = add\nagain } }" },
        .{ 1, "add = " ++ closure ++ "\nagain = add\nadd = seed\ntold(again)" },
        // Nothing asks for a box here.
        .{ 0, "work = case seed { 0 -> nil\n_ -> { double = " ++ plain ++ "\nseed } }" },
        .{ 0, "called(" ++ closure ++ ")" },
        .{ 0, "called(&double/1)" },
        .{ 0, "add = " ++ closure },
        .{ 0, "add = " ++ closure ++ "\ncalled(add)\nadd(5)" },
        .{ 0, "add = " ++ closure ++ "\nadd(5)\nadd = seed\nall = [add]" },
        .{ 0, "add = " ++ closure ++ "\nagain = add\nagain(5)\nagain = seed\nwork = case seed { 0 -> nil\n_ -> again }" },
    }) |case| {
        const source = "type Work = (fn(i64) -> i64) | nil\n\npub struct Test {\n" ++
            "  pub fn told(work :: (fn(i64) -> i64) | nil) -> Bool { work == nil }\n" ++
            "  pub fn told_by_name(work :: Work) -> Bool { work == nil }\n" ++
            "  pub fn called(work :: fn(i64) -> i64) -> i64 { work(1) }\n" ++
            "  pub fn double(number :: i64) -> i64 { number * 2 }\n" ++
            "  pub fn run(seed :: i64) -> i64 {\n" ++ case[1] ++ "\nseed\n}\n}\n";
        errdefer std.debug.print("{s}\n", .{case[1]});
        try std.testing.expectEqual(@as(usize, case[0]), try boxedClosuresForTest(arena.allocator(), source));
    }

    inline for (.{
        .{ 1, "(fn(i64) -> i64) | nil", closure },
        .{ 1, "Work", "case seed { 0 -> nil\n_ -> " ++ closure ++ " }" },
        .{ 1, "Work", "add = " ++ closure ++ "\nadd" },
        .{ 0, "i64 | nil", "case seed { 0 -> nil\n_ -> { double = " ++ plain ++ "\nseed } }" },
    }) |case| {
        const source = "type Work = (fn(i64) -> i64) | nil\n\npub struct Test {\n  pub fn run(seed :: i64) -> " ++ case[1] ++ " {\n" ++ case[2] ++ "\n}\n}\n";
        errdefer std.debug.print("{s}\n", .{case[2]});
        try std.testing.expectEqual(@as(usize, case[0]), try boxedClosuresForTest(arena.allocator(), source));
    }
}

test "for outside macro body is still lifted into __for_N helper" {
    // Counterpart to the previous test: a regular function still has
    // its `for` comprehension lifted, since the runtime needs an actual
    // helper to drive iteration. Without this, the macro-body skip
    // would over-fire and break runtime `for`.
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
    defer parser.deinit();
    const program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    const desugared = try desugarer.desugarProgram(&program);

    // The struct must contain the original `run` function plus at
    // least one synthesised `__for_N` private helper.
    const items = desugared.structs[0].items;
    try std.testing.expect(items.len >= 2);

    var found_helper = false;
    for (items) |item| {
        if (item == .priv_function) {
            const name = parser.interner.get(item.priv_function.name);
            if (std.mem.startsWith(u8, name, "__for_")) {
                found_helper = true;
                break;
            }
        }
    }
    try std.testing.expect(found_helper);
}

test "RESIDUAL-05: the compiler-minted __for_N helper is admitted by refresh and by a fresh final collection" {
    // `__for_` is a reserved compiler namespace: a SOURCE `fn __for_0`
    // is rejected at declaration. The helper desugar itself mints must
    // still be admitted by every later collection that walks the
    // desugared struct items — the staged refresh on the first graph and
    // the fresh final collection — because its provenance, not its
    // spelling, says the compiler owns it.
    const Collector = @import("collector.zig").Collector;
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
    defer parser.deinit();
    const program = try parser.parseProgram();

    var first_collector = try Collector.init(alloc, parser.interner, null);
    try first_collector.collectProgram(&program);
    try std.testing.expectEqual(@as(usize, 0), first_collector.errors.items.len);

    var desugarer = Desugarer.init(alloc, parser.interner, &first_collector.graph);
    const desugared = try desugarer.desugarProgram(&program);

    var helper: ?*const ast.FunctionDecl = null;
    for (desugared.structs[0].items) |item| {
        if (item != .priv_function) continue;
        if (std.mem.startsWith(u8, parser.interner.get(item.priv_function.name), "__for_")) {
            helper = item.priv_function;
        }
    }
    try std.testing.expect(helper != null);
    try std.testing.expectEqual(ast.FunctionDecl.Origin.compiler_generated, helper.?.origin);
    // Re-desugaring a declaration (staged + extra loops) keeps provenance.
    const redesugared_helper = try desugarer.desugarFunctionDecl(helper.?);
    try std.testing.expectEqual(ast.FunctionDecl.Origin.compiler_generated, redesugared_helper.origin);

    try first_collector.refreshStructFunctionDeclarations(&desugared);
    try std.testing.expectEqual(@as(usize, 0), first_collector.errors.items.len);

    var final_collector = try Collector.init(alloc, parser.interner, null);
    try final_collector.collectProgram(&desugared);
    try std.testing.expectEqual(@as(usize, 0), final_collector.errors.items.len);
}

/// Count the compiler-generated `__for_N` private helpers among `items`
/// (struct items or top items), failing when one lacks compiler provenance.
fn countLiftedForHelpersForTest(interner: *const ast.StringInterner, items: anytype) !usize {
    var helper_count: usize = 0;
    for (items) |item| {
        if (item != .priv_function) continue;
        if (!std.mem.startsWith(u8, interner.get(item.priv_function.name), "__for_")) continue;
        try std.testing.expectEqual(ast.FunctionDecl.Origin.compiler_generated, item.priv_function.origin);
        helper_count += 1;
    }
    return helper_count;
}

test "P1-02-A critic: a for comprehension in a top-level function keeps its lifted __for_N helper beside it" {
    // Desugar lowers the comprehension into a call to a lifted `__for_N`
    // helper. For a function in a struct the struct receives the helper; a
    // top-level function's helper must likewise be emitted, as a top-level
    // private function, instead of leaving a call to a function that does
    // not exist.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc,
        \\pub struct Holder {
        \\  pub fn run(values :: [i64]) -> [i64] {
        \\    for value <- values { value + 1 }
        \\  }
        \\}
    );
    defer parser.deinit();
    const parsed = try parser.parseProgram();
    const top_level_items = [_]ast.TopItem{.{ .function = parsed.structs[0].items[0].function }};
    const program = ast.Program{ .structs = &.{}, .top_items = &top_level_items };

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    const desugared = try desugarer.desugarProgram(&program);

    try std.testing.expectEqual(@as(usize, 1), try countLiftedForHelpersForTest(parser.interner, desugared.top_items));
}

test "P1-02-A critic: each struct keeps its own lifted __for_N helpers and none is emitted again at the top level" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc,
        \\pub struct First {
        \\  pub fn run(values :: [i64]) -> [i64] {
        \\    for value <- values { value + 1 }
        \\  }
        \\}
        \\
        \\pub struct Second {
        \\  pub fn run(values :: [i64]) -> [i64] {
        \\    for value <- values { value + 2 }
        \\  }
        \\}
    );
    defer parser.deinit();
    const program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    const desugared = try desugarer.desugarProgram(&program);

    try std.testing.expectEqual(@as(usize, 2), desugared.structs.len);
    try std.testing.expectEqual(@as(usize, 1), try countLiftedForHelpersForTest(parser.interner, desugared.structs[0].items));
    try std.testing.expectEqual(@as(usize, 1), try countLiftedForHelpersForTest(parser.interner, desugared.structs[1].items));
    try std.testing.expectEqual(@as(usize, 0), try countLiftedForHelpersForTest(parser.interner, desugared.top_items));
}

test "P1-02-A critic: a for comprehension in a pub error method keeps its lifted __for_N helper in the generated struct" {
    // `desugarErrorDecls` rewrites `pub error` into a struct + impl without
    // touching method bodies; the post-expansion `desugarProgram` then
    // desugars the error's own methods in the generated struct, which is
    // their container, so the lifted helper belongs in it.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc,
        \\pub error Overflow {
        \\  pub fn doubled(values :: [i64]) -> [i64] {
        \\    for value <- values { value * 2 }
        \\  }
        \\}
    );
    defer parser.deinit();
    var program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    try desugarer.desugarErrorDecls(&program);
    // The pre-collect rewrite is structural: nothing is lifted yet.
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    try std.testing.expectEqual(@as(usize, 0), try countLiftedForHelpersForTest(parser.interner, program.structs[0].items));

    const desugared = try desugarer.desugarProgram(&program);
    try std.testing.expectEqual(@as(usize, 1), desugared.structs.len);
    try std.testing.expectEqual(@as(usize, 1), try countLiftedForHelpersForTest(parser.interner, desugared.structs[0].items));
    try std.testing.expectEqual(@as(usize, 0), try countLiftedForHelpersForTest(parser.interner, desugared.top_items));
    try std.testing.expectEqual(@as(usize, 0), try countImplLiftedForHelpersForTest(parser.interner, try onlyImplForTest(desugared.top_items)));
}

test "zap-run critic 1: a for comprehension in a user override of an Error method keeps its lifted helper in the generated impl" {
    // A user override of `message`/`kind`/`source`/`code` becomes a method
    // of the generated `impl Error`. The pre-collect rewrite keeps its body
    // as written (a macro expansion may still produce a `for` in it); the
    // post-expansion `desugarProgram` desugars it in the impl, which is the
    // override's container: its bare `__for_N(...)` call resolves in the
    // impl's scope (not the struct's), so the helper must be a private
    // function of the impl.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc,
        \\pub error E {
        \\  pub fn message(e :: E) -> String {
        \\    String.join(for v <- [1] { Integer.to_string(v) }, ",")
        \\  }
        \\}
    );
    defer parser.deinit();
    var program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    try desugarer.desugarErrorDecls(&program);
    try std.testing.expectEqual(@as(usize, 0), try countImplLiftedForHelpersForTest(parser.interner, try onlyImplForTest(program.top_items)));

    const desugared = try desugarer.desugarProgram(&program);
    try std.testing.expectEqual(@as(usize, 1), desugared.structs.len);
    try std.testing.expectEqual(@as(usize, 0), try countLiftedForHelpersForTest(parser.interner, desugared.structs[0].items));
    try std.testing.expectEqual(@as(usize, 0), try countLiftedForHelpersForTest(parser.interner, desugared.top_items));
    try std.testing.expectEqual(@as(usize, 1), try countImplLiftedForHelpersForTest(parser.interner, try onlyImplForTest(desugared.top_items)));
}

test "impl-for-silent-nil: a pub error that reaches desugarProgram is desugared through its struct and impl containers" {
    // A `pub error` that survives to `desugarProgram` (script mode, or one
    // a macro emits) is rewritten there and its pieces desugared in their
    // containers: the error's own method's helper in the generated struct,
    // the override's helper in the generated impl.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc,
        \\pub error E {
        \\  pub fn message(e :: E) -> String {
        \\    String.join(for v <- [1] { Integer.to_string(v) }, ",")
        \\  }
        \\  pub fn doubled(values :: [i64]) -> [i64] {
        \\    for value <- values { value * 2 }
        \\  }
        \\}
    );
    defer parser.deinit();
    const program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    const desugared = try desugarer.desugarProgram(&program);

    var struct_helper_count: usize = 0;
    for (desugared.top_items) |item| {
        const struct_decl = switch (item) {
            .struct_decl, .priv_struct_decl => |decl| decl,
            else => continue,
        };
        struct_helper_count += try countLiftedForHelpersForTest(parser.interner, struct_decl.items);
    }
    try std.testing.expectEqual(@as(usize, 1), struct_helper_count);
    try std.testing.expectEqual(@as(usize, 1), try countImplLiftedForHelpersForTest(parser.interner, try onlyImplForTest(desugared.top_items)));
    try std.testing.expectEqual(@as(usize, 0), try countLiftedForHelpersForTest(parser.interner, desugared.top_items));
}

/// Count the compiler-generated private `__for_N` helpers among an impl's
/// functions, failing when one lacks compiler provenance.
fn countImplLiftedForHelpersForTest(interner: *const ast.StringInterner, impl: *const ast.ImplDecl) !usize {
    var helper_count: usize = 0;
    for (impl.functions) |function| {
        if (!std.mem.startsWith(u8, interner.get(function.name), "__for_")) continue;
        try std.testing.expectEqual(ast.FunctionDecl.Origin.compiler_generated, function.origin);
        try std.testing.expectEqual(ast.FunctionDecl.Visibility.private, function.visibility);
        helper_count += 1;
    }
    return helper_count;
}

/// The single impl among `top_items`.
fn onlyImplForTest(top_items: []const ast.TopItem) !*const ast.ImplDecl {
    var found: ?*const ast.ImplDecl = null;
    for (top_items) |item| {
        const impl = switch (item) {
            .impl_decl, .priv_impl_decl => |decl| decl,
            else => continue,
        };
        try std.testing.expect(found == null);
        found = impl;
    }
    return found orelse error.TestExpectedImpl;
}

test "impl-for-silent-nil: a for comprehension in a user impl method is lifted into a private helper of the impl" {
    // `desugarTopItem` used to pass an impl through untouched, so the
    // comprehension reached HIR raw and lowered to a silent `nil`. The impl
    // is its methods' container: the bare `__for_N(...)` call resolves in
    // the impl's scope, so the helper must be a private function of the
    // impl, and the method must call it instead of holding the `for`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc,
        \\pub protocol Scaling {
        \\  fn scaled(scaling) -> [i64]
        \\}
        \\
        \\pub struct Factor {
        \\  factor :: i64
        \\}
        \\
        \\pub impl Scaling for Factor {
        \\  pub fn scaled(scaling :: Factor) -> [i64] {
        \\    for element <- [1, 2] {
        \\      for column <- [10, 20] { element * column * scaling.factor }
        \\    }
        \\  }
        \\}
    );
    defer parser.deinit();
    const program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    const desugared = try desugarer.desugarProgram(&program);

    const impl = try onlyImplForTest(desugared.top_items);
    // The nested comprehension lifts two helpers, both into the impl.
    try std.testing.expectEqual(@as(usize, 2), try countImplLiftedForHelpersForTest(parser.interner, impl));
    try std.testing.expectEqual(@as(usize, 0), try countLiftedForHelpersForTest(parser.interner, desugared.top_items));
    for (desugared.structs) |struct_decl| {
        try std.testing.expectEqual(@as(usize, 0), try countLiftedForHelpersForTest(parser.interner, struct_decl.items));
    }
    const method = impl.functions[0];
    try std.testing.expectEqualStrings("scaled", parser.interner.get(method.name));
    const tail = method.clauses[0].body.?[method.clauses[0].body.?.len - 1];
    try std.testing.expect(tail == .expr and tail.expr.* == .call);
}

test "silent-nil S1: a bare function reference in a user impl method eta-expands against the impl's own scope" {
    // The impl's methods are collected into the impl's own scope. With no
    // scope to resolve in, `desugarImplDecl` left a bare `&double/1` raw,
    // so it reached HIR with no struct to name and lowered to a silent
    // `nil`. Resolved in the impl's scope, it eta-expands exactly as the
    // same reference does in a struct function.
    const Collector = @import("collector.zig").Collector;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc,
        \\pub protocol Doubling {
        \\  fn doubled(doubling) -> [i64]
        \\}
        \\
        \\pub struct Pair {
        \\  values :: [i64]
        \\}
        \\
        \\pub impl Doubling for Pair {
        \\  pub fn doubled(pair :: Pair) -> [i64] { Enum.map(pair.values, &double/1) }
        \\  fn double(value :: i64) -> i64 { value * 2 }
        \\}
    );
    defer parser.deinit();
    const program = try parser.parseProgram();

    var collector = try Collector.init(alloc, parser.interner, null);
    try collector.collectProgram(&program);
    try std.testing.expectEqual(@as(usize, 0), collector.errors.items.len);

    var desugarer = Desugarer.init(alloc, parser.interner, &collector.graph);
    const desugared = try desugarer.desugarProgram(&program);

    const impl = try onlyImplForTest(desugared.top_items);
    const method = impl.functions[0];
    try std.testing.expectEqualStrings("doubled", parser.interner.get(method.name));
    const call = method.clauses[0].body.?[0].expr.call;
    try std.testing.expectEqual(@as(usize, 2), call.args.len);
    try std.testing.expect(call.args[1].* == .anonymous_function);
    try std.testing.expect(std.mem.startsWith(u8, parser.interner.get(call.args[1].anonymous_function.decl.name), "__fnref_eta_"));
}

test "impl-for-silent-nil: two staged desugarers sharing counters never mint the same __for_N helper name" {
    // The staged pipeline gives each struct, graph impl and the top level
    // its own `Desugarer`. A per-instance counter restarts at 0, so a
    // struct and an impl of it desugared by different passes would both
    // own a `__for_0/1`, and two functions of one name and arity in one
    // container fuse into one.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc,
        \\pub struct First {
        \\  pub fn run(values :: [i64]) -> [i64] {
        \\    for value <- values { value + 1 }
        \\  }
        \\}
        \\
        \\pub struct Second {
        \\  pub fn run(values :: [i64]) -> [i64] {
        \\    for value <- values { value + 2 }
        \\  }
        \\}
    );
    defer parser.deinit();
    const program = try parser.parseProgram();
    const first_program = ast.Program{ .structs = program.structs[0..1], .top_items = &.{} };
    const second_program = ast.Program{ .structs = program.structs[1..2], .top_items = &.{} };

    var shared_counters: Desugarer.SharedCounters = .{};
    var first_desugarer = Desugarer.initWithSharedCounters(alloc, parser.interner, null, &shared_counters);
    const first_desugared = try first_desugarer.desugarProgram(&first_program);
    var second_desugarer = Desugarer.initWithSharedCounters(alloc, parser.interner, null, &shared_counters);
    const second_desugared = try second_desugarer.desugarProgram(&second_program);

    var helper_names: std.ArrayList([]const u8) = .empty;
    for ([_]ast.Program{ first_desugared, second_desugared }) |desugared| {
        for (desugared.structs[0].items) |item| {
            if (item != .priv_function) continue;
            const name = parser.interner.get(item.priv_function.name);
            if (!std.mem.startsWith(u8, name, "__for_")) continue;
            try helper_names.append(alloc, name);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), helper_names.items.len);
    try std.testing.expect(!std.mem.eql(u8, helper_names.items[0], helper_names.items[1]));
}

/// A one-clause compiler-generated anonymous-function expression for the
/// provenance-preservation tests: `fn(value) { value }` under `name`.
fn compilerGeneratedAnonymousFunctionForTest(
    alloc: std.mem.Allocator,
    interner: *ast.StringInterner,
    name: []const u8,
) !*const ast.Expr {
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };
    const value_name = try interner.intern("value");
    const value_pattern = try alloc.create(ast.Pattern);
    value_pattern.* = .{ .bind = .{ .meta = meta, .name = value_name } };
    const value_reference = try alloc.create(ast.Expr);
    value_reference.* = .{ .var_ref = .{ .meta = meta, .name = value_name } };
    const params = try alloc.alloc(ast.Param, 1);
    params[0] = .{ .meta = meta, .pattern = value_pattern, .type_annotation = null };
    const body = try alloc.alloc(ast.Stmt, 1);
    body[0] = .{ .expr = value_reference };
    const clauses = try alloc.alloc(ast.FunctionClause, 1);
    clauses[0] = .{
        .meta = meta,
        .params = params,
        .return_type = null,
        .refinement = null,
        .type_bounds = &.{},
        .body = body,
    };
    const decl = try alloc.create(ast.FunctionDecl);
    decl.* = .{
        .meta = meta,
        .name = try interner.intern(name),
        .visibility = .private,
        .clauses = clauses,
        .origin = .compiler_generated,
    };
    const expr = try alloc.create(ast.Expr);
    expr.* = .{ .anonymous_function = .{ .meta = meta, .decl = decl } };
    return expr;
}

test "RESIDUAL-05 N1: rebuilding an anonymous function declaration keeps its provenance" {
    // The per-expansion rename and the closure capture rewrite rebuild the
    // declaration; provenance must ride along like every other field.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var interner = ast.StringInterner.init(alloc);
    var desugarer = Desugarer.init(alloc, &interner, null);

    const anonymous = try compilerGeneratedAnonymousFunctionForTest(alloc, &interner, "__anon_fn_0");

    const uniquified = try desugarer.uniquifyAnonymousFunctionDecl(anonymous.anonymous_function.decl);
    try std.testing.expect(uniquified != anonymous.anonymous_function.decl);
    try std.testing.expectEqual(ast.FunctionDecl.Origin.compiler_generated, uniquified.origin);

    var capture_set = std.AutoHashMap(ast.StringId, void).init(alloc);
    const rewritten = try desugarer.rewriteCaptureExpr(anonymous, try interner.intern("self"), &capture_set);
    try std.testing.expect(rewritten.anonymous_function.decl != anonymous.anonymous_function.decl);
    try std.testing.expectEqual(ast.FunctionDecl.Origin.compiler_generated, rewritten.anonymous_function.decl.origin);
}

test "P1-02-A residual 3: desugaring a function declaration keeps every field it does not rewrite" {
    // `desugarFunctionDecl` rebuilds the declaration around its desugared
    // clauses; the macro-time name expression must ride along like
    // provenance does, not be dropped by a field-by-field rebuild.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var interner = ast.StringInterner.init(alloc);
    var desugarer = Desugarer.init(alloc, &interner, null);

    const anonymous = try compilerGeneratedAnonymousFunctionForTest(alloc, &interner, "__anon_fn_0");
    const name_expression = try alloc.create(ast.Expr);
    name_expression.* = .{ .atom_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = try interner.intern("generated") } };
    var declaration = anonymous.anonymous_function.decl.*;
    declaration.name_expr = name_expression;

    const desugared = try desugarer.desugarFunctionDecl(&declaration);
    try std.testing.expect(desugared != &declaration);
    try std.testing.expectEqual(@as(?*const ast.Expr, name_expression), desugared.name_expr);
    try std.testing.expectEqual(ast.FunctionDecl.Origin.compiler_generated, desugared.origin);
    try std.testing.expectEqual(declaration.name, desugared.name);
    try std.testing.expectEqual(declaration.visibility, desugared.visibility);
}

test "RESIDUAL-05 N6: the function-reference eta wrapper is compiler-generated and admitted by the final collection" {
    // `__fnref_eta_` is a reserved compiler namespace; the wrapper desugar
    // mints for `&Struct.fn/arity` in argument position must carry the
    // provenance that admits it.
    const Collector = @import("collector.zig").Collector;
    const source =
        \\pub struct Test {
        \\  pub fn double(x :: i64) -> i64 { x * 2 }
        \\  pub fn apply(f, x :: i64) -> i64 { f(x) }
        \\  pub fn run() -> i64 { apply(&Test.double/1, 3) }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var first_collector = try Collector.init(alloc, parser.interner, null);
    try first_collector.collectProgram(&program);
    try std.testing.expectEqual(@as(usize, 0), first_collector.errors.items.len);

    var desugarer = Desugarer.init(alloc, parser.interner, &first_collector.graph);
    const desugared = try desugarer.desugarProgram(&program);

    var wrapper: ?*const ast.FunctionDecl = null;
    for (desugared.structs[0].items) |item| {
        if (item != .function) continue;
        if (!std.mem.eql(u8, parser.interner.get(item.function.name), "run")) continue;
        const call = item.function.clauses[0].body.?[0].expr.call;
        wrapper = call.args[0].anonymous_function.decl;
    }
    try std.testing.expect(wrapper != null);
    try std.testing.expect(std.mem.startsWith(u8, parser.interner.get(wrapper.?.name), "__fnref_eta_"));
    try std.testing.expectEqual(ast.FunctionDecl.Origin.compiler_generated, wrapper.?.origin);

    var final_collector = try Collector.init(alloc, parser.interner, null);
    try final_collector.collectProgram(&desugared);
    try std.testing.expectEqual(@as(usize, 0), final_collector.errors.items.len);
}

// ============================================================
// Phase 1.2 `pub error` desugar tests
// ============================================================

test "desugar rewrites pub error into pub struct + pub impl Error" {
    // The canonical Phase 1.2 acceptance shape: `pub error
    // TimeoutError {}` becomes a `pub struct TimeoutError {
    // message :: String = "TimeoutError" }` plus a
    // `pub impl Error for TimeoutError` whose four protocol methods
    // (`message/1`, `kind/1`, `source/1`, `code/1`) are auto-generated
    // with the expected default bodies.
    const source =
        \\pub error TimeoutError {}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    var program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    try desugarer.desugarErrorDecls(&program);

    // No `error_decl` survives the desugar.
    var saw_struct = false;
    var saw_impl = false;
    for (program.top_items) |item| {
        try std.testing.expect(item != .error_decl);
        try std.testing.expect(item != .priv_error_decl);
        if (item == .struct_decl) saw_struct = true;
        if (item == .impl_decl) saw_impl = true;
    }
    try std.testing.expect(saw_struct);
    try std.testing.expect(saw_impl);

    // The generated struct lives in `program.structs` too so
    // `buildStructPrograms` discovers it alongside parser-emitted
    // structs.
    var saw_struct_in_structs = false;
    for (program.structs) |sd| {
        if (sd.name.parts.len == 1 and std.mem.eql(
            u8,
            parser.interner.get(sd.name.parts[0]),
            "TimeoutError",
        )) {
            saw_struct_in_structs = true;
            // Auto-injected `message :: String = "TimeoutError"` field
            // plus auto-injected `cause :: Option(Error) = Option.None`
            // field (Phase 1.2.5.e).
            try std.testing.expectEqual(@as(usize, 2), sd.fields.len);
            // First field stays `message` because the cause field is
            // appended after the message field in step 2 of the desugar.
            try std.testing.expectEqualStrings("message", parser.interner.get(sd.fields[0].name));
            const default = sd.fields[0].default orelse return error.TestExpectedDefault;
            try std.testing.expect(default.* == .string_literal);
            try std.testing.expectEqualStrings("TimeoutError", parser.interner.get(default.string_literal.value));
            try std.testing.expectEqualStrings("cause", parser.interner.get(sd.fields[1].name));
            try std.testing.expect(!sd.is_private);
        }
    }
    try std.testing.expect(saw_struct_in_structs);

    // The generated impl declares the four protocol methods.
    var impl_found = false;
    for (program.top_items) |item| {
        switch (item) {
            .impl_decl => |impl_d| {
                try std.testing.expectEqualStrings("Error", parser.interner.get(impl_d.protocol_name.parts[0]));
                try std.testing.expectEqualStrings("TimeoutError", parser.interner.get(impl_d.target_type.parts[0]));
                try std.testing.expect(!impl_d.is_private);
                try std.testing.expectEqual(@as(usize, 4), impl_d.functions.len);
                var seen_message = false;
                var seen_kind = false;
                var seen_source = false;
                var seen_code = false;
                for (impl_d.functions) |func| {
                    const fn_name = parser.interner.get(func.name);
                    if (std.mem.eql(u8, fn_name, "message")) seen_message = true;
                    if (std.mem.eql(u8, fn_name, "kind")) seen_kind = true;
                    if (std.mem.eql(u8, fn_name, "source")) seen_source = true;
                    if (std.mem.eql(u8, fn_name, "code")) seen_code = true;
                    try std.testing.expectEqual(ast.FunctionDecl.Visibility.public, func.visibility);
                }
                try std.testing.expect(seen_message and seen_kind and seen_source and seen_code);
                impl_found = true;
            },
            else => {},
        }
    }
    try std.testing.expect(impl_found);
}

test "desugar preserves user-declared message field default" {
    // The user-declared `message :: String = "custom"` wins over the
    // auto-injection. The desugared struct has exactly one `message`
    // field with the user's default expression.
    const source =
        \\pub error NotConnected {
        \\  message :: String = "no active connection"
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    var program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    try desugarer.desugarErrorDecls(&program);

    var fields_seen: usize = 0;
    var custom_seen = false;
    for (program.structs) |sd| {
        if (!std.mem.eql(u8, parser.interner.get(sd.name.parts[0]), "NotConnected")) continue;
        for (sd.fields) |field| {
            fields_seen += 1;
            if (std.mem.eql(u8, parser.interner.get(field.name), "message")) {
                const default = field.default orelse return error.TestExpectedDefault;
                try std.testing.expect(default.* == .string_literal);
                if (std.mem.eql(u8, parser.interner.get(default.string_literal.value), "no active connection")) {
                    custom_seen = true;
                }
            }
        }
    }
    // With Phase 1.2.5.e: user `message` + auto-injected `cause` = 2 fields.
    try std.testing.expectEqual(@as(usize, 2), fields_seen);
    try std.testing.expect(custom_seen);
}

test "desugar routes inline pub fn message/1 into the Error impl" {
    // The user's inline `pub fn message(self) -> String` matches the
    // protocol method by name+arity and becomes the impl's `message/1`
    // body. The auto-generated `self.message` field read does NOT fire
    // — the user's expression appears verbatim inside the impl
    // method.
    const source =
        \\pub error KeyError {
        \\  key :: Atom
        \\  pub fn message(self :: KeyError) -> String {
        \\    "overridden"
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    var program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    try desugarer.desugarErrorDecls(&program);

    var message_body_string: ?[]const u8 = null;
    for (program.top_items) |item| {
        if (item != .impl_decl) continue;
        for (item.impl_decl.functions) |func| {
            if (!std.mem.eql(u8, parser.interner.get(func.name), "message")) continue;
            const body = func.clauses[0].body orelse return error.TestExpectedBody;
            // Body shape: a single statement that returns the string
            // literal "overridden".
            try std.testing.expectEqual(@as(usize, 1), body.len);
            const stmt = body[0];
            try std.testing.expect(stmt == .expr);
            const expr = stmt.expr.*;
            try std.testing.expect(expr == .string_literal);
            message_body_string = parser.interner.get(expr.string_literal.value);
        }
    }
    try std.testing.expect(message_body_string != null);
    try std.testing.expectEqualStrings("overridden", message_body_string.?);
}

test "desugar bare `error` produces non-pub struct and impl" {
    const source =
        \\error InternalIce {}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    var program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    try desugarer.desugarErrorDecls(&program);

    var saw_priv_struct = false;
    var saw_priv_impl = false;
    for (program.top_items) |item| {
        if (item == .priv_struct_decl) saw_priv_struct = true;
        if (item == .priv_impl_decl) saw_priv_impl = true;
    }
    try std.testing.expect(saw_priv_struct);
    try std.testing.expect(saw_priv_impl);
}

test "desugar threads `@code Zxxxx` into the auto-generated code/1 body" {
    // The desugar consumes a leading `@code Zxxxx` attribute and
    // synthesizes `code/1` with body `Option.Some(:Zxxxx)`. The
    // attribute is removed from the output stream so the desugared
    // struct's attribute set stays clean.
    const source =
        \\@code Z3041
        \\pub error ParseError {}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    var program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    try desugarer.desugarErrorDecls(&program);

    // No `@code` attribute survives in top_items.
    for (program.top_items) |item| {
        if (item == .attribute) {
            const name = parser.interner.get(item.attribute.name);
            try std.testing.expect(!std.mem.eql(u8, name, "code"));
        }
    }

    // The impl's `code/1` body wraps the captured `Z3041` atom in
    // `Option.Some`.
    var saw_some_z3041 = false;
    for (program.top_items) |item| {
        if (item != .impl_decl) continue;
        for (item.impl_decl.functions) |func| {
            if (!std.mem.eql(u8, parser.interner.get(func.name), "code")) continue;
            const body = func.clauses[0].body orelse return error.TestExpectedBody;
            try std.testing.expectEqual(@as(usize, 1), body.len);
            const expr = body[0].expr.*;
            // Shape: `Option.Some(:Z3041)` — a call expression whose
            // callee is `field_access(struct_ref(Option), Some)` and
            // arg is the atom literal `:Z3041`.
            try std.testing.expect(expr == .call);
            try std.testing.expectEqual(@as(usize, 1), expr.call.args.len);
            const arg = expr.call.args[0].*;
            try std.testing.expect(arg == .atom_literal);
            try std.testing.expectEqualStrings("Z3041", parser.interner.get(arg.atom_literal.value));
            saw_some_z3041 = true;
        }
    }
    try std.testing.expect(saw_some_z3041);
}

test "desugar auto-injects cause :: Option(Error) = Option.None on pub error" {
    // Phase 1.2.5.e: every `pub error` must auto-inject `cause ::
    // Option(Error) = Option.None` alongside the auto-injected
    // `message :: String` field. The default value is the parser-shape
    // `Option.None` (a `struct_ref` whose parts are `[Option, None]`)
    // so HIR's tagged-union-variant-from-struct_ref path picks up the
    // contextual `Option(Error)` instantiation.
    const source =
        \\pub error TimeoutError {}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    var program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    try desugarer.desugarErrorDecls(&program);

    var saw_struct = false;
    for (program.structs) |sd| {
        if (sd.name.parts.len != 1) continue;
        if (!std.mem.eql(u8, parser.interner.get(sd.name.parts[0]), "TimeoutError")) continue;
        saw_struct = true;
        try std.testing.expectEqual(@as(usize, 2), sd.fields.len);

        var seen_message = false;
        var seen_cause = false;
        for (sd.fields) |field| {
            const field_name = parser.interner.get(field.name);
            if (std.mem.eql(u8, field_name, "message")) {
                seen_message = true;
                continue;
            }
            if (std.mem.eql(u8, field_name, "cause")) {
                seen_cause = true;
                // Type annotation: `Option(Error)`.
                try std.testing.expect(field.type_expr.* == .name);
                try std.testing.expectEqualStrings(
                    "Option",
                    parser.interner.get(field.type_expr.name.name),
                );
                try std.testing.expectEqual(@as(usize, 1), field.type_expr.name.args.len);
                const arg_expr = field.type_expr.name.args[0];
                try std.testing.expect(arg_expr.* == .name);
                try std.testing.expectEqualStrings(
                    "Error",
                    parser.interner.get(arg_expr.name.name),
                );
                // Default expression: `Option.None` shape — a two-part
                // struct_ref so HIR's tagged-union-variant-from-struct_ref
                // path infers the parametric Option(Error) instantiation
                // from the field's declared type.
                const default = field.default orelse return error.TestExpectedDefault;
                try std.testing.expect(default.* == .struct_ref);
                try std.testing.expectEqual(@as(usize, 2), default.struct_ref.name.parts.len);
                try std.testing.expectEqualStrings(
                    "Option",
                    parser.interner.get(default.struct_ref.name.parts[0]),
                );
                try std.testing.expectEqualStrings(
                    "None",
                    parser.interner.get(default.struct_ref.name.parts[1]),
                );
                continue;
            }
        }
        try std.testing.expect(seen_message);
        try std.testing.expect(seen_cause);
    }
    try std.testing.expect(saw_struct);
}

test "desugar preserves user-declared cause field" {
    // The user-declared `cause :: Option(Error) = Option.Some(...)`
    // wins over auto-injection. The desugared struct has exactly one
    // `cause` field with the user's default expression.
    const source =
        \\pub error WrappedError {
        \\  cause :: Option(Error) = Option.None
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    var program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    try desugarer.desugarErrorDecls(&program);

    var cause_count: usize = 0;
    for (program.structs) |sd| {
        if (!std.mem.eql(u8, parser.interner.get(sd.name.parts[0]), "WrappedError")) continue;
        for (sd.fields) |field| {
            if (std.mem.eql(u8, parser.interner.get(field.name), "cause")) {
                cause_count += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 1), cause_count);
}

test "desugar source/1 default body reads self.cause" {
    // Phase 1.2.5.e: with `cause` auto-injected, the auto-generated
    // `source/1` returns `self.cause` (not the Phase 1.2 placeholder
    // `Option.None` constant).
    const source =
        \\pub error TimeoutError {}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    var program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    try desugarer.desugarErrorDecls(&program);

    var saw_source_field_read = false;
    for (program.top_items) |item| {
        if (item != .impl_decl) continue;
        for (item.impl_decl.functions) |func| {
            if (!std.mem.eql(u8, parser.interner.get(func.name), "source")) continue;
            const body = func.clauses[0].body orelse return error.TestExpectedBody;
            try std.testing.expectEqual(@as(usize, 1), body.len);
            const stmt = body[0];
            try std.testing.expect(stmt == .expr);
            const expr = stmt.expr.*;
            // Expect `self.cause` field-access expression, NOT a
            // bare Option.None struct_ref.
            try std.testing.expect(expr == .field_access);
            try std.testing.expectEqualStrings(
                "cause",
                parser.interner.get(expr.field_access.field),
            );
            const object = expr.field_access.object.*;
            try std.testing.expect(object == .var_ref);
            try std.testing.expectEqualStrings(
                "self",
                parser.interner.get(object.var_ref.name),
            );
            saw_source_field_read = true;
        }
    }
    try std.testing.expect(saw_source_field_read);
}

test "struct-level expressions synthesize public run function during desugar" {
    const source =
        \\pub struct Test {
        \\  marker()
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    const desugared = try desugarer.desugarProgram(&program);

    const run_name = parser.interner.lookupExisting("run").?;
    const string_name = parser.interner.lookupExisting("String").?;
    var found_run = false;
    for (desugared.structs[0].items) |item| {
        if (item == .function and item.function.name == run_name) {
            found_run = true;
            try std.testing.expectEqual(ast.FunctionDecl.Visibility.public, item.function.visibility);
            try std.testing.expectEqual(@as(usize, 1), item.function.clauses.len);
            const clause = item.function.clauses[0];
            try std.testing.expectEqual(@as(usize, 0), clause.params.len);
            try std.testing.expect(clause.return_type.?.* == .name);
            try std.testing.expectEqual(string_name, clause.return_type.?.name.name);
            try std.testing.expectEqual(@as(usize, 1), clause.body.?.len);
            try std.testing.expect(clause.body.?[0].expr.* == .call);
        }
    }
    try std.testing.expect(found_run);
}

test "struct-level expressions do not duplicate existing run function" {
    const source =
        \\pub struct Test {
        \\  marker()
        \\
        \\  pub fn run() -> String {
        \\    "existing"
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, source);
    defer parser.deinit();
    const program = try parser.parseProgram();

    var desugarer = Desugarer.init(alloc, parser.interner, null);
    const desugared = try desugarer.desugarProgram(&program);

    const run_name = parser.interner.lookupExisting("run").?;
    var run_count: usize = 0;
    for (desugared.structs[0].items) |item| {
        if (item == .function and item.function.name == run_name) {
            run_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), run_count);
}

test "collectAllStructFields includes inherited fields in parent-first order" {
    const allocator = std.testing.allocator;
    var interner = ast.StringInterner.init(allocator);
    defer interner.deinit();

    const root_name = try interner.intern("Root");
    const parent_name = try interner.intern("Parent");
    const child_name = try interner.intern("Child");
    const root_field_name = try interner.intern("root");
    const parent_field_name = try interner.intern("parent");
    const child_field_name = try interner.intern("child");
    const i64_name = try interner.intern("i64");
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };
    const i64_type = ast.TypeExpr{ .name = .{ .meta = meta, .name = i64_name, .args = &.{} } };

    const root_fields = [_]ast.StructFieldDecl{.{
        .meta = meta,
        .name = root_field_name,
        .type_expr = &i64_type,
        .default = null,
    }};
    const parent_fields = [_]ast.StructFieldDecl{.{
        .meta = meta,
        .name = parent_field_name,
        .type_expr = &i64_type,
        .default = null,
    }};
    const child_fields = [_]ast.StructFieldDecl{.{
        .meta = meta,
        .name = child_field_name,
        .type_expr = &i64_type,
        .default = null,
    }};

    const root_parts = [_]ast.StringId{root_name};
    const parent_parts = [_]ast.StringId{parent_name};
    const child_parts = [_]ast.StringId{child_name};
    const root_decl = ast.StructDecl{
        .meta = meta,
        .name = .{ .parts = root_parts[0..], .span = meta.span },
        .fields = root_fields[0..],
    };
    const parent_decl = ast.StructDecl{
        .meta = meta,
        .name = .{ .parts = parent_parts[0..], .span = meta.span },
        .parent = root_decl.name,
        .fields = parent_fields[0..],
    };
    const child_decl = ast.StructDecl{
        .meta = meta,
        .name = .{ .parts = child_parts[0..], .span = meta.span },
        .parent = parent_decl.name,
        .fields = child_fields[0..],
    };

    var graph = try scope_mod.ScopeGraph.init(allocator);
    defer graph.deinit();
    _ = try graph.registerType(root_name, graph.prelude_scope, .{ .struct_type = &root_decl }, &.{}, .{ .start = 0, .end = 0 });
    _ = try graph.registerType(parent_name, graph.prelude_scope, .{ .struct_type = &parent_decl }, &.{}, .{ .start = 0, .end = 0 });
    _ = try graph.registerType(child_name, graph.prelude_scope, .{ .struct_type = &child_decl }, &.{}, .{ .start = 0, .end = 0 });

    var desugarer = Desugarer.init(allocator, &interner, &graph);
    const collected = try desugarer.collectAllStructFields(&child_decl);
    defer collected.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 3), collected.fields.len);
    try std.testing.expectEqualStrings("root", interner.get(collected.fields[0].name));
    try std.testing.expectEqualStrings("parent", interner.get(collected.fields[1].name));
    try std.testing.expectEqualStrings("child", interner.get(collected.fields[2].name));
}

test "an update of a generic struct is a literal of the same instance" {
    const Collector = @import("collector.zig").Collector;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc,
        \\pub struct Crate(item) {
        \\  value :: item
        \\  size :: i64
        \\}
        \\
        \\pub struct Test {
        \\  pub fn run(crate :: Crate([i64])) -> Crate([i64]) {
        \\    %Crate([i64]){crate | size: 5}
        \\  }
        \\}
    );
    const program = try parser.parseProgram();
    var collector = try Collector.init(alloc, parser.interner, null);
    try collector.collectProgram(&program);
    var desugarer = Desugarer.init(alloc, parser.interner, &collector.graph);
    const desugared = try desugarer.desugarProgram(&program);

    const literal = desugared.structs[1].items[0].function.clauses[0].body.?[0].expr.struct_expr;
    try std.testing.expectEqual(@as(?*const ast.Expr, null), literal.update_source);
    try std.testing.expectEqual(@as(usize, 2), literal.fields.len);
    try std.testing.expect(literal.type_args_parens_present);
    try std.testing.expectEqual(@as(usize, 1), literal.type_args.len);
    try std.testing.expect(literal.type_args[0].* == .list);
}

test "struct update propagates OOM while collecting inherited fields" {
    const setup_allocator = std.testing.allocator;
    var interner = ast.StringInterner.init(setup_allocator);
    defer interner.deinit();

    const parent_name = try interner.intern("Parent");
    const child_name = try interner.intern("Child");
    const parent_field_name = try interner.intern("parent");
    const child_field_name = try interner.intern("child");
    const i64_name = try interner.intern("i64");
    const source_name = try interner.intern("source");
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };
    const i64_type = ast.TypeExpr{ .name = .{ .meta = meta, .name = i64_name, .args = &.{} } };

    const parent_fields = [_]ast.StructFieldDecl{.{
        .meta = meta,
        .name = parent_field_name,
        .type_expr = &i64_type,
        .default = null,
    }};
    const child_fields = [_]ast.StructFieldDecl{.{
        .meta = meta,
        .name = child_field_name,
        .type_expr = &i64_type,
        .default = null,
    }};

    const parent_parts = [_]ast.StringId{parent_name};
    const child_parts = [_]ast.StringId{child_name};
    const parent_decl = ast.StructDecl{
        .meta = meta,
        .name = .{ .parts = parent_parts[0..], .span = meta.span },
        .fields = parent_fields[0..],
    };
    const child_decl = ast.StructDecl{
        .meta = meta,
        .name = .{ .parts = child_parts[0..], .span = meta.span },
        .parent = parent_decl.name,
        .fields = child_fields[0..],
    };

    var graph = try scope_mod.ScopeGraph.init(setup_allocator);
    defer graph.deinit();
    _ = try graph.registerType(parent_name, graph.prelude_scope, .{ .struct_type = &parent_decl }, &.{}, .{ .start = 0, .end = 0 });
    _ = try graph.registerType(child_name, graph.prelude_scope, .{ .struct_type = &child_decl }, &.{}, .{ .start = 0, .end = 0 });

    const source_expr = ast.Expr{ .var_ref = .{ .meta = meta, .name = source_name } };
    const original = ast.StructExpr{
        .meta = meta,
        .struct_name = .{ .parts = child_parts[0..], .span = meta.span },
        .update_source = &source_expr,
        .fields = &.{},
    };

    var failing_allocator = std.testing.FailingAllocator.init(setup_allocator, .{ .fail_index = 0 });
    var desugarer = Desugarer.init(failing_allocator.allocator(), &interner, &graph);

    try std.testing.expectError(
        error.OutOfMemory,
        desugarer.desugarStructUpdate(original, &source_expr, &.{}),
    );
    try std.testing.expect(failing_allocator.has_induced_failure);
}

/// A program that is desugared and type-checked. All of it lives in the
/// allocator of `desugarAndCheckForTest`.
const CheckedSourceForTest = struct {
    source: []const u8,
    interner: *ast.StringInterner,
    desugared: ast.Program,
    checker: *@import("types.zig").TypeChecker,

    /// Expects exactly one error, `message`, reported at the text `location`.
    fn expectOnlyError(self: CheckedSourceForTest, message: []const u8, location: []const u8) !void {
        const errors = self.checker.errors.items;
        if (errors.len != 1 or !std.mem.eql(u8, message, errors[0].message)) {
            std.debug.print("expected the one error \"{s}\", got {d}:\n", .{ message, errors.len });
            for (errors) |err| std.debug.print("  {s}\n", .{err.message});
            return error.TestExpectedDiagnostic;
        }
        try std.testing.expectEqualStrings(location, self.source[errors[0].span.start..errors[0].span.end]);
    }
};

pub fn desugarAndCheckForTest(arena: std.mem.Allocator, source: []const u8) !CheckedSourceForTest {
    const Collector = @import("collector.zig").Collector;
    const TypeChecker = @import("types.zig").TypeChecker;

    const parser = try arena.create(Parser);
    parser.* = try Parser.init(arena, source);
    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var surface = try Collector.init(arena, parser.interner, null);
    try surface.collectProgram(&program);
    try std.testing.expectEqual(@as(usize, 0), surface.errors.items.len);
    var desugarer = Desugarer.init(arena, parser.interner, &surface.graph);
    const desugared = try desugarer.desugarProgram(&program);

    const collector = try arena.create(Collector);
    collector.* = try Collector.init(arena, parser.interner, null);
    try collector.collectProgram(&desugared);
    try collector.registerImplFunctionsInTargetScopes();
    const checker = try arena.create(TypeChecker);
    checker.* = try TypeChecker.init(arena, parser.interner, &collector.graph);
    try checker.checkProgram(&desugared);
    return .{ .source = source, .interner = parser.interner, .desugared = desugared, .checker = checker };
}

const struct_update_declarations_for_test =
    \\pub struct Shapes.Box {
    \\  width :: i64
    \\  height :: i64
    \\}
    \\
    \\pub struct Box {
    \\  height :: i64
    \\  weight :: i64
    \\}
    \\
    \\pub struct Child extends Box {
    \\  weight :: i64
    \\  age :: i64
    \\}
    \\
    \\pub struct Shapes.Slot(content) {
    \\  value :: content
    \\  step :: i64
    \\}
    \\
    \\pub struct Shapes.Only {
    \\  size :: i64
    \\}
    \\
    \\pub struct Outer {
    \\  struct Inner {
    \\    left :: i64
    \\    right :: i64
    \\  }
    \\}
    \\
    \\pub struct Shape {
    \\  sides :: i64
    \\}
    \\
    \\pub struct Shape.Square extends Shape {
    \\  sides :: i64 = 4
    \\}
    \\
    \\pub struct Circle extends Shape {
    \\  radius :: i64
    \\}
    \\
    \\
;

/// `struct_update_declarations_for_test` and a function that binds
/// `expression`, which can use a parameter `base` of the type `base_type`.
fn structUpdateSourceForTest(arena: std.mem.Allocator, base_type: []const u8, expression: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}pub struct Test {{\n  pub fn run(base :: {s}) -> Nil {{\n    _value = {s}\n    nil\n  }}\n}}\n", .{
        struct_update_declarations_for_test, base_type, expression,
    });
}

test "a struct update sets every field of the struct that its full name names" {
    const cases = [_]struct { base_type: []const u8, update: []const u8, copied: []const []const u8, set: []const u8 }{
        .{ .base_type = "Shapes.Box", .update = "%Shapes.Box{base | height: 3}", .copied = &.{"width"}, .set = "height" },
        .{ .base_type = "Shapes.Box", .update = "(%{base | width: 3} :: Shapes.Box)", .copied = &.{"height"}, .set = "width" },
        .{ .base_type = "Box", .update = "%Box{base | height: 3}", .copied = &.{"weight"}, .set = "height" },
        .{ .base_type = "Inner", .update = "%Inner{base | right: 3}", .copied = &.{"left"}, .set = "right" },
        .{ .base_type = "Inner", .update = "%Outer.Inner{base | right: 3}", .copied = &.{"left"}, .set = "right" },
        // The child repeats a field of its parent, which is one field.
        .{ .base_type = "Child", .update = "%Child{base | age: 3}", .copied = &.{ "height", "weight" }, .set = "age" },
        .{ .base_type = "Shapes.Slot(i64)", .update = "%Shapes.Slot(i64){base | value: 3}", .copied = &.{"step"}, .set = "value" },
    };
    for (cases) |case| {
        errdefer std.debug.print("in {s}\n", .{case.update});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const checked = try desugarAndCheckForTest(arena.allocator(), try structUpdateSourceForTest(arena.allocator(), case.base_type, case.update));
        try std.testing.expectEqual(@as(usize, 0), checked.checker.errors.items.len);

        const structs = checked.desugared.structs;
        const update = structs[structs.len - 1].items[0].function.clauses[0].body.?[0].assignment.value.struct_expr;
        try std.testing.expectEqual(@as(?*const ast.Expr, null), update.update_source);
        try std.testing.expectEqual(case.copied.len + 1, update.fields.len);
        for (update.fields) |field| {
            const name = checked.interner.get(field.name);
            if (std.mem.eql(u8, name, case.set)) {
                try std.testing.expectEqual(@as(i64, 3), field.value.int_literal.value);
                continue;
            }
            try std.testing.expectEqualStrings(name, checked.interner.get(field.value.field_access.field));
            try std.testing.expectEqualStrings("base", checked.interner.get(field.value.field_access.object.var_ref.name));
            for (case.copied) |copied| {
                if (std.mem.eql(u8, name, copied)) break;
            } else return error.TestUnexpectedField;
        }
    }
}

test "a struct update sets its new values as they are written and copies the other fields after them" {
    const cases = [_]struct { base_type: []const u8, update: []const u8, order: []const []const u8 }{
        .{ .base_type = "Box", .update = "%Box{base | weight: 3, height: 4}", .order = &.{ "weight", "height" } },
        .{ .base_type = "Shapes.Box", .update = "%Shapes.Box{base | height: 3, width: 4}", .order = &.{ "height", "width" } },
        .{ .base_type = "Shapes.Box", .update = "(%{base | height: 3, width: 4} :: Shapes.Box)", .order = &.{ "height", "width" } },
        .{ .base_type = "Child", .update = "%Child{base | age: 3, height: 4}", .order = &.{ "age", "height", "weight" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("in {s}\n", .{case.update});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const checked = try desugarAndCheckForTest(arena.allocator(), try structUpdateSourceForTest(arena.allocator(), case.base_type, case.update));
        try std.testing.expectEqual(@as(usize, 0), checked.checker.errors.items.len);

        const structs = checked.desugared.structs;
        const fields = structs[structs.len - 1].items[0].function.clauses[0].body.?[0].assignment.value.struct_expr.fields;
        try std.testing.expectEqual(case.order.len, fields.len);
        for (case.order, fields) |name, field| try std.testing.expectEqualStrings(name, checked.interner.get(field.name));
    }
}

test "a struct update or literal that names no struct is refused where the name is written" {
    // `Nope.Box`, `Box.Box`, `Outer.Box` and `Shapes.Inner` end in the name of
    // a struct, and `Only` is how the name of one ends.
    const names = [_][]const u8{ "Nope", "Nope.Box", "Box.Box", "Outer.Box", "Shapes.Inner", "Only" };
    for (names) |name| {
        for ([_]enum { update, annotated_update, literal }{ .update, .annotated_update, .literal }) |form| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const expression = switch (form) {
                .update => try std.fmt.allocPrint(alloc, "%{s}{{base | size: 3}}", .{name}),
                .annotated_update => try std.fmt.allocPrint(alloc, "(%{{base | size: 3}} :: {s})", .{name}),
                .literal => try std.fmt.allocPrint(alloc, "%{s}{{size: 3}}", .{name}),
            };
            errdefer std.debug.print("in {s}\n", .{expression});
            const checked = try desugarAndCheckForTest(alloc, try structUpdateSourceForTest(alloc, "Shapes.Only", expression));
            try checked.expectOnlyError(try std.fmt.allocPrint(alloc, "I cannot find a type named `{s}`", .{name}), name);
            if (std.mem.eql(u8, name, "Only")) try std.testing.expectEqualStrings("did you mean `Shapes.Only`?", checked.checker.errors.items[0].help orelse "");
        }
    }
}

test "a rescue arm that names no error is refused where the name is written" {
    const names = [_][]const u8{ "Nope", "Nope.Box", "Outer.Box", "Shapes.Inner", "Only", "String" };
    for (names) |name| {
        errdefer std.debug.print("in {s}\n", .{name});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const attempt = try std.fmt.allocPrint(alloc, "try {{ base.size }} rescue {{ %{s}{{size: size}} -> size }}", .{name});
        const checked = try desugarAndCheckForTest(alloc, try structUpdateSourceForTest(alloc, "Shapes.Only", attempt));
        try checked.expectOnlyError(try std.fmt.allocPrint(alloc, "I cannot find a type named `{s}`", .{name}), name);
        if (std.mem.eql(u8, name, "Only")) try std.testing.expectEqualStrings("did you mean `Shapes.Only`?", checked.checker.errors.items[0].help orelse "");
    }
}

test "a struct update is held to the struct's fields and type parameters like a literal" {
    const cases = [_]struct { base_type: []const u8, expression: []const u8, message: []const u8, location: []const u8 }{
        .{ .base_type = "Box", .expression = "%Box{base | depth: 3}", .message = "unknown field `depth` in struct `Box`", .location = "3" },
        .{ .base_type = "Box", .expression = "%Box{base | height: 3, height: 4}", .message = "field `height` of struct `Box` is set twice", .location = "4" },
        .{ .base_type = "Box", .expression = "%Box{height: 3, weight: 5, height: 4}", .message = "field `height` of struct `Box` is set twice", .location = "4" },
        // `Shape.Square` has a default for the field, its parent has none.
        .{ .base_type = "Circle", .expression = "%Circle{radius: 3}", .message = "missing required field `sides` in struct `Circle`", .location = "%Circle{radius: 3}" },
        .{ .base_type = "Shapes.Slot(i64)", .expression = "%Shapes.Slot(i64){base | value: \"text\"}", .message = "field `value` expects `i64`, got `String`", .location = "\"text\"" },
        .{ .base_type = "Shapes.Slot(i64)", .expression = "%Shapes.Slot(i64, i64){base | value: 3}", .message = "`Shapes.Slot` expects 1 type parameter, got 2", .location = "%Shapes.Slot(i64, i64){base | value: 3}" },
        .{ .base_type = "Shapes.Slot(i64)", .expression = "%Shapes.Slot(){base | value: 3}", .message = "`Shapes.Slot` expects 1 type parameter, got 0", .location = "%Shapes.Slot(){base | value: 3}" },
    };
    for (cases) |case| {
        errdefer std.debug.print("in {s}\n", .{case.expression});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const checked = try desugarAndCheckForTest(arena.allocator(), try structUpdateSourceForTest(arena.allocator(), case.base_type, case.expression));
        try checked.expectOnlyError(case.message, case.location);
    }
}
