const std = @import("std");
const ast = @import("ast.zig");
const scope_mod = @import("scope.zig");

// ============================================================
// Name resolver
//
// Walks the AST and resolves:
//   - Variable references to bindings in scope
//   - Type names to registered types
//   - Function calls to function families
//   - Struct references via aliases
//
// Annotates AST nodes with scope_id information.
// ============================================================

pub const Resolver = struct {
    allocator: std.mem.Allocator,
    graph: *scope_mod.ScopeGraph,
    interner: *const ast.StringInterner,
    errors: std.ArrayList(Error),
    current_scope: scope_mod.ScopeId,

    pub const Error = struct {
        message: []const u8,
        span: ast.SourceSpan,
    };

    pub fn init(allocator: std.mem.Allocator, graph: *scope_mod.ScopeGraph, interner: *const ast.StringInterner) Resolver {
        return .{
            .allocator = allocator,
            .graph = graph,
            .interner = interner,
            .errors = .empty,
            .current_scope = graph.prelude_scope,
        };
    }

    pub fn deinit(self: *Resolver) void {
        self.errors.deinit(self.allocator);
    }

    fn addError(self: *Resolver, message: []const u8, span: ast.SourceSpan) !void {
        try self.errors.append(self.allocator, .{ .message = message, .span = span });
    }

    // ============================================================
    // Program resolution
    // ============================================================

    pub fn resolveProgram(self: *Resolver, program: *const ast.Program) !void {
        // Resolve structs
        for (program.structs, 0..) |*mod, i| {
            // Find the struct scope
            if (i < self.graph.structs.items.len) {
                const mod_entry = &self.graph.structs.items[i];
                const saved = self.current_scope;
                self.current_scope = mod_entry.scope_id;
                try self.resolveStruct(mod);
                self.current_scope = saved;
            }
        }

        // Resolve top-level items
        for (program.top_items) |item| {
            try self.resolveTopItem(item);
        }
    }

    fn resolveStruct(self: *Resolver, mod: *const ast.StructDecl) !void {
        for (mod.items) |item| {
            switch (item) {
                .function => |func| try self.resolveFunctionDecl(func),
                .priv_function => |func| try self.resolveFunctionDecl(func),
                .macro => |mac| try self.resolveFunctionDecl(mac),
                .priv_macro => |mac| try self.resolveFunctionDecl(mac),
                .type_decl => |td| try self.resolveTypeDecl(td),
                .opaque_decl => |od| try self.resolveOpaqueDecl(od),
                else => {},
            }
        }
    }

    fn resolveTopItem(self: *Resolver, item: ast.TopItem) !void {
        switch (item) {
            .function => |func| try self.resolveFunctionDecl(func),
            .priv_function => |func| try self.resolveFunctionDecl(func),
            .macro => |mac| try self.resolveFunctionDecl(mac),
            .priv_macro => |mac| try self.resolveFunctionDecl(mac),
            .type_decl => |td| try self.resolveTypeDecl(td),
            .opaque_decl => |od| try self.resolveOpaqueDecl(od),
            .struct_decl, .priv_struct_decl => {},
            .union_decl => {},
            .protocol, .priv_protocol => {},
            .impl_decl, .priv_impl_decl => {},
            .attribute => {},
            .error_decl, .priv_error_decl => {
                // `pub error` desugars to `pub struct + pub impl Error`
                // in `src/desugar.zig` before the resolver runs. Reaching
                // here with an `ErrorDecl` means the desugar pass was
                // bypassed — a wiring bug.
                @panic("resolver saw an ErrorDecl that should have been desugared into a StructDecl + ImplDecl");
            },
        }
    }

    // ============================================================
    // Type declaration resolution
    // ============================================================

    fn resolveTypeDecl(self: *Resolver, td: *const ast.TypeDecl) !void {
        try self.resolveTypeExpr(td.body);
    }

    fn resolveOpaqueDecl(self: *Resolver, od: *const ast.OpaqueDecl) !void {
        try self.resolveTypeExpr(od.body);
    }

    fn resolveTypeExpr(self: *Resolver, type_expr: *const ast.TypeExpr) anyerror!void {
        switch (type_expr.*) {
            .name => |tn| {
                // Verify the type name exists
                const name_str = self.interner.get(tn.name);
                if (!isBuiltinType(name_str)) {
                    var found = false;
                    for (self.graph.types.items) |te| {
                        if (te.name == tn.name) {
                            found = true;
                            break;
                        }
                    }
                    if (!found) {
                        // Type might be defined later or imported; soft warning for now
                    }
                }
                // Resolve type arguments
                for (tn.args) |arg| {
                    try self.resolveTypeExpr(arg);
                }
            },
            .tuple => |tt| {
                for (tt.elements) |elem| {
                    try self.resolveTypeExpr(elem);
                }
            },
            .list => |lt| {
                try self.resolveTypeExpr(lt.element);
            },
            .map => |mt| {
                for (mt.fields) |field| {
                    try self.resolveTypeExpr(field.key);
                    try self.resolveTypeExpr(field.value);
                }
            },
            .union_type => |ut| {
                for (ut.members) |member| {
                    try self.resolveTypeExpr(member);
                }
            },
            .function => |ft| {
                for (ft.params) |param| {
                    try self.resolveTypeExpr(param);
                }
                try self.resolveTypeExpr(ft.return_type);
            },
            .paren => |pt| {
                try self.resolveTypeExpr(pt.inner);
            },
            // Variable, literal, never, struct_type — no resolution needed.
            // A type-position `unquote(expr)` is macro-erased before the
            // resolver runs; the type checkers reject any instance that
            // escapes, so there is nothing to resolve here either.
            .variable, .literal, .never, .struct_type, .unquote_expr => {},
        }
    }

    // ============================================================
    // Function declaration resolution
    // ============================================================

    fn resolveFunctionDecl(self: *Resolver, func: *const ast.FunctionDecl) !void {
        for (func.clauses) |clause| {
            // Create a function scope for resolution
            const fn_scope = try self.graph.createScope(self.current_scope, .function);
            const saved = self.current_scope;
            self.current_scope = fn_scope;

            // Resolve parameter patterns and types
            for (clause.params) |param| {
                try self.resolvePattern(param.pattern);
                if (param.type_annotation) |ta| {
                    try self.resolveTypeExpr(ta);
                }
            }

            // Resolve return type
            if (clause.return_type) |rt| {
                try self.resolveTypeExpr(rt);
            }

            // Resolve refinement
            if (clause.refinement) |ref| {
                try self.resolveExpr(ref);
            }

            // Resolve body (skip for bodyless declarations: protocol sigs, forward decls)
            if (clause.body) |body| {
                try self.resolveBlock(body);
            }

            self.current_scope = saved;
        }
    }

    // ============================================================
    // Block resolution
    // ============================================================

    fn resolveBlock(self: *Resolver, stmts: []const ast.Stmt) anyerror!void {
        for (stmts) |stmt| {
            try self.resolveStmt(stmt);
        }
    }

    fn resolveStmt(self: *Resolver, stmt: ast.Stmt) anyerror!void {
        switch (stmt) {
            .expr => |expr| try self.resolveExpr(expr),
            .assignment => |assign| {
                try self.resolveExpr(assign.value);
                try self.resolvePattern(assign.pattern);
                // Create bindings for assigned variables
                try self.bindPattern(assign.pattern);
            },
            .function_decl => |func| try self.resolveFunctionDecl(func),
            .macro_decl => |mac| try self.resolveFunctionDecl(mac),
            .import_decl => {},
            .attribute => |attr| {
                if (attr.value) |value| try self.resolveExpr(value);
            },
        }
    }

    // ============================================================
    // Expression resolution
    // ============================================================

    fn resolveExpr(self: *Resolver, expr: *const ast.Expr) anyerror!void {
        switch (expr.*) {
            .var_ref => |vr| {
                // Check if variable is in scope
                if (self.graph.resolveBindingHygienic(self.current_scope, vr.name, vr.meta.scopes) == null) {
                    // Might be a function name — check function families
                    const name_str = self.interner.get(vr.name);
                    if (!isBuiltinFunction(name_str)) {
                        // Not found — could be a forward reference or error
                        // We'll let the type checker handle unresolved references
                    }
                }
            },
            .call => |call| {
                try self.resolveExpr(call.callee);
                for (call.args) |arg| {
                    try self.resolveExpr(arg);
                }
            },
            .anonymous_function => |anon| {
                try self.resolveFunctionDecl(anon.decl);
            },
            .binary_op => |bo| {
                try self.resolveExpr(bo.lhs);
                try self.resolveExpr(bo.rhs);
            },
            .unary_op => |uo| {
                try self.resolveExpr(uo.operand);
            },
            .if_expr => |ie| {
                try self.resolveExpr(ie.condition);
                const then_scope = try self.graph.createScope(self.current_scope, .block);
                const saved = self.current_scope;
                self.current_scope = then_scope;
                try self.resolveBlock(ie.then_block);
                self.current_scope = saved;

                if (ie.else_block) |else_block| {
                    const else_scope = try self.graph.createScope(self.current_scope, .block);
                    self.current_scope = else_scope;
                    try self.resolveBlock(else_block);
                    self.current_scope = saved;
                }
            },
            .case_expr => |ce| {
                try self.resolveExpr(ce.scrutinee);
                for (ce.clauses) |clause| {
                    const clause_scope = try self.graph.createScope(self.current_scope, .case_clause);
                    const saved = self.current_scope;
                    self.current_scope = clause_scope;
                    try self.resolvePattern(clause.pattern);
                    try self.bindPattern(clause.pattern);
                    if (clause.guard) |guard| try self.resolveExpr(guard);
                    try self.resolveBlock(clause.body);
                    self.current_scope = saved;
                }
            },
            .cond_expr => |cond| {
                for (cond.clauses) |clause| {
                    try self.resolveExpr(clause.condition);
                    const clause_scope = try self.graph.createScope(self.current_scope, .block);
                    const saved = self.current_scope;
                    self.current_scope = clause_scope;
                    try self.resolveBlock(clause.body);
                    self.current_scope = saved;
                }
            },
            .receive_expr => |re| {
                for (re.clauses) |clause| {
                    const clause_scope = try self.graph.createScope(self.current_scope, .case_clause);
                    const saved = self.current_scope;
                    self.current_scope = clause_scope;
                    try self.resolvePattern(clause.pattern);
                    try self.bindPattern(clause.pattern);
                    if (clause.guard) |guard| try self.resolveExpr(guard);
                    try self.resolveBlock(clause.body);
                    self.current_scope = saved;
                }
                if (re.after) |after| {
                    try self.resolveExpr(after.duration);
                    const after_scope = try self.graph.createScope(self.current_scope, .block);
                    const saved = self.current_scope;
                    self.current_scope = after_scope;
                    try self.resolveBlock(after.body);
                    self.current_scope = saved;
                }
            },
            .block => |blk| {
                const blk_scope = try self.graph.createScope(self.current_scope, .block);
                const saved = self.current_scope;
                self.current_scope = blk_scope;
                try self.resolveBlock(blk.stmts);
                self.current_scope = saved;
            },
            .field_access => |fa| try self.resolveExpr(fa.object),
            .tuple => |t| {
                for (t.elements) |elem| try self.resolveExpr(elem);
            },
            .list => |l| {
                for (l.elements) |elem| try self.resolveExpr(elem);
            },
            .map => |m| {
                for (m.fields) |field| {
                    try self.resolveExpr(field.key);
                    try self.resolveExpr(field.value);
                }
            },
            .struct_expr => |se| {
                if (se.update_source) |us| try self.resolveExpr(us);
                for (se.fields) |field| try self.resolveExpr(field.value);
            },
            .range => |re| {
                try self.resolveExpr(re.start);
                try self.resolveExpr(re.end);
                if (re.step) |s| try self.resolveExpr(s);
            },
            .panic_expr => |pe| try self.resolveExpr(pe.message),
            .raise_expr => |re| try self.resolveExpr(re.value),
            .pipe => |pipe| {
                try self.resolveExpr(pipe.lhs);
                try self.resolveExpr(pipe.rhs);
            },
            .unwrap => |uw| try self.resolveExpr(uw.expr),
            .quote_expr => |qe| try self.resolveBlock(qe.body),
            .unquote_expr => |ue| try self.resolveExpr(ue.expr),
            .unquote_splicing_expr => |ue| try self.resolveExpr(ue.expr),
            .type_annotated => |ta| {
                try self.resolveExpr(ta.expr);
            },
            .binary_literal => |bl| {
                for (bl.segments) |seg| {
                    switch (seg.value) {
                        .expr => |e| try self.resolveExpr(e),
                        .pattern, .string_literal => {},
                    }
                }
            },
            // Literals and struct refs — no resolution needed
            .int_literal,
            .float_literal,
            .string_literal,
            .string_interpolation,
            .atom_literal,
            .bool_literal,
            .nil_literal,
            .struct_ref,
            .function_ref,
            .intrinsic,
            .attr_ref,
            // Poison sentinel (Phase 4.b): a parse-error placeholder binds and
            // references nothing — no name resolution needed.
            .poison,
            => {},
            .error_pipe => |ep| {
                try self.resolveExpr(ep.chain);
                switch (ep.handler) {
                    .block => |clauses| {
                        for (clauses) |clause| {
                            for (clause.body) |stmt| {
                                try self.resolveStmt(stmt);
                            }
                        }
                    },
                    .function => |func| try self.resolveExpr(func),
                }
            },
            .try_rescue => |tr| {
                for (tr.body) |stmt| try self.resolveStmt(stmt);
                for (tr.rescue_clauses) |clause| {
                    if (clause.guard) |g| try self.resolveExpr(g);
                    for (clause.body) |stmt| try self.resolveStmt(stmt);
                }
                if (tr.after_block) |cleanup| {
                    for (cleanup) |stmt| try self.resolveStmt(stmt);
                }
            },
            .for_expr => |fe| {
                try self.resolveExpr(fe.iterable);
                if (fe.filter) |f| try self.resolveExpr(f);
                try self.resolveExpr(fe.body);
            },
            .with_expr => |we| {
                // `with` is desugared to nested `case` during macro
                // expansion; this conservative resolution (mirroring the
                // `try_rescue` arm) keeps the switch total and resolves the
                // step exprs, do-body, and else-clause bodies/guards on any
                // pre-expansion path. Step-pattern bindings are introduced
                // by the desugared `case` (and the type-checker), so — like
                // `try_rescue`'s rescue clauses — no scope is created here.
                for (we.steps) |step| try self.resolveExpr(step.expr);
                for (we.do_body) |stmt| try self.resolveStmt(stmt);
                if (we.else_clauses) |clauses| {
                    for (clauses) |clause| {
                        if (clause.guard) |g| try self.resolveExpr(g);
                        for (clause.body) |stmt| try self.resolveStmt(stmt);
                    }
                }
            },
            .list_cons_expr => |lc| {
                try self.resolveExpr(lc.head);
                try self.resolveExpr(lc.tail);
            },
        }
    }

    // ============================================================
    // Pattern resolution
    // ============================================================

    fn resolvePattern(self: *Resolver, pattern: *const ast.Pattern) anyerror!void {
        switch (pattern.*) {
            .tuple => |t| {
                for (t.elements) |elem| try self.resolvePattern(elem);
            },
            .list => |l| {
                for (l.elements) |elem| try self.resolvePattern(elem);
            },
            .list_cons => |lc| {
                for (lc.heads) |head| try self.resolvePattern(head);
                try self.resolvePattern(lc.tail);
            },
            .map => |m| {
                for (m.fields) |field| {
                    try self.resolveExpr(field.key);
                    try self.resolvePattern(field.value);
                }
            },
            .struct_pattern => |sp| {
                for (sp.fields) |field| try self.resolvePattern(field.pattern);
            },
            .paren => |p| try self.resolvePattern(p.inner),
            .binary => |bin| {
                for (bin.segments) |seg| {
                    switch (seg.value) {
                        .pattern => |pat| try self.resolvePattern(pat),
                        .expr => |e| try self.resolveExpr(e),
                        .string_literal => {},
                    }
                }
            },
            .pin => |pin| {
                // Pin references an existing variable
                if (self.graph.resolveBindingHygienic(self.current_scope, pin.name, pin.meta.scopes) == null) {
                    try self.addError("pinned variable not found in scope", pin.meta.span);
                }
            },
            .tagged_union_variant => |tuv| {
                if (tuv.payload) |payload| try self.resolvePattern(payload);
            },
            .wildcard, .bind, .literal => {},
        }
    }

    /// Create bindings for variables introduced by a pattern
    fn bindPattern(self: *Resolver, pattern: *const ast.Pattern) !void {
        switch (pattern.*) {
            .bind => |b| {
                _ = try self.graph.createBinding(b.name, self.current_scope, .pattern_bind, b.meta.span);
            },
            .tuple => |t| {
                for (t.elements) |elem| try self.bindPattern(elem);
            },
            .list => |l| {
                for (l.elements) |elem| try self.bindPattern(elem);
            },
            .list_cons => |lc| {
                for (lc.heads) |head| try self.bindPattern(head);
                try self.bindPattern(lc.tail);
            },
            .map => |m| {
                for (m.fields) |field| try self.bindPattern(field.value);
            },
            .struct_pattern => |sp| {
                for (sp.fields) |field| try self.bindPattern(field.pattern);
            },
            .paren => |p| try self.bindPattern(p.inner),
            .binary => |bin| {
                for (bin.segments) |seg| {
                    switch (seg.value) {
                        .pattern => |pat| try self.bindPattern(pat),
                        .expr, .string_literal => {},
                    }
                }
            },
            .tagged_union_variant => |tuv| {
                if (tuv.payload) |payload| try self.bindPattern(payload);
            },
            .wildcard, .literal, .pin => {},
        }
    }

    // ============================================================
    // Built-in type and function checks
    // ============================================================

    fn isBuiltinType(name: []const u8) bool {
        const builtins = [_][]const u8{
            "i8",    "i16",   "i32",  "i64",    "i128",
            "u8",    "u16",   "u32",  "u64",    "u128",
            "f16",   "f32",   "f64",  "f80",    "f128",
            "usize", "isize", "Bool", "String", "Atom",
            "Nil",   "Never", "AST",
        };
        for (builtins) |b| {
            if (std.mem.eql(u8, name, b)) return true;
        }
        return false;
    }

    fn isBuiltinFunction(name: []const u8) bool {
        const builtins = [_][]const u8{
            "to_string",  "int_to_string", "not",
            "i32_to_i64", "i64_to_i32",
        };
        for (builtins) |b| {
            if (std.mem.eql(u8, name, b)) return true;
        }
        return false;
    }
};

// ============================================================
// Tests
// ============================================================

const Parser = @import("parser.zig").Parser;
const Collector = @import("collector.zig").Collector;

test "resolve simple function" {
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

    var resolver = Resolver.init(alloc, &collector.graph, parser.interner);
    defer resolver.deinit();
    try resolver.resolveProgram(&program);

    // Should resolve without errors
    try std.testing.expectEqual(@as(usize, 0), resolver.errors.items.len);
}

test "resolve struct with function" {
    const source =
        \\pub struct Math {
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

    var resolver = Resolver.init(alloc, &collector.graph, parser.interner);
    defer resolver.deinit();
    try resolver.resolveProgram(&program);

    try std.testing.expectEqual(@as(usize, 0), resolver.errors.items.len);
}

test "resolve case expression with bindings" {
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

    var resolver = Resolver.init(alloc, &collector.graph, parser.interner);
    defer resolver.deinit();
    try resolver.resolveProgram(&program);

    try std.testing.expectEqual(@as(usize, 0), resolver.errors.items.len);
}

test "resolve assignment" {
    const source =
        \\pub struct Test {
        \\  pub fn foo() {
        \\    x = 42
        \\    x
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

    var resolver = Resolver.init(alloc, &collector.graph, parser.interner);
    defer resolver.deinit();
    try resolver.resolveProgram(&program);

    try std.testing.expectEqual(@as(usize, 0), resolver.errors.items.len);
}
