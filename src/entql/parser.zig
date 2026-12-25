//! EntQL — a lightweight predicate expression parser for zent.
//!
//! Syntax (inspired by entgo.io/ent/entql):
//!
//!   expr     = or_expr
//!   or_expr  = and_expr ("OR" and_expr)*
//!   and_expr = not_expr ("AND" not_expr)*
//!   not_expr = "NOT" not_expr | primary
//!   primary  = "(" expr ")" | comparison | has_expr
//!   has_expr = ("has" | "not_has") "(" IDENTIFIER ["," expr] ")"
//!   comparison = field op value
//!   op       = "=" | "!=" | ">" | "<" | ">=" | "<=" | "IN" | "CONTAINS"
//!   field    = IDENTIFIER
//!   value    = STRING | INTEGER | FLOAT | "NULL"
//!
//! Examples:
//!   name = "alice"
//!   age > 18 AND age < 65
//!   status IN ("active", "pending")
//!   name CONTAINS "ali"
//!   age IS NULL
//!   (name = "alice" OR name = "bob") AND age > 18
//!   has(cars)                         -- schema-aware: use QueryBuilder.WhereEntQL
//!   has(cars, price > 50)
//!   not_has(pets)

const std = @import("std");
const sql = @import("../sql/builder.zig");
const sql_ident = @import("../sql/ident.zig");

// ------------------------------------------------------------------
// Tokenizer
// ------------------------------------------------------------------

/// The lexer's keywords. Matched case-insensitively — `IS`/`NOT` and
/// `and`/`has` are written both ways in practice — through `eqlAsciiIgnoreCase`,
/// which is what makes the table usable as an exact-match map.
///
/// `is` does not consume its operand: the parser reads `IS NULL` and
/// `IS NOT NULL` from the following tokens, so both forms work.
const keywords = std.StaticStringMapWithEql(Token, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{ "is", Token{ .kw_is = {} } },
    .{ "not", Token{ .kw_not = {} } },
    .{ "and", Token{ .kw_and = {} } },
    .{ "or", Token{ .kw_or = {} } },
    .{ "in", Token{ .kw_in = {} } },
    .{ "null", Token{ .kw_null = {} } },
    .{ "contains", Token{ .kw_contains = {} } },
    .{ "has", Token{ .kw_has = {} } },
    .{ "not_has", Token{ .kw_not_has = {} } },
});

const Token = union(enum) {
    eof,
    ident: []const u8,
    string: []const u8,
    integer: i64,
    float: f64,
    op_eq,
    op_ne,
    op_gt,
    op_lt,
    op_gte,
    op_lte,
    op_eqfold,
    kw_in,
    kw_contains,
    kw_is,
    kw_null,
    kw_not,
    kw_and,
    kw_or,
    kw_has,
    kw_not_has,
    lparen,
    rparen,
    comma,
};

const Lexer = struct {
    input: []const u8,
    pos: usize,
    /// Optional mutable copy of `input` (same byte length, owned by
    /// `ParsedPredicate`) so backslash escapes inside string literals (`\"`,
    /// `\'`, `\\`) can be unescaped in place without extra per-token allocations.
    unescape_buf: ?[]u8 = null,

    fn init(input: []const u8) Lexer {
        return .{ .input = input, .pos = 0, .unescape_buf = null };
    }

    fn initOwned(buf: []u8) Lexer {
        return .{ .input = buf, .pos = 0, .unescape_buf = buf };
    }

    fn skipWhitespace(self: *Lexer) void {
        while (self.pos < self.input.len and std.ascii.isWhitespace(self.input[self.pos])) {
            self.pos += 1;
        }
    }

    fn peek(self: *Lexer) ?u8 {
        if (self.pos >= self.input.len) return null;
        return self.input[self.pos];
    }

    fn advance(self: *Lexer) u8 {
        const c = self.input[self.pos];
        self.pos += 1;
        return c;
    }

    fn next(self: *Lexer) !Token {
        self.skipWhitespace();
        if (self.pos >= self.input.len) return .eof;

        const c = self.input[self.pos];

        // Single-character tokens
        if (c == '(') {
            self.pos += 1;
            return .lparen;
        }
        if (c == ')') {
            self.pos += 1;
            return .rparen;
        }
        if (c == ',') {
            self.pos += 1;
            return .comma;
        }

        // Operators starting with special chars
        if (c == '=') {
            if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '~') {
                self.pos += 2;
                return .op_eqfold;
            }
            self.pos += 1;
            return .op_eq;
        }
        if (c == '!') {
            if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '=') {
                self.pos += 2;
                return .op_ne;
            }
            return error.UnknownToken;
        }
        if (c == '>') {
            if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '=') {
                self.pos += 2;
                return .op_gte;
            }
            self.pos += 1;
            return .op_gt;
        }
        if (c == '<') {
            if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '=') {
                self.pos += 2;
                return .op_lte;
            }
            self.pos += 1;
            return .op_lt;
        }

        // String literals (support backslash escapes `\"`, `\'`, `\\` so an
        // escaped quote cannot terminate the literal early).
        if (c == '"' or c == '\'') {
            const quote = c;
            self.pos += 1;
            const start = self.pos;
            var write_idx = start;
            var has_escape = false;
            while (self.pos < self.input.len) {
                const ch = self.input[self.pos];
                if (ch == '\\') {
                    if (self.pos + 1 >= self.input.len) return error.UnterminatedString;
                    const escaped = self.input[self.pos + 1];
                    const decoded: u8 = switch (escaped) {
                        '\\', '"', '\'' => escaped,
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        else => escaped,
                    };
                    if (self.unescape_buf) |ubuf| {
                        ubuf[write_idx] = decoded;
                    }
                    write_idx += 1;
                    self.pos += 2;
                    has_escape = true;
                    continue;
                }
                if (ch == quote) {
                    const end_pos = self.pos;
                    self.pos += 1; // skip closing quote
                    if (has_escape) {
                        if (self.unescape_buf) |ubuf| {
                            return Token{ .string = ubuf[start..write_idx] };
                        }
                        // Unescaping requires an owned buffer (`parseOwned`);
                        // never silently return raw backslash-escaped bytes.
                        return error.UnexpectedToken;
                    }
                    return Token{ .string = self.input[start..end_pos] };
                }
                if (self.unescape_buf) |ubuf| {
                    ubuf[write_idx] = ch;
                }
                write_idx += 1;
                self.pos += 1;
            }
            return error.UnterminatedString;
        }

        // Number literals
        if (std.ascii.isDigit(c) or c == '-') {
            const start = self.pos;
            if (c == '-') self.pos += 1;
            while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) {
                self.pos += 1;
            }
            var is_float = false;
            if (self.pos < self.input.len and self.input[self.pos] == '.') {
                is_float = true;
                self.pos += 1;
                while (self.pos < self.input.len and std.ascii.isDigit(self.input[self.pos])) {
                    self.pos += 1;
                }
            }
            const num_str = self.input[start..self.pos];
            if (is_float) {
                const f = try std.fmt.parseFloat(f64, num_str);
                if (!std.math.isFinite(f)) return error.Overflow;
                return Token{ .float = f };
            } else {
                return Token{ .integer = try std.fmt.parseInt(i64, num_str, 10) };
            }
        }

        // Identifiers and keywords
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = self.pos;
            while (self.pos < self.input.len and (std.ascii.isAlphanumeric(self.input[self.pos]) or self.input[self.pos] == '_')) {
                self.pos += 1;
            }
            const word = self.input[start..self.pos];

            // One comptime-built, case-insensitive table instead of a chain: the
            // chain was nine `eqlIgnoreCase` calls for every word that is *not* a
            // keyword — i.e. for every field name in every expression — and adding
            // a keyword meant adding an arm in the middle of the lexer.
            if (keywords.get(word)) |tok| return tok;

            return Token{ .ident = word };
        }

        return error.UnknownToken;
    }
};

// ------------------------------------------------------------------
// Parser
// ------------------------------------------------------------------

/// Maximum nesting depth for recursive EntQL constructs (`(...)`, `NOT ...`,
/// `has(edge, ...)`). Bounds parser and `deinitPred` stack depth against
/// untrusted user input passed through `WhereEntQL`.
pub const max_depth: usize = 64;

const ParseError = error{
    UnexpectedToken,
    ExpectedExpression,
    ExpectedOperator,
    ExpectedValue,
    ExpectedIdentifier,
    ExpectedLParen,
    ExpectedRParen,
    MismatchedTypes,
    OutOfMemory,
    UnterminatedString,
    UnknownToken,
    InvalidCharacter,
    Overflow,
    MaxDepthExceeded,
};

const ParserContext = struct {
    lexer: Lexer,
    allocator: std.mem.Allocator,
    current: Token,
    depth: usize = 0,

    fn enterDepth(self: *ParserContext) ParseError!void {
        if (self.depth >= max_depth) return ParseError.MaxDepthExceeded;
        self.depth += 1;
    }

    fn leaveDepth(self: *ParserContext) void {
        self.depth -= 1;
    }

    fn init(allocator: std.mem.Allocator, input: []const u8) !ParserContext {
        var lex = Lexer.init(input);
        const tok = try lex.next();
        return ParserContext{
            .lexer = lex,
            .allocator = allocator,
            .current = tok,
        };
    }

    fn initOwned(allocator: std.mem.Allocator, buf: []u8) !ParserContext {
        var lex = Lexer.initOwned(buf);
        const tok = try lex.next();
        return ParserContext{
            .lexer = lex,
            .allocator = allocator,
            .current = tok,
        };
    }

    fn next(self: *ParserContext) !Token {
        const tok = self.current;
        self.current = try self.lexer.next();
        return tok;
    }

    fn peek(self: *ParserContext) Token {
        return self.current;
    }

    fn expectIdent(self: *ParserContext) ![]const u8 {
        const tok = try self.next();
        switch (tok) {
            .ident => |name| return name,
            else => return ParseError.ExpectedIdentifier,
        }
    }

    fn expectOp(self: *ParserContext) !Token {
        const tok = try self.next();
        switch (tok) {
            .op_eq, .op_ne, .op_gt, .op_lt, .op_gte, .op_lte, .op_eqfold, .kw_in, .kw_not, .kw_contains, .kw_is => return tok,
            else => return ParseError.ExpectedOperator,
        }
    }

    fn expectValue(self: *ParserContext) !sql.Value {
        const tok = try self.next();
        return switch (tok) {
            .string => |s| sql.Value{ .string = s },
            .integer => |i| sql.Value{ .int = i },
            .float => |f| sql.Value{ .float = f },
            .kw_null => sql.Value.null,
            else => ParseError.ExpectedValue,
        };
    }
};

/// Parse a full EntQL expression and return the resulting Predicate.
/// The returned Predicate owns its data (allocated with `allocator`).
///
/// The **whole** input must be consumed. The parser is a prefix parser: it
/// stops at the first token that cannot continue the expression under
/// construction, so without this check `name = "a" zzz` and `age > 1 age < 5`
/// come back as a tree for the part it understood, and the caller cannot tell
/// that apart from a full parse — the query then runs with fewer conditions
/// than was written. Trailing whitespace is not a problem: the lexer skips it
/// before the end-of-input check.
pub fn parse(allocator: std.mem.Allocator, input: []const u8) !sql.Predicate {
    var ctx = try ParserContext.init(allocator, input);
    var parsed = try parseExpr(&ctx);
    if (ctx.peek() != .eof) {
        // The tree is complete but the input is not; hand back nothing and
        // release everything the successful part allocated.
        deinitPred(allocator, &parsed);
        return ParseError.UnexpectedToken;
    }
    return parsed;
}

fn parseExpr(ctx: *ParserContext) ParseError!sql.Predicate {
    return try parseOr(ctx);
}

// A parse that fails halfway must not leave the tree it already built
// allocated: the caller only ever sees the error, so everything below is
// unreachable afterwards. Each `errdefer` covers one partially built node;
// `deinitPred` releases the subtree and the IN lists / LIKE patterns inside
// it, and a node already handed to its parent is reached through that parent
// instead (so nothing is released twice).
fn parseOr(ctx: *ParserContext) ParseError!sql.Predicate {
    var left = try parseAnd(ctx);
    errdefer deinitPred(ctx.allocator, &left);
    var chain_depth: usize = 0;
    defer ctx.depth -= chain_depth;
    while (true) {
        const tok = ctx.peek();
        switch (tok) {
            .kw_or => {
                // Each chained OR grows the left-leaning AST height by 1;
                // bound it with `max_depth` so flat chains cannot bypass the
                // stack guard for recursive walkers (`deinitPred`, `appendTo`).
                try ctx.enterDepth();
                chain_depth += 1;
                _ = try ctx.next(); // consume OR
                const right = try parseAnd(ctx);
                errdefer deinitPred(ctx.allocator, &right);
                // Allocate left on heap for the Or predicate
                const left_ptr = try ctx.allocator.create(sql.Predicate);
                errdefer ctx.allocator.destroy(left_ptr);
                left_ptr.* = left;
                const right_ptr = try ctx.allocator.create(sql.Predicate);
                right_ptr.* = right;
                left = sql.Predicate{ .or_ = .{ .left = left_ptr, .right = right_ptr } };
            },
            else => break,
        }
    }
    return left;
}

fn parseAnd(ctx: *ParserContext) ParseError!sql.Predicate {
    var left = try parseNot(ctx);
    errdefer deinitPred(ctx.allocator, &left);
    var chain_depth: usize = 0;
    defer ctx.depth -= chain_depth;
    while (true) {
        const tok = ctx.peek();
        switch (tok) {
            .kw_and => {
                // Each chained AND grows the left-leaning AST height by 1;
                // bound it with `max_depth` alongside nested parens and NOT.
                try ctx.enterDepth();
                chain_depth += 1;
                _ = try ctx.next(); // consume AND
                const right = try parseNot(ctx);
                errdefer deinitPred(ctx.allocator, &right);
                const left_ptr = try ctx.allocator.create(sql.Predicate);
                errdefer ctx.allocator.destroy(left_ptr);
                left_ptr.* = left;
                const right_ptr = try ctx.allocator.create(sql.Predicate);
                right_ptr.* = right;
                left = sql.Predicate{ .and_ = .{ .left = left_ptr, .right = right_ptr } };
            },
            else => break,
        }
    }
    return left;
}

fn parseNot(ctx: *ParserContext) ParseError!sql.Predicate {
    const tok = ctx.peek();
    switch (tok) {
        .kw_not => {
            try ctx.enterDepth();
            defer ctx.leaveDepth();
            _ = try ctx.next(); // consume NOT
            const inner = try parseNot(ctx);
            errdefer deinitPred(ctx.allocator, &inner);
            const inner_ptr = try ctx.allocator.create(sql.Predicate);
            inner_ptr.* = inner;
            return sql.Predicate{ .not_ = inner_ptr };
        },
        else => return try parsePrimary(ctx),
    }
}

fn parsePrimary(ctx: *ParserContext) ParseError!sql.Predicate {
    const tok = ctx.peek();
    switch (tok) {
        .lparen => {
            try ctx.enterDepth();
            defer ctx.leaveDepth();
            _ = try ctx.next(); // consume (
            const inner = try parseExpr(ctx);
            errdefer deinitPred(ctx.allocator, &inner);
            const close = ctx.peek();
            switch (close) {
                .rparen => {
                    _ = try ctx.next(); // consume )
                    return inner;
                },
                else => return ParseError.ExpectedRParen,
            }
        },
        .kw_has, .kw_not_has => {
            const is_not = tok == .kw_not_has;
            _ = try ctx.next(); // consume has/not_has
            return try parseHasEdge(ctx, is_not);
        },
        .ident => return try parseComparison(ctx),
        else => return ParseError.ExpectedExpression,
    }
}

/// Parse `has(edge_name [, expr])` / `not_has(edge_name)`.
/// Produces schema-unaware `.has_edge` / `.not_has_edge` placeholders; the
/// codegen layer (QueryBuilder.WhereEntQL) lowers them to EXISTS subqueries
/// using schema metadata.
fn parseHasEdge(ctx: *ParserContext, is_not: bool) ParseError!sql.Predicate {
    if (ctx.peek() != .lparen) return ParseError.ExpectedLParen;
    _ = try ctx.next(); // consume (
    const edge_name = try ctx.expectIdent();
    if (edge_name.len == 0) return ParseError.ExpectedIdentifier;

    var nested: ?*const sql.Predicate = null;
    errdefer if (nested) |n| {
        deinitPred(ctx.allocator, n);
        ctx.allocator.destroy(@constCast(n));
    };
    if (ctx.peek() == .comma) {
        if (is_not) return ParseError.ExpectedRParen; // not_has takes no predicate
        try ctx.enterDepth();
        defer ctx.leaveDepth();
        _ = try ctx.next(); // consume ,
        const inner = try parseExpr(ctx);
        errdefer deinitPred(ctx.allocator, &inner);
        const p = try ctx.allocator.create(sql.Predicate);
        p.* = inner;
        nested = p;
    }
    if (ctx.peek() != .rparen) return ParseError.ExpectedRParen;
    _ = try ctx.next(); // consume )

    if (is_not) {
        return sql.Predicate{ .not_has_edge = .{ .edge_name = edge_name, .fk_col = "" } };
    }
    return sql.Predicate{ .has_edge = .{ .edge_name = edge_name, .fk_col = "", .pred = nested } };
}

fn parseComparison(ctx: *ParserContext) ParseError!sql.Predicate {
    const field = try ctx.expectIdent();
    const op = try ctx.expectOp();

    switch (op) {
        .op_eq => {
            const val = try ctx.expectValue();
            return sql.EQ(field, val);
        },
        .op_ne => {
            const val = try ctx.expectValue();
            return sql.NE(field, val);
        },
        .op_gt => {
            const val = try ctx.expectValue();
            return sql.GT(field, val);
        },
        .op_lt => {
            const val = try ctx.expectValue();
            return sql.LT(field, val);
        },
        .op_gte => {
            const val = try ctx.expectValue();
            return sql.GTE(field, val);
        },
        .op_lte => {
            const val = try ctx.expectValue();
            return sql.LTE(field, val);
        },
        .op_eqfold => {
            const val = try ctx.expectValue();
            return sql.EQFold(field, val);
        },
        .kw_in => {
            // expect LPAREN, values, RPAREN
            const lparen = ctx.peek();
            switch (lparen) {
                .lparen => _ = try ctx.next(),
                else => return ParseError.ExpectedLParen,
            }
            var values = std.array_list.Managed(sql.Value).init(ctx.allocator);
            errdefer values.deinit();
            while (true) {
                const val = try ctx.expectValue();
                try values.append(val);
                const next_tok = ctx.peek();
                switch (next_tok) {
                    .comma => {
                        _ = try ctx.next();
                        continue;
                    },
                    .rparen => {
                        _ = try ctx.next();
                        break;
                    },
                    else => return ParseError.ExpectedRParen,
                }
            }
            return sql.In(field, try values.toOwnedSlice());
        },
        .kw_not => {
            // NOT IN: expect kw_in followed by LPAREN, values, RPAREN
            const next_tok = ctx.peek();
            switch (next_tok) {
                .kw_in => {
                    _ = try ctx.next(); // consume IN
                    const lparen = ctx.peek();
                    switch (lparen) {
                        .lparen => _ = try ctx.next(),
                        else => return ParseError.ExpectedLParen,
                    }
                    var values = std.array_list.Managed(sql.Value).init(ctx.allocator);
                    errdefer values.deinit();
                    while (true) {
                        const val = try ctx.expectValue();
                        try values.append(val);
                        const after_val = ctx.peek();
                        switch (after_val) {
                            .comma => {
                                _ = try ctx.next();
                                continue;
                            },
                            .rparen => {
                                _ = try ctx.next();
                                break;
                            },
                            else => return ParseError.ExpectedRParen,
                        }
                    }
                    return sql.NotIn(field, try values.toOwnedSlice());
                },
                else => return ParseError.ExpectedOperator,
            }
        },
        .kw_contains => {
            const val = try ctx.expectValue();
            // Escape LIKE wildcards (`%`, `_`, `\`) via ContainsEscaped so
            // user input like `"100%"` or `"%"` matches literally.
            const s = switch (val) {
                .string => |s| s,
                else => return ParseError.MismatchedTypes,
            };
            return sql.ContainsEscaped(field, s);
        },
        .kw_is => {
            // Check for NULL or NOT NULL
            const next_tok = ctx.peek();
            switch (next_tok) {
                .kw_null => {
                    _ = try ctx.next();
                    return sql.IsNull(field);
                },
                .kw_not => {
                    _ = try ctx.next();
                    const after = ctx.peek();
                    switch (after) {
                        .kw_null => {
                            _ = try ctx.next();
                            return sql.IsNotNull(field);
                        },
                        else => return ParseError.ExpectedValue,
                    }
                },
                else => return ParseError.ExpectedValue,
            }
        },
        else => return ParseError.ExpectedOperator,
    }
}

// ------------------------------------------------------------------
// Convenience: parse into an allocator-managed predicate with cleanup
// ------------------------------------------------------------------

/// ParsedPredicate wraps a Predicate and provides a `deinit` method
/// to free any heap-allocated memory owned by the predicate tree (plus the
/// owned source buffer when created via `parseOwned`).
pub const ParsedPredicate = struct {
    pred: sql.Predicate,
    allocator: std.mem.Allocator,
    source: ?[]u8 = null,

    pub fn deinit(self: *ParsedPredicate) void {
        deinitPred(self.allocator, &self.pred);
        if (self.source) |src| {
            self.allocator.free(src);
            self.source = null;
        }
    }
};

/// Parse an EntQL expression into a self-contained `ParsedPredicate` that owns
/// a copy of `input` (unescaping `\"` / `\'` / `\\` string literals in place).
/// Safe to outlive the caller's `input` buffer. Call `.deinit()` to free.
pub fn parseOwned(allocator: std.mem.Allocator, input: []const u8) !ParsedPredicate {
    const source = try allocator.dupe(u8, input);
    errdefer allocator.free(source);
    var ctx = try ParserContext.initOwned(allocator, source);
    var parsed = try parseExpr(&ctx);
    errdefer deinitPred(allocator, &parsed);
    if (ctx.peek() != .eof) {
        return ParseError.UnexpectedToken;
    }
    return .{
        .pred = parsed,
        .allocator = allocator,
        .source = source,
    };
}

pub fn deinitPred(allocator: std.mem.Allocator, pred: *const sql.Predicate) void {
    switch (pred.*) {
        .in => |p| {
            allocator.free(p.values);
        },
        .not_in => |p| {
            allocator.free(p.values);
        },
        .like => |p| {
            allocator.free(p.value.string);
        },
        .has_edge => |h| {
            if (h.pred) |p| {
                deinitPred(allocator, p);
                allocator.destroy(p);
            }
        },
        .has_neighbors_with => |h| {
            // Owned slice produced by lowerHasEdge (empty means the static
            // `&.{}` placeholder — do not free it).
            if (h.preds.len > 0) {
                for (h.preds) |*sub| deinitPred(allocator, sub);
                allocator.free(h.preds);
            }
        },
        .and_ => |p| {
            deinitPred(allocator, p.left);
            deinitPred(allocator, p.right);
            allocator.destroy(p.left);
            allocator.destroy(p.right);
        },
        .or_ => |p| {
            deinitPred(allocator, p.left);
            deinitPred(allocator, p.right);
            allocator.destroy(p.left);
            allocator.destroy(p.right);
        },
        .not_ => |p| {
            deinitPred(allocator, p);
            allocator.destroy(p);
        },
        else => {}, // leaf predicates don't own heap memory
    }
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "EntQL: simple equality" {
    const allocator = std.testing.allocator;
    const pred = try parse(allocator, "name = \"alice\"");
    try std.testing.expectEqualDeep(sql.Predicate{ .eq = .{ .column = "name", .value = .{ .string = "alice" } } }, pred);
}

test "EntQL: numeric comparison" {
    const allocator = std.testing.allocator;
    const pred = try parse(allocator, "age > 18");
    try std.testing.expectEqualDeep(sql.Predicate{ .gt = .{ .column = "age", .value = .{ .int = 18 } } }, pred);
}

test "EntQL: comparison operators" {
    const allocator = std.testing.allocator;
    const p1 = try parse(allocator, "age >= 10");
    try std.testing.expectEqualDeep(sql.Predicate{ .gte = .{ .column = "age", .value = .{ .int = 10 } } }, p1);

    const p2 = try parse(allocator, "age < 65");
    try std.testing.expectEqualDeep(sql.Predicate{ .lt = .{ .column = "age", .value = .{ .int = 65 } } }, p2);

    const p3 = try parse(allocator, "age <= 100");
    try std.testing.expectEqualDeep(sql.Predicate{ .lte = .{ .column = "age", .value = .{ .int = 100 } } }, p3);

    const p4 = try parse(allocator, "name != \"bob\"");
    try std.testing.expectEqualDeep(sql.Predicate{ .ne = .{ .column = "name", .value = .{ .string = "bob" } } }, p4);
}

test "EntQL: IN clause" {
    const allocator = std.testing.allocator;
    const p = try parse(allocator, "status IN (\"active\", \"pending\")");
    switch (p) {
        .in => |inp| {
            try std.testing.expectEqualStrings("status", inp.column);
            try std.testing.expectEqual(@as(usize, 2), inp.values.len);
            try std.testing.expectEqualStrings("active", inp.values[0].string);
            try std.testing.expectEqualStrings("pending", inp.values[1].string);
            allocator.free(inp.values);
        },
        else => @panic("expected IN predicate"),
    }
}

test "EntQL: CONTAINS (LIKE)" {
    const allocator = std.testing.allocator;
    const p = try parse(allocator, "name CONTAINS \"ali\"");
    switch (p) {
        .like_escaped => |lp| {
            try std.testing.expectEqualStrings("name", lp.column);
            try std.testing.expectEqualStrings("ali", lp.needle);
            try std.testing.expectEqual(.contains, lp.mode);
        },
        else => @panic("expected like_escaped predicate"),
    }
}

test "EntQL: IS NULL / IS NOT NULL" {
    const allocator = std.testing.allocator;
    const p1 = try parse(allocator, "deleted_at IS NULL");
    try std.testing.expectEqualDeep(sql.Predicate{ .is_null = "deleted_at" }, p1);

    const p2 = try parse(allocator, "name IS NOT NULL");
    try std.testing.expectEqualDeep(sql.Predicate{ .is_not_null = "name" }, p2);
}

test "EntQL: AND / OR" {
    const allocator = std.testing.allocator;
    const p = try parse(allocator, "age > 18 AND age < 65");
    defer deinitPred(allocator, &p);
    switch (p) {
        .and_ => |a| {
            try std.testing.expectEqualDeep(sql.Predicate{ .gt = .{ .column = "age", .value = .{ .int = 18 } } }, a.left.*);
            try std.testing.expectEqualDeep(sql.Predicate{ .lt = .{ .column = "age", .value = .{ .int = 65 } } }, a.right.*);
        },
        else => @panic("expected AND predicate"),
    }
}

test "EntQL: NOT" {
    const allocator = std.testing.allocator;
    const p = try parse(allocator, "NOT name = \"alice\"");
    defer deinitPred(allocator, &p);
    switch (p) {
        .not_ => |n| {
            try std.testing.expectEqualDeep(sql.Predicate{ .eq = .{ .column = "name", .value = .{ .string = "alice" } } }, n.*);
        },
        else => @panic("expected NOT predicate"),
    }
}

test "EntQL: parenthesized expression" {
    const allocator = std.testing.allocator;
    const p = try parse(allocator, "(name = \"alice\" OR name = \"bob\") AND age > 18");
    defer deinitPred(allocator, &p);
    switch (p) {
        .and_ => |a| {
            switch (a.left.*) {
                .or_ => |o| {
                    try std.testing.expectEqualDeep(sql.Predicate{ .eq = .{ .column = "name", .value = .{ .string = "alice" } } }, o.left.*);
                    try std.testing.expectEqualDeep(sql.Predicate{ .eq = .{ .column = "name", .value = .{ .string = "bob" } } }, o.right.*);
                },
                else => @panic("expected OR"),
            }
            try std.testing.expectEqualDeep(sql.Predicate{ .gt = .{ .column = "age", .value = .{ .int = 18 } } }, a.right.*);
        },
        else => @panic("expected AND"),
    }
}

test "EntQL: SQL builder output" {
    const allocator = std.testing.allocator;
    const Dialect = @import("../base/dialect.zig").Dialect;

    var b = sql.Builder.init(allocator, Dialect.sqlite);
    defer b.deinit();
    try b.writeString("SELECT * FROM users WHERE ");

    const pred = try parse(allocator, "age > 18 AND name CONTAINS \"ali\"");
    defer deinitPred(allocator, &pred);
    try pred.appendTo(&b);

    const q = b.query();
    try std.testing.expectEqualStrings("SELECT * FROM users WHERE (\"age\" > ? AND \"name\" LIKE '%ali%' ESCAPE '\\')", q.sql);
    try std.testing.expectEqual(@as(usize, 1), q.args.len);
    try std.testing.expectEqual(@as(i64, 18), q.args[0].int);
}

test "EntQL: parseOwned unescapes backslash quotes and escapes CONTAINS wildcards" {
    const allocator = std.testing.allocator;
    const Dialect = @import("../base/dialect.zig").Dialect;

    // Backslash-escaped quotes must not terminate the string early (injection guard)
    // and parseOwned owns a copy so mutating the caller's input buffer is safe.
    var mutable_input: [64]u8 = undefined;
    const raw = "name = \"a\\\" OR 1=1\" AND note CONTAINS \"100%_\"";
    @memcpy(mutable_input[0..raw.len], raw);

    var owned = try parseOwned(allocator, mutable_input[0..raw.len]);
    defer owned.deinit();
    @memset(mutable_input[0..raw.len], 'X');

    var b = sql.Builder.init(allocator, Dialect.sqlite);
    defer b.deinit();
    try owned.pred.appendTo(&b);
    const q = b.query();
    try std.testing.expectEqual(@as(usize, 1), q.args.len);
    try std.testing.expectEqualStrings("a\" OR 1=1", q.args[0].string);
    try std.testing.expect(std.mem.indexOf(u8, q.sql, "LIKE '%100\\%\\_%' ESCAPE '\\'") != null);
}

test "EntQL: NOT IN" {
    const allocator = std.testing.allocator;
    const p = try parse(allocator, "status NOT IN (\"active\", \"deleted\")");
    switch (p) {
        .not_in => |np| {
            defer allocator.free(np.values);
            try std.testing.expectEqualStrings("status", np.column);
            try std.testing.expectEqual(@as(usize, 2), np.values.len);
            try std.testing.expectEqualStrings("active", np.values[0].string);
            try std.testing.expectEqualStrings("deleted", np.values[1].string);
        },
        else => @panic("expected NOT_IN predicate"),
    }
}

test "EntQL: EQFold =~" {
    const allocator = std.testing.allocator;
    const p = try parse(allocator, "name =~ \"Alice\"");
    try std.testing.expectEqualDeep(sql.Predicate{
        .eq_fold = .{ .column = "name", .value = .{ .string = "Alice" } },
    }, p);
}

test "EntQL: has and not_has parse into edge placeholders" {
    const allocator = std.testing.allocator;

    {
        var p = try parse(allocator, "has(pets)");
        defer deinitPred(allocator, &p);
        try std.testing.expectEqualStrings("pets", p.has_edge.edge_name);
        try std.testing.expect(p.has_edge.pred == null);
    }
    {
        var p = try parse(allocator, "not_has(pets)");
        defer deinitPred(allocator, &p);
        try std.testing.expectEqualStrings("pets", p.not_has_edge.edge_name);
    }
    {
        // Nested predicate: has(pets, name = "fido")
        var p = try parse(allocator, "has(pets, name = \"fido\")");
        defer deinitPred(allocator, &p);
        try std.testing.expectEqualStrings("pets", p.has_edge.edge_name);
        try std.testing.expect(p.has_edge.pred != null);
        try std.testing.expectEqualStrings("name", p.has_edge.pred.?.eq.column);
    }
}

test "EntQL: SQL builder rejects schema-unaware edge predicates" {
    const allocator = std.testing.allocator;
    const Dialect = @import("../base/dialect.zig").Dialect;

    var b = sql.Builder.init(allocator, Dialect.sqlite);
    defer b.deinit();

    try std.testing.expectError(error.UnimplementedHasEdge, sql.HasEdge("pets", "user_id").appendTo(&b));
    try std.testing.expectError(error.UnimplementedHasEdge, sql.NotHasEdge("pets", "user_id").appendTo(&b));
}

test "EntQL: NOT IN and EQFold with SQL builder" {
    const allocator = std.testing.allocator;
    const Dialect = @import("../base/dialect.zig").Dialect;

    // Test NOT IN
    {
        var b = sql.Builder.init(allocator, Dialect.sqlite);
        defer b.deinit();
        try b.writeString("SELECT * FROM users WHERE ");
        const pred = try parse(allocator, "status NOT IN (\"a\", \"b\")");
        defer deinitPred(allocator, &pred);
        try pred.appendTo(&b);
        const q = b.query();
        try std.testing.expectEqualStrings("SELECT * FROM users WHERE \"status\" NOT IN (?, ?)", q.sql);
        try std.testing.expectEqual(@as(usize, 2), q.args.len);
    }

    // Test EQFold
    {
        var b = sql.Builder.init(allocator, Dialect.sqlite);
        defer b.deinit();
        try b.writeString("SELECT * FROM users WHERE ");
        const pred = try parse(allocator, "name =~ \"Alice\"");
        defer deinitPred(allocator, &pred);
        try pred.appendTo(&b);
        const q = b.query();
        try std.testing.expectEqualStrings("SELECT * FROM users WHERE LOWER(\"name\") = LOWER(?)", q.sql);
        try std.testing.expectEqual(@as(usize, 1), q.args.len);
        try std.testing.expectEqualStrings("Alice", q.args[0].string);
    }
}

/// Parse an OrderBy string (e.g., "age DESC, created_at ASC, name") into a slice of `sql.Order` terms.
/// Caller owns returned slice and must free each `Order.column.name` string plus slice.
///
/// Each column name must pass `sql_ident.validateIdent` (Z28): this is the
/// dynamic-ORDER-BY entry that used to accept any byte string and hand it to
/// `quoteIdent`. Direction tokens are only `ASC` / `DESC` (case-insensitive);
/// anything else — including trailing junk after a valid direction — is
/// `UnexpectedToken`, same fail-closed stance as `parse`'s end-of-input check.
pub fn parseOrder(allocator: std.mem.Allocator, input: []const u8) ![]const sql.Order {
    var terms = std.array_list.Managed(sql.Order).init(allocator);
    errdefer {
        for (terms.items) |t| {
            switch (t) {
                .column => |c| allocator.free(c.name),
                else => {},
            }
        }
        terms.deinit();
    }

    var iter = std.mem.splitScalar(u8, input, ',');
    while (iter.next()) |raw_term| {
        const term = std.mem.trim(u8, raw_term, " \t\r\n");
        if (term.len == 0) continue;

        var parts_iter = std.mem.tokenizeAny(u8, term, " \t\r\n");
        const name_part = parts_iter.next() orelse continue;
        // Refuse before the dupe: a nonsense name never becomes an owned term
        // the errdefer would have to free.
        try sql_ident.validateIdent(name_part);

        var is_desc = false;
        var saw_dir = false;
        while (parts_iter.next()) |dir_part| {
            const trimmed_dir = std.mem.trim(u8, dir_part, " \t\r\n");
            if (trimmed_dir.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(trimmed_dir, "DESC")) {
                if (saw_dir) return ParseError.UnexpectedToken;
                is_desc = true;
                saw_dir = true;
            } else if (std.ascii.eqlIgnoreCase(trimmed_dir, "ASC")) {
                if (saw_dir) return ParseError.UnexpectedToken;
                is_desc = false;
                saw_dir = true;
            } else {
                // Trailing junk used to be dropped (`age DESC drop` → DESC),
                // which is the OrderBy twin of the EntQL prefix-parse fail-open.
                return ParseError.UnexpectedToken;
            }
        }

        // Copy-then-append: the name is owned by this frame until `append`
        // takes it. A bare `append(try dupe(…))` leaks the copy when the
        // append itself fails; the errdefer above only sees items already
        // in `terms`.
        const name_duped = try allocator.dupe(u8, name_part);
        {
            errdefer allocator.free(name_duped);
            try terms.append(sql.Order{ .column = .{ .name = name_duped, .desc = is_desc } });
        }
    }

    return terms.toOwnedSlice();
}

test "EntQL: parseOrder terms" {
    const allocator = std.testing.allocator;
    const orders = try parseOrder(allocator, "age DESC, created_at ASC, name");
    defer {
        for (orders) |o| allocator.free(o.column.name);
        allocator.free(orders);
    }

    try std.testing.expectEqual(@as(usize, 3), orders.len);
    try std.testing.expectEqualStrings("age", orders[0].column.name);
    try std.testing.expect(orders[0].column.desc);
    try std.testing.expectEqualStrings("created_at", orders[1].column.name);
    try std.testing.expect(!orders[1].column.desc);
    try std.testing.expectEqualStrings("name", orders[2].column.name);
    try std.testing.expect(!orders[2].column.desc);
}

test "EntQL: parseOrder refuses a bad column name and trailing junk" {
    const allocator = std.testing.allocator;

    // Z28: anything outside `[A-Za-z_][A-Za-z0-9_]*` is refused before it
    // reaches `quoteIdent` (quotes would escape injection, but a nonsense
    // name is still not a column the caller meant).
    const bad_names = [_][]const u8{
        "age;drop",
        "1age",
        "id\"x",
        "id.table",
        "age-desc",
    };
    for (bad_names) |input| {
        try std.testing.expectError(error.InvalidIdentifier, parseOrder(allocator, input));
    }

    // Direction is ASC/DESC only; a second direction or any other token is
    // the OrderBy twin of `parse`'s "must consume the whole input". A space
    // inside what looked like a name (`id name`) also lands here — the first
    // token validates as an ident, the second is not ASC/DESC.
    const bad_dirs = [_][]const u8{
        "age DESC junk",
        "age ASC DESC",
        "age DESC DESC",
        "age FOO",
        "age DESC;DROP",
        "id name",
    };
    for (bad_dirs) |input| {
        try std.testing.expectError(ParseError.UnexpectedToken, parseOrder(allocator, input));
    }

    // Controls: bare name, ASC, DESC, tabs/newlines, and mixed case still parse.
    const ok = try parseOrder(allocator, "age\tdesc, created_at\nAsc");
    defer {
        for (ok) |o| allocator.free(o.column.name);
        allocator.free(ok);
    }
    try std.testing.expectEqual(@as(usize, 2), ok.len);
    try std.testing.expectEqualStrings("age", ok[0].column.name);
    try std.testing.expect(ok[0].column.desc);
    try std.testing.expectEqualStrings("created_at", ok[1].column.name);
    try std.testing.expect(!ok[1].column.desc);
}

// The parser is a prefix parser: it stops at the first token it cannot
// continue with. Everything after that token used to be dropped silently, so
// `WhereEntQL("age > 1 age < 5")` filtered on `age > 1` alone — a query with
// fewer conditions than was written, indistinguishable from a full parse.
test "EntQL: input the parser does not consume entirely is rejected" {
    const allocator = std.testing.allocator;

    const rejected = [_][]const u8{
        "name = \"alice\" zzz",
        "age > 1 age < 5",
        "age > 1, name = \"b\"",
        "name = \"alice\" )",
        "status IN (\"a\", \"b\") junk",
        "has(cars) trailing",
        "not_has(cars) x",
        "(name = \"a\") (name = \"b\")",
    };
    for (rejected) |input| {
        try std.testing.expectError(ParseError.UnexpectedToken, parse(allocator, input));
    }

    // Controls: a complete expression still parses, trailing whitespace
    // included, and the prefix that used to be accepted alone still is.
    const accepted = [_][]const u8{
        "name = \"alice\"",
        "name = \"alice\"   ",
        "\t age > 1  AND ( name = \"a\" OR name = \"b\" ) \n",
        "status IN (\"a\", \"b\")",
    };
    for (accepted) |input| {
        const pred = try parse(allocator, input);
        deinitPred(allocator, &pred);
    }
}

// A rejected expression must release what it built before failing. The
// testing allocator turns a leak into a test failure, so these assertions
// cover the cleanup as well as the error: the IN lists (heap `values`) and
// the `CONTAINS` pattern are the allocations a half-built tree holds.
test "EntQL: a rejected expression frees the tree it built" {
    const allocator = std.testing.allocator;

    // Fails while parsing the right operand of OR/AND — the left operand is a
    // complete tree by then (an IN list in the second case).
    try std.testing.expectError(error.ExpectedExpression, parse(allocator, "a IN (1, 2) OR"));
    try std.testing.expectError(error.ExpectedExpression, parse(allocator, "name CONTAINS 'x' AND"));
    try std.testing.expectError(error.ExpectedExpression, parse(allocator, "a = 1 AND b = 2 OR"));
    try std.testing.expectError(error.ExpectedExpression, parse(allocator, "NOT (a IN (1, 2)) AND"));

    // Fails on the closing paren of a nested `has(…)` predicate.
    try std.testing.expectError(error.ExpectedRParen, parse(allocator, "has(cars, price > 5"));
    try std.testing.expectError(error.ExpectedRParen, parse(allocator, "has(cars, price IN (1, 2)"));

    // Fails on the end-of-input check with a complete tree in hand, which is
    // the path added with that check.
    try std.testing.expectError(error.UnexpectedToken, parse(allocator, "a IN (1, 2) zzz"));
    try std.testing.expectError(error.UnexpectedToken, parse(allocator, "name CONTAINS 'x' zzz"));
}

test "EntQL: excessive nesting depth fails with MaxDepthExceeded without leaking" {
    const allocator = std.testing.allocator;

    // 1. Nested parentheses beyond max_depth.
    {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(allocator);
        for (0..max_depth + 2) |_| try buf.append(allocator, '(');
        try buf.appendSlice(allocator, "a = 1");
        for (0..max_depth + 2) |_| try buf.append(allocator, ')');
        try std.testing.expectError(error.MaxDepthExceeded, parse(allocator, buf.items));
    }

    // 2. Chained NOT beyond max_depth (frees partially-allocated nodes).
    {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(allocator);
        for (0..max_depth + 2) |_| try buf.appendSlice(allocator, "NOT ");
        try buf.appendSlice(allocator, "a = 1");
        try std.testing.expectError(error.MaxDepthExceeded, parse(allocator, buf.items));
    }

    // 3. Exactly at max_depth still succeeds cleanly.
    {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(allocator);
        for (0..max_depth) |_| try buf.append(allocator, '(');
        try buf.appendSlice(allocator, "a = 1");
        for (0..max_depth) |_| try buf.append(allocator, ')');
        const pred = try parse(allocator, buf.items);
        deinitPred(allocator, &pred);
    }

    // 4. Flat AND / OR chains beyond max_depth must fail with MaxDepthExceeded
    //    (cannot bypass the stack guard by building a deep left-leaning tree).
    for ([_][]const u8{ " AND ", " OR " }) |op| {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(allocator);
        try buf.appendSlice(allocator, "a = 1");
        for (0..max_depth + 2) |_| {
            try buf.appendSlice(allocator, op);
            try buf.appendSlice(allocator, "a = 1");
        }
        try std.testing.expectError(error.MaxDepthExceeded, parse(allocator, buf.items));
    }
}

test "EntQL: overflowing float literals return error.Overflow" {
    const allocator = std.testing.allocator;
    const digits: [310]u8 = @splat('9');

    const pos = try allocator.print("score > {s}.0", .{digits});
    defer allocator.free(pos);
    try std.testing.expectError(error.Overflow, parse(allocator, pos));

    const neg = try allocator.print("score < -{s}.0", .{digits});
    defer allocator.free(neg);
    try std.testing.expectError(error.Overflow, parse(allocator, neg));
}
