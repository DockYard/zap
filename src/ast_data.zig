// ============================================================
// AST-as-Data: Bidirectional converter between ast.Expr and CtValue
//
// Every AST node maps to a 3-tuple: {form, metadata, arguments}
// - form: atom or value identifying the node type
// - metadata: keyword list with line/col/type info
// - arguments: list of child nodes, or nil for leaves
//
// Literals are always wrapped: 42 → {42, [], nil}
// Variables: x → {:x, [], nil}
// Calls: foo(1, 2) → {:foo, [], [1_ast, 2_ast]}
// Operators: 1 + 2 → {:+, [], [1_ast, 2_ast]}
// Blocks of a form: if a { b } → {:if, [], [a_ast, [do: b_ast]]}
// Typed patterns: x :: T → {:::, [], [x_ast, T_ast]}
// Guards: x if x > 1 → {:when, [], [x_ast, guard_ast]}
// Arms: head -> body → {:->, [], [[head_ast], body_ast]}
//
// A macro is handed a program as such data, and the program goes on from what
// the macro returns: what has no place in the data is gone from the program.
// The test "every field of every syntax node survives the round trip through
// macro data" fails for a field that the converter does not carry.
// ============================================================

const std = @import("std");
const ast = @import("ast.zig");
const ctfe = @import("ctfe.zig");
const Lexer = @import("lexer.zig").Lexer;
const scope_mod = @import("scope.zig");
const CtValue = ctfe.CtValue;
const AllocId = ctfe.AllocId;
const AllocationStore = ctfe.AllocationStore;
const Allocator = std.mem.Allocator;

pub const CtValueDecodeError = Allocator.Error || error{
    InvalidCtValueInteger,
    InvalidCtValueShape,
    StructuralBudgetExceeded,
};

fn checkedCtInt(comptime T: type, value: i64) CtValueDecodeError!T {
    return std.math.cast(T, value) orelse error.InvalidCtValueInteger;
}

const CTVALUE_DECODE_MAX_DEPTH: usize = 4096;
const CTVALUE_DECODE_NODE_BUDGET: usize = 1_000_000;
const AST_DATA_KIND_META_KEY = "$ast_data_kind";
const BINARY_PAYLOAD_FORM = "$binary_payload";
const BINARY_SEGMENT_FORM = "$binary_segment";
const INTERPOLATION_LITERAL_FORM = "$interpolation_literal";
/// The stand-in for source that did not parse. A program that has one never
/// gets to run a macro, so nothing but this codec sees the form.
const POISON_FORM = "$poison";
/// The keyword that marks a `case` as the rest of a `receive`, with the count
/// of arms that the macro engine added to it.
const RECEIVE_LOWERING_META_KEY = "$receive_lowering";
/// Prefix of the name the decoder mints for every anonymous function it
/// reconstructs from macro data. It sits inside the compiler's
/// anonymous-function namespace (`__anon_fn_`, which desugar uniquifies
/// and the type checker recognises) but in a sub-namespace the parser's
/// `__anon_fn_{N}` never produces, so a decoded name cannot coincide with
/// a parsed one either.
const decoded_anonymous_function_name_prefix = ast.anonymous_function_name_prefix ++ "quoted_";

const CtValueAstDataKind = enum {
    binary_expression,
    binary_pattern,
    string_interpolation,
};

fn isPrivateAstDataForm(name: []const u8) bool {
    return std.mem.eql(u8, name, BINARY_PAYLOAD_FORM) or
        std.mem.eql(u8, name, BINARY_SEGMENT_FORM) or
        std.mem.eql(u8, name, INTERPOLATION_LITERAL_FORM);
}

const SourceIdentifierSpellingValidationTestProbe = struct {
    threadlocal var count: ?*usize = null;
};

const SourceIdentifierSpellingKey = struct {
    pointer_address: usize,
    byte_length: usize,
};

const SourceIdentifierSpellingValidationCache = std.AutoHashMapUnmanaged(
    SourceIdentifierSpellingKey,
    bool,
);

fn isSourceValueIdentifierSpelling(name: []const u8) bool {
    if (@import("builtin").is_test) {
        if (SourceIdentifierSpellingValidationTestProbe.count) |count| {
            count.* += 1;
        }
    }

    if (name.len == 0 or name.len > std.math.maxInt(u32)) {
        return false;
    }

    var lexer = Lexer.init(name);
    const token = lexer.next();
    return token.tag == .identifier and
        token.loc.start == 0 and
        @as(usize, token.loc.end) == name.len and
        lexer.next().tag == .eof;
}

fn isSourceValueIdentifierSpellingCached(
    alloc: Allocator,
    validation_cache: *SourceIdentifierSpellingValidationCache,
    name: []const u8,
) Allocator.Error!bool {
    // Exact slice identity is only a per-walk work cache. Complete lexer
    // validation remains the semantic authority for every distinct slice.
    const key = SourceIdentifierSpellingKey{
        .pointer_address = @intFromPtr(name.ptr),
        .byte_length = name.len,
    };
    if (validation_cache.get(key)) |is_identifier| {
        return is_identifier;
    }

    const is_identifier = isSourceValueIdentifierSpelling(name);
    try validation_cache.put(alloc, key, is_identifier);
    return is_identifier;
}

const CtValueDecodeBudget = struct {
    depth_remaining: usize,
    nodes_remaining: usize,
    /// How many quotes the value that is being decoded is inside of. Only
    /// there may a type or the name of a function still be an `unquote`.
    quote_depth: usize = 0,

    fn default() CtValueDecodeBudget {
        return .{
            .depth_remaining = CTVALUE_DECODE_MAX_DEPTH,
            .nodes_remaining = CTVALUE_DECODE_NODE_BUDGET,
        };
    }

    fn init(depth: usize, nodes: usize) CtValueDecodeBudget {
        return .{ .depth_remaining = depth, .nodes_remaining = nodes };
    }

    fn enter(self: *CtValueDecodeBudget) CtValueDecodeError!void {
        if (self.depth_remaining == 0 or self.nodes_remaining == 0) {
            return error.StructuralBudgetExceeded;
        }
        self.depth_remaining -= 1;
        self.nodes_remaining -= 1;
    }

    fn leave(self: *CtValueDecodeBudget) void {
        self.depth_remaining += 1;
    }

    fn consumeNode(self: *CtValueDecodeBudget) CtValueDecodeError!void {
        return self.consumeNodes(1);
    }

    fn consumeNodes(
        self: *CtValueDecodeBudget,
        count: usize,
    ) CtValueDecodeError!void {
        if (count > self.nodes_remaining) {
            return error.StructuralBudgetExceeded;
        }
        self.nodes_remaining -= count;
    }
};

const IDENTIFIER_SCOPE_TRANSFORM_INLINE_STACK_CAPACITY: usize = 64;
const IDENTIFIER_SCOPE_TRANSFORM_STEP_BUDGET: usize = 1_000_000;

fn SmallInlineStack(comptime T: type, comptime inline_capacity: usize) type {
    return struct {
        inline_items: [inline_capacity]T = undefined,
        inline_len: usize = 0,
        spill: std.ArrayListUnmanaged(T) = .empty,

        const Self = @This();

        fn deinit(self: *Self, allocator: Allocator) void {
            self.spill.deinit(allocator);
        }

        fn len(self: *const Self) usize {
            return self.inline_len + self.spill.items.len;
        }

        fn append(self: *Self, allocator: Allocator, item: T) Allocator.Error!void {
            if (self.spill.items.len == 0 and self.inline_len < inline_capacity) {
                self.inline_items[self.inline_len] = item;
                self.inline_len += 1;
                return;
            }
            try self.spill.append(allocator, item);
        }

        fn pop(self: *Self) T {
            std.debug.assert(self.len() != 0);
            if (self.spill.items.len != 0) return self.spill.pop().?;
            self.inline_len -= 1;
            return self.inline_items[self.inline_len];
        }
    };
}

const IdentifierScopeTransformFrame = union(enum) {
    visit: CtValue,
    /// The meta slot to rebuild the pending 3-tuple with. Carried rather than
    /// re-read from the tuple because a pin's meta is transformed before its
    /// children are visited.
    finish_tuple3: CtValue,
    finish_tuple2: CtValue.CtTupleValue,
    finish_list: CtValue.CtListValue,
};

/// Convert an ast.Expr to its CtValue 3-tuple representation.
pub fn exprToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    expr: *const ast.Expr,
) error{OutOfMemory}!CtValue {
    return switch (expr.*) {
        // Literals — wrapped in 3-tuples: {value, metadata, nil}
        .int_literal => |v| makeTuple3WithTemporaryChildren(alloc, store, .{ .int = v.value }, try metaToList(alloc, store, v.meta, null), .nil),
        .float_literal => |v| makeTuple3WithTemporaryChildren(alloc, store, .{ .float = v.value }, try metaToList(alloc, store, v.meta, null), .nil),
        .string_literal => |v| makeTuple3WithTemporaryChildren(alloc, store, .{ .string = interner.get(v.value) }, try metaToList(alloc, store, v.meta, null), .nil),
        .atom_literal => |v| {
            // Prefix atom names with ":" to distinguish from variables in round-trip
            const name = interner.get(v.value);
            const prefixed = try prefixedAtomLiteralName(alloc, interner, name);
            return makeTuple3WithTemporaryChildren(alloc, store, .{ .atom = prefixed }, try metaToList(alloc, store, v.meta, null), .nil);
        },
        .bool_literal => |v| makeTuple3WithTemporaryChildren(alloc, store, .{ .bool_val = v.value }, try metaToList(alloc, store, v.meta, null), .nil),
        .nil_literal => |v| makeTuple3WithTemporaryChildren(alloc, store, .nil, try metaToList(alloc, store, v.meta, null), .nil),

        // Variables: {:name, meta, nil}
        .var_ref => |v| {
            const meta = try metaToList(alloc, store, v.meta, null);
            return makeTuple3WithTemporaryChildren(alloc, store, .{ .atom = interner.get(v.name) }, meta, .nil);
        },

        // Binary operators: {:op, meta, [left, right]}
        .binary_op => |v| {
            const op_atom: CtValue = .{ .atom = binopToString(v.op) };
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.lhs));
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.rhs));
            const args = try arg_vals.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, op_atom, meta, args, &owner);
        },

        // Unary operators: {:op, meta, [operand]}
        .unary_op => |v| {
            const op_atom: CtValue = .{ .atom = unopToString(v.op) };
            const operand = try exprToCtValue(alloc, interner, store, v.operand);
            const args = try makeListWithTemporaryChildren(alloc, store, &.{operand});
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, op_atom, meta, args, &owner);
        },

        // Calls: {:name, meta, [args...]}
        .call => |v| {
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            const form = try calleeToCtValue(alloc, interner, store, v.callee);
            try owner.adopt(form);
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            for (v.args) |arg| {
                try arg_vals.append(try exprToCtValue(alloc, interner, store, arg));
            }
            const args = try arg_vals.toCtList();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, form, meta, args, &owner);
        },

        // Closure: {:fn, meta, [:name, [params...], body, return, options]}.
        // The name atom keeps the form's shape; decoding never trusts it and
        // mints a fresh compiler-owned name instead. The options are those of
        // a named function's clause and are left out when there are none.
        .anonymous_function => |v| {
            const clause = v.decl.clauses[0];
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(.{ .atom = interner.get(v.decl.name) });
            try arg_vals.append(try paramsToCtValue(alloc, interner, store, clause.params));
            try arg_vals.append(if (clause.body) |body| try blockToCtValue(alloc, interner, store, body) else .nil);
            try arg_vals.append(if (clause.return_type) |return_type| try typeExprToCtValue(alloc, interner, store, return_type) else .nil);
            var options = TemporaryCtValueList.init(alloc, store);
            defer options.deinit();
            try appendClauseConditionPairs(alloc, interner, store, &options, clause);
            if (options.values.items.len != 0) try arg_vals.append(try options.toCtList());
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "fn" }, v.meta, try arg_vals.toCtList());
        },

        // Pipe: {:|>, meta, [left, right]}
        .pipe => |v| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.lhs));
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.rhs));
            const args = try arg_vals.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "|>" }, meta, args, &owner);
        },

        // Field access: {:., meta, [object, :field]}
        .field_access => |v| {
            const obj = try exprToCtValue(alloc, interner, store, v.object);
            const field: CtValue = .{ .atom = interner.get(v.field) };
            const args = try makeListWithTemporaryChildren(alloc, store, &.{ obj, field });
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "." }, meta, args, &owner);
        },

        // Tuple: {:{}, meta, [elements...]}
        .tuple => |v| {
            var elem_vals = TemporaryCtValueList.init(alloc, store);
            defer elem_vals.deinit();
            for (v.elements) |elem| {
                try elem_vals.append(try exprToCtValue(alloc, interner, store, elem));
            }
            const args = try elem_vals.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "{}" }, meta, args, &owner);
        },

        // List: bare list [elements...]
        .list => |v| {
            var elem_vals = TemporaryCtValueList.init(alloc, store);
            defer elem_vals.deinit();
            for (v.elements) |elem| {
                try elem_vals.append(try exprToCtValue(alloc, interner, store, elem));
            }
            return elem_vals.toCtList();
        },

        // Block: {:__block__, meta, [stmts...]}
        .block => |v| {
            var stmt_vals = TemporaryCtValueList.init(alloc, store);
            defer stmt_vals.deinit();
            for (v.stmts) |stmt| {
                try stmt_vals.append(try stmtToCtValue(alloc, interner, store, stmt));
            }
            const args = try stmt_vals.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "__block__" }, meta, args, &owner);
        },

        // If: {:if, meta, [condition, [do: then, else: else]]}
        .if_expr => |v| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.condition));
            const then_val = try blockToCtValue(alloc, interner, store, v.then_block);
            var kw_elems = TemporaryCtValueList.init(alloc, store);
            defer kw_elems.deinit();
            try kw_elems.append(try makeKeywordPair(alloc, store, "do", then_val));
            if (v.else_block) |else_block| {
                const else_val = try blockToCtValue(alloc, interner, store, else_block);
                try kw_elems.append(try makeKeywordPair(alloc, store, "else", else_val));
            }
            const kw_list = try kw_elems.toCtList();
            try arg_vals.append(kw_list);
            const args = try arg_vals.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "if" }, meta, args, &owner);
        },

        // Case: {:case, meta, [subject, [do: [arms...]]]}
        .case_expr => |v| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.scrutinee));
            const do_pair = try makeKeywordPair(alloc, store, "do", try caseClausesToCtValue(alloc, interner, store, v.clauses));
            try arg_vals.append(try makeListWithTemporaryChildren(alloc, store, &.{do_pair}));
            var meta_pairs = TemporaryCtValueList.init(alloc, store);
            defer meta_pairs.deinit();
            try appendMetaKeywordPairs(alloc, store, &meta_pairs, v.meta, null);
            if (v.receive_lowering) |lowering| {
                try meta_pairs.append(try makeKeywordPair(alloc, store, RECEIVE_LOWERING_META_KEY, .{ .int = @intCast(lowering.synthesized_catch_all_count) }));
            }
            return makeTuple3WithMetaPairsAndArgs(alloc, store, .{ .atom = "case" }, &meta_pairs, try arg_vals.toCtList());
        },

        // Struct ref: {:__aliases__, meta, [:Part1, :Part2, ...]}
        // Parametric variant constructors (`Option(i64).Some`,
        // `Result(i64, String).Err`) attach a `type_args` field on
        // `StructRef` that must round-trip through quote/unquote.
        // Encode it as a `type_args: [...]` keyword in the meta list
        // so the args list still mirrors Elixir's `__aliases__`
        // convention (just atom segments). The decoder
        // (`ctValueToExpr` in this file) reads the meta keyword back
        // out into `mr.type_args` when reconstructing the AST node.
        .struct_ref => |v| {
            var parts = TemporaryCtValueList.init(alloc, store);
            defer parts.deinit();
            for (v.name.parts) |part| {
                try parts.append(CtValue{ .atom = interner.get(part) });
            }
            const args = try parts.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try structRefMetaWithTypeArgs(alloc, interner, store, v.meta, v.type_args);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "__aliases__" }, meta, args, &owner);
        },

        // Quote: {:quote, meta, [body]}
        .quote_expr => |v| {
            var body_vals = TemporaryCtValueList.init(alloc, store);
            defer body_vals.deinit();
            for (v.body) |stmt| {
                try body_vals.append(try stmtToCtValue(alloc, interner, store, stmt));
            }
            const body_list = try body_vals.toCtList();
            const args = try makeListWithTemporaryChildren(alloc, store, &.{body_list});
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "quote" }, meta, args, &owner);
        },

        // Unquote: {:unquote, meta, [expr]}
        .unquote_expr => |v| {
            const inner = try exprToCtValue(alloc, interner, store, v.expr);
            const args = try makeListWithTemporaryChildren(alloc, store, &.{inner});
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "unquote" }, meta, args, &owner);
        },

        .unquote_splicing_expr => |v| {
            const inner = try exprToCtValue(alloc, interner, store, v.expr);
            const args = try makeListWithTemporaryChildren(alloc, store, &.{inner});
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "unquote_splicing" }, meta, args, &owner);
        },

        // Type annotated: {:::, [], [expr, type]}
        .type_annotated => |v| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.expr));
            try arg_vals.append(try typeExprToCtValue(alloc, interner, store, v.type_expr));
            const args_list = try arg_vals.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args_list);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "::" }, meta, args_list, &owner);
        },

        // Error pipe: {:~>, meta, [chain, handler]}
        .error_pipe => |v| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.chain));
            const handler = switch (v.handler) {
                .block => |clauses| try caseClausesToCtValue(alloc, interner, store, clauses),
                .function => |func| try exprToCtValue(alloc, interner, store, func),
            };
            try arg_vals.append(handler);
            const args = try arg_vals.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "~>" }, meta, args, &owner);
        },

        // Map: {:%{}, meta, [pairs...]}. An update of another map has that map
        // before the pairs: {:%{}, meta, [{:|, [], [source, [pairs...]]}]}
        .map => |v| {
            var pair_vals = TemporaryCtValueList.init(alloc, store);
            defer pair_vals.deinit();
            for (v.fields) |field| {
                var pair_owner = TemporaryCtValueOwner.init(alloc, store);
                defer pair_owner.deinit();
                const key = try exprToCtValue(alloc, interner, store, field.key);
                try pair_owner.adopt(key);
                const val = try exprToCtValue(alloc, interner, store, field.value);
                try pair_owner.adopt(val);
                const pair = try makeTuple2(alloc, store, key, val);
                pair_owner.release();
                try pair_vals.append(pair);
            }
            var args = try pair_vals.toCtList();
            if (v.update_source) |source| {
                var update_vals = TemporaryCtValueList.init(alloc, store);
                defer update_vals.deinit();
                // `append` takes the pairs over even when it fails.
                try update_vals.append(args);
                try update_vals.append(try exprToCtValue(alloc, interner, store, source));
                std.mem.swap(CtValue, &update_vals.values.items[0], &update_vals.values.items[1]);
                const update = try makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "|" }, try update_vals.toCtList());
                args = try makeListWithTemporaryChildren(alloc, store, &.{update});
            }
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "%{}" }, v.meta, args);
        },

        // Struct: {:%, meta, [name, {:%{}, [], [fields...]}, update_source_or_nil]}
        .struct_expr => |v| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();

            var name_parts = TemporaryCtValueList.init(alloc, store);
            defer name_parts.deinit();
            for (v.struct_name.parts) |part| {
                try name_parts.append(CtValue{ .atom = interner.get(part) });
            }
            try arg_vals.append(try name_parts.toCtList());

            var field_vals = TemporaryCtValueList.init(alloc, store);
            defer field_vals.deinit();
            for (v.fields) |field| {
                const key: CtValue = .{ .atom = interner.get(field.name) };
                const val = try exprToCtValue(alloc, interner, store, field.value);
                try field_vals.append(try makeTuple2WithTemporaryChildren(alloc, store, key, val));
            }
            const fields_list = try field_vals.toCtList();
            var map_owner = TemporaryCtValueOwner.init(alloc, store);
            defer map_owner.deinit();
            try map_owner.adopt(fields_list);
            const map_meta = try emptyList(alloc, store);
            try map_owner.adopt(map_meta);
            const map_node = try makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "%{}" }, map_meta, fields_list, &map_owner);
            try arg_vals.append(map_node);
            const update_val: CtValue = if (v.update_source) |source|
                try exprToCtValue(alloc, interner, store, source)
            else
                .nil;
            try arg_vals.append(update_val);
            const args = try arg_vals.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try structExprMetaWithTypeArgs(alloc, interner, store, v.meta, v.type_args, v.type_args_parens_present);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "%" }, meta, args, &owner);
        },

        // Intrinsic: {:__intrinsic__, meta, [:name, args...]}
        .intrinsic => |v| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(CtValue{ .atom = interner.get(v.name) });
            for (v.args) |arg| {
                try arg_vals.append(try exprToCtValue(alloc, interner, store, arg));
            }
            const args = try arg_vals.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "__intrinsic__" }, meta, args, &owner);
        },

        // String interpolation: {:<<>>, meta, [parts...]}. Literal parts use a
        // source-impossible private wrapper so a string-valued expression keeps
        // its expression identity across the codec boundary.
        .string_interpolation => |v| {
            var part_vals = TemporaryCtValueList.init(alloc, store);
            defer part_vals.deinit();
            for (v.parts) |part| {
                switch (part) {
                    .literal => |string_id| try part_vals.append(
                        try makeTuple3WithTemporaryChildren(
                            alloc,
                            store,
                            .{ .atom = INTERPOLATION_LITERAL_FORM },
                            try emptyList(alloc, store),
                            .{ .string = interner.get(string_id) },
                        ),
                    ),
                    .expr => |expression| try part_vals.append(
                        try exprToCtValue(
                            alloc,
                            interner,
                            store,
                            expression,
                        ),
                    ),
                }
            }
            const args = try part_vals.toCtList();
            return makeTuple3WithNodeMetaAndAstDataKindAndArgs(
                alloc,
                store,
                .{ .atom = "<<>>" },
                v.meta,
                .string_interpolation,
                args,
            );
        },
        .unwrap => |v| {
            const inner = try exprToCtValue(alloc, interner, store, v.expr);
            const args = try makeListWithTemporaryChildren(alloc, store, &.{inner});
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "!" }, meta, args, &owner);
        },
        .panic_expr => |v| {
            const msg = try exprToCtValue(alloc, interner, store, v.message);
            const args = try makeListWithTemporaryChildren(alloc, store, &.{msg});
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "panic" }, meta, args, &owner);
        },
        .raise_expr => |v| {
            const value = try exprToCtValue(alloc, interner, store, v.value);
            // Preserve `wrap_string` across the ct-value round trip (a macro
            // may quote a parenthesised `raise("...")`, whose value is ALWAYS a
            // String the desugar wraps in `%RuntimeError` so it stays catchable;
            // losing the flag on decode would silently turn it into an
            // uncatchable direct abort). Encoded as a trailing boolean arg ONLY
            // when true, so the common bare `raise <value>` stays the
            // single-element `[value]` shape existing consumers expect.
            const args = if (v.wrap_string)
                try makeListWithTemporaryChildren(alloc, store, &.{ value, .{ .bool_val = true } })
            else
                try makeListWithTemporaryChildren(alloc, store, &.{value});
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "raise" }, meta, args, &owner);
        },
        // {:try_rescue, meta, [do: body, rescue: [arms...], after: cleanup_or_nil]}
        .try_rescue => |v| {
            var kw_vals = TemporaryCtValueList.init(alloc, store);
            defer kw_vals.deinit();
            try kw_vals.append(try makeKeywordPair(alloc, store, "do", try blockToCtValue(alloc, interner, store, v.body)));
            try kw_vals.append(try makeKeywordPair(alloc, store, "rescue", try caseClausesToCtValue(alloc, interner, store, v.rescue_clauses)));
            try kw_vals.append(try makeKeywordPair(alloc, store, "after", if (v.after_block) |cleanup|
                try blockToCtValue(alloc, interner, store, cleanup)
            else
                .nil));
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "try_rescue" }, v.meta, try kw_vals.toCtList());
        },
        // {:with, meta, [steps: [steps...], do: body, else: arms_or_nil]}. A step
        // is an arm with `<-` for its arrow: {:<-, meta, [[pattern], value]}
        .with_expr => |v| {
            var step_vals = TemporaryCtValueList.init(alloc, store);
            defer step_vals.deinit();
            for (v.steps) |step| {
                var step_arg_vals = TemporaryCtValueList.init(alloc, store);
                defer step_arg_vals.deinit();
                const pattern = try typedPatternToCtValue(alloc, interner, store, step.pattern, step.type_annotation);
                try step_arg_vals.append(try makeListWithTemporaryChildren(alloc, store, &.{pattern}));
                try step_arg_vals.append(try exprToCtValue(alloc, interner, store, step.expr));
                try step_vals.append(try makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "<-" }, step.meta, try step_arg_vals.toCtList()));
            }
            var kw_vals = TemporaryCtValueList.init(alloc, store);
            defer kw_vals.deinit();
            try kw_vals.append(try makeKeywordPair(alloc, store, "steps", try step_vals.toCtList()));
            try kw_vals.append(try makeKeywordPair(alloc, store, "do", try blockToCtValue(alloc, interner, store, v.do_body)));
            try kw_vals.append(try makeKeywordPair(alloc, store, "else", if (v.else_clauses) |clauses|
                try caseClausesToCtValue(alloc, interner, store, clauses)
            else
                .nil));
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "with" }, v.meta, try kw_vals.toCtList());
        },
        // {:cond, meta, [do: [arms...]]}, an arm with its condition for a head
        .cond_expr => |v| {
            var clause_vals = TemporaryCtValueList.init(alloc, store);
            defer clause_vals.deinit();
            for (v.clauses) |clause| {
                const condition = try exprToCtValue(alloc, interner, store, clause.condition);
                try clause_vals.append(try armToCtValue(alloc, interner, store, clause.meta, condition, clause.body));
            }
            const do_pair = try makeKeywordPair(alloc, store, "do", try clause_vals.toCtList());
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "cond" }, v.meta, try makeListWithTemporaryChildren(alloc, store, &.{do_pair}));
        },
        // {:receive, meta, [message_type_or_nil, [arms...], after_or_nil]}, the
        // `after` an arm with the duration for its head
        .receive_expr => |v| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(if (v.message_type) |message_type|
                try typeExprToCtValue(alloc, interner, store, message_type)
            else
                .nil);
            try arg_vals.append(try caseClausesToCtValue(alloc, interner, store, v.clauses));
            try arg_vals.append(if (v.after) |after|
                try armToCtValue(alloc, interner, store, after.meta, try exprToCtValue(alloc, interner, store, after.duration), after.body)
            else
                .nil);
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "receive" }, v.meta, try arg_vals.toCtList());
        },
        .attr_ref => |v| {
            const name: CtValue = .{ .atom = interner.get(v.name) };
            const args = try makeListWithTemporaryChildren(alloc, store, &.{name});
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "@" }, meta, args, &owner);
        },
        .binary_literal => |v| {
            const args = try binarySegmentsToCtValue(
                alloc,
                interner,
                store,
                v.segments,
            );
            return makeTuple3WithNodeMetaAndAstDataKindAndArgs(
                alloc,
                store,
                .{ .atom = "<<>>" },
                v.meta,
                .binary_expression,
                args,
            );
        },
        .function_ref => |v| {
            // `{:&, meta, [name, arity]}` for a local capture, with the
            // qualifying struct name appended as a parts list —
            // `{:&, meta, [name, arity, [:Part1, :Part2]]}` — when the
            // capture is qualified (`&Mod.Sub.fn/arity`). Without the
            // third element the round-trip erased the qualifier, so a
            // qualified capture passed through any macro decoded as a
            // LOCAL reference.
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(.{ .atom = interner.get(v.function) });
            try arg_vals.append(.{ .int = @intCast(v.arity) });
            if (v.struct_name) |struct_name| {
                var part_vals = TemporaryCtValueList.init(alloc, store);
                defer part_vals.deinit();
                for (struct_name.parts) |part| {
                    try part_vals.append(CtValue{ .atom = interner.get(part) });
                }
                try arg_vals.append(try part_vals.toCtList());
            }
            const args = try arg_vals.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "&" }, meta, args, &owner);
        },

        // For comprehension: {:for, meta, [var_pattern, iterable, filter_or_nil, body]}
        // var_pattern is the full Pattern serialization — supports tuple
        // destructure (`{k, v}`), tagged tuples (`{:ok, n}`), cons heads,
        // wildcards, etc. — with its type, encoded like the pattern of an arm.
        .for_expr => |v| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try typedPatternToCtValue(alloc, interner, store, v.var_pattern, v.var_type_annotation));
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.iterable));
            try arg_vals.append(if (v.filter) |f| try exprToCtValue(alloc, interner, store, f) else CtValue.nil);
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.body));
            const args = try arg_vals.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = "for" }, meta, args, &owner);
        },

        // Range: {:.., meta, [start, end, step_or_nil]}
        .range => |v| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.start));
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.end));
            try arg_vals.append(if (v.step) |s| try exprToCtValue(alloc, interner, store, s) else CtValue.nil);
            const args = try arg_vals.toCtList();
            var owner = TemporaryCtValueOwner.init(alloc, store);
            defer owner.deinit();
            try owner.adopt(args);
            const meta = try metaToList(alloc, store, v.meta, null);
            try owner.adopt(meta);
            return makeTuple3WithOwnedChildren(alloc, store, .{ .atom = ".." }, meta, args, &owner);
        },

        // List cons expression: {:|, meta, [[head], tail]}, like the pattern
        .list_cons_expr => |v| {
            const head = try exprToCtValue(alloc, interner, store, v.head);
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try makeListWithTemporaryChildren(alloc, store, &.{head}));
            try arg_vals.append(try exprToCtValue(alloc, interner, store, v.tail));
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "|" }, v.meta, try arg_vals.toCtList());
        },

        .poison => |v| makeTuple3WithTemporaryChildren(alloc, store, .{ .atom = POISON_FORM }, try metaToList(alloc, store, v.meta, null), .nil),
    };
}

/// Convert a statement to CtValue.
pub fn stmtToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    stmt: ast.Stmt,
) error{OutOfMemory}!CtValue {
    return switch (stmt) {
        .expr => |e| exprToCtValue(alloc, interner, store, e),
        .assignment => |a| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try patternToCtValue(alloc, interner, store, a.pattern));
            try arg_vals.append(try exprToCtValue(alloc, interner, store, a.value));
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "=" }, a.meta, try arg_vals.toCtList());
        },
        .function_decl => |f| functionDeclToCtValue(alloc, interner, store, "fn", f),
        .macro_decl => |m| functionDeclToCtValue(alloc, interner, store, "macro", m),
        .import_decl => |id| importDeclToCtValue(alloc, interner, store, id),
        .attribute => |attr| attributeDeclToCtValue(alloc, interner, store, attr),
    };
}

/// Convert an import to CtValue: {:import, meta, [path]}, with
/// `[only: [entries...]]` or `[except: [entries...]]` after the path when it
/// has a filter. An entry is the pair `{:name, arity}` or `{:type, :Name}`.
fn importDeclToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    decl: *const ast.ImportDecl,
) error{OutOfMemory}!CtValue {
    var arg_vals = TemporaryCtValueList.init(alloc, store);
    defer arg_vals.deinit();
    try arg_vals.append(try structNameToCtValue(alloc, interner, store, decl.struct_path));
    if (decl.filter) |filter| {
        const key: []const u8, const entries = switch (filter) {
            .only => |entries| .{ "only", entries },
            .except => |entries| .{ "except", entries },
        };
        var entry_vals = TemporaryCtValueList.init(alloc, store);
        defer entry_vals.deinit();
        for (entries) |entry| {
            try entry_vals.append(switch (entry) {
                .function => |function| try makeKeywordPair(alloc, store, interner.get(function.name), .{ .int = @intCast(function.arity) }),
                .type_import => |type_name| try makeKeywordPair(alloc, store, "type", .{ .atom = interner.get(type_name) }),
            });
        }
        const pair = try makeKeywordPair(alloc, store, key, try entry_vals.toCtList());
        try arg_vals.append(try makeListWithTemporaryChildren(alloc, store, &.{pair}));
    }
    return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "import" }, decl.meta, try arg_vals.toCtList());
}

fn attributeDeclToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    attr: *const ast.AttributeDecl,
) error{OutOfMemory}!CtValue {
    const name: CtValue = .{ .atom = interner.get(attr.name) };
    var arg_vals = TemporaryCtValueList.init(alloc, store);
    defer arg_vals.deinit();
    try arg_vals.append(name);
    if (attr.value) |val| {
        try arg_vals.append(try exprToCtValue(alloc, interner, store, val));
    }
    // Type-carrying attributes (`@receives(M)`, `@name :: T = value`)
    // append the type as a THIRD slot — `{:@, meta, [name, value|nil,
    // type]}` — so the attribute round-trips through quote/decl codecs
    // with its `type_expr` intact. A type-only attribute keeps an
    // explicit nil value slot so the type slot's position is stable;
    // legacy 1/2-element encodes (marker and value attributes) are
    // unchanged.
    if (attr.type_expr) |type_expr| {
        if (attr.value == null) {
            try arg_vals.append(.nil);
        }
        try arg_vals.append(try typeExprToCtValue(alloc, interner, store, type_expr));
    }
    return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "@" }, attr.meta, try arg_vals.toCtList());
}

/// Convert the arms of a `case`, `~>`, `receive`, `rescue` or `else` to the list
/// that every one of them carries.
fn caseClausesToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    clauses: []const ast.CaseClause,
) error{OutOfMemory}!CtValue {
    var clause_vals = TemporaryCtValueList.init(alloc, store);
    defer clause_vals.deinit();
    for (clauses) |clause| {
        var head = try typedPatternToCtValue(alloc, interner, store, clause.pattern, clause.type_annotation);
        if (clause.guard) |guard| {
            // {:when, [], [pattern, guard]}
            var guarded_vals = TemporaryCtValueList.init(alloc, store);
            defer guarded_vals.deinit();
            try guarded_vals.append(head);
            try guarded_vals.append(try exprToCtValue(alloc, interner, store, guard));
            head = try makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "when" }, try guarded_vals.toCtList());
        }
        try clause_vals.append(try armToCtValue(alloc, interner, store, clause.meta, head, clause.body));
    }
    return clause_vals.toCtList();
}

/// An arm, {:->, meta, [[head], body]}. Takes `head` over, and like in Elixir
/// the left side of the arrow is always a list.
fn armToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    meta: ast.NodeMeta,
    head: CtValue,
    body: []const ast.Stmt,
) error{OutOfMemory}!CtValue {
    var arg_vals = TemporaryCtValueList.init(alloc, store);
    defer arg_vals.deinit();
    try arg_vals.append(try makeListWithTemporaryChildren(alloc, store, &.{head}));
    try arg_vals.append(try blockToCtValue(alloc, interner, store, body));
    return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "->" }, meta, try arg_vals.toCtList());
}

/// The pattern of an arm, a `with` step or a `for` with its type, which look like
/// a parameter.
fn typedPatternToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    pattern: *const ast.Pattern,
    type_annotation: ?*const ast.TypeExpr,
) error{OutOfMemory}!CtValue {
    return paramToCtValue(alloc, interner, store, .{
        .meta = pattern.getMeta(),
        .pattern = pattern,
        .type_annotation = type_annotation,
    });
}

/// Convert a pattern to CtValue.
pub fn patternToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    pattern: *const ast.Pattern,
) error{OutOfMemory}!CtValue {
    return switch (pattern.*) {
        .wildcard => |v| makeTuple3WithTemporaryChildren(alloc, store, .{ .atom = "_" }, try metaToList(alloc, store, v.meta, null), .nil),
        .bind => |v| makeTuple3WithTemporaryChildren(alloc, store, .{ .atom = interner.get(v.name) }, try metaToList(alloc, store, v.meta, null), .nil),
        .literal => |v| switch (v) {
            .int => |lit| makeTuple3WithTemporaryChildren(alloc, store, .{ .int = lit.value }, try metaToList(alloc, store, lit.meta, null), .nil),
            .float => |lit| makeTuple3WithTemporaryChildren(alloc, store, .{ .float = lit.value }, try metaToList(alloc, store, lit.meta, null), .nil),
            .string => |lit| makeTuple3WithTemporaryChildren(alloc, store, .{ .string = interner.get(lit.value) }, try metaToList(alloc, store, lit.meta, null), .nil),
            .atom => |lit| blk: {
                // Prefix with ":" exactly like atom-literal EXPRS — the bare
                // encoding collided with bind patterns, and the decoder's
                // lowercase heuristic turned `{:continue, n}` arm patterns
                // into a bind named `continue` after any macro round-trip.
                const prefixed = try prefixedAtomLiteralName(alloc, interner, interner.get(lit.value));
                break :blk makeTuple3WithTemporaryChildren(alloc, store, .{ .atom = prefixed }, try metaToList(alloc, store, lit.meta, null), .nil);
            },
            .bool_lit => |lit| makeTuple3WithTemporaryChildren(alloc, store, .{ .bool_val = lit.value }, try metaToList(alloc, store, lit.meta, null), .nil),
            .nil => |lit| makeTuple3WithTemporaryChildren(alloc, store, .nil, try metaToList(alloc, store, lit.meta, null), .nil),
        },
        .pin => |v| {
            const name_val: CtValue = .{ .atom = interner.get(v.name) };
            const args = try makeListWithTemporaryChildren(alloc, store, &.{name_val});
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "^" }, v.meta, args);
        },
        .tuple => |v| {
            var elems = TemporaryCtValueList.init(alloc, store);
            defer elems.deinit();
            for (v.elements) |elem| {
                try elems.append(try patternToCtValue(alloc, interner, store, elem));
            }
            const args = try elems.toCtList();
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "{}" }, v.meta, args);
        },
        .list => |v| {
            var elems = TemporaryCtValueList.init(alloc, store);
            defer elems.deinit();
            for (v.elements) |elem| {
                try elems.append(try patternToCtValue(alloc, interner, store, elem));
            }
            return elems.toCtList();
        },
        .list_cons => |v| {
            var head_vals = TemporaryCtValueList.init(alloc, store);
            defer head_vals.deinit();
            for (v.heads) |h| {
                try head_vals.append(try patternToCtValue(alloc, interner, store, h));
            }
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try head_vals.toCtList());
            try arg_vals.append(try patternToCtValue(alloc, interner, store, v.tail));
            const args = try arg_vals.toCtList();
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "|" }, v.meta, args);
        },
        .struct_pattern => |v| {
            // {:%, meta, [struct_name, {:%{}, [], [field_pairs...]}]}
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try structNameToCtValue(alloc, interner, store, v.struct_name));

            var field_vals = TemporaryCtValueList.init(alloc, store);
            defer field_vals.deinit();
            for (v.fields) |field| {
                const fname: CtValue = .{ .atom = interner.get(field.name) };
                const fpat = try patternToCtValue(alloc, interner, store, field.pattern);
                try field_vals.append(try makeTuple2WithTemporaryChildren(alloc, store, fname, fpat));
            }
            const field_args = try field_vals.toCtList();
            const map_node = try makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "%{}" }, field_args);
            try arg_vals.append(map_node);
            const args = try arg_vals.toCtList();
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "%" }, v.meta, args);
        },
        .map => |v| {
            // {:%{}, meta, [field_pairs...]}
            var field_vals = TemporaryCtValueList.init(alloc, store);
            defer field_vals.deinit();
            for (v.fields) |field| {
                var field_owner = TemporaryCtValueOwner.init(alloc, store);
                defer field_owner.deinit();
                const key = try exprToCtValue(alloc, interner, store, field.key);
                try field_owner.adopt(key);
                const val = try patternToCtValue(alloc, interner, store, field.value);
                try field_owner.adopt(val);
                const pair = try makeTuple2(alloc, store, key, val);
                field_owner.release();
                try field_vals.append(pair);
            }
            const args = try field_vals.toCtList();
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "%{}" }, v.meta, args);
        },
        .paren => |v| patternToCtValue(alloc, interner, store, v.inner),
        .tagged_union_variant => |v| {
            // Encode as {:variant, meta, [qualifier_aliases, payload_pattern_or_nil]}.
            // The CtValue surface is consumed by quote/unquote and intentionally
            // mirrors Elixir's Macro.escape shape — qualifier becomes an
            // `__aliases__` list, with its type arguments where a constructor
            // of the variant has them, payload becomes the destructuring
            // pattern or nil for nullary variants.
            const qualifier = ast.Expr{ .struct_ref = .{
                .meta = .{ .span = v.qualifier.span },
                .name = v.qualifier,
                .type_args = v.type_args,
            } };
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try exprToCtValue(alloc, interner, store, &qualifier));
            const payload_val: CtValue = if (v.payload) |p|
                try patternToCtValue(alloc, interner, store, p)
            else
                .nil;
            try arg_vals.append(payload_val);
            const args = try arg_vals.toCtList();
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "variant" }, v.meta, args);
        },
        .binary => |v| {
            const args = try binarySegmentsToCtValue(
                alloc,
                interner,
                store,
                v.segments,
            );
            return makeTuple3WithNodeMetaAndAstDataKindAndArgs(
                alloc,
                store,
                .{ .atom = "<<>>" },
                v.meta,
                .binary_pattern,
                args,
            );
        },
    };
}

/// Encode binary segments losslessly for both expression and pattern ASTs.
///
/// The argument list begins with `{:$binary_payload, [], nil}` and every
/// following element is a segment represented as:
/// `{:$binary_segment, segment_meta,
///   [value_kind, encoded_value, type_spec, endianness, encoded_size]}`.
/// The source-impossible payload marker keeps even an empty binary structurally
/// distinct from an empty interpolation. The enclosing `<<>>` metadata owns the
/// expression-versus-pattern category, so structurally equivalent segment values
/// use the same context-neutral role and remain matchable by the macro engine.
fn binarySegmentsToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    segments: []const ast.BinarySegment,
) Allocator.Error!CtValue {
    const encoded_segment_count = std.math.add(usize, segments.len, 1) catch
        return error.OutOfMemory;
    var encoded_segments = try TemporaryCtValueList.initExactCapacity(
        alloc,
        store,
        encoded_segment_count,
    );
    defer encoded_segments.deinit();
    encoded_segments.appendAssumeCapacity(try makeTuple3WithTemporaryChildren(
        alloc,
        store,
        .{ .atom = BINARY_PAYLOAD_FORM },
        try emptyList(alloc, store),
        .nil,
    ));
    for (segments) |segment| {
        encoded_segments.appendAssumeCapacity(try binarySegmentToCtValue(
            alloc,
            interner,
            store,
            segment,
        ));
    }
    return encoded_segments.toCtListTakingStorage();
}

fn binarySegmentToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    segment: ast.BinarySegment,
) Allocator.Error!CtValue {
    const value_kind: CtValue = switch (segment.value) {
        .expr, .pattern => .{ .atom = "value" },
        .string_literal => .{ .atom = "string_literal" },
    };
    var args = try TemporaryCtValueList.initExactCapacity(alloc, store, 5);
    defer args.deinit();
    args.appendAssumeCapacity(value_kind);
    args.appendAssumeCapacity(switch (segment.value) {
        .expr => |expr| try exprToCtValue(alloc, interner, store, expr),
        .pattern => |pattern| try patternToCtValue(
            alloc,
            interner,
            store,
            pattern,
        ),
        .string_literal => |string_id| .{
            .string = interner.get(string_id),
        },
    });
    args.appendAssumeCapacity(try binarySegmentTypeToCtValue(
        alloc,
        store,
        segment.type_spec,
    ));
    args.appendAssumeCapacity(.{ .atom = @tagName(segment.endianness) });
    args.appendAssumeCapacity(try binarySegmentSizeToCtValue(
        alloc,
        interner,
        store,
        segment.size,
    ));

    return makeTuple3WithNodeMetaAndArgs(
        alloc,
        store,
        .{ .atom = BINARY_SEGMENT_FORM },
        segment.meta,
        try args.toCtListTakingStorage(),
    );
}

fn binarySegmentTypeToCtValue(
    alloc: Allocator,
    store: *AllocationStore,
    type_spec: ast.BinarySegmentType,
) Allocator.Error!CtValue {
    return switch (type_spec) {
        .default => .{ .atom = "default" },
        .string => .{ .atom = "string" },
        .utf8 => .{ .atom = "utf8" },
        .utf16 => .{ .atom = "utf16" },
        .utf32 => .{ .atom = "utf32" },
        .integer => |integer| makeListWithTemporaryChildren(
            alloc,
            store,
            &.{
                .{ .atom = "integer" },
                .{ .bool_val = integer.signed },
                .{ .int = @intCast(integer.bits) },
            },
        ),
        .float => |float| makeListWithTemporaryChildren(
            alloc,
            store,
            &.{
                .{ .atom = "float" },
                .{ .int = @intCast(float.bits) },
            },
        ),
    };
}

fn binarySegmentSizeToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    size: ?ast.BinarySegmentSize,
) Allocator.Error!CtValue {
    const present = size orelse return .nil;
    return switch (present) {
        .literal => |literal| .{ .int = @intCast(literal) },
        .variable => |variable| makeTuple3WithTemporaryChildren(
            alloc,
            store,
            .{ .atom = interner.get(variable.name) },
            try metaToList(alloc, store, variable.meta, null),
            .nil,
        ),
    };
}

// ============================================================
// Helper functions
// ============================================================

/// Build a 3-tuple CtValue.
pub fn makeTuple3(alloc: Allocator, store: *AllocationStore, form: CtValue, meta: CtValue, args: CtValue) !CtValue {
    const elems = try alloc.alloc(CtValue, 3);
    errdefer if (elems.len > 0) alloc.free(elems);
    elems[0] = form;
    elems[1] = meta;
    elems[2] = args;
    const id = try store.alloc(alloc, .tuple, null);
    return .{ .tuple = .{ .alloc_id = id, .elems = elems } };
}

/// Build a 2-tuple CtValue (for keyword pairs, map entries).
pub fn makeTuple2(alloc: Allocator, store: *AllocationStore, first: CtValue, second: CtValue) !CtValue {
    const elems = try alloc.alloc(CtValue, 2);
    errdefer if (elems.len > 0) alloc.free(elems);
    elems[0] = first;
    elems[1] = second;
    const id = try store.alloc(alloc, .tuple, null);
    return .{ .tuple = .{ .alloc_id = id, .elems = elems } };
}

/// Build a CtValue list from inline items.
pub fn makeList(alloc: Allocator, store: *AllocationStore, items: []const CtValue) !CtValue {
    const elems = try alloc.alloc(CtValue, items.len);
    errdefer if (elems.len > 0) alloc.free(elems);
    @memcpy(elems, items);
    const id = try store.alloc(alloc, .list, null);
    return .{ .list = .{ .alloc_id = id, .elems = elems } };
}

/// Build a CtValue list from a slice.
pub fn makeListFromSlice(alloc: Allocator, store: *AllocationStore, items: []const CtValue) !CtValue {
    const elems = try alloc.alloc(CtValue, items.len);
    errdefer if (elems.len > 0) alloc.free(elems);
    @memcpy(elems, items);
    const id = try store.alloc(alloc, .list, null);
    return .{ .list = .{ .alloc_id = id, .elems = elems } };
}

/// Build an empty list.
pub fn emptyList(alloc: Allocator, store: *AllocationStore) !CtValue {
    return makeList(alloc, store, &.{});
}

/// Build a keyword pair: {atom, value} as a 2-tuple.
fn makeKeywordPair(alloc: Allocator, store: *AllocationStore, key: []const u8, value: CtValue) !CtValue {
    return makeTuple2WithTemporaryChildren(alloc, store, .{ .atom = key }, value);
}

fn prefixedAtomLiteralName(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    name: []const u8,
) Allocator.Error![]const u8 {
    const prefixed = try std.fmt.allocPrint(alloc, ":{s}", .{name});
    defer alloc.free(prefixed);
    const interned_id = try @constCast(interner).intern(prefixed);
    return interner.get(interned_id);
}

fn takeTemporaryCtAllocation(store: *AllocationStore, alloc_id: AllocId) bool {
    return store.claim(alloc_id);
}

fn deinitTemporaryCtValueSlice(alloc: Allocator, store: *AllocationStore, values: []const CtValue) void {
    for (values) |value| {
        deinitTemporaryCtValue(alloc, store, value);
    }
}

fn deinitTemporaryCtMapEntries(alloc: Allocator, store: *AllocationStore, entries: []const CtValue.CtMapEntry) void {
    for (entries) |entry| {
        deinitTemporaryCtValue(alloc, store, entry.key);
        deinitTemporaryCtValue(alloc, store, entry.value);
    }
}

fn deinitTemporaryCtFieldValues(alloc: Allocator, store: *AllocationStore, fields: []const CtValue.CtFieldValue) void {
    for (fields) |field| {
        deinitTemporaryCtValue(alloc, store, field.value);
    }
}

fn deinitTemporaryCtValue(alloc: Allocator, store: *AllocationStore, value: CtValue) void {
    switch (value) {
        .tuple => |tuple_value| {
            if (!takeTemporaryCtAllocation(store, tuple_value.alloc_id)) return;
            deinitTemporaryCtValueSlice(alloc, store, tuple_value.elems);
            if (tuple_value.elems.len > 0) alloc.free(tuple_value.elems);
        },
        .list => |list_value| {
            if (!takeTemporaryCtAllocation(store, list_value.alloc_id)) return;
            deinitTemporaryCtValueSlice(alloc, store, list_value.elems);
            if (list_value.elems.len > 0) alloc.free(list_value.elems);
        },
        .map => |map_value| {
            if (!takeTemporaryCtAllocation(store, map_value.alloc_id)) return;
            deinitTemporaryCtMapEntries(alloc, store, map_value.entries);
            if (map_value.entries.len > 0) alloc.free(map_value.entries);
        },
        .struct_val => |struct_value| {
            if (!takeTemporaryCtAllocation(store, struct_value.alloc_id)) return;
            deinitTemporaryCtFieldValues(alloc, store, struct_value.fields);
            if (struct_value.fields.len > 0) alloc.free(struct_value.fields);
        },
        .union_val => |union_value| {
            if (!takeTemporaryCtAllocation(store, union_value.alloc_id)) return;
            deinitTemporaryCtValue(alloc, store, union_value.payload.*);
            alloc.destroy(@constCast(union_value.payload));
        },
        .closure => |closure_value| {
            if (!takeTemporaryCtAllocation(store, closure_value.alloc_id)) return;
            deinitTemporaryCtValueSlice(alloc, store, closure_value.captures);
            if (closure_value.captures.len > 0) alloc.free(closure_value.captures);
        },
        // A wide integer owns its limb buffer outright (no store-tracked
        // alloc_id): it is duplicated with this same allocator on import, so it
        // is freed here, exactly as `ctfe.deinitOwnedCtValue` does.
        .wide_int => |wide| alloc.free(wide.limbs),
        .int,
        .float,
        .string,
        .bool_val,
        .atom,
        .nil,
        .void,
        .consumed,
        .reuse_token,
        .enum_val,
        .optional,
        => {},
    }
}

fn appendTemporaryCtValue(
    alloc: Allocator,
    store: *AllocationStore,
    values: *std.ArrayListUnmanaged(CtValue),
    value: CtValue,
) !void {
    errdefer deinitTemporaryCtValue(alloc, store, value);
    try values.append(alloc, value);
}

fn makeTuple3WithTemporaryChildren(
    alloc: Allocator,
    store: *AllocationStore,
    form: CtValue,
    meta: CtValue,
    args: CtValue,
) !CtValue {
    const children = [_]CtValue{ form, meta, args };
    var children_transferred = false;
    errdefer if (!children_transferred) deinitTemporaryCtValueSlice(alloc, store, &children);
    const tuple = try makeTuple3(alloc, store, form, meta, args);
    children_transferred = true;
    return tuple;
}

fn makeTuple2WithTemporaryChildren(
    alloc: Allocator,
    store: *AllocationStore,
    first: CtValue,
    second: CtValue,
) !CtValue {
    const children = [_]CtValue{ first, second };
    var children_transferred = false;
    errdefer if (!children_transferred) deinitTemporaryCtValueSlice(alloc, store, &children);
    const tuple = try makeTuple2(alloc, store, first, second);
    children_transferred = true;
    return tuple;
}

fn makeListWithTemporaryChildren(
    alloc: Allocator,
    store: *AllocationStore,
    items: []const CtValue,
) !CtValue {
    var children_transferred = false;
    errdefer if (!children_transferred) deinitTemporaryCtValueSlice(alloc, store, items);
    const list = try makeList(alloc, store, items);
    children_transferred = true;
    return list;
}

const TemporaryCtValueList = struct {
    allocator: Allocator,
    store: *AllocationStore,
    values: std.ArrayListUnmanaged(CtValue) = .empty,
    owns_values: bool = true,

    fn init(allocator: Allocator, store: *AllocationStore) TemporaryCtValueList {
        return .{ .allocator = allocator, .store = store };
    }

    fn initExactCapacity(
        allocator: Allocator,
        store: *AllocationStore,
        capacity: usize,
    ) Allocator.Error!TemporaryCtValueList {
        var result = init(allocator, store);
        errdefer result.deinit();
        try result.values.ensureTotalCapacityPrecise(allocator, capacity);
        return result;
    }

    fn append(self: *TemporaryCtValueList, value: CtValue) Allocator.Error!void {
        errdefer deinitTemporaryCtValue(self.allocator, self.store, value);
        try self.values.append(self.allocator, value);
    }

    fn appendAssumeCapacity(self: *TemporaryCtValueList, value: CtValue) void {
        self.values.appendAssumeCapacity(value);
    }

    fn toCtList(self: *TemporaryCtValueList) Allocator.Error!CtValue {
        const list = try makeListFromSlice(self.allocator, self.store, self.values.items);
        self.owns_values = false;
        return list;
    }

    fn toCtListTakingStorage(self: *TemporaryCtValueList) Allocator.Error!CtValue {
        const elements = if (self.values.items.len == self.values.capacity)
            self.values.toOwnedSliceAssert()
        else
            try self.values.toOwnedSlice(self.allocator);
        errdefer {
            deinitTemporaryCtValueSlice(self.allocator, self.store, elements);
            if (elements.len > 0) self.allocator.free(elements);
        }

        const allocation_id = try self.store.alloc(self.allocator, .list, null);
        self.owns_values = false;
        return .{ .list = .{
            .alloc_id = allocation_id,
            .elems = elements,
        } };
    }

    fn takeOnly(self: *TemporaryCtValueList) CtValue {
        std.debug.assert(self.values.items.len == 1);
        self.owns_values = false;
        return self.values.items[0];
    }

    fn releaseValues(self: *TemporaryCtValueList) void {
        self.owns_values = false;
    }

    fn deinit(self: *TemporaryCtValueList) void {
        if (self.owns_values) {
            deinitTemporaryCtValueSlice(self.allocator, self.store, self.values.items);
        }
        self.values.deinit(self.allocator);
    }
};

const TemporaryCtValueOwner = struct {
    allocator: Allocator,
    store: *AllocationStore,
    roots: std.ArrayListUnmanaged(CtValue) = .empty,
    owns_values: bool = true,

    fn init(allocator: Allocator, store: *AllocationStore) TemporaryCtValueOwner {
        return .{ .allocator = allocator, .store = store };
    }

    fn adopt(self: *TemporaryCtValueOwner, value: CtValue) Allocator.Error!void {
        errdefer deinitTemporaryCtValue(self.allocator, self.store, value);
        try self.roots.append(self.allocator, value);
    }

    fn release(self: *TemporaryCtValueOwner) void {
        self.owns_values = false;
    }

    fn deinit(self: *TemporaryCtValueOwner) void {
        if (self.owns_values) {
            deinitTemporaryCtValueSlice(self.allocator, self.store, self.roots.items);
        }
        self.roots.deinit(self.allocator);
    }
};

fn makeTuple3WithOwnedChildren(
    alloc: Allocator,
    store: *AllocationStore,
    form: CtValue,
    meta: CtValue,
    args: CtValue,
    owner: *TemporaryCtValueOwner,
) !CtValue {
    const tuple = try makeTuple3(alloc, store, form, meta, args);
    owner.release();
    return tuple;
}

fn makeTuple3WithNodeMetaAndArgs(
    alloc: Allocator,
    store: *AllocationStore,
    form: CtValue,
    node_meta: ast.NodeMeta,
    args: CtValue,
) !CtValue {
    var owner = TemporaryCtValueOwner.init(alloc, store);
    defer owner.deinit();
    try owner.adopt(args);
    const meta = try metaToList(alloc, store, node_meta, null);
    try owner.adopt(meta);
    return makeTuple3WithOwnedChildren(alloc, store, form, meta, args, &owner);
}

fn makeTuple3WithNodeMetaAndAstDataKindAndArgs(
    alloc: Allocator,
    store: *AllocationStore,
    form: CtValue,
    node_meta: ast.NodeMeta,
    ast_data_kind: CtValueAstDataKind,
    args: CtValue,
) !CtValue {
    var owner = TemporaryCtValueOwner.init(alloc, store);
    defer owner.deinit();
    try owner.adopt(args);
    const meta = try metaToListWithAstDataKind(
        alloc,
        store,
        node_meta,
        ast_data_kind,
    );
    try owner.adopt(meta);
    return makeTuple3WithOwnedChildren(alloc, store, form, meta, args, &owner);
}

fn makeTuple3WithEmptyMetaAndArgs(
    alloc: Allocator,
    store: *AllocationStore,
    form: CtValue,
    args: CtValue,
) !CtValue {
    var owner = TemporaryCtValueOwner.init(alloc, store);
    defer owner.deinit();
    try owner.adopt(args);
    const meta = try emptyList(alloc, store);
    try owner.adopt(meta);
    return makeTuple3WithOwnedChildren(alloc, store, form, meta, args, &owner);
}

/// A node whose metadata has keywords of its own. Takes `args` over, and what is
/// in `meta_pairs`.
fn makeTuple3WithMetaPairsAndArgs(
    alloc: Allocator,
    store: *AllocationStore,
    form: CtValue,
    meta_pairs: *TemporaryCtValueList,
    args: CtValue,
) !CtValue {
    var owner = TemporaryCtValueOwner.init(alloc, store);
    defer owner.deinit();
    try owner.adopt(args);
    const meta = try meta_pairs.toCtList();
    try owner.adopt(meta);
    return makeTuple3WithOwnedChildren(alloc, store, form, meta, args, &owner);
}

/// Convert NodeMeta to a keyword list CtValue.
fn metaToList(alloc: Allocator, store: *AllocationStore, meta: ast.NodeMeta, type_name: ?[]const u8) !CtValue {
    var pairs = TemporaryCtValueList.init(alloc, store);
    defer pairs.deinit();
    try appendMetaKeywordPairs(alloc, store, &pairs, meta, type_name);
    return pairs.toCtList();
}

fn metaToListWithAstDataKind(
    alloc: Allocator,
    store: *AllocationStore,
    meta: ast.NodeMeta,
    ast_data_kind: CtValueAstDataKind,
) !CtValue {
    var pairs = TemporaryCtValueList.init(alloc, store);
    defer pairs.deinit();
    try appendMetaKeywordPairs(alloc, store, &pairs, meta, null);
    try pairs.append(try makeKeywordPair(
        alloc,
        store,
        AST_DATA_KIND_META_KEY,
        .{ .atom = @tagName(ast_data_kind) },
    ));
    return pairs.toCtList();
}

fn appendMetaKeywordPairs(
    alloc: Allocator,
    store: *AllocationStore,
    pairs: *TemporaryCtValueList,
    meta: ast.NodeMeta,
    type_name: ?[]const u8,
) !void {
    // Encode start/end so the original byte-offset span survives round
    // trips through CtValue. Without this, the reverse conversion in
    // `keywordListToMeta` zeroes the offsets and any error reported on
    // the rehydrated AST points at line 1 col 0 instead of the source.
    if (meta.span.start > 0) {
        try pairs.append(try makeKeywordPair(alloc, store, "start", .{ .int = @intCast(meta.span.start) }));
    }
    if (meta.span.end > 0) {
        try pairs.append(try makeKeywordPair(alloc, store, "end", .{ .int = @intCast(meta.span.end) }));
    }
    if (meta.span.line > 0) {
        try pairs.append(try makeKeywordPair(alloc, store, "line", .{ .int = @intCast(meta.span.line) }));
    }
    if (meta.span.col > 0) {
        try pairs.append(try makeKeywordPair(alloc, store, "col", .{ .int = @intCast(meta.span.col) }));
    }
    if (meta.span.source_id) |sid| {
        try pairs.append(try makeKeywordPair(alloc, store, "source_id", .{ .int = @intCast(sid) }));
    }
    // Encode the hygiene scope set so identifiers carry their Flatt-2016
    // scope marks across `quote { ... unquote(...) ... }` round trips.
    // The set is encoded as a list of int ScopeIds — the sorted-array
    // invariant is preserved on the wire because `meta.scopes.slice()`
    // returns the underlying sorted storage. An empty set is omitted so
    // pre-hygiene CtValues stay byte-identical with the previous encoding.
    if (!meta.scopes.isEmpty()) {
        const ids = meta.scopes.slice();
        var scope_vals = TemporaryCtValueList.init(alloc, store);
        defer scope_vals.deinit();
        for (ids) |scope_id| {
            try scope_vals.append(.{ .int = @intCast(scope_id) });
        }
        const scopes_list = try scope_vals.toCtList();
        const scopes_pair = try makeKeywordPair(alloc, store, "scopes", scopes_list);
        try pairs.append(scopes_pair);
    }
    if (type_name) |tn| {
        try pairs.append(try makeKeywordPair(alloc, store, "type", .{ .atom = tn }));
    }
}

/// Build the meta-list for an `__aliases__` (struct_ref) CtValue
/// node, appending a `type_args` keyword when the source struct_ref
/// carries parametric type arguments (`Option(i64).Some` etc.). The
/// base meta encoding (`metaToList`) covers span/line/scopes; this
/// helper layers the type-args list on top so a single helper still
/// owns the meta shape and the encoder's struct_ref arm stays a
/// one-call site. Decoded back by `ctValueToExpr` for `__aliases__`.
fn structRefMetaWithTypeArgs(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    meta: ast.NodeMeta,
    type_args: []const *const ast.TypeExpr,
) error{OutOfMemory}!CtValue {
    if (type_args.len == 0) return metaToList(alloc, store, meta, null);

    var pairs = TemporaryCtValueList.init(alloc, store);
    defer pairs.deinit();
    try appendMetaKeywordPairs(alloc, store, &pairs, meta, null);

    // Build the type-args list — each element is a CtValue
    // representation of a TypeExpr (round-trippable via
    // `typeExprToCtValue` / `ctValueToTypeExpr`).
    var arg_vals = TemporaryCtValueList.init(alloc, store);
    defer arg_vals.deinit();
    for (type_args) |arg| {
        try arg_vals.append(try typeExprToCtValue(alloc, interner, store, arg));
    }
    const args_list = try arg_vals.toCtList();
    try pairs.append(try makeKeywordPair(alloc, store, "type_args", args_list));
    return pairs.toCtList();
}

/// Build the meta-list for a `%` (struct_expr) CtValue node, layering
/// the instantiation-site `type_args` (e.g. `i64` in `%Box(i64){...}`)
/// and the `type_args_parens_present` flag on top of the base meta so
/// both round-trip through quote/unquote. Without this, quoting a body
/// that contains a parametric struct literal dropped the type
/// arguments, and the rehydrated `%Adapter{...}` typed as the bare
/// generic head instead of `Adapter(i64)` — starving monomorphization
/// of the concrete instantiation (the Zest macro engine hit this when
/// quoting test bodies driving parametric `Enumerable` adapters through
/// `Enum`). The parens flag is emitted only for the explicit
/// empty-parens `%Box(){...}` arity-error shape; a non-empty
/// `type_args` implies parens on decode. Decoded back by
/// `ctValueToExpr` for the `%` form.
fn structExprMetaWithTypeArgs(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    meta: ast.NodeMeta,
    type_args: []const *const ast.TypeExpr,
    type_args_parens_present: bool,
) error{OutOfMemory}!CtValue {
    if (type_args.len == 0 and !type_args_parens_present) {
        return metaToList(alloc, store, meta, null);
    }

    var pairs = TemporaryCtValueList.init(alloc, store);
    defer pairs.deinit();
    try appendMetaKeywordPairs(alloc, store, &pairs, meta, null);

    if (type_args.len > 0) {
        var arg_vals = TemporaryCtValueList.init(alloc, store);
        defer arg_vals.deinit();
        for (type_args) |arg| {
            try arg_vals.append(try typeExprToCtValue(alloc, interner, store, arg));
        }
        const args_list = try arg_vals.toCtList();
        try pairs.append(try makeKeywordPair(alloc, store, "type_args", args_list));
    }
    // Only the explicit-empty-parens form (`%Box(){...}`, an arity
    // error against a parametric declaration) needs the marker; the
    // `type_args`-bearing form implies parens on decode, so we omit it
    // there to keep the common `%Box(i64){...}` encoding minimal.
    if (type_args_parens_present and type_args.len == 0) {
        try pairs.append(try makeKeywordPair(alloc, store, "type_args_parens", .{ .bool_val = true }));
    }
    return pairs.toCtList();
}

/// The value of `key` in the keyword list `pairs`, `[key: value, ...]`. Null when
/// it is not there and when `pairs` is no keyword list. The arguments of a call
/// are nodes and lists, never pairs, which tells `case x { ... }` from a call
/// of something that is named `case`.
pub fn keywordValue(pairs: CtValue, key: []const u8) ?CtValue {
    if (pairs != .list) return null;
    for (pairs.list.elems) |pair| {
        if (pair != .tuple or pair.tuple.elems.len != 2 or pair.tuple.elems[0] != .atom) continue;
        if (std.mem.eql(u8, pair.tuple.elems[0].atom, key)) return pair.tuple.elems[1];
    }
    return null;
}

/// The arguments of `value` when it is the node `{form, meta, [args...]}` with
/// `count` of them.
pub fn nodeArguments(value: CtValue, form: []const u8, count: usize) ?[]const CtValue {
    if (value != .tuple or value.tuple.elems.len != 3) return null;
    const node = value.tuple.elems;
    if (node[0] != .atom or !std.mem.eql(u8, node[0].atom, form)) return null;
    if (node[2] != .list or node[2].list.elems.len != count) return null;
    return node[2].list.elems;
}

/// Convert a block ([]const Stmt) to CtValue.
/// Single statement → unwrapped. Multiple → {:__block__, [], [stmts...]}.
fn blockToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    stmts: []const ast.Stmt,
) error{OutOfMemory}!CtValue {
    if (stmts.len == 1) {
        return stmtToCtValue(alloc, interner, store, stmts[0]);
    }
    var vals = TemporaryCtValueList.init(alloc, store);
    defer vals.deinit();
    for (stmts) |stmt| {
        try vals.append(try stmtToCtValue(alloc, interner, store, stmt));
    }
    const args = try vals.toCtList();
    return makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "__block__" }, args);
}

/// The name of a struct as a node: {:__aliases__, [], [:Part, ...]}
fn structNameToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    name: ast.StructName,
) error{OutOfMemory}!CtValue {
    var parts = TemporaryCtValueList.init(alloc, store);
    defer parts.deinit();
    for (name.parts) |part| {
        try parts.append(CtValue{ .atom = interner.get(part) });
    }
    return makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "__aliases__" }, try parts.toCtList());
}

/// Convert a call's callee to the form atom/node.
fn calleeToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    callee: *const ast.Expr,
) error{OutOfMemory}!CtValue {
    return switch (callee.*) {
        .var_ref => |v| CtValue{ .atom = interner.get(v.name) },
        .field_access => |v| {
            const obj = try exprToCtValue(alloc, interner, store, v.object);
            const field: CtValue = .{ .atom = interner.get(v.field) };
            const args = try makeListWithTemporaryChildren(alloc, store, &.{ obj, field });
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "." }, v.meta, args);
        },
        .struct_ref => {
            // Encode the callee struct_ref through `exprToCtValue`
            // (which uses `structRefMetaWithTypeArgs` to round-trip
            // parametric variant constructors like
            // `Option(i64).Some(42)`). The previous direct
            // construction here dropped the struct_ref's type_args,
            // forcing the macro engine to re-encode parametric
            // variants as a 1-part `__aliases__` without the type-
            // arg payload — the test-mode Option(i64).Some(...) ->
            // Nil regression.
            return exprToCtValue(alloc, interner, store, callee);
        },
        else => exprToCtValue(alloc, interner, store, callee),
    };
}

/// Map binary operator to string.
fn binopToString(op: ast.BinaryOp.Op) []const u8 {
    return switch (op) {
        .add => "+",
        .sub => "-",
        .mul => "*",
        .div => "/",
        .rem_op => "rem",
        .equal => "==",
        .not_equal => "!=",
        .less => "<",
        .greater => ">",
        .less_equal => "<=",
        .greater_equal => ">=",
        .and_op => "&&",
        .or_op => "||",
        .concat => "<>",
        .in_op => "in",
        .not_in_op => "not in",
    };
}

/// Map unary operator to string.
fn unopToString(op: ast.UnaryOp.Op) []const u8 {
    return switch (op) {
        .negate => "-",
        .not_op => "not",
    };
}

// ============================================================
// Reverse conversion: CtValue 3-tuple → ast.Expr
// ============================================================

/// The type arguments that `structRefMetaWithTypeArgs` keeps in the metadata of
/// a struct name, none when there is no such keyword.
fn structRefTypeArgsFromMetaBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    meta_value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError![]const *const ast.TypeExpr {
    const args_val = keywordValue(meta_value, "type_args") orelse return &.{};
    if (args_val != .list) return error.InvalidCtValueShape;
    var decoded = DecodedTypeExprList.init(alloc);
    defer decoded.deinit();
    for (args_val.list.elems) |arg_ct| {
        try decoded.append(try ctValueToTypeExprBudgeted(alloc, interner, arg_ct, budget));
    }
    return decoded.takeOwnedSlice();
}

/// Decode an `{:__aliases__, meta, [:Part1, :Part2, ...]}` CtValue
/// 3-tuple back into a `.struct_ref` AST node with any parametric
/// `type_args`. Shared by the two decode sites that can encounter
/// this form: a bare struct reference (`Option(i64).None`) and a
/// parametric variant constructor used as a *call callee*
/// (`Option(i64).Some(42)`, whose call form slot holds this very
/// 3-tuple). `aliases_tuple` MUST be a 3-tuple whose first element is
/// the `__aliases__` atom. Takes `node_meta` over when it succeeds.
fn aliasesTupleToStructRef(
    alloc: Allocator,
    interner: *ast.StringInterner,
    aliases_tuple: CtValue,
    node_meta: ast.NodeMeta,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!*const ast.Expr {
    const elems = aliases_tuple.tuple.elems;
    const type_args = try structRefTypeArgsFromMetaBudgeted(alloc, interner, elems[1], budget);
    errdefer deinitDecodedTypeExprSlice(alloc, type_args);
    const name_parts = try aliasesArgsToNameParts(alloc, interner, elems[2]);
    errdefer freeDecodedSlice(alloc, name_parts);
    const expr = try alloc.create(ast.Expr);
    expr.* = .{ .struct_ref = .{
        .meta = node_meta,
        .name = .{ .parts = name_parts, .span = node_meta.span },
        .type_args = type_args,
    } };
    return expr;
}

/// Decode the atom segments of an `{:__aliases__, meta, [:Part, ...]}` args
/// list into owned struct-name parts.
fn aliasesArgsToNameParts(
    alloc: Allocator,
    interner: *ast.StringInterner,
    args_value: CtValue,
) CtValueDecodeError![]const ast.StringId {
    if (args_value != .list or args_value.list.elems.len == 0) return error.InvalidCtValueShape;
    const parts = try alloc.alloc(ast.StringId, args_value.list.elems.len);
    errdefer alloc.free(parts);
    for (args_value.list.elems, parts) |segment, *part| {
        if (segment != .atom) return error.InvalidCtValueShape;
        part.* = try interner.intern(segment.atom);
    }
    return parts;
}

/// Decode `{:__aliases__, meta, [:Part, ...]}` into the struct name it stands for.
fn ctValueToStructName(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    span: ast.SourceSpan,
) CtValueDecodeError!ast.StructName {
    if (value != .tuple or value.tuple.elems.len != 3 or value.tuple.elems[0] != .atom or
        !std.mem.eql(u8, value.tuple.elems[0].atom, "__aliases__")) return error.InvalidCtValueShape;
    return .{ .parts = try aliasesArgsToNameParts(alloc, interner, value.tuple.elems[2]), .span = span };
}

/// Encode a clause's `where` bounds as a keyword list
/// `[variable: {:__aliases__, meta, [:Part, ...]}, ...]`: each bound's struct
/// name in the same `__aliases__` form a struct reference encodes to.
fn typeBoundsToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    bounds: []const ast.TypeBound,
) error{OutOfMemory}!CtValue {
    var pairs = TemporaryCtValueList.init(alloc, store);
    defer pairs.deinit();
    for (bounds) |bound| {
        const struct_reference = ast.Expr{ .struct_ref = .{ .meta = bound.meta, .name = bound.bound } };
        try pairs.append(try makeKeywordPair(alloc, store, interner.get(bound.variable), try exprToCtValue(alloc, interner, store, &struct_reference)));
    }
    return try pairs.toCtList();
}

/// Decode the `where` keyword list `typeBoundsToCtValue` produces into owned
/// `ast.TypeBound`s. Anything but that shape is `InvalidCtValueShape`.
fn ctValueToTypeBoundsBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError![]const ast.TypeBound {
    if (value != .list) return error.InvalidCtValueShape;
    var bounds = DecodedTypeBoundList.init(alloc);
    defer bounds.deinit();
    for (value.list.elems) |pair| {
        if (pair != .tuple or pair.tuple.elems.len != 2 or pair.tuple.elems[0] != .atom) return error.InvalidCtValueShape;
        const reference = pair.tuple.elems[1];
        const name = try ctValueToStructName(alloc, interner, reference, .{ .start = 0, .end = 0 });
        errdefer deinitDecodedStructName(alloc, name);
        const meta = try keywordListToMetaBudgeted(alloc, reference.tuple.elems[1], budget);
        errdefer deinitDecodedMeta(alloc, meta);
        const variable = try interner.intern(pair.tuple.elems[0].atom);
        try bounds.items.append(alloc, .{ .meta = meta, .variable = variable, .bound = .{ .parts = name.parts, .span = meta.span } });
    }
    return bounds.takeOwnedSlice();
}

fn deinitDecodedTypeBound(alloc: Allocator, bound: ast.TypeBound) void {
    deinitDecodedStructName(alloc, bound.bound);
    deinitDecodedMeta(alloc, bound.meta);
}

fn deinitDecodedTypeBoundSlice(alloc: Allocator, bounds: []const ast.TypeBound) void {
    for (bounds) |bound| deinitDecodedTypeBound(alloc, bound);
    freeDecodedSlice(alloc, bounds);
}

/// Convert a CtValue 3-tuple back to an ast.Expr.
pub fn ctValueToExpr(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
) CtValueDecodeError!*const ast.Expr {
    var budget = CtValueDecodeBudget.default();
    return ctValueToExprBudgeted(alloc, interner, value, &budget);
}

fn deinitDecodedExpr(alloc: Allocator, expr: *const ast.Expr) void {
    const mutable = @constCast(expr);
    switch (mutable.*) {
        .int_literal => |literal| deinitDecodedMeta(alloc, literal.meta),
        .float_literal => |literal| deinitDecodedMeta(alloc, literal.meta),
        .string_literal => |literal| deinitDecodedMeta(alloc, literal.meta),
        .string_interpolation => |interpolation| {
            deinitDecodedStringPartSlice(alloc, interpolation.parts);
            deinitDecodedMeta(alloc, interpolation.meta);
        },
        .atom_literal => |literal| deinitDecodedMeta(alloc, literal.meta),
        .bool_literal => |literal| deinitDecodedMeta(alloc, literal.meta),
        .nil_literal => |literal| deinitDecodedMeta(alloc, literal.meta),
        .var_ref => |var_ref| deinitDecodedMeta(alloc, var_ref.meta),
        .struct_ref => |struct_ref| {
            deinitDecodedStructName(alloc, struct_ref.name);
            deinitDecodedTypeExprSlice(alloc, struct_ref.type_args);
            deinitDecodedMeta(alloc, struct_ref.meta);
        },
        .tuple => |tuple| {
            deinitDecodedExprSlice(alloc, tuple.elements);
            deinitDecodedMeta(alloc, tuple.meta);
        },
        .list => |list| {
            deinitDecodedExprSlice(alloc, list.elements);
            deinitDecodedMeta(alloc, list.meta);
        },
        .map => |map| {
            if (map.update_source) |update_source| deinitDecodedExpr(alloc, update_source);
            deinitDecodedMapFieldSlice(alloc, map.fields);
            deinitDecodedMeta(alloc, map.meta);
        },
        .struct_expr => |struct_expr| {
            deinitDecodedStructName(alloc, struct_expr.struct_name);
            deinitDecodedTypeExprSlice(alloc, struct_expr.type_args);
            if (struct_expr.update_source) |update_source| deinitDecodedExpr(alloc, update_source);
            deinitDecodedStructFieldSlice(alloc, struct_expr.fields);
            deinitDecodedMeta(alloc, struct_expr.meta);
        },
        .range => |range| {
            deinitDecodedExpr(alloc, range.start);
            deinitDecodedExpr(alloc, range.end);
            if (range.step) |step| deinitDecodedExpr(alloc, step);
            deinitDecodedMeta(alloc, range.meta);
        },
        .binary_op => |binary| {
            deinitDecodedExpr(alloc, binary.lhs);
            deinitDecodedExpr(alloc, binary.rhs);
            deinitDecodedMeta(alloc, binary.meta);
        },
        .unary_op => |unary| {
            deinitDecodedExpr(alloc, unary.operand);
            deinitDecodedMeta(alloc, unary.meta);
        },
        .call => |call| {
            deinitDecodedExpr(alloc, call.callee);
            deinitDecodedExprSlice(alloc, call.args);
            deinitDecodedMeta(alloc, call.meta);
        },
        .field_access => |field_access| {
            deinitDecodedExpr(alloc, field_access.object);
            deinitDecodedMeta(alloc, field_access.meta);
        },
        .pipe => |pipe| {
            deinitDecodedExpr(alloc, pipe.lhs);
            deinitDecodedExpr(alloc, pipe.rhs);
            deinitDecodedMeta(alloc, pipe.meta);
        },
        .unwrap => |unwrap| {
            deinitDecodedExpr(alloc, unwrap.expr);
            deinitDecodedMeta(alloc, unwrap.meta);
        },
        .if_expr => |if_expr| {
            deinitDecodedExpr(alloc, if_expr.condition);
            deinitDecodedStmtSlice(alloc, if_expr.then_block);
            if (if_expr.else_block) |else_block| deinitDecodedStmtSlice(alloc, else_block);
            deinitDecodedMeta(alloc, if_expr.meta);
        },
        .case_expr => |case_expr| {
            deinitDecodedExpr(alloc, case_expr.scrutinee);
            deinitDecodedCaseClauseSlice(alloc, case_expr.clauses);
            deinitDecodedMeta(alloc, case_expr.meta);
        },
        .cond_expr => |cond_expr| {
            deinitDecodedCondClauseSlice(alloc, cond_expr.clauses);
            deinitDecodedMeta(alloc, cond_expr.meta);
        },
        .receive_expr => |receive_expr| {
            if (receive_expr.message_type) |message_type| deinitDecodedTypeExpr(alloc, message_type);
            deinitDecodedCaseClauseSlice(alloc, receive_expr.clauses);
            if (receive_expr.after) |after| {
                deinitDecodedExpr(alloc, after.duration);
                deinitDecodedStmtSlice(alloc, after.body);
                deinitDecodedMeta(alloc, after.meta);
            }
            deinitDecodedMeta(alloc, receive_expr.meta);
        },
        .for_expr => |for_expr| {
            deinitDecodedPattern(alloc, for_expr.var_pattern);
            if (for_expr.var_type_annotation) |type_annotation| deinitDecodedTypeExpr(alloc, type_annotation);
            deinitDecodedExpr(alloc, for_expr.iterable);
            if (for_expr.filter) |filter| deinitDecodedExpr(alloc, filter);
            deinitDecodedExpr(alloc, for_expr.body);
            deinitDecodedMeta(alloc, for_expr.meta);
        },
        .with_expr => |with_expr| {
            deinitDecodedWithStepSlice(alloc, with_expr.steps);
            deinitDecodedStmtSlice(alloc, with_expr.do_body);
            if (with_expr.else_clauses) |else_clauses| deinitDecodedCaseClauseSlice(alloc, else_clauses);
            deinitDecodedMeta(alloc, with_expr.meta);
        },
        .list_cons_expr => |list_cons| {
            deinitDecodedExpr(alloc, list_cons.head);
            deinitDecodedExpr(alloc, list_cons.tail);
            deinitDecodedMeta(alloc, list_cons.meta);
        },
        .quote_expr => |quote| {
            deinitDecodedStmtSlice(alloc, quote.body);
            deinitDecodedMeta(alloc, quote.meta);
        },
        .unquote_expr => |unquote| {
            deinitDecodedExpr(alloc, unquote.expr);
            deinitDecodedMeta(alloc, unquote.meta);
        },
        .unquote_splicing_expr => |unquote_splicing| {
            deinitDecodedExpr(alloc, unquote_splicing.expr);
            deinitDecodedMeta(alloc, unquote_splicing.meta);
        },
        .panic_expr => |panic| {
            deinitDecodedExpr(alloc, panic.message);
            deinitDecodedMeta(alloc, panic.meta);
        },
        .raise_expr => |raise| {
            deinitDecodedExpr(alloc, raise.value);
            deinitDecodedMeta(alloc, raise.meta);
        },
        .error_pipe => |error_pipe| {
            deinitDecodedExpr(alloc, error_pipe.chain);
            switch (error_pipe.handler) {
                .block => |clauses| deinitDecodedCaseClauseSlice(alloc, clauses),
                .function => |handler| deinitDecodedExpr(alloc, handler),
            }
            deinitDecodedMeta(alloc, error_pipe.meta);
        },
        .try_rescue => |try_rescue| {
            deinitDecodedStmtSlice(alloc, try_rescue.body);
            deinitDecodedCaseClauseSlice(alloc, try_rescue.rescue_clauses);
            if (try_rescue.after_block) |after_block| deinitDecodedStmtSlice(alloc, after_block);
            deinitDecodedMeta(alloc, try_rescue.meta);
        },
        .block => |block| {
            deinitDecodedStmtSlice(alloc, block.stmts);
            deinitDecodedMeta(alloc, block.meta);
        },
        .intrinsic => |intrinsic| {
            deinitDecodedExprSlice(alloc, intrinsic.args);
            deinitDecodedMeta(alloc, intrinsic.meta);
        },
        .attr_ref => |attr_ref| deinitDecodedMeta(alloc, attr_ref.meta),
        .binary_literal => |binary_literal| {
            deinitDecodedBinarySegmentSlice(alloc, binary_literal.segments);
            deinitDecodedMeta(alloc, binary_literal.meta);
        },
        .function_ref => |function_ref| {
            if (function_ref.struct_name) |struct_name| deinitDecodedStructName(alloc, struct_name);
            deinitDecodedMeta(alloc, function_ref.meta);
        },
        .anonymous_function => |anonymous_function| {
            deinitDecodedFunctionDecl(alloc, anonymous_function.decl);
            deinitDecodedMeta(alloc, anonymous_function.meta);
        },
        .type_annotated => |type_annotated| {
            deinitDecodedExpr(alloc, type_annotated.expr);
            deinitDecodedTypeExpr(alloc, type_annotated.type_expr);
            deinitDecodedMeta(alloc, type_annotated.meta);
        },
        .poison => |poison| deinitDecodedMeta(alloc, poison.meta),
    }
    alloc.destroy(mutable);
}

fn deinitDecodedStmt(alloc: Allocator, stmt: ast.Stmt) void {
    switch (stmt) {
        .expr => |expr| deinitDecodedExpr(alloc, expr),
        .assignment => |assignment| deinitDecodedAssignment(alloc, assignment),
        .function_decl, .macro_decl => |decl| deinitDecodedFunctionDecl(alloc, decl),
        .import_decl => |decl| deinitDecodedImportDecl(alloc, decl),
        .attribute => |decl| deinitDecodedAttributeDecl(alloc, decl),
    }
}

fn deinitDecodedAssignment(alloc: Allocator, assignment: *const ast.Assignment) void {
    const mutable = @constCast(assignment);
    deinitDecodedPattern(alloc, mutable.pattern);
    deinitDecodedExpr(alloc, mutable.value);
    deinitDecodedMeta(alloc, mutable.meta);
    alloc.destroy(mutable);
}

fn deinitDecodedPattern(alloc: Allocator, pattern: *const ast.Pattern) void {
    const mutable = @constCast(pattern);
    switch (mutable.*) {
        .wildcard => |wildcard| deinitDecodedMeta(alloc, wildcard.meta),
        .bind => |bind| deinitDecodedMeta(alloc, bind.meta),
        .literal => |literal| deinitDecodedLiteralPattern(alloc, literal),
        .tuple => |tuple| {
            deinitDecodedPatternSlice(alloc, tuple.elements);
            deinitDecodedMeta(alloc, tuple.meta);
        },
        .list => |list| {
            deinitDecodedPatternSlice(alloc, list.elements);
            deinitDecodedMeta(alloc, list.meta);
        },
        .list_cons => |list_cons| {
            deinitDecodedPatternSlice(alloc, list_cons.heads);
            deinitDecodedPattern(alloc, list_cons.tail);
            deinitDecodedMeta(alloc, list_cons.meta);
        },
        .map => |map| {
            deinitDecodedMapPatternFieldSlice(alloc, map.fields);
            deinitDecodedMeta(alloc, map.meta);
        },
        .struct_pattern => |struct_pattern| {
            deinitDecodedStructName(alloc, struct_pattern.struct_name);
            deinitDecodedStructPatternFieldSlice(alloc, struct_pattern.fields);
            deinitDecodedMeta(alloc, struct_pattern.meta);
        },
        .pin => |pin| deinitDecodedMeta(alloc, pin.meta),
        .paren => |paren| {
            deinitDecodedPattern(alloc, paren.inner);
            deinitDecodedMeta(alloc, paren.meta);
        },
        .binary => |binary| {
            deinitDecodedBinarySegmentSlice(alloc, binary.segments);
            deinitDecodedMeta(alloc, binary.meta);
        },
        .tagged_union_variant => |variant| {
            deinitDecodedStructName(alloc, variant.qualifier);
            deinitDecodedTypeExprSlice(alloc, variant.type_args);
            if (variant.payload) |payload| deinitDecodedPattern(alloc, payload);
            deinitDecodedMeta(alloc, variant.meta);
        },
    }
    alloc.destroy(mutable);
}

fn deinitDecodedLiteralPattern(alloc: Allocator, literal: ast.LiteralPattern) void {
    switch (literal) {
        .int => |value| deinitDecodedMeta(alloc, value.meta),
        .float => |value| deinitDecodedMeta(alloc, value.meta),
        .string => |value| deinitDecodedMeta(alloc, value.meta),
        .atom => |value| deinitDecodedMeta(alloc, value.meta),
        .bool_lit => |value| deinitDecodedMeta(alloc, value.meta),
        .nil => |value| deinitDecodedMeta(alloc, value.meta),
    }
}

fn deinitDecodedTypeExpr(alloc: Allocator, type_expr: *const ast.TypeExpr) void {
    const mutable = @constCast(type_expr);
    switch (mutable.*) {
        .name => |name| {
            deinitDecodedTypeExprSlice(alloc, name.args);
            deinitDecodedMeta(alloc, name.meta);
        },
        .variable => |variable| deinitDecodedMeta(alloc, variable.meta),
        .tuple => |tuple| {
            deinitDecodedTypeExprSlice(alloc, tuple.elements);
            deinitDecodedMeta(alloc, tuple.meta);
        },
        .list => |list| {
            deinitDecodedTypeExpr(alloc, list.element);
            deinitDecodedMeta(alloc, list.meta);
        },
        .map => |map| {
            deinitDecodedTypeMapFieldSlice(alloc, map.fields);
            deinitDecodedMeta(alloc, map.meta);
        },
        .struct_type => |struct_type| {
            deinitDecodedStructName(alloc, struct_type.struct_name);
            deinitDecodedTypeStructFieldSlice(alloc, struct_type.fields);
            deinitDecodedMeta(alloc, struct_type.meta);
        },
        .union_type => |union_type| {
            deinitDecodedTypeExprSlice(alloc, union_type.members);
            deinitDecodedMeta(alloc, union_type.meta);
        },
        .function => |function| {
            deinitDecodedTypeExprSlice(alloc, function.params);
            freeDecodedSlice(alloc, function.param_ownerships);
            freeDecodedSlice(alloc, function.param_ownerships_explicit);
            deinitDecodedTypeExpr(alloc, function.return_type);
            deinitDecodedMeta(alloc, function.meta);
        },
        .literal => |literal| deinitDecodedMeta(alloc, literal.meta),
        .never => |never| deinitDecodedMeta(alloc, never.meta),
        .paren => |paren| {
            deinitDecodedTypeExpr(alloc, paren.inner);
            deinitDecodedMeta(alloc, paren.meta);
        },
        .unquote_expr => |unquote| {
            deinitDecodedExpr(alloc, unquote.expr);
            deinitDecodedMeta(alloc, unquote.meta);
        },
    }
    alloc.destroy(mutable);
}

fn deinitDecodedCaseClause(alloc: Allocator, clause: ast.CaseClause) void {
    deinitDecodedPattern(alloc, clause.pattern);
    if (clause.type_annotation) |type_annotation| deinitDecodedTypeExpr(alloc, type_annotation);
    if (clause.guard) |guard| deinitDecodedExpr(alloc, guard);
    deinitDecodedStmtSlice(alloc, clause.body);
    deinitDecodedMeta(alloc, clause.meta);
}

fn deinitDecodedCondClause(alloc: Allocator, clause: ast.CondClause) void {
    deinitDecodedExpr(alloc, clause.condition);
    deinitDecodedStmtSlice(alloc, clause.body);
    deinitDecodedMeta(alloc, clause.meta);
}

fn deinitDecodedWithStep(alloc: Allocator, step: ast.WithStep) void {
    deinitDecodedPattern(alloc, step.pattern);
    if (step.type_annotation) |type_annotation| deinitDecodedTypeExpr(alloc, type_annotation);
    deinitDecodedExpr(alloc, step.expr);
    deinitDecodedMeta(alloc, step.meta);
}

fn deinitDecodedParam(alloc: Allocator, param: ast.Param) void {
    deinitDecodedPattern(alloc, param.pattern);
    if (param.type_annotation) |type_annotation| deinitDecodedTypeExpr(alloc, type_annotation);
    if (param.default) |default| deinitDecodedExpr(alloc, default);
    deinitDecodedMeta(alloc, param.meta);
}

fn deinitDecodedFunctionDecl(alloc: Allocator, decl: *const ast.FunctionDecl) void {
    const mutable = @constCast(decl);
    if (mutable.name_expr) |name_expr| deinitDecodedExpr(alloc, name_expr);
    deinitDecodedFunctionClauseSlice(alloc, mutable.clauses);
    deinitDecodedMeta(alloc, mutable.meta);
    alloc.destroy(mutable);
}

fn deinitDecodedFunctionClause(alloc: Allocator, clause: ast.FunctionClause) void {
    deinitDecodedParamSlice(alloc, clause.params);
    if (clause.return_type) |return_type| deinitDecodedTypeExpr(alloc, return_type);
    if (clause.refinement) |refinement| deinitDecodedExpr(alloc, refinement);
    if (clause.body) |body| deinitDecodedStmtSlice(alloc, body);
    if (clause.raises) |raises| deinitDecodedTypeExprSlice(alloc, raises);
    deinitDecodedTypeBoundSlice(alloc, clause.type_bounds);
    deinitDecodedMeta(alloc, clause.meta);
}

fn deinitDecodedStructItem(alloc: Allocator, item: ast.StructItem) void {
    switch (item) {
        .type_decl => |decl| deinitDecodedTypeDecl(alloc, decl),
        .opaque_decl => |decl| deinitDecodedOpaqueDecl(alloc, decl),
        .struct_decl => |decl| deinitDecodedStructDecl(alloc, decl),
        .union_decl => |decl| deinitDecodedUnionDecl(alloc, decl),
        .function, .priv_function, .macro, .priv_macro => |decl| deinitDecodedFunctionDecl(alloc, decl),
        .alias_decl => |decl| deinitDecodedAliasDecl(alloc, decl),
        .import_decl => |decl| deinitDecodedImportDecl(alloc, decl),
        .use_decl => |decl| deinitDecodedUseDecl(alloc, decl),
        .attribute => |decl| deinitDecodedAttributeDecl(alloc, decl),
        .struct_level_expr => |expr| deinitDecodedExpr(alloc, expr),
    }
}

fn deinitDecodedTypeDecl(alloc: Allocator, decl: *const ast.TypeDecl) void {
    const mutable = @constCast(decl);
    deinitDecodedTypeParamSlice(alloc, mutable.params);
    deinitDecodedTypeExpr(alloc, mutable.body);
    deinitDecodedMeta(alloc, mutable.meta);
    alloc.destroy(mutable);
}

fn deinitDecodedOpaqueDecl(alloc: Allocator, decl: *const ast.OpaqueDecl) void {
    const mutable = @constCast(decl);
    deinitDecodedTypeParamSlice(alloc, mutable.params);
    deinitDecodedTypeExpr(alloc, mutable.body);
    deinitDecodedMeta(alloc, mutable.meta);
    alloc.destroy(mutable);
}

fn deinitDecodedStructDecl(alloc: Allocator, decl: *const ast.StructDecl) void {
    const mutable = @constCast(decl);
    deinitDecodedStructName(alloc, mutable.name);
    if (mutable.parent) |parent| deinitDecodedStructName(alloc, parent);
    freeDecodedSlice(alloc, mutable.type_params);
    deinitDecodedTypeParamDefaults(alloc, mutable.type_param_defaults);
    deinitDecodedStructItemSlice(alloc, mutable.items);
    deinitDecodedStructFieldDeclSlice(alloc, mutable.fields);
    deinitDecodedMeta(alloc, mutable.meta);
    alloc.destroy(mutable);
}

fn deinitDecodedTypeParamDefaults(alloc: Allocator, defaults: []const ?*const ast.TypeExpr) void {
    for (defaults) |default| if (default) |type_expr| deinitDecodedTypeExpr(alloc, type_expr);
    freeDecodedSlice(alloc, defaults);
}

fn deinitDecodedUnionDecl(alloc: Allocator, decl: *const ast.UnionDecl) void {
    const mutable = @constCast(decl);
    freeDecodedSlice(alloc, mutable.type_params);
    deinitDecodedUnionVariantSlice(alloc, mutable.variants);
    deinitDecodedMeta(alloc, mutable.meta);
    alloc.destroy(mutable);
}

fn deinitDecodedAliasDecl(alloc: Allocator, decl: *const ast.AliasDecl) void {
    const mutable = @constCast(decl);
    deinitDecodedStructName(alloc, mutable.struct_path);
    if (mutable.as_name) |as_name| deinitDecodedStructName(alloc, as_name);
    deinitDecodedMeta(alloc, mutable.meta);
    alloc.destroy(mutable);
}

fn deinitDecodedImportDecl(alloc: Allocator, decl: *const ast.ImportDecl) void {
    const mutable = @constCast(decl);
    deinitDecodedStructName(alloc, mutable.struct_path);
    if (mutable.filter) |filter| deinitDecodedImportFilter(alloc, filter);
    deinitDecodedMeta(alloc, mutable.meta);
    alloc.destroy(mutable);
}

fn deinitDecodedUseDecl(alloc: Allocator, decl: *const ast.UseDecl) void {
    const mutable = @constCast(decl);
    deinitDecodedStructName(alloc, mutable.struct_path);
    if (mutable.opts) |opts| deinitDecodedExpr(alloc, opts);
    deinitDecodedMeta(alloc, mutable.meta);
    alloc.destroy(mutable);
}

fn deinitDecodedAttributeDecl(alloc: Allocator, decl: *const ast.AttributeDecl) void {
    const mutable = @constCast(decl);
    if (mutable.type_expr) |type_expr| deinitDecodedTypeExpr(alloc, type_expr);
    if (mutable.value) |value| deinitDecodedExpr(alloc, value);
    deinitDecodedMeta(alloc, mutable.meta);
    alloc.destroy(mutable);
}

fn deinitDecodedImportFilter(alloc: Allocator, filter: ast.ImportFilter) void {
    switch (filter) {
        .only => |entries| freeDecodedSlice(alloc, entries),
        .except => |entries| freeDecodedSlice(alloc, entries),
    }
}

fn deinitDecodedMapField(alloc: Allocator, field: ast.MapField) void {
    deinitDecodedExpr(alloc, field.key);
    deinitDecodedExpr(alloc, field.value);
}

fn deinitDecodedStringPart(alloc: Allocator, part: ast.StringPart) void {
    switch (part) {
        .literal => {},
        .expr => |expr| deinitDecodedExpr(alloc, expr),
    }
}

fn deinitDecodedStructField(alloc: Allocator, field: ast.StructField) void {
    deinitDecodedExpr(alloc, field.value);
}

fn deinitDecodedMapPatternField(alloc: Allocator, field: ast.MapPatternField) void {
    deinitDecodedExpr(alloc, field.key);
    deinitDecodedPattern(alloc, field.value);
}

fn deinitDecodedStructPatternField(alloc: Allocator, field: ast.StructPatternField) void {
    deinitDecodedPattern(alloc, field.pattern);
}

fn deinitDecodedTypeMapField(alloc: Allocator, field: ast.TypeMapField) void {
    deinitDecodedTypeExpr(alloc, field.key);
    deinitDecodedTypeExpr(alloc, field.value);
}

fn deinitDecodedTypeStructField(alloc: Allocator, field: ast.TypeStructField) void {
    deinitDecodedTypeExpr(alloc, field.type_expr);
}

fn deinitDecodedStructFieldDecl(alloc: Allocator, field: ast.StructFieldDecl) void {
    deinitDecodedTypeExpr(alloc, field.type_expr);
    if (field.default) |default| deinitDecodedExpr(alloc, default);
    deinitDecodedMeta(alloc, field.meta);
}

fn deinitDecodedUnionVariant(alloc: Allocator, variant: ast.UnionVariant) void {
    if (variant.type_expr) |type_expr| deinitDecodedTypeExpr(alloc, type_expr);
    deinitDecodedMeta(alloc, variant.meta);
}

fn deinitDecodedTypeParam(alloc: Allocator, type_param: ast.TypeParam) void {
    deinitDecodedMeta(alloc, type_param.meta);
}

fn deinitDecodedBinarySizeVariable(
    alloc: Allocator,
    variable: *const ast.VarRef,
) void {
    const mutable_variable: *ast.VarRef = @constCast(variable);
    deinitDecodedMeta(alloc, mutable_variable.meta);
    alloc.destroy(mutable_variable);
}

fn deinitDecodedBinarySegment(alloc: Allocator, segment: ast.BinarySegment) void {
    switch (segment.value) {
        .expr => |expr| deinitDecodedExpr(alloc, expr),
        .pattern => |pattern| deinitDecodedPattern(alloc, pattern),
        .string_literal => {},
    }
    if (segment.size) |size| {
        switch (size) {
            .literal => {},
            .variable => |variable| deinitDecodedBinarySizeVariable(
                alloc,
                variable,
            ),
        }
    }
    deinitDecodedMeta(alloc, segment.meta);
}

fn deinitDecodedMeta(alloc: Allocator, meta: ast.NodeMeta) void {
    var mutable = meta;
    mutable.scopes.deinit(alloc);
}

fn cloneDecodedMeta(alloc: Allocator, meta: ast.NodeMeta) Allocator.Error!ast.NodeMeta {
    var cloned = meta;
    cloned.scopes = try meta.scopes.clone(alloc);
    return cloned;
}

fn deinitDecodedStructName(alloc: Allocator, name: ast.StructName) void {
    freeDecodedSlice(alloc, name.parts);
}

fn freeDecodedSlice(alloc: Allocator, slice: anytype) void {
    if (slice.len != 0) alloc.free(slice);
}

fn deinitDecodedExprSlice(alloc: Allocator, slice: []const *const ast.Expr) void {
    for (slice) |item| deinitDecodedExpr(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedStmtSlice(alloc: Allocator, slice: []const ast.Stmt) void {
    for (slice) |item| deinitDecodedStmt(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedPatternSlice(alloc: Allocator, slice: []const *const ast.Pattern) void {
    for (slice) |item| deinitDecodedPattern(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedTypeExprSlice(alloc: Allocator, slice: []const *const ast.TypeExpr) void {
    for (slice) |item| deinitDecodedTypeExpr(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedMapFieldSlice(alloc: Allocator, slice: []const ast.MapField) void {
    for (slice) |item| deinitDecodedMapField(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedStringPartSlice(alloc: Allocator, slice: []const ast.StringPart) void {
    for (slice) |item| deinitDecodedStringPart(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedStructFieldSlice(alloc: Allocator, slice: []const ast.StructField) void {
    for (slice) |item| deinitDecodedStructField(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedCaseClauseSlice(alloc: Allocator, slice: []const ast.CaseClause) void {
    for (slice) |item| deinitDecodedCaseClause(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedCondClauseSlice(alloc: Allocator, slice: []const ast.CondClause) void {
    for (slice) |item| deinitDecodedCondClause(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedWithStepSlice(alloc: Allocator, slice: []const ast.WithStep) void {
    for (slice) |item| deinitDecodedWithStep(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedMapPatternFieldSlice(alloc: Allocator, slice: []const ast.MapPatternField) void {
    for (slice) |item| deinitDecodedMapPatternField(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedStructPatternFieldSlice(alloc: Allocator, slice: []const ast.StructPatternField) void {
    for (slice) |item| deinitDecodedStructPatternField(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedBinarySegmentSlice(alloc: Allocator, slice: []const ast.BinarySegment) void {
    for (slice) |item| deinitDecodedBinarySegment(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedTypeMapFieldSlice(alloc: Allocator, slice: []const ast.TypeMapField) void {
    for (slice) |item| deinitDecodedTypeMapField(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedTypeStructFieldSlice(alloc: Allocator, slice: []const ast.TypeStructField) void {
    for (slice) |item| deinitDecodedTypeStructField(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedParamSlice(alloc: Allocator, slice: []const ast.Param) void {
    for (slice) |item| deinitDecodedParam(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedFunctionClauseSlice(alloc: Allocator, slice: []const ast.FunctionClause) void {
    for (slice) |item| deinitDecodedFunctionClause(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedStructItemSlice(alloc: Allocator, slice: []const ast.StructItem) void {
    for (slice) |item| deinitDecodedStructItem(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedStructFieldDeclSlice(alloc: Allocator, slice: []const ast.StructFieldDecl) void {
    for (slice) |item| deinitDecodedStructFieldDecl(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedUnionVariantSlice(alloc: Allocator, slice: []const ast.UnionVariant) void {
    for (slice) |item| deinitDecodedUnionVariant(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn deinitDecodedTypeParamSlice(alloc: Allocator, slice: []const ast.TypeParam) void {
    for (slice) |item| deinitDecodedTypeParam(alloc, item);
    freeDecodedSlice(alloc, slice);
}

fn DecodedListGuard(comptime T: type, comptime deinitItem: fn (Allocator, T) void) type {
    return struct {
        allocator: Allocator,
        items: std.ArrayListUnmanaged(T) = .empty,
        active: bool = true,

        const Self = @This();

        fn init(allocator: Allocator) Self {
            return .{ .allocator = allocator };
        }

        fn deinit(self: *Self) void {
            if (self.active) {
                for (self.items.items) |item| deinitItem(self.allocator, item);
            }
            self.items.deinit(self.allocator);
        }

        fn append(self: *Self, item: T) Allocator.Error!void {
            var transferred = false;
            errdefer if (!transferred) deinitItem(self.allocator, item);
            try self.items.append(self.allocator, item);
            transferred = true;
        }

        fn takeOwnedSlice(self: *Self) Allocator.Error![]const T {
            const slice = try self.items.toOwnedSlice(self.allocator);
            self.active = false;
            return slice;
        }
    };
}

const DecodedExprList = DecodedListGuard(*const ast.Expr, deinitDecodedExpr);
const DecodedStmtList = DecodedListGuard(ast.Stmt, deinitDecodedStmt);
const DecodedPatternList = DecodedListGuard(*const ast.Pattern, deinitDecodedPattern);
const DecodedTypeExprList = DecodedListGuard(*const ast.TypeExpr, deinitDecodedTypeExpr);
const DecodedMapFieldList = DecodedListGuard(ast.MapField, deinitDecodedMapField);
const DecodedStringPartList = DecodedListGuard(ast.StringPart, deinitDecodedStringPart);
const DecodedStructFieldList = DecodedListGuard(ast.StructField, deinitDecodedStructField);
const DecodedCaseClauseList = DecodedListGuard(ast.CaseClause, deinitDecodedCaseClause);
const DecodedCondClauseList = DecodedListGuard(ast.CondClause, deinitDecodedCondClause);
const DecodedMapPatternFieldList = DecodedListGuard(ast.MapPatternField, deinitDecodedMapPatternField);
const DecodedStructPatternFieldList = DecodedListGuard(ast.StructPatternField, deinitDecodedStructPatternField);
const DecodedBinarySegmentList = DecodedListGuard(ast.BinarySegment, deinitDecodedBinarySegment);
const DecodedTypeMapFieldList = DecodedListGuard(ast.TypeMapField, deinitDecodedTypeMapField);
const DecodedParamList = DecodedListGuard(ast.Param, deinitDecodedParam);
const DecodedTypeBoundList = DecodedListGuard(ast.TypeBound, deinitDecodedTypeBound);
const DecodedFunctionClauseList = DecodedListGuard(ast.FunctionClause, deinitDecodedFunctionClause);
const DecodedStructFieldDeclList = DecodedListGuard(ast.StructFieldDecl, deinitDecodedStructFieldDecl);
const DecodedStructItemList = DecodedListGuard(ast.StructItem, deinitDecodedStructItem);
const DecodedTypeParamList = DecodedListGuard(ast.TypeParam, deinitDecodedTypeParam);
const DecodedTypeStructFieldList = DecodedListGuard(ast.TypeStructField, deinitDecodedTypeStructField);
const DecodedWithStepList = DecodedListGuard(ast.WithStep, deinitDecodedWithStep);
const DecodedUnionVariantList = DecodedListGuard(ast.UnionVariant, deinitDecodedUnionVariant);

fn isEncodedBinarySegment(value: CtValue) bool {
    if (value != .tuple or value.tuple.elems.len != 3) return false;
    const form = value.tuple.elems[0];
    return form == .atom and std.mem.eql(u8, form.atom, BINARY_SEGMENT_FORM);
}

fn hasEmptyCtMetadata(value: CtValue) bool {
    return value == .list and value.list.elems.len == 0;
}

fn isEncodedBinaryPayloadMarker(value: CtValue) bool {
    return value == .tuple and value.tuple.elems.len == 3 and
        value.tuple.elems[0] == .atom and
        std.mem.eql(
            u8,
            value.tuple.elems[0].atom,
            BINARY_PAYLOAD_FORM,
        ) and
        hasEmptyCtMetadata(value.tuple.elems[1]) and
        value.tuple.elems[2] == .nil;
}

fn encodedInterpolationLiteral(value: CtValue) ?[]const u8 {
    if (value != .tuple or value.tuple.elems.len != 3 or
        value.tuple.elems[0] != .atom or
        !std.mem.eql(
            u8,
            value.tuple.elems[0].atom,
            INTERPOLATION_LITERAL_FORM,
        ) or
        !hasEmptyCtMetadata(value.tuple.elems[1]) or
        value.tuple.elems[2] != .string)
    {
        return null;
    }
    return value.tuple.elems[2].string;
}

const BinarySegmentValueContext = enum {
    expression,
    pattern,
};

fn decodedBinarySegmentBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    value_context: BinarySegmentValueContext,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.BinarySegment {
    try budget.enter();
    defer budget.leave();

    if (!isEncodedBinarySegment(value)) return error.InvalidCtValueShape;
    const args = value.tuple.elems[2];
    if (args != .list or args.list.elems.len != 5) {
        return error.InvalidCtValueShape;
    }

    // Reject malformed scalar authority fields before decoding metadata or
    // children. An invalid role, type, modifier, or size/type combination must
    // not force attacker-controlled allocation first.
    const fields = args.list.elems;
    if (fields[0] != .atom) return error.InvalidCtValueShape;
    const value_role = fields[0].atom;
    const is_value_role = std.mem.eql(u8, value_role, "value");
    const is_string_literal_role = std.mem.eql(
        u8,
        value_role,
        "string_literal",
    );
    if (!is_value_role and !is_string_literal_role) {
        return error.InvalidCtValueShape;
    }
    if (is_string_literal_role and fields[1] != .string) {
        return error.InvalidCtValueShape;
    }

    const type_spec = try decodedBinarySegmentType(fields[2]);
    const endianness = try decodedBinaryEndianness(fields[3]);
    if (!ast.binarySegmentTypeAllowsEndianness(type_spec) and
        endianness != .big)
    {
        return error.InvalidCtValueShape;
    }
    if (!isNilCtSlot(fields[4]) and
        !ast.binarySegmentTypeAllowsExplicitSize(type_spec))
    {
        return error.InvalidCtValueShape;
    }

    const size_preflight = try preflightBinarySegmentSizeBudgeted(
        fields[4],
        budget,
    );
    const segment_metadata_preflight = try preflightCtValueMetadataBudgeted(
        value.tuple.elems[1],
        budget,
    );

    const segment_value: ast.BinarySegmentValue = if (is_value_role)
        switch (value_context) {
            .expression => .{ .expr = try ctValueToExprBudgeted(
                alloc,
                interner,
                fields[1],
                budget,
            ) },
            .pattern => .{ .pattern = try ctValueToPatternBudgeted(
                alloc,
                interner,
                fields[1],
                budget,
            ) },
        }
    else
        .{ .string_literal = try interner.intern(fields[1].string) };
    errdefer deinitDecodedBinarySegmentValue(alloc, segment_value);

    const size = try materializeBinarySegmentSize(
        alloc,
        interner,
        size_preflight,
    );
    errdefer if (size) |decoded_size| switch (decoded_size) {
        .literal => {},
        .variable => |variable| deinitDecodedBinarySizeVariable(
            alloc,
            variable,
        ),
    };

    const decoded_segment_metadata = try materializeCtValueMetadata(
        alloc,
        segment_metadata_preflight,
    );
    const segment_meta = decoded_segment_metadata.node_meta;
    errdefer deinitDecodedMeta(alloc, segment_meta);

    return .{
        .meta = segment_meta,
        .value = segment_value,
        .type_spec = type_spec,
        .endianness = endianness,
        .size = size,
    };
}

fn deinitDecodedBinarySegmentValue(
    alloc: Allocator,
    value: ast.BinarySegmentValue,
) void {
    switch (value) {
        .expr => |expr| deinitDecodedExpr(alloc, expr),
        .pattern => |pattern| deinitDecodedPattern(alloc, pattern),
        .string_literal => {},
    }
}

fn decodedBinarySegmentType(
    value: CtValue,
) CtValueDecodeError!ast.BinarySegmentType {
    if (value == .atom) {
        if (std.mem.eql(u8, value.atom, "default")) return .default;
        if (std.mem.eql(u8, value.atom, "string")) return .string;
        if (std.mem.eql(u8, value.atom, "utf8")) return .utf8;
        if (std.mem.eql(u8, value.atom, "utf16")) return .utf16;
        if (std.mem.eql(u8, value.atom, "utf32")) return .utf32;
        return error.InvalidCtValueShape;
    }
    if (value != .list or value.list.elems.len < 2) {
        return error.InvalidCtValueShape;
    }

    const fields = value.list.elems;
    if (fields[0] != .atom) return error.InvalidCtValueShape;
    if (std.mem.eql(u8, fields[0].atom, "integer")) {
        if (fields.len != 3 or fields[1] != .bool_val or fields[2] != .int) {
            return error.InvalidCtValueShape;
        }
        return .{ .integer = .{
            .signed = fields[1].bool_val,
            .bits = try checkedCtInt(u16, fields[2].int),
        } };
    }
    if (std.mem.eql(u8, fields[0].atom, "float")) {
        if (fields.len != 2 or fields[1] != .int) {
            return error.InvalidCtValueShape;
        }
        const bits = try checkedCtInt(u16, fields[1].int);
        if (!ast.isRepresentableBinaryFloatWidth(bits)) {
            return error.InvalidCtValueShape;
        }
        return .{ .float = .{ .bits = bits } };
    }
    return error.InvalidCtValueShape;
}

fn decodedBinaryEndianness(value: CtValue) CtValueDecodeError!ast.Endianness {
    if (value != .atom) return error.InvalidCtValueShape;
    if (std.mem.eql(u8, value.atom, "big")) return .big;
    if (std.mem.eql(u8, value.atom, "little")) return .little;
    if (std.mem.eql(u8, value.atom, "native")) return .native;
    return error.InvalidCtValueShape;
}

const PreflightBinarySegmentSize = union(enum) {
    absent,
    literal: u32,
    variable: struct {
        name: []const u8,
        metadata: PreflightCtValueMetadata,
    },
};

fn preflightBinarySegmentSizeBudgeted(
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!PreflightBinarySegmentSize {
    if (isNilCtSlot(value)) return .absent;
    if (value == .int) {
        return .{ .literal = try checkedCtInt(u32, value.int) };
    }
    if (value != .tuple or value.tuple.elems.len != 3) {
        return error.InvalidCtValueShape;
    }

    try budget.enter();
    defer budget.leave();

    const form = value.tuple.elems[0];
    if (form != .atom or
        !isSourceValueIdentifierSpelling(form.atom) or
        value.tuple.elems[2] != .nil)
    {
        return error.InvalidCtValueShape;
    }

    return .{ .variable = .{
        .name = form.atom,
        .metadata = try preflightCtValueMetadataBudgeted(
            value.tuple.elems[1],
            budget,
        ),
    } };
}

fn materializeBinarySegmentSize(
    alloc: Allocator,
    interner: *ast.StringInterner,
    preflight: PreflightBinarySegmentSize,
) Allocator.Error!?ast.BinarySegmentSize {
    return switch (preflight) {
        .absent => null,
        .literal => |literal| .{ .literal = literal },
        .variable => |variable_preflight| blk: {
            const decoded_metadata = try materializeCtValueMetadata(
                alloc,
                variable_preflight.metadata,
            );
            const variable_meta = decoded_metadata.node_meta;
            errdefer deinitDecodedMeta(alloc, variable_meta);

            const name = try interner.intern(variable_preflight.name);
            const variable = try alloc.create(ast.VarRef);
            variable.* = .{
                .name = name,
                .meta = variable_meta,
            };
            break :blk .{ .variable = variable };
        },
    };
}

fn decodedMapFieldBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    key_value: CtValue,
    value_value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.MapField {
    const key = try ctValueToExprBudgeted(alloc, interner, key_value, budget);
    errdefer deinitDecodedExpr(alloc, key);
    const value = try ctValueToExprBudgeted(alloc, interner, value_value, budget);
    errdefer deinitDecodedExpr(alloc, value);
    return .{ .key = key, .value = value };
}

fn decodedStructFieldBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    name_value: CtValue,
    value_value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.StructField {
    if (name_value != .atom) return error.InvalidCtValueShape;
    const name = try interner.intern(name_value.atom);
    const value = try ctValueToExprBudgeted(alloc, interner, value_value, budget);
    errdefer deinitDecodedExpr(alloc, value);
    return .{ .name = name, .value = value };
}

/// The parts of the arm `{:->, meta, [[head], body]}`.
pub const EncodedArm = struct {
    meta: CtValue,
    head: CtValue,
    body: CtValue,

    pub fn from(value: CtValue) CtValueDecodeError!EncodedArm {
        const parts = nodeArguments(value, "->", 2) orelse return error.InvalidCtValueShape;
        if (parts[0] != .list or parts[0].list.elems.len != 1) return error.InvalidCtValueShape;
        return .{ .meta = value.tuple.elems[1], .head = parts[0].list.elems[0], .body = parts[1] };
    }
};

/// The position of an arm or of the callee of a call. One that a macro put
/// together may have none, and stands where the whole expression does.
fn decodedInnerMetaBudgeted(
    alloc: Allocator,
    meta_value: CtValue,
    outer_meta: ast.NodeMeta,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.NodeMeta {
    if (hasEmptyCtMetadata(meta_value)) return cloneDecodedMeta(alloc, outer_meta);
    return keywordListToMetaBudgeted(alloc, meta_value, budget);
}

fn ctValueToCondClauseBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    outer_meta: ast.NodeMeta,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.CondClause {
    const arm = try EncodedArm.from(value);
    const meta = try decodedInnerMetaBudgeted(alloc, arm.meta, outer_meta, budget);
    errdefer deinitDecodedMeta(alloc, meta);
    const condition = try ctValueToExprBudgeted(alloc, interner, arm.head, budget);
    errdefer deinitDecodedExpr(alloc, condition);
    const body = try ctValueToStmtsBudgeted(alloc, interner, arm.body, budget);
    return .{ .meta = meta, .condition = condition, .body = body };
}

/// The `after` arm of a `receive`, `{:->, meta, [[duration], body]}`.
fn ctValueToReceiveAfterBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    outer_meta: ast.NodeMeta,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.ReceiveAfter {
    const clause = try ctValueToCondClauseBudgeted(alloc, interner, value, outer_meta, budget);
    return .{ .meta = clause.meta, .duration = clause.condition, .body = clause.body };
}

/// A step of a `with`, `{:<-, meta, [[pattern], value]}`.
fn ctValueToWithStepBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.WithStep {
    const parts = nodeArguments(value, "<-", 2) orelse return error.InvalidCtValueShape;
    if (parts[0] != .list or parts[0].list.elems.len != 1) return error.InvalidCtValueShape;
    const meta = try keywordListToMetaBudgeted(alloc, value.tuple.elems[1], budget);
    errdefer deinitDecodedMeta(alloc, meta);
    const matched = try ctValueToTypedPatternBudgeted(alloc, interner, parts[0].list.elems[0], budget);
    errdefer matched.deinit(alloc);
    const expr = try ctValueToExprBudgeted(alloc, interner, parts[1], budget);
    return .{ .meta = meta, .pattern = matched.pattern, .type_annotation = matched.type_annotation, .expr = expr };
}

/// A pattern and the type that a `::` gives it, see `typedPatternToCtValue`.
const DecodedTypedPattern = struct {
    pattern: *const ast.Pattern,
    type_annotation: ?*const ast.TypeExpr,

    fn deinit(self: DecodedTypedPattern, alloc: Allocator) void {
        deinitDecodedPattern(alloc, self.pattern);
        if (self.type_annotation) |type_annotation| deinitDecodedTypeExpr(alloc, type_annotation);
    }
};

fn ctValueToTypedPatternBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!DecodedTypedPattern {
    const typed = nodeArguments(value, "::", 2) orelse
        return .{ .pattern = try ctValueToPatternBudgeted(alloc, interner, value, budget), .type_annotation = null };
    const pattern = try ctValueToPatternBudgeted(alloc, interner, typed[0], budget);
    errdefer deinitDecodedPattern(alloc, pattern);
    return .{ .pattern = pattern, .type_annotation = try ctValueToTypeExprBudgeted(alloc, interner, typed[1], budget) };
}

/// The ownership that a keyword names, see `paramToCtValue`.
fn ctValueToOwnership(value: CtValue) CtValueDecodeError!ast.Ownership {
    if (value != .atom) return error.InvalidCtValueShape;
    return std.meta.stringToEnum(ast.Ownership, value.atom) orelse error.InvalidCtValueShape;
}

fn decodedStructPatternFieldBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    name_value: CtValue,
    pattern_value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.StructPatternField {
    if (name_value != .atom) return error.InvalidCtValueShape;
    const name = try interner.intern(name_value.atom);
    const pattern = try ctValueToPatternBudgeted(alloc, interner, pattern_value, budget);
    errdefer deinitDecodedPattern(alloc, pattern);
    return .{ .name = name, .pattern = pattern };
}

fn decodedMapPatternFieldBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    key_value: CtValue,
    pattern_value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.MapPatternField {
    const key = try ctValueToExprBudgeted(alloc, interner, key_value, budget);
    errdefer deinitDecodedExpr(alloc, key);
    const value_pattern = try ctValueToPatternBudgeted(alloc, interner, pattern_value, budget);
    errdefer deinitDecodedPattern(alloc, value_pattern);
    return .{ .key = key, .value = value_pattern };
}

fn decodedTypeMapFieldBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    key_value: CtValue,
    value_value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.TypeMapField {
    const key = try ctValueToTypeExprBudgeted(alloc, interner, key_value, budget);
    errdefer deinitDecodedTypeExpr(alloc, key);
    const value = try ctValueToTypeExprBudgeted(alloc, interner, value_value, budget);
    errdefer deinitDecodedTypeExpr(alloc, value);
    return .{ .key = key, .value = value };
}

/// A field of a struct, `{:name, type}` or {:=, [], [{:name, type}, default]}.
fn ctValueToStructFieldDeclBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.StructFieldDecl {
    const defaulted = nodeArguments(value, "=", 2);
    const pair = if (defaulted) |parts| parts[0] else value;
    if (pair != .tuple or pair.tuple.elems.len != 2 or pair.tuple.elems[0] != .atom) return error.InvalidCtValueShape;
    const name = try interner.intern(pair.tuple.elems[0].atom);
    const type_expr = try ctValueToTypeExprBudgeted(alloc, interner, pair.tuple.elems[1], budget);
    errdefer deinitDecodedTypeExpr(alloc, type_expr);
    return .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .name = name,
        .type_expr = type_expr,
        .default = if (defaulted) |parts| try ctValueToExprBudgeted(alloc, interner, parts[1], budget) else null,
    };
}

/// A variant of a union, `:Name` or `{:Name, type}`.
fn ctValueToUnionVariantBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.UnionVariant {
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };
    if (value == .atom) return .{ .meta = meta, .name = try interner.intern(value.atom) };
    if (value != .tuple or value.tuple.elems.len != 2 or value.tuple.elems[0] != .atom) return error.InvalidCtValueShape;
    return .{
        .meta = meta,
        .name = try interner.intern(value.tuple.elems[0].atom),
        .type_expr = try ctValueToTypeExprBudgeted(alloc, interner, value.tuple.elems[1], budget),
    };
}

/// The type parameters that a struct or a union declares, see
/// `typeParamsToCtValue`. `defaults` is empty when none has one.
const DecodedTypeParams = struct {
    names: []const ast.StringId = &.{},
    defaults: []const ?*const ast.TypeExpr = &.{},

    fn deinit(self: DecodedTypeParams, alloc: Allocator) void {
        freeDecodedSlice(alloc, self.names);
        deinitDecodedTypeParamDefaults(alloc, self.defaults);
    }
};

fn ctValueToTypeParamsBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!DecodedTypeParams {
    if (value != .list) return error.InvalidCtValueShape;
    const params = value.list.elems;
    try budget.consumeNodes(params.len);

    const names = try alloc.alloc(ast.StringId, params.len);
    errdefer freeDecodedSlice(alloc, names);
    var default_count: usize = 0;
    for (params, names) |param, *name| {
        const has_default = param == .tuple and param.tuple.elems.len == 2;
        const encoded_name = if (has_default) param.tuple.elems[0] else param;
        if (encoded_name != .atom) return error.InvalidCtValueShape;
        name.* = try interner.intern(encoded_name.atom);
        if (has_default) default_count += 1;
    }
    if (default_count == 0) return .{ .names = names };

    const defaults = try alloc.alloc(?*const ast.TypeExpr, params.len);
    @memset(defaults, null);
    errdefer deinitDecodedTypeParamDefaults(alloc, defaults);
    for (params, defaults) |param, *default| {
        if (param == .tuple) default.* = try ctValueToTypeExprBudgeted(alloc, interner, param.tuple.elems[1], budget);
    }
    return .{ .names = names, .defaults = defaults };
}

fn ctValueToExprBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!*const ast.Expr {
    try budget.enter();
    defer budget.leave();

    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };

    // A bare list represents a Zap list literal
    if (value == .list) {
        var elems = DecodedExprList.init(alloc);
        defer elems.deinit();
        for (value.list.elems) |elem| {
            try elems.append(try ctValueToExprBudgeted(alloc, interner, elem, budget));
        }
        const expr = try alloc.create(ast.Expr);
        errdefer alloc.destroy(expr);
        const elements = try elems.takeOwnedSlice();
        expr.* = .{ .list = .{ .meta = meta, .elements = elements } };
        return expr;
    }

    // Bare primitive CtValues — convert directly to AST expressions.
    // This handles cases where macro-generated function bodies contain
    // bare strings, atoms, ints, etc. that are not wrapped in 3-tuples.
    if (value == .string) {
        const string_id = try interner.intern(value.string);
        const expr = try alloc.create(ast.Expr);
        expr.* = .{ .string_literal = .{ .meta = meta, .value = string_id } };
        return expr;
    }
    if (value == .int) {
        const expr = try alloc.create(ast.Expr);
        expr.* = .{ .int_literal = .{ .meta = meta, .value = value.int } };
        return expr;
    }
    if (value == .float) {
        const expr = try alloc.create(ast.Expr);
        expr.* = .{ .float_literal = .{ .meta = meta, .value = value.float } };
        return expr;
    }
    if (value == .bool_val) {
        const expr = try alloc.create(ast.Expr);
        expr.* = .{ .bool_literal = .{ .meta = meta, .value = value.bool_val } };
        return expr;
    }
    if (value == .atom) {
        // Atoms prefixed with ":" are atom literals; every unprefixed atom in
        // expression position must be one complete source identifier token.
        if (value.atom.len > 0 and value.atom[0] == ':') {
            const atom_id = try interner.intern(value.atom[1..]);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .atom_literal = .{ .meta = meta, .value = atom_id } };
            return expr;
        }
        if (!isSourceValueIdentifierSpelling(value.atom)) {
            return error.InvalidCtValueShape;
        }
        const name_id = try interner.intern(value.atom);
        const expr = try alloc.create(ast.Expr);
        expr.* = .{ .var_ref = .{ .meta = meta, .name = name_id } };
        return expr;
    }
    if (value == .nil) {
        const expr = try alloc.create(ast.Expr);
        expr.* = .{ .nil_literal = .{ .meta = meta } };
        return expr;
    }

    // Bare map CtValue (typically the result of evaluating a `%{}` map
    // literal at macro expansion time, then unquoted into a runtime
    // function body). Reconstruct as an `ast.MapExpr` so the type checker
    // sees a normal map literal rather than falling back to `nil`.
    if (value == .map) {
        var fields = DecodedMapFieldList.init(alloc);
        defer fields.deinit();
        for (value.map.entries) |entry| {
            try fields.append(try decodedMapFieldBudgeted(alloc, interner, entry.key, entry.value, budget));
        }
        const expr = try alloc.create(ast.Expr);
        errdefer alloc.destroy(expr);
        const field_slice = try fields.takeOwnedSlice();
        expr.* = .{ .map = .{
            .meta = meta,
            .update_source = null,
            .fields = field_slice,
        } };
        return expr;
    }

    // Must be a 3-tuple: {form, metadata, args}
    if (value != .tuple or value.tuple.elems.len != 3) {
        return error.InvalidCtValueShape;
    }

    const form = value.tuple.elems[0];
    if (form == .atom and isPrivateAstDataForm(form.atom)) {
        return error.InvalidCtValueShape;
    }

    // `$ast_data_kind` is authoritative only for the owning `<<>>` form.
    // Generic macro metadata forwarding must not contaminate ordinary nodes.
    const meta_value = value.tuple.elems[1];
    const decoded_metadata = try keywordListToMetaAndAstDataKindBudgeted(
        alloc,
        meta_value,
        budget,
    );
    const node_meta = decoded_metadata.node_meta;
    errdefer deinitDecodedMeta(alloc, node_meta);
    const args = value.tuple.elems[2];
    if (form == .atom and std.mem.eql(u8, form.atom, "<<>>") and
        args != .list)
    {
        return error.InvalidCtValueShape;
    }

    // Wrapped literals: {value, meta, nil} where args is nil
    if (args == .nil) {
        return switch (form) {
            .int => |v| blk: {
                const expr = try alloc.create(ast.Expr);
                expr.* = .{ .int_literal = .{ .meta = node_meta, .value = v } };
                break :blk expr;
            },
            .float => |v| blk: {
                const expr = try alloc.create(ast.Expr);
                expr.* = .{ .float_literal = .{ .meta = node_meta, .value = v } };
                break :blk expr;
            },
            .string => |v| blk: {
                const string_id = try interner.intern(v);
                const expr = try alloc.create(ast.Expr);
                expr.* = .{ .string_literal = .{ .meta = node_meta, .value = string_id } };
                break :blk expr;
            },
            .bool_val => |v| blk: {
                const expr = try alloc.create(ast.Expr);
                expr.* = .{ .bool_literal = .{ .meta = node_meta, .value = v } };
                break :blk expr;
            },
            .nil => blk: {
                const expr = try alloc.create(ast.Expr);
                expr.* = .{ .nil_literal = .{ .meta = node_meta } };
                break :blk expr;
            },
            .atom => |name| blk: {
                if (std.mem.eql(u8, name, POISON_FORM)) {
                    const expr = try alloc.create(ast.Expr);
                    expr.* = .{ .poison = .{ .meta = node_meta } };
                    break :blk expr;
                }
                // Atom with nil args = variable or atom literal. Lowercase and
                // underscore-prefixed forms claim identifier syntax and must be
                // a complete lexer token; uppercase legacy atoms remain literals.
                if (name.len > 0 and name[0] == ':') {
                    const atom_id = try interner.intern(name[1..]);
                    const expr = try alloc.create(ast.Expr);
                    expr.* = .{ .atom_literal = .{ .meta = node_meta, .value = atom_id } };
                    break :blk expr;
                }
                if (isSourceValueIdentifierSpelling(name)) {
                    const name_id = try interner.intern(name);
                    const expr = try alloc.create(ast.Expr);
                    expr.* = .{ .var_ref = .{ .meta = node_meta, .name = name_id } };
                    break :blk expr;
                }
                if (name.len > 0 and
                    (name[0] == '_' or std.ascii.isLower(name[0])))
                {
                    return error.InvalidCtValueShape;
                }
                const atom_id = try interner.intern(name);
                const expr = try alloc.create(ast.Expr);
                expr.* = .{ .atom_literal = .{ .meta = node_meta, .value = atom_id } };
                break :blk expr;
            },
            else => error.InvalidCtValueShape,
        };
    }

    // Node with args: {form_atom, meta, args_list}
    if (form != .atom) {
        // Non-atom form — check for dot-call: {:., meta, [object, :field]}
        // This represents a qualified function call like Struct.func(args)
        if (form == .tuple and form.tuple.elems.len == 3) {
            const dot_form = form.tuple.elems[0];
            const dot_args = form.tuple.elems[2];
            if (dot_form == .atom and std.mem.eql(u8, dot_form.atom, ".") and dot_args == .list and dot_args.list.elems.len == 2) {
                // Reconstruct: object.field(args)
                const object = try ctValueToExprBudgeted(alloc, interner, dot_args.list.elems[0], budget);
                var object_owned = true;
                errdefer if (object_owned) deinitDecodedExpr(alloc, object);
                const field_name = try interner.intern(ctFieldName(dot_args.list.elems[1]) orelse return error.InvalidCtValueShape);
                const callee_meta = try decodedInnerMetaBudgeted(alloc, form.tuple.elems[1], node_meta, budget);
                var callee_meta_owned = true;
                errdefer if (callee_meta_owned) deinitDecodedMeta(alloc, callee_meta);

                const callee = try alloc.create(ast.Expr);
                callee.* = .{ .field_access = .{ .meta = callee_meta, .object = object, .field = field_name } };
                object_owned = false;
                callee_meta_owned = false;
                errdefer deinitDecodedExpr(alloc, callee);

                // Build the call with the dot-access callee
                const arg_elems = if (args == .list) args.list.elems else &[_]CtValue{};
                var call_args = DecodedExprList.init(alloc);
                defer call_args.deinit();
                for (arg_elems) |arg| {
                    try call_args.append(try ctValueToExprBudgeted(alloc, interner, arg, budget));
                }

                const expr = try alloc.create(ast.Expr);
                errdefer alloc.destroy(expr);
                const call_args_slice = try call_args.takeOwnedSlice();
                expr.* = .{ .call = .{
                    .meta = node_meta,
                    .callee = callee,
                    .args = call_args_slice,
                } };
                return expr;
            }

            // Parametric variant constructor used as a call callee:
            // `Option(i64).Some(42)` parses to a `.call` whose callee
            // is a `struct_ref` (`name.parts = [Option, Some]`,
            // `type_args = [i64]`). The encoder turns that callee into
            // an `{:__aliases__, meta, [:Option, :Some]}` form tuple
            // sitting in the call's form slot. Reconstruct the
            // struct_ref callee (preserving `type_args`) and rebuild
            // the call. Without this the form fell through to the
            // `nil_literal` fallback below, collapsing the whole
            // construction to `nil` — the `zap test`
            // "argument 1 expects `Option({type_var})`, got `Nil`"
            // regression for quoted (Zest `test`/`describe`) bodies.
            if (dot_form == .atom and std.mem.eql(u8, dot_form.atom, "__aliases__")) {
                const callee = blk: {
                    try budget.enter();
                    defer budget.leave();
                    const callee_meta = try decodedInnerMetaBudgeted(alloc, form.tuple.elems[1], node_meta, budget);
                    errdefer deinitDecodedMeta(alloc, callee_meta);
                    break :blk try aliasesTupleToStructRef(alloc, interner, form, callee_meta, budget);
                };
                errdefer deinitDecodedExpr(alloc, callee);

                const arg_elems = if (args == .list) args.list.elems else &[_]CtValue{};
                var call_args = DecodedExprList.init(alloc);
                defer call_args.deinit();
                for (arg_elems) |arg| {
                    try call_args.append(try ctValueToExprBudgeted(alloc, interner, arg, budget));
                }

                const expr = try alloc.create(ast.Expr);
                errdefer alloc.destroy(expr);
                const call_args_slice = try call_args.takeOwnedSlice();
                expr.* = .{ .call = .{
                    .meta = node_meta,
                    .callee = callee,
                    .args = call_args_slice,
                } };
                return expr;
            }

            // Nested value-call callee — the form is itself a CALL node, e.g.
            // `f()(10)`: the encoder put the inner call `f()`
            // (`{:f, meta, []}`) in the OUTER call's form slot. Decode the
            // form 3-tuple recursively as a full expression (yielding the
            // inner `.call`/`.field_access`-callee call) and use it as the
            // outer call's callee. Without this, a nested value-call inside a
            // quoted (Zest `test`/`describe`/`case`) body fell through to the
            // `nil_literal` fallback below and the WHOLE value-call collapsed
            // to `nil` — the project-mode `r = f()(10)` → `r == N` "comparison
            // of comptime_int with null" / "expects i8, got Nil" gap. (The
            // `.` and `__aliases__` arms above are the special-cased callee
            // shapes; this is the general nested-call/expression callee.)
            const decoded_callee = try ctValueToExprBudgeted(alloc, interner, form, budget);
            errdefer deinitDecodedExpr(alloc, decoded_callee);
            const arg_elems = if (args == .list) args.list.elems else &[_]CtValue{};
            var call_args = DecodedExprList.init(alloc);
            defer call_args.deinit();
            for (arg_elems) |arg| {
                try call_args.append(try ctValueToExprBudgeted(alloc, interner, arg, budget));
            }
            const expr = try alloc.create(ast.Expr);
            errdefer alloc.destroy(expr);
            const call_args_slice = try call_args.takeOwnedSlice();
            expr.* = .{ .call = .{
                .meta = node_meta,
                .callee = decoded_callee,
                .args = call_args_slice,
            } };
            return expr;
        }

        return error.InvalidCtValueShape;
    }

    if (args != .list) return error.InvalidCtValueShape;

    const form_name = form.atom;
    const arg_elems = args.list.elems;

    // Binary operators
    if (stringToBinop(form_name)) |op| {
        if (arg_elems.len == 2) {
            const lhs = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            var lhs_transferred = false;
            errdefer if (!lhs_transferred) deinitDecodedExpr(alloc, lhs);
            const rhs = try ctValueToExprBudgeted(alloc, interner, arg_elems[1], budget);
            var rhs_transferred = false;
            errdefer if (!rhs_transferred) deinitDecodedExpr(alloc, rhs);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .binary_op = .{ .meta = node_meta, .op = op, .lhs = lhs, .rhs = rhs } };
            lhs_transferred = true;
            rhs_transferred = true;
            return expr;
        }
    }

    // Unary operators
    if (stringToUnop(form_name)) |op| {
        if (arg_elems.len == 1) {
            const operand = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer deinitDecodedExpr(alloc, operand);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .unary_op = .{ .meta = node_meta, .op = op, .operand = operand } };
            return expr;
        }
    }

    // Special forms
    // Range expression: {:.., meta, [start, end, step_or_nil]}
    if (std.mem.eql(u8, form_name, "..")) {
        if (arg_elems.len >= 2) {
            const start = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer deinitDecodedExpr(alloc, start);
            const end_val = try ctValueToExprBudgeted(alloc, interner, arg_elems[1], budget);
            errdefer deinitDecodedExpr(alloc, end_val);
            const step = if (arg_elems.len >= 3 and arg_elems[2] != .nil)
                try ctValueToExprBudgeted(alloc, interner, arg_elems[2], budget)
            else
                null;
            errdefer if (step) |step_expr| deinitDecodedExpr(alloc, step_expr);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .range = .{ .meta = node_meta, .start = start, .end = end_val, .step = step } };
            return expr;
        }
    }

    if (std.mem.eql(u8, form_name, "__block__")) {
        var stmts = DecodedStmtList.init(alloc);
        defer stmts.deinit();
        for (arg_elems) |elem| {
            try stmts.append(try ctValueToStmtBudgeted(alloc, interner, elem, budget));
        }
        const expr = try alloc.create(ast.Expr);
        errdefer alloc.destroy(expr);
        const stmt_slice = try stmts.takeOwnedSlice();
        expr.* = .{ .block = .{ .meta = node_meta, .stmts = stmt_slice } };
        return expr;
    }

    if (std.mem.eql(u8, form_name, "{}")) {
        var elems = DecodedExprList.init(alloc);
        defer elems.deinit();
        for (arg_elems) |elem| {
            try elems.append(try ctValueToExprBudgeted(alloc, interner, elem, budget));
        }
        const expr = try alloc.create(ast.Expr);
        errdefer alloc.destroy(expr);
        const elements = try elems.takeOwnedSlice();
        expr.* = .{ .tuple = .{ .meta = node_meta, .elements = elements } };
        return expr;
    }

    // Map: {:%{}, meta, [pairs...]}, or an update of another map
    // {:%{}, meta, [{:|, [], [source, [pairs...]]}]}
    if (std.mem.eql(u8, form_name, "%{}")) {
        const update = if (arg_elems.len == 1) nodeArguments(arg_elems[0], "|", 2) else null;
        if (update != null and update.?[1] != .list) return error.InvalidCtValueShape;
        const pairs = if (update) |parts| parts[1].list.elems else arg_elems;
        const update_source = if (update) |parts| try ctValueToExprBudgeted(alloc, interner, parts[0], budget) else null;
        errdefer if (update_source) |source| deinitDecodedExpr(alloc, source);
        var fields = DecodedMapFieldList.init(alloc);
        defer fields.deinit();
        for (pairs) |pair| {
            if (pair != .tuple or pair.tuple.elems.len != 2) return error.InvalidCtValueShape;
            try fields.append(try decodedMapFieldBudgeted(alloc, interner, pair.tuple.elems[0], pair.tuple.elems[1], budget));
        }
        const expr = try alloc.create(ast.Expr);
        errdefer alloc.destroy(expr);
        const field_slice = try fields.takeOwnedSlice();
        expr.* = .{ .map = .{ .meta = node_meta, .update_source = update_source, .fields = field_slice } };
        return expr;
    }

    // List cons: {:|, meta, [[head], tail]}
    if (std.mem.eql(u8, form_name, "|")) {
        if (arg_elems.len != 2 or arg_elems[0] != .list or arg_elems[0].list.elems.len != 1) return error.InvalidCtValueShape;
        const head = try ctValueToExprBudgeted(alloc, interner, arg_elems[0].list.elems[0], budget);
        errdefer deinitDecodedExpr(alloc, head);
        const tail = try ctValueToExprBudgeted(alloc, interner, arg_elems[1], budget);
        errdefer deinitDecodedExpr(alloc, tail);
        const expr = try alloc.create(ast.Expr);
        expr.* = .{ .list_cons_expr = .{ .meta = node_meta, .head = head, .tail = tail } };
        return expr;
    }

    // Intrinsic: {:__intrinsic__, meta, [:name, args...]}
    if (std.mem.eql(u8, form_name, "__intrinsic__") and arg_elems.len >= 1 and arg_elems[0] == .atom) {
        const name = try interner.intern(arg_elems[0].atom);
        var intrinsic_args = DecodedExprList.init(alloc);
        defer intrinsic_args.deinit();
        for (arg_elems[1..]) |arg| {
            try intrinsic_args.append(try ctValueToExprBudgeted(alloc, interner, arg, budget));
        }
        const expr = try alloc.create(ast.Expr);
        errdefer alloc.destroy(expr);
        const args_slice = try intrinsic_args.takeOwnedSlice();
        expr.* = .{ .intrinsic = .{ .meta = node_meta, .name = name, .args = args_slice } };
        return expr;
    }

    // Struct expression: {:%, meta, [name_list, {:%{}, [], [field_pairs...]}, update_or_nil]}
    if (std.mem.eql(u8, form_name, "%")) {
        if (arg_elems.len >= 2) {
            // arg_elems[0] = struct name parts (list of atoms)
            // arg_elems[1] = {:%{}, [], [field_pairs...]} (map node with fields)
            var name_parts: std.ArrayListUnmanaged(ast.StringId) = .empty;
            defer name_parts.deinit(alloc);
            if (arg_elems[0] == .list) {
                for (arg_elems[0].list.elems) |elem| {
                    if (elem == .atom) {
                        try name_parts.append(alloc, try interner.intern(elem.atom));
                    }
                }
            }

            // Extract fields from the map node {:%{}, [], [field_pairs...]}
            var fields = DecodedStructFieldList.init(alloc);
            defer fields.deinit();
            const map_node = arg_elems[1];
            if (map_node == .tuple and map_node.tuple.elems.len >= 3) {
                const map_args = map_node.tuple.elems[2];
                if (map_args == .list) {
                    for (map_args.list.elems) |pair| {
                        if (pair == .tuple and pair.tuple.elems.len == 2) {
                            const key = pair.tuple.elems[0];
                            const val = pair.tuple.elems[1];
                            if (key == .atom) {
                                try fields.append(try decodedStructFieldBudgeted(alloc, interner, key, val, budget));
                            }
                        }
                    }
                }
            }

            // Restore update_source if present (3rd arg, non-nil)
            const update_source: ?*const ast.Expr = if (arg_elems.len >= 3 and arg_elems[2] != .nil)
                try ctValueToExprBudgeted(alloc, interner, arg_elems[2], budget)
            else
                null;
            errdefer if (update_source) |source| deinitDecodedExpr(alloc, source);

            // Restore the instantiation-site `type_args` and the
            // explicit-parens flag the encoder stashed on the meta
            // (see `structExprMetaWithTypeArgs`). Round-tripping without
            // this dropped `(i64)` from `%Adapter(i64){...}`, so the
            // rehydrated literal typed as the bare generic head and
            // starved monomorphization of the concrete instantiation.
            const type_args = try structRefTypeArgsFromMetaBudgeted(alloc, interner, value.tuple.elems[1], budget);
            errdefer deinitDecodedTypeExprSlice(alloc, type_args);
            const parens_keyword = keywordValue(value.tuple.elems[1], "type_args_parens") orelse CtValue.nil;
            const type_args_parens_present = type_args.len > 0 or (parens_keyword == .bool_val and parens_keyword.bool_val);

            const expr = try alloc.create(ast.Expr);
            errdefer alloc.destroy(expr);
            const name_part_slice = try name_parts.toOwnedSlice(alloc);
            errdefer freeDecodedSlice(alloc, name_part_slice);
            const field_slice = try fields.takeOwnedSlice();
            expr.* = .{ .struct_expr = .{
                .meta = node_meta,
                .struct_name = .{ .parts = name_part_slice, .span = node_meta.span },
                .update_source = update_source,
                .fields = field_slice,
                .type_args = type_args,
                .type_args_parens_present = type_args_parens_present,
            } };
            return expr;
        }
    }

    if (std.mem.eql(u8, form_name, "|>")) {
        if (arg_elems.len == 2) {
            const lhs = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer deinitDecodedExpr(alloc, lhs);
            const rhs = try ctValueToExprBudgeted(alloc, interner, arg_elems[1], budget);
            errdefer deinitDecodedExpr(alloc, rhs);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .pipe = .{ .meta = node_meta, .lhs = lhs, .rhs = rhs } };
            return expr;
        }
    }

    if (std.mem.eql(u8, form_name, ".")) {
        if (arg_elems.len == 2) {
            if (ctFieldName(arg_elems[1])) |field_name| {
                const obj = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
                errdefer deinitDecodedExpr(alloc, obj);
                const field = try interner.intern(field_name);
                const expr = try alloc.create(ast.Expr);
                expr.* = .{ .field_access = .{
                    .meta = node_meta,
                    .object = obj,
                    .field = field,
                } };
                return expr;
            }
        }
    }

    if (std.mem.eql(u8, form_name, "__aliases__")) {
        return aliasesTupleToStructRef(alloc, interner, value, node_meta, budget);
    }

    if (std.mem.eql(u8, form_name, "if")) {
        if (arg_elems.len == 2) {
            const cond = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer deinitDecodedExpr(alloc, cond);
            const kw = arg_elems[1];
            var then_stmts: []const ast.Stmt = &.{};
            var then_stmts_owned = false;
            errdefer if (then_stmts_owned) deinitDecodedStmtSlice(alloc, then_stmts);
            var else_stmts: ?[]const ast.Stmt = null;
            var else_stmts_owned = false;
            errdefer if (else_stmts_owned) deinitDecodedStmtSlice(alloc, else_stmts.?);

            if (kw == .list) {
                for (kw.list.elems) |pair| {
                    if (pair == .tuple and pair.tuple.elems.len == 2 and pair.tuple.elems[0] == .atom) {
                        const key = pair.tuple.elems[0].atom;
                        if (std.mem.eql(u8, key, "do")) {
                            then_stmts = try ctValueToStmtsBudgeted(alloc, interner, pair.tuple.elems[1], budget);
                            then_stmts_owned = true;
                        } else if (std.mem.eql(u8, key, "else")) {
                            else_stmts = try ctValueToStmtsBudgeted(alloc, interner, pair.tuple.elems[1], budget);
                            else_stmts_owned = true;
                        }
                    }
                }
            }
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .if_expr = .{
                .meta = node_meta,
                .condition = cond,
                .then_block = then_stmts,
                .else_block = else_stmts,
            } };
            then_stmts_owned = false;
            else_stmts_owned = false;
            return expr;
        }
    }

    // Case: {:case, meta, [subject, [do: [arms...]]]}. Without the `do` it is
    // the call of a function or a macro of that name, `case("label") { ... }`.
    if (std.mem.eql(u8, form_name, "case") and arg_elems.len == 2) {
        if (keywordValue(arg_elems[1], "do")) |arms| {
            const subject = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer deinitDecodedExpr(alloc, subject);
            const clauses = try ctValueToCaseClausesBudgeted(alloc, interner, arms, node_meta, budget);
            errdefer deinitDecodedCaseClauseSlice(alloc, clauses);
            const receive_lowering: ?ast.ReceiveLowering = if (keywordValue(meta_value, RECEIVE_LOWERING_META_KEY)) |added_arms| blk: {
                if (added_arms != .int) return error.InvalidCtValueShape;
                break :blk .{ .synthesized_catch_all_count = try checkedCtInt(u32, added_arms.int) };
            } else null;
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .case_expr = .{
                .meta = node_meta,
                .scrutinee = subject,
                .clauses = clauses,
                .receive_lowering = receive_lowering,
            } };
            return expr;
        }
    }

    // Cond: {:cond, meta, [do: [arms...]]}
    if (std.mem.eql(u8, form_name, "cond")) {
        const arms = keywordValue(args, "do") orelse return error.InvalidCtValueShape;
        if (arms != .list) return error.InvalidCtValueShape;
        var clauses = DecodedCondClauseList.init(alloc);
        defer clauses.deinit();
        for (arms.list.elems) |arm| {
            try clauses.append(try ctValueToCondClauseBudgeted(alloc, interner, arm, node_meta, budget));
        }
        const expr = try alloc.create(ast.Expr);
        errdefer alloc.destroy(expr);
        const clause_slice = try clauses.takeOwnedSlice();
        expr.* = .{ .cond_expr = .{ .meta = node_meta, .clauses = clause_slice } };
        return expr;
    }

    // Receive: {:receive, meta, [message_type, [arms...], after]}, where the
    // first is nil for a `receive` that gets its type from `@receives(M)` and
    // the last is nil or an arm.
    if (std.mem.eql(u8, form_name, "receive")) {
        if (arg_elems.len != 3) return error.InvalidCtValueShape;
        const message_type: ?*const ast.TypeExpr = if (arg_elems[0] == .nil)
            null
        else
            try ctValueToTypeExprBudgeted(alloc, interner, arg_elems[0], budget);
        errdefer if (message_type) |decoded_message_type| deinitDecodedTypeExpr(alloc, decoded_message_type);
        const clauses = try ctValueToCaseClausesBudgeted(alloc, interner, arg_elems[1], node_meta, budget);
        errdefer deinitDecodedCaseClauseSlice(alloc, clauses);
        const after: ?ast.ReceiveAfter = if (arg_elems[2] == .nil)
            null
        else
            try ctValueToReceiveAfterBudgeted(alloc, interner, arg_elems[2], node_meta, budget);
        errdefer if (after) |arm| {
            deinitDecodedExpr(alloc, arm.duration);
            deinitDecodedStmtSlice(alloc, arm.body);
            deinitDecodedMeta(alloc, arm.meta);
        };
        const expr = try alloc.create(ast.Expr);
        expr.* = .{ .receive_expr = .{
            .meta = node_meta,
            .message_type = message_type,
            .clauses = clauses,
            .after = after,
        } };
        return expr;
    }

    // Try/rescue: {:try_rescue, meta, [do: body, rescue: [arms...], after: cleanup_or_nil]}
    if (std.mem.eql(u8, form_name, "try_rescue")) {
        if (keywordValue(args, "do")) |body_value| {
            const body = try ctValueToStmtsBudgeted(alloc, interner, body_value, budget);
            errdefer deinitDecodedStmtSlice(alloc, body);
            const arms = keywordValue(args, "rescue") orelse return error.InvalidCtValueShape;
            const clauses = try ctValueToCaseClausesBudgeted(alloc, interner, arms, node_meta, budget);
            errdefer deinitDecodedCaseClauseSlice(alloc, clauses);
            const cleanup = keywordValue(args, "after") orelse CtValue.nil;
            const after_block: ?[]const ast.Stmt = if (cleanup == .nil)
                null
            else
                try ctValueToStmtsBudgeted(alloc, interner, cleanup, budget);
            errdefer if (after_block) |after_stmts| deinitDecodedStmtSlice(alloc, after_stmts);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .try_rescue = .{
                .meta = node_meta,
                .body = body,
                .rescue_clauses = clauses,
                .after_block = after_block,
            } };
            return expr;
        }
    }

    // With: {:with, meta, [steps: [steps...], do: body, else: arms_or_nil]}
    if (std.mem.eql(u8, form_name, "with")) {
        if (keywordValue(args, "steps")) |encoded_steps| {
            if (encoded_steps != .list) return error.InvalidCtValueShape;
            var steps = DecodedWithStepList.init(alloc);
            defer steps.deinit();
            for (encoded_steps.list.elems) |step| {
                try steps.append(try ctValueToWithStepBudgeted(alloc, interner, step, budget));
            }
            const body_value = keywordValue(args, "do") orelse return error.InvalidCtValueShape;
            const do_body = try ctValueToStmtsBudgeted(alloc, interner, body_value, budget);
            errdefer deinitDecodedStmtSlice(alloc, do_body);
            const arms = keywordValue(args, "else") orelse CtValue.nil;
            const else_clauses: ?[]const ast.CaseClause = if (arms == .nil)
                null
            else
                try ctValueToCaseClausesBudgeted(alloc, interner, arms, node_meta, budget);
            errdefer if (else_clauses) |clauses| deinitDecodedCaseClauseSlice(alloc, clauses);
            const expr = try alloc.create(ast.Expr);
            errdefer alloc.destroy(expr);
            const step_slice = try steps.takeOwnedSlice();
            expr.* = .{ .with_expr = .{
                .meta = node_meta,
                .steps = step_slice,
                .do_body = do_body,
                .else_clauses = else_clauses,
            } };
            return expr;
        }
    }

    // Binary expressions and string interpolation share the outer `<<>>`
    // form, but a source-impossible metadata discriminator is the sole category
    // authority. Segment classification and decoding happen in one bounded
    // pass; unmarked legacy and mixed representations fail closed.
    if (std.mem.eql(u8, form_name, "<<>>")) {
        if (decoded_metadata.ast_data_kind_invalid) {
            return error.InvalidCtValueShape;
        }
        const ast_data_kind = decoded_metadata.ast_data_kind orelse
            return error.InvalidCtValueShape;
        switch (ast_data_kind) {
            .binary_expression => {
                if (arg_elems.len == 0) return error.InvalidCtValueShape;
                try budget.consumeNode();
                if (!isEncodedBinaryPayloadMarker(arg_elems[0])) {
                    return error.InvalidCtValueShape;
                }

                var segments = DecodedBinarySegmentList.init(alloc);
                defer segments.deinit();
                for (arg_elems[1..]) |segment| {
                    try segments.append(try decodedBinarySegmentBudgeted(
                        alloc,
                        interner,
                        segment,
                        .expression,
                        budget,
                    ));
                }
                const expr = try alloc.create(ast.Expr);
                errdefer alloc.destroy(expr);
                const segment_slice = try segments.takeOwnedSlice();
                expr.* = .{ .binary_literal = .{
                    .meta = node_meta,
                    .segments = segment_slice,
                } };
                return expr;
            },
            .string_interpolation => {
                var parts = DecodedStringPartList.init(alloc);
                defer parts.deinit();
                for (arg_elems) |part| {
                    if (encodedInterpolationLiteral(part)) |literal| {
                        try budget.consumeNode();
                        try parts.append(.{
                            .literal = try interner.intern(literal),
                        });
                    } else {
                        try parts.append(.{
                            .expr = try ctValueToExprBudgeted(
                                alloc,
                                interner,
                                part,
                                budget,
                            ),
                        });
                    }
                }
                const expr = try alloc.create(ast.Expr);
                errdefer alloc.destroy(expr);
                const part_slice = try parts.takeOwnedSlice();
                expr.* = .{ .string_interpolation = .{
                    .meta = node_meta,
                    .parts = part_slice,
                } };
                return expr;
            },
            .binary_pattern => return error.InvalidCtValueShape,
        }
    }

    // Type annotation: {:::, meta, [expr, type]}
    if (std.mem.eql(u8, form_name, "::")) {
        if (arg_elems.len == 2) {
            const inner = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer deinitDecodedExpr(alloc, inner);
            const te = try ctValueToTypeExprBudgeted(alloc, interner, arg_elems[1], budget);
            errdefer deinitDecodedTypeExpr(alloc, te);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .type_annotated = .{ .meta = node_meta, .expr = inner, .type_expr = te } };
            return expr;
        }
    }

    // For comprehension: {:for, meta, [var_pattern, iterable, filter, body]}
    // The first argument is the loop variable's pattern serialization.
    // Legacy CTFE inputs that used a bare atom for a single-name binding
    // are still accepted via the atom → bind-pattern fallback.
    if (std.mem.eql(u8, form_name, "for")) {
        if (arg_elems.len == 4) {
            const variable = if (arg_elems[0] == .atom)
                try bareNameToTypedPattern(alloc, interner, node_meta, arg_elems[0].atom)
            else
                try ctValueToTypedPatternBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer variable.deinit(alloc);
            const iterable = try ctValueToExprBudgeted(alloc, interner, arg_elems[1], budget);
            errdefer deinitDecodedExpr(alloc, iterable);
            const filter_expr = if (arg_elems[2] != .nil)
                try ctValueToExprBudgeted(alloc, interner, arg_elems[2], budget)
            else
                null;
            errdefer if (filter_expr) |filter| deinitDecodedExpr(alloc, filter);
            const body = try ctValueToExprBudgeted(alloc, interner, arg_elems[3], budget);
            errdefer deinitDecodedExpr(alloc, body);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .for_expr = .{
                .meta = node_meta,
                .var_pattern = variable.pattern,
                .var_type_annotation = variable.type_annotation,
                .iterable = iterable,
                .filter = filter_expr,
                .body = body,
            } };
            return expr;
        }
    }

    // Error pipe: {:~>, meta, [chain, handler]}
    if (std.mem.eql(u8, form_name, "~>")) {
        if (arg_elems.len == 2) {
            const chain = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer deinitDecodedExpr(alloc, chain);
            // Handler can be a list of clauses or an expression
            const handler_val = arg_elems[1];
            if (handler_val == .list) {
                const clauses = try ctValueToCaseClausesBudgeted(alloc, interner, handler_val, node_meta, budget);
                errdefer deinitDecodedCaseClauseSlice(alloc, clauses);
                const expr = try alloc.create(ast.Expr);
                expr.* = .{ .error_pipe = .{
                    .meta = node_meta,
                    .chain = chain,
                    .handler = .{ .block = clauses },
                } };
                return expr;
            } else {
                const handler_expr = try ctValueToExprBudgeted(alloc, interner, handler_val, budget);
                errdefer deinitDecodedExpr(alloc, handler_expr);
                const expr = try alloc.create(ast.Expr);
                expr.* = .{ .error_pipe = .{
                    .meta = node_meta,
                    .chain = chain,
                    .handler = .{ .function = handler_expr },
                } };
                return expr;
            }
        }
    }

    if (std.mem.eql(u8, form_name, "quote")) {
        if (arg_elems.len == 1 and arg_elems[0] == .list) {
            budget.quote_depth += 1;
            defer budget.quote_depth -= 1;
            var stmts = DecodedStmtList.init(alloc);
            defer stmts.deinit();
            for (arg_elems[0].list.elems) |elem| {
                try stmts.append(try ctValueToStmtBudgeted(alloc, interner, elem, budget));
            }
            const expr = try alloc.create(ast.Expr);
            errdefer alloc.destroy(expr);
            const stmt_slice = try stmts.takeOwnedSlice();
            expr.* = .{ .quote_expr = .{ .meta = node_meta, .body = stmt_slice } };
            return expr;
        }
    }

    if (std.mem.eql(u8, form_name, "unquote")) {
        if (arg_elems.len == 1) {
            const inner = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer deinitDecodedExpr(alloc, inner);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .unquote_expr = .{ .meta = node_meta, .expr = inner } };
            return expr;
        }
    }

    if (std.mem.eql(u8, form_name, "unquote_splicing")) {
        if (arg_elems.len == 1) {
            const inner = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer deinitDecodedExpr(alloc, inner);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .unquote_splicing_expr = .{ .meta = node_meta, .expr = inner } };
            return expr;
        }
    }

    // Function reference: {:&, meta, [name, arity]}
    if (std.mem.eql(u8, form_name, "&")) {
        // The arity slot is a bare `.int` in parsed captures, but a
        // macro-BUILT capture (`make_call("&", [intern_atom(name),
        // 0, parts])`) carries its evaluated literal still in the
        // `{0, [], nil}` wrapper — both are legitimate encodes.
        const arity_slot: ?i64 = if (arg_elems.len >= 2) blk: {
            if (arg_elems[1] == .int) break :blk arg_elems[1].int;
            if (arg_elems[1] == .tuple and arg_elems[1].tuple.elems.len == 3 and
                arg_elems[1].tuple.elems[0] == .int and arg_elems[1].tuple.elems[2] == .nil)
            {
                break :blk arg_elems[1].tuple.elems[0].int;
            }
            break :blk null;
        } else null;
        if ((arg_elems.len == 2 or arg_elems.len == 3) and arg_elems[0] == .atom and arity_slot != null) {
            // Strip the AST atom-literal `:` prefix a macro-built name
            // (`intern_atom(...)`) carries — parsed captures store the
            // bare name.
            const function_name = try interner.intern(ctFieldName(arg_elems[0]) orelse arg_elems[0].atom);
            const arity = try checkedCtInt(u32, arity_slot.?);
            // Optional third element: the qualifying struct name as a
            // list of part atoms (see the encoder) — restores the
            // qualifier a `&Mod.Sub.fn/arity` capture carries.
            const struct_name: ?ast.StructName = if (arg_elems.len == 3)
                .{ .parts = try aliasesArgsToNameParts(alloc, interner, arg_elems[2]), .span = node_meta.span }
            else
                null;
            errdefer if (struct_name) |name| deinitDecodedStructName(alloc, name);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .function_ref = .{
                .meta = node_meta,
                .struct_name = struct_name,
                .function = function_name,
                .arity = arity,
            } };
            return expr;
        }
    }

    if (isOnlyStatement(value)) {
        // An assignment is a STATEMENT: it introduces a binding, and no
        // expression node can carry that binder. Decoding it here could
        // only yield the value side, silently dropping the pattern — so
        // every later read of the bound name resolves to nothing. The same
        // goes for what an import, a macro or an attribute declares.
        // Fail closed and let the caller report a located diagnostic;
        // statement positions decode through `ctValueToStmtBudgeted`,
        // which reconstructs the statement intact.
        return error.InvalidCtValueShape;
    }

    if (std.mem.eql(u8, form_name, "panic")) {
        if (arg_elems.len == 1) {
            const msg = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer deinitDecodedExpr(alloc, msg);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .panic_expr = .{ .meta = node_meta, .message = msg } };
            return expr;
        }
    }

    if (std.mem.eql(u8, form_name, "raise")) {
        // `[value]` (bare `raise`) or `[value, true]` (parenthesised
        // `raise("...")`, whose trailing boolean is the preserved `wrap_string`
        // flag — see the encoder).
        if (arg_elems.len == 1 or arg_elems.len == 2) {
            const raised_value = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer deinitDecodedExpr(alloc, raised_value);
            const wrap_string = arg_elems.len == 2 and arg_elems[1] == .bool_val and arg_elems[1].bool_val;
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .raise_expr = .{ .meta = node_meta, .value = raised_value, .wrap_string = wrap_string } };
            return expr;
        }
    }

    if (std.mem.eql(u8, form_name, "!")) {
        if (arg_elems.len == 1) {
            const inner = try ctValueToExprBudgeted(alloc, interner, arg_elems[0], budget);
            errdefer deinitDecodedExpr(alloc, inner);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .unwrap = .{ .meta = node_meta, .expr = inner } };
            return expr;
        }
    }

    if (std.mem.eql(u8, form_name, "@")) {
        if (arg_elems.len == 1 and arg_elems[0] == .atom) {
            const attr_name = try interner.intern(ctFieldName(arg_elems[0]).?);
            const expr = try alloc.create(ast.Expr);
            expr.* = .{ .attr_ref = .{ .meta = node_meta, .name = attr_name } };
            return expr;
        }
    }

    if (std.mem.eql(u8, form_name, "fn")) {
        // A declaration {:fn, meta, [clauses...]} where an expression stands:
        // a block that declares the function and calls it. This allows macros
        // that produce a function to work in expression contexts. Among
        // statements a declaration is only that, see `ctValueToStmtBudgeted`.
        if (isDeclarationOfFunction(args)) {
            var stmts = DecodedStmtList.init(alloc);
            defer stmts.deinit();
            const decl = try ctValueToFunctionDeclBudgeted(alloc, interner, value, budget);
            const function_name = decl.name;
            try stmts.append(.{ .function_decl = decl });
            const call_meta = try cloneDecodedMeta(alloc, node_meta);
            try stmts.append(.{ .expr = try decodedCallOfName(alloc, call_meta, function_name, &.{}) });
            const expr = try alloc.create(ast.Expr);
            errdefer alloc.destroy(expr);
            const stmt_slice = try stmts.takeOwnedSlice();
            expr.* = .{ .block = .{ .meta = node_meta, .stmts = stmt_slice } };
            return expr;
        }

        // Closure: {:fn, meta, [:name, [params...], body, return, options]}
        if (arg_elems.len >= 3 and arg_elems.len <= 5 and arg_elems[0] == .atom) {
            // The name atom only identifies the form; an anonymous
            // function's name is the compiler's. Trusting it let macro data
            // mint a function under any reserved helper name — e.g.
            // `{:fn, [], [:__for_0, ...]}` beside a comprehension shadowed
            // desugar's `__for_0` helper (P1-02-A RESIDUAL-05). Mint a
            // fresh name in the anonymous-function namespace instead.
            const function_name = try interner.internFresh(decoded_anonymous_function_name_prefix);
            var clauses = DecodedFunctionClauseList.init(alloc);
            defer clauses.deinit();
            try clauses.append(try ctValueToClosureClauseBudgeted(alloc, interner, arg_elems, node_meta, budget));
            const decl_meta = try cloneDecodedMeta(alloc, node_meta);
            errdefer deinitDecodedMeta(alloc, decl_meta);
            const decl = try alloc.create(ast.FunctionDecl);
            errdefer alloc.destroy(decl);
            const expr = try alloc.create(ast.Expr);
            errdefer alloc.destroy(expr);
            const clause_slice = try clauses.takeOwnedSlice();
            decl.* = .{
                .meta = decl_meta,
                .name = function_name,
                .clauses = clause_slice,
                .visibility = .private,
                .origin = .compiler_generated,
            };
            expr.* = .{ .anonymous_function = .{ .meta = node_meta, .decl = decl } };
            return expr;
        }
        return error.InvalidCtValueShape;
    }

    // Default: treat as a function call — {:name, meta, [args...]}.
    //
    // The form atom may carry a leading `":"` when it was produced
    // by `intern_atom` and substituted into callee position
    // by an `unquote(name)` in `pub fn unquote(name)()` /
    // `unquote(name)()` patterns. The colon prefix distinguishes
    // atom literals from variable references in the AST encoding;
    // function names use the unprefixed form, so strip it here so
    // the generated `var_ref` resolves correctly.
    const callee_name = try interner.intern(ctFieldName(form) orelse unreachable);
    var call_args = DecodedExprList.init(alloc);
    defer call_args.deinit();
    for (arg_elems) |elem| {
        try call_args.append(try ctValueToExprBudgeted(alloc, interner, elem, budget));
    }
    const call_args_slice = try call_args.takeOwnedSlice();
    errdefer deinitDecodedExprSlice(alloc, call_args_slice);
    const call_meta = try cloneDecodedMeta(alloc, node_meta);
    const call = try decodedCallOfName(alloc, call_meta, callee_name, call_args_slice);
    deinitDecodedMeta(alloc, node_meta);
    return call;
}

/// A call of the function `name`, which is the form of the call in macro data
/// and stands where the call does. Takes `meta` over, and `args` when it
/// succeeds.
fn decodedCallOfName(
    alloc: Allocator,
    meta: ast.NodeMeta,
    name: ast.StringId,
    args: []const *const ast.Expr,
) Allocator.Error!*const ast.Expr {
    errdefer deinitDecodedMeta(alloc, meta);
    const callee_meta = try cloneDecodedMeta(alloc, meta);
    errdefer deinitDecodedMeta(alloc, callee_meta);
    const callee = try alloc.create(ast.Expr);
    errdefer alloc.destroy(callee);
    const call = try alloc.create(ast.Expr);
    callee.* = .{ .var_ref = .{ .meta = callee_meta, .name = name } };
    call.* = .{ .call = .{ .meta = meta, .callee = callee, .args = args } };
    return call;
}

/// Whether `args` are those of a declaration, `{:fn, meta, [{:->, ...}...]}`,
/// and not of a closure, which has the same form.
fn isDeclarationOfFunction(args: CtValue) bool {
    return args == .list and args.list.elems.len != 0 and nodeArguments(args.list.elems[0], "->", 2) != null;
}

/// Whether `value` is a statement that cannot stand for an expression: an
/// assignment, an import, a macro, or an attribute with a value.
pub fn isOnlyStatement(value: CtValue) bool {
    if (value != .tuple or value.tuple.elems.len != 3 or value.tuple.elems[0] != .atom) return false;
    const form_name = value.tuple.elems[0].atom;
    const args = value.tuple.elems[2];
    // A name alone, `@name`, reads the attribute.
    if (std.mem.eql(u8, form_name, "@")) return args == .list and args.list.elems.len >= 2;
    return std.mem.eql(u8, form_name, "=") or
        std.mem.eql(u8, form_name, "import") or
        std.mem.eql(u8, form_name, "macro");
}

/// The options of a function's clause, see `functionDeclToCtValue`.
const DecodedClauseOptions = struct {
    return_type: ?*const ast.TypeExpr = null,
    body: ?[]const ast.Stmt = null,
    refinement: ?*const ast.Expr = null,
    type_bounds: []const ast.TypeBound = &.{},
    raises: ?[]const *const ast.TypeExpr = null,

    fn deinit(self: DecodedClauseOptions, alloc: Allocator) void {
        if (self.return_type) |return_type| deinitDecodedTypeExpr(alloc, return_type);
        if (self.body) |body| deinitDecodedStmtSlice(alloc, body);
        if (self.refinement) |refinement| deinitDecodedExpr(alloc, refinement);
        deinitDecodedTypeBoundSlice(alloc, self.type_bounds);
        if (self.raises) |raises| deinitDecodedTypeExprSlice(alloc, raises);
    }

    fn clause(self: DecodedClauseOptions, meta: ast.NodeMeta, params: []const ast.Param) ast.FunctionClause {
        return .{
            .meta = meta,
            .params = params,
            .return_type = self.return_type,
            .refinement = self.refinement,
            .type_bounds = self.type_bounds,
            .body = self.body,
            .raises = self.raises,
        };
    }
};

fn ctValueToClauseOptionsBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    options: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!DecodedClauseOptions {
    if (options != .list) return error.InvalidCtValueShape;
    var decoded = DecodedClauseOptions{};
    errdefer decoded.deinit(alloc);
    if (keywordValue(options, "return")) |value| decoded.return_type = try ctValueToTypeExprBudgeted(alloc, interner, value, budget);
    if (keywordValue(options, "do")) |value| decoded.body = try ctValueToStmtsBudgeted(alloc, interner, value, budget);
    if (keywordValue(options, "when")) |value| decoded.refinement = try ctValueToExprBudgeted(alloc, interner, value, budget);
    if (keywordValue(options, "where")) |value| decoded.type_bounds = try ctValueToTypeBoundsBudgeted(alloc, interner, value, budget);
    if (keywordValue(options, "raises")) |value| {
        if (value != .list) return error.InvalidCtValueShape;
        var error_types = DecodedTypeExprList.init(alloc);
        defer error_types.deinit();
        for (value.list.elems) |error_type| {
            try error_types.append(try ctValueToTypeExprBudgeted(alloc, interner, error_type, budget));
        }
        decoded.raises = try error_types.takeOwnedSlice();
    }
    return decoded;
}

/// The clause of a closure with the arguments `parts`, which stands where the
/// closure does.
fn ctValueToClosureClauseBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    parts: []const CtValue,
    closure_meta: ast.NodeMeta,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.FunctionClause {
    if (parts[1] != .list) return error.InvalidCtValueShape;
    var params = DecodedParamList.init(alloc);
    defer params.deinit();
    for (parts[1].list.elems) |param| {
        try params.append(try ctValueToParamBudgeted(alloc, interner, param, closure_meta, budget));
    }
    var options: DecodedClauseOptions = if (parts.len > 4)
        try ctValueToClauseOptionsBudgeted(alloc, interner, parts[4], budget)
    else
        .{};
    errdefer options.deinit(alloc);
    // The body and the return type of a closure have places of their own.
    if (options.body != null or options.return_type != null) return error.InvalidCtValueShape;
    if (parts[2] != .nil) options.body = try ctValueToStmtsBudgeted(alloc, interner, parts[2], budget);
    if (parts.len > 3 and parts[3] != .nil) options.return_type = try ctValueToTypeExprBudgeted(alloc, interner, parts[3], budget);
    const meta = try cloneDecodedMeta(alloc, closure_meta);
    errdefer deinitDecodedMeta(alloc, meta);
    return options.clause(meta, try params.takeOwnedSlice());
}

/// Convert `{:fn, meta, [clauses...]}` or `{:macro, meta, [clauses...]}` back to
/// the declaration, see `functionDeclToCtValue`.
fn ctValueToFunctionDeclBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!*const ast.FunctionDecl {
    const meta_value = value.tuple.elems[1];
    const encoded_clauses = value.tuple.elems[2];
    if (encoded_clauses != .list or encoded_clauses.list.elems.len == 0) return error.InvalidCtValueShape;

    var clauses = DecodedFunctionClauseList.init(alloc);
    defer clauses.deinit();
    var name: ?ast.StringId = null;
    var name_expr: ?*const ast.Expr = null;
    errdefer if (name_expr) |expr| deinitDecodedExpr(alloc, expr);
    for (encoded_clauses.list.elems) |encoded_clause| {
        const parts = nodeArguments(encoded_clause, "->", 2) orelse return error.InvalidCtValueShape;
        const head = parts[0];
        if (head != .tuple or head.tuple.elems.len != 3) return error.InvalidCtValueShape;

        // The head's form atom is the function name. When the function was
        // written as `pub fn unquote(name)(...) {}`, the form is by now a bare
        // atom, the resolved name, or a wrapped string literal
        // `{"foo", _, nil}` when the unquoted value was a string. It is still
        // the `unquote` itself only inside a quote that nobody has expanded.
        const clause_name = if (try extractIdentifierNameBudgeted(head.tuple.elems[0], budget)) |text|
            try interner.intern(text)
        else if (budget.quote_depth > 0 and nodeArguments(head.tuple.elems[0], "unquote", 1) != null) blk: {
            if (name_expr == null) name_expr = try ctValueToExprBudgeted(alloc, interner, head.tuple.elems[0], budget);
            break :blk try interner.intern(ast.unquoted_name_placeholder);
        } else return error.InvalidCtValueShape;
        if (name != null and name.? != clause_name) return error.InvalidCtValueShape;
        name = clause_name;

        var params = DecodedParamList.init(alloc);
        defer params.deinit();
        if (head.tuple.elems[2] == .list) {
            for (head.tuple.elems[2].list.elems) |param| {
                try params.append(try ctValueToParamBudgeted(alloc, interner, param, null, budget));
            }
        }
        const options = try ctValueToClauseOptionsBudgeted(alloc, interner, parts[1], budget);
        const clause = blk: {
            errdefer options.deinit(alloc);
            const meta = try keywordListToMetaBudgeted(alloc, encoded_clause.tuple.elems[1], budget);
            errdefer deinitDecodedMeta(alloc, meta);
            break :blk options.clause(meta, try params.takeOwnedSlice());
        };
        try clauses.append(clause);
    }

    const visibility = keywordValue(meta_value, "visibility") orelse CtValue.nil;
    const is_public = visibility == .atom and std.mem.eql(u8, visibility.atom, "pub");
    const meta = try keywordListToMetaBudgeted(alloc, meta_value, budget);
    errdefer deinitDecodedMeta(alloc, meta);
    const decl = try alloc.create(ast.FunctionDecl);
    errdefer alloc.destroy(decl);
    const clause_slice = try clauses.takeOwnedSlice();
    decl.* = .{
        .meta = meta,
        .name = name.?,
        .name_expr = name_expr,
        .clauses = clause_slice,
        .visibility = if (is_public) .public else .private,
    };
    return decl;
}

/// Convert a single CtValue element to an ast.Stmt, recognizing assignment
/// forms {:=, meta, [target, value]}, declarations, imports and attributes,
/// and reconstructing them as the statements they are. All other forms become
/// `.expr` statements.
///
/// Quote bodies MUST decode through here rather than through
/// `ctValueToExpr`: a statement position can hold binding forms that
/// have no expression spelling, and decoding one as an expression
/// would drop the binder.
pub fn ctValueToStmt(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
) CtValueDecodeError!ast.Stmt {
    var budget = CtValueDecodeBudget.default();
    return ctValueToStmtBudgeted(alloc, interner, value, &budget);
}

fn ctValueToStmtBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.Stmt {
    try budget.enter();
    defer budget.leave();

    if (value == .tuple and value.tuple.elems.len == 3) {
        const form = value.tuple.elems[0];
        const args_val = value.tuple.elems[2];
        if (form == .atom and std.mem.eql(u8, form.atom, "=")) {
            if (args_val == .list and args_val.list.elems.len == 2) {
                const pattern = try ctValueToPatternBudgeted(alloc, interner, args_val.list.elems[0], budget);
                errdefer deinitDecodedPattern(alloc, pattern);
                const value_expr = try ctValueToExprBudgeted(alloc, interner, args_val.list.elems[1], budget);
                errdefer deinitDecodedExpr(alloc, value_expr);
                const node_meta = try keywordListToMetaBudgeted(alloc, value.tuple.elems[1], budget);
                errdefer deinitDecodedMeta(alloc, node_meta);
                const assignment = try alloc.create(ast.Assignment);
                assignment.* = .{
                    .meta = node_meta,
                    .pattern = pattern,
                    .value = value_expr,
                };
                return .{ .assignment = assignment };
            }
        }
        if (form == .atom) {
            if (std.mem.eql(u8, form.atom, "fn") and isDeclarationOfFunction(args_val)) {
                return .{ .function_decl = try ctValueToFunctionDeclBudgeted(alloc, interner, value, budget) };
            }
            if (std.mem.eql(u8, form.atom, "macro")) {
                return .{ .macro_decl = try ctValueToFunctionDeclBudgeted(alloc, interner, value, budget) };
            }
            if (std.mem.eql(u8, form.atom, "import")) {
                return .{ .import_decl = try ctValueToImportDeclBudgeted(alloc, interner, value, budget) };
            }
            // A name alone, `@name`, reads the attribute.
            if (std.mem.eql(u8, form.atom, "@") and args_val == .list and args_val.list.elems.len >= 2) {
                return .{ .attribute = try ctValueToAttributeDeclBudgeted(alloc, interner, value, budget) };
            }
        }
    }
    // Default: treat as expression statement
    return .{ .expr = try ctValueToExprBudgeted(alloc, interner, value, budget) };
}

fn ctFieldName(value: CtValue) ?[]const u8 {
    return switch (value) {
        .atom => |raw| if (raw.len > 0 and raw[0] == ':') raw[1..] else raw,
        .string => |name| name,
        else => null,
    };
}

/// True when an encoded slot means "nothing here": either the bare
/// `.nil` a hand-assembled encode stores, or the WRAPPED nil literal
/// (`{nil, [], nil}`) a macro-evaluated `nil` argument arrives as
/// (e.g. through `make_call`). Decoders that treat a slot as optional
/// must accept both spellings.
fn isNilCtSlot(value: CtValue) bool {
    if (value == .nil) return true;
    return value == .tuple and value.tuple.elems.len == 3 and
        value.tuple.elems[0] == .nil and value.tuple.elems[2] == .nil;
}

/// Convert a CtValue to a statement list (for do/else blocks).
fn ctValueToStmts(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
) CtValueDecodeError![]const ast.Stmt {
    var budget = CtValueDecodeBudget.default();
    return ctValueToStmtsBudgeted(alloc, interner, value, &budget);
}

fn ctValueToStmtsBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError![]const ast.Stmt {
    try budget.enter();
    defer budget.leave();

    // If it's a __block__, unwrap the children
    if (value == .tuple and value.tuple.elems.len == 3) {
        if (value.tuple.elems[0] == .atom and std.mem.eql(u8, value.tuple.elems[0].atom, "__block__")) {
            if (value.tuple.elems[2] == .list) {
                var stmts = DecodedStmtList.init(alloc);
                defer stmts.deinit();
                for (value.tuple.elems[2].list.elems) |elem| {
                    try stmts.append(try ctValueToStmtBudgeted(alloc, interner, elem, budget));
                }
                return stmts.takeOwnedSlice();
            }
        }
    }
    // Single expression — may still be an assignment form
    const stmts = try alloc.alloc(ast.Stmt, 1);
    errdefer freeDecodedSlice(alloc, stmts);
    stmts[0] = try ctValueToStmtBudgeted(alloc, interner, value, budget);
    return stmts;
}

/// Convert a CtValue arrow clause back to a CaseClause.
fn ctValueToCaseClause(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
) CtValueDecodeError!ast.CaseClause {
    var budget = CtValueDecodeBudget.default();
    return ctValueToCaseClauseBudgeted(alloc, interner, value, .{ .span = .{ .start = 0, .end = 0 } }, &budget);
}

/// The arms of the expression at `outer_meta`, see `caseClausesToCtValue`.
fn ctValueToCaseClausesBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    outer_meta: ast.NodeMeta,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError![]const ast.CaseClause {
    if (value != .list) return error.InvalidCtValueShape;
    var clauses = DecodedCaseClauseList.init(alloc);
    defer clauses.deinit();
    for (value.list.elems) |arm| {
        try clauses.append(try ctValueToCaseClauseBudgeted(alloc, interner, arm, outer_meta, budget));
    }
    return clauses.takeOwnedSlice();
}

fn ctValueToCaseClauseBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    outer_meta: ast.NodeMeta,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.CaseClause {
    try budget.enter();
    defer budget.leave();

    const arm = try EncodedArm.from(value);
    const guarded = nodeArguments(arm.head, "when", 2);
    const meta = try decodedInnerMetaBudgeted(alloc, arm.meta, outer_meta, budget);
    errdefer deinitDecodedMeta(alloc, meta);
    const matched = try ctValueToTypedPatternBudgeted(alloc, interner, if (guarded) |parts| parts[0] else arm.head, budget);
    errdefer matched.deinit(alloc);
    const guard = if (guarded) |parts| try ctValueToExprBudgeted(alloc, interner, parts[1], budget) else null;
    errdefer if (guard) |guard_expr| deinitDecodedExpr(alloc, guard_expr);
    const body = try ctValueToStmtsBudgeted(alloc, interner, arm.body, budget);
    return .{
        .meta = meta,
        .pattern = matched.pattern,
        .type_annotation = matched.type_annotation,
        .guard = guard,
        .body = body,
    };
}

/// Convert a CtValue to an ast.Pattern.
fn ctValueToPattern(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
) CtValueDecodeError!*const ast.Pattern {
    var budget = CtValueDecodeBudget.default();
    return ctValueToPatternBudgeted(alloc, interner, value, &budget);
}

fn ctValueToPatternBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!*const ast.Pattern {
    try budget.enter();
    defer budget.leave();

    // Bare CtValues carry no encoded metadata — only tuple-shaped values have
    // a meta keyword list — so the bare arms below decode with an empty span.
    const bare_meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };

    if (value == .tuple and value.tuple.elems.len == 3) {
        const form = value.tuple.elems[0];
        if (form == .atom and isPrivateAstDataForm(form.atom)) {
            return error.InvalidCtValueShape;
        }

        // `$ast_data_kind` is authoritative only for the owning `<<>>` form.
        // Generic macro metadata forwarding must not contaminate ordinary nodes.
        const decoded_metadata = try keywordListToMetaAndAstDataKindBudgeted(
            alloc,
            value.tuple.elems[1],
            budget,
        );
        const meta = decoded_metadata.node_meta;
        errdefer deinitDecodedMeta(alloc, meta);
        const pat_args = value.tuple.elems[2];
        if (form == .atom and std.mem.eql(u8, form.atom, "<<>>") and
            pat_args != .list)
        {
            return error.InvalidCtValueShape;
        }

        // Wildcard: {:_, meta, nil}
        if (form == .atom and std.mem.eql(u8, form.atom, "_") and pat_args == .nil) {
            const pat = try alloc.create(ast.Pattern);
            pat.* = .{ .wildcard = .{ .meta = meta } };
            return pat;
        }

        // Literal patterns
        if (pat_args == .nil) {
            switch (form) {
                .int => |v| {
                    const pat = try alloc.create(ast.Pattern);
                    pat.* = .{ .literal = .{ .int = .{ .meta = meta, .value = v } } };
                    return pat;
                },
                .float => |v| {
                    const pat = try alloc.create(ast.Pattern);
                    pat.* = .{ .literal = .{ .float = .{ .meta = meta, .value = v } } };
                    return pat;
                },
                .string => |v| {
                    const string_id = try interner.intern(v);
                    const pat = try alloc.create(ast.Pattern);
                    pat.* = .{ .literal = .{ .string = .{ .meta = meta, .value = string_id } } };
                    return pat;
                },
                .bool_val => |v| {
                    const pat = try alloc.create(ast.Pattern);
                    pat.* = .{ .literal = .{ .bool_lit = .{ .meta = meta, .value = v } } };
                    return pat;
                },
                .nil => {
                    const pat = try alloc.create(ast.Pattern);
                    pat.* = .{ .literal = .{ .nil = .{ .meta = meta } } };
                    return pat;
                },
                .atom => |name| {
                    // A ":"-prefixed name is an atom LITERAL pattern (the
                    // lossless encoding, mirroring atom-literal exprs).
                    if (name.len > 0 and name[0] == ':') {
                        const atom_id = try interner.intern(name[1..]);
                        const pat = try alloc.create(ast.Pattern);
                        pat.* = .{ .literal = .{ .atom = .{ .meta = meta, .value = atom_id } } };
                        return pat;
                    }
                    if (isSourceValueIdentifierSpelling(name)) {
                        const name_id = try interner.intern(name);
                        const pat = try alloc.create(ast.Pattern);
                        pat.* = .{ .bind = .{ .meta = meta, .name = name_id } };
                        return pat;
                    }
                    if (name.len > 0 and
                        (name[0] == '_' or std.ascii.isLower(name[0])))
                    {
                        return error.InvalidCtValueShape;
                    }
                    const atom_id = try interner.intern(name);
                    const pat = try alloc.create(ast.Pattern);
                    pat.* = .{ .literal = .{ .atom = .{ .meta = meta, .value = atom_id } } };
                    return pat;
                },
                else => {},
            }
        }

        // Pin: {:^, meta, [name]}
        if (form == .atom and std.mem.eql(u8, form.atom, "^")) {
            if (pat_args == .list and pat_args.list.elems.len == 1 and
                pat_args.list.elems[0] == .atom)
            {
                const encoded_name = pat_args.list.elems[0].atom;
                if (!isSourceValueIdentifierSpelling(encoded_name)) {
                    return error.InvalidCtValueShape;
                }
                const pin_name = try interner.intern(encoded_name);
                const pat = try alloc.create(ast.Pattern);
                pat.* = .{ .pin = .{ .meta = meta, .name = pin_name } };
                return pat;
            }
        }

        // List cons: {:|, meta, [heads_list, tail]}
        if (form == .atom and std.mem.eql(u8, form.atom, "|")) {
            if (pat_args == .list and pat_args.list.elems.len == 2) {
                var heads = DecodedPatternList.init(alloc);
                defer heads.deinit();
                if (pat_args.list.elems[0] == .list) {
                    for (pat_args.list.elems[0].list.elems) |h| {
                        try heads.append(try ctValueToPatternBudgeted(alloc, interner, h, budget));
                    }
                }
                const tail = try ctValueToPatternBudgeted(alloc, interner, pat_args.list.elems[1], budget);
                errdefer deinitDecodedPattern(alloc, tail);
                const pat = try alloc.create(ast.Pattern);
                errdefer alloc.destroy(pat);
                const head_slice = try heads.takeOwnedSlice();
                pat.* = .{ .list_cons = .{ .meta = meta, .heads = head_slice, .tail = tail } };
                return pat;
            }
        }

        // Binary pattern: {:<<>>, meta,
        // [$binary_payload, $binary_segment...]}. The private outer
        // discriminator owns the pattern category; segment value roles remain
        // context-neutral so equivalent expression values can match.
        if (form == .atom and std.mem.eql(u8, form.atom, "<<>>")) {
            if (pat_args != .list or
                decoded_metadata.ast_data_kind_invalid)
            {
                return error.InvalidCtValueShape;
            }
            const ast_data_kind = decoded_metadata.ast_data_kind orelse
                return error.InvalidCtValueShape;
            if (ast_data_kind != .binary_pattern or
                pat_args.list.elems.len == 0)
            {
                return error.InvalidCtValueShape;
            }
            try budget.consumeNode();
            if (!isEncodedBinaryPayloadMarker(pat_args.list.elems[0])) {
                return error.InvalidCtValueShape;
            }

            var segments = DecodedBinarySegmentList.init(alloc);
            defer segments.deinit();
            for (pat_args.list.elems[1..]) |segment| {
                try segments.append(try decodedBinarySegmentBudgeted(
                    alloc,
                    interner,
                    segment,
                    .pattern,
                    budget,
                ));
            }
            const pat = try alloc.create(ast.Pattern);
            errdefer alloc.destroy(pat);
            const segment_slice = try segments.takeOwnedSlice();
            pat.* = .{ .binary = .{
                .meta = meta,
                .segments = segment_slice,
            } };
            return pat;
        }

        // Tagged-union variant pattern: {:variant, meta, [aliases, payload_or_nil]}.
        // Mirrors the `.tagged_union_variant` encoder in `patternToCtValue`:
        // the qualifier is an `__aliases__` segment list (`[Option, Some]`)
        // and the payload is either a nested destructuring pattern or `nil`
        // for a nullary variant (`Option.None`). Reconstructing this is what
        // keeps a `case` arm like `Option.Some(v) -> v` binding `v` after a
        // quote/unquote round-trip (Zest `test`/`describe` bodies); without
        // it the pattern collapsed to a bare wildcard and dropped the binding.
        if (form == .atom and std.mem.eql(u8, form.atom, "variant")) {
            if (pat_args == .list and pat_args.list.elems.len == 2) {
                const aliases_ct = pat_args.list.elems[0];
                const payload_ct = pat_args.list.elems[1];

                const qualifier = try ctValueToStructName(alloc, interner, aliases_ct, meta.span);
                errdefer deinitDecodedStructName(alloc, qualifier);
                const type_args = try structRefTypeArgsFromMetaBudgeted(alloc, interner, aliases_ct.tuple.elems[1], budget);
                errdefer deinitDecodedTypeExprSlice(alloc, type_args);
                const payload: ?*const ast.Pattern = if (payload_ct == .nil)
                    null
                else
                    try ctValueToPatternBudgeted(alloc, interner, payload_ct, budget);
                errdefer if (payload) |payload_pattern| deinitDecodedPattern(alloc, payload_pattern);

                const pat = try alloc.create(ast.Pattern);
                pat.* = .{ .tagged_union_variant = .{
                    .meta = meta,
                    .qualifier = qualifier,
                    .type_args = type_args,
                    .payload = payload,
                } };
                return pat;
            }
        }

        // Struct pattern: {:%, meta, [aliases, {:%{}, [], [fields...]}]}
        if (form == .atom and std.mem.eql(u8, form.atom, "%")) {
            if (pat_args == .list and pat_args.list.elems.len == 2) {
                const aliases_ct = pat_args.list.elems[0];
                const map_ct = pat_args.list.elems[1];
                const struct_name = try ctValueToStructName(alloc, interner, aliases_ct, meta.span);
                errdefer deinitDecodedStructName(alloc, struct_name);
                // Extract fields
                var fields = DecodedStructPatternFieldList.init(alloc);
                defer fields.deinit();
                if (map_ct == .tuple and map_ct.tuple.elems.len == 3 and map_ct.tuple.elems[2] == .list) {
                    for (map_ct.tuple.elems[2].list.elems) |pair| {
                        if (pair == .tuple and pair.tuple.elems.len == 2 and pair.tuple.elems[0] == .atom) {
                            try fields.append(try decodedStructPatternFieldBudgeted(alloc, interner, pair.tuple.elems[0], pair.tuple.elems[1], budget));
                        }
                    }
                }
                const pat = try alloc.create(ast.Pattern);
                errdefer alloc.destroy(pat);
                const field_slice = try fields.takeOwnedSlice();
                pat.* = .{ .struct_pattern = .{
                    .meta = meta,
                    .struct_name = struct_name,
                    .fields = field_slice,
                } };
                return pat;
            }
        }

        // Map pattern: {:%{}, meta, [field_pairs...]}
        if (form == .atom and std.mem.eql(u8, form.atom, "%{}")) {
            if (pat_args == .list) {
                var fields = DecodedMapPatternFieldList.init(alloc);
                defer fields.deinit();
                for (pat_args.list.elems) |pair| {
                    if (pair == .tuple and pair.tuple.elems.len == 2) {
                        try fields.append(try decodedMapPatternFieldBudgeted(alloc, interner, pair.tuple.elems[0], pair.tuple.elems[1], budget));
                    }
                }
                const pat = try alloc.create(ast.Pattern);
                errdefer alloc.destroy(pat);
                const field_slice = try fields.takeOwnedSlice();
                pat.* = .{ .map = .{ .meta = meta, .fields = field_slice } };
                return pat;
            }
        }

        // Tuple pattern: {:{}, meta, [elems...]}
        if (form == .atom and std.mem.eql(u8, form.atom, "{}")) {
            if (pat_args == .list) {
                var elems = DecodedPatternList.init(alloc);
                defer elems.deinit();
                for (pat_args.list.elems) |elem| {
                    try elems.append(try ctValueToPatternBudgeted(alloc, interner, elem, budget));
                }
                const pat = try alloc.create(ast.Pattern);
                errdefer alloc.destroy(pat);
                const element_slice = try elems.takeOwnedSlice();
                pat.* = .{ .tuple = .{ .meta = meta, .elements = element_slice } };
                return pat;
            }
        }

        // A tuple is never a bare list, so falling out of this block would
        // reach the same refusal below — but past the errdefer that releases
        // the decoded scope set.
        return error.InvalidCtValueShape;
    }

    // Bare list → list pattern
    if (value == .list) {
        var elems = DecodedPatternList.init(alloc);
        defer elems.deinit();
        for (value.list.elems) |elem| {
            try elems.append(try ctValueToPatternBudgeted(alloc, interner, elem, budget));
        }
        const pat = try alloc.create(ast.Pattern);
        errdefer alloc.destroy(pat);
        const element_slice = try elems.takeOwnedSlice();
        pat.* = .{ .list = .{ .meta = bare_meta, .elements = element_slice } };
        return pat;
    }

    return error.InvalidCtValueShape;
}

const DecodedCtValueMetadata = struct {
    node_meta: ast.NodeMeta,
    ast_data_kind: ?CtValueAstDataKind,
    ast_data_kind_invalid: bool,
};

const PreflightCtValueMetadata = struct {
    encoded_pairs: []const CtValue,
    start: u32,
    end: u32,
    line: u32,
    col: u32,
    source_id: ?u32,
    ast_data_kind: ?CtValueAstDataKind,
    ast_data_kind_invalid: bool,
    encoded_scope_count: usize,
};

/// Extract metadata from a keyword list CtValue.
fn keywordListToMeta(alloc: Allocator, value: CtValue) CtValueDecodeError!ast.NodeMeta {
    var budget = CtValueDecodeBudget.default();
    return keywordListToMetaBudgeted(alloc, value, &budget);
}

fn keywordListToMetaBudgeted(
    alloc: Allocator,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.NodeMeta {
    const decoded = try keywordListToMetaAndAstDataKindBudgeted(
        alloc,
        value,
        budget,
    );
    return decoded.node_meta;
}

fn keywordListToMetaAndAstDataKindBudgeted(
    alloc: Allocator,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!DecodedCtValueMetadata {
    const preflight = try preflightCtValueMetadataBudgeted(value, budget);
    return materializeCtValueMetadata(alloc, preflight);
}

fn preflightCtValueMetadataBudgeted(
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!PreflightCtValueMetadata {
    try budget.enter();
    defer budget.leave();

    if (value != .list) return error.InvalidCtValueShape;

    var start: u32 = 0;
    var end: u32 = 0;
    var line: u32 = 0;
    var col: u32 = 0;
    var source_id: ?u32 = null;
    var ast_data_kind: ?CtValueAstDataKind = null;
    var saw_ast_data_kind = false;
    var ast_data_kind_invalid = false;
    var encoded_scope_count: usize = 0;

    // Reserve the complete top-level shape before inspecting any pair. Nested
    // scope-list shapes are reserved before their elements are inspected. A
    // structure outside the aggregate budget therefore fails before a late
    // malformed value can force work beyond that budget.
    try budget.consumeNodes(value.list.elems.len);
    for (value.list.elems) |pair| {
        if (pair != .tuple or pair.tuple.elems.len != 2 or
            pair.tuple.elems[0] != .atom)
        {
            continue;
        }

        const key = pair.tuple.elems[0].atom;
        const encoded_value = pair.tuple.elems[1];
        if (std.mem.eql(u8, key, "start") and encoded_value == .int) {
            start = try checkedCtInt(u32, encoded_value.int);
        } else if (std.mem.eql(u8, key, "end") and encoded_value == .int) {
            end = try checkedCtInt(u32, encoded_value.int);
        } else if (std.mem.eql(u8, key, "line") and encoded_value == .int) {
            line = try checkedCtInt(u32, encoded_value.int);
        } else if (std.mem.eql(u8, key, "col") and encoded_value == .int) {
            col = try checkedCtInt(u32, encoded_value.int);
        } else if (std.mem.eql(u8, key, "source_id") and
            encoded_value == .int)
        {
            source_id = try checkedCtInt(u32, encoded_value.int);
        } else if (std.mem.eql(u8, key, "scopes")) {
            if (encoded_value != .list) {
                return error.InvalidCtValueShape;
            }

            const encoded_scopes = encoded_value.list.elems;
            try budget.consumeNode();
            try budget.consumeNodes(encoded_scopes.len);
            for (encoded_scopes) |scope_value| {
                if (scope_value != .int) {
                    return error.InvalidCtValueShape;
                }
                _ = try checkedCtInt(
                    scope_mod.ScopeId,
                    scope_value.int,
                );
            }
            encoded_scope_count = std.math.add(
                usize,
                encoded_scope_count,
                encoded_scopes.len,
            ) catch return error.StructuralBudgetExceeded;
        } else if (std.mem.eql(u8, key, AST_DATA_KIND_META_KEY)) {
            if (saw_ast_data_kind) {
                ast_data_kind_invalid = true;
                continue;
            }
            saw_ast_data_kind = true;
            if (encoded_value != .atom) {
                ast_data_kind_invalid = true;
                continue;
            }
            ast_data_kind = std.meta.stringToEnum(
                CtValueAstDataKind,
                encoded_value.atom,
            );
            if (ast_data_kind == null) {
                ast_data_kind_invalid = true;
            }
        }
    }

    return .{
        .encoded_pairs = value.list.elems,
        .start = start,
        .end = end,
        .line = line,
        .col = col,
        .source_id = source_id,
        .ast_data_kind = ast_data_kind,
        .ast_data_kind_invalid = ast_data_kind_invalid,
        .encoded_scope_count = encoded_scope_count,
    };
}

fn materializeCtValueMetadata(
    alloc: Allocator,
    preflight: PreflightCtValueMetadata,
) Allocator.Error!DecodedCtValueMetadata {
    var unsorted_scopes: std.ArrayListUnmanaged(scope_mod.ScopeId) = .empty;
    defer unsorted_scopes.deinit(alloc);
    try unsorted_scopes.ensureTotalCapacityPrecise(
        alloc,
        preflight.encoded_scope_count,
    );
    for (preflight.encoded_pairs) |pair| {
        if (pair != .tuple or pair.tuple.elems.len != 2 or
            pair.tuple.elems[0] != .atom or
            !std.mem.eql(u8, pair.tuple.elems[0].atom, "scopes"))
        {
            continue;
        }
        for (pair.tuple.elems[1].list.elems) |scope_value| {
            const scope_id = std.math.cast(
                scope_mod.ScopeId,
                scope_value.int,
            ) orelse unreachable;
            unsorted_scopes.appendAssumeCapacity(scope_id);
        }
    }

    return .{
        .node_meta = .{
            .span = .{
                .start = preflight.start,
                .end = preflight.end,
                .line = preflight.line,
                .col = preflight.col,
                .source_id = preflight.source_id,
            },
            .scopes = scope_mod.ScopeSet.fromOwnedUnsorted(
                &unsorted_scopes,
            ),
        },
        .ast_data_kind = preflight.ast_data_kind,
        .ast_data_kind_invalid = preflight.ast_data_kind_invalid,
    };
}

// ============================================================
// Hygiene scope walker
//
// Identifiers in a CtValue tree are 3-tuples `{atom_name, meta_kw_list, nil}`
// where `atom_name.atom` is a bare identifier — *not* prefixed with `:`
// (atoms with `:` prefix are atom literals, not identifiers; see
// `exprToCtValue` for atom_literal which wraps the name with a `:` prefix).
//
// The walkers in this section traverse a CtValue tree and rewrite the
// `meta.scopes` field on every identifier 3-tuple they encounter,
// returning a structurally fresh tree. Used by the macro engine at
// expansion boundaries to implement Flatt-2016 hygiene:
//   - addScopeToIdentifiers: extends the scope set on all identifiers
//     so user-supplied AST entering the macro carries a use_scope, and
//     template AST gets an intro_scope.
//   - flipScopeOnIdentifiers: XORs a scope on every identifier; used
//     after substitution to remove the use_scope from user-supplied
//     identifiers (which had it added on entry) while introducing it
//     on template identifiers (which didn't).
//
// The implementation decodes the meta keyword list into NodeMeta,
// mutates `scopes`, and re-encodes via `metaToList`. This is the
// most-obviously-correct path: it goes through the same encoding the
// macro engine uses elsewhere, so any future field added to NodeMeta
// is automatically preserved.
// ============================================================

/// Operation applied to an identifier's scope set during a walk.
const ScopeOp = enum { add, flip };

/// Apply `op(scope_id)` to the `meta.scopes` of every variable reference in
/// `value` — identifier-shaped 3-tuples and pin forms — returning a fresh
/// CtValue tree. Every other 3-tuple (calls, operator forms, declarations,
/// blocks, etc.) keeps its meta unchanged but is recursively descended into.
pub fn addScopeToIdentifiers(
    alloc: Allocator,
    store: *AllocationStore,
    value: CtValue,
    scope_id: scope_mod.ScopeId,
) CtValueDecodeError!CtValue {
    return transformIdentifierScopes(alloc, store, value, scope_id, .add);
}

/// Same as `addScopeToIdentifiers` but XORs the scope (Flatt's "flip"
/// operation). On references that already carry the scope, this
/// removes it; on references that don't, it adds it.
pub fn flipScopeOnIdentifiers(
    alloc: Allocator,
    store: *AllocationStore,
    value: CtValue,
    scope_id: scope_mod.ScopeId,
) CtValueDecodeError!CtValue {
    return transformIdentifierScopes(alloc, store, value, scope_id, .flip);
}

fn transformIdentifierScopes(
    alloc: Allocator,
    store: *AllocationStore,
    value: CtValue,
    scope_id: scope_mod.ScopeId,
    op: ScopeOp,
) CtValueDecodeError!CtValue {
    return transformIdentifierScopesWithBudget(
        alloc,
        store,
        value,
        scope_id,
        op,
        IDENTIFIER_SCOPE_TRANSFORM_STEP_BUDGET,
    );
}

fn transformIdentifierScopesWithBudget(
    alloc: Allocator,
    store: *AllocationStore,
    value: CtValue,
    scope_id: scope_mod.ScopeId,
    op: ScopeOp,
    max_steps: usize,
) CtValueDecodeError!CtValue {
    var budget = CtValueDecodeBudget.init(
        CTVALUE_DECODE_MAX_DEPTH,
        max_steps,
    );
    var frames: SmallInlineStack(IdentifierScopeTransformFrame, IDENTIFIER_SCOPE_TRANSFORM_INLINE_STACK_CAPACITY) = .{};
    defer frames.deinit(alloc);
    var results: SmallInlineStack(CtValue, IDENTIFIER_SCOPE_TRANSFORM_INLINE_STACK_CAPACITY) = .{};
    defer results.deinit(alloc);
    var created_values: std.ArrayListUnmanaged(CtValue) = .empty;
    defer created_values.deinit(alloc);
    errdefer deinitTemporaryCtValueSlice(alloc, store, created_values.items);
    var source_identifier_validation_cache: SourceIdentifierSpellingValidationCache = .empty;
    defer source_identifier_validation_cache.deinit(alloc);

    try budget.consumeNode();
    try frames.append(alloc, .{ .visit = value });
    while (frames.len() != 0) {
        switch (frames.pop()) {
            .visit => |current| {
                if (current == .tuple and current.tuple.elems.len == 3) {
                    if (try transformIdentifierTupleOnly(
                        alloc,
                        store,
                        current.tuple,
                        scope_id,
                        op,
                        &budget,
                        &source_identifier_validation_cache,
                    )) |transformed| {
                        try appendTemporaryCtValue(alloc, store, &created_values, transformed);
                        try results.append(alloc, transformed);
                        continue;
                    }

                    // Non-identifier 3-tuple: keep meta as-is and transform form/args.
                    // Meta keyword lists contain scalar source/hygiene data, not AST identifiers.
                    //
                    // A pin is the exception. `^x` is a variable reference, so its
                    // scope set has to travel with the macro's introduction scope
                    // exactly like a bare identifier's or it can never resolve to a
                    // macro-introduced binding. It cannot take the identifier path
                    // above because it carries the pinned name in its args, which
                    // still have to be descended into.
                    try budget.consumeNodes(2);
                    var meta_value = current.tuple.elems[1];
                    if (isPinTuple(current.tuple)) {
                        meta_value = try transformMetaScopes(
                            alloc,
                            store,
                            meta_value,
                            scope_id,
                            op,
                            &budget,
                        );
                        try appendTemporaryCtValue(alloc, store, &created_values, meta_value);
                    }

                    try frames.append(alloc, .{ .finish_tuple3 = meta_value });
                    try frames.append(alloc, .{ .visit = current.tuple.elems[2] });
                    try frames.append(alloc, .{ .visit = current.tuple.elems[0] });
                    continue;
                }

                if (current == .tuple and current.tuple.elems.len == 2) {
                    try budget.consumeNode();
                    try frames.append(alloc, .{ .finish_tuple2 = current.tuple });
                    try frames.append(alloc, .{ .visit = current.tuple.elems[1] });
                    continue;
                }

                if (current == .list) {
                    try budget.consumeNodes(current.list.elems.len);
                    try frames.append(alloc, .{ .finish_list = current.list });
                    var index = current.list.elems.len;
                    while (index > 0) {
                        index -= 1;
                        try frames.append(alloc, .{ .visit = current.list.elems[index] });
                    }
                    continue;
                }

                try results.append(alloc, current);
            },
            .finish_tuple3 => |meta_value| {
                const new_args = results.pop();
                const new_form = results.pop();
                const new_elems = try alloc.alloc(CtValue, 3);
                var new_elems_transferred = false;
                errdefer if (!new_elems_transferred and new_elems.len > 0) alloc.free(new_elems);
                new_elems[0] = new_form;
                new_elems[1] = meta_value;
                new_elems[2] = new_args;
                const id = try store.alloc(alloc, .tuple, null);
                const transformed = CtValue{ .tuple = .{ .alloc_id = id, .elems = new_elems } };
                new_elems_transferred = true;
                try appendTemporaryCtValue(alloc, store, &created_values, transformed);
                try results.append(alloc, transformed);
            },
            .finish_tuple2 => |tuple| {
                const new_value = results.pop();
                const new_elems = try alloc.alloc(CtValue, 2);
                var new_elems_transferred = false;
                errdefer if (!new_elems_transferred and new_elems.len > 0) alloc.free(new_elems);
                new_elems[0] = tuple.elems[0];
                new_elems[1] = new_value;
                const id = try store.alloc(alloc, .tuple, null);
                const transformed = CtValue{ .tuple = .{ .alloc_id = id, .elems = new_elems } };
                new_elems_transferred = true;
                try appendTemporaryCtValue(alloc, store, &created_values, transformed);
                try results.append(alloc, transformed);
            },
            .finish_list => |list| {
                const new_elems = try alloc.alloc(CtValue, list.elems.len);
                var new_elems_transferred = false;
                errdefer if (!new_elems_transferred and new_elems.len > 0) alloc.free(new_elems);
                var index = list.elems.len;
                while (index > 0) {
                    index -= 1;
                    new_elems[index] = results.pop();
                }
                const id = try store.alloc(alloc, .list, null);
                const transformed = CtValue{ .list = .{ .alloc_id = id, .elems = new_elems } };
                new_elems_transferred = true;
                try appendTemporaryCtValue(alloc, store, &created_values, transformed);
                try results.append(alloc, transformed);
            },
        }
    }

    std.debug.assert(results.len() == 1);
    return results.pop();
}

/// True for a pin form `{:^, meta, [name]}`.
fn isPinTuple(tuple: CtValue.CtTupleValue) bool {
    const form = tuple.elems[0];
    return form == .atom and std.mem.eql(u8, form.atom, "^");
}

/// Apply `op(scope_id)` to the scope set encoded in a meta keyword list,
/// returning a fresh keyword list. Decoding to NodeMeta and re-encoding,
/// rather than editing the keyword list in place, keeps any future NodeMeta
/// field alive across the transform.
fn transformMetaScopes(
    alloc: Allocator,
    store: *AllocationStore,
    meta_value: CtValue,
    scope_id: scope_mod.ScopeId,
    op: ScopeOp,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!CtValue {
    var meta = try keywordListToMetaBudgeted(alloc, meta_value, budget);
    defer meta.scopes.deinit(alloc);
    switch (op) {
        .add => try meta.scopes.add(alloc, scope_id),
        .flip => try meta.scopes.flip(alloc, scope_id),
    }
    return metaToList(alloc, store, meta, null);
}

fn transformIdentifierTupleOnly(
    alloc: Allocator,
    store: *AllocationStore,
    tuple: CtValue.CtTupleValue,
    scope_id: scope_mod.ScopeId,
    op: ScopeOp,
    budget: *CtValueDecodeBudget,
    validation_cache: *SourceIdentifierSpellingValidationCache,
) CtValueDecodeError!?CtValue {
    // Identifier shape: 3-tuple `{atom_name, meta_kw_list, nil}` whose
    // complete form spelling lexes as one source identifier. Positive lexical
    // classification keeps private structural wrappers out of the hygiene
    // authority without hardcoding their names here.
    const form = tuple.elems[0];
    const args = tuple.elems[2];
    const is_identifier = form == .atom and
        args == .nil and
        try isSourceValueIdentifierSpellingCached(
            alloc,
            validation_cache,
            form.atom,
        );
    if (!is_identifier) return null;

    const new_meta = try transformMetaScopes(
        alloc,
        store,
        tuple.elems[1],
        scope_id,
        op,
        budget,
    );
    var new_meta_transferred = false;
    errdefer if (!new_meta_transferred) deinitTemporaryCtValue(alloc, store, new_meta);
    const new_elems = try alloc.alloc(CtValue, 3);
    var new_elems_transferred = false;
    errdefer if (!new_elems_transferred and new_elems.len > 0) alloc.free(new_elems);
    new_elems[0] = form;
    new_elems[1] = new_meta;
    new_elems[2] = args;
    const id = try store.alloc(alloc, .tuple, null);
    new_meta_transferred = true;
    new_elems_transferred = true;
    return CtValue{ .tuple = .{ .alloc_id = id, .elems = new_elems } };
}

/// Map string to binary operator.
fn stringToBinop(name: []const u8) ?ast.BinaryOp.Op {
    if (std.mem.eql(u8, name, "+")) return .add;
    if (std.mem.eql(u8, name, "-")) return .sub;
    if (std.mem.eql(u8, name, "*")) return .mul;
    if (std.mem.eql(u8, name, "/")) return .div;
    if (std.mem.eql(u8, name, "rem")) return .rem_op;
    if (std.mem.eql(u8, name, "==")) return .equal;
    if (std.mem.eql(u8, name, "!=")) return .not_equal;
    if (std.mem.eql(u8, name, "<")) return .less;
    if (std.mem.eql(u8, name, ">")) return .greater;
    if (std.mem.eql(u8, name, "<=")) return .less_equal;
    if (std.mem.eql(u8, name, ">=")) return .greater_equal;
    if (std.mem.eql(u8, name, "&&")) return .and_op;
    if (std.mem.eql(u8, name, "||")) return .or_op;
    if (std.mem.eql(u8, name, "<>")) return .concat;
    if (std.mem.eql(u8, name, "in")) return .in_op;
    if (std.mem.eql(u8, name, "not in")) return .not_in_op;
    return null;
}

/// Map string to unary operator.
fn stringToUnop(name: []const u8) ?ast.UnaryOp.Op {
    // "-" is ambiguous (binary sub or unary negate) — only match with 1 arg
    if (std.mem.eql(u8, name, "-")) return .negate;
    if (std.mem.eql(u8, name, "not")) return .not_op;
    return null;
}

// ============================================================
// Declaration conversion: FunctionDecl, StructDecl → CtValue
// ============================================================

/// Convert a TypeExpr to CtValue.
/// Simple types become atoms: :i64, :String, :Bool
/// Compound types become tuples: {:list, [], [:String]}, {:tuple, [], [:i64, :String]}
pub fn typeExprToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    te: *const ast.TypeExpr,
) error{OutOfMemory}!CtValue {
    return switch (te.*) {
        .name => |n| {
            if (n.args.len == 0) {
                // Simple type: :i64, :String, :Bool
                return CtValue{ .atom = interner.get(n.name) };
            }
            // Generic type: {:TypeName, [], [args...]}
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            for (n.args) |arg| {
                try arg_vals.append(try typeExprToCtValue(alloc, interner, store, arg));
            }
            const args = try arg_vals.toCtList();
            return makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = interner.get(n.name) }, args);
        },
        .variable => |v| CtValue{ .atom = interner.get(v.name) },
        .tuple => |t| {
            var elem_vals = TemporaryCtValueList.init(alloc, store);
            defer elem_vals.deinit();
            for (t.elements) |elem| {
                try elem_vals.append(try typeExprToCtValue(alloc, interner, store, elem));
            }
            const args = try elem_vals.toCtList();
            return makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "tuple" }, args);
        },
        .list => |l| {
            const elem = try typeExprToCtValue(alloc, interner, store, l.element);
            const args = try makeListWithTemporaryChildren(alloc, store, &.{elem});
            return makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "list" }, args);
        },
        .map => |m| {
            var field_vals = TemporaryCtValueList.init(alloc, store);
            defer field_vals.deinit();
            for (m.fields) |field| {
                var field_owner = TemporaryCtValueOwner.init(alloc, store);
                defer field_owner.deinit();
                const key = try typeExprToCtValue(alloc, interner, store, field.key);
                try field_owner.adopt(key);
                const val = try typeExprToCtValue(alloc, interner, store, field.value);
                try field_owner.adopt(val);
                const pair = try makeTuple2(alloc, store, key, val);
                field_owner.release();
                try field_vals.append(pair);
            }
            const args = try field_vals.toCtList();
            return makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "map" }, args);
        },
        .function => |f| {
            var param_vals = TemporaryCtValueList.init(alloc, store);
            defer param_vals.deinit();
            for (f.params) |p| {
                try param_vals.append(try typeExprToCtValue(alloc, interner, store, p));
            }
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try param_vals.toCtList());
            try arg_vals.append(try typeExprToCtValue(alloc, interner, store, f.return_type));
            // The ownerships that the type names are keywords of the node, as
            // for a parameter: `param_ownerships: [:borrowed, nil]` when only
            // the first of two parameters has one, and `return_ownership`.
            var meta_pairs = TemporaryCtValueList.init(alloc, store);
            defer meta_pairs.deinit();
            if (std.mem.indexOfScalar(bool, f.param_ownerships_explicit, true) != null) {
                var ownership_vals = TemporaryCtValueList.init(alloc, store);
                defer ownership_vals.deinit();
                for (f.param_ownerships, f.param_ownerships_explicit) |ownership, explicit| {
                    try ownership_vals.append(if (explicit) .{ .atom = @tagName(ownership) } else .nil);
                }
                try meta_pairs.append(try makeKeywordPair(alloc, store, "param_ownerships", try ownership_vals.toCtList()));
            }
            if (f.return_ownership_explicit) {
                try meta_pairs.append(try makeKeywordPair(alloc, store, "return_ownership", .{ .atom = @tagName(f.return_ownership) }));
            }
            return makeTuple3WithMetaPairsAndArgs(alloc, store, .{ .atom = "fn_type" }, &meta_pairs, try arg_vals.toCtList());
        },
        .never => makeTuple3WithTemporaryChildren(alloc, store, .{ .atom = "Never" }, try emptyList(alloc, store), .nil),
        .paren => |p| typeExprToCtValue(alloc, interner, store, p.inner),
        // {:%, [], [name, {:%{}, [], [{:field, type}...]}]}, like the pattern
        .struct_type => |s| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try structNameToCtValue(alloc, interner, store, s.struct_name));
            var field_vals = TemporaryCtValueList.init(alloc, store);
            defer field_vals.deinit();
            for (s.fields) |field| {
                try field_vals.append(try makeKeywordPair(alloc, store, interner.get(field.name), try typeExprToCtValue(alloc, interner, store, field.type_expr)));
            }
            try arg_vals.append(try makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "%{}" }, try field_vals.toCtList()));
            return makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "%" }, try arg_vals.toCtList());
        },
        .union_type => |u| {
            var member_vals = TemporaryCtValueList.init(alloc, store);
            defer member_vals.deinit();
            for (u.members) |m| {
                try member_vals.append(try typeExprToCtValue(alloc, interner, store, m));
            }
            const args = try member_vals.toCtList();
            return makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "union_type" }, args);
        },
        .literal => |l| switch (l.value) {
            .int => |v| makeTuple3WithTemporaryChildren(alloc, store, .{ .int = v }, try emptyList(alloc, store), .nil),
            .string => |v| makeTuple3WithTemporaryChildren(alloc, store, .{ .string = interner.get(v) }, try emptyList(alloc, store), .nil),
            .atom => |v| blk: {
                // Prefix with ":" exactly like atom-literal EXPRS and
                // atom-literal PATTERNS — the bare encoding collided
                // with named types, and the decoder's named-type
                // fallback turned a quoted `{:safe, i64}` return
                // annotation into the type literally named `safe`
                // after any macro round-trip (the V244 macro/parser
                // parity gap).
                const prefixed = try prefixedAtomLiteralName(alloc, interner, interner.get(v));
                break :blk makeTuple3WithTemporaryChildren(alloc, store, .{ .atom = prefixed }, try emptyList(alloc, store), .nil);
            },
            .bool_val => |v| makeTuple3WithTemporaryChildren(alloc, store, .{ .bool_val = v }, try emptyList(alloc, store), .nil),
            .nil => makeTuple3WithTemporaryChildren(alloc, store, .nil, try emptyList(alloc, store), .nil),
        },
        // A type-position `unquote(expr)` encodes as the SAME
        // `{:unquote, meta, [inner]}` node an expression-position
        // unquote produces, so the macro engine's shape-generic quote
        // substitution replaces it with the evaluated type encoding —
        // no type-specific substitution path exists or is needed.
        .unquote_expr => |v| exprToCtValue(alloc, interner, store, v.expr),
    };
}

/// Convert a CtValue back to a TypeExpr.
/// Atoms become simple named types: :i64 → TypeNameExpr("i64"), or type
/// variables when that is how a program spells one: :element → TypeVarExpr.
/// The exceptions are the literal encodings: a bare ':'-prefixed atom
/// (what `intern_atom` produces and what a macro splices into a tag
/// slot) decodes as a literal atom type, and the wrapped
/// `{value, meta, nil}` literal forms (int, string, bool, nil,
/// ':'-prefixed atom) decode as `TypeLiteralExpr` — the same
/// convention the expression and pattern codecs use, so a macro
/// round-trip preserves the parser-produced `{:safe, i64}` shape
/// exactly (macro/direct parity).
pub fn ctValueToTypeExpr(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
) CtValueDecodeError!*const ast.TypeExpr {
    var budget = CtValueDecodeBudget.default();
    return ctValueToTypeExprBudgeted(alloc, interner, value, &budget);
}

fn ctValueToTypeExprBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!*const ast.TypeExpr {
    try budget.enter();
    defer budget.leave();

    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };

    if (value == .atom) {
        // A ':'-prefixed bare atom is a literal atom in type position —
        // the encoding `intern_atom` produces and the one the encoder
        // emits for `TypeLiteralExpr` atoms. Strip the prefix and decode
        // as `TypeLiteralExpr`; anything else is a named type.
        if (value.atom.len > 0 and value.atom[0] == ':') {
            const atom_name = try interner.intern(value.atom[1..]);
            const te = try alloc.create(ast.TypeExpr);
            te.* = .{ .literal = .{ .meta = meta, .value = .{ .atom = atom_name } } };
            return te;
        }
        return decodedNamedType(alloc, interner, value.atom);
    }

    if (value == .tuple and value.tuple.elems.len == 3) {
        const form = value.tuple.elems[0];
        const args = value.tuple.elems[2];

        // Wrapped literals: {value, meta, nil} — the type-position
        // counterpart of the expression codec's literal encoding.
        if (args == .nil) {
            switch (form) {
                .int => |v| {
                    const te = try alloc.create(ast.TypeExpr);
                    te.* = .{ .literal = .{ .meta = meta, .value = .{ .int = v } } };
                    return te;
                },
                .string => |v| {
                    const string_value = try interner.intern(v);
                    const te = try alloc.create(ast.TypeExpr);
                    te.* = .{ .literal = .{ .meta = meta, .value = .{ .string = string_value } } };
                    return te;
                },
                .bool_val => |v| {
                    const te = try alloc.create(ast.TypeExpr);
                    te.* = .{ .literal = .{ .meta = meta, .value = .{ .bool_val = v } } };
                    return te;
                },
                .nil => {
                    const te = try alloc.create(ast.TypeExpr);
                    te.* = .{ .literal = .{ .meta = meta, .value = .nil } };
                    return te;
                },
                .atom => |name| {
                    if (name.len > 0 and name[0] == ':') {
                        const atom_name = try interner.intern(name[1..]);
                        const te = try alloc.create(ast.TypeExpr);
                        te.* = .{ .literal = .{ .meta = meta, .value = .{ .atom = atom_name } } };
                        return te;
                    }
                },
                else => {},
            }
        }

        if (form == .atom) {
            // An UNSUBSTITUTED `unquote(...)` reaching type decode outside
            // a quote means the splice escaped its quote context (a macro
            // forgot to bind the variable, or `unquote` was written
            // outside `quote`). Without this guard the generic named-type
            // arm below would silently decode it as a type literally named
            // `unquote` — reject it instead so the macro engine surfaces
            // a malformed-expansion diagnostic at the offending macro.
            if (std.mem.eql(u8, form.atom, "unquote")) {
                if (budget.quote_depth == 0) return CtValueDecodeError.InvalidCtValueShape;
                const expr = try ctValueToExprBudgeted(alloc, interner, value, budget);
                errdefer deinitDecodedExpr(alloc, expr);
                const te = try alloc.create(ast.TypeExpr);
                te.* = .{ .unquote_expr = .{ .meta = meta, .expr = expr } };
                return te;
            }

            if (std.mem.eql(u8, form.atom, "list") and args == .list and args.list.elems.len == 1) {
                const elem = try ctValueToTypeExprBudgeted(alloc, interner, args.list.elems[0], budget);
                errdefer deinitDecodedTypeExpr(alloc, elem);
                const te = try alloc.create(ast.TypeExpr);
                te.* = .{ .list = .{ .meta = meta, .element = elem } };
                return te;
            }

            if (std.mem.eql(u8, form.atom, "tuple") and args == .list) {
                var elems = DecodedTypeExprList.init(alloc);
                defer elems.deinit();
                for (args.list.elems) |elem| {
                    try elems.append(try ctValueToTypeExprBudgeted(alloc, interner, elem, budget));
                }
                const te = try alloc.create(ast.TypeExpr);
                errdefer alloc.destroy(te);
                const element_slice = try elems.takeOwnedSlice();
                te.* = .{ .tuple = .{ .meta = meta, .elements = element_slice } };
                return te;
            }

            if (std.mem.eql(u8, form.atom, "Never") and args == .nil) {
                const te = try alloc.create(ast.TypeExpr);
                te.* = .{ .never = .{ .meta = meta } };
                return te;
            }

            // Map type: {:map, [], [field_pairs...]}
            if (std.mem.eql(u8, form.atom, "map") and args == .list) {
                var fields = DecodedTypeMapFieldList.init(alloc);
                defer fields.deinit();
                for (args.list.elems) |pair| {
                    if (pair == .tuple and pair.tuple.elems.len == 2) {
                        try fields.append(try decodedTypeMapFieldBudgeted(alloc, interner, pair.tuple.elems[0], pair.tuple.elems[1], budget));
                    }
                }
                const te = try alloc.create(ast.TypeExpr);
                errdefer alloc.destroy(te);
                const field_slice = try fields.takeOwnedSlice();
                te.* = .{ .map = .{ .meta = meta, .fields = field_slice } };
                return te;
            }

            // Function type: {:fn_type, [], [[param_types...], return_type]}
            if (std.mem.eql(u8, form.atom, "fn_type") and args == .list and args.list.elems.len == 2) {
                const param_list = args.list.elems[0];
                const ret = try ctValueToTypeExprBudgeted(alloc, interner, args.list.elems[1], budget);
                errdefer deinitDecodedTypeExpr(alloc, ret);
                var params = DecodedTypeExprList.init(alloc);
                defer params.deinit();
                if (param_list == .list) {
                    for (param_list.list.elems) |p| {
                        try params.append(try ctValueToTypeExprBudgeted(alloc, interner, p, budget));
                    }
                }
                const ownerships = try alloc.alloc(ast.Ownership, params.items.items.len);
                errdefer freeDecodedSlice(alloc, ownerships);
                @memset(ownerships, .shared);
                const explicit = try alloc.alloc(bool, params.items.items.len);
                errdefer freeDecodedSlice(alloc, explicit);
                @memset(explicit, false);
                if (keywordValue(value.tuple.elems[1], "param_ownerships")) |named| {
                    if (named != .list or named.list.elems.len != ownerships.len) return error.InvalidCtValueShape;
                    for (named.list.elems, ownerships, explicit) |ownership, *param_ownership, *is_explicit| {
                        if (ownership == .nil) continue;
                        param_ownership.* = try ctValueToOwnership(ownership);
                        is_explicit.* = true;
                    }
                }
                const owned_return: ?ast.Ownership = if (keywordValue(value.tuple.elems[1], "return_ownership")) |ownership|
                    try ctValueToOwnership(ownership)
                else
                    null;
                const te = try alloc.create(ast.TypeExpr);
                errdefer alloc.destroy(te);
                const param_slice = try params.takeOwnedSlice();
                te.* = .{ .function = .{
                    .meta = meta,
                    .params = param_slice,
                    .param_ownerships = ownerships,
                    .param_ownerships_explicit = explicit,
                    .return_type = ret,
                    .return_ownership = owned_return orelse .shared,
                    .return_ownership_explicit = owned_return != null,
                } };
                return te;
            }

            // Union type: {:union_type, [], [member_types...]}
            if (std.mem.eql(u8, form.atom, "union_type") and args == .list) {
                var members = DecodedTypeExprList.init(alloc);
                defer members.deinit();
                for (args.list.elems) |m| {
                    try members.append(try ctValueToTypeExprBudgeted(alloc, interner, m, budget));
                }
                const te = try alloc.create(ast.TypeExpr);
                errdefer alloc.destroy(te);
                const member_slice = try members.takeOwnedSlice();
                te.* = .{ .union_type = .{ .meta = meta, .members = member_slice } };
                return te;
            }

            // Struct type: {:%, [], [name, {:%{}, [], [{:field, type}...]}]}, or
            // the name alone when a macro puts an expression where a type goes.
            if (std.mem.eql(u8, form.atom, "__aliases__") or std.mem.eql(u8, form.atom, "%")) {
                const parts = nodeArguments(value, "%", 2);
                const struct_name = try ctValueToStructName(alloc, interner, if (parts) |found| found[0] else value, meta.span);
                errdefer deinitDecodedStructName(alloc, struct_name);
                var fields = DecodedTypeStructFieldList.init(alloc);
                defer fields.deinit();
                if (parts) |found| {
                    const map_node = found[1];
                    if (map_node != .tuple or map_node.tuple.elems.len != 3 or map_node.tuple.elems[2] != .list) return error.InvalidCtValueShape;
                    for (map_node.tuple.elems[2].list.elems) |pair| {
                        if (pair != .tuple or pair.tuple.elems.len != 2 or pair.tuple.elems[0] != .atom) return error.InvalidCtValueShape;
                        const field_name = try interner.intern(pair.tuple.elems[0].atom);
                        try fields.append(.{ .name = field_name, .type_expr = try ctValueToTypeExprBudgeted(alloc, interner, pair.tuple.elems[1], budget) });
                    }
                }
                const te = try alloc.create(ast.TypeExpr);
                errdefer alloc.destroy(te);
                const field_slice = try fields.takeOwnedSlice();
                te.* = .{ .struct_type = .{ .meta = meta, .struct_name = struct_name, .fields = field_slice } };
                return te;
            }

            // Named type with args or simple name
            if (args == .nil or args == .list) {
                if (args == .nil or args.list.elems.len == 0) return decodedNamedType(alloc, interner, form.atom);
                var type_args = DecodedTypeExprList.init(alloc);
                defer type_args.deinit();
                for (args.list.elems) |a| {
                    try type_args.append(try ctValueToTypeExprBudgeted(alloc, interner, a, budget));
                }
                const type_name = try interner.intern(form.atom);
                const te = try alloc.create(ast.TypeExpr);
                errdefer alloc.destroy(te);
                const arg_slice = try type_args.takeOwnedSlice();
                te.* = .{ .name = .{ .meta = meta, .name = type_name, .args = arg_slice } };
                return te;
            }
        }
    }

    return error.InvalidCtValueShape;
}

/// The type that a program spells with the word `name`, without type arguments.
fn decodedNamedType(alloc: Allocator, interner: *ast.StringInterner, name: []const u8) CtValueDecodeError!*const ast.TypeExpr {
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };
    const type_name = try interner.intern(name);
    const type_expr = try alloc.create(ast.TypeExpr);
    type_expr.* = if (ast.isTypeVariableSpelling(name))
        .{ .variable = .{ .meta = meta, .name = type_name } }
    else
        .{ .name = .{ .meta = meta, .name = type_name, .args = &.{} } };
    return type_expr;
}

/// Convert a function (`form` is "fn") or a macro (`form` is "macro") to CtValue:
/// {:fn, [visibility: :pub], [clauses...]} with a clause
/// {:->, meta, [{:name, [], [params...]}, [return: type, do: body, ...]]}.
/// The options of a clause are there only when it has them, so a declaration
/// without a body has no `do`. See `appendClauseConditionPairs` for the others.
pub fn functionDeclToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    form: []const u8,
    decl: *const ast.FunctionDecl,
) error{OutOfMemory}!CtValue {
    var clause_vals = TemporaryCtValueList.init(alloc, store);
    defer clause_vals.deinit();

    for (decl.clauses) |clause| {
        // Function head: {:name, [], [params...]}.
        //
        // When `decl.name_expr` is set, the macro author wrote
        // `pub fn unquote(name)(...) { ... }` — the head's form is
        // the unquote AST itself (not a literal atom). The macro
        // engine's substituteCtValue will rewrite the form when the
        // surrounding `quote { ... }` is expanded with bindings.
        const params_list = try paramsToCtValue(alloc, interner, store, clause.params);
        var head_owner = TemporaryCtValueOwner.init(alloc, store);
        defer head_owner.deinit();
        try head_owner.adopt(params_list);
        const head_form: CtValue = if (decl.name_expr) |ne|
            try exprToCtValue(alloc, interner, store, ne)
        else
            .{ .atom = interner.get(decl.name) };
        try head_owner.adopt(head_form);
        const head_meta = try emptyList(alloc, store);
        try head_owner.adopt(head_meta);
        const head = try makeTuple3WithOwnedChildren(alloc, store, head_form, head_meta, params_list, &head_owner);

        // Clause args own the head while fallible keyword option conversion runs.
        var clause_arg_vals = TemporaryCtValueList.init(alloc, store);
        defer clause_arg_vals.deinit();
        try clause_arg_vals.append(head);

        var options = TemporaryCtValueList.init(alloc, store);
        defer options.deinit();
        if (clause.return_type) |return_type| {
            try options.append(try makeKeywordPair(alloc, store, "return", try typeExprToCtValue(alloc, interner, store, return_type)));
        }
        if (clause.body) |body| {
            try options.append(try makeKeywordPair(alloc, store, "do", try blockToCtValue(alloc, interner, store, body)));
        }
        try appendClauseConditionPairs(alloc, interner, store, &options, clause);

        try clause_arg_vals.append(try options.toCtList());
        try clause_vals.append(try makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "->" }, clause.meta, try clause_arg_vals.toCtList()));
    }

    var meta_pairs = TemporaryCtValueList.init(alloc, store);
    defer meta_pairs.deinit();
    try meta_pairs.append(try visibilityPair(alloc, store, decl.visibility == .public));
    try appendMetaKeywordPairs(alloc, store, &meta_pairs, decl.meta, null);
    return makeTuple3WithMetaPairsAndArgs(alloc, store, .{ .atom = form }, &meta_pairs, try clause_vals.toCtList());
}

/// The options that say when a clause applies and what it raises, for named
/// functions and closures alike: `when: guard`, `where: [variable: struct, ...]`
/// and `raises: [types...]`, which is empty for a clause that raises nothing.
fn appendClauseConditionPairs(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    options: *TemporaryCtValueList,
    clause: ast.FunctionClause,
) error{OutOfMemory}!void {
    if (clause.refinement) |guard| {
        try options.append(try makeKeywordPair(alloc, store, "when", try exprToCtValue(alloc, interner, store, guard)));
    }
    if (clause.type_bounds.len != 0) {
        try options.append(try makeKeywordPair(alloc, store, "where", try typeBoundsToCtValue(alloc, interner, store, clause.type_bounds)));
    }
    if (clause.raises) |raises| {
        var type_vals = TemporaryCtValueList.init(alloc, store);
        defer type_vals.deinit();
        for (raises) |error_type| {
            try type_vals.append(try typeExprToCtValue(alloc, interner, store, error_type));
        }
        try options.append(try makeKeywordPair(alloc, store, "raises", try type_vals.toCtList()));
    }
}

fn visibilityPair(alloc: Allocator, store: *AllocationStore, is_public: bool) error{OutOfMemory}!CtValue {
    return makeKeywordPair(alloc, store, "visibility", .{ .atom = if (is_public) "pub" else "private" });
}

fn paramsToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    params: []const ast.Param,
) error{OutOfMemory}!CtValue {
    var param_vals = TemporaryCtValueList.init(alloc, store);
    defer param_vals.deinit();
    for (params) |param| {
        try param_vals.append(try paramToCtValue(alloc, interner, store, param));
    }
    return param_vals.toCtList();
}

/// Convert a Param to CtValue: its pattern, which is all of a parameter without
/// a type. The type makes it {:::, [], [pattern, type]}, with the keyword
/// `ownership` when the parameter names one, and a default makes that
/// {:=, [], [parameter, default]}.
fn paramToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    param: ast.Param,
) error{OutOfMemory}!CtValue {
    var encoded = try patternToCtValue(alloc, interner, store, param.pattern);
    if (param.type_annotation) |type_annotation| {
        var typed_vals = TemporaryCtValueList.init(alloc, store);
        defer typed_vals.deinit();
        try typed_vals.append(encoded);
        try typed_vals.append(try typeExprToCtValue(alloc, interner, store, type_annotation));
        var meta_pairs = TemporaryCtValueList.init(alloc, store);
        defer meta_pairs.deinit();
        if (param.ownership_explicit) {
            try meta_pairs.append(try makeKeywordPair(alloc, store, "ownership", .{ .atom = @tagName(param.ownership) }));
        }
        encoded = try makeTuple3WithMetaPairsAndArgs(alloc, store, .{ .atom = "::" }, &meta_pairs, try typed_vals.toCtList());
    }
    if (param.default) |default| {
        var defaulted_vals = TemporaryCtValueList.init(alloc, store);
        defer defaulted_vals.deinit();
        try defaulted_vals.append(encoded);
        try defaulted_vals.append(try exprToCtValue(alloc, interner, store, default));
        encoded = try makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "=" }, try defaulted_vals.toCtList());
    }
    return encoded;
}

/// Convert a struct inside a struct to CtValue:
/// {:struct, [visibility: :pub], [name, [fields...]]}. The keyword `extends`,
/// the keyword `type_params` and a third argument `[do: [items...]]` are there
/// only when the struct has them. A field is the pair `{:name, type}`, inside
/// {:=, [], [field, default]} when it has a default, and a type parameter its
/// name, as the pair `{:name, type}` when it has a default.
fn structDeclToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    decl: *const ast.StructDecl,
) error{OutOfMemory}!CtValue {
    var arg_vals = TemporaryCtValueList.init(alloc, store);
    defer arg_vals.deinit();
    try arg_vals.append(if (decl.name.parts.len == 1)
        .{ .atom = interner.get(decl.name.parts[0]) }
    else
        try structNameToCtValue(alloc, interner, store, decl.name));

    var field_vals = TemporaryCtValueList.init(alloc, store);
    defer field_vals.deinit();
    for (decl.fields) |field| {
        const pair = try makeKeywordPair(alloc, store, interner.get(field.name), try typeExprToCtValue(alloc, interner, store, field.type_expr));
        const default = field.default orelse {
            try field_vals.append(pair);
            continue;
        };
        var defaulted_vals = TemporaryCtValueList.init(alloc, store);
        defer defaulted_vals.deinit();
        try defaulted_vals.append(pair);
        try defaulted_vals.append(try exprToCtValue(alloc, interner, store, default));
        try field_vals.append(try makeTuple3WithEmptyMetaAndArgs(alloc, store, .{ .atom = "=" }, try defaulted_vals.toCtList()));
    }
    try arg_vals.append(try field_vals.toCtList());

    if (decl.items.len != 0) {
        var item_vals = TemporaryCtValueList.init(alloc, store);
        defer item_vals.deinit();
        for (decl.items) |item| {
            try item_vals.append(try structItemToCtValue(alloc, interner, store, item));
        }
        const do_pair = try makeKeywordPair(alloc, store, "do", try item_vals.toCtList());
        try arg_vals.append(try makeListWithTemporaryChildren(alloc, store, &.{do_pair}));
    }

    var meta_pairs = TemporaryCtValueList.init(alloc, store);
    defer meta_pairs.deinit();
    try meta_pairs.append(try visibilityPair(alloc, store, !decl.is_private));
    if (decl.parent) |parent| {
        try meta_pairs.append(try makeKeywordPair(alloc, store, "extends", try structNameToCtValue(alloc, interner, store, parent)));
    }
    if (decl.type_params.len != 0) {
        try meta_pairs.append(try makeKeywordPair(alloc, store, "type_params", try typeParamsToCtValue(alloc, interner, store, decl.type_params, decl.type_param_defaults)));
    }
    try appendMetaKeywordPairs(alloc, store, &meta_pairs, decl.meta, null);
    return makeTuple3WithMetaPairsAndArgs(alloc, store, .{ .atom = "struct" }, &meta_pairs, try arg_vals.toCtList());
}

/// `defaults` is as long as `type_params`, or empty when none of them has one.
fn typeParamsToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    type_params: []const ast.StringId,
    defaults: []const ?*const ast.TypeExpr,
) error{OutOfMemory}!CtValue {
    var param_vals = TemporaryCtValueList.init(alloc, store);
    defer param_vals.deinit();
    for (type_params, 0..) |type_param, index| {
        const param_name = interner.get(type_param);
        const default = if (index < defaults.len) defaults[index] else null;
        try param_vals.append(if (default) |type_expr|
            try makeKeywordPair(alloc, store, param_name, try typeExprToCtValue(alloc, interner, store, type_expr))
        else
            .{ .atom = param_name });
    }
    return param_vals.toCtList();
}

/// Convert a union to CtValue: {:union, [visibility: :pub], [:Name, [variants...]]}
/// with the keyword `type_params` when it has some. A variant is its name, as
/// the pair `{:Name, type}` when it carries a value.
fn unionDeclToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    decl: *const ast.UnionDecl,
) error{OutOfMemory}!CtValue {
    var variant_vals = TemporaryCtValueList.init(alloc, store);
    defer variant_vals.deinit();
    for (decl.variants) |variant| {
        const variant_name = interner.get(variant.name);
        try variant_vals.append(if (variant.type_expr) |type_expr|
            try makeKeywordPair(alloc, store, variant_name, try typeExprToCtValue(alloc, interner, store, type_expr))
        else
            .{ .atom = variant_name });
    }
    var arg_vals = TemporaryCtValueList.init(alloc, store);
    defer arg_vals.deinit();
    try arg_vals.append(.{ .atom = interner.get(decl.name) });
    try arg_vals.append(try variant_vals.toCtList());

    var meta_pairs = TemporaryCtValueList.init(alloc, store);
    defer meta_pairs.deinit();
    try meta_pairs.append(try visibilityPair(alloc, store, !decl.is_private));
    if (decl.type_params.len != 0) {
        try meta_pairs.append(try makeKeywordPair(alloc, store, "type_params", try typeParamsToCtValue(alloc, interner, store, decl.type_params, &.{})));
    }
    try appendMetaKeywordPairs(alloc, store, &meta_pairs, decl.meta, null);
    return makeTuple3WithMetaPairsAndArgs(alloc, store, .{ .atom = "union" }, &meta_pairs, try arg_vals.toCtList());
}

/// Convert `type name(a, b) = body` (`form` is "type") or `opaque ...` to
/// CtValue: {:type, meta, [:name, body, [params...]]}, where a parameter is a
/// variable and the last argument is there only when the type has some.
fn typeDeclToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    form: []const u8,
    meta: ast.NodeMeta,
    name: ast.StringId,
    params: []const ast.TypeParam,
    body: *const ast.TypeExpr,
) error{OutOfMemory}!CtValue {
    var arg_vals = TemporaryCtValueList.init(alloc, store);
    defer arg_vals.deinit();
    try arg_vals.append(.{ .atom = interner.get(name) });
    try arg_vals.append(try typeExprToCtValue(alloc, interner, store, body));
    if (params.len != 0) {
        var param_vals = TemporaryCtValueList.init(alloc, store);
        defer param_vals.deinit();
        for (params) |param| {
            try param_vals.append(try makeTuple3WithTemporaryChildren(alloc, store, .{ .atom = interner.get(param.name) }, try metaToList(alloc, store, param.meta, null), .nil));
        }
        try arg_vals.append(try param_vals.toCtList());
    }
    return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = form }, meta, try arg_vals.toCtList());
}

/// Convert a StructItem to CtValue.
pub fn structItemToCtValue(
    alloc: Allocator,
    interner: *const ast.StringInterner,
    store: *AllocationStore,
    item: ast.StructItem,
) error{OutOfMemory}!CtValue {
    return switch (item) {
        .function, .priv_function => |f| functionDeclToCtValue(alloc, interner, store, "fn", f),
        .macro, .priv_macro => |m| functionDeclToCtValue(alloc, interner, store, "macro", m),
        .struct_decl => |s| structDeclToCtValue(alloc, interner, store, s),
        .union_decl => |u| unionDeclToCtValue(alloc, interner, store, u),
        .import_decl => |id| importDeclToCtValue(alloc, interner, store, id),
        // {:use, meta, [path]}, or {:use, meta, [path, options]}
        .use_decl => |ud| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try structNameToCtValue(alloc, interner, store, ud.struct_path));
            if (ud.opts) |options| try arg_vals.append(try exprToCtValue(alloc, interner, store, options));
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "use" }, ud.meta, try arg_vals.toCtList());
        },
        // {:alias, meta, [path]}, or {:alias, meta, [path, name]}
        .alias_decl => |ad| {
            var arg_vals = TemporaryCtValueList.init(alloc, store);
            defer arg_vals.deinit();
            try arg_vals.append(try structNameToCtValue(alloc, interner, store, ad.struct_path));
            if (ad.as_name) |as_name| try arg_vals.append(try structNameToCtValue(alloc, interner, store, as_name));
            return makeTuple3WithNodeMetaAndArgs(alloc, store, .{ .atom = "alias" }, ad.meta, try arg_vals.toCtList());
        },
        .type_decl => |td| typeDeclToCtValue(alloc, interner, store, "type", td.meta, td.name, td.params, td.body),
        .opaque_decl => |od| typeDeclToCtValue(alloc, interner, store, "opaque", od.meta, od.name, od.params, od.body),
        .attribute => |attr| attributeDeclToCtValue(alloc, interner, store, attr),
        .struct_level_expr => |expr| exprToCtValue(alloc, interner, store, expr),
    };
}

// ============================================================
// Reverse declaration conversion: CtValue → StructItem
// ============================================================

/// Extract a function/macro name string from a CtValue used as the
/// "form atom" position of a function-head 3-tuple. Used by
/// `ctValueToStructItem` to support `pub fn unquote(name)(...)` —
/// after macro substitution the form may be a bare atom, a string,
/// or a wrapped literal.
fn extractIdentifierNameBudgeted(value: CtValue, budget: *CtValueDecodeBudget) CtValueDecodeError!?[]const u8 {
    try budget.enter();
    defer budget.leave();

    switch (value) {
        .atom => |a| {
            // Strip the colon prefix that distinguishes literal
            // atoms (`":foo"`) from variable references in the AST
            // encoding. Function names use the unprefixed form.
            if (a.len > 0 and a[0] == ':') return a[1..];
            return a;
        },
        .string => |s| return s,
        .tuple => |t| {
            if (t.elems.len == 3 and t.elems[2] == .nil) {
                return extractIdentifierNameBudgeted(t.elems[0], budget);
            }
            return null;
        },
        else => return null,
    }
}

/// Convert a CtValue back to a StructItem. Expects {:fn, meta, clauses} or
/// {:macro, meta, clauses} etc., and returns null for an expression.
///
/// The item gets no position of its own: a declaration that a macro makes
/// stands where the macro is called, which the caller knows.
pub fn ctValueToStructItem(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
) CtValueDecodeError!?ast.StructItem {
    var budget = CtValueDecodeBudget.default();
    return ctValueToStructItemBudgeted(alloc, interner, value, &budget);
}

fn ctValueToStructItemBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!?ast.StructItem {
    try budget.enter();
    defer budget.leave();

    if (value != .tuple or value.tuple.elems.len != 3) return null;

    const form = value.tuple.elems[0];
    if (form != .atom) return null;
    const form_name = form.atom;
    const args = value.tuple.elems[2];
    if (args != .list) return null;
    const arg_elems = args.list.elems;
    const unplaced = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };

    // Function: {:fn, meta, [clauses...]}, or {:macro, meta, [clauses...]}
    const is_macro = std.mem.eql(u8, form_name, "macro");
    if (is_macro or std.mem.eql(u8, form_name, "fn")) {
        if (!isDeclarationOfFunction(args)) return null;
        const decl = @constCast(try ctValueToFunctionDeclBudgeted(alloc, interner, value, budget));
        deinitDecodedMeta(alloc, decl.meta);
        decl.meta = unplaced;
        for (@constCast(decl.clauses)) |*clause| {
            deinitDecodedMeta(alloc, clause.meta);
            clause.meta = unplaced;
        }
        if (is_macro) {
            return if (decl.visibility == .public) .{ .macro = decl } else .{ .priv_macro = decl };
        }
        return if (decl.visibility == .public) .{ .function = decl } else .{ .priv_function = decl };
    }

    if (std.mem.eql(u8, form_name, "import")) {
        const decl = @constCast(try ctValueToImportDeclBudgeted(alloc, interner, value, budget));
        deinitDecodedMeta(alloc, decl.meta);
        decl.meta = unplaced;
        return .{ .import_decl = decl };
    }

    // Attribute: {:@, meta, [:name]}, {:@, meta, [:name, value]}, or the
    // type-carrying {:@, meta, [:name, value|nil, type]}
    if (std.mem.eql(u8, form_name, "@")) {
        const decl = @constCast(try ctValueToAttributeDeclBudgeted(alloc, interner, value, budget));
        deinitDecodedMeta(alloc, decl.meta);
        decl.meta = unplaced;
        return .{ .attribute = decl };
    }

    // Use: {:use, meta, [path]}, or {:use, meta, [path, options]}. `use` is no
    // keyword, so with other arguments it is a call.
    if (std.mem.eql(u8, form_name, "use")) {
        if (arg_elems.len != 1 and arg_elems.len != 2) return null;
        const names_struct = arg_elems[0] == .tuple and arg_elems[0].tuple.elems.len == 3 and
            arg_elems[0].tuple.elems[0] == .atom and std.mem.eql(u8, arg_elems[0].tuple.elems[0].atom, "__aliases__");
        if (!names_struct) return null;
        const struct_path = try ctValueToStructName(alloc, interner, arg_elems[0], unplaced.span);
        errdefer deinitDecodedStructName(alloc, struct_path);
        const opts = if (arg_elems.len == 2) try ctValueToExprBudgeted(alloc, interner, arg_elems[1], budget) else null;
        errdefer if (opts) |options| deinitDecodedExpr(alloc, options);
        const decl = try alloc.create(ast.UseDecl);
        decl.* = .{ .meta = unplaced, .struct_path = struct_path, .opts = opts };
        return .{ .use_decl = decl };
    }

    // Alias: {:alias, meta, [path]}, or {:alias, meta, [path, name]}
    if (std.mem.eql(u8, form_name, "alias")) {
        if (arg_elems.len != 1 and arg_elems.len != 2) return error.InvalidCtValueShape;
        const struct_path = try ctValueToStructName(alloc, interner, arg_elems[0], unplaced.span);
        errdefer deinitDecodedStructName(alloc, struct_path);
        const as_name = if (arg_elems.len == 2) try ctValueToStructName(alloc, interner, arg_elems[1], unplaced.span) else null;
        errdefer if (as_name) |name| deinitDecodedStructName(alloc, name);
        const decl = try alloc.create(ast.AliasDecl);
        decl.* = .{ .meta = unplaced, .struct_path = struct_path, .as_name = as_name };
        return .{ .alias_decl = decl };
    }

    if (std.mem.eql(u8, form_name, "struct")) {
        return .{ .struct_decl = try ctValueToStructDeclBudgeted(alloc, interner, value, budget) };
    }

    if (std.mem.eql(u8, form_name, "union")) {
        return .{ .union_decl = try ctValueToUnionDeclBudgeted(alloc, interner, value, budget) };
    }

    // Type: {:type, meta, [:name, body]}, or {:type, meta, [:name, body, params]},
    // and the same for `opaque`
    const is_opaque = std.mem.eql(u8, form_name, "opaque");
    if (is_opaque or std.mem.eql(u8, form_name, "type")) {
        if (arg_elems.len != 2 and arg_elems.len != 3) return error.InvalidCtValueShape;
        if (arg_elems[0] != .atom) return error.InvalidCtValueShape;
        const name = try interner.intern(arg_elems[0].atom);
        const body = try ctValueToTypeExprBudgeted(alloc, interner, arg_elems[1], budget);
        errdefer deinitDecodedTypeExpr(alloc, body);
        var params = DecodedTypeParamList.init(alloc);
        defer params.deinit();
        if (arg_elems.len == 3) {
            if (arg_elems[2] != .list) return error.InvalidCtValueShape;
            for (arg_elems[2].list.elems) |param| {
                if (param != .tuple or param.tuple.elems.len != 3 or param.tuple.elems[0] != .atom) return error.InvalidCtValueShape;
                const param_name = try interner.intern(param.tuple.elems[0].atom);
                try params.append(.{ .meta = try keywordListToMetaBudgeted(alloc, param.tuple.elems[1], budget), .name = param_name });
            }
        }
        if (is_opaque) {
            const decl = try alloc.create(ast.OpaqueDecl);
            errdefer alloc.destroy(decl);
            decl.* = .{ .meta = unplaced, .name = name, .params = try params.takeOwnedSlice(), .body = body };
            return .{ .opaque_decl = decl };
        }
        const decl = try alloc.create(ast.TypeDecl);
        errdefer alloc.destroy(decl);
        decl.* = .{ .meta = unplaced, .name = name, .params = try params.takeOwnedSlice(), .body = body };
        return .{ .type_decl = decl };
    }

    return null;
}

/// Convert an import back, see `importDeclToCtValue`.
fn ctValueToImportDeclBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!*const ast.ImportDecl {
    const args = value.tuple.elems[2];
    if (args != .list or (args.list.elems.len != 1 and args.list.elems.len != 2)) return error.InvalidCtValueShape;
    const meta = try keywordListToMetaBudgeted(alloc, value.tuple.elems[1], budget);
    errdefer deinitDecodedMeta(alloc, meta);
    const struct_path = try ctValueToStructName(alloc, interner, args.list.elems[0], meta.span);
    errdefer deinitDecodedStructName(alloc, struct_path);
    const filter = if (args.list.elems.len == 2) try ctValueToImportFilterBudgeted(alloc, interner, args.list.elems[1], budget) else null;
    errdefer if (filter) |present| deinitDecodedImportFilter(alloc, present);
    const decl = try alloc.create(ast.ImportDecl);
    decl.* = .{ .meta = meta, .struct_path = struct_path, .filter = filter };
    return decl;
}

/// `[only: [entries...]]` or `[except: [entries...]]`.
fn ctValueToImportFilterBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.ImportFilter {
    const only = keywordValue(value, "only");
    const encoded_entries = only orelse keywordValue(value, "except") orelse return error.InvalidCtValueShape;
    if (encoded_entries != .list) return error.InvalidCtValueShape;
    try budget.consumeNodes(encoded_entries.list.elems.len);

    const entries = try alloc.alloc(ast.ImportEntry, encoded_entries.list.elems.len);
    errdefer freeDecodedSlice(alloc, entries);
    for (encoded_entries.list.elems, entries) |encoded, *entry| {
        if (encoded != .tuple or encoded.tuple.elems.len != 2 or encoded.tuple.elems[0] != .atom) return error.InvalidCtValueShape;
        const key = encoded.tuple.elems[0].atom;
        entry.* = switch (encoded.tuple.elems[1]) {
            .int => |arity| .{ .function = .{ .name = try interner.intern(key), .arity = try checkedCtInt(u32, arity) } },
            .atom => |type_name| if (std.mem.eql(u8, key, "type")) .{ .type_import = try interner.intern(type_name) } else return error.InvalidCtValueShape,
            else => return error.InvalidCtValueShape,
        };
    }
    return if (only != null) .{ .only = entries } else .{ .except = entries };
}

/// Convert an attribute back, see `attributeDeclToCtValue`. The name atom may
/// carry the AST atom-literal `:` prefix when the node was macro-built
/// (`make_call("@", [intern_atom(...), …])`).
fn ctValueToAttributeDeclBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!*const ast.AttributeDecl {
    const args = value.tuple.elems[2];
    if (args != .list or args.list.elems.len == 0 or args.list.elems.len > 3) return error.InvalidCtValueShape;
    const arg_elems = args.list.elems;
    if (arg_elems[0] != .atom) return error.InvalidCtValueShape;
    const name = try interner.intern(ctFieldName(arg_elems[0]).?);
    const type_value = if (arg_elems.len == 3 and !isNilCtSlot(arg_elems[2])) arg_elems[2] else null;
    // Before a type an empty slot holds the place of a value, which a
    // macro-built node writes as the WRAPPED nil literal. Without one that
    // literal is the value.
    const has_value = arg_elems.len > 1 and
        (if (type_value != null) !isNilCtSlot(arg_elems[1]) else arg_elems[1] != .nil);

    const meta = try keywordListToMetaBudgeted(alloc, value.tuple.elems[1], budget);
    errdefer deinitDecodedMeta(alloc, meta);
    const attr_value = if (has_value) try ctValueToExprBudgeted(alloc, interner, arg_elems[1], budget) else null;
    errdefer if (attr_value) |value_expr| deinitDecodedExpr(alloc, value_expr);
    const type_expr = if (type_value) |encoded| try ctValueToTypeExprBudgeted(alloc, interner, encoded, budget) else null;
    errdefer if (type_expr) |attr_type| deinitDecodedTypeExpr(alloc, attr_type);
    const decl = try alloc.create(ast.AttributeDecl);
    decl.* = .{ .meta = meta, .name = name, .type_expr = type_expr, .value = attr_value };
    return decl;
}

/// Convert a struct inside a struct back, see `structDeclToCtValue`.
fn ctValueToStructDeclBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!*const ast.StructDecl {
    const meta_value = value.tuple.elems[1];
    const args = value.tuple.elems[2];
    if (args != .list or (args.list.elems.len != 2 and args.list.elems.len != 3)) return error.InvalidCtValueShape;
    const arg_elems = args.list.elems;
    if (arg_elems[1] != .list) return error.InvalidCtValueShape;

    const unplaced = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };
    const name: ast.StructName = if (arg_elems[0] == .atom)
        .{ .parts = try alloc.dupe(ast.StringId, &.{try interner.intern(arg_elems[0].atom)}), .span = unplaced.span }
    else
        try ctValueToStructName(alloc, interner, arg_elems[0], unplaced.span);
    errdefer deinitDecodedStructName(alloc, name);
    const parent = if (keywordValue(meta_value, "extends")) |parent_name|
        try ctValueToStructName(alloc, interner, parent_name, unplaced.span)
    else
        null;
    errdefer if (parent) |parent_name| deinitDecodedStructName(alloc, parent_name);
    const type_params: DecodedTypeParams = if (keywordValue(meta_value, "type_params")) |params|
        try ctValueToTypeParamsBudgeted(alloc, interner, params, budget)
    else
        .{};
    errdefer type_params.deinit(alloc);

    var fields = DecodedStructFieldDeclList.init(alloc);
    defer fields.deinit();
    for (arg_elems[1].list.elems) |field| {
        try fields.append(try ctValueToStructFieldDeclBudgeted(alloc, interner, field, budget));
    }
    var items = DecodedStructItemList.init(alloc);
    defer items.deinit();
    if (arg_elems.len == 3) {
        const encoded_items = keywordValue(arg_elems[2], "do") orelse return error.InvalidCtValueShape;
        if (encoded_items != .list) return error.InvalidCtValueShape;
        for (encoded_items.list.elems) |item| {
            try items.append(try ctValueToStructItemBudgeted(alloc, interner, item, budget) orelse
                .{ .struct_level_expr = try ctValueToExprBudgeted(alloc, interner, item, budget) });
        }
    }

    const decl = try alloc.create(ast.StructDecl);
    errdefer alloc.destroy(decl);
    const field_slice = try fields.takeOwnedSlice();
    errdefer deinitDecodedStructFieldDeclSlice(alloc, field_slice);
    const item_slice = try items.takeOwnedSlice();
    decl.* = .{
        .meta = unplaced,
        .name = name,
        .parent = parent,
        .type_params = type_params.names,
        .type_param_defaults = type_params.defaults,
        .items = item_slice,
        .fields = field_slice,
        .is_private = isMarkedPrivate(meta_value),
    };
    return decl;
}

/// Convert a union back, see `unionDeclToCtValue`.
fn ctValueToUnionDeclBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!*const ast.UnionDecl {
    const meta_value = value.tuple.elems[1];
    const args = value.tuple.elems[2];
    if (args != .list or args.list.elems.len != 2) return error.InvalidCtValueShape;
    if (args.list.elems[0] != .atom or args.list.elems[1] != .list) return error.InvalidCtValueShape;
    const name = try interner.intern(args.list.elems[0].atom);
    const type_params: DecodedTypeParams = if (keywordValue(meta_value, "type_params")) |params|
        try ctValueToTypeParamsBudgeted(alloc, interner, params, budget)
    else
        .{};
    errdefer type_params.deinit(alloc);
    // Only a struct has defaults for its type parameters.
    if (type_params.defaults.len != 0) return error.InvalidCtValueShape;
    var variants = DecodedUnionVariantList.init(alloc);
    defer variants.deinit();
    for (args.list.elems[1].list.elems) |variant| {
        try variants.append(try ctValueToUnionVariantBudgeted(alloc, interner, variant, budget));
    }
    const decl = try alloc.create(ast.UnionDecl);
    errdefer alloc.destroy(decl);
    decl.* = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .name = name,
        .type_params = type_params.names,
        .variants = try variants.takeOwnedSlice(),
        .is_private = isMarkedPrivate(meta_value),
    };
    return decl;
}

fn isMarkedPrivate(meta_value: CtValue) bool {
    const visibility = keywordValue(meta_value, "visibility") orelse return false;
    return visibility == .atom and std.mem.eql(u8, visibility.atom, "private");
}

/// Convert a CtValue back to a Param, see `paramToCtValue`. Macro code may give
/// a parameter of a closure as a bare name. That has no metadata of its own and
/// takes `closure_meta`, the closure's.
fn ctValueToParamBudgeted(
    alloc: Allocator,
    interner: *ast.StringInterner,
    value: CtValue,
    closure_meta: ?ast.NodeMeta,
    budget: *CtValueDecodeBudget,
) CtValueDecodeError!ast.Param {
    try budget.enter();
    defer budget.leave();

    const defaulted = nodeArguments(value, "=", 2);
    const typed_value = if (defaulted) |parts| parts[0] else value;
    const typed = nodeArguments(typed_value, "::", 2);
    const pattern_value = if (typed) |parts| parts[0] else typed_value;

    const pattern = if (closure_meta != null and pattern_value == .atom)
        (try bareNameToTypedPattern(alloc, interner, closure_meta.?, pattern_value.atom)).pattern
    else
        try ctValueToPatternBudgeted(alloc, interner, pattern_value, budget);
    errdefer deinitDecodedPattern(alloc, pattern);
    const type_annotation = if (typed) |parts| try ctValueToTypeExprBudgeted(alloc, interner, parts[1], budget) else null;
    errdefer if (type_annotation) |type_expr| deinitDecodedTypeExpr(alloc, type_expr);
    const ownership: ?ast.Ownership = if (typed != null) blk: {
        const named = keywordValue(typed_value.tuple.elems[1], "ownership") orelse break :blk null;
        break :blk try ctValueToOwnership(named);
    } else null;
    const default = if (defaulted) |parts| try ctValueToExprBudgeted(alloc, interner, parts[1], budget) else null;
    errdefer if (default) |default_expr| deinitDecodedExpr(alloc, default_expr);
    return .{
        .meta = if (closure_meta) |meta| try cloneDecodedMeta(alloc, meta) else .{ .span = .{ .start = 0, .end = 0 } },
        .pattern = pattern,
        .type_annotation = type_annotation,
        .ownership = ownership orelse .shared,
        .ownership_explicit = ownership != null,
        .default = default,
    };
}

/// The variable `name`, which macro code gave as a bare atom, at `meta`.
fn bareNameToTypedPattern(
    alloc: Allocator,
    interner: *ast.StringInterner,
    meta: ast.NodeMeta,
    name: []const u8,
) CtValueDecodeError!DecodedTypedPattern {
    if (!isSourceValueIdentifierSpelling(name)) return error.InvalidCtValueShape;
    const name_id = try interner.intern(name);
    const pattern_meta = try cloneDecodedMeta(alloc, meta);
    errdefer deinitDecodedMeta(alloc, pattern_meta);
    const pattern = try alloc.create(ast.Pattern);
    pattern.* = .{ .bind = .{ .meta = pattern_meta, .name = name_id } };
    return .{ .pattern = pattern, .type_annotation = null };
}

// ============================================================
// Tests
// ============================================================

fn astDataAllocationTestMeta() ast.NodeMeta {
    return .{ .span = .{ .start = 1, .end = 2, .line = 1, .col = 1 } };
}

fn createTestExpr(alloc: Allocator, expr: ast.Expr) !*const ast.Expr {
    const node = try alloc.create(ast.Expr);
    node.* = expr;
    return node;
}

fn createTestPattern(alloc: Allocator, pattern: ast.Pattern) !*const ast.Pattern {
    const node = try alloc.create(ast.Pattern);
    node.* = pattern;
    return node;
}

fn binarySizeVariableForAstDataTest(
    alloc: Allocator,
    name: ast.StringId,
    meta: ast.NodeMeta,
) Allocator.Error!ast.BinarySegmentSize {
    const variable = try alloc.create(ast.VarRef);
    variable.* = .{ .name = name, .meta = meta };
    return .{ .variable = variable };
}

fn createCtListForAstDataTest(
    allocator: Allocator,
    values: []const CtValue,
) !CtValue {
    return .{ .list = .{
        .alloc_id = 0,
        .elems = try allocator.dupe(CtValue, values),
    } };
}

fn createCtTupleForAstDataTest(
    allocator: Allocator,
    values: []const CtValue,
) !CtValue {
    return .{ .tuple = .{
        .alloc_id = 0,
        .elems = try allocator.dupe(CtValue, values),
    } };
}

fn createAstDataKindMetaForTest(
    allocator: Allocator,
    kind: []const u8,
) !CtValue {
    const kind_pair = try createCtTupleForAstDataTest(
        allocator,
        &.{
            .{ .atom = "$ast_data_kind" },
            .{ .atom = kind },
        },
    );
    return createCtListForAstDataTest(allocator, &.{kind_pair});
}

fn createWrappedCtValueForAstDataTest(
    allocator: Allocator,
    form: CtValue,
    metadata: CtValue,
    arguments: CtValue,
) !CtValue {
    return createCtTupleForAstDataTest(
        allocator,
        &.{ form, metadata, arguments },
    );
}

fn createEncodedBinarySegmentForAstDataTest(
    allocator: Allocator,
    segment_metadata: CtValue,
    segment_fields: []const CtValue,
) !CtValue {
    return createWrappedCtValueForAstDataTest(
        allocator,
        .{ .atom = "$binary_segment" },
        segment_metadata,
        try createCtListForAstDataTest(allocator, segment_fields),
    );
}

fn createEncodedBinarySegmentTypeForAstDataTest(
    allocator: Allocator,
    type_spec: ast.BinarySegmentType,
) !CtValue {
    return switch (type_spec) {
        .default => .{ .atom = "default" },
        .string => .{ .atom = "string" },
        .utf8 => .{ .atom = "utf8" },
        .utf16 => .{ .atom = "utf16" },
        .utf32 => .{ .atom = "utf32" },
        .integer => |integer| createCtListForAstDataTest(
            allocator,
            &.{
                .{ .atom = "integer" },
                .{ .bool_val = integer.signed },
                .{ .int = @intCast(integer.bits) },
            },
        ),
        .float => |float| createCtListForAstDataTest(
            allocator,
            &.{
                .{ .atom = "float" },
                .{ .int = @intCast(float.bits) },
            },
        ),
    };
}

fn createEncodedBinaryExpressionForAstDataTest(
    allocator: Allocator,
    segment_metadata: CtValue,
    segment_fields: []const CtValue,
) !CtValue {
    const empty_metadata = try createCtListForAstDataTest(allocator, &.{});
    const payload_marker = try createWrappedCtValueForAstDataTest(
        allocator,
        .{ .atom = "$binary_payload" },
        empty_metadata,
        .nil,
    );
    const segment = try createEncodedBinarySegmentForAstDataTest(
        allocator,
        segment_metadata,
        segment_fields,
    );
    return createWrappedCtValueForAstDataTest(
        allocator,
        .{ .atom = "<<>>" },
        try createAstDataKindMetaForTest(allocator, "binary_expression"),
        try createCtListForAstDataTest(
            allocator,
            &.{ payload_marker, segment },
        ),
    );
}

fn createTestTypeExpr(alloc: Allocator, type_expr: ast.TypeExpr) !*const ast.TypeExpr {
    const node = try alloc.create(ast.TypeExpr);
    node.* = type_expr;
    return node;
}

fn exerciseExprToCtValueAllocationFailures(
    allocator: Allocator,
    interner: *ast.StringInterner,
    expr: *const ast.Expr,
) !void {
    var store = AllocationStore{};
    defer store.deinit(allocator);

    const value = try exprToCtValue(allocator, interner, &store, expr);
    defer deinitTemporaryCtValue(allocator, &store, value);

    try std.testing.expect(value == .tuple);
}

test "exprToCtValue cleans temporary CtValues on allocation failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    const foo_id = try interner.intern("foo");
    const atom_id = try interner.intern("ok");
    const point_id = try interner.intern("Point");
    const x_id = try interner.intern("x");
    const y_id = try interner.intern("y");

    const one = try createTestExpr(alloc, .{ .int_literal = .{ .meta = astDataAllocationTestMeta(), .value = 1 } });
    const two = try createTestExpr(alloc, .{ .int_literal = .{ .meta = astDataAllocationTestMeta(), .value = 2 } });
    const atom_expr = try createTestExpr(alloc, .{ .atom_literal = .{ .meta = astDataAllocationTestMeta(), .value = atom_id } });
    const sum = try createTestExpr(alloc, .{ .binary_op = .{ .meta = astDataAllocationTestMeta(), .op = .add, .lhs = one, .rhs = two } });

    const tuple_elements = [_]*const ast.Expr{ sum, atom_expr };
    const tuple_expr = try createTestExpr(alloc, .{ .tuple = .{ .meta = astDataAllocationTestMeta(), .elements = &tuple_elements } });
    const list_elements = [_]*const ast.Expr{ one, sum, atom_expr };
    const list_expr = try createTestExpr(alloc, .{ .list = .{ .meta = astDataAllocationTestMeta(), .elements = &list_elements } });
    const map_fields = [_]ast.MapField{.{ .key = atom_expr, .value = sum }};
    const map_expr = try createTestExpr(alloc, .{ .map = .{ .meta = astDataAllocationTestMeta(), .fields = &map_fields } });
    const struct_parts = [_]ast.StringId{point_id};
    const struct_fields = [_]ast.StructField{
        .{ .name = x_id, .value = one },
        .{ .name = y_id, .value = sum },
    };
    const struct_expr = try createTestExpr(alloc, .{ .struct_expr = .{
        .meta = astDataAllocationTestMeta(),
        .struct_name = .{ .parts = &struct_parts, .span = astDataAllocationTestMeta().span },
        .update_source = null,
        .fields = &struct_fields,
    } });

    const callee = try createTestExpr(alloc, .{ .var_ref = .{ .meta = astDataAllocationTestMeta(), .name = foo_id } });
    const call_args = [_]*const ast.Expr{ tuple_expr, list_expr, map_expr, struct_expr };
    const root = try createTestExpr(alloc, .{ .call = .{ .meta = astDataAllocationTestMeta(), .callee = callee, .args = &call_args } });

    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseExprToCtValueAllocationFailures,
        .{ &interner, root },
    );
}

fn exercisePatternToCtValueAllocationFailures(
    allocator: Allocator,
    interner: *ast.StringInterner,
    pattern: *const ast.Pattern,
) !void {
    var store = AllocationStore{};
    defer store.deinit(allocator);

    const value = try patternToCtValue(allocator, interner, &store, pattern);
    defer deinitTemporaryCtValue(allocator, &store, value);

    try std.testing.expect(value == .tuple);
}

test "patternToCtValue cleans temporary CtValues on allocation failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    const value_id = try interner.intern("value");
    const key_id = try interner.intern("key");
    const point_id = try interner.intern("Point");
    const x_id = try interner.intern("x");

    const key_expr = try createTestExpr(alloc, .{ .atom_literal = .{ .meta = astDataAllocationTestMeta(), .value = key_id } });
    const bind_pattern = try createTestPattern(alloc, .{ .bind = .{ .meta = astDataAllocationTestMeta(), .name = value_id } });
    const wildcard_pattern = try createTestPattern(alloc, .{ .wildcard = .{ .meta = astDataAllocationTestMeta() } });
    const literal_pattern = try createTestPattern(alloc, .{ .literal = .{ .int = .{ .meta = astDataAllocationTestMeta(), .value = 7 } } });
    const cons_heads = [_]*const ast.Pattern{bind_pattern};
    const cons_pattern = try createTestPattern(alloc, .{ .list_cons = .{ .meta = astDataAllocationTestMeta(), .heads = &cons_heads, .tail = wildcard_pattern } });
    const map_fields = [_]ast.MapPatternField{.{ .key = key_expr, .value = literal_pattern }};
    const map_pattern = try createTestPattern(alloc, .{ .map = .{ .meta = astDataAllocationTestMeta(), .fields = &map_fields } });
    const struct_parts = [_]ast.StringId{point_id};
    const struct_fields = [_]ast.StructPatternField{.{ .name = x_id, .pattern = cons_pattern }};
    const struct_pattern = try createTestPattern(alloc, .{ .struct_pattern = .{
        .meta = astDataAllocationTestMeta(),
        .struct_name = .{ .parts = &struct_parts, .span = astDataAllocationTestMeta().span },
        .fields = &struct_fields,
    } });
    const tuple_elements = [_]*const ast.Pattern{ struct_pattern, map_pattern };
    const root = try createTestPattern(alloc, .{ .tuple = .{ .meta = astDataAllocationTestMeta(), .elements = &tuple_elements } });

    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exercisePatternToCtValueAllocationFailures,
        .{ &interner, root },
    );
}

fn exerciseDeclarationCtValueAllocationFailures(
    allocator: Allocator,
    interner: *ast.StringInterner,
    function_decl: *const ast.FunctionDecl,
    struct_decl: *const ast.StructDecl,
    union_decl: *const ast.UnionDecl,
    alias_decl: *const ast.AliasDecl,
) !void {
    var store = AllocationStore{};
    defer store.deinit(allocator);

    const function_value = try functionDeclToCtValue(allocator, interner, &store, "fn", function_decl);
    defer deinitTemporaryCtValue(allocator, &store, function_value);

    const struct_value = try structDeclToCtValue(allocator, interner, &store, struct_decl);
    defer deinitTemporaryCtValue(allocator, &store, struct_value);

    const union_value = try structItemToCtValue(allocator, interner, &store, .{ .union_decl = union_decl });
    defer deinitTemporaryCtValue(allocator, &store, union_value);

    const alias_value = try structItemToCtValue(allocator, interner, &store, .{ .alias_decl = alias_decl });
    defer deinitTemporaryCtValue(allocator, &store, alias_value);

    try std.testing.expect(function_value == .tuple);
    try std.testing.expect(struct_value == .tuple);
    try std.testing.expect(union_value == .tuple);
    try std.testing.expect(alias_value == .tuple);
}

test "declaration CtValue encoders clean temporaries on allocation failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    const generated_id = try interner.intern("generated");
    const value_id = try interner.intern("value");
    const output_id = try interner.intern("output");
    const i64_id = try interner.intern("i64");
    const string_id = try interner.intern("String");
    const box_id = try interner.intern("Box");
    const result_id = try interner.intern("Result");
    const ok_id = try interner.intern("Ok");
    const none_id = try interner.intern("None");
    const alias_target_id = try interner.intern("AliasTarget");
    const alias_name_id = try interner.intern("AliasName");

    const i64_type = try createTestTypeExpr(alloc, .{ .name = .{ .meta = astDataAllocationTestMeta(), .name = i64_id, .args = &.{} } });
    const string_type = try createTestTypeExpr(alloc, .{ .name = .{ .meta = astDataAllocationTestMeta(), .name = string_id, .args = &.{} } });
    const list_type = try createTestTypeExpr(alloc, .{ .list = .{ .meta = astDataAllocationTestMeta(), .element = i64_type } });
    const map_type_fields = [_]ast.TypeMapField{.{ .key = string_type, .value = i64_type }};
    const map_type = try createTestTypeExpr(alloc, .{ .map = .{ .meta = astDataAllocationTestMeta(), .fields = &map_type_fields } });
    const function_type_params = [_]*const ast.TypeExpr{list_type};
    const function_type_ownerships = [_]ast.Ownership{.shared};
    const function_type_ownerships_explicit = [_]bool{false};
    const function_type = try createTestTypeExpr(alloc, .{ .function = .{
        .meta = astDataAllocationTestMeta(),
        .params = &function_type_params,
        .param_ownerships = &function_type_ownerships,
        .param_ownerships_explicit = &function_type_ownerships_explicit,
        .return_type = map_type,
    } });

    const param_pattern = try createTestPattern(alloc, .{ .bind = .{ .meta = astDataAllocationTestMeta(), .name = value_id } });
    const params = [_]ast.Param{.{ .meta = astDataAllocationTestMeta(), .pattern = param_pattern, .type_annotation = function_type }};
    const output_pattern = try createTestPattern(alloc, .{ .bind = .{ .meta = astDataAllocationTestMeta(), .name = output_id } });
    const body_value = try createTestExpr(alloc, .{ .int_literal = .{ .meta = astDataAllocationTestMeta(), .value = 42 } });
    const assignment = try alloc.create(ast.Assignment);
    assignment.* = .{ .meta = astDataAllocationTestMeta(), .pattern = output_pattern, .value = body_value };
    const body_stmts = [_]ast.Stmt{ .{ .assignment = assignment }, .{ .expr = body_value } };
    const clauses = [_]ast.FunctionClause{.{
        .meta = astDataAllocationTestMeta(),
        .params = &params,
        .return_type = map_type,
        .refinement = body_value,
        .type_bounds = &.{},
        .body = &body_stmts,
    }};
    const function_decl = try alloc.create(ast.FunctionDecl);
    function_decl.* = .{
        .meta = astDataAllocationTestMeta(),
        .name = generated_id,
        .clauses = &clauses,
        .visibility = .public,
    };

    const struct_parts = [_]ast.StringId{box_id};
    const struct_fields = [_]ast.StructFieldDecl{.{
        .meta = astDataAllocationTestMeta(),
        .name = value_id,
        .type_expr = function_type,
        .default = body_value,
    }};
    const union_variants = [_]ast.UnionVariant{
        .{ .meta = astDataAllocationTestMeta(), .name = ok_id, .type_expr = i64_type },
        .{ .meta = astDataAllocationTestMeta(), .name = none_id },
    };
    const union_decl = try alloc.create(ast.UnionDecl);
    union_decl.* = .{
        .meta = astDataAllocationTestMeta(),
        .name = result_id,
        .variants = &union_variants,
    };
    const struct_items = [_]ast.StructItem{ .{ .function = function_decl }, .{ .union_decl = union_decl } };
    const struct_decl = try alloc.create(ast.StructDecl);
    struct_decl.* = .{
        .meta = astDataAllocationTestMeta(),
        .name = .{ .parts = &struct_parts, .span = astDataAllocationTestMeta().span },
        .items = &struct_items,
        .fields = &struct_fields,
    };

    const alias_target_parts = [_]ast.StringId{alias_target_id};
    const alias_name_parts = [_]ast.StringId{alias_name_id};
    const alias_decl = try alloc.create(ast.AliasDecl);
    alias_decl.* = .{
        .meta = astDataAllocationTestMeta(),
        .struct_path = .{ .parts = &alias_target_parts, .span = astDataAllocationTestMeta().span },
        .as_name = .{ .parts = &alias_name_parts, .span = astDataAllocationTestMeta().span },
    };

    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseDeclarationCtValueAllocationFailures,
        .{ &interner, function_decl, struct_decl, union_decl, alias_decl },
    );
}

fn wrappedIntCtForDecodedAstFailureTest(
    alloc: Allocator,
    store: *AllocationStore,
    value: i64,
) !CtValue {
    return makeTuple3(alloc, store, .{ .int = value }, try emptyList(alloc, store), .nil);
}

fn wrappedAtomCtForDecodedAstFailureTest(
    alloc: Allocator,
    store: *AllocationStore,
    value: []const u8,
) !CtValue {
    return makeTuple3(alloc, store, .{ .atom = value }, try emptyList(alloc, store), .nil);
}

fn makeDecodedExprFailureCtValue(
    alloc: Allocator,
    store: *AllocationStore,
) !CtValue {
    const one = try wrappedIntCtForDecodedAstFailureTest(alloc, store, 1);
    const two = try wrappedIntCtForDecodedAstFailureTest(alloc, store, 2);
    const tuple_args = try makeList(alloc, store, &.{ one, two });
    const tuple_expr = try makeTuple3(alloc, store, .{ .atom = "{}" }, try emptyList(alloc, store), tuple_args);
    const field_pair = try makeTuple2(alloc, store, .{ .atom = "x" }, tuple_expr);
    const field_pairs = try makeList(alloc, store, &.{field_pair});
    const map_node = try makeTuple3(alloc, store, .{ .atom = "%{}" }, try emptyList(alloc, store), field_pairs);
    const name_parts = try makeList(alloc, store, &.{.{ .atom = "Point" }});
    const struct_args = try makeList(alloc, store, &.{ name_parts, map_node, .nil });
    const struct_expr = try makeTuple3(alloc, store, .{ .atom = "%" }, try emptyList(alloc, store), struct_args);
    const block = try makeTuple3(alloc, store, .{ .atom = "__block__" }, try emptyList(alloc, store), try makeList(alloc, store, &.{struct_expr}));
    const do_pair = try makeKeywordPair(alloc, store, "do", block);
    const kw = try makeList(alloc, store, &.{do_pair});
    return makeTuple3(alloc, store, .{ .atom = "if" }, try emptyList(alloc, store), try makeList(alloc, store, &.{ .{ .bool_val = true }, kw }));
}

fn makeDecodedStmtFailureCtValue(
    alloc: Allocator,
    store: *AllocationStore,
) !CtValue {
    const bind_x = try wrappedAtomCtForDecodedAstFailureTest(alloc, store, "x");
    const bind_y = try wrappedAtomCtForDecodedAstFailureTest(alloc, store, "y");
    const pattern_tuple = try makeTuple3(alloc, store, .{ .atom = "{}" }, try emptyList(alloc, store), try makeList(alloc, store, &.{ bind_x, bind_y }));
    const value_list = try makeList(alloc, store, &.{
        try wrappedIntCtForDecodedAstFailureTest(alloc, store, 10),
        try wrappedIntCtForDecodedAstFailureTest(alloc, store, 20),
    });
    return makeTuple3(alloc, store, .{ .atom = "=" }, try emptyList(alloc, store), try makeList(alloc, store, &.{ pattern_tuple, value_list }));
}

fn makeDecodedPatternFailureCtValue(
    alloc: Allocator,
    store: *AllocationStore,
) !CtValue {
    const head_one = try wrappedAtomCtForDecodedAstFailureTest(alloc, store, "head");
    const head_two = try wrappedIntCtForDecodedAstFailureTest(alloc, store, 7);
    const tail = try wrappedAtomCtForDecodedAstFailureTest(alloc, store, "tail");
    const list_cons = try makeTuple3(
        alloc,
        store,
        .{ .atom = "|" },
        try emptyList(alloc, store),
        try makeList(alloc, store, &.{ try makeList(alloc, store, &.{ head_one, head_two }), tail }),
    );
    const aliases = try makeTuple3(
        alloc,
        store,
        .{ .atom = "__aliases__" },
        try emptyList(alloc, store),
        try makeList(alloc, store, &.{.{ .atom = "Option" }}),
    );
    const field_pair = try makeTuple2(alloc, store, .{ .atom = "value" }, list_cons);
    const map_node = try makeTuple3(alloc, store, .{ .atom = "%{}" }, try emptyList(alloc, store), try makeList(alloc, store, &.{field_pair}));
    return makeTuple3(alloc, store, .{ .atom = "%" }, try emptyList(alloc, store), try makeList(alloc, store, &.{ aliases, map_node }));
}

fn makeDecodedTypeFailureCtValue(
    alloc: Allocator,
    store: *AllocationStore,
) !CtValue {
    const tuple_type = try makeTuple3(
        alloc,
        store,
        .{ .atom = "tuple" },
        try emptyList(alloc, store),
        try makeList(alloc, store, &.{ .{ .atom = "i64" }, .{ .atom = "String" } }),
    );
    const map_field = try makeTuple2(alloc, store, .{ .atom = "String" }, .{ .atom = "i64" });
    const map_type = try makeTuple3(alloc, store, .{ .atom = "map" }, try emptyList(alloc, store), try makeList(alloc, store, &.{map_field}));
    const list_type = try makeTuple3(alloc, store, .{ .atom = "list" }, try emptyList(alloc, store), try makeList(alloc, store, &.{.{ .atom = "Bool" }}));
    const union_type = try makeTuple3(alloc, store, .{ .atom = "union_type" }, try emptyList(alloc, store), try makeList(alloc, store, &.{ list_type, .{ .atom = "Never" } }));
    return makeTuple3(alloc, store, .{ .atom = "fn_type" }, try emptyList(alloc, store), try makeList(alloc, store, &.{ try makeList(alloc, store, &.{ tuple_type, map_type }), union_type }));
}

fn exerciseDecodedExprAllocationFailures(allocator: Allocator, value: CtValue) !void {
    var interner = ast.StringInterner.init(allocator);
    defer interner.deinit();

    const decoded = try ctValueToExpr(allocator, &interner, value);
    defer deinitDecodedExpr(allocator, decoded);

    try std.testing.expect(decoded.* == .if_expr);
}

fn exerciseDecodedStmtAllocationFailures(allocator: Allocator, value: CtValue) !void {
    var interner = ast.StringInterner.init(allocator);
    defer interner.deinit();

    const decoded = try ctValueToStmt(allocator, &interner, value);
    defer deinitDecodedStmt(allocator, decoded);

    try std.testing.expect(decoded == .assignment);
}

fn exerciseDecodedPatternAllocationFailures(allocator: Allocator, value: CtValue) !void {
    var interner = ast.StringInterner.init(allocator);
    defer interner.deinit();

    const decoded = try ctValueToPattern(allocator, &interner, value);
    defer deinitDecodedPattern(allocator, decoded);

    try std.testing.expect(decoded.* == .struct_pattern);
}

fn exerciseDecodedTypeAllocationFailures(allocator: Allocator, value: CtValue) !void {
    var interner = ast.StringInterner.init(allocator);
    defer interner.deinit();

    const decoded = try ctValueToTypeExpr(allocator, &interner, value);
    defer deinitDecodedTypeExpr(allocator, decoded);

    try std.testing.expect(decoded.* == .function);
}

test "decoded AST expression rollback is transactional under allocation failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const value = try makeDecodedExprFailureCtValue(alloc, &store);
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseDecodedExprAllocationFailures,
        .{value},
    );
}

test "decoded AST statement rollback cleans pattern and expression children" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const value = try makeDecodedStmtFailureCtValue(alloc, &store);
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseDecodedStmtAllocationFailures,
        .{value},
    );
}

test "decoded AST pattern rollback cleans nested child fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const value = try makeDecodedPatternFailureCtValue(alloc, &store);
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseDecodedPatternAllocationFailures,
        .{value},
    );
}

test "decoded AST type rollback cleans params, fields, members, and return type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const value = try makeDecodedTypeFailureCtValue(alloc, &store);
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseDecodedTypeAllocationFailures,
        .{value},
    );
}

test "integer literal to CtValue" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const expr = try alloc.create(ast.Expr);
    expr.* = .{ .int_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = 42 } };

    const result = try exprToCtValue(alloc, &interner, &store, expr);

    // Should be a 3-tuple: {42, [], nil}
    try std.testing.expect(result == .tuple);
    try std.testing.expectEqual(@as(usize, 3), result.tuple.elems.len);
    try std.testing.expect(result.tuple.elems[0] == .int);
    try std.testing.expectEqual(@as(i64, 42), result.tuple.elems[0].int);
    try std.testing.expect(result.tuple.elems[1] == .list); // metadata
    try std.testing.expect(result.tuple.elems[2] == .nil);
}

test "variable to CtValue" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const name = try interner.intern("x");
    const expr = try alloc.create(ast.Expr);
    expr.* = .{ .var_ref = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .name = name } };

    const result = try exprToCtValue(alloc, &interner, &store, expr);

    // Should be {:x, [], nil}
    try std.testing.expect(result == .tuple);
    try std.testing.expectEqual(@as(usize, 3), result.tuple.elems.len);
    try std.testing.expect(result.tuple.elems[0] == .atom);
    try std.testing.expect(std.mem.eql(u8, result.tuple.elems[0].atom, "x"));
    try std.testing.expect(result.tuple.elems[2] == .nil);
}

test "binary op to CtValue" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const lhs = try alloc.create(ast.Expr);
    lhs.* = .{ .int_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = 1 } };
    const rhs = try alloc.create(ast.Expr);
    rhs.* = .{ .int_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = 2 } };

    const expr = try alloc.create(ast.Expr);
    expr.* = .{ .binary_op = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .op = .add,
        .lhs = lhs,
        .rhs = rhs,
    } };

    const result = try exprToCtValue(alloc, &interner, &store, expr);

    // Should be {:+, [], [{1, [], nil}, {2, [], nil}]}
    try std.testing.expect(result == .tuple);
    try std.testing.expectEqual(@as(usize, 3), result.tuple.elems.len);
    try std.testing.expect(result.tuple.elems[0] == .atom);
    try std.testing.expect(std.mem.eql(u8, result.tuple.elems[0].atom, "+"));
    try std.testing.expect(result.tuple.elems[2] == .list);
    try std.testing.expectEqual(@as(usize, 2), result.tuple.elems[2].list.elems.len);

    // Left operand: {1, [], nil}
    const left = result.tuple.elems[2].list.elems[0];
    try std.testing.expect(left == .tuple);
    try std.testing.expect(left.tuple.elems[0] == .int);
    try std.testing.expectEqual(@as(i64, 1), left.tuple.elems[0].int);
}

test "atom literal to CtValue" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const name = try interner.intern("ok");
    const expr = try alloc.create(ast.Expr);
    expr.* = .{ .atom_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = name } };

    const result = try exprToCtValue(alloc, &interner, &store, expr);

    // Should be {":ok", [], nil} — atoms are prefixed with ":" in CtValue
    try std.testing.expect(result == .tuple);
    try std.testing.expect(result.tuple.elems[0] == .atom);
    try std.testing.expect(std.mem.eql(u8, result.tuple.elems[0].atom, ":ok"));
    try std.testing.expect(result.tuple.elems[2] == .nil);
}

test "bool literal to CtValue" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const expr = try alloc.create(ast.Expr);
    expr.* = .{ .bool_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = true } };

    const result = try exprToCtValue(alloc, &interner, &store, expr);

    // Should be {true, [], nil}
    try std.testing.expect(result == .tuple);
    try std.testing.expect(result.tuple.elems[0] == .bool_val);
    try std.testing.expect(result.tuple.elems[0].bool_val == true);
    try std.testing.expect(result.tuple.elems[2] == .nil);
}

test "pipe to CtValue" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const lhs = try alloc.create(ast.Expr);
    lhs.* = .{ .int_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = 5 } };
    const callee = try alloc.create(ast.Expr);
    const foo_name = try interner.intern("foo");
    callee.* = .{ .var_ref = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .name = foo_name } };
    const rhs = try alloc.create(ast.Expr);
    rhs.* = .{ .call = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .callee = callee, .args = &.{} } };

    const expr = try alloc.create(ast.Expr);
    expr.* = .{ .pipe = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .lhs = lhs, .rhs = rhs } };

    const result = try exprToCtValue(alloc, &interner, &store, expr);

    // Should be {:|>, [], [{5, [], nil}, {:foo, [], []}]}
    try std.testing.expect(result == .tuple);
    try std.testing.expect(result.tuple.elems[0] == .atom);
    try std.testing.expect(std.mem.eql(u8, result.tuple.elems[0].atom, "|>"));
    try std.testing.expect(result.tuple.elems[2] == .list);
    try std.testing.expectEqual(@as(usize, 2), result.tuple.elems[2].list.elems.len);
}

// ============================================================
// Round-trip tests: exprToCtValue → ctValueToExpr
// ============================================================

test "round-trip: integer literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .int_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = 99 } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .int_literal);
    try std.testing.expectEqual(@as(i64, 99), back.int_literal.value);
}

test "round-trip: string literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const sid = try interner.intern("hello");
    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .string_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = sid } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .string_literal);
    try std.testing.expect(std.mem.eql(u8, interner.get(back.string_literal.value), "hello"));
}

test "round-trip: variable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const name = try interner.intern("my_var");
    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .var_ref = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .name = name } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .var_ref);
    try std.testing.expect(std.mem.eql(u8, interner.get(back.var_ref.name), "my_var"));
}

test "round-trip: binary op (add)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const lhs = try alloc.create(ast.Expr);
    lhs.* = .{ .int_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = 3 } };
    const rhs = try alloc.create(ast.Expr);
    rhs.* = .{ .int_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = 4 } };
    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .binary_op = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .op = .add, .lhs = lhs, .rhs = rhs } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .binary_op);
    try std.testing.expect(back.binary_op.op == .add);
    try std.testing.expect(back.binary_op.lhs.* == .int_literal);
    try std.testing.expectEqual(@as(i64, 3), back.binary_op.lhs.int_literal.value);
    try std.testing.expect(back.binary_op.rhs.* == .int_literal);
    try std.testing.expectEqual(@as(i64, 4), back.binary_op.rhs.int_literal.value);
}

test "round-trip: function call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const callee = try alloc.create(ast.Expr);
    const foo = try interner.intern("foo");
    callee.* = .{ .var_ref = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .name = foo } };
    const arg1 = try alloc.create(ast.Expr);
    arg1.* = .{ .int_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = 42 } };

    const args = try alloc.alloc(*const ast.Expr, 1);
    args[0] = arg1;

    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .call = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .callee = callee, .args = args } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .call);
    try std.testing.expect(back.call.callee.* == .var_ref);
    try std.testing.expect(std.mem.eql(u8, interner.get(back.call.callee.var_ref.name), "foo"));
    try std.testing.expectEqual(@as(usize, 1), back.call.args.len);
    try std.testing.expect(back.call.args[0].* == .int_literal);
    try std.testing.expectEqual(@as(i64, 42), back.call.args[0].int_literal.value);
}

fn makeIdentifierCtForScopeTransformTest(
    alloc: Allocator,
    store: *AllocationStore,
    name: []const u8,
) !CtValue {
    const empty_meta = try emptyList(alloc, store);
    return makeTuple3(alloc, store, .{ .atom = name }, empty_meta, .nil);
}

fn wrapCtInNestedListsForScopeTransformTest(
    alloc: Allocator,
    store: *AllocationStore,
    leaf: CtValue,
    depth: usize,
) !CtValue {
    var current = leaf;
    for (0..depth) |_| {
        current = try makeList(alloc, store, &.{current});
    }
    return current;
}

test "identifier scope transform handles deeply nested macro-produced lists iteratively" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const depth: usize = 20_000;
    const identifier = try makeIdentifierCtForScopeTransformTest(alloc, &store, "value");
    const nested = try wrapCtInNestedListsForScopeTransformTest(alloc, &store, identifier, depth);
    const transformed = try addScopeToIdentifiers(alloc, &store, nested, 77);

    var current = transformed;
    for (0..depth) |_| {
        try std.testing.expect(current == .list);
        try std.testing.expectEqual(@as(usize, 1), current.list.elems.len);
        current = current.list.elems[0];
    }

    try std.testing.expect(current == .tuple);
    const meta = try keywordListToMeta(alloc, current.tuple.elems[1]);
    try std.testing.expect(meta.scopes.contains(77));
}

test "identifier scope transform returns structured budget exhaustion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const identifier = try makeIdentifierCtForScopeTransformTest(alloc, &store, "value");
    const nested = try wrapCtInNestedListsForScopeTransformTest(alloc, &store, identifier, 4);

    try std.testing.expectError(
        error.StructuralBudgetExceeded,
        transformIdentifierScopesWithBudget(alloc, &store, nested, 77, .add, 2),
    );
}

test "P0-07 R4-F3 scope transform reserves wide fanout before frame spill" {
    const child_count = IDENTIFIER_SCOPE_TRANSFORM_INLINE_STACK_CAPACITY + 1;
    var children: [child_count]CtValue = undefined;
    for (&children) |*child| child.* = .nil;
    const wide_list = CtValue{ .list = .{
        .alloc_id = 0,
        .elems = &children,
    } };

    var no_storage: [0]u8 = .{};
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&no_storage);
    const decode_allocator = fixed_buffer.allocator();
    var store = AllocationStore{};

    try std.testing.expectError(
        error.StructuralBudgetExceeded,
        transformIdentifierScopesWithBudget(
            decode_allocator,
            &store,
            wide_list,
            77,
            .add,
            1,
        ),
    );
}

test "P0-07 R4-F3 scope transform memoizes aliased identifier validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var store = AllocationStore{};
    defer store.deinit(allocator);

    const identifier = try makeIdentifierCtForScopeTransformTest(
        allocator,
        &store,
        "shared_identifier",
    );
    const identifier_count = 128;
    var identifiers: [identifier_count]CtValue = undefined;
    for (&identifiers) |*aliased_identifier| {
        aliased_identifier.* = identifier;
    }
    const aliased_list = CtValue{ .list = .{
        .alloc_id = 0,
        .elems = &identifiers,
    } };

    var validation_count: usize = 0;
    SourceIdentifierSpellingValidationTestProbe.count = &validation_count;
    defer SourceIdentifierSpellingValidationTestProbe.count = null;

    const transformed = try addScopeToIdentifiers(
        allocator,
        &store,
        aliased_list,
        77,
    );
    try std.testing.expect(transformed == .list);
    try std.testing.expectEqual(@as(usize, 1), validation_count);
}

test "P0-07 R4-F3 scope transforms preserve private codec wrapper metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var store = AllocationStore{};
    defer store.deinit(allocator);

    const payload_metadata = try emptyList(allocator, &store);
    const segment_metadata = try metaToList(
        allocator,
        &store,
        .{ .span = .{ .start = 4, .end = 8 } },
        null,
    );
    const interpolation_metadata = try metaToList(
        allocator,
        &store,
        .{ .span = .{ .start = 10, .end = 18 } },
        null,
    );
    const size_identifier = try makeIdentifierCtForScopeTransformTest(
        allocator,
        &store,
        "length",
    );
    const segment_fields = [_]CtValue{
        .{ .atom = "value" },
        .{ .string = "payload" },
        .{ .atom = "string" },
        .{ .atom = "big" },
        size_identifier,
    };
    const wrappers = [_]CtValue{
        try makeTuple3(
            allocator,
            &store,
            .{ .atom = "$binary_payload" },
            payload_metadata,
            .nil,
        ),
        try makeTuple3(
            allocator,
            &store,
            .{ .atom = "$binary_segment" },
            segment_metadata,
            try makeList(allocator, &store, &segment_fields),
        ),
        try makeTuple3(
            allocator,
            &store,
            .{ .atom = "$interpolation_literal" },
            interpolation_metadata,
            .{ .string = "literal" },
        ),
    };
    const value = try makeList(allocator, &store, &wrappers);
    const expected_metadata_ids = [_]AllocId{
        payload_metadata.list.alloc_id,
        segment_metadata.list.alloc_id,
        interpolation_metadata.list.alloc_id,
    };

    var all_wrapper_metadata_preserved = true;
    for ([_]ScopeOp{ .add, .flip }) |op| {
        const transformed = try transformIdentifierScopesWithBudget(
            allocator,
            &store,
            value,
            91,
            op,
            64,
        );
        try std.testing.expect(transformed == .list);
        try std.testing.expectEqual(
            @as(usize, wrappers.len),
            transformed.list.elems.len,
        );
        for (transformed.list.elems, expected_metadata_ids) |wrapper, expected_metadata_id| {
            try std.testing.expect(wrapper == .tuple);
            const transformed_metadata = wrapper.tuple.elems[1];
            try std.testing.expect(transformed_metadata == .list);
            all_wrapper_metadata_preserved = all_wrapper_metadata_preserved and
                transformed_metadata.list.alloc_id == expected_metadata_id;
        }

        const transformed_segment_fields = transformed.list.elems[1]
            .tuple.elems[2];
        try std.testing.expect(transformed_segment_fields == .list);
        const transformed_size_identifier = transformed_segment_fields
            .list.elems[4];
        try std.testing.expect(transformed_size_identifier == .tuple);
        var transformed_identifier_metadata = try keywordListToMeta(
            allocator,
            transformed_size_identifier.tuple.elems[1],
        );
        defer transformed_identifier_metadata.scopes.deinit(allocator);
        try std.testing.expect(
            transformed_identifier_metadata.scopes.contains(91),
        );
    }

    try std.testing.expect(all_wrapper_metadata_preserved);
}

test "P0-07 R4-F3 scope transform shares one metadata structural budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var store = AllocationStore{};
    defer store.deinit(allocator);

    const encoded_scope_count = 32;
    var encoded_scopes: [encoded_scope_count]CtValue = undefined;
    for (&encoded_scopes, 0..) |*encoded_scope, index| {
        encoded_scope.* = .{ .int = @intCast(index + 1) };
    }
    const scope_pair_fields = [_]CtValue{
        .{ .atom = "scopes" },
        .{ .list = .{ .alloc_id = 0, .elems = &encoded_scopes } },
    };
    const metadata_fields = [_]CtValue{.{ .tuple = .{
        .alloc_id = 0,
        .elems = &scope_pair_fields,
    } }};
    const shared_metadata = CtValue{ .list = .{
        .alloc_id = 0,
        .elems = &metadata_fields,
    } };
    const first_identifier_fields = [_]CtValue{
        .{ .atom = "first" },
        shared_metadata,
        .nil,
    };
    const second_identifier_fields = [_]CtValue{
        .{ .atom = "second" },
        shared_metadata,
        .nil,
    };
    const identifiers = [_]CtValue{
        .{ .tuple = .{
            .alloc_id = 0,
            .elems = &first_identifier_fields,
        } },
        .{ .tuple = .{
            .alloc_id = 0,
            .elems = &second_identifier_fields,
        } },
    };
    const value = CtValue{ .list = .{
        .alloc_id = 0,
        .elems = &identifiers,
    } };

    try std.testing.expectError(
        error.StructuralBudgetExceeded,
        transformIdentifierScopesWithBudget(
            allocator,
            &store,
            value,
            91,
            .add,
            identifiers.len + 1,
        ),
    );
}

test "P0-07 R4-F3 metadata preflight honors budget before malformed tail" {
    const encoded_scopes = [_]CtValue{
        .{ .int = 1 },
        .{ .int = 2 },
        .{ .int = 3 },
        .{ .atom = "malformed" },
    };
    const scope_pair_fields = [_]CtValue{
        .{ .atom = "scopes" },
        .{ .list = .{ .alloc_id = 0, .elems = &encoded_scopes } },
    };
    const metadata_fields = [_]CtValue{.{ .tuple = .{
        .alloc_id = 0,
        .elems = &scope_pair_fields,
    } }};
    const encoded_metadata = CtValue{ .list = .{
        .alloc_id = 0,
        .elems = &metadata_fields,
    } };
    var budget = CtValueDecodeBudget.init(100, 3);

    try std.testing.expectError(
        error.StructuralBudgetExceeded,
        keywordListToMetaBudgeted(
            std.testing.allocator,
            encoded_metadata,
            &budget,
        ),
    );
}

test "P0-07 R4-F3 metadata rejects invalid scope before reserving its tail" {
    const encoded_scope_count = 64;
    var encoded_scopes: [encoded_scope_count]CtValue = undefined;
    encoded_scopes[0] = .{ .int = -1 };
    for (encoded_scopes[1..], 1..) |*encoded_scope, index| {
        encoded_scope.* = .{ .int = @intCast(index) };
    }
    const scope_pair_fields = [_]CtValue{
        .{ .atom = "scopes" },
        .{ .list = .{ .alloc_id = 0, .elems = &encoded_scopes } },
    };
    const metadata_fields = [_]CtValue{.{ .tuple = .{
        .alloc_id = 0,
        .elems = &scope_pair_fields,
    } }};
    const encoded_metadata = CtValue{ .list = .{
        .alloc_id = 0,
        .elems = &metadata_fields,
    } };
    var no_storage: [0]u8 = .{};
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&no_storage);
    var budget = CtValueDecodeBudget.default();

    try std.testing.expectError(
        error.InvalidCtValueInteger,
        keywordListToMetaBudgeted(
            fixed_buffer.allocator(),
            encoded_metadata,
            &budget,
        ),
    );
}

fn makeNestedTypeListCtForDecodeTest(
    alloc: Allocator,
    store: *AllocationStore,
    leaf: CtValue,
    depth: usize,
) !CtValue {
    var current = leaf;
    for (0..depth) |_| {
        current = try makeTuple3(
            alloc,
            store,
            .{ .atom = "list" },
            try emptyList(alloc, store),
            try makeList(alloc, store, &.{current}),
        );
    }
    return current;
}

fn makeFunctionStructItemCtForDecodeTest(
    alloc: Allocator,
    store: *AllocationStore,
    return_type: CtValue,
) !CtValue {
    const params = try emptyList(alloc, store);
    const head = try makeTuple3(alloc, store, .{ .atom = "generated" }, try emptyList(alloc, store), params);
    const return_pair = try makeKeywordPair(alloc, store, "return", return_type);
    const opts = try makeList(alloc, store, &.{return_pair});
    const clause_args = try makeList(alloc, store, &.{ head, opts });
    const clause = try makeTuple3(alloc, store, .{ .atom = "->" }, try emptyList(alloc, store), clause_args);
    return makeTuple3(alloc, store, .{ .atom = "fn" }, try emptyList(alloc, store), try makeList(alloc, store, &.{clause}));
}

test "ctValueToExpr returns structured budget exhaustion for deeply nested CtValues" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const nested = try wrapCtInNestedListsForScopeTransformTest(alloc, &store, .{ .int = 1 }, 5);
    var budget = CtValueDecodeBudget.init(3, 100);
    try std.testing.expectError(
        error.StructuralBudgetExceeded,
        ctValueToExprBudgeted(alloc, &interner, nested, &budget),
    );
}

test "ctValueToStmt returns structured budget exhaustion for deeply nested CtValues" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const target = try makeIdentifierCtForScopeTransformTest(alloc, &store, "value");
    const nested_value = try wrapCtInNestedListsForScopeTransformTest(alloc, &store, .{ .int = 1 }, 5);
    const assignment_args = try makeList(alloc, &store, &.{ target, nested_value });
    const assignment = try makeTuple3(alloc, &store, .{ .atom = "=" }, try emptyList(alloc, &store), assignment_args);

    var budget = CtValueDecodeBudget.init(4, 100);
    try std.testing.expectError(
        error.StructuralBudgetExceeded,
        ctValueToStmtBudgeted(alloc, &interner, assignment, &budget),
    );
}

test "ctValueToPattern returns structured budget exhaustion for deeply nested CtValues" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const leaf = try makeTuple3(alloc, &store, .{ .int = 1 }, try emptyList(alloc, &store), .nil);
    const nested = try wrapCtInNestedListsForScopeTransformTest(alloc, &store, leaf, 5);
    var budget = CtValueDecodeBudget.init(3, 100);
    try std.testing.expectError(
        error.StructuralBudgetExceeded,
        ctValueToPatternBudgeted(alloc, &interner, nested, &budget),
    );
}

test "ctValueToTypeExpr returns structured budget exhaustion for deeply nested CtValues" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const nested = try makeNestedTypeListCtForDecodeTest(alloc, &store, .{ .atom = "i64" }, 5);
    var budget = CtValueDecodeBudget.init(3, 100);
    try std.testing.expectError(
        error.StructuralBudgetExceeded,
        ctValueToTypeExprBudgeted(alloc, &interner, nested, &budget),
    );
}

test "ctValueToStructItem returns structured budget exhaustion for deeply nested CtValues" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const return_type = try makeNestedTypeListCtForDecodeTest(alloc, &store, .{ .atom = "i64" }, 5);
    const function_item = try makeFunctionStructItemCtForDecodeTest(alloc, &store, return_type);
    var budget = CtValueDecodeBudget.init(4, 100);
    try std.testing.expectError(
        error.StructuralBudgetExceeded,
        ctValueToStructItemBudgeted(alloc, &interner, function_item, &budget),
    );
}

test "CtValue decode returns structured budget exhaustion when node budget is exhausted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const wide = try makeList(alloc, &store, &.{
        .{ .int = 1 },
        .{ .int = 2 },
        .{ .int = 3 },
        .{ .int = 4 },
    });
    var budget = CtValueDecodeBudget.init(100, 3);
    try std.testing.expectError(
        error.StructuralBudgetExceeded,
        ctValueToExprBudgeted(alloc, &interner, wide, &budget),
    );
}

test "CtValue decode budget preserves normal expression decoding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    defer store.deinit(alloc);

    const nested = try makeList(alloc, &store, &.{.{ .int = 2 }});
    const value = try makeList(alloc, &store, &.{ .{ .int = 1 }, nested });
    var budget = CtValueDecodeBudget.init(16, 64);
    const decoded = try ctValueToExprBudgeted(alloc, &interner, value, &budget);

    try std.testing.expect(decoded.* == .list);
    try std.testing.expectEqual(@as(usize, 2), decoded.list.elements.len);
    try std.testing.expect(decoded.list.elements[0].* == .int_literal);
    try std.testing.expectEqual(@as(i64, 1), decoded.list.elements[0].int_literal.value);
    try std.testing.expect(decoded.list.elements[1].* == .list);
}

test "round-trip: bool literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .bool_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = true } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .bool_literal);
    try std.testing.expect(back.bool_literal.value == true);
}

test "round-trip: NodeMeta.scopes survives CtValue conversion" {
    // Hygiene scope sets must round-trip through quote substitution so
    // identifiers preserve their Flatt-2016 marks across macro expansion.
    // Empty sets stay empty; populated sets retain identity (member set
    // equality, sorted invariant intact).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    var scopes: scope_mod.ScopeSet = .empty;
    try scopes.add(alloc, 5);
    try scopes.add(alloc, 1);
    try scopes.add(alloc, 3);
    // After adds the set is {1, 3, 5} in sorted order.

    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .int_literal = .{
        .meta = .{
            .span = .{ .start = 100, .end = 102, .line = 4, .col = 9, .source_id = null },
            .scopes = scopes,
        },
        .value = 7,
    } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .int_literal);
    const got = back.int_literal.meta.scopes;
    try std.testing.expectEqual(@as(usize, 3), got.len());
    try std.testing.expect(got.contains(1));
    try std.testing.expect(got.contains(3));
    try std.testing.expect(got.contains(5));
    try std.testing.expect(!got.contains(2));
    // Sorted invariant: slice is monotonically increasing.
    const slice = got.slice();
    try std.testing.expectEqual(@as(scope_mod.ScopeId, 1), slice[0]);
    try std.testing.expectEqual(@as(scope_mod.ScopeId, 3), slice[1]);
    try std.testing.expectEqual(@as(scope_mod.ScopeId, 5), slice[2]);
}

test "P0-07 R4-F3 scope metadata canonicalizes with one exact allocation" {
    const encoded_scope_count = 64;
    var encoded_scopes: [encoded_scope_count]CtValue = undefined;
    for (&encoded_scopes, 0..) |*encoded_scope, index| {
        const descending_scope: scope_mod.ScopeId = if (index ==
            encoded_scope_count - 1)
            1
        else
            @intCast(encoded_scope_count - 1 - index);
        encoded_scope.* = .{ .int = @intCast(descending_scope) };
    }

    const scope_pair_fields = [_]CtValue{
        .{ .atom = "scopes" },
        .{ .list = .{
            .alloc_id = 0,
            .elems = &encoded_scopes,
        } },
    };
    const metadata_fields = [_]CtValue{.{ .tuple = .{
        .alloc_id = 0,
        .elems = &scope_pair_fields,
    } }};
    const encoded_metadata = CtValue{ .list = .{
        .alloc_id = 0,
        .elems = &metadata_fields,
    } };

    const exact_storage_size = encoded_scope_count *
        @sizeOf(scope_mod.ScopeId);
    var exact_storage: [exact_storage_size]u8 align(@alignOf(scope_mod.ScopeId)) = undefined;
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&exact_storage);
    const allocator = fixed_buffer.allocator();
    var budget = CtValueDecodeBudget.default();

    const decoded = try keywordListToMetaBudgeted(
        allocator,
        encoded_metadata,
        &budget,
    );
    defer deinitDecodedMeta(allocator, decoded);

    try std.testing.expectEqual(
        @as(usize, encoded_scope_count - 1),
        decoded.scopes.len(),
    );
    for (decoded.scopes.slice(), 1..) |scope_id, expected_scope_id| {
        try std.testing.expectEqual(
            @as(scope_mod.ScopeId, @intCast(expected_scope_id)),
            scope_id,
        );
    }
}

test "round-trip: empty NodeMeta.scopes stays empty" {
    // The encoding must omit the `scopes` keyword pair when the set is
    // empty so pre-hygiene CtValues stay byte-compatible (existing
    // equality checks elsewhere in the macro engine compare meta lists
    // structurally).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .int_literal = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .value = 1,
    } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .int_literal);
    try std.testing.expect(back.int_literal.meta.scopes.isEmpty());
}

test "round-trip: span byte offsets and source_id survive CtValue conversion" {
    // Source spans round-trip through CtValue so error reports on
    // macro-rehydrated AST point at the original source location, not
    // line 1 col 0. Before this contract, `keywordListToMeta` zeroed
    // start/end and dropped source_id — every diagnostic emitted on
    // post-fixpoint AST collapsed to the file origin.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .int_literal = .{
        .meta = .{ .span = .{ .start = 142, .end = 145, .line = 7, .col = 12, .source_id = 3 } },
        .value = 42,
    } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .int_literal);
    const span = back.int_literal.meta.span;
    try std.testing.expectEqual(@as(u32, 142), span.start);
    try std.testing.expectEqual(@as(u32, 145), span.end);
    try std.testing.expectEqual(@as(u32, 7), span.line);
    try std.testing.expectEqual(@as(u32, 12), span.col);
    try std.testing.expect(span.source_id != null);
    try std.testing.expectEqual(@as(u32, 3), span.source_id.?);
}

test "round-trip: pin pattern span survives CtValue conversion" {
    // Patterns owe the same round-trip contract as expressions, and used
    // not to honor it. `patternToCtValue` writes the span into the meta
    // keyword list, but `ctValueToPatternBudgeted` ignored `elems[1]` and
    // stamped every rebuilt pattern with `{.start = 0, .end = 0}`.
    //
    // A pin is where that surfaced. When a macro-expanded pin fails to
    // resolve, the collector reports "pinned variable ... not found in
    // scope" at `pin.meta.span` — so a zeroed span sent the diagnostic to
    // offset 0 of whatever source map happened to be current, naming an
    // unrelated stdlib file and no line at all.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const orig = try alloc.create(ast.Pattern);
    orig.* = .{ .pin = .{
        .meta = .{ .span = .{ .start = 142, .end = 145, .line = 7, .col = 12, .source_id = 3 } },
        .name = try interner.intern("expected"),
    } };

    const ct = try patternToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToPattern(alloc, &interner, ct);

    try std.testing.expect(back.* == .pin);
    const span = back.pin.meta.span;
    try std.testing.expectEqual(@as(u32, 142), span.start);
    try std.testing.expectEqual(@as(u32, 145), span.end);
    try std.testing.expectEqual(@as(u32, 7), span.line);
    try std.testing.expectEqual(@as(u32, 12), span.col);
    try std.testing.expect(span.source_id != null);
    try std.testing.expectEqual(@as(u32, 3), span.source_id.?);
}

test "round-trip: bind pattern hygiene scopes survive CtValue conversion" {
    // The same decoder gap dropped `meta.scopes`, which is what Flatt-2016
    // hygiene resolves against. A bind encodes identifier-shaped, so the
    // macro engine's scope walker tags it with the introduction scope on
    // the way out; decoding must hand that set back or the binding is
    // registered as if the macro had never marked it.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    var scopes: scope_mod.ScopeSet = .empty;
    try scopes.add(alloc, 7);
    try scopes.add(alloc, 11);

    const orig = try alloc.create(ast.Pattern);
    orig.* = .{ .bind = .{
        .meta = .{ .span = .{ .start = 20, .end = 28 }, .scopes = scopes },
        .name = try interner.intern("expected"),
    } };

    const ct = try patternToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToPattern(alloc, &interner, ct);

    try std.testing.expect(back.* == .bind);
    try std.testing.expectEqual(@as(u32, 20), back.bind.meta.span.start);
    try std.testing.expectEqualSlices(
        scope_mod.ScopeId,
        &.{ 7, 11 },
        back.bind.meta.scopes.slice(),
    );
}

test "round-trip: an anonymous function's parameters keep pattern, position and hygiene scopes" {
    // A macro receives and returns closures as data. A parameter rebuilt from
    // its name alone could not be destructured, was placed where the closure
    // starts, and lost the marks that tell a macro's variable from its caller's.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try @import("parser.zig").Parser.init(alloc,
        \\pub struct Probe {
        \\  pub fn run() -> fn(i64, {i64, i64}) -> i64 {
        \\    fn(value :: i64, {left, right} :: {i64, i64}) -> i64 { value }
        \\  }
        \\}
    );
    defer parser.deinit();
    const program = try parser.parseProgram();
    const closure = program.structs[0].items[0].function.clauses[0].body.?[0].expr;
    const params = closure.anonymous_function.decl.clauses[0].params;

    var store = AllocationStore{};
    const encoded = try exprToCtValue(alloc, parser.interner, &store, closure);
    const marked = try addScopeToIdentifiers(alloc, &store, encoded, 7);
    const decoded = try ctValueToExpr(alloc, parser.interner, marked);
    const decoded_params = decoded.anonymous_function.decl.clauses[0].params;

    try std.testing.expectEqual(@as(usize, 2), decoded_params.len);
    try std.testing.expect(decoded_params[0].pattern.* == .bind);
    try std.testing.expectEqual(params[0].pattern.bind.name, decoded_params[0].pattern.bind.name);
    try std.testing.expectEqual(params[0].pattern.bind.meta.span, decoded_params[0].pattern.bind.meta.span);
    try std.testing.expectEqualSlices(scope_mod.ScopeId, &.{7}, decoded_params[0].pattern.bind.meta.scopes.slice());
    try std.testing.expect(decoded_params[1].pattern.* == .tuple);
    const right = params[1].pattern.tuple.elements[1].bind;
    const decoded_right = decoded_params[1].pattern.tuple.elements[1].bind;
    try std.testing.expectEqual(right.name, decoded_right.name);
    try std.testing.expectEqual(right.meta.span, decoded_right.meta.span);
}

test "P0-07 R4-F3 binary pattern codec preserves segment and size identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    const length_name = try interner.intern("length");
    const body_name = try interner.intern("body");

    var size_scopes: scope_mod.ScopeSet = .empty;
    try size_scopes.add(alloc, 17);
    try size_scopes.add(alloc, 23);
    const size_meta = ast.NodeMeta{
        .span = .{
            .start = 52,
            .end = 58,
            .line = 4,
            .col = 31,
            .source_id = 9,
        },
        .scopes = size_scopes,
    };

    const length_pattern = try createTestPattern(alloc, .{ .bind = .{
        .meta = .{ .span = .{ .start = 10, .end = 16 } },
        .name = length_name,
    } });
    const body_pattern = try createTestPattern(alloc, .{ .bind = .{
        .meta = .{ .span = .{ .start = 26, .end = 30 } },
        .name = body_name,
    } });
    const segments = [_]ast.BinarySegment{
        .{
            .meta = .{ .span = .{ .start = 10, .end = 20 } },
            .value = .{ .pattern = length_pattern },
            .type_spec = .{ .integer = .{ .signed = false, .bits = 8 } },
            .endianness = .big,
            .size = null,
        },
        .{
            .meta = .{ .span = .{ .start = 26, .end = 59 } },
            .value = .{ .pattern = body_pattern },
            .type_spec = .string,
            .endianness = .big,
            .size = try binarySizeVariableForAstDataTest(
                alloc,
                length_name,
                size_meta,
            ),
        },
    };
    const original = try createTestPattern(alloc, .{ .binary = .{
        .meta = .{ .span = .{ .start = 8, .end = 61 } },
        .segments = &segments,
    } });

    const encoded = try patternToCtValue(alloc, &interner, &store, original);
    const decoded = try ctValueToPattern(alloc, &interner, encoded);
    defer deinitDecodedPattern(alloc, decoded);

    try std.testing.expect(decoded.* == .binary);
    try std.testing.expectEqual(@as(usize, 2), decoded.binary.segments.len);
    const decoded_length = decoded.binary.segments[0];
    const decoded_body = decoded.binary.segments[1];
    try std.testing.expect(decoded_length.value == .pattern);
    try std.testing.expect(decoded_length.value.pattern.* == .bind);
    try std.testing.expectEqual(length_name, decoded_length.value.pattern.bind.name);
    try std.testing.expect(decoded_length.type_spec == .integer);
    try std.testing.expectEqual(@as(u16, 8), decoded_length.type_spec.integer.bits);
    try std.testing.expect(!decoded_length.type_spec.integer.signed);
    try std.testing.expect(decoded_body.value == .pattern);
    try std.testing.expect(decoded_body.value.pattern.* == .bind);
    try std.testing.expectEqual(body_name, decoded_body.value.pattern.bind.name);
    try std.testing.expect(decoded_body.type_spec == .string);
    try std.testing.expectEqual(ast.Endianness.big, decoded_body.endianness);

    const decoded_size = decoded_body.size orelse
        return error.ExpectedBinarySizeVariable;
    switch (decoded_size) {
        .literal => return error.ExpectedBinarySizeVariable,
        .variable => |variable| {
            try std.testing.expectEqual(length_name, variable.name);
            try std.testing.expectEqual(size_meta.span, variable.meta.span);
            try std.testing.expectEqualSlices(
                scope_mod.ScopeId,
                &.{ 17, 23 },
                variable.meta.scopes.slice(),
            );
        },
    }
}

test "P0-07 R4-F3 empty binary encoding uses only final CtValue storage" {
    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();
    var store = AllocationStore{};
    try store.records.ensureTotalCapacityPrecise(std.testing.allocator, 16);
    defer store.deinit(std.testing.allocator);

    var counting_allocator = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{},
    );
    const allocator = counting_allocator.allocator();
    const no_segments = [_]ast.BinarySegment{};
    const binary = ast.Expr{ .binary_literal = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .segments = &no_segments,
    } };

    const encoded = try exprToCtValue(
        allocator,
        &interner,
        &store,
        &binary,
    );
    defer deinitTemporaryCtValue(allocator, &store, encoded);
    try std.testing.expect(encoded == .tuple);
    try std.testing.expectEqual(
        @as(usize, 1),
        encoded.tuple.elems[2].list.elems.len,
    );
    try std.testing.expectEqual(@as(usize, 0), counting_allocator.resize_index);
    try std.testing.expectEqual(@as(usize, 7), counting_allocator.allocations);
}

test "P0-07 R4-F3 binary segment encoding avoids a growable five-field temporary" {
    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();
    var store = AllocationStore{};
    try store.records.ensureTotalCapacityPrecise(std.testing.allocator, 16);
    defer store.deinit(std.testing.allocator);

    const payload_name = try interner.intern("payload");
    const segment = ast.BinarySegment{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .value = .{ .string_literal = payload_name },
        .type_spec = .default,
        .endianness = .big,
        .size = null,
    };
    const segments = [_]ast.BinarySegment{segment};
    const binary = ast.Expr{ .binary_literal = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .segments = &segments,
    } };
    var counting_allocator = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{},
    );
    const allocator = counting_allocator.allocator();

    const encoded = try exprToCtValue(
        allocator,
        &interner,
        &store,
        &binary,
    );
    defer deinitTemporaryCtValue(allocator, &store, encoded);
    try std.testing.expect(encoded == .tuple);
    try std.testing.expectEqual(
        @as(usize, 2),
        encoded.tuple.elems[2].list.elems.len,
    );
    const encoded_segment = encoded.tuple.elems[2].list.elems[1];
    try std.testing.expect(encoded_segment == .tuple);
    try std.testing.expectEqual(
        @as(usize, 5),
        encoded_segment.tuple.elems[2].list.elems.len,
    );
    try std.testing.expectEqual(@as(usize, 0), counting_allocator.resize_index);
    try std.testing.expectEqual(@as(usize, 10), counting_allocator.allocations);
}

test "P0-07 R4-F3 late binary encoding failure has linear cleanup lookups" {
    const segment_count: usize = 64;
    const allocation_record_capacity = segment_count * 16 + 32;

    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();
    const payload_name = try interner.intern("payload");

    var segments: [segment_count]ast.BinarySegment = undefined;
    for (&segments) |*segment| {
        segment.* = .{
            .meta = .{ .span = .{ .start = 0, .end = 0 } },
            .value = .{ .string_literal = payload_name },
            .type_spec = .default,
            .endianness = .big,
            .size = null,
        };
    }
    const binary = ast.Expr{ .binary_literal = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .segments = &segments,
    } };

    const successful_allocation_count = successful: {
        var store = AllocationStore{};
        try store.records.ensureTotalCapacityPrecise(
            std.testing.allocator,
            allocation_record_capacity,
        );
        defer store.deinit(std.testing.allocator);

        var counting_allocator = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{},
        );
        const allocator = counting_allocator.allocator();
        const encoded = try exprToCtValue(
            allocator,
            &interner,
            &store,
            &binary,
        );
        defer deinitTemporaryCtValue(allocator, &store, encoded);
        break :successful counting_allocator.allocations;
    };
    try std.testing.expect(successful_allocation_count > 0);

    var store = AllocationStore{};
    try store.records.ensureTotalCapacityPrecise(
        std.testing.allocator,
        allocation_record_capacity,
    );
    defer store.deinit(std.testing.allocator);
    var failing_allocator = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = successful_allocation_count - 1 },
    );
    const allocator = failing_allocator.allocator();
    var lookup_probe_count: usize = 0;
    ctfe.AllocationClaimTestProbe.inspected_record_count = &lookup_probe_count;
    defer ctfe.AllocationClaimTestProbe.inspected_record_count = null;

    try std.testing.expectError(
        error.OutOfMemory,
        exprToCtValue(allocator, &interner, &store, &binary),
    );
    const allocation_record_count = store.records.items.len;
    try std.testing.expect(allocation_record_count > segment_count);
    try std.testing.expect(
        lookup_probe_count <= allocation_record_count * 4,
    );
}

test "P0-07 R4-F3 cleanup probe counts inspected allocation records" {
    var store = AllocationStore{};
    defer store.deinit(std.testing.allocator);

    for (0..8) |_| {
        _ = try store.alloc(
            std.testing.allocator,
            .list,
            null,
        );
    }

    var inspection_count: usize = 0;
    ctfe.AllocationClaimTestProbe.inspected_record_count = &inspection_count;
    defer ctfe.AllocationClaimTestProbe.inspected_record_count = null;

    try std.testing.expect(!takeTemporaryCtAllocation(&store, 0));
    try std.testing.expectEqual(@as(usize, 0), inspection_count);

    try std.testing.expect(!takeTemporaryCtAllocation(&store, 99));
    try std.testing.expectEqual(@as(usize, 0), inspection_count);

    try std.testing.expect(takeTemporaryCtAllocation(&store, 8));
    try std.testing.expectEqual(@as(usize, 1), inspection_count);

    try std.testing.expect(!takeTemporaryCtAllocation(&store, 8));
    try std.testing.expectEqual(@as(usize, 2), inspection_count);
}

test "P0-07 R4-F3 exact-capacity list transfer shrinks underfilled storage" {
    var store = AllocationStore{};
    defer store.deinit(std.testing.allocator);

    var values = try TemporaryCtValueList.initExactCapacity(
        std.testing.allocator,
        &store,
        2,
    );
    defer values.deinit();

    values.appendAssumeCapacity(.nil);

    const list = try values.toCtListTakingStorage();
    defer deinitTemporaryCtValue(
        std.testing.allocator,
        &store,
        list,
    );

    try std.testing.expect(list == .list);
    try std.testing.expectEqual(
        @as(usize, 1),
        list.list.elems.len,
    );
}

test "P0-07 R4-F3 binary pattern codec rejects expression-valued segments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    var store = AllocationStore{};
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 1 } };

    const value = try allocator.create(ast.Expr);
    value.* = .{ .int_literal = .{ .meta = meta, .value = 42 } };
    const segments = [_]ast.BinarySegment{.{
        .meta = meta,
        .value = .{ .expr = value },
        .type_spec = .default,
        .endianness = .big,
        .size = null,
    }};
    const binary = try allocator.create(ast.Expr);
    binary.* = .{ .binary_literal = .{
        .meta = meta,
        .segments = &segments,
    } };

    const encoded = try exprToCtValue(
        allocator,
        &interner,
        &store,
        binary,
    );
    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToPattern(allocator, &interner, encoded),
    );
}

test "P0-07 R4-F3 binary expression codec rejects pattern-valued segments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    var store = AllocationStore{};
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 1 } };

    const value = try allocator.create(ast.Pattern);
    value.* = .{ .bind = .{
        .meta = meta,
        .name = try interner.intern("captured"),
    } };
    const segments = [_]ast.BinarySegment{.{
        .meta = meta,
        .value = .{ .pattern = value },
        .type_spec = .default,
        .endianness = .big,
        .size = null,
    }};
    const binary = try allocator.create(ast.Pattern);
    binary.* = .{ .binary = .{
        .meta = meta,
        .segments = &segments,
    } };

    const encoded = try patternToCtValue(
        allocator,
        &interner,
        &store,
        binary,
    );
    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToExpr(allocator, &interner, encoded),
    );
}

test "P0-07 R4-F3 binary codec does not confuse source calls with private segments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    var store = AllocationStore{};
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 1 } };

    const callee = try allocator.create(ast.Expr);
    callee.* = .{ .var_ref = .{
        .meta = meta,
        .name = try interner.intern("binary_segment"),
    } };
    const call_arguments = [_]*const ast.Expr{};
    const call = try allocator.create(ast.Expr);
    call.* = .{ .call = .{
        .meta = meta,
        .callee = callee,
        .args = &call_arguments,
    } };
    const parts = [_]ast.StringPart{.{ .expr = call }};
    const interpolation = try allocator.create(ast.Expr);
    interpolation.* = .{ .string_interpolation = .{
        .meta = meta,
        .parts = &parts,
    } };

    const encoded = try exprToCtValue(
        allocator,
        &interner,
        &store,
        interpolation,
    );
    const decoded = try ctValueToExpr(
        allocator,
        &interner,
        encoded,
    );

    try std.testing.expect(decoded.* == .string_interpolation);
    try std.testing.expectEqual(
        @as(usize, 1),
        decoded.string_interpolation.parts.len,
    );
    const decoded_call = switch (decoded.string_interpolation.parts[0]) {
        .expr => |expr| expr,
        .literal => return error.ExpectedInterpolationCall,
    };
    try std.testing.expect(decoded_call.* == .call);
    try std.testing.expect(decoded_call.call.callee.* == .var_ref);
    try std.testing.expectEqualStrings(
        "binary_segment",
        interner.get(decoded_call.call.callee.var_ref.name),
    );
}

test "P0-07 R4-F3 binary codec preserves empty interpolation identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    var store = AllocationStore{};
    const no_parts = [_]ast.StringPart{};
    const interpolation = try allocator.create(ast.Expr);
    interpolation.* = .{ .string_interpolation = .{
        .meta = .{ .span = .{ .start = 0, .end = 1 } },
        .parts = &no_parts,
    } };

    const encoded = try exprToCtValue(
        allocator,
        &interner,
        &store,
        interpolation,
    );
    const decoded = try ctValueToExpr(
        allocator,
        &interner,
        encoded,
    );

    try std.testing.expect(decoded.* == .string_interpolation);
    try std.testing.expectEqual(
        @as(usize, 0),
        decoded.string_interpolation.parts.len,
    );
}

test "P0-07 R4-F3 binary codec classification consumes structural node budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    var store = AllocationStore{};
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 1 } };

    const segment_value = try allocator.create(ast.Expr);
    segment_value.* = .{ .int_literal = .{
        .meta = meta,
        .value = 42,
    } };
    const segments = [_]ast.BinarySegment{.{
        .meta = meta,
        .value = .{ .expr = segment_value },
        .type_spec = .default,
        .endianness = .big,
        .size = null,
    }};
    const binary = try allocator.create(ast.Expr);
    binary.* = .{ .binary_literal = .{
        .meta = meta,
        .segments = &segments,
    } };
    const encoded_binary = try exprToCtValue(
        allocator,
        &interner,
        &store,
        binary,
    );
    // The encoded value is structurally valid. A budget that covers only the
    // outer tuple and metadata-list roots must fail while classifying the
    // private category pair, before binary payload decoding can begin.
    var budget = CtValueDecodeBudget.init(100, 2);
    try std.testing.expectError(
        error.StructuralBudgetExceeded,
        ctValueToExprBudgeted(
            allocator,
            &interner,
            encoded_binary,
            &budget,
        ),
    );
}

test "P0-07 R4-F3 binary macro codec rejects size on non-string segments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    const unsupported_types = [_]ast.BinarySegmentType{
        .default,
        .{ .integer = .{ .signed = false, .bits = 8 } },
        .{ .float = .{ .bits = 32 } },
        .utf8,
        .utf16,
        .utf32,
    };
    for (unsupported_types) |unsupported_type| {
        const encoded = try createEncodedBinaryExpressionForAstDataTest(
            allocator,
            try createCtListForAstDataTest(allocator, &.{}),
            &.{
                .{ .atom = "value" },
                .{ .int = 42 },
                try createEncodedBinarySegmentTypeForAstDataTest(
                    allocator,
                    unsupported_type,
                ),
                .{ .atom = "big" },
                .{ .int = 1 },
            },
        );
        var budget = CtValueDecodeBudget.default();

        try std.testing.expectError(
            error.InvalidCtValueShape,
            ctValueToExprBudgeted(
                allocator,
                &interner,
                encoded,
                &budget,
            ),
        );
    }
}

test "P0-07 R4-F3 binary macro codec rejects unrepresentable float widths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    const supported_widths = [_]u16{ 16, 32, 64, 80, 128 };
    for (supported_widths) |supported_width| {
        const encoded = try createEncodedBinaryExpressionForAstDataTest(
            allocator,
            try createCtListForAstDataTest(allocator, &.{}),
            &.{
                .{ .atom = "value" },
                .{ .int = 42 },
                try createEncodedBinarySegmentTypeForAstDataTest(
                    allocator,
                    .{ .float = .{ .bits = supported_width } },
                ),
                .{ .atom = "big" },
                .nil,
            },
        );
        const decoded = try ctValueToExpr(allocator, &interner, encoded);
        defer deinitDecodedExpr(allocator, decoded);

        try std.testing.expect(decoded.* == .binary_literal);
        const decoded_type = decoded.binary_literal.segments[0].type_spec;
        try std.testing.expect(decoded_type == .float);
        try std.testing.expectEqual(supported_width, decoded_type.float.bits);
    }

    const invalid_encoded_type = try createCtListForAstDataTest(
        allocator,
        &.{
            .{ .atom = "float" },
            .{ .int = 7 },
        },
    );
    const invalid_encoded = try createEncodedBinaryExpressionForAstDataTest(
        allocator,
        try createCtListForAstDataTest(allocator, &.{}),
        &.{
            .{ .atom = "value" },
            .{ .int = 42 },
            invalid_encoded_type,
            .{ .atom = "big" },
            .nil,
        },
    );

    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToExpr(allocator, &interner, invalid_encoded),
    );
}

test "P0-07 R4-F3 marked binary expression rejects a non-list payload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    const encoded = try createWrappedCtValueForAstDataTest(
        allocator,
        .{ .atom = "<<>>" },
        try createAstDataKindMetaForTest(allocator, "binary_expression"),
        .nil,
    );

    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToExpr(allocator, &interner, encoded),
    );
}

test "P0-07 R4-F3 marked binary pattern rejects a non-list payload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    const encoded = try createWrappedCtValueForAstDataTest(
        allocator,
        .{ .atom = "<<>>" },
        try createAstDataKindMetaForTest(allocator, "binary_pattern"),
        .nil,
    );

    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToPattern(allocator, &interner, encoded),
    );
}

test "P0-07 R4-F3 private category metadata does not contaminate forwarded ordinary nodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    const encoded = try createWrappedCtValueForAstDataTest(
        allocator,
        .{ .atom = "forwarded_name" },
        try createAstDataKindMetaForTest(allocator, "binary_expression"),
        .nil,
    );

    const decoded = try ctValueToExpr(allocator, &interner, encoded);
    defer deinitDecodedExpr(allocator, decoded);
    try std.testing.expect(decoded.* == .var_ref);
    try std.testing.expectEqualStrings(
        "forwarded_name",
        interner.get(decoded.var_ref.name),
    );
}

test "P0-07 R4-F3 private codec wrappers cannot escape their owners" {
    const private_forms = [_][]const u8{
        "$binary_segment",
        "$binary_payload",
        "$interpolation_literal",
    };

    for (private_forms) |private_form| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var interner = ast.StringInterner.init(allocator);
        const encoded = try createWrappedCtValueForAstDataTest(
            allocator,
            .{ .atom = private_form },
            try createCtListForAstDataTest(allocator, &.{}),
            try createCtListForAstDataTest(allocator, &.{}),
        );

        try std.testing.expectError(
            error.InvalidCtValueShape,
            ctValueToExpr(allocator, &interner, encoded),
        );
    }
}

test "P0-07 R4-F3 CtValue variables require complete source identifier tokens" {
    const invalid_names = [_][]const u8{
        "name-with-dash",
        "lower@name",
        "if",
    };

    for (invalid_names) |invalid_name| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var interner = ast.StringInterner.init(allocator);
        try std.testing.expectError(
            error.InvalidCtValueShape,
            ctValueToExpr(
                allocator,
                &interner,
                .{ .atom = invalid_name },
            ),
        );

        const empty_metadata = try createCtListForAstDataTest(
            allocator,
            &.{},
        );
        const wrapped_identifier = try createWrappedCtValueForAstDataTest(
            allocator,
            .{ .atom = invalid_name },
            empty_metadata,
            .nil,
        );
        try std.testing.expectError(
            error.InvalidCtValueShape,
            ctValueToExpr(allocator, &interner, wrapped_identifier),
        );
        try std.testing.expectError(
            error.InvalidCtValueShape,
            ctValueToPattern(allocator, &interner, wrapped_identifier),
        );
    }
}

test "P0-07 R4-F3 interpolation preserves string expression identity and metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    var store = AllocationStore{};
    const expression_meta = ast.NodeMeta{ .span = .{
        .start = 17,
        .end = 24,
        .line = 3,
        .col = 8,
        .source_id = 4,
    } };
    const string_expression = try createTestExpr(
        allocator,
        .{ .string_literal = .{
            .meta = expression_meta,
            .value = try interner.intern("payload"),
        } },
    );
    const parts = [_]ast.StringPart{.{ .expr = string_expression }};
    const interpolation = try createTestExpr(
        allocator,
        .{ .string_interpolation = .{
            .meta = .{ .span = .{ .start = 10, .end = 26 } },
            .parts = &parts,
        } },
    );

    const encoded = try exprToCtValue(
        allocator,
        &interner,
        &store,
        interpolation,
    );
    const decoded = try ctValueToExpr(allocator, &interner, encoded);
    defer deinitDecodedExpr(allocator, decoded);

    try std.testing.expect(decoded.* == .string_interpolation);
    try std.testing.expectEqual(
        @as(usize, 1),
        decoded.string_interpolation.parts.len,
    );
    const decoded_expression = switch (decoded.string_interpolation.parts[0]) {
        .expr => |expression| expression,
        .literal => return error.ExpectedStringExpression,
    };
    try std.testing.expect(decoded_expression.* == .string_literal);
    try std.testing.expectEqualStrings(
        "payload",
        interner.get(decoded_expression.string_literal.value),
    );
    try std.testing.expectEqual(
        expression_meta.span,
        decoded_expression.string_literal.meta.span,
    );
}

test "P0-07 R4-F3 empty binary and interpolation payloads remain structurally distinct" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    var store = AllocationStore{};
    const empty_segments = [_]ast.BinarySegment{};
    const binary = try createTestExpr(allocator, .{ .binary_literal = .{
        .meta = .{ .span = .{ .start = 0, .end = 4 } },
        .segments = &empty_segments,
    } });
    const empty_parts = [_]ast.StringPart{};
    const interpolation = try createTestExpr(
        allocator,
        .{ .string_interpolation = .{
            .meta = .{ .span = .{ .start = 0, .end = 4 } },
            .parts = &empty_parts,
        } },
    );

    const encoded_binary = try exprToCtValue(
        allocator,
        &interner,
        &store,
        binary,
    );
    const encoded_interpolation = try exprToCtValue(
        allocator,
        &interner,
        &store,
        interpolation,
    );
    const binary_arguments = encoded_binary.tuple.elems[2];
    const interpolation_arguments = encoded_interpolation.tuple.elems[2];
    try std.testing.expect(binary_arguments == .list);
    try std.testing.expect(interpolation_arguments == .list);
    try std.testing.expectEqual(
        @as(usize, 1),
        binary_arguments.list.elems.len,
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        interpolation_arguments.list.elems.len,
    );
    const payload_marker = binary_arguments.list.elems[0];
    try std.testing.expect(payload_marker == .tuple);
    try std.testing.expect(payload_marker.tuple.elems[0] == .atom);
    try std.testing.expectEqualStrings(
        "$binary_payload",
        payload_marker.tuple.elems[0].atom,
    );
}

test "P0-07 R4-F3 missing binary category rejects before argument traversal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    const encoded = try createWrappedCtValueForAstDataTest(
        allocator,
        .{ .atom = "<<>>" },
        try createCtListForAstDataTest(allocator, &.{}),
        try createCtListForAstDataTest(
            allocator,
            &.{.{ .int = 42 }},
        ),
    );
    var budget = CtValueDecodeBudget.init(100, 2);

    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToExprBudgeted(
            allocator,
            &interner,
            encoded,
            &budget,
        ),
    );
}

test "P0-07 R4-F3 binary decoder charges each segment root once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    const encoded = try createEncodedBinaryExpressionForAstDataTest(
        allocator,
        try createCtListForAstDataTest(allocator, &.{}),
        &.{
            .{ .atom = "value" },
            .{ .int = 42 },
            .{ .atom = "default" },
            .{ .atom = "big" },
            .nil,
        },
    );
    var budget = CtValueDecodeBudget.init(100, 7);

    const decoded = try ctValueToExprBudgeted(
        allocator,
        &interner,
        encoded,
        &budget,
    );
    defer deinitDecodedExpr(allocator, decoded);
    try std.testing.expect(decoded.* == .binary_literal);
    try std.testing.expectEqual(
        @as(usize, 1),
        decoded.binary_literal.segments.len,
    );
}

test "P0-07 R4-F3 binary decoder rejects meaningless endianness" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    const encoded = try createEncodedBinaryExpressionForAstDataTest(
        allocator,
        try createCtListForAstDataTest(allocator, &.{}),
        &.{
            .{ .atom = "value" },
            .{ .int = 42 },
            .{ .atom = "default" },
            .{ .atom = "little" },
            .nil,
        },
    );
    var budget = CtValueDecodeBudget.default();

    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToExprBudgeted(
            allocator,
            &interner,
            encoded,
            &budget,
        ),
    );
}

test "P0-07 R4-F3 binary size variables require source identifiers" {
    const invalid_names = [_][]const u8{
        "name-with-dash",
        "lower@name",
        "if",
    };

    for (invalid_names) |invalid_name| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var interner = ast.StringInterner.init(allocator);
        const encoded_size = try createWrappedCtValueForAstDataTest(
            allocator,
            .{ .atom = invalid_name },
            try createCtListForAstDataTest(allocator, &.{}),
            .nil,
        );
        const encoded = try createEncodedBinaryExpressionForAstDataTest(
            allocator,
            try createCtListForAstDataTest(allocator, &.{}),
            &.{
                .{ .atom = "value" },
                .{ .string = "payload" },
                .{ .atom = "string" },
                .{ .atom = "big" },
                encoded_size,
            },
        );
        var budget = CtValueDecodeBudget.default();

        try std.testing.expectError(
            error.InvalidCtValueShape,
            ctValueToExprBudgeted(
                allocator,
                &interner,
                encoded,
                &budget,
            ),
        );
    }
}

test "P0-07 R4-F3 wrapped nil remains an absent binary size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var interner = ast.StringInterner.init(allocator);
    const wrapped_nil = try createWrappedCtValueForAstDataTest(
        allocator,
        .nil,
        try createCtListForAstDataTest(allocator, &.{}),
        .nil,
    );
    const encoded = try createEncodedBinaryExpressionForAstDataTest(
        allocator,
        try createCtListForAstDataTest(allocator, &.{}),
        &.{
            .{ .atom = "value" },
            .{ .string = "payload" },
            .{ .atom = "string" },
            .{ .atom = "big" },
            wrapped_nil,
        },
    );
    var budget = CtValueDecodeBudget.default();

    const decoded = try ctValueToExprBudgeted(
        allocator,
        &interner,
        encoded,
        &budget,
    );
    defer deinitDecodedExpr(allocator, decoded);
    try std.testing.expect(decoded.* == .binary_literal);
    try std.testing.expectEqual(
        @as(usize, 1),
        decoded.binary_literal.segments.len,
    );
    try std.testing.expect(decoded.binary_literal.segments[0].size == null);
}

test "P0-07 R4-F3 fixed segment fields reject before metadata allocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input_allocator = arena.allocator();

    const encoded_scopes = try createCtListForAstDataTest(
        input_allocator,
        &.{.{ .int = 7 }},
    );
    const scopes_pair = try createCtTupleForAstDataTest(
        input_allocator,
        &.{ .{ .atom = "scopes" }, encoded_scopes },
    );
    const segment_metadata = try createCtListForAstDataTest(
        input_allocator,
        &.{scopes_pair},
    );
    const encoded = try createEncodedBinaryExpressionForAstDataTest(
        input_allocator,
        segment_metadata,
        &.{
            .{ .int = 0 },
            .{ .int = 42 },
            .{ .atom = "default" },
            .{ .atom = "big" },
            .nil,
        },
    );

    var no_storage: [0]u8 = .{};
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&no_storage);
    const decode_allocator = fixed_buffer.allocator();
    var interner = ast.StringInterner.init(decode_allocator);
    var budget = CtValueDecodeBudget.default();
    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToExprBudgeted(
            decode_allocator,
            &interner,
            encoded,
            &budget,
        ),
    );
}

test "P0-07 R4-F3 malformed binary size rejects before child allocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input_allocator = arena.allocator();

    const encoded = try createEncodedBinaryExpressionForAstDataTest(
        input_allocator,
        try createCtListForAstDataTest(input_allocator, &.{}),
        &.{
            .{ .atom = "value" },
            .{ .int = 42 },
            .{ .atom = "string" },
            .{ .atom = "big" },
            .{ .bool_val = true },
        },
    );
    var no_storage: [0]u8 = .{};
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&no_storage);
    const decode_allocator = fixed_buffer.allocator();
    var interner = ast.StringInterner.init(decode_allocator);
    var budget = CtValueDecodeBudget.default();

    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToExprBudgeted(
            decode_allocator,
            &interner,
            encoded,
            &budget,
        ),
    );
}

test "P0-07 R4-F3 malformed binary metadata rejects before child allocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input_allocator = arena.allocator();

    const encoded = try createEncodedBinaryExpressionForAstDataTest(
        input_allocator,
        .{ .bool_val = true },
        &.{
            .{ .atom = "value" },
            .{ .int = 42 },
            .{ .atom = "default" },
            .{ .atom = "big" },
            .nil,
        },
    );
    var no_storage: [0]u8 = .{};
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&no_storage);
    const decode_allocator = fixed_buffer.allocator();
    var interner = ast.StringInterner.init(decode_allocator);
    var budget = CtValueDecodeBudget.default();

    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToExprBudgeted(
            decode_allocator,
            &interner,
            encoded,
            &budget,
        ),
    );
}

test "P0-07 R4-F3 valid binary size defers allocation until child validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input_allocator = arena.allocator();

    const encoded_size = try createWrappedCtValueForAstDataTest(
        input_allocator,
        .{ .atom = "length" },
        try createCtListForAstDataTest(input_allocator, &.{}),
        .nil,
    );
    const encoded = try createEncodedBinaryExpressionForAstDataTest(
        input_allocator,
        try createCtListForAstDataTest(input_allocator, &.{}),
        &.{
            .{ .atom = "value" },
            .void,
            .{ .atom = "string" },
            .{ .atom = "big" },
            encoded_size,
        },
    );
    var no_storage: [0]u8 = .{};
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&no_storage);
    const decode_allocator = fixed_buffer.allocator();
    var interner = ast.StringInterner.init(decode_allocator);
    var budget = CtValueDecodeBudget.default();

    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToExprBudgeted(
            decode_allocator,
            &interner,
            encoded,
            &budget,
        ),
    );
}

test "P0-07 R4-F3 valid binary metadata defers allocation until child validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input_allocator = arena.allocator();

    const encoded_scopes = try createCtListForAstDataTest(
        input_allocator,
        &.{.{ .int = 7 }},
    );
    const scopes_pair = try createCtTupleForAstDataTest(
        input_allocator,
        &.{ .{ .atom = "scopes" }, encoded_scopes },
    );
    const segment_metadata = try createCtListForAstDataTest(
        input_allocator,
        &.{scopes_pair},
    );
    const encoded = try createEncodedBinaryExpressionForAstDataTest(
        input_allocator,
        segment_metadata,
        &.{
            .{ .atom = "value" },
            .void,
            .{ .atom = "default" },
            .{ .atom = "big" },
            .nil,
        },
    );
    var no_storage: [0]u8 = .{};
    var fixed_buffer = std.heap.FixedBufferAllocator.init(&no_storage);
    const decode_allocator = fixed_buffer.allocator();
    var interner = ast.StringInterner.init(decode_allocator);
    var budget = CtValueDecodeBudget.default();

    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToExprBudgeted(
            decode_allocator,
            &interner,
            encoded,
            &budget,
        ),
    );
}

test "P0-07 R4-F3 rejected assignment metadata is released exactly once" {
    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();

    const scope_values = [_]CtValue{.{ .int = 7 }};
    const scopes_pair_fields = [_]CtValue{
        .{ .atom = "scopes" },
        .{ .list = .{ .alloc_id = 0, .elems = &scope_values } },
    };
    const scopes_pair = CtValue{ .tuple = .{
        .alloc_id = 0,
        .elems = &scopes_pair_fields,
    } };
    const metadata_fields = [_]CtValue{scopes_pair};
    const assignment_arguments = [_]CtValue{
        .{ .int = 1 },
        .{ .int = 2 },
    };
    const assignment_fields = [_]CtValue{
        .{ .atom = "=" },
        .{ .list = .{ .alloc_id = 0, .elems = &metadata_fields } },
        .{ .list = .{ .alloc_id = 0, .elems = &assignment_arguments } },
    };
    const encoded = CtValue{ .tuple = .{
        .alloc_id = 0,
        .elems = &assignment_fields,
    } };

    try std.testing.expectError(
        error.InvalidCtValueShape,
        ctValueToExpr(std.testing.allocator, &interner, encoded),
    );
}

test "hygiene: the scope walker marks a pin pattern like any other reference" {
    // `^x` is a variable REFERENCE, so Flatt-2016 resolution compares its
    // scope set against the binder's. A macro-introduced pin therefore has
    // to carry the macro's introduction scope out of the expansion exactly
    // as a bare identifier does, or it can never name a macro-introduced
    // binding.
    //
    // A pin cannot take the walker's identifier fast path: that path
    // requires an empty args slot, and a pin encodes the pinned name INTO
    // its args as `{:^, meta, [name]}`. The walker's non-identifier arm used
    // to forward `elems[1]` verbatim, so pins left every expansion with an
    // empty scope set while binds left it marked.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const orig = try alloc.create(ast.Pattern);
    orig.* = .{ .pin = .{
        .meta = .{ .span = .{ .start = 31, .end = 40 } },
        .name = try interner.intern("expected"),
    } };

    const ct = try patternToCtValue(alloc, &interner, &store, orig);
    const marked = try addScopeToIdentifiers(alloc, &store, ct, 77);
    const back = try ctValueToPattern(alloc, &interner, marked);

    try std.testing.expect(back.* == .pin);
    try std.testing.expectEqualSlices(
        scope_mod.ScopeId,
        &.{77},
        back.pin.meta.scopes.slice(),
    );
    // Marking a reference must not disturb the span it reports errors at.
    try std.testing.expectEqual(@as(u32, 31), back.pin.meta.span.start);
}

test "hygiene: flipping a scope on a pin pattern removes a scope it already carries" {
    // The macro engine marks an expansion with `add(intro)` and then
    // `flip(use)`. Flip has to be an involution on a pin for the same reason
    // it is on an identifier: an argument the caller supplied enters already
    // carrying the use-site scope, and the flip is what takes it back off so
    // the argument keeps resolving at the CALLER.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    var scopes: scope_mod.ScopeSet = .empty;
    try scopes.add(alloc, 5);

    const orig = try alloc.create(ast.Pattern);
    orig.* = .{ .pin = .{
        .meta = .{ .span = .{ .start = 31, .end = 40 }, .scopes = scopes },
        .name = try interner.intern("expected"),
    } };

    const ct = try patternToCtValue(alloc, &interner, &store, orig);
    const flipped = try flipScopeOnIdentifiers(alloc, &store, ct, 5);
    const back = try ctValueToPattern(alloc, &interner, flipped);

    try std.testing.expect(back.* == .pin);
    try std.testing.expect(back.pin.meta.scopes.isEmpty());
}

test "ctValueToExpr rejects negative function-ref arity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);

    const empty_meta_elems = [_]CtValue{};
    const empty_meta = CtValue{ .list = .{ .alloc_id = 0, .elems = &empty_meta_elems } };
    const arg_elems = [_]CtValue{ .{ .atom = "target" }, .{ .int = -1 } };
    const args = CtValue{ .list = .{ .alloc_id = 0, .elems = &arg_elems } };
    const tuple_elems = [_]CtValue{ .{ .atom = "&" }, empty_meta, args };
    const value = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &tuple_elems } };

    try std.testing.expectError(error.InvalidCtValueInteger, ctValueToExpr(alloc, &interner, value));
}

test "function_ref round-trip preserves the qualifying struct name" {
    // A qualified capture (`&Mod.Sub.fn/0`) must decode back with its
    // struct name intact — the spawn macro's `@receives` reflection
    // resolves the target struct from these parts, and a dropped
    // qualifier silently rebinds the capture as a LOCAL reference.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const parts = [_]ast.StringId{
        try interner.intern("Concurrency"),
        try interner.intern("TypedSpawnHelper"),
    };
    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .function_ref = .{
        .meta = .{ .span = .{ .start = 0, .end = 0, .line = 1, .col = 1, .source_id = null } },
        .struct_name = .{ .parts = &parts, .span = .{ .start = 0, .end = 0, .line = 1, .col = 1, .source_id = null } },
        .function = try interner.intern("doubler_entry"),
        .arity = 0,
    } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .function_ref);
    try std.testing.expectEqualStrings("doubler_entry", interner.get(back.function_ref.function));
    try std.testing.expectEqual(@as(u32, 0), back.function_ref.arity);
    const back_name = back.function_ref.struct_name orelse return error.TestExpectedStructName;
    try std.testing.expectEqual(@as(usize, 2), back_name.parts.len);
    try std.testing.expectEqualStrings("Concurrency", interner.get(back_name.parts[0]));
    try std.testing.expectEqualStrings("TypedSpawnHelper", interner.get(back_name.parts[1]));
}

test "function_ref round-trip keeps a local capture unqualified" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .function_ref = .{
        .meta = .{ .span = .{ .start = 0, .end = 0, .line = 1, .col = 1, .source_id = null } },
        .struct_name = null,
        .function = try interner.intern("local_entry"),
        .arity = 2,
    } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .function_ref);
    try std.testing.expect(back.function_ref.struct_name == null);
    try std.testing.expectEqualStrings("local_entry", interner.get(back.function_ref.function));
    try std.testing.expectEqual(@as(u32, 2), back.function_ref.arity);
}

test "function_ref decode accepts a macro-built capture" {
    // `make_call("&", [intern_atom(name), 0, parts])` produces a
    // capture whose name atom keeps the AST `:` literal prefix and
    // whose arity is still in the evaluated-literal wrapper
    // (`{0, [], nil}`). The decoder must accept that spelling —
    // `use Server`'s generated starters spawn through such captures.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);

    const empty_meta_elems = [_]CtValue{};
    const empty_meta = CtValue{ .list = .{ .alloc_id = 0, .elems = &empty_meta_elems } };
    const wrapped_arity_elems = [_]CtValue{ .{ .int = 0 }, empty_meta, .nil };
    const wrapped_arity = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &wrapped_arity_elems } };
    const part_elems = [_]CtValue{ .{ .atom = "Server" }, .{ .atom = "UseTest" } };
    const parts = CtValue{ .list = .{ .alloc_id = 0, .elems = &part_elems } };
    const arg_elems = [_]CtValue{ .{ .atom = ":zap_server_entry" }, wrapped_arity, parts };
    const args = CtValue{ .list = .{ .alloc_id = 0, .elems = &arg_elems } };
    const tuple_elems = [_]CtValue{ .{ .atom = "&" }, empty_meta, args };
    const value = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &tuple_elems } };

    const back = try ctValueToExpr(alloc, &interner, value);
    try std.testing.expect(back.* == .function_ref);
    try std.testing.expectEqualStrings("zap_server_entry", interner.get(back.function_ref.function));
    try std.testing.expectEqual(@as(u32, 0), back.function_ref.arity);
    const back_name = back.function_ref.struct_name orelse return error.TestExpectedStructName;
    try std.testing.expectEqual(@as(usize, 2), back_name.parts.len);
}

test "attribute type_expr round-trips through the stmt codec" {
    // `@receives(M)` is a TYPE-carrying attribute; the codec stores the
    // type as the third `{:@, [], [name, value|nil, type]}` slot so a
    // quote round-trip (Zest-style generated declarations) preserves
    // `type_expr`. Before this slot existed the encoder silently
    // dropped the type and a generated `@receives` decoded as a bare
    // marker.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const receives_type = try alloc.create(ast.TypeExpr);
    receives_type.* = .{ .name = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .name = try interner.intern("i64"),
        .args = &.{},
    } };
    const attr = try alloc.create(ast.AttributeDecl);
    attr.* = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .name = try interner.intern("receives"),
        .type_expr = receives_type,
        .value = null,
    };

    const ct = try stmtToCtValue(alloc, &interner, &store, .{ .attribute = attr });
    const item = (try ctValueToStructItem(alloc, &interner, ct)) orelse return error.TestExpectedItem;
    try std.testing.expect(item == .attribute);
    try std.testing.expectEqualStrings("receives", interner.get(item.attribute.name));
    try std.testing.expect(item.attribute.value == null);
    const back_type = item.attribute.type_expr orelse return error.TestExpectedTypeExpr;
    try std.testing.expect(back_type.* == .name);
    try std.testing.expectEqualStrings("i64", interner.get(back_type.name.name));
}

test "macro-built @receives attribute decodes with its type slot" {
    // The `use Server` hook builds the annotation as
    // `make_call("@", [intern_atom("receives"), nil, type])`: the name
    // keeps the `:` literal prefix and the empty value slot arrives as
    // the WRAPPED nil literal. Both must decode to a value-less
    // type-carrying attribute.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);

    const empty_meta_elems = [_]CtValue{};
    const empty_meta = CtValue{ .list = .{ .alloc_id = 0, .elems = &empty_meta_elems } };
    const wrapped_nil_elems = [_]CtValue{ .nil, empty_meta, .nil };
    const wrapped_nil = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &wrapped_nil_elems } };
    const call_args_elems = [_]CtValue{.{ .atom = "i64" }};
    const call_args = CtValue{ .list = .{ .alloc_id = 0, .elems = &call_args_elems } };
    const call_type_elems = [_]CtValue{ .{ .atom = "Call" }, empty_meta, call_args };
    const call_type = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &call_type_elems } };
    const arg_elems = [_]CtValue{ .{ .atom = ":receives" }, wrapped_nil, call_type };
    const args = CtValue{ .list = .{ .alloc_id = 0, .elems = &arg_elems } };
    const tuple_elems = [_]CtValue{ .{ .atom = "@" }, empty_meta, args };
    const value = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &tuple_elems } };

    const item = (try ctValueToStructItem(alloc, &interner, value)) orelse return error.TestExpectedItem;
    try std.testing.expect(item == .attribute);
    try std.testing.expectEqualStrings("receives", interner.get(item.attribute.name));
    try std.testing.expect(item.attribute.value == null);
    const back_type = item.attribute.type_expr orelse return error.TestExpectedTypeExpr;
    try std.testing.expect(back_type.* == .name);
    try std.testing.expectEqualStrings("Call", interner.get(back_type.name.name));
    try std.testing.expectEqual(@as(usize, 1), back_type.name.args.len);
}

test "type-position unquote encodes as the shared unquote node and rejects escaping decode" {
    // `unquote(t)` in a type annotation must encode as the SAME
    // `{:unquote, [], [inner]}` node an expression-position unquote
    // produces (so quote substitution needs no type-specific path),
    // and an UNSUBSTITUTED node reaching the type decoder must be
    // rejected — not silently decoded as a type literally named
    // `unquote`.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const inner_var = try alloc.create(ast.Expr);
    inner_var.* = .{ .var_ref = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .name = try interner.intern("state_type"),
    } };
    const inner_unquote = try alloc.create(ast.Expr);
    inner_unquote.* = .{ .unquote_expr = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .expr = inner_var,
    } };
    const type_unquote = try alloc.create(ast.TypeExpr);
    type_unquote.* = .{ .unquote_expr = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .expr = inner_unquote,
    } };

    const ct = try typeExprToCtValue(alloc, &interner, &store, type_unquote);
    try std.testing.expect(ct == .tuple);
    try std.testing.expect(ct.tuple.elems[0] == .atom);
    try std.testing.expectEqualStrings("unquote", ct.tuple.elems[0].atom);

    try std.testing.expectError(error.InvalidCtValueShape, ctValueToTypeExpr(alloc, &interner, ct));
}

test "type literal atom encodes with the ':' prefix and round-trips as a literal, not a named type" {
    // Macro/direct parity (spec invariant #6): the parser produces a
    // `TypeLiteralExpr` atom for the tag slot of `{:safe, i64}`, and a
    // macro round-trip through the CtValue codec MUST preserve that
    // shape. The expression and pattern codecs already prefix literal
    // atoms with ':' so the decoder can distinguish them from
    // identifiers (see `exprToCtValue` .atom_literal and the
    // `{:continue, n}` arm-pattern fix in `patternToCtValue`); the type
    // codec follows the same convention. Without it, a quoted
    // `fn choose() -> {:safe, i64}` return annotation decodes as the
    // NAMED type `safe` — the V244 macro/parser parity gap.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const literal_atom_type = try alloc.create(ast.TypeExpr);
    literal_atom_type.* = .{ .literal = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .value = .{ .atom = try interner.intern("safe") },
    } };

    const ct = try typeExprToCtValue(alloc, &interner, &store, literal_atom_type);
    try std.testing.expect(ct == .tuple);
    try std.testing.expect(ct.tuple.elems.len == 3);
    try std.testing.expect(ct.tuple.elems[0] == .atom);
    try std.testing.expectEqualStrings(":safe", ct.tuple.elems[0].atom);

    const decoded = try ctValueToTypeExpr(alloc, &interner, ct);
    try std.testing.expect(decoded.* == .literal);
    try std.testing.expect(decoded.literal.value == .atom);
    try std.testing.expectEqualStrings("safe", interner.get(decoded.literal.value.atom));
}

test "type literal int, string, bool, and nil round-trip as literals" {
    // Every `TypeLiteralExpr` variant the parser can produce must
    // survive the macro codec round-trip — quote bodies containing
    // `{1, i64}`-style literal-tagged tuple types must not hit
    // InvalidCtValueShape or silently become named types.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const int_type = try alloc.create(ast.TypeExpr);
    int_type.* = .{ .literal = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .value = .{ .int = 42 },
    } };
    const decoded_int = try ctValueToTypeExpr(alloc, &interner, try typeExprToCtValue(alloc, &interner, &store, int_type));
    try std.testing.expect(decoded_int.* == .literal);
    try std.testing.expect(decoded_int.literal.value == .int);
    try std.testing.expectEqual(@as(i64, 42), decoded_int.literal.value.int);

    const string_type = try alloc.create(ast.TypeExpr);
    string_type.* = .{ .literal = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .value = .{ .string = try interner.intern("tag") },
    } };
    const decoded_string = try ctValueToTypeExpr(alloc, &interner, try typeExprToCtValue(alloc, &interner, &store, string_type));
    try std.testing.expect(decoded_string.* == .literal);
    try std.testing.expect(decoded_string.literal.value == .string);
    try std.testing.expectEqualStrings("tag", interner.get(decoded_string.literal.value.string));

    const bool_type = try alloc.create(ast.TypeExpr);
    bool_type.* = .{ .literal = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .value = .{ .bool_val = true },
    } };
    const decoded_bool = try ctValueToTypeExpr(alloc, &interner, try typeExprToCtValue(alloc, &interner, &store, bool_type));
    try std.testing.expect(decoded_bool.* == .literal);
    try std.testing.expect(decoded_bool.literal.value == .bool_val);
    try std.testing.expect(decoded_bool.literal.value.bool_val);

    const nil_type = try alloc.create(ast.TypeExpr);
    nil_type.* = .{ .literal = .{
        .meta = .{ .span = .{ .start = 0, .end = 0 } },
        .value = .nil,
    } };
    const decoded_nil = try ctValueToTypeExpr(alloc, &interner, try typeExprToCtValue(alloc, &interner, &store, nil_type));
    try std.testing.expect(decoded_nil.* == .literal);
    try std.testing.expect(decoded_nil.literal.value == .nil);
}

test "macro-spliced ':'-prefixed atom in type position decodes as a literal atom" {
    // `intern_atom("hostile")` produces the bare atom `:hostile`
    // (colon-prefixed, exactly like an atom literal in expression
    // position). When a macro splices that value into a union member
    // tag slot — `quote { fn choose() -> {unquote(tag), i64} }` — the
    // substituted encoding carries the bare ':'-prefixed atom. The
    // decoder MUST read it as the literal atom type, with parity to the
    // parser-produced `{:hostile, i64}` — never as a named type whose
    // name retains the ':' prefix.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);

    const decoded = try ctValueToTypeExpr(alloc, &interner, .{ .atom = ":hostile" });
    try std.testing.expect(decoded.* == .literal);
    try std.testing.expect(decoded.literal.value == .atom);
    try std.testing.expectEqualStrings("hostile", interner.get(decoded.literal.value.atom));
}

test "quoted union member tuple with a literal atom tag round-trips through the macro codec" {
    // The full V244 shape: `{:safe, i64} | {:hostile, i64}` as the
    // parser builds it, encoded and decoded as a quote body would be.
    // Both member tags must remain literal atoms and `i64` must remain
    // a named type — the union the resolver sees after macro expansion
    // must be identical to the direct-source parse.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };

    const make_member = struct {
        fn build(a: std.mem.Allocator, interner_mut: *ast.StringInterner, tag: []const u8) !*const ast.TypeExpr {
            const tag_type = try a.create(ast.TypeExpr);
            tag_type.* = .{ .literal = .{ .meta = meta, .value = .{ .atom = try interner_mut.intern(tag) } } };
            const payload_type = try a.create(ast.TypeExpr);
            payload_type.* = .{ .name = .{ .meta = meta, .name = try interner_mut.intern("i64"), .args = &.{} } };
            const elements = try a.alloc(*const ast.TypeExpr, 2);
            elements[0] = tag_type;
            elements[1] = payload_type;
            const member = try a.create(ast.TypeExpr);
            member.* = .{ .tuple = .{ .meta = meta, .elements = elements } };
            return member;
        }
    }.build;

    const members = try alloc.alloc(*const ast.TypeExpr, 2);
    members[0] = try make_member(alloc, &interner, "safe");
    members[1] = try make_member(alloc, &interner, "hostile");
    const union_type_expr = try alloc.create(ast.TypeExpr);
    union_type_expr.* = .{ .union_type = .{ .meta = meta, .members = members } };

    const decoded = try ctValueToTypeExpr(alloc, &interner, try typeExprToCtValue(alloc, &interner, &store, union_type_expr));
    try std.testing.expect(decoded.* == .union_type);
    try std.testing.expectEqual(@as(usize, 2), decoded.union_type.members.len);
    for (decoded.union_type.members, [_][]const u8{ "safe", "hostile" }) |member, expected_tag| {
        try std.testing.expect(member.* == .tuple);
        try std.testing.expectEqual(@as(usize, 2), member.tuple.elements.len);
        const tag_type = member.tuple.elements[0];
        try std.testing.expect(tag_type.* == .literal);
        try std.testing.expect(tag_type.literal.value == .atom);
        try std.testing.expectEqualStrings(expected_tag, interner.get(tag_type.literal.value.atom));
        const payload_type = member.tuple.elements[1];
        try std.testing.expect(payload_type.* == .name);
        try std.testing.expectEqualStrings("i64", interner.get(payload_type.name.name));
    }
}

test "ctValueToExpr rejects negative span metadata integers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);

    const pair_elems = [_]CtValue{ .{ .atom = "start" }, .{ .int = -1 } };
    const pair = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &pair_elems } };
    const meta_elems = [_]CtValue{pair};
    const meta = CtValue{ .list = .{ .alloc_id = 0, .elems = &meta_elems } };
    const tuple_elems = [_]CtValue{ .{ .atom = "x" }, meta, CtValue.nil };
    const value = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &tuple_elems } };

    try std.testing.expectError(error.InvalidCtValueInteger, ctValueToExpr(alloc, &interner, value));
}

test "ctValueToExpr rejects negative hygiene scope ids" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);

    const scope_elems = [_]CtValue{.{ .int = -1 }};
    const scopes = CtValue{ .list = .{ .alloc_id = 0, .elems = &scope_elems } };
    const pair_elems = [_]CtValue{ .{ .atom = "scopes" }, scopes };
    const pair = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &pair_elems } };
    const meta_elems = [_]CtValue{pair};
    const meta = CtValue{ .list = .{ .alloc_id = 0, .elems = &meta_elems } };
    const tuple_elems = [_]CtValue{ .{ .atom = "x" }, meta, CtValue.nil };
    const value = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &tuple_elems } };

    try std.testing.expectError(error.InvalidCtValueInteger, ctValueToExpr(alloc, &interner, value));
}

test "ctValueToExpr rejects unsupported and malformed CtValue shapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);

    try std.testing.expectError(error.InvalidCtValueShape, ctValueToExpr(alloc, &interner, .void));

    const tuple_elems = [_]CtValue{.{ .atom = "x" }};
    const malformed_tuple = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &tuple_elems } };
    try std.testing.expectError(error.InvalidCtValueShape, ctValueToExpr(alloc, &interner, malformed_tuple));

    const malformed_meta_elems = [_]CtValue{ .{ .atom = "x" }, .{ .int = 0 }, CtValue.nil };
    const malformed_meta = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &malformed_meta_elems } };
    try std.testing.expectError(error.InvalidCtValueShape, ctValueToExpr(alloc, &interner, malformed_meta));

    const empty_meta_elems = [_]CtValue{};
    const empty_meta = CtValue{ .list = .{ .alloc_id = 0, .elems = &empty_meta_elems } };
    const malformed_args_elems = [_]CtValue{ .{ .atom = "call" }, empty_meta, .{ .int = 1 } };
    const malformed_args = CtValue{ .tuple = .{ .alloc_id = 0, .elems = &malformed_args_elems } };
    try std.testing.expectError(error.InvalidCtValueShape, ctValueToExpr(alloc, &interner, malformed_args));
}

test "ctValueToPattern rejects malformed CtValue shapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    try std.testing.expectError(error.InvalidCtValueShape, ctValueToPattern(alloc, &interner, .void));

    const malformed_tuple = try makeTuple3(alloc, &store, .void, try emptyList(alloc, &store), .nil);
    try std.testing.expectError(error.InvalidCtValueShape, ctValueToPattern(alloc, &interner, malformed_tuple));
}

test "ctValueToCaseClause rejects malformed CtValue shapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    try std.testing.expectError(error.InvalidCtValueShape, ctValueToCaseClause(alloc, &interner, .void));

    const empty_patterns = try emptyList(alloc, &store);
    const body_value = CtValue{ .int = 1 };
    const arrow_args = try makeList(alloc, &store, &.{ empty_patterns, body_value });
    const malformed_clause = try makeTuple3(alloc, &store, .{ .atom = "->" }, try emptyList(alloc, &store), arrow_args);
    try std.testing.expectError(error.InvalidCtValueShape, ctValueToCaseClause(alloc, &interner, malformed_clause));
}

test "ctValueToTypeExpr rejects malformed CtValue shapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);

    try std.testing.expectError(error.InvalidCtValueShape, ctValueToTypeExpr(alloc, &interner, .void));
}

test "ctValueToExpr rejects malformed direct struct-ref type args" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const malformed_type_args = try makeList(alloc, &store, &.{.void});
    const type_args_pair = try makeKeywordPair(alloc, &store, "type_args", malformed_type_args);
    const meta = try makeList(alloc, &store, &.{type_args_pair});
    const alias_parts = try makeList(alloc, &store, &.{.{ .atom = "Option" }});
    const value = try makeTuple3(alloc, &store, .{ .atom = "__aliases__" }, meta, alias_parts);

    try std.testing.expectError(error.InvalidCtValueShape, ctValueToExpr(alloc, &interner, value));
}

test "ctValueToExpr rejects malformed callee struct-ref type args" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const malformed_type_args = try makeList(alloc, &store, &.{.void});
    const type_args_pair = try makeKeywordPair(alloc, &store, "type_args", malformed_type_args);
    const aliases_meta = try makeList(alloc, &store, &.{type_args_pair});
    const alias_parts = try makeList(alloc, &store, &.{ .{ .atom = "Option" }, .{ .atom = "Some" } });
    const aliases = try makeTuple3(alloc, &store, .{ .atom = "__aliases__" }, aliases_meta, alias_parts);
    const value = try makeTuple3(alloc, &store, aliases, try emptyList(alloc, &store), try emptyList(alloc, &store));

    try std.testing.expectError(error.InvalidCtValueShape, ctValueToExpr(alloc, &interner, value));
}

test "ctValueToExpr propagates struct item decode shape errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const pattern = try makeTuple3(alloc, &store, .{ .atom = "value" }, try emptyList(alloc, &store), .nil);
    const typed_param_args = try makeList(alloc, &store, &.{ pattern, .{ .int = 1 } });
    const typed_param = try makeTuple3(alloc, &store, .{ .atom = "::" }, try emptyList(alloc, &store), typed_param_args);
    const params = try makeList(alloc, &store, &.{typed_param});
    const head = try makeTuple3(alloc, &store, .{ .atom = "generated" }, try emptyList(alloc, &store), params);
    const clause_args = try makeList(alloc, &store, &.{ head, try emptyList(alloc, &store) });
    const clause = try makeTuple3(alloc, &store, .{ .atom = "->" }, try emptyList(alloc, &store), clause_args);
    const value = try makeTuple3(alloc, &store, .{ .atom = "fn" }, try emptyList(alloc, &store), try makeList(alloc, &store, &.{clause}));

    try std.testing.expectError(error.InvalidCtValueShape, ctValueToExpr(alloc, &interner, value));
}

test "round-trip: atom literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const name = try interner.intern("Ok");
    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .atom_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = name } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    // Atom starting with uppercase → atom_literal
    try std.testing.expect(back.* == .atom_literal);
    try std.testing.expect(std.mem.eql(u8, interner.get(back.atom_literal.value), "Ok"));
}

test "round-trip: nil literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .nil_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } } } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .nil_literal);
}

test "round-trip: parametric variant constructor call (Option(i64).Some(42))" {
    // G4: `Option(i64).Some(42)` parses to a `.call` whose callee is a
    // `struct_ref { name.parts = [Option, Some], type_args = [i64] }`.
    // The encoder turns the callee into a `{:__aliases__, meta, [...]}`
    // CtValue; the decoder must recognise an `__aliases__` form sitting
    // in the call's *form* slot and rebuild the variant-constructor
    // call (callee struct_ref + args). Before the fix the decoder hit
    // the "unrecognised non-atom form" fallback and emitted `nil`,
    // collapsing the whole construction to a `nil_literal` — the
    // `zap test` "argument 1 expects Option({type_var}), got Nil" bug.
    const span = ast.SourceSpan{ .start = 0, .end = 0 };
    const meta = ast.NodeMeta{ .span = span };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const option_id = try interner.intern("Option");
    const some_id = try interner.intern("Some");
    const i64_id = try interner.intern("i64");

    const i64_type = try alloc.create(ast.TypeExpr);
    i64_type.* = .{ .name = .{ .meta = meta, .name = i64_id, .args = &.{} } };
    const type_args = try alloc.alloc(*const ast.TypeExpr, 1);
    type_args[0] = i64_type;

    const parts = try alloc.alloc(ast.StringId, 2);
    parts[0] = option_id;
    parts[1] = some_id;

    const callee = try alloc.create(ast.Expr);
    callee.* = .{ .struct_ref = .{
        .meta = meta,
        .name = .{ .parts = parts, .span = span },
        .type_args = type_args,
    } };

    const arg = try alloc.create(ast.Expr);
    arg.* = .{ .int_literal = .{ .meta = meta, .value = 42 } };
    const args = try alloc.alloc(*const ast.Expr, 1);
    args[0] = arg;

    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .call = .{ .meta = meta, .callee = callee, .args = args } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .call);
    try std.testing.expect(back.call.callee.* == .struct_ref);
    try std.testing.expectEqual(@as(usize, 2), back.call.callee.struct_ref.name.parts.len);
    try std.testing.expect(std.mem.eql(u8, interner.get(back.call.callee.struct_ref.name.parts[0]), "Option"));
    try std.testing.expect(std.mem.eql(u8, interner.get(back.call.callee.struct_ref.name.parts[1]), "Some"));
    try std.testing.expectEqual(@as(usize, 1), back.call.callee.struct_ref.type_args.len);
    try std.testing.expectEqual(@as(usize, 1), back.call.args.len);
    try std.testing.expect(back.call.args[0].* == .int_literal);
    try std.testing.expectEqual(@as(i64, 42), back.call.args[0].int_literal.value);
}

test "round-trip: tagged-union variant pattern (Option.Some(v))" {
    // G4 (pattern half): a `case` arm pattern `Option.Some(v)` is a
    // `tagged_union_variant` pattern (qualifier `[Option, Some]`,
    // payload bind `v`). The encoder emits `{:variant, meta, [aliases,
    // payload]}`; the decoder must rebuild the variant pattern with its
    // payload binding intact. Before the fix the decoder had no
    // `variant` arm and fell through to a bare `wildcard`, dropping the
    // `v` binding — so the arm body `-> v` referenced an undefined
    // value and lowering produced "expected type 'i64', found 'void'"
    // for the destructuring tests in option_test.zap / result_test.zap.
    const span = ast.SourceSpan{ .start = 0, .end = 0 };
    const meta = ast.NodeMeta{ .span = span };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const option_id = try interner.intern("Option");
    const some_id = try interner.intern("Some");
    const v_id = try interner.intern("v");

    const parts = try alloc.alloc(ast.StringId, 2);
    parts[0] = option_id;
    parts[1] = some_id;

    const payload = try alloc.create(ast.Pattern);
    payload.* = .{ .bind = .{ .meta = meta, .name = v_id } };

    const orig = try alloc.create(ast.Pattern);
    orig.* = .{ .tagged_union_variant = .{
        .meta = meta,
        .qualifier = .{ .parts = parts, .span = span },
        .payload = payload,
    } };

    const ct = try patternToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToPattern(alloc, &interner, ct);

    try std.testing.expect(back.* == .tagged_union_variant);
    try std.testing.expectEqual(@as(usize, 2), back.tagged_union_variant.qualifier.parts.len);
    try std.testing.expect(std.mem.eql(u8, interner.get(back.tagged_union_variant.qualifier.parts[0]), "Option"));
    try std.testing.expect(std.mem.eql(u8, interner.get(back.tagged_union_variant.qualifier.parts[1]), "Some"));
    try std.testing.expect(back.tagged_union_variant.payload != null);
    try std.testing.expect(back.tagged_union_variant.payload.?.* == .bind);
    try std.testing.expect(std.mem.eql(u8, interner.get(back.tagged_union_variant.payload.?.bind.name), "v"));
}

test "round-trip: pipe" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};

    const lhs = try alloc.create(ast.Expr);
    lhs.* = .{ .int_literal = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .value = 5 } };
    const callee = try alloc.create(ast.Expr);
    callee.* = .{ .var_ref = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .name = try interner.intern("foo") } };
    const rhs = try alloc.create(ast.Expr);
    rhs.* = .{ .call = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .callee = callee, .args = &.{} } };

    const orig = try alloc.create(ast.Expr);
    orig.* = .{ .pipe = .{ .meta = .{ .span = .{ .start = 0, .end = 0 } }, .lhs = lhs, .rhs = rhs } };

    const ct = try exprToCtValue(alloc, &interner, &store, orig);
    const back = try ctValueToExpr(alloc, &interner, ct);

    try std.testing.expect(back.* == .pipe);
    try std.testing.expect(back.pipe.lhs.* == .int_literal);
    try std.testing.expectEqual(@as(i64, 5), back.pipe.lhs.int_literal.value);
}

// ============================================================
// Declaration round-trip tests (Phase 5)
// ============================================================

test "round-trip: function declaration to CtValue" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };

    // Build: pub fn add(a :: i64, b :: i64) -> i64 { a + b }
    const a_name = try interner.intern("a");
    const b_name = try interner.intern("b");
    const add_name = try interner.intern("add");

    const a_pat = try alloc.create(ast.Pattern);
    a_pat.* = .{ .bind = .{ .meta = meta, .name = a_name } };
    const b_pat = try alloc.create(ast.Pattern);
    b_pat.* = .{ .bind = .{ .meta = meta, .name = b_name } };

    const i64_type = try alloc.create(ast.TypeExpr);
    i64_type.* = .{ .name = .{ .meta = meta, .name = try interner.intern("i64"), .args = &.{} } };

    const a_ref = try alloc.create(ast.Expr);
    a_ref.* = .{ .var_ref = .{ .meta = meta, .name = a_name } };
    const b_ref = try alloc.create(ast.Expr);
    b_ref.* = .{ .var_ref = .{ .meta = meta, .name = b_name } };
    const body_expr = try alloc.create(ast.Expr);
    body_expr.* = .{ .binary_op = .{ .meta = meta, .op = .add, .lhs = a_ref, .rhs = b_ref } };

    const params = try alloc.alloc(ast.Param, 2);
    params[0] = .{ .meta = meta, .pattern = a_pat, .type_annotation = i64_type };
    params[1] = .{ .meta = meta, .pattern = b_pat, .type_annotation = i64_type };

    const body = try alloc.alloc(ast.Stmt, 1);
    body[0] = .{ .expr = body_expr };

    const clauses = try alloc.alloc(ast.FunctionClause, 1);
    clauses[0] = .{
        .meta = meta,
        .params = params,
        .return_type = i64_type,
        .refinement = null,
        .type_bounds = &.{},
        .body = body,
    };

    const func_decl = try alloc.create(ast.FunctionDecl);
    func_decl.* = .{
        .meta = meta,
        .name = add_name,
        .visibility = .public,
        .clauses = clauses,
    };

    // Convert to CtValue
    const item: ast.StructItem = .{ .function = func_decl };
    const ct = try structItemToCtValue(alloc, &interner, &store, item);

    // Should be a 3-tuple with form :fn
    try std.testing.expect(ct == .tuple);
    try std.testing.expectEqual(@as(usize, 3), ct.tuple.elems.len);
    try std.testing.expect(ct.tuple.elems[0] == .atom);
    try std.testing.expect(std.mem.eql(u8, ct.tuple.elems[0].atom, "fn"));

    // Round-trip back
    const back = try ctValueToStructItem(alloc, &interner, ct);
    try std.testing.expect(back != null);
    try std.testing.expect(back.? == .function);
}

test "RESIDUAL-05: macro data cannot carry compiler provenance — decoded functions are always source" {
    // `FunctionDecl.origin == .compiler_generated` is what admits a
    // declaration into the reserved compiler helper namespaces
    // (`__for_N`, ...). Provenance has no data representation, so a
    // quoted or macro-built function — even one built from a genuinely
    // compiler-minted declaration — decodes as `.source` and a source
    // claim on a reserved name is still rejected by the collector.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };

    const state_name = try interner.intern("state");
    const state_pattern = try alloc.create(ast.Pattern);
    state_pattern.* = .{ .bind = .{ .meta = meta, .name = state_name } };
    const state_reference = try alloc.create(ast.Expr);
    state_reference.* = .{ .var_ref = .{ .meta = meta, .name = state_name } };

    const params = try alloc.alloc(ast.Param, 1);
    params[0] = .{ .meta = meta, .pattern = state_pattern, .type_annotation = null };
    const body = try alloc.alloc(ast.Stmt, 1);
    body[0] = .{ .expr = state_reference };
    const clauses = try alloc.alloc(ast.FunctionClause, 1);
    clauses[0] = .{
        .meta = meta,
        .params = params,
        .return_type = null,
        .refinement = null,
        .type_bounds = &.{},
        .body = body,
    };
    const helper_decl = try alloc.create(ast.FunctionDecl);
    helper_decl.* = .{
        .meta = meta,
        .name = try interner.intern("__for_0"),
        .visibility = .private,
        .clauses = clauses,
        .origin = .compiler_generated,
    };

    const encoded = try structItemToCtValue(alloc, &interner, &store, .{ .priv_function = helper_decl });
    const decoded = (try ctValueToStructItem(alloc, &interner, encoded)).?;
    try std.testing.expect(decoded == .priv_function);
    try std.testing.expectEqualStrings("__for_0", interner.get(decoded.priv_function.name));
    try std.testing.expectEqual(ast.FunctionDecl.Origin.source, decoded.priv_function.origin);
}

test "RESIDUAL-05: decoding an anonymous function mints a fresh compiler-owned name and ignores the data atom" {
    // The anonymous-function form `{:fn, meta, [name, params, body, ...]}`
    // carries a name atom, but the name of an anonymous function is the
    // compiler's: a macro returning `{:fn, [], [:__for_0, [:state], body]}`
    // must not mint a function in desugar's `__for_N` helper namespace
    // (the collector admits anonymous functions by provenance, and the
    // family would shadow the comprehension helper in the enclosing clause
    // scope). Decoding mints a fresh `__anon_fn_` name instead.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };

    const state_name = try interner.intern("state");
    const state_pattern = try alloc.create(ast.Pattern);
    state_pattern.* = .{ .bind = .{ .meta = meta, .name = state_name } };
    const state_reference = try alloc.create(ast.Expr);
    state_reference.* = .{ .var_ref = .{ .meta = meta, .name = state_name } };
    const params = try alloc.alloc(ast.Param, 1);
    params[0] = .{ .meta = meta, .pattern = state_pattern, .type_annotation = null };
    const body = try alloc.alloc(ast.Stmt, 1);
    body[0] = .{ .expr = state_reference };
    const clauses = try alloc.alloc(ast.FunctionClause, 1);
    clauses[0] = .{
        .meta = meta,
        .params = params,
        .return_type = null,
        .refinement = null,
        .type_bounds = &.{},
        .body = body,
    };
    const forged_decl = try alloc.create(ast.FunctionDecl);
    forged_decl.* = .{
        .meta = meta,
        .name = try interner.intern("__for_0"),
        .visibility = .private,
        .clauses = clauses,
    };
    const anonymous = try alloc.create(ast.Expr);
    anonymous.* = .{ .anonymous_function = .{ .meta = meta, .decl = forged_decl } };

    // The critic's data: `{:fn, [], [:__for_0, [:state], state]}`.
    const forged_data = try exprToCtValue(alloc, &interner, &store, anonymous);
    try std.testing.expectEqualStrings("__for_0", forged_data.tuple.elems[2].list.elems[0].atom);

    const first = try ctValueToExpr(alloc, &interner, forged_data);
    const second = try ctValueToExpr(alloc, &interner, forged_data);
    try std.testing.expect(first.* == .anonymous_function);
    try std.testing.expect(second.* == .anonymous_function);
    const first_name = interner.get(first.anonymous_function.decl.name);
    const second_name = interner.get(second.anonymous_function.decl.name);
    try std.testing.expect(std.mem.startsWith(u8, first_name, "__anon_fn_"));
    try std.testing.expect(std.mem.startsWith(u8, second_name, "__anon_fn_"));
    // Fresh per decode: two expansions of one quote never share a name.
    try std.testing.expect(first.anonymous_function.decl.name != second.anonymous_function.decl.name);
    // The decoder minted the name, so the declaration is compiler-owned.
    try std.testing.expectEqual(ast.FunctionDecl.Origin.compiler_generated, first.anonymous_function.decl.origin);
    // The rest of the function survives decoding unchanged.
    try std.testing.expectEqual(@as(usize, 1), first.anonymous_function.decl.clauses[0].params.len);
}

test "round-trip: where bounds survive a function declaration round trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };

    // Build: pub fn same(value :: width) -> width where width :: Numbers.Integer { value }
    const value_name = try interner.intern("value");
    const width_name = try interner.intern("width");
    const value_pattern = try alloc.create(ast.Pattern);
    value_pattern.* = .{ .bind = .{ .meta = meta, .name = value_name } };
    const width_type = try alloc.create(ast.TypeExpr);
    width_type.* = .{ .variable = .{ .meta = meta, .name = width_name } };
    const value_reference = try alloc.create(ast.Expr);
    value_reference.* = .{ .var_ref = .{ .meta = meta, .name = value_name } };

    const params = try alloc.alloc(ast.Param, 1);
    params[0] = .{ .meta = meta, .pattern = value_pattern, .type_annotation = width_type };
    const body = try alloc.alloc(ast.Stmt, 1);
    body[0] = .{ .expr = value_reference };
    const bound_parts = try alloc.alloc(ast.StringId, 2);
    bound_parts[0] = try interner.intern("Numbers");
    bound_parts[1] = try interner.intern("Integer");
    const bounds = try alloc.alloc(ast.TypeBound, 1);
    bounds[0] = .{ .meta = meta, .variable = width_name, .bound = .{ .parts = bound_parts, .span = meta.span } };

    const clauses = try alloc.alloc(ast.FunctionClause, 1);
    clauses[0] = .{
        .meta = meta,
        .params = params,
        .return_type = width_type,
        .refinement = null,
        .type_bounds = bounds,
        .body = body,
    };
    const func_decl = try alloc.create(ast.FunctionDecl);
    func_decl.* = .{
        .meta = meta,
        .name = try interner.intern("same"),
        .visibility = .public,
        .clauses = clauses,
    };

    const ct = try structItemToCtValue(alloc, &interner, &store, .{ .function = func_decl });
    const back = (try ctValueToStructItem(alloc, &interner, ct)).?;
    const decoded_bounds = back.function.clauses[0].type_bounds;
    try std.testing.expectEqual(@as(usize, 1), decoded_bounds.len);
    try std.testing.expectEqualStrings("width", interner.get(decoded_bounds[0].variable));
    try std.testing.expectEqual(@as(usize, 2), decoded_bounds[0].bound.parts.len);
    try std.testing.expectEqualStrings("Numbers", interner.get(decoded_bounds[0].bound.parts[0]));
    try std.testing.expectEqualStrings("Integer", interner.get(decoded_bounds[0].bound.parts[1]));

    // The anonymous-function form carries the same bounds positionally.
    const anonymous = try alloc.create(ast.Expr);
    anonymous.* = .{ .anonymous_function = .{ .meta = meta, .decl = func_decl } };
    const anonymous_ct = try exprToCtValue(alloc, &interner, &store, anonymous);
    const anonymous_back = try ctValueToExpr(alloc, &interner, anonymous_ct);
    const anonymous_bounds = anonymous_back.anonymous_function.decl.clauses[0].type_bounds;
    try std.testing.expectEqual(@as(usize, 1), anonymous_bounds.len);
    try std.testing.expectEqualStrings("width", interner.get(anonymous_bounds[0].variable));
    try std.testing.expectEqualStrings("Integer", interner.get(anonymous_bounds[0].bound.parts[1]));
}

test "round-trip: struct declaration to CtValue" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var interner = ast.StringInterner.init(alloc);
    var store = AllocationStore{};
    const meta = ast.NodeMeta{ .span = .{ .start = 0, .end = 0 } };

    // Build: pub struct Point { x :: i64, y :: i64 }
    const i64_type = try alloc.create(ast.TypeExpr);
    i64_type.* = .{ .name = .{ .meta = meta, .name = try interner.intern("i64"), .args = &.{} } };

    const fields = try alloc.alloc(ast.StructFieldDecl, 2);
    fields[0] = .{ .meta = meta, .name = try interner.intern("x"), .type_expr = i64_type, .default = null };
    fields[1] = .{ .meta = meta, .name = try interner.intern("y"), .type_expr = i64_type, .default = null };

    const name_parts = try alloc.alloc(ast.StringId, 1);
    name_parts[0] = try interner.intern("Point");
    const struct_decl = try alloc.create(ast.StructDecl);
    struct_decl.* = .{
        .meta = meta,
        .name = .{ .parts = name_parts, .span = .{ .start = 0, .end = 0 } },
        .fields = fields,
    };

    // Convert to CtValue
    const item: ast.StructItem = .{ .struct_decl = struct_decl };
    const ct = try structItemToCtValue(alloc, &interner, &store, item);

    // Should be a 3-tuple with form :struct
    try std.testing.expect(ct == .tuple);
    try std.testing.expectEqual(@as(usize, 3), ct.tuple.elems.len);
    try std.testing.expect(ct.tuple.elems[0] == .atom);
    try std.testing.expect(std.mem.eql(u8, ct.tuple.elems[0].atom, "struct"));

    // Round-trip back
    const back = try ctValueToStructItem(alloc, &interner, ct);
    try std.testing.expect(back != null);
    try std.testing.expect(back.? == .struct_decl);
}

// ============================================================
// The round trip of every syntax node
//
// A macro is handed its caller's program as data, and the program goes on from
// what the macro hands back. A field that the codec does not carry is gone from
// that program, and nothing says so. These tests give every field of every node
// a value of its own, send the node through the codec and compare field by
// field. They read the fields off the types in ast.zig: a field that is added
// to a node fails here until the codec carries it or the list below explains it.
// ============================================================

/// What macro data leaves out on purpose, as the type and the name of a field.
const fields_left_out_of_macro_data = .{
    // Not written in a program: the collector and the macro engine set these on
    // the nodes that come back, and a macro must not claim the compiler as the
    // origin of its function.
    .{ ast.NodeMeta, "scope_id" },
    .{ ast.NodeMeta, "expansion" },
    .{ ast.FunctionDecl, "origin" },
    // A declaration stands where its macro is called, which the macro engine
    // knows. A declaration among statements keeps its own position, see the
    // test of that below.
    .{ ast.FunctionDecl, "meta" },
    .{ ast.FunctionClause, "meta" },
    .{ ast.StructDecl, "meta" },
    .{ ast.UnionDecl, "meta" },
    .{ ast.TypeDecl, "meta" },
    .{ ast.OpaqueDecl, "meta" },
    .{ ast.AliasDecl, "meta" },
    .{ ast.ImportDecl, "meta" },
    .{ ast.UseDecl, "meta" },
    .{ ast.AttributeDecl, "meta" },
    // The positions of parts that data writes without a node: a type is the
    // atom of its name, a list the list of its elements, a struct name the list
    // of its parts, a parameter its pattern and its type, a field and a variant
    // a name with a type.
    .{ ast.ListExpr, "meta" },
    .{ ast.ListPattern, "meta" },
    .{ ast.StructName, "span" },
    .{ ast.Param, "meta" },
    .{ ast.StructFieldDecl, "meta" },
    .{ ast.UnionVariant, "meta" },
    .{ ast.TypeNameExpr, "meta" },
    .{ ast.TypeVarExpr, "meta" },
    .{ ast.TypeTupleExpr, "meta" },
    .{ ast.TypeListExpr, "meta" },
    .{ ast.TypeMapExpr, "meta" },
    .{ ast.TypeStructExpr, "meta" },
    .{ ast.TypeUnionExpr, "meta" },
    .{ ast.TypeFunExpr, "meta" },
    .{ ast.TypeLiteralExpr, "meta" },
    .{ ast.TypeNeverExpr, "meta" },
    .{ ast.TypeUnquoteExpr, "meta" },
};

fn isLeftOutOfMacroData(comptime T: type, comptime field_name: []const u8) bool {
    for (fields_left_out_of_macro_data) |left_out| {
        if (T == left_out[0] and std.mem.eql(u8, field_name, left_out[1])) return true;
    }
    return false;
}

/// Fills syntax nodes for the round trip. The fields come from the type of the
/// node, and no two names or numbers in a node are the same, so a field that is
/// lost, left at its default or swapped with another one shows.
const SyntaxSampler = struct {
    allocator: Allocator,
    interner: *ast.StringInterner,
    optional_parts: OptionalParts,
    /// Which variant of a union or an enum inside the node to take, counted
    /// around all of them.
    choice: usize,
    in_pattern: bool = false,
    in_quote: bool = false,
    bare_metadata: bool = false,
    name_count: u32 = 0,

    /// What to do with the parts that a node can do without: nothing, or lists
    /// of no, one or several elements.
    const OptionalParts = enum { left_out, empty, single, filled };

    /// As many as the longest enum in a node has values, `ast.BinaryOp.Op`.
    const choice_count = 16;

    fn name(self: *SyntaxSampler, comptime prefix: []const u8) Allocator.Error!ast.StringId {
        self.name_count += 1;
        const text = try std.fmt.allocPrint(self.allocator, prefix ++ "_{d}", .{self.name_count});
        return self.interner.intern(text);
    }

    fn make(self: *SyntaxSampler, comptime T: type) Allocator.Error!T {
        switch (T) {
            bool => return self.choice % 2 == 0,
            u16 => {
                self.name_count += 1;
                return @intCast(self.name_count);
            },
            u32 => return self.name("name"),
            i64 => return @intCast(try self.name("number")),
            f64 => return @as(f64, @floatFromInt(try self.name("number"))) + 0.5,
            void => return {},
            ast.NodeMeta => {
                const optional_parts = self.optional_parts;
                defer self.optional_parts = optional_parts;
                self.optional_parts = if (self.bare_metadata) .left_out else .filled;
                return self.makeFields(T);
            },
            scope_mod.ScopeSet => {
                var scopes: scope_mod.ScopeSet = .empty;
                try scopes.add(self.allocator, try self.name("scope"));
                try scopes.add(self.allocator, try self.name("scope"));
                return scopes;
            },
            ast.StructName => {
                var struct_name = try self.makeFields(T);
                const parts = try self.allocator.alloc(ast.StringId, if (self.optional_parts == .left_out) 1 else 2);
                for (parts) |*part| part.* = try self.name("Name");
                struct_name.parts = parts;
                return struct_name;
            },
            ast.TypeNameExpr => {
                var type_name = try self.makeFields(T);
                type_name.name = try self.name("Name");
                return type_name;
            },
            // What does not name its ownership has the default one.
            ast.Param => {
                var param = try self.makeFields(T);
                if (!param.ownership_explicit) param.ownership = .shared;
                return param;
            },
            ast.TypeFunExpr => {
                var function = try self.makeFields(T);
                if (!function.return_ownership_explicit) function.return_ownership = .shared;
                const ownerships = try self.allocator.dupe(ast.Ownership, function.param_ownerships);
                const explicit = try self.allocator.alloc(bool, ownerships.len);
                for (ownerships, explicit, 0..) |*ownership, *is_explicit, index| {
                    is_explicit.* = index % 2 == 0;
                    if (!is_explicit.*) ownership.* = .shared;
                }
                function.param_ownerships = ownerships;
                function.param_ownerships_explicit = explicit;
                return function;
            },
            ast.TypeUnquoteExpr => {
                var unquoted = try self.makeFields(T);
                unquoted.expr = try self.unquote();
                return unquoted;
            },
            ast.StructExpr => {
                var literal = try self.makeFields(T);
                if (literal.type_args.len > 0) literal.type_args_parens_present = true;
                return literal;
            },
            ast.StructDecl => {
                var declaration = try self.makeFields(T);
                if (declaration.type_param_defaults.len > 1) {
                    const defaults = try self.allocator.dupe(?*const ast.TypeExpr, declaration.type_param_defaults);
                    defaults[0] = null;
                    declaration.type_param_defaults = defaults;
                }
                return declaration;
            },
            ast.FunctionDecl => {
                var declaration = try self.makeFields(T);
                declaration.name_expr = null;
                if (self.in_quote) {
                    declaration.name = try self.interner.intern(ast.unquoted_name_placeholder);
                    declaration.name_expr = try self.unquote();
                }
                return declaration;
            },
            ast.FunctionClause => {
                var clause = try self.makeFields(T);
                if (self.in_quote) {
                    const computed = try self.allocator.create(ast.TypeExpr);
                    computed.* = .{ .unquote_expr = try self.make(ast.TypeUnquoteExpr) };
                    clause.return_type = computed;
                }
                return clause;
            },
            ast.AnonymousFunctionExpr => {
                var closure = try self.makeFields(T);
                const declaration = try self.allocator.create(ast.FunctionDecl);
                declaration.* = try self.make(ast.FunctionDecl);
                declaration.name_expr = null;
                declaration.clauses = declaration.clauses[0..1];
                closure.decl = declaration;
                return closure;
            },
            ast.CallExpr => {
                var call = try self.makeFields(T);
                call.callee = try self.callee();
                return call;
            },
            ast.BinarySegmentType => {
                var type_spec = try self.makeVariant(T, self.choice);
                if (type_spec == .float) type_spec.float.bits = 32;
                return type_spec;
            },
            ast.BinarySegment => {
                var segment = try self.makeFields(T);
                segment.value = if (self.in_pattern)
                    .{ .pattern = try self.make(*const ast.Pattern) }
                else
                    .{ .expr = try self.make(*const ast.Expr) };
                if (self.choice % 2 == 1) segment.value = .{ .string_literal = try self.name("text") };
                if (!ast.binarySegmentTypeAllowsEndianness(segment.type_spec)) segment.endianness = .big;
                if (!ast.binarySegmentTypeAllowsExplicitSize(segment.type_spec)) segment.size = null;
                return segment;
            },
            else => {},
        }
        switch (@typeInfo(T)) {
            .@"struct" => return self.makeFields(T),
            .@"union" => return self.makeVariant(T, self.choice),
            .@"enum" => return std.enums.values(T)[self.choice % std.enums.values(T).len],
            .optional => |optional| return if (self.optional_parts == .left_out) null else try self.make(optional.child),
            .pointer => |pointer| switch (pointer.size) {
                .slice => return self.makeSlice(pointer.child),
                .one => return self.makeNested(pointer.child),
                else => comptime unreachable,
            },
            else => comptime unreachable,
        }
    }

    fn makeFields(self: *SyntaxSampler, comptime T: type) Allocator.Error!T {
        var value: T = undefined;
        inline for (@typeInfo(T).@"struct".fields) |field| {
            const default = comptime field.defaultValue();
            @field(value, field.name) = if (default != null and self.optional_parts == .left_out)
                default.?
            else
                try self.make(field.type);
        }
        return value;
    }

    fn makeVariant(self: *SyntaxSampler, comptime T: type, index: usize) Allocator.Error!T {
        const variants = @typeInfo(T).@"union".fields;
        inline for (variants, 0..) |variant, variant_index| {
            if (variant_index == index % variants.len) {
                return @unionInit(T, variant.name, try self.make(variant.type));
            }
        }
        unreachable;
    }

    /// The elements of a list: one of each kind, or three when there is just one.
    fn makeSlice(self: *SyntaxSampler, comptime Element: type) Allocator.Error![]const Element {
        const kinds = if (@typeInfo(Element) == .@"union") @typeInfo(Element).@"union".fields.len else 1;
        const length: usize = switch (self.optional_parts) {
            .filled => @max(kinds, 3),
            .single => 1,
            // A function without a clause cannot be written.
            .left_out, .empty => if (Element == ast.FunctionClause) 1 else 0,
        };
        const elements = try self.allocator.alloc(Element, length);
        const first_kind = if (length == 1) self.choice else 0;
        for (elements, first_kind..) |*element, index| {
            element.* = switch (Element) {
                ast.Stmt => try self.statement(index),
                ast.StructItem => try self.structItem(index),
                else => if (kinds > 1) try self.makeVariant(Element, index) else try self.make(Element),
            };
        }
        return elements;
    }

    /// A node inside the one that is being filled, as small as it can be.
    fn makeNested(self: *SyntaxSampler, comptime T: type) Allocator.Error!*const T {
        const optional_parts = self.optional_parts;
        defer self.optional_parts = optional_parts;
        self.optional_parts = .left_out;

        const node = try self.allocator.create(T);
        node.* = switch (T) {
            ast.Expr => .{ .var_ref = try self.make(ast.VarRef) },
            ast.Pattern => .{ .bind = try self.make(ast.BindPattern) },
            ast.TypeExpr => .{ .name = try self.make(ast.TypeNameExpr) },
            // One expansion is inside another without an end.
            ast.ExpansionInfo => .{ .call_site = try self.make(ast.SourceSpan), .macro_name = try self.name("name") },
            else => try self.make(T),
        };
        return node;
    }

    fn unquote(self: *SyntaxSampler) Allocator.Error!*const ast.Expr {
        const node = try self.allocator.create(ast.Expr);
        node.* = .{ .unquote_expr = try self.make(ast.UnquoteExpr) };
        return node;
    }

    /// What a call calls: a name, a function of a value, the variant of a union
    /// or the result of another call.
    fn callee(self: *SyntaxSampler) Allocator.Error!*const ast.Expr {
        const node = try self.allocator.create(ast.Expr);
        node.* = switch (self.choice % 4) {
            0 => .{ .var_ref = try self.make(ast.VarRef) },
            1 => .{ .field_access = try self.make(ast.FieldAccess) },
            2 => .{ .struct_ref = try self.make(ast.StructRef) },
            3 => .{ .call = .{
                .meta = try self.make(ast.NodeMeta),
                .callee = try self.make(*const ast.Expr),
                .args = &.{},
            } },
            else => unreachable,
        };
        return node;
    }

    fn statement(self: *SyntaxSampler, index: usize) Allocator.Error!ast.Stmt {
        var stmt = try self.makeVariant(ast.Stmt, index);
        if (stmt == .attribute) stmt.attribute = try self.settingAttribute(stmt.attribute);
        return stmt;
    }

    /// `attribute` with a value. Among statements a name without one is a read
    /// of the attribute.
    fn settingAttribute(self: *SyntaxSampler, attribute: *const ast.AttributeDecl) Allocator.Error!*const ast.AttributeDecl {
        const setting = try self.allocator.create(ast.AttributeDecl);
        setting.* = attribute.*;
        if (setting.value == null) setting.value = try self.make(*const ast.Expr);
        return setting;
    }

    fn structItem(self: *SyntaxSampler, index: usize) Allocator.Error!ast.StructItem {
        var item = try self.makeVariant(ast.StructItem, index);
        try self.matchVisibility(&item);
        return item;
    }

    /// Give a function the visibility that its place among the items has.
    fn matchVisibility(self: *SyntaxSampler, item: *ast.StructItem) Allocator.Error!void {
        const declaration, const visibility: ast.FunctionDecl.Visibility = switch (item.*) {
            .function, .macro => |*declaration| .{ declaration, .public },
            .priv_function, .priv_macro => |*declaration| .{ declaration, .private },
            else => return,
        };
        const visible = try self.allocator.create(ast.FunctionDecl);
        visible.* = declaration.*.*;
        visible.visibility = visibility;
        declaration.* = visible;
    }
};

/// Fail when `actual`, which came back from the codec, differs from `expected`
/// in something that macro data carries. The fields that lead to the difference
/// are printed, the innermost first.
fn expectCarried(comptime T: type, expected: T, actual: T) anyerror!void {
    switch (T) {
        scope_mod.ScopeSet => return std.testing.expectEqualSlices(scope_mod.ScopeId, expected.slice(), actual.slice()),
        // Parentheses only group, and data is grouped already.
        ast.Pattern, ast.TypeExpr => if (expected == .paren) return expectCarried(T, expected.paren.inner.*, actual),
        ast.CallExpr => if (expected.callee.* == .var_ref) {
            // A called name is the form of its call and has no node of its own.
            try std.testing.expectEqual(.var_ref, std.meta.activeTag(actual.callee.*));
            try std.testing.expectEqual(expected.callee.var_ref.name, actual.callee.var_ref.name);
            return expectFieldsCarried(T, expected, actual, &.{"callee"});
        },
        ast.AnonymousFunctionExpr => {
            // The compiler names and owns every closure.
            try expectFieldsCarried(T, expected, actual, &.{"decl"});
            return expectFieldsCarried(ast.FunctionDecl, expected.decl.*, actual.decl.*, &.{ "name", "visibility" });
        },
        else => {},
    }
    switch (@typeInfo(T)) {
        .void => {},
        .bool, .int, .float, .@"enum" => try std.testing.expectEqual(expected, actual),
        .@"struct" => try expectFieldsCarried(T, expected, actual, &.{}),
        .@"union" => {
            try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
            switch (expected) {
                inline else => |payload, tag| {
                    errdefer std.debug.print("    in {s}.{s}\n", .{ @typeName(T), @tagName(tag) });
                    try expectCarried(@TypeOf(payload), payload, @field(actual, @tagName(tag)));
                },
            }
        },
        .optional => |optional| {
            try std.testing.expectEqual(expected != null, actual != null);
            if (expected) |present| try expectCarried(optional.child, present, actual.?);
        },
        .pointer => |pointer| switch (pointer.size) {
            .one => try expectCarried(pointer.child, expected.*, actual.*),
            .slice => {
                try std.testing.expectEqual(expected.len, actual.len);
                for (expected, actual) |expected_element, actual_element| {
                    try expectCarried(pointer.child, expected_element, actual_element);
                }
            },
            else => comptime unreachable,
        },
        else => comptime unreachable,
    }
}

fn expectFieldsCarried(
    comptime T: type,
    expected: T,
    actual: T,
    comptime compared_elsewhere: []const []const u8,
) anyerror!void {
    inline for (@typeInfo(T).@"struct".fields) |field| {
        const skipped = comptime isLeftOutOfMacroData(T, field.name) or for (compared_elsewhere) |other| {
            if (std.mem.eql(u8, field.name, other)) break true;
        } else false;
        if (!skipped) {
            errdefer std.debug.print("    in {s}.{s}\n", .{ @typeName(T), field.name });
            try expectCarried(field.type, @field(expected, field.name), @field(actual, field.name));
        }
    }
}

fn syntaxNodeToCtValue(
    comptime Node: type,
    alloc: Allocator,
    interner: *ast.StringInterner,
    store: *AllocationStore,
    node: *const Node,
) !CtValue {
    return switch (Node) {
        ast.Expr => exprToCtValue(alloc, interner, store, node),
        ast.Pattern => patternToCtValue(alloc, interner, store, node),
        ast.TypeExpr => typeExprToCtValue(alloc, interner, store, node),
        ast.Stmt => stmtToCtValue(alloc, interner, store, node.*),
        ast.StructItem => structItemToCtValue(alloc, interner, store, node.*),
        else => comptime unreachable,
    };
}

fn ctValueToSyntaxNode(comptime Node: type, alloc: Allocator, interner: *ast.StringInterner, value: CtValue) !Node {
    return switch (Node) {
        ast.Expr => (try ctValueToExpr(alloc, interner, value)).*,
        ast.Pattern => (try ctValueToPattern(alloc, interner, value)).*,
        ast.TypeExpr => (try ctValueToTypeExpr(alloc, interner, value)).*,
        ast.Stmt => try ctValueToStmt(alloc, interner, value),
        ast.StructItem => (try ctValueToStructItem(alloc, interner, value)) orelse error.NotAStructItem,
        else => comptime unreachable,
    };
}

/// A `Node` of the kind `variant_name`, filled by `sampler`.
fn sampleSyntaxNode(comptime Node: type, comptime variant_name: []const u8, sampler: *SyntaxSampler) !Node {
    const Payload = @FieldType(Node, variant_name);
    sampler.in_pattern = Node == ast.Pattern;
    sampler.in_quote = Node == ast.Expr and comptime std.mem.eql(u8, variant_name, "quote_expr");
    sampler.bare_metadata = sampler.optional_parts == .left_out;

    const payload: Payload = if (@typeInfo(Payload) == .pointer) blk: {
        const target = try sampler.allocator.create(@typeInfo(Payload).pointer.child);
        target.* = try sampler.make(@typeInfo(Payload).pointer.child);
        break :blk target;
    } else try sampler.make(Payload);

    var node = @unionInit(Node, variant_name, payload);
    if (Node == ast.StructItem) try sampler.matchVisibility(&node);
    if (Node == ast.Stmt and node == .attribute) node.attribute = try sampler.settingAttribute(node.attribute);
    return node;
}

/// An expression among the items of a struct is encoded as an expression, and a
/// type that a macro computes stands only in a quote.
fn isTestedAsAnotherNode(comptime Node: type, comptime variant_name: []const u8) bool {
    return (Node == ast.StructItem and std.mem.eql(u8, variant_name, "struct_level_expr")) or
        (Node == ast.TypeExpr and std.mem.eql(u8, variant_name, "unquote_expr"));
}

/// Whether every value that a node of this kind can have in its fields comes
/// back from the codec. Prints the first one that does not.
fn syntaxNodeSurvives(comptime Node: type, comptime variant_name: []const u8) !bool {
    for (std.enums.values(SyntaxSampler.OptionalParts)) |optional_parts| {
        for (0..SyntaxSampler.choice_count) |choice| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            var interner = ast.StringInterner.init(alloc);
            var sampler = SyntaxSampler{ .allocator = alloc, .interner = &interner, .optional_parts = optional_parts, .choice = choice };
            // Position 0 is written by leaving it out.
            _ = try sampler.name("first");

            const node = try sampleSyntaxNode(Node, variant_name, &sampler);
            var store = AllocationStore{};
            const encoded = try syntaxNodeToCtValue(Node, alloc, &interner, &store, &node);
            const comparison = if (ctValueToSyntaxNode(Node, alloc, &interner, encoded)) |decoded|
                expectCarried(Node, node, decoded)
            else |err|
                err;
            comparison catch |err| {
                std.debug.print("lost: {s}.{s} with its optional parts {t}, choice {d}: {s}\n\n", .{ @typeName(Node), variant_name, optional_parts, choice, @errorName(err) });
                return false;
            };
        }
    }
    return true;
}

test "a declaration among statements keeps its position" {
    inline for (.{ "function_decl", "macro_decl", "import_decl", "attribute" }) |variant_name| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var interner = ast.StringInterner.init(alloc);
        var sampler = SyntaxSampler{ .allocator = alloc, .interner = &interner, .optional_parts = .filled, .choice = 0 };
        const node = try sampleSyntaxNode(ast.Stmt, variant_name, &sampler);
        var store = AllocationStore{};
        const decoded = try ctValueToStmt(alloc, &interner, try stmtToCtValue(alloc, &interner, &store, node));

        errdefer std.debug.print("in a {s}\n", .{variant_name});
        try std.testing.expectEqualStrings(variant_name, @tagName(decoded));
        const declaration = @field(node, variant_name);
        const decoded_declaration = @field(decoded, variant_name);
        try std.testing.expectEqual(declaration.meta.span, decoded_declaration.meta.span);
        if (@TypeOf(declaration) == *const ast.FunctionDecl) {
            for (declaration.clauses, decoded_declaration.clauses) |clause, decoded_clause| {
                try std.testing.expectEqual(clause.meta.span, decoded_clause.meta.span);
            }
        }
    }
}

test "every field of every syntax node survives the round trip through macro data" {
    var lost: usize = 0;
    inline for (.{ ast.Expr, ast.Pattern, ast.TypeExpr, ast.Stmt, ast.StructItem }) |Node| {
        inline for (@typeInfo(Node).@"union".fields) |variant| {
            if (comptime isTestedAsAnotherNode(Node, variant.name)) continue;
            if (!try syntaxNodeSurvives(Node, variant.name)) lost += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), lost);
}

/// Runs the codec on a `Node` with an allocator that fails, and frees what it
/// made when that does not happen.
fn SyntaxNodeCleanup(comptime Node: type) type {
    return struct {
        fn encode(allocator: Allocator, interner: *ast.StringInterner, node: *const Node) !void {
            var store = AllocationStore{};
            defer store.deinit(allocator);
            const value = try syntaxNodeToCtValue(Node, allocator, interner, &store, node);
            deinitTemporaryCtValue(allocator, &store, value);
        }

        fn decode(allocator: Allocator, value: CtValue) !void {
            var interner = ast.StringInterner.init(allocator);
            defer interner.deinit();
            switch (Node) {
                ast.Expr => deinitDecodedExpr(allocator, try ctValueToExpr(allocator, &interner, value)),
                ast.Pattern => deinitDecodedPattern(allocator, try ctValueToPattern(allocator, &interner, value)),
                ast.TypeExpr => deinitDecodedTypeExpr(allocator, try ctValueToTypeExpr(allocator, &interner, value)),
                ast.Stmt => deinitDecodedStmt(allocator, try ctValueToStmt(allocator, &interner, value)),
                ast.StructItem => deinitDecodedStructItem(allocator, (try ctValueToStructItem(allocator, &interner, value)).?),
                else => comptime unreachable,
            }
        }
    };
}

fn expectSyntaxNodeCleanup(comptime Node: type, comptime variant_name: []const u8) !void {
    // As many choices as there are kinds of callee, the longest union in a node.
    for (0..4) |choice| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var interner = ast.StringInterner.init(alloc);
        var sampler = SyntaxSampler{ .allocator = alloc, .interner = &interner, .optional_parts = .filled, .choice = choice };
        const node = try sampleSyntaxNode(Node, variant_name, &sampler);
        var store = AllocationStore{};
        const encoded = try syntaxNodeToCtValue(Node, alloc, &interner, &store, &node);

        // The check counts what is freed by itself, so it does not need the
        // testing allocator, which would make its many runs slow.
        errdefer std.debug.print("in {s}.{s}, choice {d}\n", .{ @typeName(Node), variant_name, choice });
        try std.testing.checkAllAllocationFailures(alloc, SyntaxNodeCleanup(Node).encode, .{ &interner, &node });
        try std.testing.checkAllAllocationFailures(alloc, SyntaxNodeCleanup(Node).decode, .{encoded});
    }
}

test "converting a syntax node to macro data and back frees everything when an allocation fails" {
    inline for (.{ ast.Expr, ast.Pattern, ast.TypeExpr, ast.Stmt, ast.StructItem }) |Node| {
        inline for (@typeInfo(Node).@"union".fields) |variant| {
            if (comptime isTestedAsAnotherNode(Node, variant.name)) continue;
            try expectSyntaxNodeCleanup(Node, variant.name);
        }
    }
}
