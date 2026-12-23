const std = @import("std");
const Lexer = @import("lexer.zig").Lexer;
const Token = @import("token.zig").Token;
const ast = @import("ast.zig");
const similarity = @import("similarity.zig");

pub const Parser = struct {
    allocator: std.mem.Allocator,
    lexer: Lexer,
    current: Token,
    previous: Token,
    source: []const u8,
    owned_interner: ?*ast.StringInterner,
    interner: *ast.StringInterner,
    errors: std.ArrayList(Error),
    anon_function_counter: u32,
    /// When true, `{` after a call is NOT parsed as a trailing block
    /// argument — it is reserved for the surrounding construct's body.
    /// Set while parsing the headers of guard expressions (`{` opens
    /// the function body), `if`/`case`/`cond` (`{` opens the
    /// then/scrutinee/clauses block), and `for` (`{` opens the
    /// comprehension body). Without this, `if Foo.bar(x) { ... }`
    /// parses as `if (Foo.bar(x) { ... })` — the trailing block gets
    /// absorbed as an argument to `bar`.
    disable_trailing_block: bool = false,
    /// When true, `parsePattern` recognizes bare `Type.Variant` (no
    /// payload parens, no explicit type-args) as a `tagged_union_variant`
    /// AST node instead of the legacy `literal.atom` shape. Set only
    /// while parsing case-arm patterns where the variant must be
    /// resolved against the case scrutinee's tagged-union type. Outside
    /// case arms (function-clause parameter patterns, assignment LHS),
    /// the legacy atom-literal shape is preserved so existing
    /// `fn color_name(Color.Red :: Color)` dispatch keeps working
    /// unchanged.
    case_arm_pattern_context: bool = false,
    /// Opt-in single-file script mode. Default `false` so every
    /// non-script caller (`Parser.init`, `Parser.initWithSharedInterner`)
    /// is byte-identical to the pre-script-mode behavior and the
    /// top-level-`fn` prohibition stays fully intact. When `true`, a
    /// literal top-level `fn`/`pub fn` is parsed via the SAME function
    /// machinery used inside struct bodies and hoisted — at the AST
    /// level, with NO source-text rewriting — into the reserved
    /// synthetic wrapper struct `SCRIPT_WRAPPER_STRUCT_NAME`. The
    /// file's own structs/protocols/impls keep their declared names and
    /// compile as normal modules so the hoisted `main/1` can call them.
    script_mode: bool = false,
    /// Top-level functions collected while parsing in `script_mode`.
    /// Wrapped into the synthetic struct after the parse loop. Never
    /// populated when `script_mode == false`.
    hoisted_script_functions: std.ArrayList(*const ast.FunctionDecl) = .empty,
    nesting_depth: u32 = 0,

    /// Reserved name of the synthetic wrapper struct that holds a
    /// script's hoisted top-level `main/1`. It CANNOT collide with any
    /// user-declarable struct or IR symbol:
    ///   * Zap struct-name segments must start with an uppercase letter
    ///     (`parseStructName` requires a `.type_identifier`), so a
    ///     `__`-prefixed name is unreachable from user source.
    ///   * It follows the existing `__`-prefixed synthetic convention
    ///     already used by the parser (e.g. `__anon_fn_N`).
    ///   * Its underscores escape in the injective symbol encoding
    ///     (`ast.structSymbolPrefix`), so `main/1` becomes the IR symbol
    ///     `____ZapScriptMain__main__1`; the script's root
    ///     `__ZapScriptMain.main/1` resolves to it through the same
    ///     root-entry resolver every manifest root uses.
    pub const SCRIPT_WRAPPER_STRUCT_NAME = "__ZapScriptMain";

    pub const Error = struct {
        message: []const u8,
        span: ast.SourceSpan,
        label: ?[]const u8 = null,
        help: ?[]const u8 = null,
    };

    /// Bounds recursive-descent parser nesting before compiler stack exhaustion
    /// while still allowing practical source-level expression/pattern/type depth.
    pub const MAX_NESTING_DEPTH: u32 = 1024;

    pub fn init(allocator: std.mem.Allocator, source: []const u8) !Parser {
        return try initWithScriptMode(allocator, source, false);
    }

    /// Construct a parser with the single-file script carve-out
    /// enabled. Identical to `init` except `script_mode` is `true`, so
    /// a literal top-level `fn`/`pub fn` is hoisted into the reserved
    /// synthetic wrapper struct instead of being rejected. Used by the
    /// `zap run <script.zap>` path; never reached by the manifest path.
    pub fn initScript(allocator: std.mem.Allocator, source: []const u8) !Parser {
        return try initWithScriptMode(allocator, source, true);
    }

    fn initWithScriptMode(allocator: std.mem.Allocator, source: []const u8, script_mode: bool) !Parser {
        var lexer = Lexer.init(source);
        const first = lexer.next();
        const interner = try allocator.create(ast.StringInterner);
        errdefer allocator.destroy(interner);
        interner.* = ast.StringInterner.init(allocator);
        return .{
            .allocator = allocator,
            .lexer = lexer,
            .current = first,
            .previous = first,
            .source = source,
            .owned_interner = interner,
            .interner = interner,
            .errors = .empty,
            .anon_function_counter = 0,
            .script_mode = script_mode,
        };
    }

    pub fn initWithSharedInterner(allocator: std.mem.Allocator, source: []const u8, interner: *ast.StringInterner, source_id: u32) Parser {
        return initWithSharedInternerScriptMode(allocator, source, interner, source_id, false);
    }

    /// Shared-interner constructor variant that opts the parsed unit
    /// into the script carve-out. The compiler's per-unit parse paths
    /// (`collectAllFromUnits` sequential + `parseFileTask` parallel)
    /// route a `SourceUnit` with `script_mode == true` through here so
    /// the script's top-level `main/1` is hoisted. Default callers go
    /// through `initWithSharedInterner` and stay byte-identical.
    pub fn initWithSharedInternerScriptMode(
        allocator: std.mem.Allocator,
        source: []const u8,
        interner: *ast.StringInterner,
        source_id: u32,
        script_mode: bool,
    ) Parser {
        var lexer = Lexer.initWithSourceId(source, source_id);
        const first = lexer.next();
        return .{
            .allocator = allocator,
            .lexer = lexer,
            .current = first,
            .previous = first,
            .source = source,
            .owned_interner = null,
            .interner = interner,
            .errors = .empty,
            .anon_function_counter = 0,
            .script_mode = script_mode,
        };
    }

    fn enterNesting(self: *Parser, span: ast.SourceSpan) !void {
        if (self.nesting_depth >= MAX_NESTING_DEPTH) {
            try self.addRichError(
                "code is nested too deeply",
                span,
                "this expression/pattern/type exceeds the parser nesting budget",
                "split the code into smaller named pieces or reduce the nesting depth",
            );
            return error.ParseError;
        }
        self.nesting_depth += 1;
    }

    fn leaveNesting(self: *Parser) void {
        std.debug.assert(self.nesting_depth > 0);
        self.nesting_depth -= 1;
    }

    pub fn deinit(self: *Parser) void {
        if (self.owned_interner) |interner| {
            interner.deinit();
            self.allocator.destroy(interner);
        }
        self.errors.deinit(self.allocator);
        self.hoisted_script_functions.deinit(self.allocator);
    }

    // ============================================================
    // Token consumption
    // ============================================================

    fn advance(self: *Parser) Token {
        self.previous = self.current;
        self.current = self.lexer.next();
        return self.previous;
    }

    fn peek(self: *const Parser) Token.Tag {
        return self.current.tag;
    }

    fn peekNext(self: *Parser) Token.Tag {
        // Peek at the token after current without consuming anything
        var lookahead = self.lexer;
        return lookahead.next().tag;
    }

    const LexerState = struct {
        lexer: Lexer,
        current: Token,
        previous: Token,
    };

    fn saveLexerState(self: *const Parser) LexerState {
        return .{
            .lexer = self.lexer,
            .current = self.current,
            .previous = self.previous,
        };
    }

    fn restoreLexerState(self: *Parser, state: LexerState) void {
        self.lexer = state.lexer;
        self.current = state.current;
        self.previous = state.previous;
    }

    fn check(self: *const Parser, tag: Token.Tag) bool {
        return self.current.tag == tag;
    }

    /// Check if current token is an identifier with a specific name.
    /// Used for contextual keywords like `use`.
    fn checkIdentifier(self: *const Parser, name: []const u8) bool {
        if (self.current.tag != .identifier) return false;
        const text = self.source[self.current.loc.start..self.current.loc.end];
        return std.mem.eql(u8, text, name);
    }

    fn match(self: *Parser, tag: Token.Tag) bool {
        if (self.check(tag)) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    fn expect(self: *Parser, tag: Token.Tag) !Token {
        if (self.check(tag)) {
            return self.advance();
        }
        try self.addErrorFmt(
            "I was expecting {s} but found {s}",
            .{
                tokenHumanName(tag),
                tokenHumanName(self.current.tag),
            },
            ast.SourceSpan.from(self.current.loc),
        );
        return error.ParseError;
    }

    /// Like expect, but reports the error at `context_span` (where the construct began)
    /// instead of at the current token position.
    fn expectAt(self: *Parser, tag: Token.Tag, context_span: ast.SourceSpan) !Token {
        if (self.check(tag)) {
            return self.advance();
        }
        try self.addErrorFmt(
            "I was expecting {s} but found {s}",
            .{
                tokenHumanName(tag),
                tokenHumanName(self.current.tag),
            },
            context_span,
        );
        return error.ParseError;
    }

    /// Strip underscores from a numeric literal string (e.g., "1_000_000" → "1000000")
    fn stripNumericUnderscores(self: *Parser, text: []const u8) ![]const u8 {
        if (std.mem.findScalar(u8, text, '_') == null) return text;
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.allocator);
        for (text) |c| {
            if (c != '_') try buf.append(self.allocator, c);
        }
        return try buf.toOwnedSlice(self.allocator);
    }

    /// Process escape sequences in a string: \n, \t, \r, \\, \", \0
    fn unescapeString(self: *Parser, text: []const u8) ![]const u8 {
        if (std.mem.findScalar(u8, text, '\\') == null) return text;
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(self.allocator);
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == '\\' and i + 1 < text.len) {
                switch (text[i + 1]) {
                    'n' => try buf.append(self.allocator, '\n'),
                    't' => try buf.append(self.allocator, '\t'),
                    'r' => try buf.append(self.allocator, '\r'),
                    '\\' => try buf.append(self.allocator, '\\'),
                    '"' => try buf.append(self.allocator, '"'),
                    '0' => try buf.append(self.allocator, 0),
                    'x' => {
                        // Hex escape: \xNN
                        if (i + 3 < text.len) {
                            const hi = std.fmt.charToDigit(text[i + 2], 16) catch {
                                try buf.append(self.allocator, '\\');
                                try buf.append(self.allocator, 'x');
                                i += 2;
                                continue;
                            };
                            const lo = std.fmt.charToDigit(text[i + 3], 16) catch {
                                try buf.append(self.allocator, '\\');
                                try buf.append(self.allocator, 'x');
                                i += 2;
                                continue;
                            };
                            try buf.append(self.allocator, hi * 16 + lo);
                            i += 4;
                            continue;
                        } else {
                            try buf.append(self.allocator, '\\');
                            try buf.append(self.allocator, 'x');
                        }
                    },
                    'u' => {
                        // Unicode escape: \u{HHHH...} — up to 6 hex digits, encodes as UTF-8.
                        if (i + 2 < text.len and text[i + 2] == '{') {
                            const hex_start = i + 3;
                            var hex_end = hex_start;
                            while (hex_end < text.len and text[hex_end] != '}') : (hex_end += 1) {}
                            if (hex_end < text.len and hex_end > hex_start and (hex_end - hex_start) <= 6) {
                                var codepoint: u32 = 0;
                                var ok = true;
                                var k: usize = hex_start;
                                while (k < hex_end) : (k += 1) {
                                    const d = std.fmt.charToDigit(text[k], 16) catch {
                                        ok = false;
                                        break;
                                    };
                                    codepoint = codepoint * 16 + d;
                                }
                                if (ok and codepoint <= 0x10FFFF) {
                                    var utf8_buf: [4]u8 = undefined;
                                    const n = std.unicode.utf8Encode(@as(u21, @intCast(codepoint)), &utf8_buf) catch {
                                        try buf.append(self.allocator, '\\');
                                        try buf.append(self.allocator, 'u');
                                        i += 2;
                                        continue;
                                    };
                                    try buf.appendSlice(self.allocator, utf8_buf[0..n]);
                                    i = hex_end + 1;
                                    continue;
                                }
                            }
                        }
                        try buf.append(self.allocator, '\\');
                        try buf.append(self.allocator, 'u');
                        i += 2;
                        continue;
                    },
                    else => {
                        // Unknown escape — keep as-is
                        try buf.append(self.allocator, '\\');
                        try buf.append(self.allocator, text[i + 1]);
                    },
                }
                i += 2;
            } else {
                try buf.append(self.allocator, text[i]);
                i += 1;
            }
        }
        return try buf.toOwnedSlice(self.allocator);
    }

    fn skipNewlines(self: *Parser) void {
        while (self.check(.newline)) {
            _ = self.advance();
        }
    }

    /// Skip newlines/indentation only if `target` token follows.
    /// Used for multiline continuations (e.g. `|>` on the next line).
    /// If the target isn't found, parser state is unchanged.
    fn skipNewlinesForContinuation(self: *Parser, target: Token.Tag) void {
        self.skipNewlinesWhenContinuedBy(.{ .token = target });
    }

    fn skipNewlinesForContextualKeyword(self: *Parser, keyword: []const u8) void {
        self.skipNewlinesWhenContinuedBy(.{ .contextual_keyword = keyword });
    }

    /// What may continue a construct from the next line: a token such as
    /// `if`, or a contextual keyword such as `where`, which lexes as an
    /// identifier.
    const Continuation = union(enum) {
        token: Token.Tag,
        contextual_keyword: []const u8,
    };

    /// Consume the newlines before the next token only when that token is
    /// `continuation`; otherwise leave them in place.
    fn skipNewlinesWhenContinuedBy(self: *Parser, continuation: Continuation) void {
        if (!self.check(.newline)) return;

        // Save parser + lexer state
        const saved_lexer = self.lexer;
        const saved_current = self.current;
        const saved_previous = self.previous;

        // Consume newlines and indentation tokens
        while (self.check(.newline)) {
            _ = self.advance();
        }

        const continues = switch (continuation) {
            .token => |tag| self.check(tag),
            .contextual_keyword => |keyword| self.checkIdentifier(keyword),
        };
        if (continues) {
            // Target found — keep the consumed state
            return;
        }

        // Target not found — restore state
        self.lexer = saved_lexer;
        self.current = saved_current;
        self.previous = saved_previous;
    }

    fn addError(self: *Parser, message: []const u8, span: ast.SourceSpan) !void {
        try self.errors.append(self.allocator, .{ .message = message, .span = span });
    }

    fn addErrorFmt(self: *Parser, comptime message_fmt: []const u8, message_args: anytype, span: ast.SourceSpan) !void {
        const message = try std.fmt.allocPrint(self.allocator, message_fmt, message_args);
        errdefer self.allocator.free(message);
        try self.addError(message, span);
    }

    fn addRichError(self: *Parser, message: []const u8, span: ast.SourceSpan, label_text: ?[]const u8, help_text: ?[]const u8) !void {
        try self.errors.append(self.allocator, .{
            .message = message,
            .span = span,
            .label = label_text,
            .help = help_text,
        });
    }

    fn addRichErrorFmt(
        self: *Parser,
        comptime message_fmt: []const u8,
        message_args: anytype,
        span: ast.SourceSpan,
        label_text: ?[]const u8,
        help_text: ?[]const u8,
    ) !void {
        const message = try std.fmt.allocPrint(self.allocator, message_fmt, message_args);
        errdefer self.allocator.free(message);
        try self.addRichError(message, span, label_text, help_text);
    }

    /// Skip tokens until a statement/definition boundary is found.
    /// Used for error recovery to find the next parseable construct.
    fn synchronize(self: *Parser) void {
        while (!self.check(.eof)) {
            switch (self.peek()) {
                .keyword_pub, .keyword_fn, .keyword_macro, .keyword_struct, .keyword_union, .keyword_protocol, .keyword_impl, .right_brace => return,
                .newline => {
                    _ = self.advance();
                    // After newline, check if next token starts a new statement
                    self.skipNewlines();
                    switch (self.peek()) {
                        .keyword_pub,
                        .keyword_fn,
                        .keyword_macro,
                        .keyword_struct,
                        .keyword_union,
                        .keyword_protocol,
                        .keyword_impl,
                        .keyword_type,
                        .keyword_opaque,
                        .keyword_alias,
                        .keyword_import,
                        .right_brace,
                        .eof,
                        => return,
                        else => {},
                    }
                },
                else => _ = self.advance(),
            }
        }
    }

    fn recoverParseError(self: *Parser, err: anyerror) !void {
        switch (err) {
            error.ParseError => self.synchronize(),
            else => return err,
        }
    }

    fn currentSpan(self: *const Parser) ast.SourceSpan {
        return ast.SourceSpan.from(self.current.loc);
    }

    fn previousSpan(self: *const Parser) ast.SourceSpan {
        return ast.SourceSpan.from(self.previous.loc);
    }

    fn internToken(self: *Parser, tok: Token) !ast.StringId {
        return self.interner.intern(tok.slice(self.source));
    }

    // ============================================================
    // Allocation helpers
    // ============================================================

    fn create(self: *Parser, comptime T: type, value: T) !*const T {
        const ptr = try self.allocator.create(T);
        ptr.* = value;
        return ptr;
    }

    // ============================================================
    // Program parsing
    // ============================================================

    pub fn parseProgram(self: *Parser) !ast.Program {
        var structs: std.ArrayList(ast.StructDecl) = .empty;
        var top_items: std.ArrayList(ast.TopItem) = .empty;

        self.skipNewlines();

        while (!self.check(.eof)) {
            switch (self.peek()) {
                .keyword_pub => {
                    // pub struct / pub fn / pub macro / pub union
                    const saved = self.saveLexerState();
                    _ = self.advance(); // consume pub
                    switch (self.peek()) {
                        .keyword_struct => {
                            self.restoreLexerState(saved); // restore so parser sees pub
                            if (self.parseStructDecl(false)) |mod| {
                                try structs.append(self.allocator, mod);
                                try top_items.append(self.allocator, .{ .struct_decl = try self.create(ast.StructDecl, mod) });
                            } else |err| {
                                try self.recoverParseError(err);
                            }
                        },
                        .keyword_fn => {
                            self.restoreLexerState(saved);
                            if (self.script_mode) {
                                // Script carve-out: parse the `pub fn`
                                // via the SAME function/clause machinery
                                // used inside struct bodies and collect
                                // it for AST-level hoisting. No
                                // source-text rewriting.
                                if (self.parseFunctionDecl(.public)) |func| {
                                    try self.hoisted_script_functions.append(self.allocator, func);
                                } else |err| {
                                    try self.recoverParseError(err);
                                }
                            } else {
                                try self.addRichError(
                                    "functions cannot be defined at the top level",
                                    self.currentSpan(),
                                    null,
                                    "move this function inside a `pub struct` block",
                                );
                                _ = self.advance(); // skip pub
                                _ = self.advance(); // skip fn
                                self.synchronize();
                            }
                        },
                        .keyword_macro => {
                            self.restoreLexerState(saved);
                            if (self.parseMacroDecl(.public)) |mac| {
                                try top_items.append(self.allocator, .{ .macro = mac });
                            } else |err| {
                                try self.recoverParseError(err);
                            }
                        },
                        .keyword_union => {
                            self.restoreLexerState(saved);
                            if (self.parseUnionDecl(false)) |ed| {
                                try top_items.append(self.allocator, .{ .union_decl = ed });
                            } else |err| {
                                try self.recoverParseError(err);
                            }
                        },
                        .keyword_protocol => {
                            self.restoreLexerState(saved);
                            if (self.parseProtocolDecl(false)) |proto| {
                                try top_items.append(self.allocator, .{ .protocol = try self.create(ast.ProtocolDecl, proto) });
                            } else |err| {
                                try self.recoverParseError(err);
                            }
                        },
                        .keyword_impl => {
                            self.restoreLexerState(saved);
                            if (self.parseImplDecl(false)) |impl_d| {
                                try top_items.append(self.allocator, .{ .impl_decl = try self.create(ast.ImplDecl, impl_d) });
                            } else |err| {
                                try self.recoverParseError(err);
                            }
                        },
                        .identifier => {
                            // `error` is contextual: only when it appears in
                            // declaration position after `pub` (and the next
                            // token is a TypeIdentifier or `(` for a
                            // parametric error). Any other identifier here
                            // is a parse error.
                            if (self.checkIdentifier("error")) {
                                self.restoreLexerState(saved);
                                if (self.parseErrorDecl(false)) |err_decl| {
                                    try top_items.append(self.allocator, .{ .error_decl = try self.create(ast.ErrorDecl, err_decl) });
                                } else |err| {
                                    try self.recoverParseError(err);
                                }
                            } else {
                                self.restoreLexerState(saved);
                                try self.addRichError(
                                    "I was expecting `struct`, `fn`, `macro`, `union`, `protocol`, `impl`, or `error` after `pub`",
                                    self.currentSpan(),
                                    null,
                                    null,
                                );
                                _ = self.advance();
                                self.synchronize();
                            }
                        },
                        else => {
                            self.restoreLexerState(saved);
                            try self.addRichError(
                                "I was expecting `struct`, `fn`, `macro`, `union`, `protocol`, `impl`, or `error` after `pub`",
                                self.currentSpan(),
                                null,
                                null,
                            );
                            _ = self.advance();
                            self.synchronize();
                        },
                    }
                },
                .keyword_fn => {
                    if (self.script_mode) {
                        // Script carve-out: a bare top-level `fn` is
                        // parsed through the same function/clause
                        // machinery used in struct bodies and collected
                        // for AST-level hoisting. The script-contract
                        // check (exactly one, named `main`, arity 1)
                        // runs post-parse in the script path, not here.
                        if (self.parseFunctionDecl(.private)) |func| {
                            try self.hoisted_script_functions.append(self.allocator, func);
                        } else |err| {
                            try self.recoverParseError(err);
                        }
                    } else {
                        try self.addRichError(
                            "functions cannot be defined at the top level",
                            self.currentSpan(),
                            null,
                            "move this function inside a `pub struct` block",
                        );
                        _ = self.advance();
                        self.synchronize();
                    }
                },
                // (legacy keywords removed — use `pub struct` / `struct` / `pub fn` / `fn` syntax)
                .keyword_type => {
                    if (self.parseTypeDecl()) |td| {
                        try top_items.append(self.allocator, .{ .type_decl = td });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .keyword_opaque => {
                    if (self.parseOpaqueDecl()) |od| {
                        try top_items.append(self.allocator, .{ .opaque_decl = od });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .keyword_macro => {
                    // bare macro at top level = private
                    if (self.parseMacroDecl(.private)) |mac| {
                        try top_items.append(self.allocator, .{ .priv_macro = mac });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .keyword_struct => {
                    // bare struct = private
                    if (self.parseStructDecl(true)) |mod| {
                        try structs.append(self.allocator, mod);
                        try top_items.append(self.allocator, .{ .priv_struct_decl = try self.create(ast.StructDecl, mod) });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .keyword_union => {
                    if (self.parseUnionDecl(true)) |ed| {
                        try top_items.append(self.allocator, .{ .union_decl = ed });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .keyword_protocol => {
                    if (self.parseProtocolDecl(true)) |proto| {
                        try top_items.append(self.allocator, .{ .priv_protocol = try self.create(ast.ProtocolDecl, proto) });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .keyword_impl => {
                    if (self.parseImplDecl(true)) |impl_d| {
                        try top_items.append(self.allocator, .{ .priv_impl_decl = try self.create(ast.ImplDecl, impl_d) });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                // Bare `error Name { ... }` — private renderable-only error.
                // `error` is contextual; the lexer no longer emits a hard
                // keyword token for it. Catch it as an `.identifier` whose
                // text is exactly "error" via `checkIdentifier("error")`.
                .identifier => {
                    if (self.checkIdentifier("error")) {
                        if (self.parseErrorDecl(true)) |err_decl| {
                            try top_items.append(self.allocator, .{ .priv_error_decl = try self.create(ast.ErrorDecl, err_decl) });
                        } else |err| {
                            try self.recoverParseError(err);
                        }
                    } else {
                        try self.addRichError(
                            "I was not expecting an identifier at the top level",
                            self.currentSpan(),
                            null,
                            "the top level can contain `pub struct`, `struct`, `pub enum`, `type`, and `opaque` declarations",
                        );
                        _ = self.advance();
                        self.synchronize();
                    }
                },
                .at_sign => {
                    // Top-level @doc attribute — applies to the next definition
                    if (self.parseAttributeDecl()) |attr| {
                        try top_items.append(self.allocator, .{ .attribute = attr });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .newline => {
                    _ = self.advance();
                },
                else => {
                    // Check for misspelled keywords
                    if (self.current.tag == .identifier) {
                        const text = self.current.slice(self.source);
                        const keywords = [_][]const u8{ "pub", "fn", "macro", "struct", "enum", "type", "opaque", "protocol", "impl" };
                        if (similarity.findBestMatch(text, &keywords, 0.75)) |suggestion| {
                            const message = try std.fmt.allocPrint(self.allocator, "I was not expecting `{s}` at the top level", .{text});
                            errdefer self.allocator.free(message);
                            const help = try std.fmt.allocPrint(self.allocator, "did you mean `{s}`?", .{suggestion});
                            errdefer self.allocator.free(help);
                            try self.addRichError(
                                message,
                                self.currentSpan(),
                                null,
                                help,
                            );
                            _ = self.advance();
                            continue;
                        }
                    }
                    try self.addRichErrorFmt(
                        "I was not expecting {s} at the top level",
                        .{
                            tokenHumanName(self.current.tag),
                        },
                        self.currentSpan(),
                        null,
                        "the top level can contain `pub struct`, `struct`, `pub enum`, `type`, and `opaque` declarations",
                    );
                    _ = self.advance();
                },
            }
        }

        // Script carve-out: wrap the collected top-level function(s)
        // into the reserved synthetic struct. This is a pure AST-level
        // hoist — the original function declarations (already produced
        // by the same `parseFunctionDecl` machinery used inside struct
        // bodies) are moved verbatim into a synthesized `StructDecl`
        // whose name cannot collide with any user struct. The wrapper
        // is registered both as a `StructDecl` and as a top-level
        // `struct_decl` item so the collector treats it like any other
        // module. The file's own structs/protocols/impls are left
        // untouched. Whether the collected set satisfies the script
        // contract (exactly one fn, named `main`, arity 1) is enforced
        // by the caller post-parse — the parser only hoists.
        if (self.hoisted_script_functions.items.len > 0) {
            const wrapper = try self.buildScriptWrapperStruct(self.hoisted_script_functions.items);
            try structs.append(self.allocator, wrapper);
            try top_items.append(self.allocator, .{ .struct_decl = try self.create(ast.StructDecl, wrapper) });
        }

        // If we accumulated errors during recovery, report them
        if (self.errors.items.len > 0) {
            return error.ParseError;
        }

        return .{
            .structs = try structs.toOwnedSlice(self.allocator),
            .top_items = try top_items.toOwnedSlice(self.allocator),
        };
    }

    /// Build the reserved synthetic wrapper `StructDecl` that holds a
    /// script's hoisted top-level function(s). The struct name is the
    /// single interned segment `SCRIPT_WRAPPER_STRUCT_NAME`; each
    /// hoisted `FunctionDecl` becomes a `StructItem.function` so it
    /// lowers exactly as if it had been written inside a `pub struct`.
    /// The span is taken from the first hoisted function so diagnostics
    /// point at real source.
    fn buildScriptWrapperStruct(
        self: *Parser,
        functions: []const *const ast.FunctionDecl,
    ) !ast.StructDecl {
        const wrapper_span = functions[0].meta.span;
        const name_id = try self.interner.intern(SCRIPT_WRAPPER_STRUCT_NAME);

        const name_parts = try self.allocator.alloc(ast.StringId, 1);
        name_parts[0] = name_id;

        const items = try self.allocator.alloc(ast.StructItem, functions.len);
        for (functions, 0..) |func, i| {
            items[i] = .{ .function = func };
        }

        return .{
            .meta = .{ .span = wrapper_span },
            .name = .{ .parts = name_parts, .span = wrapper_span },
            .parent = null,
            .items = items,
            .fields = &.{},
            .is_private = false,
        };
    }

    // ============================================================
    // Struct declarations
    // ============================================================

    fn parseStructDecl(self: *Parser, is_private: bool) !ast.StructDecl {
        const start = self.currentSpan();
        // Determine syntax: pub struct / struct
        var use_brace_syntax = false;
        if (self.check(.keyword_pub)) {
            _ = self.advance(); // consume pub
            _ = try self.expect(.keyword_struct);
            use_brace_syntax = true;
        } else if (self.check(.keyword_struct)) {
            _ = self.advance(); // consume struct
            use_brace_syntax = true;
        } else {
            return error.ParseError;
        }

        if (!self.check(.type_identifier)) {
            try self.addRichError(
                "I was expecting a struct name (like `MyStruct`) after the struct keyword",
                start,
                "struct declaration starts here",
                "struct names must start with an uppercase letter",
            );
            return error.ParseError;
        }
        const name = try self.parseStructName();

        // Optional type parameters: `Box(T)` or `Pair(A, B)` declares type
        // variables visible inside the struct's field type expressions and
        // function signatures. Each entry must be a bare identifier — no
        // nested type expressions, no constraints. Mirrors the impl-header
        // grammar at `parseImplDecl` via the shared `parseTypeParamHeader`.
        const type_param_header = try self.parseStructTypeParamHeader();
        const type_params = type_param_header.names;

        // Parse optional extends
        var parent: ?ast.StringId = null;
        if (self.match(.keyword_extends)) {
            const parent_tok = try self.expect(.type_identifier);
            parent = try self.internToken(parent_tok);
        }

        // Accept { to open the struct body
        const close_brace = use_brace_syntax or self.check(.left_brace);
        if (close_brace) {
            if (!self.check(.left_brace)) {
                try self.addRichError(
                    "I was expecting `{` to start the struct body",
                    start,
                    "this struct declaration needs a `{ ... }` block",
                    "add `{` after the struct name",
                );
                return error.ParseError;
            }
            _ = self.advance();
        } else {
            if (!self.check(.left_brace)) {
                try self.addRichError(
                    "I was expecting `{` to start the struct body",
                    start,
                    "this struct declaration needs a `{ ... }` block",
                    "add `{` after the struct name",
                );
                return error.ParseError;
            }
            _ = self.advance();
        }
        self.skipNewlines();

        var items: std.ArrayList(ast.StructItem) = .empty;
        var fields: std.ArrayList(ast.StructFieldDecl) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace) or self.check(.eof)) break;

            switch (self.peek()) {
                .keyword_pub => {
                    // pub fn / pub macro / pub struct / pub enum
                    const saved = self.saveLexerState();
                    _ = self.advance(); // consume pub
                    switch (self.peek()) {
                        .keyword_fn => {
                            self.restoreLexerState(saved);
                            if (self.parseFunctionDecl(.public)) |func| {
                                try items.append(self.allocator, .{ .function = func });
                            } else |err| {
                                try self.recoverParseError(err);
                            }
                        },
                        .keyword_macro => {
                            self.restoreLexerState(saved);
                            if (self.parseMacroDecl(.public)) |mac| {
                                try items.append(self.allocator, .{ .macro = mac });
                            } else |err| {
                                try self.recoverParseError(err);
                            }
                        },
                        .keyword_struct => {
                            self.restoreLexerState(saved);
                            if (self.parseNestedStructDecl()) |sd| {
                                try items.append(self.allocator, .{ .struct_decl = sd });
                            } else |err| {
                                try self.recoverParseError(err);
                            }
                        },
                        .keyword_union => {
                            self.restoreLexerState(saved);
                            if (self.parseUnionDecl(false)) |ed| {
                                try items.append(self.allocator, .{ .union_decl = ed });
                            } else |err| {
                                try self.recoverParseError(err);
                            }
                        },
                        else => {
                            self.restoreLexerState(saved);
                            try self.addRichError(
                                "I was expecting `fn`, `macro`, `struct`, or `union` after `pub`",
                                self.currentSpan(),
                                null,
                                null,
                            );
                            _ = self.advance();
                        },
                    }
                },
                .keyword_fn => {
                    if (self.parseFunctionDecl(.private)) |func| {
                        try items.append(self.allocator, .{ .priv_function = func });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .keyword_macro => {
                    if (self.parseMacroDecl(.private)) |mac| {
                        try items.append(self.allocator, .{ .priv_macro = mac });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .keyword_struct => {
                    if (self.isFieldDecl()) {
                        const field = try self.parseStructField();
                        try fields.append(self.allocator, field);
                    } else {
                        if (self.parseNestedStructDecl()) |sd| {
                            try items.append(self.allocator, .{ .struct_decl = sd });
                        } else |err| {
                            try self.recoverParseError(err);
                        }
                    }
                },
                .keyword_union => {
                    if (self.parseUnionDecl(true)) |ed| {
                        try items.append(self.allocator, .{ .union_decl = ed });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                // (legacy keyword_def/defp/defmacro/defmacrop/defstruct/defenum removed)
                .keyword_type => {
                    if (self.parseTypeDecl()) |td| {
                        try items.append(self.allocator, .{ .type_decl = td });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .keyword_opaque => {
                    if (self.parseOpaqueDecl()) |od| {
                        try items.append(self.allocator, .{ .opaque_decl = od });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .keyword_alias => {
                    if (self.parseAliasDecl()) |ad| {
                        try items.append(self.allocator, .{ .alias_decl = ad });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .keyword_import => {
                    if (self.parseImportDecl()) |id| {
                        try items.append(self.allocator, .{ .import_decl = id });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                // Contextual keywords: use, describe, test; also field declarations
                .identifier => {
                    if (self.checkIdentifier("use")) {
                        if (self.parseUseDecl()) |ud| {
                            try items.append(self.allocator, .{ .use_decl = ud });
                        } else |err| {
                            try self.recoverParseError(err);
                        }
                    } else if (self.isFieldDecl()) {
                        const field = try self.parseStructField();
                        try fields.append(self.allocator, field);
                    } else {
                        // Try parsing as a struct-level expression (macro call like describe/test).
                        // These are collected into an auto-generated run/0 function.
                        const expr = try self.parseExpr();
                        try items.append(self.allocator, .{ .struct_level_expr = expr });
                    }
                },
                .at_sign => {
                    if (self.parseAttributeDecl()) |attr| {
                        try items.append(self.allocator, .{ .attribute = attr });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .newline => {
                    _ = self.advance();
                },
                else => {
                    try self.addRichErrorFmt(
                        "I was not expecting {s} inside a struct",
                        .{
                            tokenHumanName(self.current.tag),
                        },
                        self.currentSpan(),
                        "not valid inside a struct body",
                        "structs can contain `pub fn`, `fn`, `pub macro`, `macro`, `pub struct`, `pub union`, `type`, `alias`, `import`, and `@attribute` declarations",
                    );
                    _ = self.advance();
                },
            }
        }

        self.skipNewlines();
        if (!self.check(.right_brace)) {
            if (close_brace) {
                try self.addRichError(
                    "I was expecting `}` to close the struct that starts here",
                    start,
                    "this struct was opened here",
                    "add `}` to close the struct body",
                );
            } else {
                try self.addRichError(
                    "I was expecting `end` to close the struct that starts here",
                    start,
                    "this struct was opened here",
                    "add `end` to close the struct body",
                );
            }
            return error.ParseError;
        }
        _ = self.advance();

        return .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .parent = parent,
            .type_params = type_params,
            .type_param_defaults = type_param_header.defaults,
            .items = try items.toOwnedSlice(self.allocator),
            .fields = try fields.toOwnedSlice(self.allocator),
            .is_private = is_private,
        };
    }

    /// Parse the optional `(T)` or `(K, V)` header that may follow a
    /// `pub struct Foo`, `pub union Foo`, `pub protocol Foo`, or impl-target
    /// type name. Returns an empty slice when no `(` is present (concrete
    /// type). Each entry must be a bare identifier — no nested type
    /// expressions and no constraints. `decl_kind` is used in the diagnostic
    /// hint so the error tells the user which form they tried to write.
    fn parseTypeParamHeader(self: *Parser, comptime decl_kind: []const u8) ![]const ast.StringId {
        if (!self.check(.left_paren)) return &.{};
        _ = self.advance();
        var type_params: std.ArrayList(ast.StringId) = .empty;
        while (!self.check(.right_paren) and !self.check(.eof)) {
            if (!self.check(.identifier) and !self.check(.type_identifier)) {
                try self.addRichError(
                    "I was expecting a type-parameter name (like `T`) inside the parens",
                    self.currentSpan(),
                    null,
                    "type parameters look like: `pub " ++ decl_kind ++ " Box(T) { ... }`",
                );
                return error.ParseError;
            }
            // Reject nested type expressions like `List(T)` — the header
            // slot is a binding site, not a use site, so only bare names
            // are legal. Detect by peeking past the identifier for a `(`.
            const saved = self.saveLexerState();
            _ = self.advance();
            if (self.check(.left_paren)) {
                self.restoreLexerState(saved);
                try self.addRichError(
                    "type-parameter names in a " ++ decl_kind ++ " header must be bare identifiers",
                    self.currentSpan(),
                    "nested type expressions like `List(T)` are not allowed here",
                    "type parameters look like: `pub " ++ decl_kind ++ " Foo(T) { ... }` — use the parameter inside the body, not in the header",
                );
                return error.ParseError;
            }
            self.restoreLexerState(saved);
            const tok = self.advance();
            try type_params.append(self.allocator, try self.internToken(tok));
            if (!self.match(.comma)) break;
            self.skipNewlines();
        }
        _ = try self.expect(.right_paren);
        return try type_params.toOwnedSlice(self.allocator);
    }

    const StructTypeParamHeader = struct {
        names: []const ast.StringId,
        defaults: []const ?*const ast.TypeExpr,
    };

    /// The STRUCT variant of `parseTypeParamHeader`: each parameter may
    /// carry a DEFAULT type expression — `pub struct Pid(message_type =
    /// Pid.Any)` — making the bare struct name a concrete type (the
    /// resolvers substitute the defaults). `defaults` is index-aligned
    /// with `names`, empty when no parameter declares one.
    fn parseStructTypeParamHeader(self: *Parser) !StructTypeParamHeader {
        if (!self.check(.left_paren)) return .{ .names = &.{}, .defaults = &.{} };
        _ = self.advance();
        var type_params: std.ArrayList(ast.StringId) = .empty;
        var defaults: std.ArrayList(?*const ast.TypeExpr) = .empty;
        var any_default = false;
        while (!self.check(.right_paren) and !self.check(.eof)) {
            if (!self.check(.identifier) and !self.check(.type_identifier)) {
                try self.addRichError(
                    "I was expecting a type-parameter name (like `T`) inside the parens",
                    self.currentSpan(),
                    null,
                    "type parameters look like: `pub struct Box(T) { ... }`, optionally with a default: `pub struct Pid(message_type = Pid.Any) { ... }`",
                );
                return error.ParseError;
            }
            const saved = self.saveLexerState();
            _ = self.advance();
            if (self.check(.left_paren)) {
                self.restoreLexerState(saved);
                try self.addRichError(
                    "type-parameter names in a struct header must be bare identifiers",
                    self.currentSpan(),
                    "nested type expressions like `List(T)` are not allowed here",
                    "type parameters look like: `pub struct Foo(T) { ... }` — use the parameter inside the body, not in the header",
                );
                return error.ParseError;
            }
            self.restoreLexerState(saved);
            const tok = self.advance();
            try type_params.append(self.allocator, try self.internToken(tok));
            if (self.check(.equal)) {
                _ = self.advance();
                const default_type = try self.parseTypeExpr();
                try defaults.append(self.allocator, default_type);
                any_default = true;
            } else {
                try defaults.append(self.allocator, null);
            }
            if (!self.match(.comma)) break;
            self.skipNewlines();
        }
        _ = try self.expect(.right_paren);
        return .{
            .names = try type_params.toOwnedSlice(self.allocator),
            .defaults = if (any_default) try defaults.toOwnedSlice(self.allocator) else &.{},
        };
    }

    fn isFieldDecl(self: *Parser) bool {
        if (!self.checkStructFieldName()) return false;
        const saved = self.saveLexerState();
        _ = self.advance();
        const is_field = self.check(.double_colon);
        self.restoreLexerState(saved);
        return is_field;
    }

    fn parseStructField(self: *Parser) !ast.StructFieldDecl {
        const field_start = self.currentSpan();
        const name_tok = try self.expectStructFieldName();
        const field_name = try self.internToken(name_tok);
        _ = try self.expect(.double_colon);
        const type_expr = try self.parseTypeExpr();
        var default: ?*const ast.Expr = null;
        if (self.match(.equal)) {
            default = try self.parseExpr();
        }
        return .{
            .meta = .{ .span = ast.SourceSpan.merge(field_start, self.previousSpan()) },
            .name = field_name,
            .type_expr = type_expr,
            .default = default,
        };
    }

    /// Parse a `pub error Name { ... }` or `error Name { ... }`
    /// declaration. The body grammar is a strict subset of `parseStructDecl`:
    /// field declarations (`name :: Type [= default]`), inline `pub fn` /
    /// `fn` methods, and `@doc` attributes attached to those methods.
    /// Nested structs, unions, type aliases, imports, etc. are explicitly
    /// rejected with rich diagnostics — a `pub error` is a *typed exception
    /// shape*, not a general-purpose namespace.
    ///
    /// The `@code Zxxxx` attribute that may precede the declaration is
    /// attached at desugar time by scanning the top-level item list, not
    /// here, so this function only needs to handle the body grammar.
    fn parseErrorDecl(self: *Parser, is_private: bool) !ast.ErrorDecl {
        const start = self.currentSpan();
        if (self.check(.keyword_pub)) _ = self.advance(); // consume pub
        // `error` is a contextual keyword (Token.isErrorIdent / checkIdentifier).
        // It arrives as a bare identifier whose text is exactly "error". The
        // pub/bare top-level dispatcher already verified the contextual match,
        // so just consume it here.
        if (!self.checkIdentifier("error")) {
            try self.addRichError(
                "I was expecting the `error` contextual keyword to start this declaration",
                self.currentSpan(),
                null,
                "`error` introduces an error declaration: `pub error TimeoutError { ... }`",
            );
            return error.ParseError;
        }
        _ = self.advance();

        if (!self.check(.type_identifier)) {
            try self.addRichError(
                "I was expecting an error type name (like `ParseError`) after `error`",
                start,
                "error declaration starts here",
                "error names must start with an uppercase letter, e.g. `pub error TimeoutError { ... }`",
            );
            return error.ParseError;
        }
        const name = try self.parseStructName();

        // Optional parametric header (`pub error DeserializeError(T) { ... }`).
        // Mirrors the struct / union / impl-header grammar via the shared
        // helper introduced in Phase 1.1.5.
        const type_params = try self.parseTypeParamHeader("error");

        if (!self.check(.left_brace)) {
            try self.addRichError(
                "I was expecting `{` to start the error body",
                start,
                "this error declaration needs a `{ ... }` block",
                "even an error type with no fields uses braces: `pub error TimeoutError {}`",
            );
            return error.ParseError;
        }
        _ = self.advance();
        self.skipNewlines();

        var items: std.ArrayList(ast.StructItem) = .empty;
        var fields: std.ArrayList(ast.StructFieldDecl) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace) or self.check(.eof)) break;

            switch (self.peek()) {
                .keyword_pub => {
                    const saved = self.saveLexerState();
                    _ = self.advance(); // consume pub
                    switch (self.peek()) {
                        .keyword_fn => {
                            self.restoreLexerState(saved);
                            if (self.parseFunctionDecl(.public)) |func| {
                                try items.append(self.allocator, .{ .function = func });
                            } else |err| {
                                try self.recoverParseError(err);
                            }
                        },
                        else => {
                            self.restoreLexerState(saved);
                            try self.addRichError(
                                "only `pub fn` methods are allowed inside a `pub error` body",
                                self.currentSpan(),
                                null,
                                "`pub error` bodies contain field declarations and optional inline methods only — no nested structs, unions, or types",
                            );
                            _ = self.advance();
                        },
                    }
                },
                .keyword_fn => {
                    if (self.parseFunctionDecl(.private)) |func| {
                        try items.append(self.allocator, .{ .priv_function = func });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .identifier => {
                    if (self.isFieldDecl()) {
                        const field = try self.parseStructField();
                        try fields.append(self.allocator, field);
                    } else {
                        try self.addRichError(
                            "I was expecting a field declaration (like `field :: Type`) or an inline method",
                            self.currentSpan(),
                            null,
                            "`pub error` bodies contain `name :: Type [= default]` field declarations and `pub fn` / `fn` method declarations",
                        );
                        _ = self.advance();
                    }
                },
                .at_sign => {
                    if (self.parseAttributeDecl()) |attr| {
                        try items.append(self.allocator, .{ .attribute = attr });
                    } else |err| {
                        try self.recoverParseError(err);
                    }
                },
                .newline => {
                    _ = self.advance();
                },
                else => {
                    try self.addRichErrorFmt(
                        "I was not expecting {s} inside a `pub error` body",
                        .{
                            tokenHumanName(self.current.tag),
                        },
                        self.currentSpan(),
                        "not valid inside an error declaration",
                        "`pub error` bodies contain field declarations and optional inline methods only",
                    );
                    _ = self.advance();
                },
            }
        }

        self.skipNewlines();
        if (!self.check(.right_brace)) {
            try self.addRichError(
                "I was expecting `}` to close the error declaration that starts here",
                start,
                "this error was opened here",
                "add `}` to close the error body",
            );
            return error.ParseError;
        }
        _ = self.advance();

        return .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .type_params = type_params,
            .items = try items.toOwnedSlice(self.allocator),
            .fields = try fields.toOwnedSlice(self.allocator),
            .code = null, // attached by desugar from the preceding `@code` attribute
            .doc = null, // attached by desugar from the preceding `@doc` attribute
            .is_private = is_private,
        };
    }

    fn parseProtocolDecl(self: *Parser, is_private: bool) !ast.ProtocolDecl {
        const start = self.currentSpan();
        if (self.check(.keyword_pub)) _ = self.advance();
        _ = try self.expect(.keyword_protocol);

        if (!self.check(.type_identifier)) {
            try self.addRichError(
                "I was expecting a protocol name (like `Enumerable`) after `protocol`",
                start,
                "protocol declaration starts here",
                "protocol names must start with an uppercase letter",
            );
            return error.ParseError;
        }
        const name = try self.parseStructName();

        var type_params: std.ArrayList(ast.StringId) = .empty;
        if (self.check(.left_paren)) {
            _ = self.advance();
            while (!self.check(.right_paren) and !self.check(.eof)) {
                if (!self.check(.identifier) and !self.check(.type_identifier)) {
                    try self.addRichError(
                        "I was expecting a protocol type-parameter name inside the parens",
                        self.currentSpan(),
                        null,
                        "protocol type parameters look like: `protocol Enumerable(element) { ... }`",
                    );
                    return error.ParseError;
                }
                const tok = self.advance();
                try type_params.append(self.allocator, try self.internToken(tok));
                if (!self.match(.comma)) break;
                self.skipNewlines();
            }
            _ = try self.expect(.right_paren);
        }

        _ = try self.expect(.left_brace);
        self.skipNewlines();

        var functions: std.ArrayList(ast.ProtocolFunctionSig) = .empty;
        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace)) break;

            if (self.check(.keyword_fn)) {
                const sig = try self.parseProtocolFunctionSig();
                try functions.append(self.allocator, sig);
            } else if (self.check(.at_sign)) {
                // Allow @doc attributes
                _ = try self.parseAttributeDecl();
            } else {
                try self.addRichError(
                    "only function signatures are allowed inside protocol declarations",
                    self.currentSpan(),
                    null,
                    "protocol bodies contain `fn name(params) -> ReturnType` signatures without bodies",
                );
                self.synchronize();
            }
            self.skipNewlines();
        }
        _ = try self.expect(.right_brace);

        return .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .type_params = try type_params.toOwnedSlice(self.allocator),
            .functions = try functions.toOwnedSlice(self.allocator),
            .is_private = is_private,
        };
    }

    fn parseProtocolFunctionSig(self: *Parser) !ast.ProtocolFunctionSig {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_fn);

        const name_tok = try self.parseSymbolicName();
        const name = try self.internToken(name_tok);

        _ = try self.expect(.left_paren);

        var params: std.ArrayList(ast.ProtocolParam) = .empty;
        while (!self.check(.right_paren) and !self.check(.eof)) {
            const param_start = self.currentSpan();
            const param_name_tok = try self.expect(.identifier);
            const param_name = try self.internToken(param_name_tok);

            var type_ann: ?*const ast.TypeExpr = null;
            var ownership: ast.Ownership = .shared;
            var ownership_explicit = false;
            if (self.match(.double_colon)) {
                const ownership_qualifier = try self.parseOptionalOwnershipQualifier();
                ownership = ownership_qualifier.ownership;
                ownership_explicit = ownership_qualifier.explicit;
                type_ann = try self.parseTypeExpr();
            }

            try params.append(self.allocator, .{
                .meta = .{ .span = ast.SourceSpan.merge(param_start, self.previousSpan()) },
                .name = param_name,
                .type_annotation = type_ann,
                .ownership = ownership,
                .ownership_explicit = ownership_explicit,
            });

            if (!self.match(.comma)) break;
        }
        _ = try self.expect(.right_paren);

        var return_type: ?*const ast.TypeExpr = null;
        if (self.match(.arrow)) {
            return_type = try self.parseTypeExpr();
        }

        // Protocol functions must NOT have bodies
        if (self.check(.left_brace)) {
            try self.addRichError(
                "protocol functions are signatures only — they cannot have bodies",
                self.currentSpan(),
                "unexpected function body",
                "remove the `{ ... }` body — implementations go in `impl` blocks",
            );
            return error.ParseError;
        }

        return .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .params = try params.toOwnedSlice(self.allocator),
            .return_type = return_type,
        };
    }

    fn parseImplDecl(self: *Parser, is_private: bool) !ast.ImplDecl {
        const start = self.currentSpan();
        if (self.check(.keyword_pub)) _ = self.advance();
        _ = try self.expect(.keyword_impl);

        if (!self.check(.type_identifier)) {
            try self.addRichError(
                "I was expecting a protocol name (like `Enumerable`) after `impl`",
                start,
                "impl declaration starts here",
                "impl blocks look like: `impl ProtocolName for TypeName { ... }`",
            );
            return error.ParseError;
        }
        const protocol_name = try self.parseStructName();

        var protocol_type_args: std.ArrayList(*const ast.TypeExpr) = .empty;
        if (self.check(.left_paren)) {
            _ = self.advance();
            while (!self.check(.right_paren) and !self.check(.eof)) {
                try protocol_type_args.append(self.allocator, try self.parseTypeExpr());
                if (!self.match(.comma)) break;
                self.skipNewlines();
            }
            _ = try self.expect(.right_paren);
        }

        if (!self.match(.keyword_for)) {
            try self.addRichError(
                "I was expecting `for` after the protocol name in this `impl` block",
                self.currentSpan(),
                null,
                "impl blocks look like: `impl ProtocolName for TypeName { ... }`",
            );
            return error.ParseError;
        }

        if (!self.check(.type_identifier)) {
            try self.addRichError(
                "I was expecting a type name (like `List`) after `for`",
                self.currentSpan(),
                null,
                "impl blocks look like: `impl ProtocolName for TypeName { ... }`",
            );
            return error.ParseError;
        }
        const target_type = try self.parseStructName();

        // Optional type parameters: `Map(K, V)` declares K and V as type
        // variables visible inside the impl's function signatures. Each
        // entry must be a bare identifier — no nested type expressions
        // and no constraints (those would belong to a future where-clause).
        var type_params: std.ArrayList(ast.StringId) = .empty;
        if (self.check(.left_paren)) {
            _ = self.advance();
            while (!self.check(.right_paren) and !self.check(.eof)) {
                if (!self.check(.identifier) and !self.check(.type_identifier)) {
                    try self.addRichError(
                        "I was expecting a type-parameter name (like `K`) inside the parens",
                        self.currentSpan(),
                        null,
                        "type parameters look like: `impl Enumerable for Map(K, V) { ... }`",
                    );
                    return error.ParseError;
                }
                const tok = self.advance();
                try type_params.append(self.allocator, try self.internToken(tok));
                if (!self.match(.comma)) break;
                self.skipNewlines();
            }
            _ = try self.expect(.right_paren);
        }

        _ = try self.expect(.left_brace);
        self.skipNewlines();

        var functions: std.ArrayList(*const ast.FunctionDecl) = .empty;
        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace)) break;

            if (self.check(.keyword_pub)) {
                const saved = self.saveLexerState();
                _ = self.advance();
                if (self.check(.keyword_fn)) {
                    self.restoreLexerState(saved);
                    const func = try self.parseFunctionDecl(.public);
                    try functions.append(self.allocator, func);
                } else {
                    self.restoreLexerState(saved);
                    try self.addRichError(
                        "I was expecting `fn` after `pub` inside an impl block",
                        self.currentSpan(),
                        null,
                        "impl blocks can only contain function declarations",
                    );
                    self.synchronize();
                }
            } else if (self.check(.keyword_fn)) {
                const func = try self.parseFunctionDecl(.private);
                try functions.append(self.allocator, func);
            } else if (self.check(.at_sign)) {
                // Allow @doc attributes before functions
                _ = try self.parseAttributeDecl();
            } else if (self.check(.newline)) {
                _ = self.advance();
            } else {
                try self.addRichError(
                    "only function declarations are allowed inside `impl` blocks",
                    self.currentSpan(),
                    null,
                    "impl blocks look like: `impl ProtocolName for TypeName { pub fn name(...) { ... } }`",
                );
                self.synchronize();
            }
            self.skipNewlines();
        }
        _ = try self.expect(.right_brace);

        return .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .protocol_name = protocol_name,
            .protocol_type_args = try protocol_type_args.toOwnedSlice(self.allocator),
            .target_type = target_type,
            .type_params = try type_params.toOwnedSlice(self.allocator),
            .functions = try functions.toOwnedSlice(self.allocator),
            .is_private = is_private,
        };
    }

    fn parseStructName(self: *Parser) !ast.StructName {
        const start = self.currentSpan();
        var parts: std.ArrayList(ast.StringId) = .empty;

        const first = try self.expect(.type_identifier);
        try parts.append(self.allocator, try self.internToken(first));

        while (self.check(.dot)) {
            // Peek past the dot — only consume if followed by another type_identifier
            const saved_lexer = self.lexer;
            const saved_current = self.current;
            const saved_previous = self.previous;
            _ = self.advance(); // consume dot
            if (self.check(.type_identifier)) {
                const part = self.advance();
                try parts.append(self.allocator, try self.internToken(part));
            } else {
                // Not a struct name continuation — restore the dot
                self.lexer = saved_lexer;
                self.current = saved_current;
                self.previous = saved_previous;
                break;
            }
        }

        return .{
            .parts = try parts.toOwnedSlice(self.allocator),
            .span = ast.SourceSpan.merge(start, self.previousSpan()),
        };
    }

    /// Peek ahead to determine if a struct declaration is field-only (data struct)
    /// versus a struct-like struct with items (functions, macros, etc.).
    /// Returns true if the struct body starts with `identifier ::` (field declaration).
    fn isFieldOnlyStruct(self: *Parser) bool {
        const saved = self.saveLexerState();
        defer self.restoreLexerState(saved);

        // Skip past pub/struct keywords
        if (self.check(.keyword_pub)) _ = self.advance();
        if (self.check(.keyword_struct)) _ = self.advance();

        // Skip dotted name (e.g., Foo.Bar)
        if (self.check(.type_identifier)) {
            _ = self.advance();
            while (self.check(.dot)) {
                _ = self.advance();
                if (self.check(.type_identifier) or self.check(.identifier)) {
                    _ = self.advance();
                } else break;
            }
        }

        // Skip optional extends
        if (self.check(.keyword_extends)) {
            _ = self.advance();
            if (self.check(.type_identifier)) _ = self.advance();
        }

        // Now we should be at `{`
        if (!self.check(.left_brace)) return false;
        _ = self.advance();

        // Skip newlines inside the brace
        while (self.check(.newline)) _ = self.advance();

        // If the first token after `{` is an identifier followed by `::`, it's field-only
        if (self.check(.identifier)) {
            _ = self.advance();
            return self.check(.double_colon);
        }

        // Empty struct `{}` is a field-only struct
        if (self.check(.right_brace)) return true;

        return false;
    }

    // ============================================================
    // Type declarations
    // ============================================================

    fn parseTypeDecl(self: *Parser) !*const ast.TypeDecl {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_type);

        const name_tok = try self.expectIdentifierOrType();
        const name = try self.internToken(name_tok);

        const params = try self.parseOptionalTypeParams();

        _ = try self.expect(.equal);

        const body = try self.parseTypeExpr();

        return self.create(ast.TypeDecl, .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .params = params,
            .body = body,
        });
    }

    fn parseOpaqueDecl(self: *Parser) !*const ast.OpaqueDecl {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_opaque);

        const name_tok = try self.expectIdentifierOrType();
        const name = try self.internToken(name_tok);

        const params = try self.parseOptionalTypeParams();

        _ = try self.expect(.equal);

        const body = try self.parseTypeExpr();

        return self.create(ast.OpaqueDecl, .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .params = params,
            .body = body,
        });
    }

    fn parseOptionalTypeParams(self: *Parser) ![]const ast.TypeParam {
        if (!self.check(.left_paren)) return &[_]ast.TypeParam{};

        _ = self.advance();
        var params: std.ArrayList(ast.TypeParam) = .empty;

        while (!self.check(.right_paren) and !self.check(.eof)) {
            const param_tok = try self.expectIdentifierOrType();
            try params.append(self.allocator, .{
                .meta = .{ .span = ast.SourceSpan.from(param_tok.loc) },
                .name = try self.internToken(param_tok),
            });
            if (!self.match(.comma)) break;
        }

        _ = try self.expect(.right_paren);
        return params.toOwnedSlice(self.allocator);
    }

    // ============================================================
    // Struct declarations
    // ============================================================

    fn parseNestedStructDecl(self: *Parser) !*const ast.StructDecl {
        const start = self.currentSpan();
        if (self.check(.keyword_pub)) _ = self.advance();
        _ = try self.expect(.keyword_struct);

        // Parse optional struct name (anonymous structs have no name)
        const name: ast.StructName = if (self.check(.type_identifier))
            try self.parseStructName()
        else
            .{ .parts = &.{}, .span = self.currentSpan() };

        _ = try self.expect(.left_brace);
        self.skipNewlines();

        var fields: std.ArrayList(ast.StructFieldDecl) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace)) break;

            const field_tok = try self.expectStructFieldName();
            const field_name = try self.internToken(field_tok);
            _ = try self.expect(.double_colon);
            const type_expr = try self.parseTypeExpr();

            var default: ?*const ast.Expr = null;
            if (self.match(.equal)) {
                default = try self.parseExpr();
            }

            try fields.append(self.allocator, .{
                .meta = .{ .span = ast.SourceSpan.merge(ast.SourceSpan.from(field_tok.loc), self.previousSpan()) },
                .name = field_name,
                .type_expr = type_expr,
                .default = default,
            });

            if (!self.match(.comma)) {
                self.skipNewlines();
                if (!self.check(.right_brace)) {
                    // Allow newline-separated fields too
                }
            } else {
                self.skipNewlines();
            }
        }

        self.skipNewlines();
        _ = try self.expect(.right_brace);

        return self.create(ast.StructDecl, .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .fields = try fields.toOwnedSlice(self.allocator),
        });
    }

    fn parseTopLevelStructDecl(self: *Parser) !*const ast.StructDecl {
        const start = self.currentSpan();
        if (self.check(.keyword_pub)) _ = self.advance();
        _ = try self.expect(.keyword_struct);

        // Parse name via parseStructName for dotted names support
        const name = try self.parseStructName();

        // Parse optional extends
        var parent: ?ast.StringId = null;
        if (self.match(.keyword_extends)) {
            const parent_tok = try self.expect(.type_identifier);
            parent = try self.internToken(parent_tok);
        }

        _ = try self.expectAt(.left_brace, start);
        self.skipNewlines();

        var fields: std.ArrayList(ast.StructFieldDecl) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace)) break;

            const field_tok = try self.expectStructFieldName();
            const field_name = try self.internToken(field_tok);
            _ = try self.expect(.double_colon);
            const type_expr = try self.parseTypeExpr();

            var default: ?*const ast.Expr = null;
            if (self.match(.equal)) {
                default = try self.parseExpr();
            }

            try fields.append(self.allocator, .{
                .meta = .{ .span = ast.SourceSpan.merge(ast.SourceSpan.from(field_tok.loc), self.previousSpan()) },
                .name = field_name,
                .type_expr = type_expr,
                .default = default,
            });

            if (!self.match(.comma)) {
                self.skipNewlines();
                if (!self.check(.right_brace)) {
                    // Allow newline-separated fields too
                }
            } else {
                self.skipNewlines();
            }
        }

        self.skipNewlines();
        _ = try self.expectAt(.right_brace, start);

        return self.create(ast.StructDecl, .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .parent = parent,
            .fields = try fields.toOwnedSlice(self.allocator),
        });
    }

    fn parseUnionDecl(self: *Parser, is_private: bool) !*const ast.UnionDecl {
        const start = self.currentSpan();
        if (self.check(.keyword_pub)) _ = self.advance();
        _ = try self.expect(.keyword_union);

        // Parse dotted name (e.g., IO.Mode) via parseStructName, then intern as single string
        const struct_name = try self.parseStructName();
        const name = if (struct_name.parts.len == 1)
            struct_name.parts[0]
        else blk: {
            var name_buf: std.ArrayList(u8) = .empty;
            defer name_buf.deinit(self.allocator);
            for (struct_name.parts, 0..) |part, i| {
                if (i > 0) try name_buf.append(self.allocator, '.');
                try name_buf.appendSlice(self.allocator, self.interner.get(part));
            }
            break :blk try self.interner.intern(name_buf.items);
        };

        // Optional type parameters: `Option(T)` or `Result(T, E)` declares
        // type variables visible inside the union's variant payload type
        // expressions. Same grammar as `parseStructDecl`/`parseImplDecl`.
        const type_params = try self.parseTypeParamHeader("union");

        _ = try self.expectAt(.left_brace, start);
        self.skipNewlines();

        var variants: std.ArrayList(ast.UnionVariant) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace)) break;

            const variant_tok = try self.expect(.type_identifier);
            const variant_name = try self.internToken(variant_tok);

            var type_expr: ?*const ast.TypeExpr = null;
            if (self.match(.double_colon)) {
                // Canonical form: `Some :: T`. The double_colon
                // separator is the historic shape and remains the
                // recommended style — the rest of this branch parses
                // the payload TypeExpr.
                type_expr = try self.parseTypeExpr();
            } else if (self.check(.left_paren)) {
                // Constructor-call alias form: `Some(T)`. Mirrors
                // Elixir's `defstruct Some(t)` and Rust's
                // `enum Option<T> { Some(T), None }` so the variant
                // declaration matches the variant construction syntax
                // (`Option.Some(42)` reads naturally when the
                // declaration is `Some(T)` rather than `Some :: T`).
                // The single payload slot becomes the variant's
                // `type_expr`; multi-field payloads would lower to a
                // tuple TypeExpr (intentional forward-compat). Bare
                // `Some()` (no payload) is rejected because the
                // already-existing zero-payload form is just `Some`
                // with no parens.
                _ = self.advance(); // consume `(`
                self.skipNewlines();
                if (self.check(.right_paren)) {
                    try self.addRichError(
                        "I was expecting a payload type inside this variant's parens",
                        self.currentSpan(),
                        "empty parens are not a valid variant payload",
                        "drop the `()` for a nullary variant, or list a payload type like `Some(T)`",
                    );
                    return error.ParseError;
                }
                const payload_type = try self.parseTypeExpr();
                self.skipNewlines();
                if (self.check(.comma)) {
                    // Multi-field payload via tuple — gather the
                    // remaining type-exprs and synthesise a tuple
                    // TypeExpr so downstream code sees a single
                    // payload type, identical to `Some :: {A, B, C}`.
                    var elems: std.ArrayList(*const ast.TypeExpr) = .empty;
                    try elems.append(self.allocator, payload_type);
                    while (self.match(.comma)) {
                        self.skipNewlines();
                        if (self.check(.right_paren)) break;
                        try elems.append(self.allocator, try self.parseTypeExpr());
                    }
                    const tuple_span = ast.SourceSpan.merge(
                        ast.SourceSpan.from(variant_tok.loc),
                        self.currentSpan(),
                    );
                    type_expr = try self.create(ast.TypeExpr, .{
                        .tuple = .{
                            .meta = .{ .span = tuple_span },
                            .elements = try elems.toOwnedSlice(self.allocator),
                        },
                    });
                } else {
                    type_expr = payload_type;
                }
                _ = try self.expect(.right_paren);
            }

            try variants.append(self.allocator, .{
                .meta = .{ .span = ast.SourceSpan.from(variant_tok.loc) },
                .name = variant_name,
                .type_expr = type_expr,
            });

            // Allow comma between variants
            _ = self.match(.comma);
            self.skipNewlines();
        }

        self.skipNewlines();
        _ = try self.expectAt(.right_brace, start);

        return self.create(ast.UnionDecl, .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .type_params = type_params,
            .variants = try variants.toOwnedSlice(self.allocator),
            .is_private = is_private,
        });
    }

    // ============================================================
    // Function declarations
    // ============================================================

    /// Parse the name token of a `fn` or `macro` declaration. Accepts a regular
    /// identifier or any operator/keyword token usable as a callable name
    /// (so `pub fn <>(...)`, `pub macro |>(...)`, `pub fn rem(...)` all parse).
    fn parseSymbolicName(self: *Parser) !Token {
        if (self.check(.identifier)) return self.advance();
        if (self.check(.keyword_if) or self.check(.keyword_case) or self.check(.keyword_cond) or
            self.check(.keyword_and) or self.check(.keyword_or) or
            self.check(.keyword_not) or self.check(.keyword_rem) or
            self.check(.keyword_in) or self.check(.keyword_fn) or
            self.check(.keyword_struct) or self.check(.keyword_union) or
            self.check(.keyword_macro)) return self.advance();
        if (self.check(.plus) or self.check(.minus) or self.check(.star) or
            self.check(.slash) or self.check(.equal_equal) or
            self.check(.not_equal) or self.check(.less) or self.check(.greater) or
            self.check(.less_equal) or self.check(.greater_equal) or
            self.check(.diamond) or self.check(.pipe_operator) or
            self.check(.tilde_arrow)) return self.advance();
        return try self.expect(.identifier); // emits the standard "expected identifier" error
    }

    fn parseFunctionDecl(self: *Parser, visibility: ast.FunctionDecl.Visibility) !*const ast.FunctionDecl {
        const start = self.currentSpan();
        // consume `pub fn` or `fn`
        if (self.check(.keyword_pub)) _ = self.advance();
        if (self.check(.keyword_fn)) {
            _ = self.advance();
        } else {
            return error.ParseError;
        }

        // Function name: ordinary identifier OR `unquote(expr)` for
        // macro-time-resolved names. The unquote form only makes
        // sense inside a `quote { ... }` body (the parser doesn't
        // enforce that here; the macro engine fails cleanly if it
        // sees an unresolved `name_expr` outside quote context).
        var name: ast.StringId = 0;
        var name_expr: ?*const ast.Expr = null;
        if (self.current.isUnquoteIdent(self.source) and self.peekNext() == .left_paren) {
            name_expr = try self.parseUnquoteExpr();
            // Use a placeholder name so downstream code that prints
            // diagnostics has something to render before macro
            // expansion resolves it. The placeholder is overwritten
            // when the macro engine evaluates `name_expr`.
            name = try self.interner.intern("__unquoted_name__");
        } else {
            const name_tok = try self.parseSymbolicName();
            name = try self.internToken(name_tok);
        }

        const clause = try self.parseFunctionClause(start);

        return self.create(ast.FunctionDecl, .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .name_expr = name_expr,
            .clauses = try self.allocator.dupe(ast.FunctionClause, &[_]ast.FunctionClause{clause}),
            .visibility = visibility,
        });
    }

    fn parseMacroDecl(self: *Parser, visibility: ast.FunctionDecl.Visibility) !*const ast.FunctionDecl {
        const start = self.currentSpan();
        // consume `pub macro` or `macro`
        if (self.check(.keyword_pub)) _ = self.advance();
        _ = try self.expect(.keyword_macro);

        var name: ast.StringId = 0;
        var name_expr: ?*const ast.Expr = null;
        if (self.current.isUnquoteIdent(self.source) and self.peekNext() == .left_paren) {
            name_expr = try self.parseUnquoteExpr();
            name = try self.interner.intern("__unquoted_name__");
        } else {
            const name_tok = try self.parseSymbolicName();
            name = try self.internToken(name_tok);
        }

        const clause = try self.parseFunctionClause(start);

        return self.create(ast.FunctionDecl, .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .name_expr = name_expr,
            .clauses = try self.allocator.dupe(ast.FunctionClause, &[_]ast.FunctionClause{clause}),
            .visibility = visibility,
        });
    }

    fn parseFunctionClause(self: *Parser, def_span: ast.SourceSpan) !ast.FunctionClause {
        const start = self.currentSpan();

        if (!self.check(.left_paren)) {
            try self.addRichError(
                "I was expecting `(` to start the parameter list",
                def_span,
                "this function definition needs a parameter list",
                "add `()` after the function name, even if there are no parameters",
            );
            return error.ParseError;
        }
        _ = self.advance();
        const params = try self.parseParamList();
        if (!self.check(.right_paren)) {
            try self.addRichError(
                "this opening `(` was never closed",
                start,
                "opening `(` here",
                "add `)` to close the parameter list",
            );
            return error.ParseError;
        }
        _ = self.advance();

        var return_type: ?*const ast.TypeExpr = null;
        if (self.match(.arrow)) {
            return_type = try self.parseTypeExpr();
        }

        // Optional `raises` annotation declaring the function's error row.
        // `raises` is a contextual keyword (a bare identifier) so existing
        // identifiers named `raises` are unaffected outside this position.
        const raises = try self.parseRaisesAnnotation();

        const type_bounds = try self.parseTypeBounds();

        var refinement: ?*const ast.Expr = null;
        self.skipNewlinesForContinuation(.keyword_if);
        if (self.match(.keyword_if)) {
            refinement = try self.parseGuardExpr();
        }

        // Bodyless declaration: protocol/impl signatures and forward
        // declarations have no body — return early with body=null.
        if (!self.check(.left_brace)) {
            return .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .params = params,
                .return_type = return_type,
                .refinement = refinement,
                .type_bounds = type_bounds,
                .body = null,
                .raises = raises,
            };
        }
        _ = self.advance();
        self.skipNewlines();

        const body = try self.parseBlock();

        self.skipNewlines();
        if (!self.check(.right_brace)) {
            try self.addRichError(
                "I was expecting `}` to close the function that starts here",
                def_span,
                "this function was opened here",
                "add `}` to close the function body",
            );
            return error.ParseError;
        }
        _ = self.advance();

        return .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .params = params,
            .return_type = return_type,
            .refinement = refinement,
            .type_bounds = type_bounds,
            .body = body,
            .raises = raises,
        };
    }

    /// Parse the optional `where` bounds after a clause's return type and
    /// `raises` row -- `where variable :: Struct (, variable :: Struct)*`,
    /// which may start on the next line. Returns an empty slice when the
    /// clause declares none.
    fn parseTypeBounds(self: *Parser) ![]const ast.TypeBound {
        self.skipNewlinesForContextualKeyword("where");
        if (!self.checkIdentifier("where")) return &.{};
        _ = self.advance();

        var bounds: std.ArrayList(ast.TypeBound) = .empty;
        while (true) {
            const start = self.currentSpan();
            if (!self.check(.identifier)) {
                try self.addRichError(
                    "I was expecting a type variable in this `where` bound",
                    start,
                    "a `where` bound starts with the type variable it restricts",
                    "write the bound as `where variable :: Struct`, e.g. `where width :: Integer`",
                );
                return error.ParseError;
            }
            const variable = try self.internToken(self.advance());
            if (!self.match(.double_colon)) {
                try self.addRichError(
                    "I was expecting `::` after the type variable in this `where` bound",
                    self.currentSpan(),
                    "the type variable needs `::` and a struct name",
                    "write the bound as `where variable :: Struct`, e.g. `where width :: Integer`",
                );
                return error.ParseError;
            }
            if (!self.check(.type_identifier)) {
                try self.addRichError(
                    "I was expecting a struct name after `::` in this `where` bound",
                    self.currentSpan(),
                    "the type variable binds only to types this struct represents",
                    "name a struct such as `Integer`, e.g. `where width :: Integer`",
                );
                return error.ParseError;
            }
            const bound = try self.parseStructName();
            try bounds.append(self.allocator, .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .variable = variable,
                .bound = bound,
            });
            if (!self.match(.comma)) break;
        }
        return try bounds.toOwnedSlice(self.allocator);
    }

    /// Parse an optional `raises` annotation following the return type.
    ///
    /// Grammar:
    ///   * (absent)               -> `null` (row will be inferred)
    ///   * `raises ErrType`       -> one-element row
    ///   * `raises (E1 | E2 ...)` -> multi-element row
    ///
    /// `raises` is a contextual keyword: it is only recognized here, in
    /// signature position, so an identifier named `raises` elsewhere is
    /// unaffected (mirrors the `error`/`use`/`quote` precedent). The
    /// parenthesized form reuses `|` as the row separator to read like a
    /// union of error types.
    fn parseRaisesAnnotation(self: *Parser) !?[]const *const ast.TypeExpr {
        if (!self.checkIdentifier("raises")) return null;
        _ = self.advance();

        var error_types: std.ArrayList(*const ast.TypeExpr) = .empty;
        if (self.match(.left_paren)) {
            // Parenthesized row: `raises (E1 | E2 | ...)`.
            if (!self.check(.right_paren)) {
                try error_types.append(self.allocator, try self.parseTypeExpr());
                while (self.match(.pipe)) {
                    try error_types.append(self.allocator, try self.parseTypeExpr());
                }
            }
            if (!self.check(.right_paren)) {
                try self.addRichError(
                    "this `raises (` row was never closed",
                    self.currentSpan(),
                    "the error-type row opened here",
                    "add `)` to close the `raises` row",
                );
                return error.ParseError;
            }
            _ = self.advance();
        } else {
            // Bare single error type: `raises ParseError`.
            try error_types.append(self.allocator, try self.parseTypeExpr());
        }
        return try error_types.toOwnedSlice(self.allocator);
    }

    fn parseParamList(self: *Parser) ![]const ast.Param {
        if (self.check(.right_paren)) return &[_]ast.Param{};

        var params: std.ArrayList(ast.Param) = .empty;

        while (true) {
            const param = try self.parseParam();
            try params.append(self.allocator, param);
            if (!self.match(.comma)) break;
        }

        return params.toOwnedSlice(self.allocator);
    }

    fn parseParam(self: *Parser) !ast.Param {
        const start = self.currentSpan();
        const pattern = try self.parsePattern();

        var type_annotation: ?*const ast.TypeExpr = null;
        var ownership: ast.Ownership = .shared;
        var ownership_explicit = false;
        if (self.match(.double_colon)) {
            if (self.match(.keyword_shared)) {
                ownership = .shared;
                ownership_explicit = true;
            } else if (self.match(.keyword_unique)) {
                ownership = .unique;
                ownership_explicit = true;
            } else if (self.match(.keyword_borrowed)) {
                ownership = .borrowed;
                ownership_explicit = true;
            }
            type_annotation = try self.parseTypeExpr();
        }

        var default: ?*const ast.Expr = null;
        if (self.match(.equal)) {
            default = try self.parseExpr();
        }

        return .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .pattern = pattern,
            .type_annotation = type_annotation,
            .ownership = ownership,
            .ownership_explicit = ownership_explicit,
            .default = default,
        };
    }

    // ============================================================
    // Alias and Import
    // ============================================================

    fn parseAliasDecl(self: *Parser) !*const ast.AliasDecl {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_alias);

        const struct_path = try self.parseStructName();

        var as_name: ?ast.StructName = null;
        if (self.match(.comma)) {
            if (self.check(.keyword_as)) {
                _ = self.advance();
                _ = try self.expect(.colon);
                as_name = try self.parseStructName();
            }
        }

        return self.create(ast.AliasDecl, .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .struct_path = struct_path,
            .as_name = as_name,
        });
    }

    fn parseImportDecl(self: *Parser) !*const ast.ImportDecl {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_import);

        const struct_path = try self.parseStructName();

        var filter: ?ast.ImportFilter = null;
        if (self.match(.comma)) {
            filter = try self.parseImportFilter();
        }

        return self.create(ast.ImportDecl, .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .struct_path = struct_path,
            .filter = filter,
        });
    }

    fn parseUseDecl(self: *Parser) !*const ast.UseDecl {
        const start = self.currentSpan();
        // "use" is a contextual keyword — consume it as an identifier
        _ = self.advance();

        const struct_path = try self.parseStructName();

        // Optional opts after comma: use Struct, key: value
        var opts: ?*const ast.Expr = null;
        if (self.match(.comma)) {
            opts = if (self.isBareKeywordOptionStart())
                try self.parseBareKeywordOptionList()
            else
                try self.parseExpr();
        }

        return self.create(ast.UseDecl, .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .struct_path = struct_path,
            .opts = opts,
        });
    }

    fn isBareKeywordOptionStart(self: *Parser) bool {
        if (!self.check(.identifier)) return false;
        const saved = self.saveLexerState();
        _ = self.advance();
        const result = self.check(.colon);
        self.restoreLexerState(saved);
        return result;
    }

    fn parseBareKeywordOptionList(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        var elements: std.ArrayList(*const ast.Expr) = .empty;

        while (!self.check(.newline) and !self.check(.right_brace) and !self.check(.eof)) {
            const key_tok = try self.expect(.identifier);
            _ = try self.expect(.colon);
            const key_name = try self.internToken(key_tok);
            const value = try self.parseExpr();

            const atom_key = try self.create(ast.Expr, .{
                .atom_literal = .{ .meta = .{ .span = ast.SourceSpan.from(key_tok.loc) }, .value = key_name },
            });
            const tuple = try self.create(ast.Expr, .{
                .tuple = .{
                    .meta = .{ .span = ast.SourceSpan.merge(ast.SourceSpan.from(key_tok.loc), self.previousSpan()) },
                    .elements = try self.allocator.dupe(*const ast.Expr, &.{ atom_key, value }),
                },
            });
            try elements.append(self.allocator, tuple);

            if (!self.match(.comma)) break;
            if (!self.isBareKeywordOptionStart()) break;
        }

        return self.create(ast.Expr, .{
            .list = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .elements = try elements.toOwnedSlice(self.allocator),
            },
        });
    }

    // ============================================================
    // Attribute declarations
    // ============================================================

    fn parseAttributeDecl(self: *Parser) !*const ast.AttributeDecl {
        const start = self.currentSpan();
        _ = try self.expect(.at_sign);

        if (!self.check(.identifier)) {
            try self.addRichError(
                "I was expecting an attribute name after `@`",
                start,
                "attribute starts here",
                "attribute names must be lowercase identifiers, like `@doc` or `@deprecated`",
            );
            return error.ParseError;
        }
        const name_tok = self.advance();
        const name = try self.internToken(name_tok);

        // Check for typed attribute: @name :: Type = value
        if (self.check(.double_colon)) {
            _ = self.advance();
            const type_expr = try self.parseTypeExpr();
            if (!self.check(.equal)) {
                try self.addRichError(
                    "I was expecting `=` after the type in this attribute declaration",
                    self.currentSpan(),
                    null,
                    "typed attributes look like: `@name :: Type = value`",
                );
                return error.ParseError;
            }
            _ = self.advance();
            const value = try self.parseExpr();
            return self.create(ast.AttributeDecl, .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .name = name,
                .type_expr = type_expr,
                .value = value,
            });
        }

        // Value attribute without type: @name = value
        if (self.check(.equal)) {
            _ = self.advance();
            const value = try self.parseExpr();
            return self.create(ast.AttributeDecl, .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .name = name,
                .type_expr = null,
                .value = value,
            });
        }

        // `@receives(M)` — the per-process message-type annotation (plan
        // item 2.2a): the ONE type every token-less `receive { … }` in the
        // following function decodes. The argument is a TYPE expression
        // (parametric instantiations included), stored in the attribute's
        // `type_expr` slot — the same name-scoped parse-shape precedent as
        // `@code Zxxxx`.
        if (std.mem.eql(u8, self.interner.get(name), "receives") and self.check(.left_paren)) {
            _ = self.advance();
            const receives_type = try self.parseTypeExpr();
            _ = try self.expect(.right_paren);
            return self.create(ast.AttributeDecl, .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .name = name,
                .type_expr = receives_type,
                .value = null,
            });
        }

        // Call-form attribute: `@name(arg, …)`. The ergonomic surface for
        // capability gating, `@available_on(:processes)` /
        // `@available_on(:processes, :signals)` (the plan's spelling). The
        // arguments are stored as a `list_literal` VALUE expression — so the
        // attribute value is uniformly "an atom-list" regardless of arity (a
        // single `@available_on(:cap)` yields a one-element list). This reuses
        // the existing CTFE list-literal evaluation; no new attribute storage
        // shape is needed. The arguments are ordinary expressions (atoms in
        // practice), so a non-atom argument surfaces as a precise CTFE/gating
        // diagnostic at its own span rather than a parse error here.
        if (self.check(.left_paren)) {
            _ = self.advance();
            var args: std.ArrayListUnmanaged(*const ast.Expr) = .empty;
            if (!self.check(.right_paren)) {
                while (true) {
                    const arg = try self.parseExpr();
                    try args.append(self.allocator, arg);
                    if (self.check(.comma)) {
                        _ = self.advance();
                        // Allow a trailing comma before `)`.
                        if (self.check(.right_paren)) break;
                        continue;
                    }
                    break;
                }
            }
            _ = try self.expect(.right_paren);
            const elements = try args.toOwnedSlice(self.allocator);
            const list_value = try self.create(ast.Expr, .{
                .list = .{
                    .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                    .elements = elements,
                },
            });
            return self.create(ast.AttributeDecl, .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .name = name,
                .type_expr = null,
                .value = list_value,
            });
        }

        // Bareword attribute value: `@code Z3041`. Required surface for
        // the Phase 1.2 `@code Zxxxx` annotation on `pub error` decls —
        // the research brief specifies the no-`=` form. Scoped to the
        // `code` attribute name to avoid changing the meaning of
        // `@deprecated\nSomeType` or other free-floating marker-attribute
        // forms elsewhere. The bareword must be a `type_identifier`
        // matching `Z<digits>` so we surface a precise diagnostic at
        // parse time rather than letting "anything goes" propagate to
        // the desugar.
        const name_text = self.interner.get(name);
        if (std.mem.eql(u8, name_text, "code") and self.check(.type_identifier)) {
            const value_tok = self.advance();
            const value_text = value_tok.slice(self.source);
            if (!isValidErrorCodeBareword(value_text)) {
                try self.addRichError(
                    "I was expecting the `@code` value to be `Z` followed by digits, like `Z3041`",
                    ast.SourceSpan.from(value_tok.loc),
                    "this token is not a valid error code",
                    "stable error codes are written as `Z<digits>`, e.g. `@code Z3041`",
                );
                return error.ParseError;
            }
            const value_id = try self.interner.intern(value_text);
            const value_expr = try self.create(ast.Expr, .{
                .string_literal = .{
                    .meta = .{ .span = ast.SourceSpan.from(value_tok.loc) },
                    .value = value_id,
                },
            });
            return self.create(ast.AttributeDecl, .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .name = name,
                .type_expr = null,
                .value = value_expr,
            });
        }

        // Marker attribute: @name (no type, no value)
        return self.create(ast.AttributeDecl, .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .type_expr = null,
            .value = null,
        });
    }

    fn parseImportFilter(self: *Parser) !ast.ImportFilter {
        if (self.match(.keyword_only)) {
            _ = try self.expect(.colon);
            const entries = try self.parseImportEntryList();
            return .{ .only = entries };
        }
        if (self.match(.keyword_except)) {
            _ = try self.expect(.colon);
            const entries = try self.parseImportEntryList();
            return .{ .except = entries };
        }
        try self.addRichError(
            "I was expecting `only:` or `except:` after the comma in this import",
            self.currentSpan(),
            null,
            "import filters look like: `import Foo, only: [bar: 1]`",
        );
        return error.ParseError;
    }

    fn parseImportEntryList(self: *Parser) ![]const ast.ImportEntry {
        _ = try self.expect(.left_bracket);
        var entries: std.ArrayList(ast.ImportEntry) = .empty;

        while (!self.check(.right_bracket) and !self.check(.eof)) {
            if (self.check(.keyword_type)) {
                _ = self.advance();
                _ = try self.expect(.colon);
                const type_tok = try self.expectIdentifierOrType();
                try entries.append(self.allocator, .{ .type_import = try self.internToken(type_tok) });
            } else {
                const name_tok = try self.expect(.identifier);
                const name = try self.internToken(name_tok);
                _ = try self.expect(.colon);
                const arity_tok = try self.expect(.int_literal);
                const arity = try self.parseFunctionArityLiteral(arity_tok, "import filter");
                try entries.append(self.allocator, .{ .function = .{ .name = name, .arity = arity } });
            }
            if (!self.match(.comma)) break;
        }

        _ = try self.expect(.right_bracket);
        return entries.toOwnedSlice(self.allocator);
    }

    // ============================================================
    // Blocks and statements
    // ============================================================

    fn parseBlock(self: *Parser) anyerror![]const ast.Stmt {
        var stmts: std.ArrayList(ast.Stmt) = .empty;

        while (!self.check(.right_brace) and !self.check(.keyword_else) and
            !self.check(.eof))
        {
            self.skipNewlines();
            if (self.check(.right_brace) or self.check(.keyword_else) or
                self.check(.eof)) break;

            // Phase 4.b error-tolerant parsing: on a statement-level parse
            // error the rich diagnostic has already been recorded by the
            // failing sub-parser. Rather than propagate `error.ParseError`
            // out of the whole function body (which would discard every
            // later statement and surface only the first error), recover to
            // the next statement boundary INSIDE this block, substitute a
            // poison sentinel for the statement we could not build, and keep
            // going — so independent errors in the same body all surface in
            // one compile. The error count is still non-zero, so the compile
            // aborts before any later pass acts on the poison node.
            const before_errors = self.errors.items.len;
            const stmt = self.parseStmt() catch |err| switch (err) {
                error.ParseError => {
                    // Defensive: a sub-parser returned ParseError without
                    // recording a diagnostic. Synthesize one so the contract
                    // "every parse error has a diagnostic" holds.
                    if (self.errors.items.len == before_errors) {
                        try self.addError("I could not parse this statement", self.currentSpan());
                    }
                    const poison_span = self.currentSpan();
                    self.synchronizeStatement();
                    const poison_stmt = try self.makePoisonStmt(poison_span);
                    try stmts.append(self.allocator, poison_stmt);
                    self.skipNewlines();
                    continue;
                },
                else => return err,
            };
            try stmts.append(self.allocator, stmt);

            self.skipNewlines();
        }

        return stmts.toOwnedSlice(self.allocator);
    }

    /// Build a poison statement (`Stmt{ .expr = &Expr.poison }`) anchored at
    /// `span` (Phase 4.b). A poison statement is the recovery placeholder for a
    /// statement the parser could not build after a syntax error. Wrapping a
    /// poison `Expr` keeps the blast radius to the single `Expr.poison` variant
    /// (no new `Stmt` arm needed) — every `Stmt` switch routes through `.expr`.
    fn makePoisonStmt(self: *Parser, span: ast.SourceSpan) !ast.Stmt {
        const poison = try self.create(ast.Expr, .{ .poison = .{ .meta = .{ .span = span } } });
        return .{ .expr = poison };
    }

    /// Recover to the next statement boundary WITHIN a block body (Phase 4.b).
    /// Distinct from the top-level `synchronize()` (which stops at declaration
    /// keywords): inside a body, the natural boundary is a newline or the
    /// block-closing `}`/`else`. Consumes tokens up to — but not including —
    /// the next statement start, the closing `}`, `else`, or EOF, so the
    /// enclosing `parseBlock` loop can resume cleanly. Never consumes the
    /// boundary `}`/`else` itself (the caller's loop condition needs to see it).
    fn synchronizeStatement(self: *Parser) void {
        while (!self.check(.eof)) {
            switch (self.peek()) {
                // Block / clause boundaries — stop WITHOUT consuming so the
                // enclosing parseBlock loop can observe and terminate.
                .right_brace, .keyword_else => return,
                .newline => {
                    // A newline ends the broken statement. Consume it (and any
                    // following blank lines) and resume on the next statement.
                    self.skipNewlines();
                    return;
                },
                else => _ = self.advance(),
            }
        }
    }

    fn parseStmt(self: *Parser) !ast.Stmt {
        if (self.check(.keyword_pub)) {
            const saved = self.saveLexerState();
            _ = self.advance(); // consume pub
            if (self.check(.keyword_fn)) {
                self.restoreLexerState(saved);
                const func = try self.parseFunctionDecl(.public);
                return .{ .function_decl = func };
            } else if (self.check(.keyword_macro)) {
                self.restoreLexerState(saved);
                const mac = try self.parseMacroDecl(.public);
                return .{ .macro_decl = mac };
            }
            self.restoreLexerState(saved);
        }
        if (self.check(.keyword_fn)) {
            if (self.peekNext() == .identifier) {
                const func = try self.parseFunctionDecl(.private);
                return .{ .function_decl = func };
            }
        }
        if (self.check(.keyword_macro)) {
            const mac = try self.parseMacroDecl(.private);
            return .{ .macro_decl = mac };
        }
        if (self.check(.keyword_import)) {
            const imp = try self.parseImportDecl();
            return .{ .import_decl = imp };
        }
        if (self.isAttributeDeclStart()) {
            const attr = try self.parseAttributeDecl();
            return .{ .attribute = attr };
        }

        const expr = try self.parseExpr();

        if (self.check(.equal)) {
            _ = self.advance();
            const value = try self.parseExpr();
            const pattern = try self.exprToPattern(expr);
            return .{
                .assignment = try self.create(ast.Assignment, .{
                    .meta = .{ .span = ast.SourceSpan.merge(expr.getMeta().span, self.previousSpan()) },
                    .pattern = pattern,
                    .value = value,
                }),
            };
        }

        return .{ .expr = expr };
    }

    /// Distinguish attribute declarations (`@name :: Type = value` or
    /// `@name = value`) from attribute references used as expressions
    /// (a bare `@name` that resolves to its declared value). Inside
    /// statement contexts both forms can appear, but only the
    /// declaration syntax — `@name` followed by `::` or `=` — should
    /// be treated as a top-of-stmt attribute decl. A bare `@name` must
    /// fall through to expression parsing so attr-ref substitution can
    /// reach it later.
    fn isAttributeDeclStart(self: *Parser) bool {
        if (!self.check(.at_sign)) return false;

        const saved = self.saveLexerState();
        _ = self.advance();
        if (!self.check(.identifier)) {
            self.restoreLexerState(saved);
            return false;
        }
        _ = self.advance();
        const result = self.check(.double_colon) or self.check(.equal);
        self.restoreLexerState(saved);
        return result;
    }

    // ============================================================
    // Expression parsing (precedence climbing)
    // ============================================================

    pub fn parseExpr(self: *Parser) anyerror!*const ast.Expr {
        try self.enterNesting(self.currentSpan());
        defer self.leaveNesting();
        return self.parseOrExpr();
    }

    /// Parse a guard expression — like a regular expression but allows
    /// newlines before `and`/`or` continuation tokens.
    fn parseGuardExpr(self: *Parser) anyerror!*const ast.Expr {
        try self.enterNesting(self.currentSpan());
        defer self.leaveNesting();

        const saved = self.disable_trailing_block;
        self.disable_trailing_block = true;
        defer self.disable_trailing_block = saved;
        return self.parseGuardOrExpr();
    }

    fn parseGuardOrExpr(self: *Parser) anyerror!*const ast.Expr {
        var left = try self.parseGuardAndExpr();

        while (true) {
            self.skipNewlinesForContinuation(.keyword_or);
            if (!self.check(.keyword_or)) break;
            _ = self.advance();
            const right = try self.parseGuardAndExpr();
            left = try self.create(ast.Expr, .{
                .binary_op = .{
                    .meta = .{ .span = ast.SourceSpan.merge(left.getMeta().span, right.getMeta().span) },
                    .op = .or_op,
                    .lhs = left,
                    .rhs = right,
                },
            });
        }

        return left;
    }

    fn parseGuardAndExpr(self: *Parser) anyerror!*const ast.Expr {
        var left = try self.parseCompareExpr();

        while (true) {
            self.skipNewlinesForContinuation(.keyword_and);
            if (!self.check(.keyword_and)) break;
            _ = self.advance();
            const right = try self.parseCompareExpr();
            left = try self.create(ast.Expr, .{
                .binary_op = .{
                    .meta = .{ .span = ast.SourceSpan.merge(left.getMeta().span, right.getMeta().span) },
                    .op = .and_op,
                    .lhs = left,
                    .rhs = right,
                },
            });
        }

        return left;
    }

    fn parseOrExpr(self: *Parser) !*const ast.Expr {
        var left = try self.parseAndExpr();

        if (self.check(.double_pipe)) {
            try self.addRichError(
                "Zap uses `or` for logical OR, not `||`",
                self.currentSpan(),
                "this operator is from C/JavaScript",
                "replace `||` with `or`",
            );
            return error.ParseError;
        }

        while (self.check(.keyword_or)) {
            _ = self.advance();
            const right = try self.parseAndExpr();
            left = try self.create(ast.Expr, .{
                .binary_op = .{
                    .meta = .{ .span = ast.SourceSpan.merge(left.getMeta().span, right.getMeta().span) },
                    .op = .or_op,
                    .lhs = left,
                    .rhs = right,
                },
            });
        }

        return left;
    }

    fn parseAndExpr(self: *Parser) !*const ast.Expr {
        var left = try self.parseCompareExpr();

        if (self.check(.double_ampersand)) {
            try self.addRichError(
                "Zap uses `and` for logical AND, not `&&`",
                self.currentSpan(),
                "this operator is from C/JavaScript",
                "replace `&&` with `and`",
            );
            return error.ParseError;
        }

        while (self.check(.keyword_and)) {
            _ = self.advance();
            const right = try self.parseCompareExpr();
            left = try self.create(ast.Expr, .{
                .binary_op = .{
                    .meta = .{ .span = ast.SourceSpan.merge(left.getMeta().span, right.getMeta().span) },
                    .op = .and_op,
                    .lhs = left,
                    .rhs = right,
                },
            });
        }

        return left;
    }

    fn parseCompareExpr(self: *Parser) !*const ast.Expr {
        var left = try self.parsePipeExpr();

        if (self.check(.keyword_not) and self.peekNext() == .keyword_in) {
            _ = self.advance();
            _ = self.advance();
            const right = try self.parsePipeExpr();
            return self.create(ast.Expr, .{
                .binary_op = .{
                    .meta = .{ .span = ast.SourceSpan.merge(left.getMeta().span, right.getMeta().span) },
                    .op = .not_in_op,
                    .lhs = left,
                    .rhs = right,
                },
            });
        }

        const op: ?ast.BinaryOp.Op = switch (self.peek()) {
            .equal_equal => .equal,
            .not_equal => .not_equal,
            .less => .less,
            .greater => .greater,
            .less_equal => .less_equal,
            .greater_equal => .greater_equal,
            .keyword_in => .in_op,
            else => null,
        };

        if (op) |o| {
            _ = self.advance();
            const right = try self.parsePipeExpr();
            return self.create(ast.Expr, .{
                .binary_op = .{
                    .meta = .{ .span = ast.SourceSpan.merge(left.getMeta().span, right.getMeta().span) },
                    .op = o,
                    .lhs = left,
                    .rhs = right,
                },
            });
        }

        return left;
    }

    fn parsePipeExpr(self: *Parser) !*const ast.Expr {
        var left = try self.parseRangeExpr();

        while (true) {
            // Skip newlines/indentation to support multiline pipes:
            //   value
            //   |> transform()
            //   |> another()
            self.skipNewlinesForContinuation(.pipe_operator);
            if (!self.check(.pipe_operator)) break;
            _ = self.advance();
            const right = try self.parseRangeExpr();
            left = try self.create(ast.Expr, .{
                .pipe = .{
                    .meta = .{ .span = ast.SourceSpan.merge(left.getMeta().span, right.getMeta().span) },
                    .lhs = left,
                    .rhs = right,
                },
            });
        }

        // Check for ~> error pipe after the pipe chain
        self.skipNewlinesForContinuation(.tilde_arrow);
        if (self.check(.tilde_arrow)) {
            _ = self.advance();
            left = try self.parseErrorPipeHandler(left);
        }

        return left;
    }

    // The `~>` catch-basin stays on its bespoke `error_pipe` lowering
    // (HIR `buildErrorPipe` → IR `lowerErrorPipeTryStep` / `try_call_named`
    // / `error_catch` / `match_error_return`). Phase 3.c evaluated migrating
    // it to a `rescue` macro over the Phase 3.a `try`/`rescue` machinery and
    // DEFERRED it: `~>` recovers a call-site *dispatch failure* and binds the
    // original *input value* to the handler, whereas `try`/`rescue` catches a
    // *raised Error* and binds the Error — semantically distinct models that
    // cannot be unified without changing `~>`'s observable behavior (which
    // must stay byte-identical). See the Phase 3.c note in
    // docs/error-system-research-brief.md (Phase 3 section).
    fn parseErrorPipeHandler(self: *Parser, chain: *const ast.Expr) !*const ast.Expr {
        const start = chain.getMeta().span;

        // ~> { pattern -> body, ... } (inline block handler)
        if (self.check(.left_brace)) {
            _ = self.advance();
            self.skipNewlines();

            var clauses: std.ArrayList(ast.CaseClause) = .empty;
            while (!self.check(.right_brace) and !self.check(.eof)) {
                self.skipNewlines();
                if (self.check(.right_brace)) break;

                const clause = try self.parseCaseClause();
                try clauses.append(self.allocator, clause);
                self.skipNewlines();
            }

            self.skipNewlines();
            _ = try self.expect(.right_brace);

            return self.create(ast.Expr, .{
                .error_pipe = .{
                    .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                    .chain = chain,
                    .handler = .{ .block = try clauses.toOwnedSlice(self.allocator) },
                },
            });
        }

        // ~> handler_function() (function call handler)
        const func = try self.parseCallExpr();
        return self.create(ast.Expr, .{
            .error_pipe = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, func.getMeta().span) },
                .chain = chain,
                .handler = .{ .function = func },
            },
        });
    }

    fn parseRangeExpr(self: *Parser) !*const ast.Expr {
        const left = try self.parseAddExpr();

        if (!self.check(.dot_dot)) return left;
        _ = self.advance();

        const end = try self.parseAddExpr();

        var step: ?*const ast.Expr = null;
        if (self.check(.colon)) {
            _ = self.advance();
            step = try self.parseAddExpr();
        }

        return self.create(ast.Expr, .{
            .range = .{
                .meta = .{ .span = ast.SourceSpan.merge(left.getMeta().span, self.previousSpan()) },
                .start = left,
                .end = end,
                .step = step,
            },
        });
    }

    fn parseAddExpr(self: *Parser) !*const ast.Expr {
        var left = try self.parseMulExpr();

        while (true) {
            const op: ?ast.BinaryOp.Op = switch (self.peek()) {
                .plus => .add,
                .minus => .sub,
                .diamond => .concat,
                else => null,
            };

            if (op) |o| {
                _ = self.advance();
                const right = try self.parseMulExpr();
                left = try self.create(ast.Expr, .{
                    .binary_op = .{
                        .meta = .{ .span = ast.SourceSpan.merge(left.getMeta().span, right.getMeta().span) },
                        .op = o,
                        .lhs = left,
                        .rhs = right,
                    },
                });
            } else break;
        }

        return left;
    }

    fn parseMulExpr(self: *Parser) !*const ast.Expr {
        var left = try self.parseUnaryExpr();

        while (true) {
            const op: ?ast.BinaryOp.Op = switch (self.peek()) {
                .star => .mul,
                .slash => .div,
                .keyword_rem => .rem_op,
                else => null,
            };

            if (op) |o| {
                _ = self.advance();
                const right = try self.parseUnaryExpr();
                left = try self.create(ast.Expr, .{
                    .binary_op = .{
                        .meta = .{ .span = ast.SourceSpan.merge(left.getMeta().span, right.getMeta().span) },
                        .op = o,
                        .lhs = left,
                        .rhs = right,
                    },
                });
            } else break;
        }

        return left;
    }

    fn parseUnaryExpr(self: *Parser) !*const ast.Expr {
        if (self.check(.minus)) {
            const start = self.currentSpan();
            _ = self.advance();
            const operand = try self.parsePostfixExpr();
            return self.create(ast.Expr, .{
                .unary_op = .{
                    .meta = .{ .span = ast.SourceSpan.merge(start, operand.getMeta().span) },
                    .op = .negate,
                    .operand = operand,
                },
            });
        }
        if (self.check(.keyword_not)) {
            const start = self.currentSpan();
            _ = self.advance();
            const operand = try self.parsePostfixExpr();
            return self.create(ast.Expr, .{
                .unary_op = .{
                    .meta = .{ .span = ast.SourceSpan.merge(start, operand.getMeta().span) },
                    .op = .not_op,
                    .operand = operand,
                },
            });
        }
        return self.parsePostfixExpr();
    }

    fn parsePostfixExpr(self: *Parser) !*const ast.Expr {
        var expr = try self.parseCallExpr();

        // Type annotation: expr :: Type (e.g., 42 :: i32)
        if (self.check(.double_colon)) {
            _ = self.advance();
            const type_expr = try self.parseTypeExpr();
            expr = try self.create(ast.Expr, .{
                .type_annotated = .{
                    .meta = .{ .span = ast.SourceSpan.merge(expr.getMeta().span, self.previousSpan()) },
                    .expr = expr,
                    .type_expr = type_expr,
                },
            });
        }

        return expr;
    }

    /// Lookahead disambiguator for parametric tagged-union variant
    /// construction in expression position. Returns the constructed
    /// `struct_ref` (parts = `[base, variant]`, type_args attached)
    /// when the next tokens are `(<TypeExpr,...>).TypeIdent`, otherwise
    /// returns null and leaves the lexer untouched. The disambiguator
    /// requires `receiver` to be a single-segment `struct_ref` — that
    /// matches the surface forms `Option(i64).Some(...)` and
    /// `Option(i64).None`. Multi-segment struct refs like `IO.Mode`
    /// never trigger the lookahead (they cannot be parametric
    /// receivers under Phase 1.1.5).
    fn tryParseInstantiatedVariantConstructor(
        self: *Parser,
        receiver: *const ast.Expr,
    ) !?*const ast.Expr {
        if (receiver.* != .struct_ref) return null;
        // The base may be a DOTTED union name (`Stream.UnfoldStep(e, a).Continue`,
        // the lib namespacing convention) — any number of leading components is
        // a valid union qualifier; the trailing component after the type-args
        // is the variant.
        if (receiver.struct_ref.name.parts.len < 1) return null;
        if (receiver.struct_ref.type_args.len != 0) return null;
        if (!self.check(.left_paren)) return null;

        // Syntactic lookahead: walk tokens to confirm the `(...)` is
        // followed by `.TypeIdent`. We balance nested parens so type
        // expressions like `Option(i64)` inside `Option(Option(i64))`
        // don't trip up the scan. Lookahead does NOT consume any
        // committed tokens — it's pure peek-on-saved-state.
        const saved = self.saveLexerState();
        _ = self.advance(); // consume `(`
        var depth: u32 = 1;
        while (depth > 0) {
            if (self.check(.eof)) {
                self.restoreLexerState(saved);
                return null;
            }
            if (self.check(.left_paren)) depth += 1;
            if (self.check(.right_paren)) depth -= 1;
            _ = self.advance();
        }
        // depth == 0; we've consumed the matching `)`. Next must be
        // `.TypeIdent` for this to be a variant constructor.
        if (!self.check(.dot)) {
            self.restoreLexerState(saved);
            return null;
        }
        _ = self.advance(); // consume `.`
        if (!self.check(.type_identifier)) {
            self.restoreLexerState(saved);
            return null;
        }

        // Confirmed: this is `BaseTypeIdent ( TypeArgs ) . VariantTypeIdent`.
        // Roll back and do the real parse — `parseTypeExpr` for each arg.
        self.restoreLexerState(saved);
        _ = self.advance(); // consume `(`
        self.skipNewlines();
        var type_args: std.ArrayList(*const ast.TypeExpr) = .empty;
        while (!self.check(.right_paren) and !self.check(.eof)) {
            try type_args.append(self.allocator, try self.parseTypeExpr());
            if (!self.match(.comma)) break;
            self.skipNewlines();
        }
        _ = try self.expect(.right_paren);
        _ = try self.expect(.dot);
        const variant_tok = try self.expect(.type_identifier);
        const variant_name = try self.internToken(variant_tok);

        const base_parts = receiver.struct_ref.name.parts;
        const combined_parts = try self.allocator.alloc(ast.StringId, base_parts.len + 1);
        @memcpy(combined_parts[0..base_parts.len], base_parts);
        combined_parts[base_parts.len] = variant_name;
        const combined_span = ast.SourceSpan.merge(
            receiver.struct_ref.meta.span,
            ast.SourceSpan.from(variant_tok.loc),
        );

        return try self.create(ast.Expr, .{
            .struct_ref = .{
                .meta = .{ .span = combined_span },
                .name = .{ .parts = combined_parts, .span = combined_span },
                .type_args = try type_args.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseCallExpr(self: *Parser) !*const ast.Expr {
        var expr = try self.parsePrimaryExpr();

        while (true) {
            if (self.check(.left_paren)) {
                // Parametric tagged-union variant construction:
                // `Option(i64).Some(42)` and `Option(i64).None`. When
                // `expr` is a bare single-segment `struct_ref` and the
                // tokens after the matching `)` are `. TypeIdent`, the
                // `(...)` is a type-argument list, not a call argument
                // list. Pivot into `parseInstantiatedVariantConstructor`
                // which produces a `struct_ref` carrying both the
                // qualified variant name (`[Option, Some]`) and the
                // type-args slice. Falls through to the regular call
                // handler otherwise.
                if (try self.tryParseInstantiatedVariantConstructor(expr)) |constructed| {
                    expr = constructed;
                    continue;
                }
                _ = self.advance();
                var args: std.ArrayList(*const ast.Expr) = .empty;

                while (!self.check(.right_paren) and !self.check(.eof)) {
                    const arg = try self.parseExpr();
                    try args.append(self.allocator, arg);
                    if (!self.match(.comma)) break;
                }

                const end_span = if (self.check(.right_paren)) blk: {
                    const end_tok = self.advance();
                    break :blk ast.SourceSpan.from(end_tok.loc);
                } else blk: {
                    if (self.check(.left_brace)) {
                        try self.addRichError(
                            "I was expecting `)` before this block",
                            self.currentSpan(),
                            "block starts here, but the call argument list is still open",
                            "add `)` before `{` to close the call argument list",
                        );
                        break :blk self.previousSpan();
                    }
                    const end_tok = try self.expect(.right_paren);
                    break :blk ast.SourceSpan.from(end_tok.loc);
                };

                // Trailing block: func(args) { body } → body becomes last argument
                // Disabled in guard expressions where { starts the function body.
                if (self.check(.left_brace) and !self.disable_trailing_block) {
                    const block_expr = try self.parseBlockExpr();
                    try args.append(self.allocator, block_expr);
                }

                expr = try self.create(ast.Expr, .{
                    .call = .{
                        .meta = .{ .span = ast.SourceSpan.merge(expr.getMeta().span, end_span) },
                        .callee = expr,
                        .args = try args.toOwnedSlice(self.allocator),
                    },
                });
            } else if (self.check(.dot)) {
                _ = self.advance();
                // Accept lowercase identifiers, capitalized struct names, and
                // integer tuple-slot fields (e.g., :zig.IO.println, map.field,
                // tuple.0).
                const field_tok = if (self.check(.identifier))
                    self.advance()
                else if (self.check(.type_identifier))
                    self.advance()
                else if (self.check(.int_literal))
                    self.advance()
                else
                    try self.expect(.identifier); // error if neither
                const field_name = try self.internToken(field_tok);

                expr = try self.create(ast.Expr, .{
                    .field_access = .{
                        .meta = .{ .span = ast.SourceSpan.merge(expr.getMeta().span, ast.SourceSpan.from(field_tok.loc)) },
                        .object = expr,
                        .field = field_name,
                    },
                });
            } else if (self.check(.left_brace) and !self.disable_trailing_block and calleeAcceptsBareTrailingBlock(expr)) {
                // Paren-less trailing block: `name { body }` desugars to a
                // single-argument call `name({ body })`. This is the general
                // block-passing form (Ruby/Elixir style) that lets a macro
                // take a block as its sole argument without an empty `()` — it
                // is what makes Zest's `assert_no_leaks { ... }` first-class
                // block primitive read naturally, but it is entirely
                // name-agnostic: ANY bare
                // identifier or field-access callee in expression position
                // accepts it. Restricted to identifier-like callees so a
                // value followed by a block on the next line (e.g. a struct
                // body) is never silently swallowed, and disabled in guard /
                // `if`-condition contexts via `disable_trailing_block` exactly
                // like the parenthesized trailing block above.
                const block_expr = try self.parseBlockExpr();
                var block_args: std.ArrayList(*const ast.Expr) = .empty;
                try block_args.append(self.allocator, block_expr);
                expr = try self.create(ast.Expr, .{
                    .call = .{
                        .meta = .{ .span = ast.SourceSpan.merge(expr.getMeta().span, block_expr.getMeta().span) },
                        .callee = expr,
                        .args = try block_args.toOwnedSlice(self.allocator),
                    },
                });
            } else break;
        }

        return expr;
    }

    /// Whether `callee` is an identifier-like expression that may take a
    /// paren-less trailing block (`name { body }`). Only a bare local
    /// identifier reference or a field-access / struct-ref chain qualifies —
    /// never a literal, call result, or other value — so a non-callee value
    /// that happens to be followed by `{` is never misread as a block call.
    fn calleeAcceptsBareTrailingBlock(callee: *const ast.Expr) bool {
        return switch (callee.*) {
            .var_ref, .field_access, .struct_ref => true,
            else => false,
        };
    }

    fn parsePrimaryExpr(self: *Parser) !*const ast.Expr {
        switch (self.peek()) {
            .int_literal => return self.parseIntLiteral(),
            .char_literal => return self.parseCharLiteral(),
            .float_literal => return self.parseFloatLiteral(),
            .string_literal => return self.parseStringLiteral(),
            .string_literal_start => return self.parseStringInterpolation(),
            .atom_literal => return self.parseAtomLiteral(),
            .keyword_true, .keyword_false => return self.parseBoolLiteral(),
            .keyword_nil => return self.parseNilLiteral(),
            .identifier => {
                // `quote`, `unquote`, and `unquote_splicing` are contextual
                // keywords: recognised by literal identifier text plus a
                // lookahead check on the immediately-following token. Only
                // the special-form shapes (`quote {`, `unquote (`,
                // `unquote_splicing (`) trigger dispatch.
                if (self.current.isQuoteIdent(self.source) and self.peekNext() == .left_brace) {
                    return self.parseQuoteExpr();
                }
                if (self.current.isUnquoteIdent(self.source) and self.peekNext() == .left_paren) {
                    return self.parseUnquoteExpr();
                }
                if (self.current.isUnquoteSplicingIdent(self.source) and self.peekNext() == .left_paren) {
                    return self.parseUnquoteSplicingExpr();
                }
                // `raise` is a contextual keyword (Phase 1.4). It triggers
                // the Error-aware raise form only when it leads an
                // expression — i.e. the next token can begin a value. A
                // bare `raise` not followed by a value token (or followed
                // by `.`, making it `raise.field`) keeps its identifier
                // reading so `Kernel.raise/1` and any local named `raise`
                // are unaffected.
                if (self.current.isRaiseIdent(self.source) and tokenStartsRaiseValue(self.peekNext())) {
                    return self.parseRaiseExpr();
                }
                // `try` is a contextual keyword (Phase 3.a). It opens a
                // recoverable-error handler scope only in the
                // `try { … } rescue { … }` shape — i.e. when immediately
                // followed by a `{` block. A bare `try` not followed by `{`
                // (or `try.field`, `try(…)`) keeps its identifier reading so
                // `try_parse`-style names and any local named `try` are
                // unaffected.
                if (self.current.isTryIdent(self.source) and self.peekNext() == .left_brace) {
                    return self.parseTryRescueExpr();
                }
                // `with` is a contextual keyword (Phase 3.c). It opens an
                // Elixir-style multi-step Result composition only when it
                // leads a `with <pattern> <- …` form — confirmed by the
                // next token being able to begin a step pattern. A bare
                // `with` used as a value (`with.x`, `with(…)`, `with + 1`,
                // a local named `with`) keeps its identifier reading
                // because those next tokens cannot start a pattern.
                if (self.current.isWithIdent(self.source) and tokenStartsWithPattern(self.peekNext())) {
                    return self.parseWithExpr();
                }
                return self.parseVarRef();
            },
            .type_identifier => return self.parseStructRefExpr(),
            .left_paren => return self.parseParenExpr(),
            .left_brace => return self.parseTupleExpr(),
            .left_bracket => return self.parseListExpr(),
            .percent_brace => return self.parseMapExpr(),
            .percent => return self.parseStructExpr(),
            .left_angle_angle => return self.parseBinaryExpr(),
            .keyword_if => return self.parseIfExpr(),
            .keyword_case => {
                if (self.peekNext() == .left_paren) return self.parseVarRef();
                return self.parseCaseExpr();
            },
            .keyword_cond => return self.parseCondExpr(),
            .keyword_receive => return self.parseReceiveExpr(),
            .keyword_for => return self.parseForExpr(),
            .keyword_panic => return self.parsePanicExpr(),
            .keyword_fn => return self.parseAnonymousFunctionExpr(),
            .at_sign => return self.parseAtSignExpr(),
            .ampersand => return self.parseFunctionRefExpr(),
            .sigil_prefix => return self.parseSigilExpr(),
            .double_ampersand => {
                try self.addRichError(
                    "Zap uses `and` for logical AND, not `&&`",
                    self.currentSpan(),
                    "this operator is from C/JavaScript",
                    "replace `&&` with `and`",
                );
                return error.ParseError;
            },
            .double_pipe => {
                try self.addRichError(
                    "Zap uses `or` for logical OR, not `||`",
                    self.currentSpan(),
                    "this operator is from C/JavaScript",
                    "replace `||` with `or`",
                );
                return error.ParseError;
            },
            .plus_plus => {
                try self.addRichError(
                    "Zap uses `<>` for concatenation, not `++`",
                    self.currentSpan(),
                    "this operator is from Elixir/Haskell",
                    "use `<>` for string concatenation",
                );
                return error.ParseError;
            },
            else => {
                try self.addRichErrorFmt(
                    "I was not expecting {s} here",
                    .{
                        tokenHumanName(self.current.tag),
                    },
                    self.currentSpan(),
                    "not a valid expression",
                    "expressions start with a value (number, string, variable), an operator, or a keyword like `if` or `case`",
                );
                return error.ParseError;
            },
        }
    }

    fn parseFunctionRefExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.ampersand);

        var struct_name: ?ast.StructName = null;
        var function_name: ast.StringId = undefined;

        if (self.check(.type_identifier)) {
            struct_name = try self.parseStructName();
            _ = try self.expect(.dot);
            const function_tok = try self.expect(.identifier);
            function_name = try self.internToken(function_tok);
        } else {
            const function_tok = try self.expect(.identifier);
            function_name = try self.internToken(function_tok);
        }

        _ = try self.expect(.slash);
        const arity_tok = try self.expect(.int_literal);
        const arity = try self.parseFunctionArityLiteral(arity_tok, "function reference");

        return self.create(ast.Expr, .{
            .function_ref = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, ast.SourceSpan.from(arity_tok.loc)) },
                .struct_name = struct_name,
                .function = function_name,
                .arity = arity,
            },
        });
    }

    fn parseFunctionArityLiteral(self: *Parser, arity_tok: Token, context: []const u8) !u32 {
        const arity_text = arity_tok.slice(self.source);
        return std.fmt.parseInt(u32, arity_text, 10) catch {
            try self.addRichErrorFmt(
                "Invalid function arity `{s}` in {s}",
                .{ arity_text, context },
                ast.SourceSpan.from(arity_tok.loc),
                "arity must fit in an unsigned 32-bit integer",
                "use a decimal value from 0 through 4294967295",
            );
            return error.ParseError;
        };
    }

    fn parseAnonymousFunctionExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_fn);

        const synthesized_name = try std.fmt.allocPrint(self.allocator, ast.anonymous_function_name_prefix ++ "{d}", .{self.anon_function_counter});
        self.anon_function_counter += 1;
        const name = try self.interner.intern(synthesized_name);

        const clause = try self.parseFunctionClause(start);
        const decl = try self.create(ast.FunctionDecl, .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .name = name,
            .clauses = try self.allocator.dupe(ast.FunctionClause, &[_]ast.FunctionClause{clause}),
            .visibility = .private,
        });

        return try self.create(ast.Expr, .{
            .anonymous_function = .{
                .meta = .{ .span = decl.meta.span },
                .decl = decl,
            },
        });
    }

    // ============================================================
    // Literal parsing
    // ============================================================

    /// Emit a rich "out-of-range integer literal" diagnostic for `text` at
    /// `span` and return `error.ParseError`. Used by every integer-literal
    /// parse site (expression, pattern, negated pattern, binary size, literal
    /// type) so an unrepresentable literal becomes a clear in-band compile
    /// error at the literal's source span instead of silently folding to `0`
    /// — a silent miscompile (an all-ones `u64` mask or `i64`-MIN would
    /// otherwise become `0` with no diagnostic). Mirrors the overflow policy
    /// in `docs/literal-context-adoption.md`.
    fn integerLiteralOutOfRange(self: *Parser, text: []const u8, span: ast.SourceSpan) anyerror {
        try self.addRichErrorFmt(
            "the integer literal `{s}` is out of range",
            .{text},
            span,
            "does not fit in a 64-bit integer",
            "integer literals must fit in the range -9223372036854775808..9223372036854775807 (i64)",
        );
        return error.ParseError;
    }

    /// Parse a (possibly negated) integer literal `text` as `i64`, base 0
    /// (so `0x`/`0o`/`0b` prefixes are honored). On overflow/parse failure
    /// emit `integerLiteralOutOfRange` and return `error.ParseError` rather
    /// than folding to `0`. `text` must already have underscores stripped.
    fn parseI64Literal(self: *Parser, text: []const u8, span: ast.SourceSpan) anyerror!i64 {
        return std.fmt.parseInt(i64, text, 0) catch return self.integerLiteralOutOfRange(text, span);
    }

    fn parseIntLiteral(self: *Parser) !*const ast.Expr {
        const tok = self.advance();
        const span = ast.SourceSpan.from(tok.loc);
        const text = try self.stripNumericUnderscores(tok.slice(self.source));
        const value = try self.parseI64Literal(text, span);
        return self.create(ast.Expr, .{
            .int_literal = .{ .meta = .{ .span = span }, .value = value },
        });
    }

    fn parseCharLiteral(self: *Parser) !*const ast.Expr {
        const tok = self.advance();
        const text = tok.slice(self.source); // e.g. "?A", "?\\n", "?\\x1b"
        const value: i64 = if (text.len >= 3 and text[1] == '\\') blk: {
            // Escape sequence
            break :blk switch (text[2]) {
                'n' => 10,
                't' => 9,
                'r' => 13,
                's' => 32,
                '\\' => 92,
                '0' => 0,
                'a' => 7,
                'e' => 27,
                'x', 'X' => if (text.len > 3)
                    try self.parseI64Literal(text[3..], ast.SourceSpan.from(tok.loc))
                else
                    0,
                else => text[2],
            };
        } else if (text.len >= 2) blk: {
            break :blk @intCast(text[1]);
        } else blk: {
            break :blk 0;
        };
        return self.create(ast.Expr, .{
            .int_literal = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) }, .value = value },
        });
    }

    /// Emit a rich "could not parse float literal" diagnostic for `text` at
    /// `span` and return `error.ParseError`. Replaces a silent fold to `0.0`
    /// (the same wrong-default antipattern as integer overflow): an
    /// unparseable float literal must surface a clear in-band compile error
    /// at its source span, never compile silently to zero.
    fn parseF64Literal(self: *Parser, text: []const u8, span: ast.SourceSpan) anyerror!f64 {
        return std.fmt.parseFloat(f64, text) catch {
            try self.addRichErrorFmt(
                "the float literal `{s}` is not a valid number",
                .{text},
                span,
                "not a valid floating-point value",
                "float literals look like `3.14`, `1.0e10`, or `0.5`",
            );
            return error.ParseError;
        };
    }

    fn parseFloatLiteral(self: *Parser) !*const ast.Expr {
        const tok = self.advance();
        const span = ast.SourceSpan.from(tok.loc);
        const text = try self.stripNumericUnderscores(tok.slice(self.source));
        const value = try self.parseF64Literal(text, span);
        return self.create(ast.Expr, .{
            .float_literal = .{ .meta = .{ .span = span }, .value = value },
        });
    }

    /// Normalize a raw string-literal token slice (including its
    /// surrounding quotes) into its runtime value: strip the quote/heredoc
    /// envelope, apply heredoc indentation stripping, then process escape
    /// sequences. This is the single source of truth for string-literal
    /// value normalization and MUST be used by every string-literal site —
    /// expression, pattern, binary-segment prefix, and literal type — so a
    /// `"a\nb"` source token produces the identical 3-byte value in all
    /// positions (otherwise an escaped string pattern can never match the
    /// equally-escaped expression value: audit finding parser-2--01 / FE-02).
    fn normalizeStringLiteralRaw(self: *Parser, raw: []const u8) ![]const u8 {
        // Heredoc: """content""" — strip 3 quotes each side, then strip indentation
        const is_heredoc = raw.len >= 6 and raw[0] == '"' and raw[1] == '"' and raw[2] == '"';
        const stripped = if (is_heredoc)
            stripHeredocIndent(raw[3 .. raw.len - 3])
        else if (raw.len >= 2)
            raw[1 .. raw.len - 1]
        else
            raw;

        return try self.unescapeString(stripped);
    }

    fn parseStringLiteral(self: *Parser) !*const ast.Expr {
        const tok = self.advance();
        const value = try self.normalizeStringLiteralRaw(tok.slice(self.source));
        return self.create(ast.Expr, .{
            .string_literal = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) }, .value = try self.interner.intern(value) },
        });
    }

    /// Strip indentation from heredoc content.
    /// The indentation of the closing line (last line) determines strip amount.
    fn stripHeredocIndent(content: []const u8) []const u8 {
        if (content.len == 0) return content;

        // Skip leading newline (content starts after opening """ line)
        var start: usize = 0;
        if (content[0] == '\n') start = 1;

        // Find the last line — its leading whitespace is the indent to strip
        var indent: usize = 0;
        var last_line_start: usize = start;
        for (content[start..], start..) |ch, i| {
            if (ch == '\n') last_line_start = i + 1;
        }
        // Count whitespace on the last line
        var i = last_line_start;
        while (i < content.len and (content[i] == ' ' or content[i] == '\t')) : (i += 1) {
            indent += 1;
        }

        // If last line is only whitespace, strip it and use its indent
        const end = if (last_line_start > start and i >= content.len)
            last_line_start - 1 // remove trailing newline before closing indent line
        else
            content.len;

        // Return content between start and end (indent stripping of individual
        // lines would require allocation — for now we trim the envelope)
        if (start >= end or indent == 0) {
            if (start >= content.len) return "";
            return if (end <= content.len) content[start..end] else content[start..];
        }
        // Can't allocate in a pure function, so return trimmed without per-line strip
        if (start >= content.len) return "";
        return content[start..end];
    }

    fn parseStringInterpolation(self: *Parser) !*const ast.Expr {
        const start_tok = self.advance(); // consume string_literal_start
        var parts: std.ArrayList(ast.StringPart) = .empty;

        // Add the literal prefix (strip opening quote, unescape)
        const prefix_raw = start_tok.slice(self.source);
        const is_atom_interpolation = std.mem.startsWith(u8, prefix_raw, ":\"");
        const prefix_stripped = if (is_atom_interpolation)
            prefix_raw[2..]
        else if (prefix_raw.len > 0 and prefix_raw[0] == '"')
            prefix_raw[1..]
        else
            prefix_raw;
        const prefix = try self.unescapeString(prefix_stripped);
        if (prefix.len > 0) {
            try parts.append(self.allocator, .{ .literal = try self.interner.intern(prefix) });
        }

        // Parse first interpolation expression
        const first_expr = try self.parseExpr();
        try parts.append(self.allocator, .{ .expr = first_expr });

        // Continue: string_literal_part (more interpolations) or string_literal_end
        while (true) {
            switch (self.peek()) {
                .string_literal_part => {
                    const part_tok = self.advance();
                    const part_raw = try self.unescapeString(part_tok.slice(self.source));
                    if (part_raw.len > 0) {
                        try parts.append(self.allocator, .{ .literal = try self.interner.intern(part_raw) });
                    }
                    const expr = try self.parseExpr();
                    try parts.append(self.allocator, .{ .expr = expr });
                },
                .string_literal_end => {
                    const end_tok = self.advance();
                    const end_raw = end_tok.slice(self.source);
                    // Strip closing quote, unescape
                    const suffix_stripped = if (end_raw.len > 0 and end_raw[end_raw.len - 1] == '"') end_raw[0 .. end_raw.len - 1] else end_raw;
                    const suffix = try self.unescapeString(suffix_stripped);
                    if (suffix.len > 0) {
                        try parts.append(self.allocator, .{ .literal = try self.interner.intern(suffix) });
                    }
                    break;
                },
                else => {
                    try self.addRichError(
                        "unterminated string interpolation",
                        self.currentSpan(),
                        "expected continuation or end of interpolated string",
                        "close the interpolation with }",
                    );
                    return error.ParseError;
                },
            }
        }

        return self.create(ast.Expr, .{
            .string_interpolation = .{
                .meta = .{ .span = ast.SourceSpan.from(start_tok.loc) },
                .parts = try parts.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseAtomLiteral(self: *Parser) !*const ast.Expr {
        const tok = self.advance();
        const value = try self.parseAtomTokenValue(tok);
        return self.create(ast.Expr, .{
            .atom_literal = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) }, .value = try self.interner.intern(value) },
        });
    }

    fn parseAtomTokenValue(self: *Parser, tok: Token) ![]const u8 {
        const raw = tok.slice(self.source);
        if (raw.len >= 3 and std.mem.startsWith(u8, raw, ":\"") and raw[raw.len - 1] == '"') {
            return try self.unescapeString(raw[2 .. raw.len - 1]);
        }
        return if (raw.len > 0 and raw[0] == ':') raw[1..] else raw;
    }

    fn parseBoolLiteral(self: *Parser) !*const ast.Expr {
        const tok = self.advance();
        return self.create(ast.Expr, .{
            .bool_literal = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) }, .value = tok.tag == .keyword_true },
        });
    }

    fn parseNilLiteral(self: *Parser) !*const ast.Expr {
        const tok = self.advance();
        return self.create(ast.Expr, .{
            .nil_literal = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) } },
        });
    }

    fn parseVarRef(self: *Parser) !*const ast.Expr {
        const tok = self.advance();
        return self.create(ast.Expr, .{
            .var_ref = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) }, .name = try self.internToken(tok) },
        });
    }

    fn parseForExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_for);

        // Loop variable accepts the full Pattern grammar — bare identifier,
        // tuple destructure (`{k, v}`), tagged tuple (`{:ok, n}`), cons
        // (`[head | tail]`), wildcards, etc. — using the same parsePattern
        // entry point that case arms and function params call.
        const var_pattern = try self.parsePattern();

        // Optional `:: Type` annotation, mirroring function-param syntax.
        // The annotation flows through the desugared helper's clause param
        // and is resolved by the type checker via the standard
        // resolveTypeExpr path.
        var var_type_annotation: ?*const ast.TypeExpr = null;
        if (self.match(.double_colon)) {
            var_type_annotation = try self.parseTypeExpr();
        }

        _ = try self.expect(.back_arrow); // <-
        const iterable = blk: {
            const saved = self.disable_trailing_block;
            self.disable_trailing_block = true;
            defer self.disable_trailing_block = saved;
            break :blk try self.parseExpr();
        };

        // Optional filter: for x <- list, x > 0 { ... }
        var filter: ?*const ast.Expr = null;
        if (self.match(.comma)) {
            const saved = self.disable_trailing_block;
            self.disable_trailing_block = true;
            defer self.disable_trailing_block = saved;
            filter = try self.parseExpr();
        }

        self.skipNewlines();
        _ = try self.expect(.left_brace);
        self.skipNewlines();
        const body = try self.parseExpr();
        self.skipNewlines();
        _ = try self.expect(.right_brace);

        return self.create(ast.Expr, .{
            .for_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .var_pattern = var_pattern,
                .var_type_annotation = var_type_annotation,
                .iterable = iterable,
                .filter = filter,
                .body = body,
            },
        });
    }

    fn parseStructRefExpr(self: *Parser) !*const ast.Expr {
        const name = try self.parseStructName();
        return self.create(ast.Expr, .{
            .struct_ref = .{ .meta = .{ .span = name.span }, .name = name },
        });
    }

    /// Parse a block expression: { stmt; stmt; ... expr }
    /// The block's value is the last expression.
    fn parseBlockExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.left_brace);
        self.skipNewlines();

        var stmts: std.ArrayList(ast.Stmt) = .empty;
        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace)) break;
            const stmt = try self.parseStmt();
            try stmts.append(self.allocator, stmt);
            self.skipNewlines();
        }

        _ = try self.expect(.right_brace);

        return self.create(ast.Expr, .{
            .block = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .stmts = try stmts.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseParenExpr(self: *Parser) !*const ast.Expr {
        _ = try self.expect(.left_paren);
        const expr = try self.parseExpr();
        _ = try self.expect(.right_paren);
        return expr;
    }

    fn parseTupleExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.left_brace);

        var elements: std.ArrayList(*const ast.Expr) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            const elem = try self.parseExpr();
            try elements.append(self.allocator, elem);
            if (!self.match(.comma)) break;
        }

        _ = try self.expect(.right_brace);

        return self.create(ast.Expr, .{
            .tuple = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .elements = try elements.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseListExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.left_bracket);

        var elements: std.ArrayList(*const ast.Expr) = .empty;

        while (!self.check(.right_bracket) and !self.check(.eof)) {
            // Keyword list sugar: [key: value, ...] → [{:key, value}, ...]
            if (self.check(.identifier)) {
                const saved = self.saveLexerState();
                const key_tok = self.advance();
                if (self.check(.colon)) {
                    _ = self.advance(); // consume colon
                    const key_name = try self.internToken(key_tok);
                    const value = try self.parseExpr();
                    // Desugar to {:key, value} tuple
                    const atom_key = try self.create(ast.Expr, .{
                        .atom_literal = .{ .meta = .{ .span = ast.SourceSpan.from(key_tok.loc) }, .value = key_name },
                    });
                    const tuple = try self.create(ast.Expr, .{
                        .tuple = .{
                            .meta = .{ .span = ast.SourceSpan.merge(ast.SourceSpan.from(key_tok.loc), self.previousSpan()) },
                            .elements = try self.allocator.dupe(*const ast.Expr, &.{ atom_key, value }),
                        },
                    });
                    try elements.append(self.allocator, tuple);
                    if (!self.match(.comma)) break;
                    continue;
                } else {
                    self.restoreLexerState(saved);
                }
            }
            const elem = try self.parseExpr();
            try elements.append(self.allocator, elem);
            // List cons expression: [head | tail]
            if (self.check(.pipe)) {
                _ = self.advance(); // consume |
                const tail = try self.parseExpr();
                _ = try self.expect(.right_bracket);
                // Build nested cons: for [a, b | tail], create cons(a, cons(b, tail))
                var result: *const ast.Expr = tail;
                var i = elements.items.len;
                while (i > 0) {
                    i -= 1;
                    result = try self.create(ast.Expr, .{
                        .list_cons_expr = .{
                            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                            .head = elements.items[i],
                            .tail = result,
                        },
                    });
                }
                return result;
            }
            if (!self.match(.comma)) break;
        }

        _ = try self.expect(.right_bracket);

        return self.create(ast.Expr, .{
            .list = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .elements = try elements.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseMapExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.percent_brace);

        // Support multiline: %{\n  field: val,\n  ...\n}
        self.skipNewlines();

        // Check for map update: %{expr | key: value, ...}
        var update_source: ?*const ast.Expr = null;
        if (self.check(.identifier)) {
            const saved = self.saveLexerState();
            const id_tok = self.advance();
            if (self.check(.pipe)) {
                // This is %{var | ...} — map update syntax
                _ = self.advance(); // consume |
                update_source = try self.create(ast.Expr, .{
                    .var_ref = .{ .meta = .{ .span = ast.SourceSpan.from(id_tok.loc) }, .name = try self.internToken(id_tok) },
                });
            } else {
                self.restoreLexerState(saved);
            }
        }

        // Parse key:value fields — could be map (key -> value) or struct (name: value)
        // Detect struct fields (identifier followed by colon) vs map fields (expr followed by arrow)
        var struct_fields: std.ArrayList(ast.StructField) = .empty;
        var map_fields: std.ArrayList(ast.MapField) = .empty;
        var is_struct = false;
        var is_map = false;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace)) break;

            // Detect if this is `identifier:` (struct field) or expr -> (map)
            if (!is_map and self.checkStructFieldName()) {
                // Speculatively check for identifier : value (struct field syntax)
                const saved_lexer = self.lexer;
                const saved_current = self.current;
                const saved_previous = self.previous;
                const field_tok = self.advance();
                if (self.check(.colon)) {
                    // This is struct field syntax: name: value
                    _ = self.advance(); // consume colon
                    is_struct = true;
                    const field_name = try self.internToken(field_tok);
                    const value = try self.parseExpr();
                    try struct_fields.append(self.allocator, .{ .name = field_name, .value = value });
                    if (!self.match(.comma)) break;
                    self.skipNewlines();
                    continue;
                } else {
                    // Not struct syntax, restore and parse as map
                    self.lexer = saved_lexer;
                    self.current = saved_current;
                    self.previous = saved_previous;
                }
            }

            if (!is_struct) {
                is_map = true;
                const key = try self.parseExpr();
                _ = try self.expect(.arrow);
                const value = try self.parseExpr();
                try map_fields.append(self.allocator, .{ .key = key, .value = value });
                if (!self.match(.comma)) break;
                self.skipNewlines();
            } else {
                // Continuing struct fields
                const field_tok = try self.expectStructFieldName();
                const field_name = try self.internToken(field_tok);
                _ = try self.expect(.colon);
                const value = try self.parseExpr();
                try struct_fields.append(self.allocator, .{ .name = field_name, .value = value });
                if (!self.match(.comma)) break;
                self.skipNewlines();
            }
        }

        while (self.check(.newline)) {
            _ = self.advance();
        }
        _ = try self.expect(.right_brace);

        // Check for :: Type annotation (converts to struct expression)
        if (self.check(.double_colon)) {
            _ = self.advance(); // consume ::
            const type_name = try self.parseStructName();
            return self.create(ast.Expr, .{
                .struct_expr = .{
                    .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                    .struct_name = type_name,
                    .update_source = update_source,
                    .fields = try struct_fields.toOwnedSlice(self.allocator),
                },
            });
        }

        if (is_struct) {
            // Struct fields without :: Type — treat as map with atom keys.
            // %{name: "alice"} is shorthand for %{:name => "alice"}.
            for (struct_fields.items) |sf| {
                const key_atom = try self.create(ast.Expr, .{
                    .atom_literal = .{
                        .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                        .value = sf.name,
                    },
                });
                try map_fields.append(self.allocator, .{ .key = key_atom, .value = sf.value });
            }
            return self.create(ast.Expr, .{
                .map = .{
                    .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                    .update_source = update_source,
                    .fields = try map_fields.toOwnedSlice(self.allocator),
                },
            });
        }

        return self.create(ast.Expr, .{
            .map = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .update_source = update_source,
                .fields = try map_fields.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseStructExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.percent);

        const struct_name = try self.parseStructName();

        // Optional generic type arguments at the instantiation site:
        // `%Box(i64){value: 42}`. The `(` only takes this meaning
        // because we just consumed `%StructName`; any other expression
        // context would already have rejected the `%`. Each
        // type-argument slot accepts a full TypeExpr so nested generic
        // applications like `%Box(Option(i64)){...}` work.
        var type_args: std.ArrayList(*const ast.TypeExpr) = .empty;
        var type_args_parens_present = false;
        if (self.check(.left_paren)) {
            type_args_parens_present = true;
            _ = self.advance();
            self.skipNewlines();
            while (!self.check(.right_paren) and !self.check(.eof)) {
                try type_args.append(self.allocator, try self.parseTypeExpr());
                if (!self.match(.comma)) break;
                self.skipNewlines();
            }
            _ = try self.expect(.right_paren);
        }

        // Parametric tagged-union variant construction with `%` prefix:
        // `%Option(i64).Some(42)` / `%Option(i64).None`. After the
        // type-arg list, a `.TypeIdent` rather than `{` means the user
        // wrote a variant constructor, not a struct literal. Pivot to
        // building the same `struct_ref` (+ optional call) shape that
        // the unprefixed form produces, so one HIR variant matcher
        // handles both surfaces. The `%` doesn't change semantics here —
        // it's accepted for symmetry with concrete struct literal
        // syntax.
        if (self.check(.dot) and struct_name.parts.len == 1) {
            _ = self.advance(); // consume `.`
            const variant_tok = try self.expect(.type_identifier);
            const variant_name = try self.internToken(variant_tok);

            const base_part = struct_name.parts[0];
            const combined_parts = try self.allocator.alloc(ast.StringId, 2);
            combined_parts[0] = base_part;
            combined_parts[1] = variant_name;
            const combined_span = ast.SourceSpan.merge(
                start,
                ast.SourceSpan.from(variant_tok.loc),
            );

            const variant_ref = try self.create(ast.Expr, .{
                .struct_ref = .{
                    .meta = .{ .span = combined_span },
                    .name = .{ .parts = combined_parts, .span = combined_span },
                    .type_args = try type_args.toOwnedSlice(self.allocator),
                },
            });

            // Optional payload: `.Some(42)` parses a regular call
            // postfix on top of the bare variant ref. Nullary
            // variants like `.None` leave the bare struct_ref.
            if (self.check(.left_paren)) {
                _ = self.advance();
                var payload_args: std.ArrayList(*const ast.Expr) = .empty;
                while (!self.check(.right_paren) and !self.check(.eof)) {
                    const arg = try self.parseExpr();
                    try payload_args.append(self.allocator, arg);
                    if (!self.match(.comma)) break;
                }
                const end_tok = try self.expect(.right_paren);
                return try self.create(ast.Expr, .{
                    .call = .{
                        .meta = .{ .span = ast.SourceSpan.merge(start, ast.SourceSpan.from(end_tok.loc)) },
                        .callee = variant_ref,
                        .args = try payload_args.toOwnedSlice(self.allocator),
                    },
                });
            }
            return variant_ref;
        }

        _ = try self.expect(.left_brace);

        // Support multiline: %Name{\n  field: val,\n  ...\n}
        self.skipNewlines();

        // Check for struct update: %Name{expr | field: val, ...}
        var update_source: ?*const ast.Expr = null;
        if (self.check(.identifier)) {
            const saved = self.saveLexerState();
            const id_tok = self.advance();
            if (self.check(.pipe)) {
                _ = self.advance(); // consume |
                update_source = try self.create(ast.Expr, .{
                    .var_ref = .{ .meta = .{ .span = ast.SourceSpan.from(id_tok.loc) }, .name = try self.internToken(id_tok) },
                });
            } else {
                self.restoreLexerState(saved);
            }
        }

        var fields: std.ArrayList(ast.StructField) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace)) break;

            const field_tok = try self.expectStructFieldName();
            const field_name = try self.internToken(field_tok);
            _ = try self.expect(.colon);
            const value = try self.parseExpr();
            try fields.append(self.allocator, .{ .name = field_name, .value = value });
            if (!self.match(.comma)) break;
        }

        self.skipNewlines();
        _ = try self.expect(.right_brace);

        return self.create(ast.Expr, .{
            .struct_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .struct_name = struct_name,
                .type_args = try type_args.toOwnedSlice(self.allocator),
                .type_args_parens_present = type_args_parens_present,
                .update_source = update_source,
                .fields = try fields.toOwnedSlice(self.allocator),
            },
        });
    }

    // ============================================================
    // Control flow expressions
    // ============================================================

    fn parseIfExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_if);

        const condition = blk: {
            const saved = self.disable_trailing_block;
            self.disable_trailing_block = true;
            defer self.disable_trailing_block = saved;
            break :blk try self.parseExpr();
        };

        _ = try self.expect(.left_brace);
        self.skipNewlines();

        const then_block = try self.parseBlock();

        self.skipNewlines();
        _ = try self.expect(.right_brace);
        self.skipNewlines();

        var else_block: ?[]const ast.Stmt = null;
        if (self.match(.keyword_else)) {
            _ = try self.expect(.left_brace);
            self.skipNewlines();
            else_block = try self.parseBlock();
            self.skipNewlines();
            _ = try self.expect(.right_brace);
        }

        return self.create(ast.Expr, .{
            .if_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .condition = condition,
                .then_block = then_block,
                .else_block = else_block,
            },
        });
    }

    fn parseCaseExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_case);

        const scrutinee = blk: {
            const saved = self.disable_trailing_block;
            self.disable_trailing_block = true;
            defer self.disable_trailing_block = saved;
            break :blk try self.parseExpr();
        };

        _ = try self.expect(.left_brace);
        self.skipNewlines();

        var clauses: std.ArrayList(ast.CaseClause) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace)) break;

            const clause = try self.parseCaseClause();
            try clauses.append(self.allocator, clause);
            self.skipNewlines();
        }

        self.skipNewlines();
        _ = try self.expect(.right_brace);

        return self.create(ast.Expr, .{
            .case_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .scrutinee = scrutinee,
                .clauses = try clauses.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseCaseClause(self: *Parser) !ast.CaseClause {
        const start = self.currentSpan();

        const prev_case_arm = self.case_arm_pattern_context;
        self.case_arm_pattern_context = true;
        defer self.case_arm_pattern_context = prev_case_arm;
        const pattern = try self.parsePattern();

        var type_annotation: ?*const ast.TypeExpr = null;
        if (self.check(.double_colon)) {
            _ = self.advance();
            type_annotation = try self.parseTypeExpr();
        }

        var guard: ?*const ast.Expr = null;
        if (self.check(.keyword_if)) {
            _ = self.advance();
            guard = try self.parseGuardExpr();
        }

        _ = try self.expect(.arrow);

        const body = try self.parseArmBody();

        return .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .pattern = pattern,
            .type_annotation = type_annotation,
            .guard = guard,
            .body = body,
        };
    }

    /// Parse the body that follows a `->` arm arrow (case/cond/rescue/
    /// receive-after), handling the three forms uniformly:
    ///   1. Same-line expression:  `-> expr`
    ///   2. Same-line brace block:  `-> { stmt; stmt }`
    ///   3. Next-line block:        `->\n  { stmts }`
    /// A leading same-line `{` is otherwise a tuple/map literal (`{:ok, v}`),
    /// so `sameLineBraceBodyIsBlock` disambiguates a statement block from a
    /// container literal.
    fn parseArmBody(self: *Parser) ![]const ast.Stmt {
        if (self.check(.newline)) {
            // After newline: check if next non-newline token is { for braced block
            self.skipNewlines();
            if (self.check(.left_brace)) {
                _ = self.advance();
                self.skipNewlines();
                const block = try self.parseBlock();
                self.skipNewlines();
                _ = try self.expect(.right_brace);
                return block;
            }
            // Single expression on next line
            const expr = try self.parseExpr();
            const stmts = try self.allocator.alloc(ast.Stmt, 1);
            stmts[0] = .{ .expr = expr };
            return stmts;
        } else if (self.check(.left_brace) and self.sameLineBraceBodyIsBlock()) {
            // Same-line multi-statement block arm: `pattern -> { stmt; stmt }`.
            _ = self.advance();
            self.skipNewlines();
            const block = try self.parseBlock();
            self.skipNewlines();
            _ = try self.expect(.right_brace);
            return block;
        }
        // Same line: parse as a single expression (handles tuples like
        // {:ok, v} and maps like %{...}).
        const expr = try self.parseExpr();
        const stmts = try self.allocator.alloc(ast.Stmt, 1);
        stmts[0] = .{ .expr = expr };
        return stmts;
    }

    /// Lookahead from a same-line `{` in a case-arm body: decide whether the
    /// brace introduces a multi-statement block or a tuple literal.
    ///
    /// A statement block is recognised when, scanning at brace depth 1 (the
    /// arm's own `{`), we encounter either a top-level assignment `=` (not the
    /// `==` comparison) or a newline that separates two statements without an
    /// intervening comma. A tuple/map uses comma-separated elements with no
    /// top-level `=`, so it falls through to the single-expression path. The
    /// lexer state is saved and restored so this peek never disturbs parsing.
    fn sameLineBraceBodyIsBlock(self: *Parser) bool {
        const saved = self.saveLexerState();
        defer self.restoreLexerState(saved);

        if (!self.check(.left_brace)) return false;
        _ = self.advance(); // consume the `{`

        var depth: u32 = 0;
        var saw_comma_at_top = false;
        var pending_newline = false;
        while (!self.check(.eof)) {
            const tag = self.current.tag;
            switch (tag) {
                .left_brace, .left_paren, .left_bracket, .percent_brace => depth += 1,
                .right_brace => {
                    if (depth == 0) return false; // closed the arm brace: tuple/map
                    depth -= 1;
                },
                .right_paren, .right_bracket => {
                    if (depth > 0) depth -= 1;
                },
                .equal => if (depth == 0) return true, // top-level assignment ⇒ block
                .comma => if (depth == 0) {
                    saw_comma_at_top = true;
                },
                .newline => if (depth == 0) {
                    // A newline at top level after a non-comma element marks a
                    // second statement ⇒ block. Inside a tuple the elements are
                    // comma-separated, so a bare newline-separated continuation
                    // never appears at depth 0.
                    if (pending_newline and !saw_comma_at_top) return true;
                    pending_newline = true;
                    _ = self.advance();
                    continue;
                },
                else => {},
            }
            if (tag != .newline) pending_newline = false;
            _ = self.advance();
        }
        return false;
    }

    fn parseCondExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_cond);
        _ = try self.expect(.left_brace);
        self.skipNewlines();

        var clauses: std.ArrayList(ast.CondClause) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace)) break;

            const clause_start = self.currentSpan();
            const condition = try self.parseExpr();
            _ = try self.expect(.arrow);

            // Single expression or braced block for clause body
            var body: []const ast.Stmt = undefined;
            if (self.check(.left_brace)) {
                _ = self.advance();
                self.skipNewlines();
                body = try self.parseBlock();
                self.skipNewlines();
                _ = try self.expect(.right_brace);
            } else {
                const expr = try self.parseExpr();
                const stmts = try self.allocator.alloc(ast.Stmt, 1);
                stmts[0] = .{ .expr = expr };
                body = stmts;
            }

            try clauses.append(self.allocator, .{
                .meta = .{ .span = ast.SourceSpan.merge(clause_start, self.previousSpan()) },
                .condition = condition,
                .body = body,
            });
            self.skipNewlines();
        }

        self.skipNewlines();
        _ = try self.expect(.right_brace);

        return self.create(ast.Expr, .{
            .cond_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .clauses = try clauses.toOwnedSlice(self.allocator),
            },
        });
    }

    /// Parse `receive <MessageType> { <pattern> -> <body> … [after <duration> -> <body>] }`
    /// (concurrency plan Phase 2 item 2.3). The message-pattern arms reuse
    /// `parseCaseClause`, so patterns, guards, and `:: Type` bindings parse
    /// identically to a `case`. The `after` timeout arm — a contextual
    /// keyword inside the braces (Elixir's `receive … after … end` shape) —
    /// is optional, last, and takes a millisecond duration expression.
    fn parseReceiveExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_receive);

        // The decode token — any message type. OPTIONAL (plan item 2.2a):
        // `receive { … }` with no token adopts the enclosing function's
        // `@receives(M)` annotation during macro desugar.
        const message_type: ?*const ast.TypeExpr = blk: {
            if (self.check(.left_brace)) break :blk null;
            const saved = self.disable_trailing_block;
            self.disable_trailing_block = true;
            defer self.disable_trailing_block = saved;
            break :blk try self.parseTypeExpr();
        };

        _ = try self.expect(.left_brace);
        self.skipNewlines();

        var clauses: std.ArrayList(ast.CaseClause) = .empty;
        var after_arm: ?ast.ReceiveAfter = null;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace)) break;

            // `after <duration> -> <body>` — the timeout section. It is
            // last inside the braces; once seen, the arm loop ends.
            if (self.current.isAfterIdent(self.source)) {
                after_arm = try self.parseReceiveAfterArm();
                self.skipNewlines();
                break;
            }

            const clause = try self.parseCaseClause();
            try clauses.append(self.allocator, clause);
            self.skipNewlines();
        }

        self.skipNewlines();
        _ = try self.expect(.right_brace);

        return self.create(ast.Expr, .{
            .receive_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .message_type = message_type,
                .clauses = try clauses.toOwnedSlice(self.allocator),
                .after = after_arm,
            },
        });
    }

    /// Parse the `after <duration> -> <body>` timeout arm inside a
    /// `receive`. The current token is the contextual `after` identifier.
    /// The body accepts the same three forms as a case arm (same-line
    /// expression, same-line brace block, or next-line block).
    fn parseReceiveAfterArm(self: *Parser) !ast.ReceiveAfter {
        const start = self.currentSpan();
        _ = self.advance(); // consume the `after` identifier
        // Elixir's `after` may sit on its own line above the arm.
        self.skipNewlines();

        const duration = blk: {
            const saved = self.disable_trailing_block;
            self.disable_trailing_block = true;
            defer self.disable_trailing_block = saved;
            break :blk try self.parseExpr();
        };

        _ = try self.expect(.arrow);
        const body = try self.parseArmBody();

        return .{
            .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
            .duration = duration,
            .body = body,
        };
    }

    /// Parse `try { <body> } rescue { <pat> -> <expr> … } after { <cleanup> }`
    /// (Phase 3.a). The contextual-keyword dispatch in `parsePrimaryExpr` has
    /// already confirmed the current token is the identifier `try` followed by
    /// `{`. `rescue` is required; `after` is optional. Rescue arms reuse
    /// `parseCaseClause`, so `e :: IOError`, `%IOError{kind: :x}`, and `_`
    /// forms parse identically to `case` arms.
    fn parseTryRescueExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = self.advance(); // consume the `try` identifier

        // try body block
        _ = try self.expect(.left_brace);
        self.skipNewlines();
        const body = try self.parseBlock();
        self.skipNewlines();
        _ = try self.expect(.right_brace);

        // Required `rescue { <clauses> }`. The `rescue` reading is
        // unambiguous here: it is the only construct that may immediately
        // follow a `try` block.
        self.skipNewlinesForContinuation(.identifier);
        if (!(self.current.isRescueIdent(self.source))) {
            try self.addRichError(
                "`try` requires a `rescue` block",
                self.currentSpan(),
                "a `try { … }` block must be followed by `rescue { pattern -> … }`",
                "add a `rescue { … }` handler after the `try` block",
            );
            return error.ParseError;
        }
        _ = self.advance(); // consume the `rescue` identifier
        _ = try self.expect(.left_brace);
        self.skipNewlines();

        var rescue_clauses: std.ArrayList(ast.CaseClause) = .empty;
        while (!self.check(.right_brace) and !self.check(.eof)) {
            self.skipNewlines();
            if (self.check(.right_brace)) break;
            const clause = try self.parseCaseClause();
            try rescue_clauses.append(self.allocator, clause);
            self.skipNewlines();
        }
        self.skipNewlines();
        _ = try self.expect(.right_brace);

        // Optional `after { <cleanup> }` (finally semantics). Look across a
        // newline continuation, but only commit if the identifier is exactly
        // `after` followed by `{`. `skipNewlinesForContinuation` rewinds the
        // lexer when no identifier follows; we additionally rewind by
        // saving/restoring lexer state when the identifier is not `after {`,
        // so an unrelated next-line statement is never consumed.
        var after_block: ?[]const ast.Stmt = null;
        {
            const saved_lexer = self.lexer;
            const saved_current = self.current;
            const saved_previous = self.previous;
            self.skipNewlinesForContinuation(.identifier);
            if (self.current.isAfterIdent(self.source) and self.peekNext() == .left_brace) {
                _ = self.advance(); // consume the `after` identifier
                _ = try self.expect(.left_brace);
                self.skipNewlines();
                const cleanup = try self.parseBlock();
                self.skipNewlines();
                _ = try self.expect(.right_brace);
                after_block = cleanup;
            } else {
                // Not an `after` block — restore so the following construct
                // (a new statement on the next line) parses normally.
                self.lexer = saved_lexer;
                self.current = saved_current;
                self.previous = saved_previous;
            }
        }

        return self.create(ast.Expr, .{
            .try_rescue = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .body = body,
                .rescue_clauses = try rescue_clauses.toOwnedSlice(self.allocator),
                .after_block = after_block,
            },
        });
    }

    /// Parse `with <pat> [:: Type] <- <expr>, … { <do-body> } [else { <pat>
    /// -> <expr> … }]` (Phase 3.c, Elixir-style). The contextual-keyword
    /// dispatch in `parsePrimaryExpr` has already confirmed the current
    /// token is the identifier `with` followed by a pattern-starting token.
    ///
    /// Each comma-separated step reuses `parsePattern` (so qualified
    /// variant patterns `Result.Ok(x)`, tuples, struct patterns, and bare
    /// binds all parse identically to `case` arms / `for` generators) with
    /// an optional `:: Type` annotation, then a `<-` (`.back_arrow`, the
    /// same token `for x <- list` uses) and the step expression. Step
    /// expressions parse with trailing blocks disabled so the `{` that
    /// opens the `do`-body is never swallowed as a call's trailing block.
    /// The optional `else` block reuses `parseCaseClause`, identical to
    /// `try`/`rescue` arms.
    fn parseWithExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = self.advance(); // consume the `with` identifier

        var steps: std.ArrayList(ast.WithStep) = .empty;
        while (true) {
            const step_start = self.currentSpan();
            const pattern = try self.parsePattern();

            var type_annotation: ?*const ast.TypeExpr = null;
            if (self.match(.double_colon)) {
                type_annotation = try self.parseTypeExpr();
            }

            _ = try self.expect(.back_arrow); // <-

            const step_expr = blk: {
                const saved = self.disable_trailing_block;
                self.disable_trailing_block = true;
                defer self.disable_trailing_block = saved;
                break :blk try self.parseExpr();
            };

            try steps.append(self.allocator, .{
                .meta = .{ .span = ast.SourceSpan.merge(step_start, self.previousSpan()) },
                .pattern = pattern,
                .type_annotation = type_annotation,
                .expr = step_expr,
            });

            // Steps are comma-separated. A trailing comma before the
            // `{` do-body is tolerated (skip newlines, then either parse
            // another step or fall through to the body).
            self.skipNewlinesForContinuation(.comma);
            if (!self.match(.comma)) break;
            self.skipNewlines();
            if (self.check(.left_brace)) break; // trailing comma
        }

        if (steps.items.len == 0) {
            try self.addRichError(
                "`with` requires at least one `pattern <- expr` step",
                self.currentSpan(),
                "a `with` expression sequences one or more pattern-match steps",
                "add a step like `with Result.Ok(x) <- compute() { … }`",
            );
            return error.ParseError;
        }

        // `{ <do-body> }`
        self.skipNewlines();
        _ = try self.expect(.left_brace);
        self.skipNewlines();
        const do_body = try self.parseBlock();
        self.skipNewlines();
        _ = try self.expect(.right_brace);

        // Optional `else { <clauses> }`. `else` is a hard keyword
        // (`.keyword_else`), so the lookahead across a newline
        // continuation is unambiguous. Save/restore lexer state so an
        // unrelated next-line statement is never consumed when there is
        // no `else`.
        var else_clauses: ?[]const ast.CaseClause = null;
        {
            const saved_lexer = self.lexer;
            const saved_current = self.current;
            const saved_previous = self.previous;
            self.skipNewlinesForContinuation(.keyword_else);
            if (self.check(.keyword_else)) {
                _ = self.advance(); // consume `else`
                _ = try self.expect(.left_brace);
                self.skipNewlines();

                var clauses: std.ArrayList(ast.CaseClause) = .empty;
                while (!self.check(.right_brace) and !self.check(.eof)) {
                    self.skipNewlines();
                    if (self.check(.right_brace)) break;
                    const clause = try self.parseCaseClause();
                    try clauses.append(self.allocator, clause);
                    self.skipNewlines();
                }
                self.skipNewlines();
                _ = try self.expect(.right_brace);
                else_clauses = try clauses.toOwnedSlice(self.allocator);
            } else {
                self.lexer = saved_lexer;
                self.current = saved_current;
                self.previous = saved_previous;
            }
        }

        return self.create(ast.Expr, .{
            .with_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .steps = try steps.toOwnedSlice(self.allocator),
                .do_body = do_body,
                .else_clauses = else_clauses,
            },
        });
    }

    fn parseQuoteExpr(self: *Parser) !*const ast.Expr {
        // The contextual-keyword dispatch in `parsePrimaryExpr` has already
        // confirmed the current token is the identifier `quote` followed by
        // `{`. Just consume the identifier — there is no reserved keyword
        // tag to expect.
        const start = self.currentSpan();
        _ = self.advance();
        _ = try self.expect(.left_brace);
        self.skipNewlines();

        const body = try self.parseBlock();

        self.skipNewlines();
        _ = try self.expect(.right_brace);

        return self.create(ast.Expr, .{
            .quote_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .body = body,
            },
        });
    }

    fn parseUnquoteExpr(self: *Parser) !*const ast.Expr {
        // Caller has already verified the current token is the identifier
        // `unquote` followed by `(`.
        const start = self.currentSpan();
        _ = self.advance();
        _ = try self.expect(.left_paren);
        const expr = try self.parseExpr();
        _ = try self.expect(.right_paren);

        return self.create(ast.Expr, .{
            .unquote_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .expr = expr,
            },
        });
    }

    fn parseUnquoteSplicingExpr(self: *Parser) !*const ast.Expr {
        // Caller has already verified the current token is the identifier
        // `unquote_splicing` followed by `(`.
        const start = self.currentSpan();
        _ = self.advance();
        _ = try self.expect(.left_paren);
        const expr = try self.parseExpr();
        _ = try self.expect(.right_paren);

        return self.create(ast.Expr, .{
            .unquote_splicing_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .expr = expr,
            },
        });
    }

    fn parsePanicExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_panic);
        _ = try self.expect(.left_paren);
        const message = try self.parseExpr();
        _ = try self.expect(.right_paren);

        return self.create(ast.Expr, .{
            .panic_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .message = message,
            },
        });
    }

    /// True when `tag` can begin the value expression of the Error-aware
    /// `raise` keyword form (`raise "msg"`, `raise %E{...}`, `raise expr`).
    ///
    /// `.left_paren` is INCLUDED: the parenthesised `raise("<string>")`
    /// spelling (used across the stdlib, e.g. `lib/file.zap`'s
    /// `raise("..." <> path)`) is the Error-aware `raise` too — a `String`
    /// message the desugar wraps in `%RuntimeError{...}` — so it is catchable
    /// by `try`/`rescue`, exactly like the paren-less `raise "string"` form.
    /// `parseRaiseExpr` flags the paren spelling (`wrap_string`) so the
    /// desugar wraps its (possibly non-literal, e.g. concat) String value.
    /// An EXPLICIT `Kernel.raise(...)` qualified call is a `field_access`
    /// callee, not the bare `raise` contextual keyword, so it is unaffected.
    fn tokenStartsRaiseValue(tag: Token.Tag) bool {
        return switch (tag) {
            .int_literal,
            .char_literal,
            .float_literal,
            .string_literal,
            .string_literal_start,
            .atom_literal,
            .keyword_true,
            .keyword_false,
            .keyword_nil,
            .identifier,
            .type_identifier,
            .left_bracket,
            .left_paren,
            .percent_brace,
            .percent,
            .left_angle_angle,
            => true,
            else => false,
        };
    }

    /// True when `tag` can begin a `with`-step pattern, gating the `with`
    /// contextual-keyword dispatch (Phase 3.c). Mirrors the pattern
    /// grammar entry points `parsePattern` handles: bind/wildcard
    /// identifiers, qualified variant patterns (`Result.Ok(x)`), tuple
    /// `{…}`, list `[…]`, struct `%Name{…}`, and the literal forms. A
    /// `with` followed by `.`/`(`/an operator is NOT a pattern start, so
    /// it keeps its plain-identifier reading.
    fn tokenStartsWithPattern(tag: Token.Tag) bool {
        return switch (tag) {
            .identifier,
            .type_identifier,
            .left_brace,
            .left_bracket,
            .percent,
            .int_literal,
            .char_literal,
            .float_literal,
            .string_literal,
            .string_literal_start,
            .atom_literal,
            .keyword_true,
            .keyword_false,
            .keyword_nil,
            => true,
            else => false,
        };
    }

    /// Parse the Error-aware `raise` keyword form (Phase 1.4):
    /// `raise <value>`. The leading `raise` identifier was already
    /// confirmed as the contextual keyword by `parsePrimaryExpr`. The
    /// value is a full expression — a string literal (normalised to
    /// `%RuntimeError{...}` in desugar), a `%CustomError{...}` struct
    /// literal, or any other Error-implementing value.
    fn parseRaiseExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = self.advance(); // consume the `raise` identifier

        // The parenthesised spelling `raise(<value>)` is the historical
        // `Kernel.raise/1` String form: its value is always a `String`
        // message (a literal, interpolation, concat, or variable), so flag it
        // for the desugar to wrap in `%RuntimeError{message: <value>}`. The
        // bare `raise <value>` keyword form is left unflagged — its value may
        // already be a concrete `Error` (`raise %IOError{}` / `raise err`).
        const wrap_string = self.check(.left_paren);

        // Disable trailing-block parsing while reading the raised value so
        // that `raise %Error{...}` inside a `case` arm (`pattern -> raise
        // %E{...}`) does not greedily absorb the arm's / case's closing
        // braces as a `func(args) { block }` trailing block. Mirrors how
        // guard expressions guard their own brace context.
        const saved = self.disable_trailing_block;
        self.disable_trailing_block = true;
        defer self.disable_trailing_block = saved;

        const value = try self.parseExpr();

        return self.create(ast.Expr, .{
            .raise_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .value = value,
                .wrap_string = wrap_string,
            },
        });
    }

    /// Parse a sigil expression: ~x"content" or ~abc"""heredoc"""
    /// Desugars to sigil_x("content", []) — a regular function call.
    /// All sigils desugar to sigil_NAME(content, []) — a regular function call.
    /// Sigil implementations are defined in Zap code (Kernel for built-ins).
    fn parseSigilExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        const sigil_tok = self.advance();
        const sigil_text = sigil_tok.slice(self.source);
        const sigil_name = sigil_text[1..];

        const string_expr = if (self.check(.string_literal))
            try self.parseStringLiteral()
        else if (self.check(.string_literal_start))
            try self.parseStringInterpolation()
        else {
            try self.addRichError(
                "sigil must be followed by a string",
                start,
                "expected a string after the sigil",
                "sigils must be followed by a string literal: ~x\"content\"",
            );
            return error.ParseError;
        };

        const func_name = try std.fmt.allocPrint(self.allocator, "sigil_{s}", .{sigil_name});
        const func_id = try self.interner.intern(func_name);

        const empty_list = try self.create(ast.Expr, .{
            .list = .{ .meta = .{ .span = start }, .elements = &.{} },
        });
        const callee = try self.create(ast.Expr, .{
            .var_ref = .{ .meta = .{ .span = start }, .name = func_id },
        });
        return self.create(ast.Expr, .{
            .call = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .callee = callee,
                .args = try self.allocator.dupe(*const ast.Expr, &.{ string_expr, empty_list }),
            },
        });
    }

    /// Disambiguate @name(args) (intrinsic call) from @name (attribute reference).
    /// If @ identifier is followed by (, it's an intrinsic. Otherwise it's an attr ref.
    fn parseAtSignExpr(self: *Parser) !*const ast.Expr {
        // Peek ahead: @ identifier ( → intrinsic, @ identifier → attr ref
        const start = self.currentSpan();
        if (self.peekNext() == .identifier) {
            // Look two tokens ahead (past @, past identifier) for (
            // We can't easily peek that far, so consume @ and identifier,
            // then check for (
            _ = self.advance(); // consume @
            const name_tok = self.advance(); // consume identifier
            const name = try self.internToken(name_tok);

            if (self.check(.left_paren)) {
                // Intrinsic call: @name(args...)
                _ = self.advance(); // consume (
                var args: std.ArrayList(*const ast.Expr) = .empty;
                while (!self.check(.right_paren) and !self.check(.eof)) {
                    const arg = try self.parseExpr();
                    try args.append(self.allocator, arg);
                    if (!self.match(.comma)) break;
                }
                _ = try self.expect(.right_paren);
                return self.create(ast.Expr, .{
                    .intrinsic = .{
                        .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                        .name = name,
                        .args = try args.toOwnedSlice(self.allocator),
                    },
                });
            }

            // Attribute reference: @name
            return self.create(ast.Expr, .{
                .attr_ref = .{
                    .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                    .name = name,
                },
            });
        }

        // Fall back to intrinsic parsing for other patterns
        return self.parseIntrinsicExpr();
    }

    fn parseIntrinsicExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.at_sign);
        const name_tok = try self.expect(.identifier);
        const name = try self.internToken(name_tok);

        _ = try self.expect(.left_paren);
        var args: std.ArrayList(*const ast.Expr) = .empty;

        while (!self.check(.right_paren) and !self.check(.eof)) {
            const arg = try self.parseExpr();
            try args.append(self.allocator, arg);
            if (!self.match(.comma)) break;
        }

        _ = try self.expect(.right_paren);

        return self.create(ast.Expr, .{
            .intrinsic = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .name = name,
                .args = try args.toOwnedSlice(self.allocator),
            },
        });
    }

    // ============================================================
    // Pattern parsing
    // ============================================================

    pub fn parsePattern(self: *Parser) anyerror!*const ast.Pattern {
        try self.enterNesting(self.currentSpan());
        defer self.leaveNesting();
        switch (self.peek()) {
            .identifier => {
                const tok = self.advance();
                const text = tok.slice(self.source);
                if (std.mem.eql(u8, text, "_")) {
                    return self.create(ast.Pattern, .{
                        .wildcard = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) } },
                    });
                }
                // Check for struct-qualified enum pattern: Color.Red
                if (self.check(.dot)) {
                    _ = self.advance(); // consume '.'
                    if (self.check(.identifier) or self.check(.type_identifier)) {
                        const variant_tok = self.advance();
                        const variant_text = variant_tok.slice(self.source);
                        // Lookahead for tagged-union variant pattern
                        // with payload: `Foo.Bar(payload_pat)`. When the
                        // variant ident is followed by `(`, parse the
                        // payload sub-pattern and route through the new
                        // `tagged_union_variant` AST arm. Bare
                        // `Foo.Bar` in case-arm context also routes
                        // through `tagged_union_variant` so case
                        // exhaustiveness sees a uniform shape; outside
                        // case arms (function-clause params), bare
                        // `Foo.Bar` keeps the legacy `literal.atom`
                        // shape so existing
                        // `color_name(Color.Red :: Color)` dispatch
                        // parses unchanged.
                        if (self.check(.left_paren)) {
                            return try self.parseTaggedUnionVariantPatternPayload(
                                ast.SourceSpan.from(tok.loc),
                                try self.internToken(tok),
                                try self.interner.intern(variant_text),
                                &.{},
                            );
                        }
                        if (self.case_arm_pattern_context) {
                            return try self.buildBareTaggedUnionVariantPattern(
                                ast.SourceSpan.from(tok.loc),
                                try self.internToken(tok),
                                try self.interner.intern(variant_text),
                                ast.SourceSpan.from(variant_tok.loc),
                            );
                        }
                        return self.create(ast.Pattern, .{
                            .literal = .{ .atom = .{
                                .meta = .{ .span = ast.SourceSpan.merge(ast.SourceSpan.from(tok.loc), ast.SourceSpan.from(variant_tok.loc)) },
                                .value = try self.interner.intern(variant_text),
                            } },
                        });
                    }
                }
                return self.create(ast.Pattern, .{
                    .bind = .{
                        .meta = .{ .span = ast.SourceSpan.from(tok.loc) },
                        .name = try self.internToken(tok),
                    },
                });
            },
            .type_identifier => {
                const tok = self.advance();
                // Parametric tagged-union variant pattern with
                // explicit type-args: `Option(i64).Some(v)`,
                // `Option(i64).None`, `Result(i64, String).Err(_)`.
                // The disambiguator scans ahead for `(<TypeExprs>).TypeIdent`
                // and parses each type-arg via parseTypeExpr; if it
                // matches, we route through the new `tagged_union_variant`
                // arm. Otherwise fall through to the legacy bare
                // `Foo.Bar` -> atom-literal handling for function-
                // clause params.
                if (try self.tryParseInstantiatedVariantPattern(ast.SourceSpan.from(tok.loc), try self.internToken(tok))) |constructed| {
                    return constructed;
                }
                // Struct-qualified enum / union-variant pattern. The
                // qualifier may itself be DOTTED (the lib namespacing
                // convention declares unions as `pub union Socket.Recv`),
                // so accumulate `A.B.…` components while every consumed
                // component is followed by ANOTHER dot; the FINAL
                // component is the variant and everything before it joins
                // into the union's declared (possibly dotted) name,
                // carried as ONE interned qualifier part so downstream
                // union lookup sees exactly the declared name.
                if (self.check(.dot)) {
                    var dotted_base: std.ArrayListUnmanaged(u8) = .empty;
                    defer dotted_base.deinit(self.allocator);
                    try dotted_base.appendSlice(self.allocator, tok.slice(self.source));
                    var matched_variant: ?Token = null;
                    while (self.check(.dot)) {
                        _ = self.advance(); // consume '.'
                        if (!(self.check(.identifier) or self.check(.type_identifier))) break;
                        const component_tok = self.advance();
                        if (self.check(.dot)) {
                            try dotted_base.append(self.allocator, '.');
                            try dotted_base.appendSlice(self.allocator, component_tok.slice(self.source));
                            continue;
                        }
                        matched_variant = component_tok;
                        break;
                    }
                    if (matched_variant) |variant_tok| {
                        const variant_text = variant_tok.slice(self.source);
                        const base_name = try self.interner.intern(dotted_base.items);
                        if (self.check(.left_paren)) {
                            return try self.parseTaggedUnionVariantPatternPayload(
                                ast.SourceSpan.from(tok.loc),
                                base_name,
                                try self.interner.intern(variant_text),
                                &.{},
                            );
                        }
                        if (self.case_arm_pattern_context) {
                            return try self.buildBareTaggedUnionVariantPattern(
                                ast.SourceSpan.from(tok.loc),
                                base_name,
                                try self.interner.intern(variant_text),
                                ast.SourceSpan.from(variant_tok.loc),
                            );
                        }
                        return self.create(ast.Pattern, .{
                            .literal = .{ .atom = .{
                                .meta = .{ .span = ast.SourceSpan.merge(ast.SourceSpan.from(tok.loc), ast.SourceSpan.from(variant_tok.loc)) },
                                .value = try self.interner.intern(variant_text),
                            } },
                        });
                    }
                }
                // Bare struct identifier in pattern — treat as bind
                return self.create(ast.Pattern, .{
                    .bind = .{
                        .meta = .{ .span = ast.SourceSpan.from(tok.loc) },
                        .name = try self.internToken(tok),
                    },
                });
            },
            .int_literal => {
                const tok = self.advance();
                const span = ast.SourceSpan.from(tok.loc);
                const text = try self.stripNumericUnderscores(tok.slice(self.source));
                const value = try self.parseI64Literal(text, span);
                return self.create(ast.Pattern, .{
                    .literal = .{ .int = .{
                        .meta = .{ .span = span },
                        .value = value,
                    } },
                });
            },
            .char_literal => {
                // ?A → 65 — parse as int literal pattern
                const tok = self.advance();
                const text = tok.slice(self.source);
                const value: i64 = if (text.len >= 3 and text[1] == '\\') blk: {
                    break :blk switch (text[2]) {
                        'n' => 10,
                        't' => 9,
                        'r' => 13,
                        's' => 32,
                        '\\' => 92,
                        '0' => 0,
                        'a' => 7,
                        'e' => 27,
                        'x', 'X' => if (text.len > 3)
                            try self.parseI64Literal(text[3..], ast.SourceSpan.from(tok.loc))
                        else
                            0,
                        else => text[2],
                    };
                } else if (text.len >= 2) @intCast(text[1]) else 0;
                return self.create(ast.Pattern, .{
                    .literal = .{ .int = .{
                        .meta = .{ .span = ast.SourceSpan.from(tok.loc) },
                        .value = value,
                    } },
                });
            },
            .float_literal => {
                const tok = self.advance();
                const span = ast.SourceSpan.from(tok.loc);
                const text = try self.stripNumericUnderscores(tok.slice(self.source));
                const value = try self.parseF64Literal(text, span);
                return self.create(ast.Pattern, .{
                    .literal = .{ .float = .{
                        .meta = .{ .span = span },
                        .value = value,
                    } },
                });
            },
            .string_literal => {
                const tok = self.advance();
                // Pattern-position strings MUST receive the same heredoc +
                // escape normalization as expression-position strings, or an
                // escaped string pattern (e.g. `"a\nb"`) can never match the
                // equally-escaped runtime value (audit finding parser-2--01).
                const value = try self.normalizeStringLiteralRaw(tok.slice(self.source));
                return self.create(ast.Pattern, .{
                    .literal = .{ .string = .{
                        .meta = .{ .span = ast.SourceSpan.from(tok.loc) },
                        .value = try self.interner.intern(value),
                    } },
                });
            },
            .atom_literal => {
                const tok = self.advance();
                const value = try self.parseAtomTokenValue(tok);
                return self.create(ast.Pattern, .{
                    .literal = .{ .atom = .{
                        .meta = .{ .span = ast.SourceSpan.from(tok.loc) },
                        .value = try self.interner.intern(value),
                    } },
                });
            },
            .keyword_true => {
                const tok = self.advance();
                return self.create(ast.Pattern, .{
                    .literal = .{ .bool_lit = .{
                        .meta = .{ .span = ast.SourceSpan.from(tok.loc) },
                        .value = true,
                    } },
                });
            },
            .keyword_false => {
                const tok = self.advance();
                return self.create(ast.Pattern, .{
                    .literal = .{ .bool_lit = .{
                        .meta = .{ .span = ast.SourceSpan.from(tok.loc) },
                        .value = false,
                    } },
                });
            },
            .keyword_nil => {
                const tok = self.advance();
                return self.create(ast.Pattern, .{
                    .literal = .{ .nil = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) } } },
                });
            },
            .left_brace => return self.parseTuplePattern(),
            .left_bracket => return self.parseListPattern(),
            .percent_brace => return self.parseMapPattern(),
            .percent => return self.parseStructPattern(),
            .left_angle_angle => return self.parseBinaryPattern(),
            .caret => return self.parsePinPattern(),
            .left_paren => return self.parseParenPattern(),
            .minus => {
                const start = self.currentSpan();
                _ = self.advance();
                if (self.check(.int_literal)) {
                    const tok = self.advance();
                    const span = ast.SourceSpan.merge(start, ast.SourceSpan.from(tok.loc));
                    const magnitude = try self.stripNumericUnderscores(tok.slice(self.source));
                    // Parse the SIGN together with the digits so the `i64`-MIN
                    // boundary round-trips: the magnitude `9223372036854775808`
                    // overflows `i64`, but `-9223372036854775808` is a valid
                    // `i64`. Parsing the magnitude then negating would fail the
                    // magnitude parse (formerly `catch 0`, silently matching 0).
                    const signed_text = std.fmt.allocPrint(
                        self.allocator,
                        "-{s}",
                        .{magnitude},
                    ) catch return error.OutOfMemory;
                    const value = try self.parseI64Literal(signed_text, span);
                    return self.create(ast.Pattern, .{
                        .literal = .{ .int = .{
                            .meta = .{ .span = span },
                            .value = value,
                        } },
                    });
                }
                try self.addRichError(
                    "I was expecting a number after `-` in this pattern",
                    self.currentSpan(),
                    null,
                    "negative patterns must be followed by an integer, like `-1`",
                );
                return error.ParseError;
            },
            else => {
                try self.addRichErrorFmt(
                    "I was not expecting {s} in this pattern",
                    .{
                        tokenHumanName(self.current.tag),
                    },
                    self.currentSpan(),
                    "not valid in a pattern",
                    "patterns can be literals, variables, tuples `{a, b}`, lists `[a, b]`, or the wildcard `_`",
                );
                return error.ParseError;
            },
        }
    }

    fn parseTuplePattern(self: *Parser) !*const ast.Pattern {
        const start = self.currentSpan();
        _ = try self.expect(.left_brace);

        var elements: std.ArrayList(*const ast.Pattern) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            const elem = try self.parsePattern();
            try elements.append(self.allocator, elem);
            if (!self.match(.comma)) break;
        }

        _ = try self.expect(.right_brace);

        return self.create(ast.Pattern, .{
            .tuple = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .elements = try elements.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseListPattern(self: *Parser) !*const ast.Pattern {
        const start = self.currentSpan();
        _ = try self.expect(.left_bracket);

        var elements: std.ArrayList(*const ast.Pattern) = .empty;

        while (!self.check(.right_bracket) and !self.check(.pipe) and !self.check(.eof)) {
            // Keyword list pattern sugar: [key: pat, ...] → [{:key, pat}, ...]
            if (self.check(.identifier)) {
                const saved = self.saveLexerState();
                const key_tok = self.advance();
                if (self.check(.colon)) {
                    _ = self.advance(); // consume colon
                    const key_name = try self.internToken(key_tok);
                    const value_pat = try self.parsePattern();
                    // Desugar to {:key, pattern} tuple pattern
                    const atom_key = try self.create(ast.Pattern, .{
                        .literal = .{ .atom = .{ .meta = .{ .span = ast.SourceSpan.from(key_tok.loc) }, .value = key_name } },
                    });
                    const tuple = try self.create(ast.Pattern, .{
                        .tuple = .{
                            .meta = .{ .span = ast.SourceSpan.merge(ast.SourceSpan.from(key_tok.loc), self.previousSpan()) },
                            .elements = try self.allocator.dupe(*const ast.Pattern, &.{ atom_key, value_pat }),
                        },
                    });
                    try elements.append(self.allocator, tuple);
                    if (!self.match(.comma)) break;
                    continue;
                } else {
                    self.restoreLexerState(saved);
                }
            }
            const elem = try self.parsePattern();
            try elements.append(self.allocator, elem);
            if (!self.match(.comma)) break;
        }

        // Check for [head | tail] cons pattern
        if (self.check(.pipe)) {
            _ = self.advance(); // consume |
            const tail = try self.parsePattern();
            _ = try self.expect(.right_bracket);
            return self.create(ast.Pattern, .{
                .list_cons = .{
                    .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                    .heads = try elements.toOwnedSlice(self.allocator),
                    .tail = tail,
                },
            });
        }

        _ = try self.expect(.right_bracket);

        return self.create(ast.Pattern, .{
            .list = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .elements = try elements.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseMapPattern(self: *Parser) !*const ast.Pattern {
        const start = self.currentSpan();
        _ = try self.expect(.percent_brace);

        // Detect struct-like pattern: %{name: pattern, ...}
        // vs map pattern: %{expr => pattern, ...}
        // If first element is identifier followed by colon, treat as struct pattern fields
        if (self.checkStructFieldName() and self.peekNext() == .colon) {
            // Struct-like destructuring pattern
            var struct_fields: std.ArrayList(ast.StructPatternField) = .empty;
            while (!self.check(.right_brace) and !self.check(.eof)) {
                const field_tok = try self.expectStructFieldName();
                const field_name = try self.internToken(field_tok);
                _ = try self.expect(.colon);
                const pattern = try self.parsePattern();
                try struct_fields.append(self.allocator, .{ .name = field_name, .pattern = pattern });
                if (!self.match(.comma)) break;
            }
            _ = try self.expect(.right_brace);

            return self.create(ast.Pattern, .{
                .struct_pattern = .{
                    .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                    .struct_name = .{ .parts = &.{}, .span = start },
                    .fields = try struct_fields.toOwnedSlice(self.allocator),
                },
            });
        }

        var fields: std.ArrayList(ast.MapPatternField) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            const key = try self.parseExpr();
            _ = try self.expect(.arrow);
            const value = try self.parsePattern();
            try fields.append(self.allocator, .{ .key = key, .value = value });
            if (!self.match(.comma)) break;
        }

        _ = try self.expect(.right_brace);

        return self.create(ast.Pattern, .{
            .map = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .fields = try fields.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseStructPattern(self: *Parser) !*const ast.Pattern {
        const start = self.currentSpan();
        _ = try self.expect(.percent);

        const struct_name = try self.parseStructName();

        _ = try self.expect(.left_brace);

        var fields: std.ArrayList(ast.StructPatternField) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            const field_tok = try self.expectStructFieldName();
            const field_name = try self.internToken(field_tok);
            _ = try self.expect(.colon);
            const pattern = try self.parsePattern();
            try fields.append(self.allocator, .{ .name = field_name, .pattern = pattern });
            if (!self.match(.comma)) break;
        }

        _ = try self.expect(.right_brace);

        return self.create(ast.Pattern, .{
            .struct_pattern = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .struct_name = struct_name,
                .fields = try fields.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parsePinPattern(self: *Parser) !*const ast.Pattern {
        const start = self.currentSpan();
        _ = try self.expect(.caret);
        const name_tok = try self.expect(.identifier);
        return self.create(ast.Pattern, .{
            .pin = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, ast.SourceSpan.from(name_tok.loc)) },
                .name = try self.internToken(name_tok),
            },
        });
    }

    fn parseParenPattern(self: *Parser) !*const ast.Pattern {
        const start = self.currentSpan();
        _ = try self.expect(.left_paren);
        const inner = try self.parsePattern();
        _ = try self.expect(.right_paren);
        return self.create(ast.Pattern, .{
            .paren = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .inner = inner,
            },
        });
    }

    // ============================================================
    // Binary expression/pattern parsing
    // ============================================================

    fn parseBinaryExpr(self: *Parser) !*const ast.Expr {
        const start = self.currentSpan();
        _ = try self.expect(.left_angle_angle);

        var segments: std.ArrayList(ast.BinarySegment) = .empty;

        if (!self.check(.right_angle_angle)) {
            while (true) {
                const seg = try self.parseBinarySegment(.expr);
                try segments.append(self.allocator, seg);
                if (!self.match(.comma)) break;
            }
        }

        _ = try self.expect(.right_angle_angle);

        return self.create(ast.Expr, .{
            .binary_literal = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .segments = try segments.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseBinaryPattern(self: *Parser) !*const ast.Pattern {
        const start = self.currentSpan();
        _ = try self.expect(.left_angle_angle);

        var segments: std.ArrayList(ast.BinarySegment) = .empty;

        if (!self.check(.right_angle_angle)) {
            while (true) {
                const seg = try self.parseBinarySegment(.pattern);
                try segments.append(self.allocator, seg);
                if (!self.match(.comma)) break;
            }
        }

        _ = try self.expect(.right_angle_angle);

        return self.create(ast.Pattern, .{
            .binary = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .segments = try segments.toOwnedSlice(self.allocator),
            },
        });
    }

    /// Build a bare-form (no payload, no explicit type-args)
    /// `tagged_union_variant` AST pattern. Used in case-arm context
    /// for shapes like `Option.None -> 0` or `Color.Red -> "red"`
    /// where the variant ident has no trailing `(...)`. The full
    /// pattern's source span runs from the receiver's span through
    /// the variant ident's span.
    fn buildBareTaggedUnionVariantPattern(
        self: *Parser,
        base_span: ast.SourceSpan,
        base_name: ast.StringId,
        variant_name: ast.StringId,
        variant_span: ast.SourceSpan,
    ) !*const ast.Pattern {
        const parts = try self.allocator.alloc(ast.StringId, 2);
        parts[0] = base_name;
        parts[1] = variant_name;
        const full_span = ast.SourceSpan.merge(base_span, variant_span);
        return try self.create(ast.Pattern, .{
            .tagged_union_variant = .{
                .meta = .{ .span = full_span },
                .qualifier = .{ .parts = parts, .span = full_span },
                .type_args = &.{},
                .payload = null,
            },
        });
    }

    /// Continue parsing a tagged-union variant pattern after the
    /// caller has already consumed `BaseTypeIdent.VariantTypeIdent` (or
    /// `BaseTypeIdent(<TypeExprs>).VariantTypeIdent`). The lexer is
    /// positioned at the opening `(` of the payload pattern. Parses
    /// the inner pattern (a single sub-pattern; multi-field payload
    /// shapes route through `tuple` inside the parens), closes the
    /// paren, and builds the AST `tagged_union_variant` arm. The
    /// `qualifier_parts` slice must already contain
    /// `[base_name, variant_name]`. `type_args` is `&.{}` for the
    /// bare form, populated for the explicit-instantiation form.
    fn parseTaggedUnionVariantPatternPayload(
        self: *Parser,
        base_span: ast.SourceSpan,
        base_name: ast.StringId,
        variant_name: ast.StringId,
        type_args: []const *const ast.TypeExpr,
    ) !*const ast.Pattern {
        _ = try self.expect(.left_paren);
        const payload_pat = try self.parsePattern();
        _ = try self.expect(.right_paren);

        const parts = try self.allocator.alloc(ast.StringId, 2);
        parts[0] = base_name;
        parts[1] = variant_name;
        const full_span = ast.SourceSpan.merge(base_span, self.previousSpan());
        return self.create(ast.Pattern, .{
            .tagged_union_variant = .{
                .meta = .{ .span = full_span },
                .qualifier = .{ .parts = parts, .span = full_span },
                .type_args = type_args,
                .payload = payload_pat,
            },
        });
    }

    /// Lookahead disambiguator for parametric tagged-union variant
    /// patterns: `Option(i64).Some(v)`, `Option(i64).None`,
    /// `Result(i64, String).Err(_)`. Returns the constructed
    /// `tagged_union_variant` pattern when the next tokens are
    /// `(<TypeExpr,...>).TypeIdent` (with or without a trailing
    /// payload `(...)`), otherwise returns null and leaves the lexer
    /// untouched. Mirrors `tryParseInstantiatedVariantConstructor`
    /// (expression-side disambiguator) — same parse rules, different
    /// AST node.
    ///
    /// The caller has already consumed the leading `TypeIdent` and
    /// passes its span + interned name. The lexer is positioned at
    /// what may be `(` (typed-receiver form) or something else
    /// (fall-through to bare-form atom-literal handling).
    fn tryParseInstantiatedVariantPattern(
        self: *Parser,
        base_span: ast.SourceSpan,
        base_name: ast.StringId,
    ) !?*const ast.Pattern {
        if (!self.check(.left_paren)) return null;

        const saved = self.saveLexerState();
        _ = self.advance(); // consume `(`
        var depth: u32 = 1;
        while (depth > 0) {
            if (self.check(.eof)) {
                self.restoreLexerState(saved);
                return null;
            }
            if (self.check(.left_paren)) depth += 1;
            if (self.check(.right_paren)) depth -= 1;
            _ = self.advance();
        }
        if (!self.check(.dot)) {
            self.restoreLexerState(saved);
            return null;
        }
        _ = self.advance(); // consume `.`
        if (!self.check(.type_identifier)) {
            self.restoreLexerState(saved);
            return null;
        }

        // Confirmed: `BaseTypeIdent ( TypeArgs ) . VariantTypeIdent`.
        // Roll back and re-parse the type-arg list properly.
        self.restoreLexerState(saved);
        _ = self.advance(); // consume `(`
        self.skipNewlines();
        var type_args: std.ArrayList(*const ast.TypeExpr) = .empty;
        while (!self.check(.right_paren) and !self.check(.eof)) {
            try type_args.append(self.allocator, try self.parseTypeExpr());
            if (!self.match(.comma)) break;
            self.skipNewlines();
        }
        _ = try self.expect(.right_paren);
        _ = try self.expect(.dot);
        const variant_tok = try self.expect(.type_identifier);
        const variant_name = try self.internToken(variant_tok);
        const args_slice = try type_args.toOwnedSlice(self.allocator);

        // Trailing payload `(...)` is optional — nullary variants
        // (`Option(i64).None`) terminate here.
        if (self.check(.left_paren)) {
            return try self.parseTaggedUnionVariantPatternPayload(base_span, base_name, variant_name, args_slice);
        }

        const parts = try self.allocator.alloc(ast.StringId, 2);
        parts[0] = base_name;
        parts[1] = variant_name;
        const full_span = ast.SourceSpan.merge(base_span, ast.SourceSpan.from(variant_tok.loc));
        return try self.create(ast.Pattern, .{
            .tagged_union_variant = .{
                .meta = .{ .span = full_span },
                .qualifier = .{ .parts = parts, .span = full_span },
                .type_args = args_slice,
                .payload = null,
            },
        });
    }

    const BinarySegmentContext = enum { expr, pattern };

    fn parseBinarySegment(self: *Parser, context: BinarySegmentContext) !ast.BinarySegment {
        const seg_start = self.currentSpan();

        // Parse value: could be a string literal (prefix match), int literal, or identifier (variable/wildcard)
        const value: ast.BinarySegmentValue = blk: {
            if (self.check(.string_literal)) {
                // String literal in binary: <<"GET "::String, rest::String>>
                // Normalize escapes so a binary-prefix pattern like
                // <<"\r\n"::String, rest::String>> matches the actual CRLF
                // bytes, not a literal backslash-r (audit finding parser-2--01).
                const tok = self.advance();
                const str_val = try self.normalizeStringLiteralRaw(tok.slice(self.source));
                break :blk .{ .string_literal = try self.interner.intern(str_val) };
            }
            if (context == .pattern) {
                break :blk .{ .pattern = try self.parsePattern() };
            } else {
                break :blk .{ .expr = try self.parseExpr() };
            }
        };

        // Parse optional ::type-endianness-size(n) specifier
        var type_spec: ast.BinarySegmentType = .default;
        var endianness: ast.Endianness = .big;
        var size: ?ast.BinarySegmentSize = null;

        if (self.check(.double_colon)) {
            _ = self.advance(); // consume ::

            // Parse type specifier from identifier
            if (self.check(.identifier) or self.check(.type_identifier)) {
                const type_tok = self.advance();
                const type_text = type_tok.slice(self.source);
                type_spec = parseBinaryTypeSpec(type_text) orelse {
                    const type_span = ast.SourceSpan.from(type_tok.loc);
                    if (classifyBinaryIntegerWidthRejection(type_text)) |rejection| {
                        switch (rejection) {
                            .out_of_range => try self.addRichError(
                                "integer width out of range",
                                type_span,
                                "binary integer widths are `u0`..`u65535` and `i0`..`i65535`",
                                "choose a width from 0 to 65535 bits",
                            ),
                            .noncanonical => try self.addRichError(
                                "noncanonical integer width",
                                type_span,
                                "write the width in canonical decimal with no leading zeros or `_` separators",
                                "for example `u13` rather than `u013` or `u1_3`",
                            ),
                        }
                        return error.ParseError;
                    }
                    try self.addRichError(
                        "unknown binary segment type",
                        type_span,
                        "this type specifier is not recognized",
                        "use String, utf8, utf16, utf32, u<bits>, i<bits>, or f16/f32/f64/f80/f128",
                    );
                    return error.ParseError;
                };

                // Parse an optional endianness or explicit-size modifier.
                if (self.check(.minus)) {
                    _ = self.advance();
                    if (!self.check(.identifier)) {
                        try self.addRichError(
                            "unknown binary segment modifier",
                            self.currentSpan(),
                            "expected big, little, native, or size(...)",
                            "use a supported binary segment modifier after `-`",
                        );
                        return error.ParseError;
                    }

                    const modifier_token = self.advance();
                    const modifier = modifier_token.slice(self.source);
                    if (std.mem.eql(u8, modifier, "size")) {
                        if (!ast.binarySegmentTypeAllowsExplicitSize(
                            type_spec,
                        )) {
                            try self.addRichError(
                                "size(...) is only valid for byte-string binary segments",
                                ast.SourceSpan.from(modifier_token.loc),
                                "this segment type has a fixed binary width",
                                "use size(...) only with a byte-string segment",
                            );
                            return error.ParseError;
                        }
                        _ = try self.expect(.left_paren);
                        size = try self.parseBinarySize();
                        _ = try self.expect(.right_paren);
                    } else if (std.mem.eql(u8, modifier, "big") or
                        std.mem.eql(u8, modifier, "little") or
                        std.mem.eql(u8, modifier, "native"))
                    {
                        if (!ast.binarySegmentTypeAllowsEndianness(
                            type_spec,
                        )) {
                            try self.addRichError(
                                "endianness is only valid for integer and float binary segments",
                                ast.SourceSpan.from(modifier_token.loc),
                                "this segment type has no numeric byte order",
                                "remove the endianness modifier from this segment",
                            );
                            return error.ParseError;
                        }
                        endianness = if (std.mem.eql(u8, modifier, "big"))
                            .big
                        else if (std.mem.eql(u8, modifier, "little"))
                            .little
                        else
                            .native;
                    } else {
                        try self.addRichError(
                            "unknown binary segment modifier",
                            ast.SourceSpan.from(modifier_token.loc),
                            "this modifier is not recognized",
                            "use big, little, native, or size(...)",
                        );
                        return error.ParseError;
                    }
                }
            } else {
                // `::` was consumed but no type identifier follows. Leaving the
                // segment `.default` here would silently treat `<<v::>>` as a
                // bare `u8` segment; the separator commits the author to naming
                // a type, so its absence is an error anchored on the token that
                // should have been the type.
                try self.addRichError(
                    "expected binary segment type after '::'",
                    self.currentSpan(),
                    "a type must follow `::` in a binary segment",
                    "name a type such as String, utf8, u<bits>, i<bits>, or f16/f32/f64",
                );
                return error.ParseError;
            }
        }

        return .{
            .meta = .{ .span = ast.SourceSpan.merge(seg_start, self.previousSpan()) },
            .value = value,
            .type_spec = type_spec,
            .endianness = endianness,
            .size = size,
        };
    }

    fn parseBinarySize(self: *Parser) !ast.BinarySegmentSize {
        if (self.check(.int_literal)) {
            const tok = self.advance();
            const span = ast.SourceSpan.from(tok.loc);
            const text = try self.stripNumericUnderscores(tok.slice(self.source));
            // An out-of-range or unparseable size must diagnose, never fold to
            // `0`: a silent `size(0)` weakens the binary pattern's minimum
            // length requirement so it matches buffers it should reject.
            const value = std.fmt.parseInt(u32, text, 0) catch {
                try self.addRichErrorFmt(
                    "the binary segment size `{s}` is out of range",
                    .{text},
                    span,
                    "does not fit in a 32-bit unsigned integer",
                    "binary segment sizes must be in the range 0..4294967295 (u32)",
                );
                return error.ParseError;
            };
            return .{ .literal = value };
        }
        if (self.check(.identifier)) {
            const tok = self.advance();
            return .{ .variable = try self.create(ast.VarRef, .{
                .name = try self.internToken(tok),
                .meta = .{ .span = ast.SourceSpan.from(tok.loc) },
            }) };
        }
        try self.addRichError(
            "I was expecting a size value (number or variable)",
            self.currentSpan(),
            null,
            "e.g., `size(4)` or `size(length)`",
        );
        return error.ParseError;
    }

    /// Why an integer segment spelling is not a legal type. `std.fmt.parseInt`
    /// tolerates leading zeros and `_` separators and silently wraps on
    /// overflow, so a bare parse would accept `u00`/`u1_2`/`u4294967296` as
    /// `u0`/`u12`/`u0`. Canonical acceptance and precise rejection therefore
    /// cannot both ride on one parse; the classifier below is the single
    /// authority on the boundary and the diagnostic that names it.
    const BinaryIntegerWidthRejection = enum {
        out_of_range,
        noncanonical,
    };

    /// Parse the width digits after a `u`/`i` prefix if and only if they are the
    /// canonical decimal spelling of a value in `0..=65535`: at least one digit,
    /// digits only (no `_`), and no leading zero except the single spelling
    /// `"0"`. Returns null for every noncanonical or out-of-range spelling.
    fn parseCanonicalBinaryIntegerWidth(digits: []const u8) ?u16 {
        return ast.parseCanonicalIntegerWidth(digits);
    }

    /// Classify why a `u`/`i`-prefixed spelling is not a canonical integer
    /// width, or null when it is canonical or not integer-shaped at all. The
    /// caller uses this only on the rejection path, after
    /// `parseBinaryTypeSpec` has already declined the spelling.
    fn classifyBinaryIntegerWidthRejection(text: []const u8) ?BinaryIntegerWidthRejection {
        if (text.len < 2 or (text[0] != 'u' and text[0] != 'i')) return null;
        const digits = text[1..];
        if (parseCanonicalBinaryIntegerWidth(digits) != null) return null;

        // Only a spelling whose tail is written from the integer-literal
        // character set -- digits and `_` separators -- is an attempt at a
        // width. `unit`/`integer` are `u`/`i`-prefixed words, not widths, and
        // must keep the generic "unknown binary segment type" diagnostic.
        var all_digits = digits.len > 0;
        for (digits) |character| {
            const is_digit = character >= '0' and character <= '9';
            if (!is_digit and character != '_') return null;
            if (!is_digit) all_digits = false;
        }

        // A digits-only, no-leading-zero tail that still is not canonical means
        // the value overshoots the 0..=65535 domain. A leading zero or an `_`
        // separator is a noncanonical spelling of an in-principle-valid width.
        const has_leading_zero = digits.len > 1 and digits[0] == '0';
        if (all_digits and !has_leading_zero) return .out_of_range;
        return .noncanonical;
    }

    fn parseBinaryTypeSpec(text: []const u8) ?ast.BinarySegmentType {
        // Integer types: canonical u<bits>/i<bits> for bits in 0..=65535.
        if (text.len >= 2 and (text[0] == 'u' or text[0] == 'i')) {
            const signed = text[0] == 'i';
            if (parseCanonicalBinaryIntegerWidth(text[1..])) |bits| {
                return .{ .integer = .{ .signed = signed, .bits = bits } };
            }
        }
        // Float types: f16, f32, f64, f80, f128
        if (text.len >= 2 and text[0] == 'f') {
            if (std.fmt.parseInt(u16, text[1..], 10)) |bits| {
                if (ast.isRepresentableBinaryFloatWidth(bits)) {
                    return .{ .float = .{ .bits = bits } };
                }
            } else |_| {}
        }
        // String type
        if (std.mem.eql(u8, text, "String")) return .string;
        // UTF types
        if (std.mem.eql(u8, text, "utf8")) return .utf8;
        if (std.mem.eql(u8, text, "utf16")) return .utf16;
        if (std.mem.eql(u8, text, "utf32")) return .utf32;
        return null;
    }

    // ============================================================
    // Type expression parsing
    // ============================================================

    pub fn parseTypeExpr(self: *Parser) anyerror!*const ast.TypeExpr {
        try self.enterNesting(self.currentSpan());
        defer self.leaveNesting();
        return self.parseTypeUnion();
    }

    fn parseTypeUnion(self: *Parser) !*const ast.TypeExpr {
        var first = try self.parseTypeTerm();

        if (!self.check(.pipe)) return first;

        var members: std.ArrayList(*const ast.TypeExpr) = .empty;
        try members.append(self.allocator, first);

        while (self.check(.pipe)) {
            _ = self.advance();
            self.skipNewlines();
            const member = try self.parseTypeTerm();
            try members.append(self.allocator, member);
        }

        const start = first.getMeta().span;
        first = try self.create(ast.TypeExpr, .{
            .union_type = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .members = try members.toOwnedSlice(self.allocator),
            },
        });

        return first;
    }

    fn parseTypeTerm(self: *Parser) !*const ast.TypeExpr {
        // `unquote(expr)` in type position — the type-level analogue of
        // the `pub fn unquote(name)(...)` dynamic-name form (see
        // `ast.TypeUnquoteExpr`). Contextual, exactly like the
        // expression-position form: only the shape `unquote (` triggers
        // it, so a type named `unquote` without a call never existed to
        // collide with.
        if (self.current.isUnquoteIdent(self.source) and self.peekNext() == .left_paren) {
            return self.parseUnquoteType();
        }
        switch (self.peek()) {
            .keyword_fn => return self.parseFunctionType(),
            .left_paren => return self.parseParenType(),
            .left_brace => return self.parseTupleType(),
            .left_bracket => return self.parseListType(),
            .percent_brace => return self.parseMapType(),
            .percent => return self.parseStructType(),
            .atom_literal => return self.parseAtomType(),
            .int_literal, .string_literal, .keyword_true, .keyword_false, .keyword_nil => return self.parseLiteralType(),
            .identifier, .type_identifier => return self.parseNamedType(),
            else => {
                try self.addRichErrorFmt(
                    "I was not expecting {s} in this type annotation",
                    .{
                        tokenHumanName(self.current.tag),
                    },
                    self.currentSpan(),
                    "not a valid type",
                    "types look like: `i64`, `String`, `{:ok, i64}`, or `List(i64)`",
                );
                return error.ParseError;
            },
        }
    }

    /// Parse `unquote(expr)` in TYPE position into the
    /// `TypeExpr.unquote_expr` splice node. The inner expression is the
    /// ordinary `Expr.unquote_expr` the expression grammar produces, so
    /// the ast_data codec encodes both positions identically and the
    /// macro engine's quote substitution needs no type-specific path.
    fn parseUnquoteType(self: *Parser) !*const ast.TypeExpr {
        const start = self.currentSpan();
        const expr = try self.parseUnquoteExpr();
        return self.create(ast.TypeExpr, .{
            .unquote_expr = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .expr = expr,
            },
        });
    }

    /// Parse a function TYPE: `fn(param-types) -> return-type`.
    ///
    /// This is the type-position analogue of the closure value literal
    /// `fn(name :: T, ...) -> R { body }`: it reads as the literal with
    /// the parameter names and the body erased. The parameter list is a
    /// comma-separated list of TYPES (each optionally ownership-qualified,
    /// e.g. `borrowed String`), never `name :: type`. The return type is
    /// parsed via the full type-expression parser, so it composes
    /// right-associatively without parentheses (`fn() -> fn() -> i64`) and
    /// admits arbitrary nested types, including function-typed parameters
    /// (`fn(fn() -> i64) -> i64`).
    ///
    /// CRITICAL — TYPE vs VALUE disambiguation: in type position this
    /// parser STOPS immediately after the return type. It never consumes a
    /// trailing `{ ... }` — that brace belongs to the enclosing construct
    /// (for example the body of the function whose return type this is, as
    /// in `pub fn make() -> fn() -> i64 { <body of make> }`). The closure
    /// VALUE literal (which does consume the body) is parsed by
    /// `parseAnonymousFunctionExpr`, reached only from expression position.
    fn parseFunctionType(self: *Parser) !*const ast.TypeExpr {
        const start = self.currentSpan();
        _ = try self.expect(.keyword_fn);

        if (!self.check(.left_paren)) {
            try self.addRichError(
                "I was expecting `(` to start the parameter-type list of a function type",
                self.currentSpan(),
                "a function type looks like `fn(A, B) -> C`",
                "add `()` after `fn`, even for a no-argument function type: `fn() -> T`",
            );
            return error.ParseError;
        }
        _ = self.advance();

        var params: std.ArrayList(*const ast.TypeExpr) = .empty;
        var param_ownerships: std.ArrayList(ast.Ownership) = .empty;
        var param_ownerships_explicit: std.ArrayList(bool) = .empty;

        if (!self.check(.right_paren)) {
            while (true) {
                const ownership = try self.parseOptionalOwnershipQualifier();
                const param = try self.parseTypeExpr();
                try params.append(self.allocator, param);
                try param_ownerships.append(self.allocator, ownership.ownership);
                try param_ownerships_explicit.append(self.allocator, ownership.explicit);
                if (!self.match(.comma)) break;
            }
        }

        if (!self.check(.right_paren)) {
            try self.addRichError(
                "this function type's parameter list was never closed",
                start,
                "the parameter-type list opened here",
                "add `)` to close the parameter list before the `->` return type",
            );
            return error.ParseError;
        }
        _ = self.advance();

        if (!self.check(.arrow)) {
            try self.addRichError(
                "a function type requires a `->` and a return type",
                self.currentSpan(),
                "expected `->` after the parameter-type list",
                "write the return type, for example `fn(i64) -> i64`",
            );
            return error.ParseError;
        }
        _ = self.advance();

        const return_q = try self.parseOptionalOwnershipQualifier();
        const return_type = try self.parseTypeExpr();

        return self.create(ast.TypeExpr, .{
            .function = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .params = try params.toOwnedSlice(self.allocator),
                .param_ownerships = try param_ownerships.toOwnedSlice(self.allocator),
                .param_ownerships_explicit = try param_ownerships_explicit.toOwnedSlice(self.allocator),
                .return_type = return_type,
                .return_ownership = return_q.ownership,
                .return_ownership_explicit = return_q.explicit,
            },
        });
    }

    /// Parse a parenthesized (grouped) type: `(T)`.
    ///
    /// Function types are no longer spelled with an arrow inside parens —
    /// they use the `fn(...) -> T` form parsed by `parseFunctionType`. So a
    /// `->` encountered inside these parens is a use of the removed syntax
    /// and is rejected with a diagnostic that points to the new spelling.
    /// Ordinary grouping (`(i64)`) is preserved.
    fn parseParenType(self: *Parser) !*const ast.TypeExpr {
        const start = self.currentSpan();
        _ = try self.expect(.left_paren);

        if (self.check(.arrow)) {
            try self.reportLegacyFunctionType(start);
            return error.ParseError;
        }

        const inner = try self.parseTypeExpr();

        if (self.check(.arrow) or self.check(.comma)) {
            try self.reportLegacyFunctionType(start);
            return error.ParseError;
        }

        _ = try self.expect(.right_paren);
        return self.create(ast.TypeExpr, .{
            .paren = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .inner = inner,
            },
        });
    }

    /// Emit the diagnostic for the removed `(A -> B)` function-type form,
    /// directing the author to the `fn(A) -> B` spelling.
    fn reportLegacyFunctionType(self: *Parser, open_paren: ast.SourceSpan) !void {
        try self.addRichError(
            "function types are written `fn(A) -> B`, not `(A -> B)`",
            open_paren,
            "this `(` begins the old function-type syntax, which has been removed",
            "rewrite it with `fn(...) -> ...`, e.g. `fn(i64) -> i64`, `fn() -> i64`, or `fn(A, B) -> C`",
        );
    }

    fn parseOptionalOwnershipQualifier(self: *Parser) !struct { ownership: ast.Ownership, explicit: bool } {
        if (self.match(.keyword_shared)) return .{ .ownership = .shared, .explicit = true };
        if (self.match(.keyword_unique)) return .{ .ownership = .unique, .explicit = true };
        if (self.match(.keyword_borrowed)) return .{ .ownership = .borrowed, .explicit = true };
        return .{ .ownership = .shared, .explicit = false };
    }

    fn parseTupleType(self: *Parser) !*const ast.TypeExpr {
        const start = self.currentSpan();
        _ = try self.expect(.left_brace);

        var elements: std.ArrayList(*const ast.TypeExpr) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            const elem = try self.parseTypeExpr();
            try elements.append(self.allocator, elem);
            if (!self.match(.comma)) break;
        }

        _ = try self.expect(.right_brace);

        return self.create(ast.TypeExpr, .{
            .tuple = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .elements = try elements.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseListType(self: *Parser) !*const ast.TypeExpr {
        const start = self.currentSpan();
        _ = try self.expect(.left_bracket);
        const element = try self.parseTypeExpr();
        _ = try self.expect(.right_bracket);

        return self.create(ast.TypeExpr, .{
            .list = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .element = element,
            },
        });
    }

    fn parseMapType(self: *Parser) !*const ast.TypeExpr {
        const start = self.currentSpan();
        _ = try self.expect(.percent_brace);

        var fields: std.ArrayList(ast.TypeMapField) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            const key = try self.parseTypeExpr();
            _ = try self.expect(.arrow);
            const value = try self.parseTypeExpr();
            try fields.append(self.allocator, .{ .key = key, .value = value });
            if (!self.match(.comma)) break;
        }

        _ = try self.expect(.right_brace);

        return self.create(ast.TypeExpr, .{
            .map = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .fields = try fields.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseStructType(self: *Parser) !*const ast.TypeExpr {
        const start = self.currentSpan();
        _ = try self.expect(.percent);

        const struct_name = try self.parseStructName();

        _ = try self.expect(.left_brace);

        var fields: std.ArrayList(ast.TypeStructField) = .empty;

        while (!self.check(.right_brace) and !self.check(.eof)) {
            const field_tok = try self.expectStructFieldName();
            const field_name = try self.internToken(field_tok);
            _ = try self.expect(.colon);
            const type_expr = try self.parseTypeExpr();
            try fields.append(self.allocator, .{ .name = field_name, .type_expr = type_expr });
            if (!self.match(.comma)) break;
        }

        _ = try self.expect(.right_brace);

        return self.create(ast.TypeExpr, .{
            .struct_type = .{
                .meta = .{ .span = ast.SourceSpan.merge(start, self.previousSpan()) },
                .struct_name = struct_name,
                .fields = try fields.toOwnedSlice(self.allocator),
            },
        });
    }

    fn parseAtomType(self: *Parser) !*const ast.TypeExpr {
        const tok = self.advance();
        const value = try self.parseAtomTokenValue(tok);
        return self.create(ast.TypeExpr, .{
            .literal = .{
                .meta = .{ .span = ast.SourceSpan.from(tok.loc) },
                .value = .{ .atom = try self.interner.intern(value) },
            },
        });
    }

    fn parseLiteralType(self: *Parser) !*const ast.TypeExpr {
        switch (self.peek()) {
            .int_literal => {
                const tok = self.advance();
                const span = ast.SourceSpan.from(tok.loc);
                // Strip underscores and parse base 0 like every other integer
                // literal site, so hex/octal/binary literal TYPES (`0xFF`) and
                // underscored literals round-trip instead of silently folding
                // to `0` (base-10 parse of `0xFF` formerly failed → `catch 0`,
                // turning literal type `0xFF` into literal type `0`).
                const text = try self.stripNumericUnderscores(tok.slice(self.source));
                const value = try self.parseI64Literal(text, span);
                return self.create(ast.TypeExpr, .{
                    .literal = .{ .meta = .{ .span = span }, .value = .{ .int = value } },
                });
            },
            .string_literal => {
                // String literal TYPES must normalize escapes too, so a
                // literal type `"a\nb"` equals the same runtime string value
                // (audit finding parser-2--01 / FE-02).
                const tok = self.advance();
                const value = try self.normalizeStringLiteralRaw(tok.slice(self.source));
                return self.create(ast.TypeExpr, .{
                    .literal = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) }, .value = .{ .string = try self.interner.intern(value) } },
                });
            },
            .keyword_true => {
                const tok = self.advance();
                return self.create(ast.TypeExpr, .{
                    .literal = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) }, .value = .{ .bool_val = true } },
                });
            },
            .keyword_false => {
                const tok = self.advance();
                return self.create(ast.TypeExpr, .{
                    .literal = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) }, .value = .{ .bool_val = false } },
                });
            },
            .keyword_nil => {
                const tok = self.advance();
                return self.create(ast.TypeExpr, .{
                    .literal = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) }, .value = .nil },
                });
            },
            else => {
                try self.addError("unexpected token in type literal", self.currentSpan());
                return error.ParseError;
            },
        }
    }

    fn parseNamedType(self: *Parser) !*const ast.TypeExpr {
        const tok = self.advance();
        var text = tok.slice(self.source);

        if (std.mem.eql(u8, text, "Never")) {
            return self.create(ast.TypeExpr, .{
                .never = .{ .meta = .{ .span = ast.SourceSpan.from(tok.loc) } },
            });
        }

        // Handle dot-separated type names (e.g., Zap.Project)
        if (tok.tag == .type_identifier) {
            while (self.check(.dot)) {
                const saved_lexer = self.lexer;
                const saved_current = self.current;
                const saved_previous = self.previous;
                _ = self.advance(); // consume dot
                if (self.check(.type_identifier) or self.check(.identifier)) {
                    const part = self.advance();
                    const part_text = part.slice(self.source);
                    text = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ text, part_text });
                } else {
                    // Not a type name continuation — restore the dot
                    self.lexer = saved_lexer;
                    self.current = saved_current;
                    self.previous = saved_previous;
                    break;
                }
            }
        }

        const name = try self.interner.intern(text);

        var args: std.ArrayList(*const ast.TypeExpr) = .empty;
        if (self.check(.left_paren)) {
            _ = self.advance();
            while (!self.check(.right_paren) and !self.check(.eof)) {
                const arg = try self.parseTypeExpr();
                try args.append(self.allocator, arg);
                if (!self.match(.comma)) break;
            }
            _ = try self.expect(.right_paren);
        }

        // If lowercase with no args, could be a type variable
        if (text[0] >= 'a' and text[0] <= 'z' and args.items.len == 0) {
            const known_types = [_][]const u8{
                "i8",    "i16", "i32", "i64",
                "u8",    "u16", "u32", "u64",
                "f16",   "f32", "f64", "usize",
                "isize",
            };
            for (known_types) |kt| {
                if (std.mem.eql(u8, text, kt)) {
                    return self.create(ast.TypeExpr, .{
                        .name = .{
                            .meta = .{ .span = ast.SourceSpan.from(tok.loc) },
                            .name = name,
                            .args = &[_]*const ast.TypeExpr{},
                        },
                    });
                }
            }
            return self.create(ast.TypeExpr, .{
                .variable = .{
                    .meta = .{ .span = ast.SourceSpan.from(tok.loc) },
                    .name = name,
                },
            });
        }

        return self.create(ast.TypeExpr, .{
            .name = .{
                .meta = .{ .span = ast.SourceSpan.merge(ast.SourceSpan.from(tok.loc), self.previousSpan()) },
                .name = name,
                .args = try args.toOwnedSlice(self.allocator),
            },
        });
    }

    // ============================================================
    // Helper: convert expression to pattern (for assignment LHS)
    // ============================================================

    fn exprToPattern(self: *Parser, expr: *const ast.Expr) !*const ast.Pattern {
        try self.enterNesting(expr.getMeta().span);
        defer self.leaveNesting();
        switch (expr.*) {
            .var_ref => |v| {
                const name = self.interner.get(v.name);
                if (std.mem.eql(u8, name, "_")) {
                    return self.create(ast.Pattern, .{ .wildcard = .{ .meta = v.meta } });
                }
                return self.create(ast.Pattern, .{ .bind = .{ .meta = v.meta, .name = v.name } });
            },
            .int_literal => |v| {
                return self.create(ast.Pattern, .{ .literal = .{ .int = .{ .meta = v.meta, .value = v.value } } });
            },
            .tuple => |v| {
                var elements: std.ArrayList(*const ast.Pattern) = .empty;
                for (v.elements) |elem| {
                    try elements.append(self.allocator, try self.exprToPattern(elem));
                }
                return self.create(ast.Pattern, .{
                    .tuple = .{ .meta = v.meta, .elements = try elements.toOwnedSlice(self.allocator) },
                });
            },
            .list => |v| {
                var elements: std.ArrayList(*const ast.Pattern) = .empty;
                for (v.elements) |elem| {
                    try elements.append(self.allocator, try self.exprToPattern(elem));
                }
                return self.create(ast.Pattern, .{
                    .list = .{ .meta = v.meta, .elements = try elements.toOwnedSlice(self.allocator) },
                });
            },
            .list_cons_expr => |v| {
                var heads: std.ArrayList(*const ast.Pattern) = .empty;
                var tail_expr: *const ast.Expr = expr;
                while (tail_expr.* == .list_cons_expr) {
                    const cons = tail_expr.list_cons_expr;
                    try heads.append(self.allocator, try self.exprToPattern(cons.head));
                    tail_expr = cons.tail;
                }
                return self.create(ast.Pattern, .{
                    .list_cons = .{
                        .meta = v.meta,
                        .heads = try heads.toOwnedSlice(self.allocator),
                        .tail = try self.exprToPattern(tail_expr),
                    },
                });
            },
            .atom_literal => |v| {
                return self.create(ast.Pattern, .{ .literal = .{ .atom = .{ .meta = v.meta, .value = v.value } } });
            },
            .string_literal => |v| {
                return self.create(ast.Pattern, .{ .literal = .{ .string = .{ .meta = v.meta, .value = v.value } } });
            },
            .bool_literal => |v| {
                return self.create(ast.Pattern, .{ .literal = .{ .bool_lit = .{ .meta = v.meta, .value = v.value } } });
            },
            .nil_literal => |v| {
                return self.create(ast.Pattern, .{ .literal = .{ .nil = .{ .meta = v.meta } } });
            },
            .binary_literal => |v| {
                return self.create(ast.Pattern, .{
                    .binary = .{ .meta = v.meta, .segments = v.segments },
                });
            },
            else => {
                try self.addError("invalid pattern", expr.getMeta().span);
                return error.ParseError;
            },
        }
    }

    fn checkStructFieldName(self: *const Parser) bool {
        return self.check(.identifier) or self.check(.keyword_struct);
    }

    fn expectStructFieldName(self: *Parser) !Token {
        if (self.checkStructFieldName()) {
            return self.advance();
        }
        try self.addError("I was expecting a struct field name", self.currentSpan());
        return error.ParseError;
    }

    fn expectIdentifierOrType(self: *Parser) !Token {
        if (self.check(.identifier) or self.check(.type_identifier)) {
            return self.advance();
        }
        try self.addError("I was expecting an identifier", self.currentSpan());
        return error.ParseError;
    }
};

/// Return true when `text` matches the `Z<digits>` shape required for
/// the `@code` attribute value on a `pub error` declaration. The
/// research brief specifies the canonical form as a `Z` followed by one
/// or more ASCII digits — anything else gets a precise parser-time
/// error rather than propagating an ambiguous string downstream.
fn isValidErrorCodeBareword(text: []const u8) bool {
    if (text.len < 2) return false;
    if (text[0] != 'Z') return false;
    for (text[1..]) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

/// Human-readable names for token tags, used in error messages.
fn tokenHumanName(tag: Token.Tag) []const u8 {
    return switch (tag) {
        .keyword_pub => "`pub`",
        .keyword_fn => "`fn`",
        .keyword_macro => "`macro`",
        .keyword_struct => "`struct`",
        .keyword_union => "`union`",
        .keyword_if => "`if`",
        .keyword_else => "`else`",
        .keyword_case => "`case`",
        .keyword_cond => "`cond`",
        .keyword_type => "`type`",
        .keyword_opaque => "`opaque`",
        .keyword_alias => "`alias`",
        .keyword_import => "`import`",
        .keyword_true => "`true`",
        .keyword_false => "`false`",
        .keyword_nil => "`nil`",
        .keyword_and => "`and`",
        .keyword_or => "`or`",
        .keyword_not => "`not`",
        .keyword_rem => "`rem`",
        .keyword_panic => "`panic`",
        .keyword_only => "`only`",
        .keyword_except => "`except`",
        .keyword_as => "`as`",
        .left_paren => "`(`",
        .right_paren => "`)`",
        .left_bracket => "`[`",
        .right_bracket => "`]`",
        .left_brace => "`{`",
        .right_brace => "`}`",
        .comma => "`,`",
        .colon => "`:`",
        .dot => "`.`",
        .arrow => "`->`",
        .back_arrow => "`<-`",
        .double_colon => "`::`",
        .pipe => "`|`",
        .pipe_operator => "`|>`",
        .equal => "`=`",
        .equal_equal => "`==`",
        .not_equal => "`!=`",
        .less => "`<`",
        .greater => "`>`",
        .less_equal => "`<=`",
        .greater_equal => "`>=`",
        .plus => "`+`",
        .minus => "`-`",
        .star => "`*`",
        .slash => "`/`",
        .diamond => "`<>`",
        .left_angle_angle => "`<<`",
        .right_angle_angle => "`>>`",
        .bang => "`!`",
        .caret => "`^`",
        .at_sign => "`@`",
        .identifier => "an identifier",
        .type_identifier => "a struct name",
        .int_literal => "a number",
        .float_literal => "a number",
        .string_literal => "a string",
        .atom_literal => "an atom",
        .newline => "a newline",
        .eof => "end of file",
        .invalid => "an invalid token",
        .tilde_arrow => "`~>`",
        .double_ampersand => "`&&`",
        .double_pipe => "`||`",
        .plus_plus => "`++`",
        else => Token.tagName(tag),
    };
}

// ============================================================
// Tests
// ============================================================

const FailOnceAllocator = struct {
    backing_allocator: std.mem.Allocator,
    fail_index: usize,
    allocation_index: usize = 0,
    failed: bool = false,

    fn init(backing_allocator: std.mem.Allocator, fail_index: usize) FailOnceAllocator {
        return .{
            .backing_allocator = backing_allocator,
            .fail_index = fail_index,
        };
    }

    fn allocator(self: *FailOnceAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        const current_index = self.allocation_index;
        self.allocation_index += 1;
        if (!self.failed and current_index == self.fail_index) {
            self.failed = true;
            return null;
        }
        return self.backing_allocator.rawAlloc(len, alignment, return_address);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        return self.backing_allocator.rawResize(memory, alignment, new_len, return_address);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        return self.backing_allocator.rawRemap(memory, alignment, new_len, return_address);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
        const self: *FailOnceAllocator = @ptrCast(@alignCast(ctx));
        self.backing_allocator.rawFree(memory, alignment, return_address);
    }
};

test "numeric literal normalization propagates OutOfMemory during underscore removal" {
    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();

    var fail_once_allocator = FailOnceAllocator.init(std.testing.allocator, 0);
    var parser = Parser.initWithSharedInterner(fail_once_allocator.allocator(), "1_000", &interner, 0);
    defer parser.deinit();

    try std.testing.expectError(error.OutOfMemory, parser.parseExpr());
    try std.testing.expect(fail_once_allocator.failed);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
}

test "string literal normalization propagates OutOfMemory during escape processing" {
    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();

    var fail_once_allocator = FailOnceAllocator.init(std.testing.allocator, 0);
    var parser = Parser.initWithSharedInterner(fail_once_allocator.allocator(), "\"\\n\"", &interner, 0);
    defer parser.deinit();

    try std.testing.expectError(error.OutOfMemory, parser.parseExpr());
    try std.testing.expect(fail_once_allocator.failed);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
}

test "parser init propagates OutOfMemory while allocating owned interner" {
    var fail_once_allocator = FailOnceAllocator.init(std.testing.allocator, 0);

    try std.testing.expectError(error.OutOfMemory, Parser.init(fail_once_allocator.allocator(), ""));
    try std.testing.expect(fail_once_allocator.failed);
}

test "dotted union-name assembly propagates OutOfMemory without interning partial name" {
    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();

    const source =
        \\union IO.Mode {
        \\  Read
        \\}
    ;

    var fail_once_allocator = FailOnceAllocator.init(std.testing.allocator, 0);
    var parser = Parser.initWithSharedInterner(fail_once_allocator.allocator(), source, &interner, 0);
    defer parser.deinit();

    try std.testing.expectError(error.OutOfMemory, parser.parseProgram());
    try std.testing.expect(fail_once_allocator.failed);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expect(interner.lookupExisting("IO.Mode") == null);
    try std.testing.expect(interner.lookupExisting(".Mode") == null);
    try std.testing.expect(interner.lookupExisting("IO.") == null);
    try std.testing.expect(interner.lookupExisting("IOMode") == null);
}

test "parser diagnostic formatting propagates OutOfMemory" {
    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();

    var fail_once_allocator = FailOnceAllocator.init(std.testing.allocator, 0);
    var parser = Parser.initWithSharedInterner(fail_once_allocator.allocator(), ")", &interner, 0);
    defer parser.deinit();

    try std.testing.expectError(error.OutOfMemory, parser.parseExpr());
    try std.testing.expect(fail_once_allocator.failed);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
}

test "top-level fn is rejected" {
    const source =
        \\fn foo() {
        \\  42
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const result = parser.parseProgram();
    try std.testing.expectError(error.ParseError, result);
}

test "top-level pub fn is also rejected" {
    const source =
        \\pub fn foo() {
        \\  42
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const result = parser.parseProgram();
    try std.testing.expectError(error.ParseError, result);
}

test "non-script mode still rejects top-level fn" {
    // Guards the scoping of the script-mode carve-out: a parser
    // constructed WITHOUT script mode must keep the existing rule
    // fully intact. Complements the unconditional `:4545`/`:4561`
    // tests above by proving the default `Parser.init` path is
    // byte-identical to the pre-script-mode behavior.
    const source =
        \\fn main(args) {
        \\  42
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expect(!parser.script_mode);
    const result = parser.parseProgram();
    try std.testing.expectError(error.ParseError, result);
}

test "script-mode parser hoists single top-level main/1" {
    // The script-mode carve-out parses a literal top-level
    // `main/1` (via the same function machinery used inside struct
    // bodies) and hoists it — AST-level, no source rewriting —
    // into the reserved synthetic wrapper struct
    // `__ZapScriptMain`, whose name cannot collide with any
    // user-declarable struct (struct names must start with an
    // uppercase letter; a `__`-prefixed name is unreachable). The
    // file's own structs are preserved as their own modules.
    const source =
        \\pub struct Greeter {
        \\  pub fn greet() -> String {
        \\    "hi"
        \\  }
        \\}
        \\
        \\fn main(args :: [String]) -> u8 {
        \\  Greeter.greet()
        \\  0
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.initScript(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expect(parser.script_mode);
    const program = try parser.parseProgram();

    // The user's own struct survives as a normal module.
    var found_user_struct = false;
    var found_synthetic = false;
    var synthetic_struct: ?ast.StructDecl = null;
    for (program.structs) |struct_decl| {
        const name = try struct_decl.name.toDottedString(arena.allocator(), parser.interner);
        if (std.mem.eql(u8, name, "Greeter")) found_user_struct = true;
        if (std.mem.eql(u8, name, "__ZapScriptMain")) {
            found_synthetic = true;
            synthetic_struct = struct_decl;
        }
    }
    try std.testing.expect(found_user_struct);
    try std.testing.expect(found_synthetic);

    // The synthetic wrapper holds exactly one function: main/1.
    const wrapper = synthetic_struct.?;
    try std.testing.expectEqual(@as(usize, 1), wrapper.items.len);
    try std.testing.expect(wrapper.items[0] == .function);
    const main_fn = wrapper.items[0].function;
    try std.testing.expectEqualStrings("main", parser.interner.get(main_fn.name));
    try std.testing.expectEqual(@as(usize, 1), main_fn.clauses.len);
    try std.testing.expectEqual(@as(usize, 1), main_fn.clauses[0].params.len);

    // It is also surfaced as a top-level struct_decl item so the
    // collector registers it like any other module.
    var top_items_have_synthetic = false;
    for (program.top_items) |item| {
        switch (item) {
            .struct_decl => |sd| {
                const n = try sd.name.toDottedString(arena.allocator(), parser.interner);
                if (std.mem.eql(u8, n, "__ZapScriptMain")) top_items_have_synthetic = true;
            },
            else => {},
        }
    }
    try std.testing.expect(top_items_have_synthetic);
}

test "script-mode parser preserves a single literal main/1 with no other top-level fns" {
    const source =
        \\fn main(args :: [String]) -> u8 {
        \\  IO.puts("ok")
        \\  0
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.initScript(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    const name = try program.structs[0].name.toDottedString(arena.allocator(), parser.interner);
    try std.testing.expectEqualStrings("__ZapScriptMain", name);
    try std.testing.expectEqual(@as(usize, 1), program.structs[0].items.len);
    try std.testing.expect(program.structs[0].items[0] == .function);
}

test "parse simple function" {
    const source =
        \\pub struct Test {
        \\  pub fn add(x :: i64, y :: i64) -> i64 {
        \\    x + y
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    try std.testing.expectEqual(@as(usize, 1), program.structs[0].items.len);
    try std.testing.expect(program.structs[0].items[0] == .function);
    try std.testing.expectEqual(ast.Ownership.shared, program.structs[0].items[0].function.clauses[0].params[0].ownership);
}

test "parse unique param ownership annotation" {
    const source =
        \\pub struct Test {
        \\  pub fn use(handle :: unique String) {
        \\    handle
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(ast.Ownership.unique, program.structs[0].items[0].function.clauses[0].params[0].ownership);
}

test "parse borrowed param ownership annotation" {
    const source =
        \\pub struct Test {
        \\  pub fn use(handle :: borrowed String) {
        \\    handle
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(ast.Ownership.borrowed, program.structs[0].items[0].function.clauses[0].params[0].ownership);
}

test "parse protocol param ownership annotation" {
    const source =
        \\pub protocol Disposable(item) {
        \\  fn dispose(state :: unique Disposable(item)) -> Nil
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.top_items.len);
    try std.testing.expect(program.top_items[0] == .protocol);
    const protocol = program.top_items[0].protocol;
    try std.testing.expectEqual(@as(usize, 1), protocol.functions.len);
    try std.testing.expectEqual(@as(usize, 1), protocol.functions[0].params.len);
    try std.testing.expectEqual(ast.Ownership.unique, protocol.functions[0].params[0].ownership);
    try std.testing.expect(protocol.functions[0].params[0].ownership_explicit);
}

test "parse function type ownership annotations" {
    const source =
        \\pub struct Test {
        \\  pub fn apply(f :: fn(borrowed String) -> unique String) {
        \\    f
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const fn_type = program.structs[0].items[0].function.clauses[0].params[0].type_annotation.?.function;
    try std.testing.expectEqual(ast.Ownership.borrowed, fn_type.param_ownerships[0]);
    try std.testing.expectEqual(ast.Ownership.unique, fn_type.return_ownership);
}

test "parse fn() -> T function type (nullary)" {
    // The new function-TYPE surface: `fn() -> i64` mirrors the closure
    // value literal `fn() -> i64 { ... }` with parameter names and body
    // erased. In type position the parser must STOP before any `{`.
    const source = "fn() -> i64";

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const type_expr = try parser.parseTypeExpr();
    try std.testing.expect(type_expr.* == .function);
    try std.testing.expectEqual(@as(usize, 0), type_expr.function.params.len);
    try std.testing.expect(type_expr.function.return_type.* == .name);
}

test "parse fn(A) -> T function type (unary)" {
    const source = "fn(i64) -> i64";

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const type_expr = try parser.parseTypeExpr();
    try std.testing.expect(type_expr.* == .function);
    try std.testing.expectEqual(@as(usize, 1), type_expr.function.params.len);
    try std.testing.expect(type_expr.function.params[0].* == .name);
    try std.testing.expect(type_expr.function.return_type.* == .name);
}

test "parse fn(A, B) -> T function type (binary)" {
    const source = "fn(i64, i64) -> Bool";

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const type_expr = try parser.parseTypeExpr();
    try std.testing.expect(type_expr.* == .function);
    try std.testing.expectEqual(@as(usize, 2), type_expr.function.params.len);
    try std.testing.expect(type_expr.function.return_type.* == .name);
}

test "parse fn function type with ownership qualifiers" {
    const source = "fn(borrowed String) -> unique String";

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const type_expr = try parser.parseTypeExpr();
    try std.testing.expect(type_expr.* == .function);
    try std.testing.expectEqual(ast.Ownership.borrowed, type_expr.function.param_ownerships[0]);
    try std.testing.expectEqual(ast.Ownership.unique, type_expr.function.return_ownership);
}

test "parse right-associative nested fn function type" {
    // `fn() -> fn() -> i64` parses as a function returning a function
    // returning i64 — no parentheses needed, the return type recurses
    // through parseTypeExpr.
    const source = "fn() -> fn() -> i64";

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const type_expr = try parser.parseTypeExpr();
    try std.testing.expect(type_expr.* == .function);
    try std.testing.expectEqual(@as(usize, 0), type_expr.function.params.len);
    try std.testing.expect(type_expr.function.return_type.* == .function);
    try std.testing.expect(type_expr.function.return_type.function.return_type.* == .name);
}

test "parse fn function type with a closure parameter type" {
    // `fn(fn() -> i64) -> i64` — the param is itself a function type with
    // its own arrow, parsed via the recursive type parser.
    const source = "fn(fn() -> i64) -> i64";

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const type_expr = try parser.parseTypeExpr();
    try std.testing.expect(type_expr.* == .function);
    try std.testing.expectEqual(@as(usize, 1), type_expr.function.params.len);
    try std.testing.expect(type_expr.function.params[0].* == .function);
    try std.testing.expect(type_expr.function.return_type.* == .name);
}

test "parse fn function type stops before a trailing brace (type vs value)" {
    // In TYPE position the parser must NOT consume a `{` body — that brace
    // belongs to the enclosing construct (e.g. an enclosing fn's body).
    // After parsing `fn() -> i64` the next token must still be `{`.
    const source = "fn() -> i64 { 42 }";

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const type_expr = try parser.parseTypeExpr();
    try std.testing.expect(type_expr.* == .function);
    try std.testing.expect(parser.check(.left_brace));
}

test "parse return-position fn function type — brace is the outer fn body" {
    // `pub fn make() -> fn() -> i64 { <body> }`: the return TYPE is
    // `fn() -> i64`; the `{` after it opens `make`'s body, not a closure.
    const source =
        \\pub struct Maker {
        \\  pub fn make() -> fn() -> i64 {
        \\    fn() -> i64 { 7 }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const clause = program.structs[0].items[0].function.clauses[0];
    try std.testing.expect(clause.return_type.?.* == .function);
    try std.testing.expect(clause.return_type.?.function.return_type.* == .name);
    try std.testing.expect(clause.body != null);
}

test "old arrow-in-parens function type is now a parse error" {
    // The old `(A -> B)` function-type form is removed: an arrow inside a
    // parenthesized type must now be a clean parse error directing the
    // author to the `fn(A) -> B` spelling.
    const source = "(i64 -> i64)";

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const result = parser.parseTypeExpr();
    try std.testing.expectError(error.ParseError, result);
}

test "old nullary arrow-in-parens function type is now a parse error" {
    const source = "( -> i64)";

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const result = parser.parseTypeExpr();
    try std.testing.expectError(error.ParseError, result);
}

test "grouped-paren type still parses after removing arrow form" {
    // Removing the arrow-in-parens function type must NOT break ordinary
    // parenthesized grouping: `(i64)` is still a paren type wrapping i64.
    const source = "(i64)";

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const type_expr = try parser.parseTypeExpr();
    try std.testing.expect(type_expr.* == .paren);
    try std.testing.expect(type_expr.paren.inner.* == .name);
}

test "parse struct" {
    const source =
        \\pub struct Foo {
        \\  pub fn bar() -> i64 {
        \\    42
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    try std.testing.expectEqual(@as(usize, 1), program.structs[0].items.len);
}

test "parse type declaration" {
    const source = "type Result(a, e) = {:ok, a} | {:error, e}\n";

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.top_items.len);
    try std.testing.expect(program.top_items[0] == .type_decl);
}

test "parse if expression" {
    const source =
        \\pub struct Test {
        \\  pub fn foo(x :: i64) -> i64 {
        \\    if x > 0 {
        \\      x
        \\    } else {
        \\      0
        \\    }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
}

test "parse case expression" {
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
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
}

test "parse binary operators" {
    const source =
        \\pub struct Test {
        \\  pub fn calc(x :: i64, y :: i64) -> i64 {
        \\    x + y * 2
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);

    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expectEqual(@as(usize, 1), body.len);

    const expr = body[0].expr;
    try std.testing.expect(expr.* == .binary_op);
    try std.testing.expectEqual(ast.BinaryOp.Op.add, expr.binary_op.op);
}

test "parse tuple and list" {
    const source =
        \\pub struct Test {
        \\  pub fn foo() {
        \\    {1, 2, 3}
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
}

test "parse refinement predicate" {
    const source =
        \\pub struct Test {
        \\  pub fn abs(x :: i64) -> i64 if x < 0 {
        \\    -x
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    try std.testing.expect(func.clauses[0].refinement != null);
}

test "parse a where bound on a function clause" {
    const source =
        \\pub struct Test {
        \\  pub fn double(value :: width) -> width where width :: Integer {
        \\    value
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const clause = program.structs[0].items[0].function.clauses[0];
    try std.testing.expectEqual(@as(usize, 1), clause.type_bounds.len);
    try std.testing.expectEqualStrings("width", parser.interner.get(clause.type_bounds[0].variable));
    try std.testing.expectEqual(@as(usize, 1), clause.type_bounds[0].bound.parts.len);
    try std.testing.expectEqualStrings("Integer", parser.interner.get(clause.type_bounds[0].bound.parts[0]));
    try std.testing.expect(clause.body != null);
}

test "parse several where bounds on the next line, before a guard and after raises" {
    const source =
        \\pub struct Test {
        \\  pub fn pick(left :: first, right :: second) -> first raises Pick.Error
        \\    where first :: Integer, second :: Pick.Width if left > 0 {
        \\    left
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const clause = program.structs[0].items[0].function.clauses[0];
    try std.testing.expect(clause.raises != null);
    try std.testing.expectEqual(@as(usize, 2), clause.type_bounds.len);
    try std.testing.expectEqualStrings("first", parser.interner.get(clause.type_bounds[0].variable));
    try std.testing.expectEqualStrings("second", parser.interner.get(clause.type_bounds[1].variable));
    try std.testing.expectEqual(@as(usize, 2), clause.type_bounds[1].bound.parts.len);
    try std.testing.expectEqualStrings("Width", parser.interner.get(clause.type_bounds[1].bound.parts[1]));
    try std.testing.expect(clause.refinement != null);
}

test "a clause without a where bound has no bounds" {
    const source =
        \\pub struct Test {
        \\  pub fn plain(value :: i64) -> i64 {
        \\    value
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 0), program.structs[0].items[0].function.clauses[0].type_bounds.len);
}

test "a where bound needs a type variable, `::` and a struct name" {
    const malformed_sources = [_][]const u8{
        "pub struct Test {\n  pub fn f(value :: n) -> n where :: Integer {\n    value\n  }\n}\n",
        "pub struct Test {\n  pub fn f(value :: n) -> n where n Integer {\n    value\n  }\n}\n",
        "pub struct Test {\n  pub fn f(value :: n) -> n where n :: {\n    value\n  }\n}\n",
        "pub struct Test {\n  pub fn f(value :: n) -> n where n :: Integer, {\n    value\n  }\n}\n",
    };
    for (malformed_sources) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try Parser.init(arena.allocator(), source);
        defer parser.deinit();
        try std.testing.expectError(error.ParseError, parser.parseProgram());
        try std.testing.expect(parser.errors.items.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "where") != null);
    }
}

test "parse assignment" {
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
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expectEqual(@as(usize, 2), body.len);
    try std.testing.expect(body[0] == .assignment);
}

test "parse function call" {
    const source =
        \\pub struct Test {
        \\  pub fn foo() {
        \\    bar(1, 2)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expectEqual(@as(usize, 1), body.len);
    try std.testing.expect(body[0].expr.* == .call);
}

test "parse quoted atom literals with double quotes" {
    const source =
        \\pub struct Test {
        \\  pub fn main() {
        \\    {:"Arena.Other", :"with-hyphen"}
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const body = program.structs[0].items[0].function.clauses[0].body.?;
    const tuple = body[0].expr;
    try std.testing.expect(tuple.* == .tuple);
    try std.testing.expectEqualStrings("Arena.Other", parser.interner.get(tuple.tuple.elements[0].atom_literal.value));
    try std.testing.expectEqualStrings("with-hyphen", parser.interner.get(tuple.tuple.elements[1].atom_literal.value));
}

test "parse quoted atom interpolation syntax" {
    const source =
        \\pub struct Test {
        \\  pub fn main(name) {
        \\    :"Arena.#{name}"
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const body = program.structs[0].items[0].function.clauses[0].body.?;
    try std.testing.expect(body[0].expr.* == .string_interpolation);
    try std.testing.expectEqual(@as(usize, 2), body[0].expr.string_interpolation.parts.len);
}

test "parse unprefixed qualified function slash arity as expression, not function ref" {
    const source =
        \\pub struct Test {
        \\  pub fn main() {
        \\    Arena.main/1
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const body = program.structs[0].items[0].function.clauses[0].body.?;
    try std.testing.expect(body[0].expr.* != .function_ref);
    try std.testing.expect(body[0].expr.* == .binary_op);
    try std.testing.expectEqual(ast.BinaryOp.Op.div, body[0].expr.binary_op.op);
}

test "parse ampersand qualified function slash arity as function ref" {
    const source =
        \\pub struct Test {
        \\  pub fn main() {
        \\    &Arena.main/1
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const body = program.structs[0].items[0].function.clauses[0].body.?;
    try std.testing.expect(body[0].expr.* == .function_ref);
    try std.testing.expectEqual(@as(u32, 1), body[0].expr.function_ref.arity);
    try std.testing.expectEqualStrings("main", parser.interner.get(body[0].expr.function_ref.function));
}

test "parse pipe operator" {
    const source =
        \\pub struct Test {
        \\  pub fn foo(x) {
        \\    x |> bar(1)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expect(body[0].expr.* == .pipe);
}

test "parse struct declaration" {
    const source =
        \\pub struct User {
        \\  struct {
        \\    name :: String
        \\    age :: i64
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);

    var found_struct = false;
    for (program.structs[0].items) |item| {
        if (item == .struct_decl) {
            found_struct = true;
            try std.testing.expectEqual(@as(usize, 2), item.struct_decl.fields.len);
        }
    }
    try std.testing.expect(found_struct);
}

test "parser records field-default expression on a top-level pub struct" {
    // Field defaults are a general `pub struct` feature (Phase 1.1 of
    // the error-system roadmap): `field :: Type = expr` captures the
    // default expression on `StructFieldDecl.default`. The first field
    // is undefaulted, the second carries a `0` integer literal default.
    const source =
        \\pub struct Counter {
        \\  name :: String
        \\  value :: i64 = 0
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    const counter_struct = program.structs[0];
    try std.testing.expectEqual(@as(usize, 2), counter_struct.fields.len);

    // Field 0 — `name :: String` — has no default.
    try std.testing.expect(counter_struct.fields[0].default == null);

    // Field 1 — `value :: i64 = 0` — carries an integer-literal default.
    const value_field_default = counter_struct.fields[1].default orelse return error.TestExpectedDefault;
    try std.testing.expect(value_field_default.* == .int_literal);
    try std.testing.expectEqual(@as(i128, 0), value_field_default.int_literal.value);
}

test "parser records field-default expressions across mixed types" {
    // Exercise the parser surface across every default-expression
    // shape the Phase 1.1 acceptance criteria call out: a string
    // literal, a narrow integer literal, a wide integer literal,
    // and an empty list literal. The HIR/typecheck layers handle the
    // narrowing and element-type propagation downstream — the parser
    // only needs to surface the raw expression on every field.
    const source =
        \\pub struct Config {
        \\  host :: String = "localhost"
        \\  port :: u16 = 8080
        \\  timeout :: i64 = 5000
        \\  tags :: [String] = []
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const config = program.structs[0];
    try std.testing.expectEqual(@as(usize, 4), config.fields.len);

    const host_default = config.fields[0].default orelse return error.TestExpectedDefault;
    try std.testing.expect(host_default.* == .string_literal);

    const port_default = config.fields[1].default orelse return error.TestExpectedDefault;
    try std.testing.expect(port_default.* == .int_literal);
    try std.testing.expectEqual(@as(i128, 8080), port_default.int_literal.value);

    const timeout_default = config.fields[2].default orelse return error.TestExpectedDefault;
    try std.testing.expect(timeout_default.* == .int_literal);

    const tags_default = config.fields[3].default orelse return error.TestExpectedDefault;
    try std.testing.expect(tags_default.* == .list);
    try std.testing.expectEqual(@as(usize, 0), tags_default.list.elements.len);
}

test "parser leaves undefaulted fields with null default" {
    // Mixed defaulted + required fields. The required `host` field
    // must carry a null default; the defaulted `port` field must
    // carry a non-null default. This guards against a future
    // refactor accidentally always populating `.default`.
    const source =
        \\pub struct Server {
        \\  port :: u16 = 8080
        \\  host :: String
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const server = program.structs[0];
    try std.testing.expectEqual(@as(usize, 2), server.fields.len);
    try std.testing.expect(server.fields[0].default != null);
    try std.testing.expect(server.fields[1].default == null);
}

test "parse panic expression" {
    const source =
        \\pub struct Test {
        \\  pub fn foo() {
        \\    panic("oops")
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expect(body[0].expr.* == .panic_expr);
}

test "parse local function" {
    const source =
        \\pub struct Test {
        \\  pub fn outer(x :: i64) -> String {
        \\    fn inner(s :: String) -> String {
        \\      s
        \\    }
        \\    inner("ok")
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expect(body.len >= 2);
    try std.testing.expect(body[0] == .function_decl);
}

test "parse struct with types and functions" {
    const source =
        \\pub struct Foo {
        \\  type Result(a, e) = {:ok, a} | {:error, e}
        \\
        \\  pub fn b(s :: String) -> String {
        \\    s <> "foo"
        \\  }
        \\
        \\  pub fn a(x :: i64) -> String {
        \\    fn b(n :: i64) -> String {
        \\      int_to_string(n)
        \\    }
        \\    b("other")
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    try std.testing.expectEqual(@as(usize, 3), program.structs[0].items.len);
}

test "parse top-level defstruct" {
    const source =
        \\pub struct User {
        \\  name :: String
        \\  age :: i64
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.top_items.len);
    const sd = program.top_items[0].struct_decl;
    try std.testing.expect(sd.name.parts.len > 0);
    try std.testing.expectEqual(@as(usize, 2), sd.fields.len);
}

test "parse data struct field named struct" {
    const source =
        \\pub struct Function {
        \\  struct :: Type
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const function_struct = program.top_items[0].struct_decl;
    try std.testing.expectEqual(@as(usize, 1), function_struct.fields.len);
    try std.testing.expectEqualStrings("struct", parser.interner.get(function_struct.fields[0].name));
}

test "parse defstruct extends" {
    const source =
        \\pub struct Shape {
        \\  color :: String
        \\}
        \\
        \\pub struct Circle extends Shape {
        \\  radius :: f64
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 2), program.top_items.len);
    const circle = program.top_items[1].struct_decl;
    try std.testing.expect(circle.parent != null);
    try std.testing.expectEqual(@as(usize, 1), circle.fields.len);
}

test "parse union declaration" {
    const source =
        \\pub union Color {
        \\  Red,
        \\  Green,
        \\  Blue
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.top_items.len);
    const ed = program.top_items[0].union_decl;
    try std.testing.expectEqual(@as(usize, 3), ed.variants.len);
}

test "parse struct extends" {
    const source =
        \\pub struct Animal {
        \\  pub fn breathe() -> String {
        \\    "inhale"
        \\  }
        \\}
        \\
        \\pub struct Dog extends Animal {
        \\  pub fn speak() -> String {
        \\    "woof"
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 2), program.structs.len);
    try std.testing.expect(program.structs[1].parent != null);
}

test "parse struct literal field named struct" {
    const source =
        \\pub struct Test {
        \\  pub fn main() {
        \\    %Function{struct: Arena, name: :main, arity: 1}
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const body = program.structs[0].items[0].function.clauses[0].body.?;
    const literal = body[0].expr;
    try std.testing.expect(literal.* == .struct_expr);
    try std.testing.expectEqual(@as(usize, 3), literal.struct_expr.fields.len);
    try std.testing.expectEqualStrings("struct", parser.interner.get(literal.struct_expr.fields[0].name));
}

test "parse struct pattern field named struct" {
    const source =
        \\pub struct Test {
        \\  pub fn main(%Function{struct: target_type, name: name, arity: arity}) {
        \\    target_type
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const params = program.structs[0].items[0].function.clauses[0].params;
    try std.testing.expectEqual(@as(usize, 1), params.len);
    try std.testing.expect(params[0].pattern.* == .struct_pattern);
    try std.testing.expectEqualStrings("struct", parser.interner.get(params[0].pattern.struct_pattern.fields[0].name));
}

test "parse struct init with type annotation" {
    const source =
        \\pub struct Point {
        \\  x :: f64
        \\  y :: f64
        \\}
        \\
        \\pub struct Test {
        \\  pub fn main() {
        \\    %{x: 1.0, y: 2.0} :: Point
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    // Should have Point (field-only) + Test (struct-like)
    try std.testing.expectEqual(@as(usize, 2), program.top_items.len);
    try std.testing.expectEqual(@as(usize, 2), program.structs.len);
    // Test is the second struct (struct-like), Point is first (field-only)
    const func = program.structs[1].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expect(body[0].expr.* == .struct_expr);
}

test "parse private struct" {
    const source =
        \\struct Internal {
        \\  pub fn helper() -> i64 {
        \\    42
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    try std.testing.expect(program.structs[0].is_private);
    try std.testing.expectEqual(@as(usize, 1), program.top_items.len);
    try std.testing.expect(program.top_items[0] == .priv_struct_decl);
}

test "parse defmacrop inside struct" {
    const source =
        \\pub struct Foo {
        \\  macro helper(x) {
        \\    x
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    try std.testing.expectEqual(@as(usize, 1), program.structs[0].items.len);
    try std.testing.expect(program.structs[0].items[0] == .priv_macro);
    try std.testing.expectEqual(ast.FunctionDecl.Visibility.private, program.structs[0].items[0].priv_macro.visibility);
}

test "parse macro named case and case call expression" {
    const source =
        \\pub struct Foo {
        \\  pub macro case(name :: Expr, body :: Expr) -> Expr {
        \\    body
        \\  }
        \\
        \\  pub fn run() -> String {
        \\    case("label") {
        \\      "ok"
        \\    }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    try std.testing.expectEqual(@as(usize, 2), program.structs[0].items.len);
    try std.testing.expect(program.structs[0].items[0] == .macro);

    const run_function = program.structs[0].items[1].function;
    const body = run_function.clauses[0].body.?;
    try std.testing.expectEqual(@as(usize, 1), body.len);
    try std.testing.expect(body[0] == .expr);
    try std.testing.expect(body[0].expr.* == .call);
    try std.testing.expect(body[0].expr.call.callee.* == .var_ref);
    const callee_name = parser.interner.get(body[0].expr.call.callee.var_ref.name);
    try std.testing.expectEqualStrings("case", callee_name);
}

test "parse struct is_private false by default" {
    const source =
        \\pub struct Foo {
        \\  pub fn bar() -> i64 {
        \\    1
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    try std.testing.expect(!program.structs[0].is_private);
}

test "parse typed struct attribute" {
    const source =
        \\pub struct Foo {
        \\  @label :: String = "hello world"
        \\  pub fn bar() -> i64 {
        \\    1
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    try std.testing.expectEqual(@as(usize, 2), program.structs[0].items.len);
    // First item is the attribute
    try std.testing.expect(program.structs[0].items[0] == .attribute);
    const attr = program.structs[0].items[0].attribute;
    try std.testing.expectEqualStrings("label", parser.interner.get(attr.name));
    try std.testing.expect(attr.type_expr != null);
    try std.testing.expect(attr.value != null);
    // Second item is the function
    try std.testing.expect(program.structs[0].items[1] == .function);
}

test "parse marker attribute" {
    const source =
        \\pub struct Foo {
        \\  @debug
        \\  pub fn bar() -> i64 {
        \\    1
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    try std.testing.expectEqual(@as(usize, 2), program.structs[0].items.len);
    const attr = program.structs[0].items[0].attribute;
    try std.testing.expectEqualStrings("debug", parser.interner.get(attr.name));
    try std.testing.expect(attr.type_expr == null);
    try std.testing.expect(attr.value == null);
}

test "parse multiple attributes on same function" {
    const source =
        \\pub struct Foo {
        \\  @label :: String = "does something"
        \\  @deprecated :: String = "use bar2 instead"
        \\  pub fn bar() -> i64 {
        \\    1
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    // 2 attributes + 1 function = 3 items
    try std.testing.expectEqual(@as(usize, 3), program.structs[0].items.len);
    try std.testing.expect(program.structs[0].items[0] == .attribute);
    try std.testing.expect(program.structs[0].items[1] == .attribute);
    try std.testing.expect(program.structs[0].items[2] == .function);

    const label = program.structs[0].items[0].attribute;
    try std.testing.expectEqualStrings("label", parser.interner.get(label.name));

    const dep = program.structs[0].items[1].attribute;
    try std.testing.expectEqualStrings("deprecated", parser.interner.get(dep.name));
}

test "parse struct-level attribute" {
    const source =
        \\pub struct Foo {
        \\  @label :: String = "A struct"
        \\  @version :: String = "1.0.0"
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    try std.testing.expectEqual(@as(usize, 2), program.structs[0].items.len);
    try std.testing.expect(program.structs[0].items[0] == .attribute);
    try std.testing.expect(program.structs[0].items[1] == .attribute);

    const label = program.structs[0].items[0].attribute;
    try std.testing.expectEqualStrings("label", parser.interner.get(label.name));

    const version = program.structs[0].items[1].attribute;
    try std.testing.expectEqualStrings("version", parser.interner.get(version.name));
}

test "parse attribute with integer value" {
    const source =
        \\pub struct Foo {
        \\  @timeout :: i64 = 5000
        \\  pub fn connect() -> i64 {
        \\    1
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 2), program.structs[0].items.len);
    const attr = program.structs[0].items[0].attribute;
    try std.testing.expectEqualStrings("timeout", parser.interner.get(attr.name));
    try std.testing.expect(attr.type_expr != null);
    try std.testing.expect(attr.value != null);
    // Value should be an int literal
    try std.testing.expect(attr.value.?.* == .int_literal);
}

test "parse attribute with list value" {
    const source =
        \\pub struct Foo {
        \\  @flags :: List(Atom) = [:read, :write]
        \\  pub fn connect() -> i64 {
        \\    1
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 2), program.structs[0].items.len);
    const attr = program.structs[0].items[0].attribute;
    try std.testing.expectEqualStrings("flags", parser.interner.get(attr.name));
    try std.testing.expect(attr.value.?.* == .list);
}

test "parse error pipe ~> with block handler" {
    const source =
        \\pub struct Test {
        \\  pub fn run() -> String {
        \\    read_file("test.txt")
        \\    |> parse()
        \\    ~> {
        \\      :not_found -> "default"
        \\    }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expect(body.len > 0);
    // The expression should be an error_pipe
    try std.testing.expect(body[0].expr.* == .error_pipe);
}

test "parse error pipe ~> with function handler" {
    const source =
        \\pub struct Test {
        \\  pub fn run() -> String {
        \\    read_file("test.txt")
        \\    |> parse()
        \\    ~> handle_error()
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expect(body.len > 0);
    try std.testing.expect(body[0].expr.* == .error_pipe);
}

test "parse with expression: multi-step + else (Phase 3.c)" {
    const source =
        \\pub struct Test {
        \\  pub fn run() -> String {
        \\    with Result.Ok(a) <- step1(),
        \\         Result.Ok(b) <- step2(a) {
        \\      combine(a, b)
        \\    } else {
        \\      Result.Error(e) -> e
        \\    }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expect(body.len > 0);
    try std.testing.expect(body[0].expr.* == .with_expr);
    const we = body[0].expr.with_expr;
    try std.testing.expectEqual(@as(usize, 2), we.steps.len);
    try std.testing.expect(we.else_clauses != null);
    try std.testing.expectEqual(@as(usize, 1), we.else_clauses.?.len);
}

test "parse with expression: else-less form (Phase 3.c)" {
    const source =
        \\pub struct Test {
        \\  pub fn run() -> String {
        \\    with Result.Ok(a) <- step1() {
        \\      a
        \\    }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expect(body[0].expr.* == .with_expr);
    const we = body[0].expr.with_expr;
    try std.testing.expectEqual(@as(usize, 1), we.steps.len);
    try std.testing.expect(we.else_clauses == null);
}

test "parse with: bare `with` identifier is not hijacked (Phase 3.c)" {
    // `with` followed by `=`/an operator keeps its identifier reading, so a
    // local named `with` still parses as an ordinary binding/read, not as
    // the `with` keyword form (the next token cannot begin a pattern).
    const source =
        \\pub struct Test {
        \\  pub fn run() -> i64 {
        \\    with = compute()
        \\    with + 1
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    // No statement in the body is a `with_expr`: the first is an
    // assignment to a local named `with`, the second a `with + 1` read.
    for (body) |stmt| {
        if (stmt == .expr) try std.testing.expect(stmt.expr.* != .with_expr);
    }
}

test "parse keyword list expression desugars to tuples" {
    const source = "[name: \"Brian\", age: 42]";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    // Should be a list of 2 tuple elements
    try std.testing.expect(expr.* == .list);
    try std.testing.expectEqual(@as(usize, 2), expr.list.elements.len);

    // First: {:name, "Brian"}
    const first = expr.list.elements[0];
    try std.testing.expect(first.* == .tuple);
    try std.testing.expectEqual(@as(usize, 2), first.tuple.elements.len);
    try std.testing.expect(first.tuple.elements[0].* == .atom_literal);
    try std.testing.expect(first.tuple.elements[1].* == .string_literal);

    // Second: {:age, 42}
    const second = expr.list.elements[1];
    try std.testing.expect(second.* == .tuple);
    try std.testing.expect(second.tuple.elements[0].* == .atom_literal);
    try std.testing.expect(second.tuple.elements[1].* == .int_literal);
    try std.testing.expectEqual(@as(i64, 42), second.tuple.elements[1].int_literal.value);
}

test "parse use declaration with bare keyword options" {
    const source =
        \\pub struct TestProg {
        \\  use Zest.Runner, pattern: "test/**/*_test.zap"
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const use_decl = program.structs[0].items[0].use_decl;
    const opts = use_decl.opts orelse return error.MissingUseOptions;

    try std.testing.expect(opts.* == .list);
    try std.testing.expectEqual(@as(usize, 1), opts.list.elements.len);

    const option = opts.list.elements[0];
    try std.testing.expect(option.* == .tuple);
    try std.testing.expectEqual(@as(usize, 2), option.tuple.elements.len);
    try std.testing.expect(option.tuple.elements[0].* == .atom_literal);
    try std.testing.expectEqualStrings("pattern", parser.interner.get(option.tuple.elements[0].atom_literal.value));
    try std.testing.expect(option.tuple.elements[1].* == .string_literal);
    try std.testing.expectEqualStrings("test/**/*_test.zap", parser.interner.get(option.tuple.elements[1].string_literal.value));
}

test "parse use declaration with explicit empty option list" {
    const source =
        \\pub struct TestProg {
        \\  use Zest.Runner, []
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const use_decl = program.structs[0].items[0].use_decl;
    const opts = use_decl.opts orelse return error.MissingUseOptions;

    try std.testing.expect(opts.* == .list);
    try std.testing.expectEqual(@as(usize, 0), opts.list.elements.len);
}

test "parse keyword list pattern desugars to tuple patterns" {
    const source = "[name: n, age: a]";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const pat = try parser.parsePattern();
    try std.testing.expect(pat.* == .list);
    try std.testing.expectEqual(@as(usize, 2), pat.list.elements.len);

    // First: {:name, n} tuple pattern
    const first = pat.list.elements[0];
    try std.testing.expect(first.* == .tuple);
    try std.testing.expectEqual(@as(usize, 2), first.tuple.elements.len);
    try std.testing.expect(first.tuple.elements[0].* == .literal);
    try std.testing.expect(first.tuple.elements[1].* == .bind);
}

test "parse non-keyword list unchanged" {
    const source = "[1, 2, 3]";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    try std.testing.expect(expr.* == .list);
    try std.testing.expectEqual(@as(usize, 3), expr.list.elements.len);
    try std.testing.expect(expr.list.elements[0].* == .int_literal);
    try std.testing.expect(expr.list.elements[1].* == .int_literal);
    try std.testing.expect(expr.list.elements[2].* == .int_literal);
}

test "parse for comprehension" {
    const source = "for x <- items { x * 2 }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    try std.testing.expect(expr.* == .for_expr);
    try std.testing.expect(expr.for_expr.filter == null);
    try std.testing.expect(expr.for_expr.iterable.* == .var_ref);
    try std.testing.expect(expr.for_expr.body.* == .binary_op);
    // Bare identifier still parses as a Pattern.bind, preserving the
    // legacy single-name binding form.
    try std.testing.expect(expr.for_expr.var_pattern.* == .bind);
    try std.testing.expect(expr.for_expr.var_type_annotation == null);
}

test "parse for comprehension with filter" {
    const source = "for x <- items, x > 0 { x }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    try std.testing.expect(expr.* == .for_expr);
    try std.testing.expect(expr.for_expr.filter != null);
    try std.testing.expect(expr.for_expr.filter.?.* == .binary_op);
}

test "parse for comprehension with tuple-destructure pattern" {
    const source = "for {k, v} <- pairs { v }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    try std.testing.expect(expr.* == .for_expr);
    try std.testing.expect(expr.for_expr.var_pattern.* == .tuple);
    try std.testing.expectEqual(@as(usize, 2), expr.for_expr.var_pattern.tuple.elements.len);
    try std.testing.expect(expr.for_expr.var_pattern.tuple.elements[0].* == .bind);
    try std.testing.expect(expr.for_expr.var_pattern.tuple.elements[1].* == .bind);
    try std.testing.expect(expr.for_expr.var_type_annotation == null);
}

test "parse for comprehension with type annotation on bare bind" {
    const source = "for x :: i64 <- numbers { x }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    try std.testing.expect(expr.* == .for_expr);
    try std.testing.expect(expr.for_expr.var_pattern.* == .bind);
    try std.testing.expect(expr.for_expr.var_type_annotation != null);
    try std.testing.expect(expr.for_expr.var_type_annotation.?.* == .name);
    const name_id = expr.for_expr.var_type_annotation.?.name.name;
    try std.testing.expectEqualStrings("i64", parser.interner.get(name_id));
}

test "parse for comprehension with destructure + type annotation" {
    const source = "for {k, v} :: {Atom, i64} <- pairs { v }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    try std.testing.expect(expr.* == .for_expr);
    try std.testing.expect(expr.for_expr.var_pattern.* == .tuple);
    try std.testing.expect(expr.for_expr.var_type_annotation != null);
    try std.testing.expect(expr.for_expr.var_type_annotation.?.* == .tuple);
    try std.testing.expectEqual(@as(usize, 2), expr.for_expr.var_type_annotation.?.tuple.elements.len);
}

test "parse for comprehension with cons pattern" {
    const source = "for [head | _tail] <- nested { head }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    try std.testing.expect(expr.* == .for_expr);
    try std.testing.expect(expr.for_expr.var_pattern.* == .list_cons);
}

test "parse for comprehension with tagged tuple pattern" {
    const source = "for {:ok, n} <- results { n }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    try std.testing.expect(expr.* == .for_expr);
    try std.testing.expect(expr.for_expr.var_pattern.* == .tuple);
    try std.testing.expectEqual(@as(usize, 2), expr.for_expr.var_pattern.tuple.elements.len);
    // First element is the :ok atom literal.
    try std.testing.expect(expr.for_expr.var_pattern.tuple.elements[0].* == .literal);
}

test "parse for comprehension annotation + filter" {
    const source = "for x :: i64 <- numbers, x > 0 { x }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    try std.testing.expect(expr.* == .for_expr);
    try std.testing.expect(expr.for_expr.var_pattern.* == .bind);
    try std.testing.expect(expr.for_expr.var_type_annotation != null);
    try std.testing.expect(expr.for_expr.filter != null);
}

test "parse list cons expression [h | t]" {
    const source = "[1 | rest]";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    try std.testing.expect(expr.* == .list_cons_expr);
    try std.testing.expect(expr.list_cons_expr.head.* == .int_literal);
    try std.testing.expect(expr.list_cons_expr.tail.* == .var_ref);
}

test "parse trailing block as last argument" {
    const source = "foo(\"name\") { 1 + 2 }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    // Should be a call with 2 args: "name" and a block
    try std.testing.expect(expr.* == .call);
    try std.testing.expectEqual(@as(usize, 2), expr.call.args.len);
    try std.testing.expect(expr.call.args[0].* == .string_literal);
    try std.testing.expect(expr.call.args[1].* == .block);
}

test "parse nested trailing blocks" {
    const source = "describe(\"math\") { test(\"add\") { 1 + 1 } }";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    // describe("math") { ... } → call with 2 args
    try std.testing.expect(expr.* == .call);
    try std.testing.expectEqual(@as(usize, 2), expr.call.args.len);
    try std.testing.expect(expr.call.args[0].* == .string_literal);
    // The block contains a test(...) { ... } call
    try std.testing.expect(expr.call.args[1].* == .block);
}

test "missing call paren before trailing block reports one focused parser error" {
    const source =
        \\pub struct BooleanTest {
        \\  describe("negate/1" {
        \\    test("will negate bool") {
        \\      assert(Bool.negate(false))
        \\      reject(Bool.negate(true))
        \\    }
        \\  }
        \\
        \\  fn check_positive(x :: i64) -> String {
        \\    case x > 0 {
        \\      true -> "positive"
        \\      false -> "not positive"
        \\    }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const result = parser.parseProgram();
    try std.testing.expectError(error.ParseError, result);
    try std.testing.expectEqual(@as(usize, 1), parser.errors.items.len);

    const parse_error = parser.errors.items[0];
    try std.testing.expectEqualStrings("I was expecting `)` before this block", parse_error.message);
    try std.testing.expect(parse_error.label != null);
    try std.testing.expectEqualStrings("block starts here, but the call argument list is still open", parse_error.label.?);
    try std.testing.expect(parse_error.help != null);
    try std.testing.expectEqualStrings("add `)` before `{` to close the call argument list", parse_error.help.?);
    try std.testing.expectEqual(@as(u8, '{'), source[parse_error.span.start]);
}

test "missing call paren before body block preserves disabled trailing block boundary" {
    const source =
        \\pub struct GuardRecovery {
        \\  fn classify(x :: i64) -> String if Bool.negate(x > 0 {
        \\    "not positive"
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const result = parser.parseProgram();
    try std.testing.expectError(error.ParseError, result);
    try std.testing.expectEqual(@as(usize, 1), parser.errors.items.len);

    const parse_error = parser.errors.items[0];
    try std.testing.expectEqualStrings("I was expecting `)` before this block", parse_error.message);
    try std.testing.expect(parse_error.label != null);
    try std.testing.expectEqualStrings("block starts here, but the call argument list is still open", parse_error.label.?);
    try std.testing.expect(parse_error.help != null);
    try std.testing.expectEqualStrings("add `)` before `{` to close the call argument list", parse_error.help.?);
    try std.testing.expectEqual(@as(u8, '{'), source[parse_error.span.start]);
}

test "parse sigil desugars to function call" {
    const source =
        \\pub struct Test {
        \\  pub fn run() -> String {
        \\    ~z"hello zig"
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    const expr = body[0].expr;

    // ~z"hello zig" desugars to sigil_z("hello zig", [])
    try std.testing.expect(expr.* == .call);
    try std.testing.expectEqualStrings("sigil_z", parser.interner.get(expr.call.callee.var_ref.name));
    try std.testing.expectEqual(@as(usize, 2), expr.call.args.len);
    try std.testing.expect(expr.call.args[0].* == .string_literal);
    try std.testing.expect(expr.call.args[1].* == .list);
    try std.testing.expectEqual(@as(usize, 0), expr.call.args[1].list.elements.len);
}

test "parse multi-char sigil" {
    const source =
        \\pub struct Test {
        \\  pub fn run() -> String {
        \\    ~sql"SELECT * FROM users"
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    const expr = body[0].expr;

    try std.testing.expect(expr.* == .call);
    try std.testing.expectEqualStrings("sigil_sql", parser.interner.get(expr.call.callee.var_ref.name));
}

test "parse ~s sigil desugars to sigil_s call" {
    const source =
        \\pub struct Test {
        \\  pub fn run() -> String {
        \\    ~s"hello world"
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    const expr = body[0].expr;

    try std.testing.expect(expr.* == .call);
    try std.testing.expectEqualStrings("sigil_s", parser.interner.get(expr.call.callee.var_ref.name));
    try std.testing.expectEqual(@as(usize, 2), expr.call.args.len);
    try std.testing.expect(expr.call.args[0].* == .string_literal);
    try std.testing.expect(expr.call.args[1].* == .list);
}

test "parse ~w sigil desugars to sigil_w call" {
    const source =
        \\pub struct Test {
        \\  pub fn run() -> String {
        \\    ~w"foo bar baz"
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    const expr = body[0].expr;

    try std.testing.expect(expr.* == .call);
    try std.testing.expectEqualStrings("sigil_w", parser.interner.get(expr.call.callee.var_ref.name));
}

test "parse &Struct.function/arity as function_ref" {
    const source =
        \\pub struct Test {
        \\  pub fn run() {
        \\    &Math.double/1
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    const expr = body[0].expr;

    try std.testing.expect(expr.* == .function_ref);
    try std.testing.expect(expr.function_ref.struct_name != null);
    try std.testing.expectEqualStrings("Math", parser.interner.get(expr.function_ref.struct_name.?.parts[0]));
    try std.testing.expectEqualStrings("double", parser.interner.get(expr.function_ref.function));
    try std.testing.expectEqual(@as(u32, 1), expr.function_ref.arity);
}

test "parse &function/arity as local function_ref" {
    const source =
        \\pub struct Test {
        \\  pub fn run() {
        \\    &double/1
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    const expr = body[0].expr;

    try std.testing.expect(expr.* == .function_ref);
    try std.testing.expect(expr.function_ref.struct_name == null);
    try std.testing.expectEqualStrings("double", parser.interner.get(expr.function_ref.function));
    try std.testing.expectEqual(@as(u32, 1), expr.function_ref.arity);
}

test "parse &function/arity rejects out-of-range arity instead of folding to zero" {
    const source =
        \\pub struct Test {
        \\  pub fn run() {
        \\    &double/4294967296
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expectError(error.ParseError, parser.parseProgram());
    try std.testing.expect(parser.errors.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "Invalid function arity") != null);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "4294967296") != null);
}

test "parse &function/arity rejects non-decimal arity instead of folding to zero" {
    const source =
        \\pub struct Test {
        \\  pub fn run() {
        \\    &double/0x1
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expectError(error.ParseError, parser.parseProgram());
    try std.testing.expect(parser.errors.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "Invalid function arity") != null);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "0x1") != null);
}

test "parse import filter rejects out-of-range arity instead of folding to zero" {
    const source =
        \\pub struct Test {
        \\  import Math, only: [double: 4294967296]
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expectError(error.ParseError, parser.parseProgram());
    try std.testing.expect(parser.errors.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "Invalid function arity") != null);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "4294967296") != null);
}

test "parse import filter rejects non-decimal arity instead of folding to zero" {
    const source =
        \\pub struct Test {
        \\  import Math, only: [double: 0x1]
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expectError(error.ParseError, parser.parseProgram());
    try std.testing.expect(parser.errors.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "Invalid function arity") != null);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "0x1") != null);
}

test "parse anonymous function expression" {
    const source =
        \\pub struct Test {
        \\  pub fn run() {
        \\    fn(x :: i64) -> i64 {
        \\      x + 1
        \\    }
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    const expr = body[0].expr;

    try std.testing.expect(expr.* == .anonymous_function);
    try std.testing.expectEqual(@as(usize, 1), expr.anonymous_function.decl.clauses.len);
    try std.testing.expectEqual(@as(usize, 1), expr.anonymous_function.decl.clauses[0].params.len);
}

test "parse protocol declaration" {
    const source =
        \\pub protocol Enumerable {
        \\  fn each(collection, callback :: fn(member) -> member) -> collection
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.top_items.len);

    const proto = program.top_items[0].protocol;
    try std.testing.expectEqual(@as(usize, 1), proto.name.parts.len);
    try std.testing.expectEqual(@as(usize, 1), proto.functions.len);
    try std.testing.expectEqual(false, proto.is_private);

    const sig = proto.functions[0];
    try std.testing.expectEqual(@as(usize, 2), sig.params.len);
    // First param: collection (no type annotation)
    try std.testing.expect(sig.params[0].type_annotation == null);
    // Second param: callback (has type annotation)
    try std.testing.expect(sig.params[1].type_annotation != null);
    // Return type present
    try std.testing.expect(sig.return_type != null);
}

test "parse protocol with multiple function signatures" {
    const source =
        \\pub protocol Collection {
        \\  fn size(collection) -> i64
        \\  fn empty?(collection) -> Bool
        \\  fn contains?(collection, value :: member) -> Bool
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const proto = program.top_items[0].protocol;
    try std.testing.expectEqual(@as(usize, 3), proto.functions.len);
    try std.testing.expectEqual(@as(usize, 1), proto.functions[0].params.len);
    try std.testing.expectEqual(@as(usize, 1), proto.functions[1].params.len);
    try std.testing.expectEqual(@as(usize, 2), proto.functions[2].params.len);
}

test "parse impl declaration" {
    const source =
        \\pub impl Enumerable for List {
        \\  pub fn each(list :: [member], callback :: fn(member) -> member) -> [member] {
        \\    :zig.List.eachFn(list, callback)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.top_items.len);

    const impl_d = program.top_items[0].impl_decl;
    try std.testing.expectEqual(@as(usize, 1), impl_d.protocol_name.parts.len);
    try std.testing.expectEqual(@as(usize, 1), impl_d.target_type.parts.len);
    try std.testing.expectEqual(@as(usize, 1), impl_d.functions.len);
    try std.testing.expectEqual(false, impl_d.is_private);
}

test "parse impl with multiple functions" {
    const source =
        \\pub impl Enumerable for List {
        \\  pub fn each(list :: [member], callback :: fn(member) -> member) -> [member] {
        \\    :zig.List.eachFn(list, callback)
        \\  }
        \\
        \\  pub fn reduce(list :: [member], acc :: result, callback :: fn(result, member) -> result) -> result {
        \\    :zig.List.reduceFn(list, acc, callback)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const impl_d = program.top_items[0].impl_decl;
    try std.testing.expectEqual(@as(usize, 2), impl_d.functions.len);
}

test "parse private protocol" {
    const source =
        \\protocol Internal {
        \\  fn process(item) -> item
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const proto = program.top_items[0].priv_protocol;
    try std.testing.expectEqual(true, proto.is_private);
    try std.testing.expectEqual(@as(usize, 1), proto.functions.len);
}

test "parse private impl" {
    const source =
        \\impl Printable for MyType {
        \\  pub fn to_string(value :: MyType) -> String {
        \\    "MyType"
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const impl_d = program.top_items[0].priv_impl_decl;
    try std.testing.expectEqual(true, impl_d.is_private);
    try std.testing.expectEqual(@as(usize, 1), impl_d.functions.len);
}

test "parse impl with generic type parameters" {
    const source =
        \\pub impl Enumerable for Map(K, V) {
        \\  pub fn next(map :: %{K => V}) -> {Atom, {K, V}, %{K => V}} {
        \\    :zig.Map.next(map)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const impl_d = program.top_items[0].impl_decl;
    try std.testing.expectEqual(@as(usize, 1), impl_d.target_type.parts.len);
    try std.testing.expectEqual(@as(usize, 2), impl_d.type_params.len);
    // Verify the parameters are K and V in order
    const k_name = parser.interner.get(impl_d.type_params[0]);
    const v_name = parser.interner.get(impl_d.type_params[1]);
    try std.testing.expectEqualStrings("K", k_name);
    try std.testing.expectEqualStrings("V", v_name);
    try std.testing.expectEqual(@as(usize, 1), impl_d.functions.len);
}

test "parse impl with single type parameter" {
    const source =
        \\pub impl Enumerable for List(T) {
        \\  pub fn next(list :: [T]) -> {Atom, T, [T]} {
        \\    :zig.List.next(list)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const impl_d = program.top_items[0].impl_decl;
    try std.testing.expectEqual(@as(usize, 1), impl_d.type_params.len);
    try std.testing.expectEqualStrings("T", parser.interner.get(impl_d.type_params[0]));
}

test "parse impl with no type parameters keeps existing shape" {
    const source =
        \\pub impl Enumerable for Range {
        \\  pub fn next(range :: Range) -> {Atom, i64, Range} {
        \\    :zig.Range.next(range)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const impl_d = program.top_items[0].impl_decl;
    try std.testing.expectEqual(@as(usize, 0), impl_d.type_params.len);
}

test "parse impl rejects nested type expression as type parameter" {
    const source =
        \\pub impl Enumerable for Map(List(K), V) {
        \\  pub fn next(map :: Map) -> Map { map }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    // Type-parameter slot must be a bare name. Nested calls like
    // `List(K)` inside the impl header parens belong to a future
    // where-clause / partial-application syntax — for now reject.
    const result = parser.parseProgram();
    try std.testing.expectError(error.ParseError, result);
}

// ============================================================
// Parametric pub struct / pub union header tests (Phase 1.1.5).
// Mirrors the parse_impl_with_*_type_parameters block above. A bare
// struct/union name with no `(...)` keeps the existing concrete shape
// (empty `type_params`); `(T)` declares one type parameter and `(K, V)`
// declares multiple. Nested type expressions like `List(K)` are not
// allowed in the header slot.
// ============================================================

test "parse pub struct with single type parameter" {
    const source =
        \\pub struct Box(T) {
        \\  value :: T
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
    const sd = program.structs[0];
    try std.testing.expectEqual(@as(usize, 1), sd.type_params.len);
    try std.testing.expectEqualStrings("T", parser.interner.get(sd.type_params[0]));
    try std.testing.expectEqual(@as(usize, 1), sd.fields.len);
}

test "parse pub struct with multiple type parameters" {
    const source =
        \\pub struct Pair(A, B) {
        \\  left :: A
        \\  right :: B
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const sd = program.structs[0];
    try std.testing.expectEqual(@as(usize, 2), sd.type_params.len);
    try std.testing.expectEqualStrings("A", parser.interner.get(sd.type_params[0]));
    try std.testing.expectEqualStrings("B", parser.interner.get(sd.type_params[1]));
}

test "parse pub struct without type parameters keeps existing shape" {
    const source =
        \\pub struct Plain {
        \\  value :: i64
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const sd = program.structs[0];
    try std.testing.expectEqual(@as(usize, 0), sd.type_params.len);
}

test "parse pub struct rejects nested type expression in header" {
    const source =
        \\pub struct Bad(List(T)) {
        \\  value :: T
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const result = parser.parseProgram();
    try std.testing.expectError(error.ParseError, result);
}

test "parse pub union with single type parameter" {
    const source =
        \\pub union Option(T) {
        \\  Some :: T
        \\  None
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const ud = program.top_items[0].union_decl;
    try std.testing.expectEqual(@as(usize, 1), ud.type_params.len);
    try std.testing.expectEqualStrings("T", parser.interner.get(ud.type_params[0]));
    try std.testing.expectEqual(@as(usize, 2), ud.variants.len);
}

test "parse pub union with multiple type parameters" {
    const source =
        \\pub union Result(T, E) {
        \\  Ok :: T
        \\  Error :: E
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const ud = program.top_items[0].union_decl;
    try std.testing.expectEqual(@as(usize, 2), ud.type_params.len);
    try std.testing.expectEqualStrings("T", parser.interner.get(ud.type_params[0]));
    try std.testing.expectEqualStrings("E", parser.interner.get(ud.type_params[1]));
}

test "parse pub union without type parameters keeps existing shape" {
    const source =
        \\pub union Color {
        \\  Red
        \\  Green
        \\  Blue
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const ud = program.top_items[0].union_decl;
    try std.testing.expectEqual(@as(usize, 0), ud.type_params.len);
    try std.testing.expectEqual(@as(usize, 3), ud.variants.len);
}

test "parse pub union rejects nested type expression in header" {
    const source =
        \\pub union Bad(List(T)) {
        \\  Some :: T
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const result = parser.parseProgram();
    try std.testing.expectError(error.ParseError, result);
}

test "parse struct literal with single type argument" {
    // `%Box(i64){value: 42}` records the i64 type-arg on the literal
    // so the type checker can substitute it through the struct's
    // formal parameter `T` when validating the field expressions.
    const source =
        \\pub struct Box(T) {
        \\  value :: T
        \\}
        \\pub struct Demo {
        \\  pub fn build() -> Box {
        \\    %Box(i64){value: 42}
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    // Find the build/0 clause's lone body expression and verify the
    // struct_expr it produces carries one TypeExpr argument.
    const demo = program.structs[1];
    var found_box_call = false;
    for (demo.items) |item| {
        if (item != .function) continue;
        const fn_decl = item.function;
        if (fn_decl.clauses.len == 0) continue;
        const body = fn_decl.clauses[0].body orelse continue;
        if (body.len != 1) continue;
        const stmt = body[0];
        if (stmt != .expr) continue;
        const expr = stmt.expr;
        if (expr.* != .struct_expr) continue;
        try std.testing.expectEqual(@as(usize, 1), expr.struct_expr.type_args.len);
        try std.testing.expect(expr.struct_expr.type_args[0].* == .name);
        try std.testing.expectEqualStrings("i64", parser.interner.get(expr.struct_expr.type_args[0].name.name));
        found_box_call = true;
    }
    try std.testing.expect(found_box_call);
}

test "parse struct literal with multiple type arguments" {
    // `%Pair(i64, String){...}` parses two type-arg slots.
    const source =
        \\pub struct Pair(A, B) {
        \\  left :: A
        \\  right :: B
        \\}
        \\pub struct Demo {
        \\  pub fn build() -> Pair {
        \\    %Pair(i64, String){left: 1, right: "hi"}
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const demo = program.structs[1];
    var found_pair_call = false;
    for (demo.items) |item| {
        if (item != .function) continue;
        const body = item.function.clauses[0].body orelse continue;
        if (body.len != 1) continue;
        const expr = body[0].expr;
        if (expr.* != .struct_expr) continue;
        try std.testing.expectEqual(@as(usize, 2), expr.struct_expr.type_args.len);
        found_pair_call = true;
    }
    try std.testing.expect(found_pair_call);
}

test "parse struct literal without type arguments keeps empty slice" {
    // Backwards-compatibility: `%Plain{value: 1}` still parses with
    // an empty `type_args` slice — every existing concrete literal in
    // the codebase must keep working.
    const source =
        \\pub struct Plain { value :: i64 }
        \\pub struct Demo {
        \\  pub fn build() -> Plain {
        \\    %Plain{value: 1}
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const demo = program.structs[1];
    var found_plain_call = false;
    for (demo.items) |item| {
        if (item != .function) continue;
        const body = item.function.clauses[0].body orelse continue;
        if (body.len != 1) continue;
        const expr = body[0].expr;
        if (expr.* != .struct_expr) continue;
        try std.testing.expectEqual(@as(usize, 0), expr.struct_expr.type_args.len);
        found_plain_call = true;
    }
    try std.testing.expect(found_plain_call);
}

test "parse parametric tagged-union variant construction with payload" {
    // `Option(i64).Some(42)` must parse as a tagged-union variant
    // constructor whose receiver is the *applied* `Option(i64)` form,
    // not as `call(Option, [i64]).Some(42)` (which would treat
    // `Option(i64)` as a function call). The result is `call(struct_ref(
    // name=[Option,Some], type_args=[i64]), [42])` so the existing HIR
    // variant matcher picks it up.
    const source =
        \\pub union Option(T) {
        \\  Some :: T
        \\  None
        \\}
        \\pub struct Demo {
        \\  pub fn build() -> Option {
        \\    Option(i64).Some(42)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const demo = program.structs[0];
    var found_variant_call = false;
    for (demo.items) |item| {
        if (item != .function) continue;
        const body = item.function.clauses[0].body orelse continue;
        if (body.len != 1) continue;
        const expr = body[0].expr;
        try std.testing.expect(expr.* == .call);
        const call = expr.call;
        try std.testing.expect(call.callee.* == .struct_ref);
        const sr = call.callee.struct_ref;
        try std.testing.expectEqual(@as(usize, 2), sr.name.parts.len);
        try std.testing.expectEqualStrings("Option", parser.interner.get(sr.name.parts[0]));
        try std.testing.expectEqualStrings("Some", parser.interner.get(sr.name.parts[1]));
        try std.testing.expectEqual(@as(usize, 1), sr.type_args.len);
        try std.testing.expect(sr.type_args[0].* == .name);
        try std.testing.expectEqualStrings("i64", parser.interner.get(sr.type_args[0].name.name));
        try std.testing.expectEqual(@as(usize, 1), call.args.len);
        found_variant_call = true;
    }
    try std.testing.expect(found_variant_call);
}

test "parse parametric tagged-union nullary variant construction" {
    // `Option(i64).None` is a nullary variant constructor on the
    // applied form. It produces a bare `struct_ref` with two parts
    // and the type_args attached — no enclosing call.
    const source =
        \\pub union Option(T) {
        \\  Some :: T
        \\  None
        \\}
        \\pub struct Demo {
        \\  pub fn build() -> Option {
        \\    Option(i64).None
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const demo = program.structs[0];
    var found_nullary = false;
    for (demo.items) |item| {
        if (item != .function) continue;
        const body = item.function.clauses[0].body orelse continue;
        if (body.len != 1) continue;
        const expr = body[0].expr;
        try std.testing.expect(expr.* == .struct_ref);
        const sr = expr.struct_ref;
        try std.testing.expectEqual(@as(usize, 2), sr.name.parts.len);
        try std.testing.expectEqualStrings("Option", parser.interner.get(sr.name.parts[0]));
        try std.testing.expectEqualStrings("None", parser.interner.get(sr.name.parts[1]));
        try std.testing.expectEqual(@as(usize, 1), sr.type_args.len);
        try std.testing.expectEqualStrings("i64", parser.interner.get(sr.type_args[0].name.name));
        found_nullary = true;
    }
    try std.testing.expect(found_nullary);
}

test "parse percent-prefixed parametric tagged-union variant construction" {
    // `%Option(i64).Some(42)` is the `%`-prefixed parallel form.
    // It also produces a `call(struct_ref(name=[Option,Some],
    // type_args=[i64]), [42])` shape — identical to the unprefixed
    // form so a single downstream matcher handles both.
    const source =
        \\pub union Option(T) {
        \\  Some :: T
        \\  None
        \\}
        \\pub struct Demo {
        \\  pub fn build() -> Option {
        \\    %Option(i64).Some(42)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const demo = program.structs[0];
    var found_variant_call = false;
    for (demo.items) |item| {
        if (item != .function) continue;
        const body = item.function.clauses[0].body orelse continue;
        if (body.len != 1) continue;
        const expr = body[0].expr;
        try std.testing.expect(expr.* == .call);
        const call = expr.call;
        try std.testing.expect(call.callee.* == .struct_ref);
        const sr = call.callee.struct_ref;
        try std.testing.expectEqual(@as(usize, 2), sr.name.parts.len);
        try std.testing.expectEqualStrings("Option", parser.interner.get(sr.name.parts[0]));
        try std.testing.expectEqualStrings("Some", parser.interner.get(sr.name.parts[1]));
        try std.testing.expectEqual(@as(usize, 1), sr.type_args.len);
        try std.testing.expectEqualStrings("i64", parser.interner.get(sr.type_args[0].name.name));
        try std.testing.expectEqual(@as(usize, 1), call.args.len);
        found_variant_call = true;
    }
    try std.testing.expect(found_variant_call);
}

test "parse parametric variant construction with multi-type-arg receiver" {
    // `Result(i64, String).Ok(42)` — the type-arg list has two slots.
    const source =
        \\pub union Result(T, E) {
        \\  Ok :: T
        \\  Error :: E
        \\}
        \\pub struct Demo {
        \\  pub fn build() -> Result {
        \\    Result(i64, String).Ok(42)
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const demo = program.structs[0];
    var found_variant_call = false;
    for (demo.items) |item| {
        if (item != .function) continue;
        const body = item.function.clauses[0].body orelse continue;
        if (body.len != 1) continue;
        const expr = body[0].expr;
        try std.testing.expect(expr.* == .call);
        const call = expr.call;
        try std.testing.expect(call.callee.* == .struct_ref);
        const sr = call.callee.struct_ref;
        try std.testing.expectEqual(@as(usize, 2), sr.name.parts.len);
        try std.testing.expectEqualStrings("Result", parser.interner.get(sr.name.parts[0]));
        try std.testing.expectEqualStrings("Ok", parser.interner.get(sr.name.parts[1]));
        try std.testing.expectEqual(@as(usize, 2), sr.type_args.len);
        try std.testing.expectEqualStrings("i64", parser.interner.get(sr.type_args[0].name.name));
        try std.testing.expectEqualStrings("String", parser.interner.get(sr.type_args[1].name.name));
        try std.testing.expectEqual(@as(usize, 1), call.args.len);
        found_variant_call = true;
    }
    try std.testing.expect(found_variant_call);
}

test "parametric variant construction does not eat normal call expressions" {
    // Sanity: a regular `IO.puts("hi")` in a struct module — its
    // lowercase `puts` identifier is not a type_identifier, so the
    // parametric-variant disambiguation must not trigger. The result
    // is the existing call(field_access(struct_ref, puts), args) shape.
    const source =
        \\pub struct Demo {
        \\  pub fn run() {
        \\    helper(1)
        \\  }
        \\
        \\  pub fn helper(x :: i64) -> i64 {
        \\    x + 1
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expect(program.structs.len > 0);
}

test "less-than expression after struct call still parses as comparison" {
    // Defensive: confirm we didn't break expression-context `<`.
    // This file's impl-header parens are isolated from expressions.
    const source =
        \\pub struct Test {
        \\  pub fn check(a :: i64, b :: i64) -> Bool {
        \\    a < b
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.structs.len);
}

// ============================================================
// Contextual-keyword tests for `quote`, `unquote`, `unquote_splicing`.
// These three names parse as ordinary identifiers everywhere except
// the special-form shapes `quote {`, `unquote (`, `unquote_splicing (`.
// ============================================================

test "contextual-keyword: `quote` binds as a variable and is callable" {
    const source =
        \\pub struct Test {
        \\  pub fn run() {
        \\    quote = 1
        \\    quote()
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const body = func.clauses[0].body.?;
    try std.testing.expectEqual(@as(usize, 2), body.len);
    try std.testing.expect(body[0] == .assignment);
    try std.testing.expect(body[1] == .expr);
    try std.testing.expect(body[1].expr.* == .call);
}

test "contextual-keyword: a function may be literally named `quote`" {
    const source =
        \\pub struct Test {
        \\  pub fn quote(x :: i64) -> i64 {
        \\    x + 1
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    try std.testing.expect(program.structs[0].items[0] == .function);
    const func = program.structs[0].items[0].function;
    try std.testing.expectEqualStrings("quote", parser.interner.get(func.name));
}

test "contextual-keyword: `quote { ... }` produces a quote_expr" {
    const source =
        \\pub struct Test {
        \\  pub fn run() {
        \\    quote { 1 + 1 }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    const body = program.structs[0].items[0].function.clauses[0].body.?;
    try std.testing.expect(body[0].expr.* == .quote_expr);
}

test "contextual-keyword: `unquote(x)` inside quote produces unquote_expr" {
    const source =
        \\pub struct Test {
        \\  pub fn run(x :: i64) {
        \\    quote { unquote(x) }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    const body = program.structs[0].items[0].function.clauses[0].body.?;
    try std.testing.expect(body[0].expr.* == .quote_expr);
    const quote_body = body[0].expr.quote_expr.body;
    try std.testing.expect(quote_body[0].expr.* == .unquote_expr);
}

test "contextual-keyword: identity macro with quote/unquote parses" {
    const source =
        \\pub struct Kernel {
        \\  pub macro fn(decl :: Expr) -> Expr {
        \\    quote { unquote(decl) }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    const decl = program.structs[0].items[0].macro;
    const body = decl.clauses[0].body.?;
    try std.testing.expect(body[0].expr.* == .quote_expr);
}

test "contextual-keyword: `pub fn unquote(name)(...)` dynamic-name form parses" {
    const source =
        \\pub struct Builder {
        \\  pub macro define(name :: Expr) -> Expr {
        \\    quote {
        \\      pub fn unquote(name)(x :: i64) -> i64 {
        \\        x + 1
        \\      }
        \\    }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    const macro_decl = program.structs[0].items[0].macro;
    const macro_body = macro_decl.clauses[0].body.?;
    try std.testing.expect(macro_body[0].expr.* == .quote_expr);
    const quote_body = macro_body[0].expr.quote_expr.body;
    try std.testing.expect(quote_body[0] == .function_decl);
    const inner_fn = quote_body[0].function_decl;
    try std.testing.expect(inner_fn.name_expr != null);
    try std.testing.expect(inner_fn.name_expr.?.* == .unquote_expr);
}

// ============================================================
// Tagged-union variant pattern parsing tests (Phase 1.1.5 gap-fix)
// ============================================================

test "parse tagged-union variant pattern with single-bind payload" {
    // `Option.Some(v) -> v` is the canonical destructuring pattern.
    // It must parse as `.tagged_union_variant { qualifier=[Option,Some],
    // type_args=[], payload=bind(v) }`. The whole pattern is the case
    // arm's pattern — NOT a leading atom literal followed by a tuple.
    const source =
        \\pub struct Demo {
        \\  pub fn unwrap(opt :: Option) -> i64 {
        \\    case opt {
        \\      Option.Some(v) -> v
        \\      Option.None -> 0
        \\    }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    const body = program.structs[0].items[0].function.clauses[0].body.?;
    const case_expr = body[0].expr;
    try std.testing.expect(case_expr.* == .case_expr);
    const clauses = case_expr.case_expr.clauses;
    try std.testing.expectEqual(@as(usize, 2), clauses.len);

    // Arm 0: Option.Some(v)
    try std.testing.expect(clauses[0].pattern.* == .tagged_union_variant);
    const arm0 = clauses[0].pattern.tagged_union_variant;
    try std.testing.expectEqual(@as(usize, 2), arm0.qualifier.parts.len);
    try std.testing.expectEqualStrings("Option", parser.interner.get(arm0.qualifier.parts[0]));
    try std.testing.expectEqualStrings("Some", parser.interner.get(arm0.qualifier.parts[1]));
    try std.testing.expectEqual(@as(usize, 0), arm0.type_args.len);
    try std.testing.expect(arm0.payload != null);
    try std.testing.expect(arm0.payload.?.* == .bind);
    try std.testing.expectEqualStrings("v", parser.interner.get(arm0.payload.?.bind.name));

    // Arm 1: Option.None
    try std.testing.expect(clauses[1].pattern.* == .tagged_union_variant);
    const arm1 = clauses[1].pattern.tagged_union_variant;
    try std.testing.expectEqual(@as(usize, 2), arm1.qualifier.parts.len);
    try std.testing.expectEqualStrings("Option", parser.interner.get(arm1.qualifier.parts[0]));
    try std.testing.expectEqualStrings("None", parser.interner.get(arm1.qualifier.parts[1]));
    try std.testing.expectEqual(@as(usize, 0), arm1.type_args.len);
    try std.testing.expect(arm1.payload == null);
}

test "parse DOTTED-union variant pattern (payload + bare): Socket.Recv.Chunk(bytes)" {
    // A union DECLARED with a dotted name (`pub union Socket.Recv { ... }`,
    // the lib namespacing convention) is matched with a THREE-component
    // pattern: the final component is the variant, everything before it is
    // the dotted union name, carried as ONE interned qualifier part so the
    // downstream union lookup sees exactly the declared name.
    const source =
        \\pub struct Demo {
        \\  pub fn drain(r :: Socket.Recv) -> String {
        \\    case r {
        \\      Socket.Recv.Chunk(bytes) -> bytes
        \\      Socket.Recv.Closed -> ""
        \\    }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    const body = program.structs[0].items[0].function.clauses[0].body.?;
    const case_expr = body[0].expr;
    try std.testing.expect(case_expr.* == .case_expr);
    const clauses = case_expr.case_expr.clauses;
    try std.testing.expectEqual(@as(usize, 2), clauses.len);

    // Arm 0: Socket.Recv.Chunk(bytes) — payload form.
    try std.testing.expect(clauses[0].pattern.* == .tagged_union_variant);
    const arm0 = clauses[0].pattern.tagged_union_variant;
    try std.testing.expectEqual(@as(usize, 2), arm0.qualifier.parts.len);
    try std.testing.expectEqualStrings("Socket.Recv", parser.interner.get(arm0.qualifier.parts[0]));
    try std.testing.expectEqualStrings("Chunk", parser.interner.get(arm0.qualifier.parts[1]));
    try std.testing.expect(arm0.payload != null);
    try std.testing.expect(arm0.payload.?.* == .bind);
    try std.testing.expectEqualStrings("bytes", parser.interner.get(arm0.payload.?.bind.name));

    // Arm 1: Socket.Recv.Closed — bare form.
    try std.testing.expect(clauses[1].pattern.* == .tagged_union_variant);
    const arm1 = clauses[1].pattern.tagged_union_variant;
    try std.testing.expectEqual(@as(usize, 2), arm1.qualifier.parts.len);
    try std.testing.expectEqualStrings("Socket.Recv", parser.interner.get(arm1.qualifier.parts[0]));
    try std.testing.expectEqualStrings("Closed", parser.interner.get(arm1.qualifier.parts[1]));
    try std.testing.expect(arm1.payload == null);
}

test "parse tagged-union variant pattern with explicit type-args" {
    // `Option(i64).Some(v)` carries an explicit type-arg list. The
    // pattern's `type_args` records the inferred receiver shape; the
    // payload binding lives under `payload`.
    const source =
        \\pub struct Demo {
        \\  pub fn unwrap(opt :: Option(i64)) -> i64 {
        \\    case opt {
        \\      Option(i64).Some(v) -> v
        \\      Option(i64).None -> 0
        \\    }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    const body = program.structs[0].items[0].function.clauses[0].body.?;
    const case_expr = body[0].expr;
    try std.testing.expect(case_expr.* == .case_expr);
    const clauses = case_expr.case_expr.clauses;
    try std.testing.expectEqual(@as(usize, 2), clauses.len);

    try std.testing.expect(clauses[0].pattern.* == .tagged_union_variant);
    const arm0 = clauses[0].pattern.tagged_union_variant;
    try std.testing.expectEqual(@as(usize, 1), arm0.type_args.len);
    try std.testing.expect(arm0.type_args[0].* == .name);
    try std.testing.expectEqualStrings("i64", parser.interner.get(arm0.type_args[0].name.name));
    try std.testing.expect(arm0.payload != null);
    try std.testing.expect(arm0.payload.?.* == .bind);

    try std.testing.expect(clauses[1].pattern.* == .tagged_union_variant);
    const arm1 = clauses[1].pattern.tagged_union_variant;
    try std.testing.expectEqual(@as(usize, 1), arm1.type_args.len);
    try std.testing.expect(arm1.payload == null);
}

test "parse tagged-union variant pattern with wildcard payload" {
    // `Option.Some(_) -> 0` — the payload is a wildcard pattern.
    const source =
        \\pub struct Demo {
        \\  pub fn unwrap(opt :: Option) -> i64 {
        \\    case opt {
        \\      Option.Some(_) -> 0
        \\      Option.None -> 1
        \\    }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    const body = program.structs[0].items[0].function.clauses[0].body.?;
    const clauses = body[0].expr.case_expr.clauses;
    try std.testing.expect(clauses[0].pattern.* == .tagged_union_variant);
    try std.testing.expect(clauses[0].pattern.tagged_union_variant.payload != null);
    try std.testing.expect(clauses[0].pattern.tagged_union_variant.payload.?.* == .wildcard);
}

test "parse tagged-union variant pattern with multi-type-arg receiver" {
    // `Result(i64, String).Ok(v)` parses with both type-args attached
    // and a bind payload. `Result(i64, String).Err(_)` covers the
    // multi-arg + wildcard combination.
    const source =
        \\pub struct Demo {
        \\  pub fn run(r :: Result(i64, String)) -> i64 {
        \\    case r {
        \\      Result(i64, String).Ok(v) -> v
        \\      Result(i64, String).Err(_) -> 0
        \\    }
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    const body = program.structs[0].items[0].function.clauses[0].body.?;
    const clauses = body[0].expr.case_expr.clauses;
    try std.testing.expectEqual(@as(usize, 2), clauses.len);
    const arm0 = clauses[0].pattern.tagged_union_variant;
    try std.testing.expectEqual(@as(usize, 2), arm0.type_args.len);
    try std.testing.expectEqualStrings("Ok", parser.interner.get(arm0.qualifier.parts[1]));
    try std.testing.expect(arm0.payload.?.* == .bind);

    const arm1 = clauses[1].pattern.tagged_union_variant;
    try std.testing.expectEqual(@as(usize, 2), arm1.type_args.len);
    try std.testing.expectEqualStrings("Err", parser.interner.get(arm1.qualifier.parts[1]));
    try std.testing.expect(arm1.payload.?.* == .wildcard);
}

test "tagged-union variant pattern preserves enum-style fallback for parameter clauses" {
    // The function-clause form `fn color_name(Color.Red :: Color)`
    // still parses the same way it did before — as an atom literal
    // pattern (variant name only, type from annotation). The new
    // `tagged_union_variant` arm only kicks in in case-arm position
    // where the `Type.Variant` form is followed by either `(...)` or
    // an arm continuation (`->`, end-of-clause).
    const source =
        \\pub union Color { Red, Green, Blue }
        \\pub struct Demo {
        \\  pub fn color_name(Color.Red :: Color) -> String {
        \\    "red"
        \\  }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    const func = program.structs[0].items[0].function;
    const param_pat = func.clauses[0].params[0].pattern.*;
    // Function-clause parameter patterns keep the legacy
    // `literal.atom` shape — only case-arm patterns route through
    // the new `tagged_union_variant` arm.
    try std.testing.expect(param_pat == .literal);
    try std.testing.expect(param_pat.literal == .atom);
}

fn findTopLevelUnion(program: ast.Program) ?*const ast.UnionDecl {
    for (program.top_items) |item| {
        if (item == .union_decl) return item.union_decl;
    }
    return null;
}

test "parse union variant declared with Some(T) constructor-call form" {
    // The Elixir/Rust/Roc-style declaration `Some(T)` must parse
    // equivalently to the canonical `Some :: T`. Both produce a
    // `UnionVariant` with `name = "Some"` and a non-null `type_expr`
    // referencing the type-var `T`.
    const source =
        \\pub union Option(T) {
        \\  Some(T)
        \\  None
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    const program = try parser.parseProgram();
    const decl_opt = findTopLevelUnion(program);
    try std.testing.expect(decl_opt != null);
    const decl = decl_opt.?;
    try std.testing.expectEqualStrings("Option", parser.interner.get(decl.name));
    try std.testing.expectEqual(@as(usize, 2), decl.variants.len);
    // Some(T): non-null payload, type_expr is type-var T
    try std.testing.expectEqualStrings("Some", parser.interner.get(decl.variants[0].name));
    try std.testing.expect(decl.variants[0].type_expr != null);
    const some_payload = decl.variants[0].type_expr.?;
    try std.testing.expect(some_payload.* == .variable or some_payload.* == .name);
    // None: nullary, no payload
    try std.testing.expectEqualStrings("None", parser.interner.get(decl.variants[1].name));
    try std.testing.expect(decl.variants[1].type_expr == null);
}

test "parse union variant Some(T) form matches canonical Some :: T payload shape" {
    // Differential test: declaring `Result(T, E) { Ok(T), Err(E) }`
    // produces the same AST shape (modulo span info) as the
    // canonical `Result(T, E) { Ok :: T, Err :: E }`. Both forms
    // record a single TypeExpr per payload-carrying variant.
    const source_canonical =
        \\pub union Result(T, E) {
        \\  Ok :: T
        \\  Err :: E
        \\}
    ;
    const source_alias =
        \\pub union Result(T, E) {
        \\  Ok(T)
        \\  Err(E)
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser_a = try Parser.init(arena.allocator(), source_canonical);
    defer parser_a.deinit();
    const program_a = try parser_a.parseProgram();
    var parser_b = try Parser.init(arena.allocator(), source_alias);
    defer parser_b.deinit();
    const program_b = try parser_b.parseProgram();

    const a = findTopLevelUnion(program_a).?;
    const b = findTopLevelUnion(program_b).?;
    try std.testing.expectEqual(a.variants.len, b.variants.len);
    for (a.variants, b.variants) |va, vb| {
        try std.testing.expectEqualStrings(parser_a.interner.get(va.name), parser_b.interner.get(vb.name));
        try std.testing.expectEqual(va.type_expr == null, vb.type_expr == null);
    }
}

test "parse union variant Some() with no payload rejects with a clear error" {
    // Empty parens (`Some()`) are deliberately rejected — a nullary
    // variant should be written without parens (`Some`). Surfacing
    // a dedicated diagnostic helps developers coming from Rust who
    // might type `Some()` for the unit-variant form.
    const source =
        \\pub union Bad {
        \\  Empty()
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();
    _ = parser.parseProgram() catch {
        // Expected — the parser surfaces a richer error than
        // a bare "unexpected token".
        return;
    };
    return error.TestExpectedParseError;
}

// ============================================================
// Phase 1.2 — `pub error` declaration form
//
// These tests pin the parser surface for the new `pub error` /
// `error` declaration form added in Phase 1.2 of the error-system
// roadmap. They verify that the parser produces an `ast.ErrorDecl`
// with the expected fields, items, type_params, visibility flag,
// and that the `@code Z<digits>` attribute is captured as a string
// literal value on its `AttributeDecl`. The desugar pass that
// rewrites these into `pub struct + pub impl Error for X` is
// exercised separately in `desugar.zig`.
// ============================================================

test "parser accepts a minimal pub error declaration" {
    const source =
        \\pub error TimeoutError {}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.top_items.len);
    try std.testing.expect(program.top_items[0] == .error_decl);
    const err_decl = program.top_items[0].error_decl;
    try std.testing.expectEqualStrings(
        "TimeoutError",
        parser.interner.get(err_decl.name.parts[0]),
    );
    try std.testing.expectEqual(@as(usize, 0), err_decl.fields.len);
    try std.testing.expectEqual(@as(usize, 0), err_decl.items.len);
    try std.testing.expect(!err_decl.is_private);
    try std.testing.expectEqual(@as(usize, 0), err_decl.type_params.len);
}

test "parser accepts a bare error declaration as priv_error_decl" {
    const source =
        \\error InternalIce { message :: String = "internal" }
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), program.top_items.len);
    try std.testing.expect(program.top_items[0] == .priv_error_decl);
    const err_decl = program.top_items[0].priv_error_decl;
    try std.testing.expect(err_decl.is_private);
    try std.testing.expectEqualStrings(
        "InternalIce",
        parser.interner.get(err_decl.name.parts[0]),
    );
    try std.testing.expectEqual(@as(usize, 1), err_decl.fields.len);
    const message_field = err_decl.fields[0];
    try std.testing.expectEqualStrings(
        "message",
        parser.interner.get(message_field.name),
    );
    const message_default = message_field.default orelse
        return error.TestExpectedDefault;
    try std.testing.expect(message_default.* == .string_literal);
}

test "parser preserves a pub error field with a default value" {
    const source =
        \\pub error NotConnected {
        \\  message :: String = "no active connection"
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const err_decl = program.top_items[0].error_decl;
    try std.testing.expectEqual(@as(usize, 1), err_decl.fields.len);
    const message_default = err_decl.fields[0].default orelse
        return error.TestExpectedDefault;
    try std.testing.expect(message_default.* == .string_literal);
    try std.testing.expectEqualStrings(
        "no active connection",
        parser.interner.get(message_default.string_literal.value),
    );
}

test "parser preserves an inline pub fn override on a pub error" {
    const source =
        \\pub error KeyError {
        \\  key :: Atom
        \\  pub fn message(self :: KeyError) -> String { "key not found" }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const err_decl = program.top_items[0].error_decl;
    try std.testing.expectEqual(@as(usize, 1), err_decl.fields.len);
    try std.testing.expectEqual(@as(usize, 1), err_decl.items.len);
    try std.testing.expect(err_decl.items[0] == .function);
    const inline_fn = err_decl.items[0].function;
    try std.testing.expectEqualStrings(
        "message",
        parser.interner.get(inline_fn.name),
    );
}

test "parser captures `@code Z<digits>` attribute as a string-literal value" {
    const source =
        \\@code Z3041
        \\pub error ParseError {
        \\  line :: u32
        \\  column :: u32
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    // The top-level item list is `[attribute, error_decl]`; the desugar
    // pass associates them.
    try std.testing.expectEqual(@as(usize, 2), program.top_items.len);
    try std.testing.expect(program.top_items[0] == .attribute);
    try std.testing.expect(program.top_items[1] == .error_decl);

    const attr = program.top_items[0].attribute;
    try std.testing.expectEqualStrings("code", parser.interner.get(attr.name));
    const value = attr.value orelse return error.TestExpectedAttributeValue;
    try std.testing.expect(value.* == .string_literal);
    try std.testing.expectEqualStrings(
        "Z3041",
        parser.interner.get(value.string_literal.value),
    );
}

test "parser rejects `@code` with a malformed bareword value" {
    const source =
        \\@code NotAValidCode
        \\pub error Foo {}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    _ = parser.parseProgram() catch {
        return; // expected: bareword failed the Z<digits> shape check
    };
    return error.TestExpectedParseError;
}

test "parser accepts a parametric pub error declaration" {
    const source =
        \\pub error DeserializeError(T) {
        \\  message :: String = "deserialization failed"
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const program = try parser.parseProgram();
    const err_decl = program.top_items[0].error_decl;
    try std.testing.expectEqual(@as(usize, 1), err_decl.type_params.len);
    try std.testing.expectEqualStrings(
        "T",
        parser.interner.get(err_decl.type_params[0]),
    );
}

test "parser rejects nested structs inside a pub error body" {
    const source =
        \\pub error Bad {
        \\  pub struct Nested {}
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    _ = parser.parseProgram() catch return;
    return error.TestExpectedParseError;
}

// ============================================================
// Phase 4.b — error-tolerant parsing (poisoned AST node)
// ============================================================

test "error-tolerant parsing surfaces all three statement errors in one body" {
    // Three INDEPENDENT statement-level syntax errors inside ONE function
    // body. The pre-4.b parser bailed on the first; 4.b recovers at each
    // statement boundary (producing a poison node) and continues, so all
    // three are reported in a single compile.
    const source =
        \\pub struct Triple {
        \\  pub fn run() -> i64 {
        \\    a = @
        \\    b = @
        \\    c = @
        \\    0
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const result = parser.parseProgram();
    try std.testing.expectError(error.ParseError, result);
    // All three independent statement errors surface, not just the first.
    try std.testing.expectEqual(@as(usize, 3), parser.errors.items.len);
}

test "error-tolerant parsing recovers and keeps later valid declarations" {
    // A broken statement in the first function must not poison the SECOND
    // function: recovery resynchronizes to the declaration boundary so the
    // good function still parses.
    const source =
        \\pub struct Mixed {
        \\  pub fn broken() -> i64 {
        \\    x = @
        \\    0
        \\  }
        \\
        \\  pub fn good() -> i64 {
        \\    42
        \\  }
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    _ = parser.parseProgram() catch {};
    // Exactly the one broken statement is reported.
    try std.testing.expectEqual(@as(usize, 1), parser.errors.items.len);
}

test "error-tolerant parsing propagates OutOfMemory while creating poison recovery node" {
    const source =
        \\pub fn main() {
        \\  &&
        \\}
    ;

    var interner = ast.StringInterner.init(std.testing.allocator);
    defer interner.deinit();

    // In this script-mode fixture, the first parser-owned allocation records
    // the real parse diagnostic for `&&`; the second creates the poison
    // statement used for recovery. Failing the second allocation must preserve
    // the infrastructure error instead of demoting it to `ParseError`.
    var fail_once_allocator = FailOnceAllocator.init(std.testing.allocator, 1);
    var parser = Parser.initWithSharedInternerScriptMode(fail_once_allocator.allocator(), source, &interner, 0, true);
    defer parser.deinit();

    try std.testing.expectError(error.OutOfMemory, parser.parseProgram());
    try std.testing.expect(fail_once_allocator.failed);
    try std.testing.expectEqual(@as(usize, 1), parser.errors.items.len);
}

test "poison expression node reports as a poison sentinel" {
    // The recovery path produces an `Expr.poison` sentinel that downstream
    // passes recognise and short-circuit on (poison type = ERROR, no
    // cascade). This test asserts the variant exists and round-trips.
    const poison_span = ast.SourceSpan{ .start = 0, .end = 1, .line = 1, .col = 1 };
    const poison_expr = ast.Expr{ .poison = .{ .meta = .{ .span = poison_span } } };
    try std.testing.expect(poison_expr == .poison);
    try std.testing.expectEqual(@as(u32, 1), poison_expr.getMeta().span.line);
}

// ============================================================
// Out-of-range numeric literals raise a diagnostic, never fold
// to 0 (audit findings parser-1--01 + parser-2--02 / FE-01).
//
// Every integer/float literal parse site (expression, pattern,
// negated pattern, binary segment size, literal type) used to
// `catch 0` / `catch 0.0` on overflow, silently miscompiling
// the program. These tests pin the NEW behavior: an out-of-range
// literal records a diagnostic and returns `error.ParseError`,
// while valid boundary literals (incl. `i64`-MIN in pattern
// position, and hex/underscored literals in type position) still
// round-trip to their exact value.
//
// These are the unit-test face of the compile-fail diagnostic
// path: an end-to-end compile-fail `.zap` would require the
// banned `zir-test` target, so the diagnostic is verified here.
// ============================================================

test "expression: out-of-range integer literal raises a diagnostic, never folds to 0" {
    // `9223372036854775808` is `i64`-MAX + 1. Pre-fix this folded to `0`
    // (a silent miscompile); now it must record an out-of-range diagnostic.
    const source = "9223372036854775808";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expectError(error.ParseError, parser.parseExpr());
    try std.testing.expectEqual(@as(usize, 1), parser.errors.items.len);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "out of range") != null);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "9223372036854775808") != null);
}

test "expression: a valid i64-MAX literal still parses" {
    const source = "9223372036854775807";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const expr = try parser.parseExpr();
    try std.testing.expect(expr.* == .int_literal);
    try std.testing.expectEqual(@as(i64, 9223372036854775807), expr.int_literal.value);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
}

test "expression: an all-ones u64 hex mask raises a diagnostic, never folds to 0" {
    // A `u64` bitmask with the high bit set overflows `i64`. Pre-fix this
    // silently became `0` — a security-relevant zeroed permission mask.
    const source = "0xFFFF_FFFF_FFFF_FFFF";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expectError(error.ParseError, parser.parseExpr());
    try std.testing.expect(parser.errors.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "out of range") != null);
}

test "pattern: i64-MIN negative literal round-trips to the exact value, never folds to 0" {
    // `-9223372036854775808` is a VALID `i64` whose magnitude overflows
    // `i64`. Pre-fix the magnitude parse failed → `catch 0` → `-0`, so the
    // pattern silently matched `0`. The fix parses sign+digits together.
    const source = "-9223372036854775808";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const pat = try parser.parsePattern();
    try std.testing.expect(pat.* == .literal);
    try std.testing.expect(pat.literal == .int);
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), pat.literal.int.value);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
}

test "pattern: out-of-range integer literal raises a diagnostic, never folds to 0" {
    const source = "99999999999999999999";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expectError(error.ParseError, parser.parsePattern());
    try std.testing.expect(parser.errors.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "out of range") != null);
}

test "pattern: out-of-range negative literal (beyond i64-MIN) raises a diagnostic" {
    // One past `i64`-MIN — genuinely unrepresentable in either sign.
    const source = "-9223372036854775809";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expectError(error.ParseError, parser.parsePattern());
    try std.testing.expect(parser.errors.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "out of range") != null);
}

test "literal type: hex literal type round-trips to its value, never folds to 0" {
    // `parseLiteralType` formerly parsed base-10 with no underscore strip,
    // so `0xFF` failed → `catch 0` → literal type `0`. Now it uses base 0.
    const source = "0xFF";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const type_expr = try parser.parseTypeExpr();
    try std.testing.expect(type_expr.* == .literal);
    try std.testing.expect(type_expr.literal.value == .int);
    try std.testing.expectEqual(@as(i64, 255), type_expr.literal.value.int);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
}

test "literal type: underscored decimal literal type round-trips to its value" {
    const source = "1_000_000";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const type_expr = try parser.parseTypeExpr();
    try std.testing.expect(type_expr.* == .literal);
    try std.testing.expect(type_expr.literal.value == .int);
    try std.testing.expectEqual(@as(i64, 1_000_000), type_expr.literal.value.int);
}

test "literal type: out-of-range integer literal type raises a diagnostic, never folds to 0" {
    const source = "99999999999999999999";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expectError(error.ParseError, parser.parseTypeExpr());
    try std.testing.expect(parser.errors.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "out of range") != null);
}

test "binary segment size: out-of-range size raises a diagnostic, never folds to 0" {
    // A `size(...)` literal that overflows `u32` formerly folded to `size(0)`,
    // silently weakening the pattern's minimum-length requirement.
    const source =
        \\<<x :: String-size(99999999999)>>
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expectError(error.ParseError, parser.parsePattern());
    try std.testing.expect(parser.errors.items.len >= 1);
    var saw_size_error = false;
    for (parser.errors.items) |err| {
        if (std.mem.indexOf(u8, err.message, "out of range") != null) saw_size_error = true;
    }
    try std.testing.expect(saw_size_error);
}

test "P0-07 R4-F3 binary size variables retain identifier metadata" {
    const source = "<<length::u8, body::String-size(length)>>";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    const pattern = try parser.parsePattern();
    try std.testing.expect(pattern.* == .binary);
    try std.testing.expectEqual(@as(usize, 2), pattern.binary.segments.len);

    const size = pattern.binary.segments[1].size orelse
        return error.ExpectedBinarySizeVariable;
    switch (size) {
        .literal => return error.ExpectedBinarySizeVariable,
        .variable => |variable| {
            const identifier_start = std.mem.lastIndexOf(u8, source, "length") orelse
                return error.ExpectedSizeIdentifier;
            try std.testing.expectEqualStrings(
                "length",
                parser.interner.get(variable.name),
            );
            try std.testing.expectEqual(
                @as(u32, @intCast(identifier_start)),
                variable.meta.span.start,
            );
            try std.testing.expectEqual(
                @as(u32, @intCast(identifier_start + "length".len)),
                variable.meta.span.end,
            );
        },
    }
}

fn expectTask474FirstBinaryTypeDiagnostic(
    source: []const u8,
    expected_message: []const u8,
    expected_span: ast.SourceSpan,
) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expectError(error.ParseError, parser.parsePattern());
    try std.testing.expect(parser.errors.items.len >= 1);

    const diagnostic = parser.errors.items[0];
    try std.testing.expectEqualStrings(expected_message, diagnostic.message);
    try std.testing.expectEqual(expected_span.start, diagnostic.span.start);
    try std.testing.expectEqual(expected_span.end, diagnostic.span.end);
    try std.testing.expectEqual(expected_span.line, diagnostic.span.line);
    try std.testing.expectEqual(expected_span.col, diagnostic.span.col);
    try std.testing.expectEqual(expected_span.source_id, diagnostic.span.source_id);
}

const Task474BinaryWidthRejection = struct {
    spelling: []const u8,
    message: []const u8,
};

/// Integer spellings `parseBinaryTypeSpec` must refuse.
///
/// This is a separate resolution path from `TypeStore.resolveTypeName`, so it
/// needs its own coverage of the same domain rather than inheriting the type
/// store's. The dangerous shapes are the ones that would otherwise resolve to a
/// perfectly legal type: `u00`/`i00` collapse onto the zero-width type, whose
/// whole contract is to emit no read, no bounds check, and no cursor movement,
/// and `u00065535`/`u6_5535` collapse onto the 8 KB maximum width. Rejecting
/// only "has a leading zero AND parses to something nonzero" -- the natural way
/// to keep `u0` legal -- lets every one of those through.
///
/// The wrap rows catch an accumulator narrower than the digits being consumed,
/// which `u65536` alone cannot: it is precisely the value a `parseInt(u16, ...)`
/// overflow check rejects for free.
const task474_binary_width_rejections = [_]Task474BinaryWidthRejection{
    .{ .spelling = "u65536", .message = "integer width out of range" },
    .{ .spelling = "i65536", .message = "integer width out of range" },
    // Wraps to 0 in a u32 accumulator, so it would become `u0`.
    .{ .spelling = "u4294967296", .message = "integer width out of range" },
    // Wraps to 16 in a u16 accumulator, so it would become `u16`.
    .{ .spelling = "u65552", .message = "integer width out of range" },
    .{ .spelling = "u01", .message = "noncanonical integer width" },
    .{ .spelling = "i01", .message = "noncanonical integer width" },
    .{ .spelling = "u00", .message = "noncanonical integer width" },
    .{ .spelling = "i00", .message = "noncanonical integer width" },
    .{ .spelling = "u00065535", .message = "noncanonical integer width" },
    .{ .spelling = "u1_2", .message = "noncanonical integer width" },
    .{ .spelling = "i1_2", .message = "noncanonical integer width" },
    .{ .spelling = "u6_5535", .message = "noncanonical integer width" },
};

test "P0-07 task 474 parser rejects noncanonical and out-of-domain integer widths" {
    for (task474_binary_width_rejections) |rejection| {
        const source = try std.fmt.allocPrint(
            std.testing.allocator,
            "<<value::{s}>>",
            .{rejection.spelling},
        );
        defer std.testing.allocator.free(source);

        try expectTask474FirstBinaryTypeDiagnostic(source, rejection.message, .{
            .start = 9,
            .end = @intCast(9 + rejection.spelling.len),
            .line = 1,
            .col = 10,
        });
    }
}

test "P0-07 task 474 parser accepts every canonical integer width" {
    // Rejection rows alone cannot catch an over-eager guard. An off-by-one such
    // as `if (bits >= 65535) reject` satisfies every row above while refusing a
    // legal width, so acceptance has to be asserted directly -- including both
    // domain endpoints and both signedness spellings at each.
    const accepted_spellings = [_][]const u8{
        "u0",     "i0",     "u1",     "i1",
        "u7",     "i7",     "u13",    "i24",
        "u63",    "i63",    "u64",    "i64",
        "u65",    "i65",    "u129",   "i129",
        "u65534", "i65534", "u65535", "i65535",
    };

    for (accepted_spellings) |spelling| {
        const source = try std.fmt.allocPrint(
            std.testing.allocator,
            "<<value::{s}>>",
            .{spelling},
        );
        defer std.testing.allocator.free(source);

        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try Parser.init(arena.allocator(), source);
        defer parser.deinit();

        const pattern = parser.parsePattern() catch |err| {
            std.debug.print(
                "canonical width {s} was refused: {t}\n",
                .{ spelling, err },
            );
            return error.Task474CanonicalIntegerWidthRefused;
        };
        if (parser.errors.items.len != 0) {
            std.debug.print(
                "canonical width {s} produced a diagnostic: {s}\n",
                .{ spelling, parser.errors.items[0].message },
            );
            return error.Task474CanonicalIntegerWidthDiagnosed;
        }

        if (pattern.* != .binary) return error.Task474ExpectedBinaryPattern;
        const segments = pattern.binary.segments;
        try std.testing.expectEqual(@as(usize, 1), segments.len);

        try expectTask474CanonicalIntegerTypeSpec(spelling, segments[0].type_spec);
    }
}

/// Asserts a parsed segment type carries exactly the signedness and width its
/// canonical spelling names.
fn expectTask474CanonicalIntegerTypeSpec(
    spelling: []const u8,
    type_spec: ast.BinarySegmentType,
) !void {
    const expected_signed = spelling[0] == 'i';
    const expected_bits = try std.fmt.parseInt(u16, spelling[1..], 10);

    switch (type_spec) {
        .integer => |integer| {
            try std.testing.expectEqual(expected_signed, integer.signed);
            try std.testing.expectEqual(expected_bits, integer.bits);
        },
        else => return error.Task474ExpectedIntegerBinaryTypeSpec,
    }
}

test "P0-07 task 474 parser requires a type after an explicit separator" {
    try expectTask474FirstBinaryTypeDiagnostic(
        "<<value::>>",
        "expected binary segment type after '::'",
        .{ .start = 9, .end = 11, .line = 1, .col = 10 },
    );
}

test "P0-07 task 474 parser preserves unrelated unknown-type diagnostics" {
    const cases = [_]struct {
        source: []const u8,
        end: u32,
    }{
        .{ .source = "<<value::unit>>", .end = 13 },
        .{ .source = "<<value::integer>>", .end = 16 },
        .{ .source = "<<value::mystery>>", .end = 16 },
    };

    for (cases) |case| {
        try expectTask474FirstBinaryTypeDiagnostic(
            case.source,
            "unknown binary segment type",
            .{ .start = 9, .end = case.end, .line = 1, .col = 10 },
        );
    }
}

test "P0-07 R4-F3 parser rejects unknown binary segment modifiers" {
    const source = "<<value :: u16-littel>>";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parser = try Parser.init(arena.allocator(), source);
    defer parser.deinit();

    try std.testing.expectError(error.ParseError, parser.parsePattern());
    try std.testing.expect(parser.errors.items.len >= 1);
    var saw_unknown_modifier = false;
    for (parser.errors.items) |parse_error| {
        if (std.mem.indexOf(
            u8,
            parse_error.message,
            "unknown binary segment modifier",
        ) != null) {
            saw_unknown_modifier = true;
        }
    }
    try std.testing.expect(saw_unknown_modifier);
}

test "P0-07 R4-F3 parser rejects endianness on nonnumeric binary segments" {
    const sources = [_][]const u8{
        "<<value :: String-little>>",
        "<<value :: utf8-native>>",
        "<<value :: utf16-little>>",
        "<<value :: utf32-native>>",
    };

    for (sources) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try Parser.init(arena.allocator(), source);
        defer parser.deinit();

        try std.testing.expectError(error.ParseError, parser.parsePattern());
        try std.testing.expect(parser.errors.items.len >= 1);
        var saw_invalid_endianness = false;
        for (parser.errors.items) |parse_error| {
            if (std.mem.indexOf(
                u8,
                parse_error.message,
                "endianness is only valid for integer and float binary segments",
            ) != null) {
                saw_invalid_endianness = true;
            }
        }
        try std.testing.expect(saw_invalid_endianness);
    }
}

test "P0-07 R4-F3 parser rejects size on non-string binary segments" {
    const sources = [_][]const u8{
        "<<value :: u8-size(1)>>",
        "<<value :: f32-size(1)>>",
        "<<value :: utf8-size(1)>>",
        "<<value :: utf16-size(1)>>",
        "<<value :: utf32-size(1)>>",
    };

    for (sources) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var parser = try Parser.init(arena.allocator(), source);
        defer parser.deinit();

        try std.testing.expectError(error.ParseError, parser.parsePattern());
        try std.testing.expect(parser.errors.items.len >= 1);
        var saw_invalid_size = false;
        for (parser.errors.items) |parse_error| {
            if (std.mem.indexOf(
                u8,
                parse_error.message,
                "size(...) is only valid for byte-string binary segments",
            ) != null) {
                saw_invalid_size = true;
            }
        }
        try std.testing.expect(saw_invalid_size);
    }
}

test "parser rejects expression nesting before native stack overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var source: std.ArrayList(u8) = .empty;
    for (0..Parser.MAX_NESTING_DEPTH + 8) |_| try source.append(alloc, '(');
    try source.append(alloc, '1');
    for (0..Parser.MAX_NESTING_DEPTH + 8) |_| try source.append(alloc, ')');

    var parser = try Parser.init(alloc, source.items);
    defer parser.deinit();
    try std.testing.expectError(error.ParseError, parser.parseExpr());
    try std.testing.expect(parser.errors.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "code is nested too deeply") != null);
}

test "parser rejects parameter pattern nesting before native stack overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(alloc,
        \\pub struct Test {
        \\  pub fn nested(
    );
    for (0..Parser.MAX_NESTING_DEPTH + 8) |_| try source.append(alloc, '[');
    try source.append(alloc, '_');
    for (0..Parser.MAX_NESTING_DEPTH + 8) |_| try source.append(alloc, ']');
    try source.appendSlice(alloc,
        \\) {
        \\    0
        \\  }
        \\}
    );

    var parser = try Parser.init(alloc, source.items);
    defer parser.deinit();
    try std.testing.expectError(error.ParseError, parser.parseProgram());
    try std.testing.expect(parser.errors.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "code is nested too deeply") != null);
}

test "parser rejects type nesting before native stack overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var source: std.ArrayList(u8) = .empty;
    for (0..Parser.MAX_NESTING_DEPTH + 8) |_| try source.append(alloc, '[');
    try source.appendSlice(alloc, "i64");
    for (0..Parser.MAX_NESTING_DEPTH + 8) |_| try source.append(alloc, ']');

    var parser = try Parser.init(alloc, source.items);
    defer parser.deinit();
    try std.testing.expectError(error.ParseError, parser.parseTypeExpr());
    try std.testing.expect(parser.errors.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "code is nested too deeply") != null);
}

test "parser rejects exprToPattern nesting before native stack overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var parser = try Parser.init(alloc, "");
    defer parser.deinit();

    const span = ast.SourceSpan{ .start = 0, .end = 1 };
    var expr = try parser.create(ast.Expr, .{
        .int_literal = .{ .meta = .{ .span = span }, .value = 1 },
    });
    for (0..Parser.MAX_NESTING_DEPTH + 8) |_| {
        expr = try parser.create(ast.Expr, .{
            .tuple = .{
                .meta = .{ .span = span },
                .elements = try alloc.dupe(*const ast.Expr, &.{expr}),
            },
        });
    }

    try std.testing.expectError(error.ParseError, parser.exprToPattern(expr));
    try std.testing.expect(parser.errors.items.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, parser.errors.items[0].message, "code is nested too deeply") != null);
}
