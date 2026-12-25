//! SQL DDL & live-database → Zig `zent` `Schema(...)` reverse generator.
//!
//! Two entry points share one IR and one emitter:
//!   * `generateFromSql` — offline parser over SQL DDL scripts (`CREATE TABLE`,
//!     `CREATE [UNIQUE] INDEX`, `ALTER TABLE ... ADD FOREIGN KEY`) across
//!     SQLite, PostgreSQL, and MySQL/MariaDB spellings.
//!   * `generateFromDriver` — live catalog introspection over any connected
//!     `sql_driver.Driver` (reusing `migrate/introspect.zig`).
//!
//! Output is self-contained Zig source declaring `pub const <Entity> = Schema(...)`
//! plus `pub const AllSchemas = .{ ... };`.

const std = @import("std");
const sql_driver = @import("../sql/driver.zig");
const introspect = @import("introspect.zig");

pub const Options = struct {
    /// Emit `.table_name = "<physical>"` even when it matches `toSnakeCase(entity)`.
    always_emit_table_name: bool = false,
    /// Skip internal migration-history tables (e.g. `zent_migrations`).
    skip_internal_tables: bool = true,
};

pub const DefaultVal = union(enum) {
    none,
    bool: bool,
    /// Exact SQL numeric literal text (e.g. `0`, `-5`, `0.00`, `9.99`), so
    /// `DECIMAL` preserves trailing scale zeros while `Int`/`Float` parse it.
    number: []u8,
    string: []u8,
    /// Non-literal SQL expression (`CURRENT_TIMESTAMP`, `gen_random_uuid()`, …),
    /// preserved as a comment rather than an invalid Zig default.
    expr: []u8,

    fn deinit(self: *DefaultVal, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .number => |s| allocator.free(s),
            .string => |s| allocator.free(s),
            .expr => |s| allocator.free(s),
            else => {},
        }
        self.* = .none;
    }
};

pub const ParsedColumn = struct {
    name: []u8,
    raw_type: []u8,
    nullable: bool = true,
    unique: bool = false,
    primary_key: bool = false,
    auto_increment: bool = false,
    default: DefaultVal = .none,
    max_length: ?usize = null,
    vector_dims: ?usize = null,
    enum_values: std.ArrayListUnmanaged([]u8) = .empty,

    fn deinit(self: *ParsedColumn, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.raw_type);
        self.default.deinit(allocator);
        for (self.enum_values.items) |ev| allocator.free(ev);
        self.enum_values.deinit(allocator);
    }
};

pub const ParsedIndex = struct {
    name: ?[]u8 = null,
    columns: std.ArrayListUnmanaged([]u8) = .empty,
    unique: bool = false,

    fn deinit(self: *ParsedIndex, allocator: std.mem.Allocator) void {
        if (self.name) |n| allocator.free(n);
        for (self.columns.items) |col| allocator.free(col);
        self.columns.deinit(allocator);
    }
};

pub const ParsedForeignKey = struct {
    column: []u8,
    ref_table: []u8,
    ref_column: []u8,

    fn deinit(self: *ParsedForeignKey, allocator: std.mem.Allocator) void {
        allocator.free(self.column);
        allocator.free(self.ref_table);
        allocator.free(self.ref_column);
    }
};

pub const ParsedTable = struct {
    name: []u8,
    columns: std.ArrayListUnmanaged(ParsedColumn) = .empty,
    indexes: std.ArrayListUnmanaged(ParsedIndex) = .empty,
    foreign_keys: std.ArrayListUnmanaged(ParsedForeignKey) = .empty,

    pub fn deinit(self: *ParsedTable, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        for (self.columns.items) |*col| col.deinit(allocator);
        self.columns.deinit(allocator);
        for (self.indexes.items) |*idx| idx.deinit(allocator);
        self.indexes.deinit(allocator);
        for (self.foreign_keys.items) |*fk| fk.deinit(allocator);
        self.foreign_keys.deinit(allocator);
    }
};

pub const ParsedSchema = struct {
    tables: std.ArrayListUnmanaged(ParsedTable) = .empty,

    pub fn deinit(self: *ParsedSchema, allocator: std.mem.Allocator) void {
        for (self.tables.items) |*t| t.deinit(allocator);
        self.tables.deinit(allocator);
    }

    fn findTable(self: *ParsedSchema, name: []const u8) ?*ParsedTable {
        for (self.tables.items) |*t| {
            if (std.ascii.eqlIgnoreCase(t.name, name)) return t;
        }
        return null;
    }
};

/// Parse SQL DDL text and emit Zig `zent` `Schema(...)` source code.
/// Caller owns the returned slice (`allocator.free`).
pub fn generateFromSql(allocator: std.mem.Allocator, sql_text: []const u8, opts: Options) ![]u8 {
    var parsed = try parseSqlDdl(allocator, sql_text);
    defer parsed.deinit(allocator);
    return try emitZigSchemas(allocator, parsed.tables.items, opts);
}

/// Introspect a live database connection (`SQLite`, `PostgreSQL`, or `MySQL`)
/// and emit Zig `zent` `Schema(...)` source code. Caller owns the returned slice.
pub fn generateFromDriver(allocator: std.mem.Allocator, drv: sql_driver.Driver, opts: Options) ![]u8 {
    var table_names = try listExistingTables(allocator, drv);
    defer {
        for (table_names.items) |n| allocator.free(n);
        table_names.deinit(allocator);
    }

    var parsed = ParsedSchema{};
    defer parsed.deinit(allocator);

    for (table_names.items) |tname| {
        if (opts.skip_internal_tables and isInternalTable(tname)) continue;

        var tbl = ParsedTable{ .name = try allocator.dupe(u8, tname) };
        errdefer tbl.deinit(allocator);

        var cols = try introspect.getExistingColumns(allocator, drv, tname);
        defer introspect.freeExistingColumns(allocator, &cols);
        for (cols.items) |ec| {
            var type_owned: ?[]u8 = null;
            defer if (type_owned) |t| allocator.free(t);
            const effective_type: []const u8 = if (std.ascii.eqlIgnoreCase(ec.sql_type, "user-defined") and ec.udt_name.len > 0)
                ec.udt_name
            else if (std.ascii.eqlIgnoreCase(ec.sql_type, "array") and ec.udt_name.len > 1 and ec.udt_name[0] == '_') blk: {
                type_owned = try pgArrayUdtToSqlTypeAlloc(allocator, ec.udt_name);
                break :blk type_owned.?;
            } else ec.sql_type;

            var col: ParsedColumn = blk: {
                const name_copy = try allocator.dupe(u8, ec.name);
                errdefer allocator.free(name_copy);
                const type_copy = try allocator.dupe(u8, effective_type);
                break :blk .{
                    .name = name_copy,
                    .raw_type = type_copy,
                    .nullable = !ec.not_null,
                    .primary_key = ec.pk,
                    .max_length = if (ec.char_max_length) |n| (if (n > 0) @as(usize, @intCast(n)) else null) else null,
                };
            };
            errdefer col.deinit(allocator);
            extractTypeMetadata(allocator, effective_type, &col) catch |err| return err;
            try tbl.columns.append(allocator, col);
        }

        // `introspect.getExistingColumns` only populates `.pk` on SQLite; query
        // primary key columns explicitly on PostgreSQL and MySQL so custom PKs
        // emit `.pk = "..."` and PK mirror indexes aren't misclassified as `.Unique()`.
        try markExistingPrimaryKeys(allocator, drv, tname, &tbl);

        var idxs = try introspect.getExistingIndexes(allocator, drv, tname);
        defer introspect.freeExistingIndexes(allocator, &idxs);
        for (idxs.items) |ei| {
            if (!ei.columns_comparable or ei.columns.len == 0) continue;
            // Skip primary-key mirror indexes (both single and composite).
            if (ei.unique and isPrimaryKeyMirror(&tbl, ei.columns)) continue;
            // Fold single-column unique index into `.Unique()` on the field.
            if (ei.unique and ei.columns.len == 1) {
                if (findCol(&tbl, ei.columns[0])) |c| {
                    if (c.primary_key) continue;
                    c.unique = true;
                    continue;
                }
            }
            var pi = ParsedIndex{
                .name = try allocator.dupe(u8, ei.name),
                .unique = ei.unique,
            };
            errdefer pi.deinit(allocator);
            for (ei.columns) |cname| {
                const copy = try allocator.dupe(u8, cname);
                {
                    errdefer allocator.free(copy);
                    try pi.columns.append(allocator, copy);
                }
            }
            try tbl.indexes.append(allocator, pi);
        }

        var fks = try introspect.getExistingForeignKeys(allocator, drv, tname);
        defer introspect.freeExistingForeignKeys(allocator, &fks);
        for (fks.items) |efk| {
            if (efk.columns.len == 0) continue;
            const ref_col_src = if (efk.ref_columns.len > 0) efk.ref_columns[0] else "id";
            const col_copy = try allocator.dupe(u8, efk.columns[0]);
            errdefer allocator.free(col_copy);
            const rt_copy = try allocator.dupe(u8, efk.ref_table);
            errdefer allocator.free(rt_copy);
            const rc_copy = try allocator.dupe(u8, ref_col_src);
            errdefer allocator.free(rc_copy);
            try tbl.foreign_keys.append(allocator, .{
                .column = col_copy,
                .ref_table = rt_copy,
                .ref_column = rc_copy,
            });
        }

        try parsed.tables.append(allocator, tbl);
    }

    return try emitZigSchemas(allocator, parsed.tables.items, opts);
}

fn isInternalTable(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "zent_migrations") or
        std.ascii.eqlIgnoreCase(name, "schema_migrations") or
        std.ascii.startsWithIgnoreCase(name, "sqlite_");
}

/// List base tables in the current database/schema across SQLite, PostgreSQL, and MySQL.
pub fn listExistingTables(allocator: std.mem.Allocator, drv: sql_driver.Driver) !std.ArrayListUnmanaged([]u8) {
    const query_sql = switch (drv.dialect().kind()) {
        .sqlite => "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
        .postgres => "SELECT table_name FROM information_schema.tables WHERE table_schema = current_schema() AND table_type = 'BASE TABLE' ORDER BY table_name",
        .mysql => "SELECT table_name FROM information_schema.tables WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE' ORDER BY table_name",
        .unknown => return error.UnsupportedDialect,
    };

    var list: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (list.items) |n| allocator.free(n);
        list.deinit(allocator);
    }

    var rows = try drv.query(query_sql, &.{});
    defer rows.deinit();
    while (rows.next()) |row| {
        const name = row.getText(0) orelse continue;
        const copy = try allocator.dupe(u8, name);
        {
            errdefer allocator.free(copy);
            try list.append(allocator, copy);
        }
    }
    if (rows.nextError()) |err| return err;
    return list;
}

fn pgArrayUdtToSqlTypeAlloc(allocator: std.mem.Allocator, udt_name: []const u8) ![]u8 {
    const elem = udt_name[1..];
    const mapped: []const u8 = if (std.ascii.eqlIgnoreCase(elem, "int2"))
        "smallint"
    else if (std.ascii.eqlIgnoreCase(elem, "int4"))
        "integer"
    else if (std.ascii.eqlIgnoreCase(elem, "int8"))
        "bigint"
    else if (std.ascii.eqlIgnoreCase(elem, "float4"))
        "real"
    else if (std.ascii.eqlIgnoreCase(elem, "float8"))
        "double precision"
    else if (std.ascii.eqlIgnoreCase(elem, "bool"))
        "boolean"
    else
        elem;
    return allocator.print("{s}[]", .{mapped});
}

fn markExistingPrimaryKeys(
    allocator: std.mem.Allocator,
    drv: sql_driver.Driver,
    table_name: []const u8,
    tbl: *ParsedTable,
) !void {
    _ = allocator;
    const query_sql = switch (drv.dialect().kind()) {
        .sqlite, .unknown => return,
        .postgres => "SELECT a.attname FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid JOIN pg_namespace n ON n.oid = c.relnamespace JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum = ANY(i.indkey) WHERE i.indisprimary AND c.relname = $1 AND n.nspname = current_schema()",
        .mysql => "SELECT column_name FROM information_schema.statistics WHERE table_schema = DATABASE() AND table_name = ? AND index_name = 'PRIMARY' ORDER BY seq_in_index",
    };

    var rows = try drv.query(query_sql, &.{.{ .string = table_name }});
    defer rows.deinit();
    while (rows.next()) |row| {
        const col_name = row.getText(0) orelse continue;
        if (findCol(tbl, col_name)) |c| {
            c.primary_key = true;
            c.nullable = false;
        }
    }
    if (rows.nextError()) |err| return err;
}

fn isPrimaryKeyMirror(tbl: *const ParsedTable, idx_cols: []const []const u8) bool {
    var pk_count: usize = 0;
    for (tbl.columns.items) |*col| {
        if (col.primary_key) pk_count += 1;
    }
    if (pk_count == 0 or idx_cols.len != pk_count) return false;
    for (idx_cols) |cname| {
        var matched = false;
        for (tbl.columns.items) |*col| {
            if (col.primary_key and std.ascii.eqlIgnoreCase(col.name, cname)) {
                matched = true;
                break;
            }
        }
        if (!matched) return false;
    }
    return true;
}

// ------------------------------------------------------------------
// SQL DDL Lexer & Parser
// ------------------------------------------------------------------

const TokenKind = enum {
    word,
    quoted_ident,
    string,
    number,
    lparen,
    rparen,
    lbracket,
    rbracket,
    comma,
    semicolon,
    dot,
    other,
    eof,
};

const Token = struct {
    kind: TokenKind,
    text: []const u8,
};

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipWsAndComments(self: *Lexer) void {
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (std.ascii.isWhitespace(ch)) {
                self.pos += 1;
                continue;
            }
            // `--` or `#` line comment
            if ((ch == '-' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '-') or ch == '#') {
                self.pos += 1;
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
                continue;
            }
            // `/* ... */` block comment (supports nesting)
            if (ch == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '*') {
                self.pos += 2;
                var depth: usize = 1;
                while (self.pos < self.src.len and depth > 0) {
                    if (self.src[self.pos] == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '*') {
                        depth += 1;
                        self.pos += 2;
                    } else if (self.src[self.pos] == '*' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') {
                        depth -= 1;
                        self.pos += 2;
                    } else {
                        self.pos += 1;
                    }
                }
                continue;
            }
            break;
        }
    }

    fn next(self: *Lexer) Token {
        self.skipWsAndComments();
        if (self.pos >= self.src.len) return .{ .kind = .eof, .text = "" };

        const start = self.pos;
        const ch = self.src[self.pos];

        switch (ch) {
            '(' => {
                self.pos += 1;
                return .{ .kind = .lparen, .text = self.src[start..self.pos] };
            },
            ')' => {
                self.pos += 1;
                return .{ .kind = .rparen, .text = self.src[start..self.pos] };
            },
            '[' => {
                // SQLite/MSSQL bracketed ident `[col]` vs PG array `[]` / `INTEGER[3]`
                if (self.pos + 1 < self.src.len and (std.ascii.isAlphabetic(self.src[self.pos + 1]) or self.src[self.pos + 1] == '_')) {
                    if (std.mem.indexOfScalarPos(u8, self.src, self.pos + 1, ']')) |end_idx| {
                        const inner = self.src[self.pos + 1 .. end_idx];
                        self.pos = end_idx + 1;
                        return .{ .kind = .quoted_ident, .text = inner };
                    }
                }
                self.pos += 1;
                return .{ .kind = .lbracket, .text = self.src[start..self.pos] };
            },
            ']' => {
                self.pos += 1;
                return .{ .kind = .rbracket, .text = self.src[start..self.pos] };
            },
            ',' => {
                self.pos += 1;
                return .{ .kind = .comma, .text = self.src[start..self.pos] };
            },
            ';' => {
                self.pos += 1;
                return .{ .kind = .semicolon, .text = self.src[start..self.pos] };
            },
            '.' => {
                self.pos += 1;
                return .{ .kind = .dot, .text = self.src[start..self.pos] };
            },
            '"', '`' => {
                const quote = ch;
                self.pos += 1;
                const inner_start = self.pos;
                while (self.pos < self.src.len) {
                    if (self.src[self.pos] == quote) {
                        if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == quote) {
                            self.pos += 2;
                            continue;
                        }
                        const inner = self.src[inner_start..self.pos];
                        self.pos += 1;
                        return .{ .kind = .quoted_ident, .text = inner };
                    }
                    self.pos += 1;
                }
                return .{ .kind = .quoted_ident, .text = self.src[inner_start..self.pos] };
            },
            '\'' => {
                self.pos += 1;
                const inner_start = self.pos;
                while (self.pos < self.src.len) {
                    if (self.src[self.pos] == '\'') {
                        if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '\'') {
                            self.pos += 2;
                            continue;
                        }
                        const inner = self.src[inner_start..self.pos];
                        self.pos += 1;
                        return .{ .kind = .string, .text = inner };
                    }
                    if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                        self.pos += 2;
                        continue;
                    }
                    self.pos += 1;
                }
                return .{ .kind = .string, .text = self.src[inner_start..self.pos] };
            },
            else => {},
        }

        if (std.ascii.isDigit(ch) or ((ch == '-' or ch == '+') and self.pos + 1 < self.src.len and std.ascii.isDigit(self.src[self.pos + 1]))) {
            self.pos += 1;
            while (self.pos < self.src.len and (std.ascii.isDigit(self.src[self.pos]) or self.src[self.pos] == '.')) {
                self.pos += 1;
            }
            return .{ .kind = .number, .text = self.src[start..self.pos] };
        }

        if (std.ascii.isAlphabetic(ch) or ch == '_') {
            self.pos += 1;
            while (self.pos < self.src.len and (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '_')) {
                self.pos += 1;
            }
            return .{ .kind = .word, .text = self.src[start..self.pos] };
        }

        self.pos += 1;
        return .{ .kind = .other, .text = self.src[start..self.pos] };
    }

    fn peek(self: *Lexer) Token {
        const saved = self.pos;
        const tok = self.next();
        self.pos = saved;
        return tok;
    }

    fn eatKeyword(self: *Lexer, kw: []const u8) bool {
        const saved = self.pos;
        const tok = self.next();
        if (tok.kind == .word and std.ascii.eqlIgnoreCase(tok.text, kw)) return true;
        self.pos = saved;
        return false;
    }

    fn readQualifiedName(self: *Lexer) ?[]const u8 {
        const first = self.next();
        if (first.kind != .word and first.kind != .quoted_ident) return null;
        var name = first.text;
        while (self.peek().kind == .dot) {
            _ = self.next(); // `.`
            const part = self.next();
            if (part.kind == .word or part.kind == .quoted_ident) {
                name = part.text; // drop schema prefix (`public.users` -> `users`)
            } else {
                break;
            }
        }
        return name;
    }

    fn skipToSemicolon(self: *Lexer) void {
        var depth: usize = 0;
        while (true) {
            const tok = self.next();
            switch (tok.kind) {
                .eof => return,
                .lparen => depth += 1,
                .rparen => if (depth > 0) {
                    depth -= 1;
                },
                .semicolon => if (depth == 0) return,
                else => {},
            }
        }
    }

    fn skipBalancedParens(self: *Lexer) void {
        var depth: usize = 1;
        while (depth > 0) {
            const tok = self.next();
            switch (tok.kind) {
                .eof => return,
                .lparen => depth += 1,
                .rparen => depth -= 1,
                else => {},
            }
        }
    }
};

fn unescapeIdentAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if ((raw[i] == '"' or raw[i] == '`') and i + 1 < raw.len and raw[i + 1] == raw[i]) {
            out.appendAssumeCapacity(raw[i]);
            i += 2;
        } else {
            out.appendAssumeCapacity(raw[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Parse SQL DDL statements into a `ParsedSchema` IR.
///
/// Uses two lexer passes over `sql_text`: pass 1 collects all `CREATE TABLE`
/// definitions, pass 2 attaches `CREATE [UNIQUE] INDEX` and `ALTER TABLE`
/// constraints (`PRIMARY KEY`, `UNIQUE`, `FOREIGN KEY`, including multi-clause
/// `pg_dump` statements). This makes multi-file and out-of-order DDL scripts
/// work without dropping indexes or constraints.
pub fn parseSqlDdl(allocator: std.mem.Allocator, sql_text: []const u8) !ParsedSchema {
    var schema = ParsedSchema{};
    errdefer schema.deinit(allocator);

    // Pass 1: CREATE TABLE
    {
        var lex = Lexer{ .src = sql_text };
        while (true) {
            const tok = lex.next();
            if (tok.kind == .eof) break;
            if (tok.kind == .semicolon) continue;

            if (tok.kind == .word and std.ascii.eqlIgnoreCase(tok.text, "CREATE")) {
                _ = lex.eatKeyword("TEMP") or lex.eatKeyword("TEMPORARY") or lex.eatKeyword("UNLOGGED");
                if (lex.eatKeyword("TABLE")) {
                    if (lex.eatKeyword("IF")) {
                        _ = lex.eatKeyword("NOT");
                        _ = lex.eatKeyword("EXISTS");
                    }
                    const table_name = lex.readQualifiedName() orelse {
                        lex.skipToSemicolon();
                        continue;
                    };
                    if (lex.peek().kind != .lparen) {
                        lex.skipToSemicolon();
                        continue;
                    }
                    _ = lex.next(); // `(`
                    var tbl = ParsedTable{ .name = try unescapeIdentAlloc(allocator, table_name) };
                    errdefer tbl.deinit(allocator);
                    try parseTableBody(allocator, &lex, &tbl);
                    lex.skipToSemicolon();
                    try schema.tables.append(allocator, tbl);
                    continue;
                }
            }
            lex.skipToSemicolon();
        }
    }

    // Pass 2: CREATE [UNIQUE] INDEX and ALTER TABLE ... ADD (PRIMARY KEY / UNIQUE / FOREIGN KEY)
    {
        var lex = Lexer{ .src = sql_text };
        while (true) {
            const tok = lex.next();
            if (tok.kind == .eof) break;
            if (tok.kind == .semicolon) continue;

            if (tok.kind == .word and std.ascii.eqlIgnoreCase(tok.text, "CREATE")) {
                _ = lex.eatKeyword("TEMP") or lex.eatKeyword("TEMPORARY") or lex.eatKeyword("UNLOGGED");
                const is_unique_idx = lex.eatKeyword("UNIQUE");

                if (lex.eatKeyword("INDEX")) {
                    _ = lex.eatKeyword("CONCURRENTLY");
                    if (lex.eatKeyword("IF")) {
                        _ = lex.eatKeyword("NOT");
                        _ = lex.eatKeyword("EXISTS");
                    }
                    const idx_name = lex.readQualifiedName() orelse {
                        lex.skipToSemicolon();
                        continue;
                    };
                    if (!lex.eatKeyword("ON")) {
                        lex.skipToSemicolon();
                        continue;
                    }
                    const table_name = lex.readQualifiedName() orelse {
                        lex.skipToSemicolon();
                        continue;
                    };
                    // Optional `USING <method>`
                    if (lex.eatKeyword("USING")) {
                        _ = lex.next();
                    }
                    if (lex.peek().kind != .lparen) {
                        lex.skipToSemicolon();
                        continue;
                    }
                    _ = lex.next(); // `(`
                    var idx = ParsedIndex{
                        .name = try unescapeIdentAlloc(allocator, idx_name),
                        .unique = is_unique_idx,
                    };
                    errdefer idx.deinit(allocator);
                    const plain_cols = try parseIdentList(allocator, &lex, &idx.columns);
                    lex.skipToSemicolon();

                    const unescaped_table = try unescapeIdentAlloc(allocator, table_name);
                    defer allocator.free(unescaped_table);

                    if (plain_cols and idx.columns.items.len > 0) {
                        if (schema.findTable(unescaped_table)) |tbl| {
                            if (idx.unique and idx.columns.items.len == 1) {
                                if (findCol(tbl, idx.columns.items[0])) |c| {
                                    if (!c.primary_key) c.unique = true;
                                    idx.deinit(allocator);
                                    continue;
                                }
                            }
                            try tbl.indexes.append(allocator, idx);
                        } else {
                            idx.deinit(allocator);
                        }
                    } else {
                        idx.deinit(allocator);
                    }
                    continue;
                }
            } else if (tok.kind == .word and std.ascii.eqlIgnoreCase(tok.text, "ALTER")) {
                if (lex.eatKeyword("TABLE")) {
                    _ = lex.eatKeyword("ONLY");
                    if (lex.eatKeyword("IF")) _ = lex.eatKeyword("EXISTS");
                    const table_name = lex.readQualifiedName() orelse {
                        lex.skipToSemicolon();
                        continue;
                    };
                    const unescaped_table = try unescapeIdentAlloc(allocator, table_name);
                    defer allocator.free(unescaped_table);

                    if (schema.findTable(unescaped_table)) |tbl| {
                        try parseAlterTableActions(allocator, &lex, tbl);
                    } else {
                        lex.skipToSemicolon();
                    }
                    continue;
                }
            }

            lex.skipToSemicolon();
        }
    }

    return schema;
}

fn parseAlterTableActions(allocator: std.mem.Allocator, lex: *Lexer, tbl: *ParsedTable) !void {
    while (true) {
        const p = lex.peek();
        if (p.kind == .eof) return;
        if (p.kind == .semicolon) {
            _ = lex.next();
            return;
        }
        if (p.kind == .comma) {
            _ = lex.next();
            continue;
        }

        if (lex.eatKeyword("ADD")) {
            var cname: ?[]const u8 = null;
            if (lex.eatKeyword("CONSTRAINT")) {
                const nt = lex.next();
                if (nt.kind == .word or nt.kind == .quoted_ident) cname = nt.text;
            }
            if (lex.eatKeyword("PRIMARY") and lex.eatKeyword("KEY")) {
                if (lex.peek().kind == .lparen) {
                    _ = lex.next();
                    var cols: std.ArrayListUnmanaged([]u8) = .empty;
                    defer {
                        for (cols.items) |s| allocator.free(s);
                        cols.deinit(allocator);
                    }
                    const plain = try parseIdentList(allocator, lex, &cols);
                    if (plain) {
                        for (cols.items) |col_name| {
                            if (findCol(tbl, col_name)) |c| {
                                c.primary_key = true;
                                c.nullable = false;
                            }
                        }
                    }
                }
            } else if (lex.eatKeyword("UNIQUE")) {
                _ = lex.eatKeyword("INDEX") or lex.eatKeyword("KEY");
                if (lex.peek().kind == .word or lex.peek().kind == .quoted_ident) {
                    cname = lex.next().text;
                }
                if (lex.peek().kind == .lparen) {
                    _ = lex.next();
                    var idx = ParsedIndex{
                        .name = if (cname) |n| try unescapeIdentAlloc(allocator, n) else null,
                        .unique = true,
                    };
                    errdefer idx.deinit(allocator);
                    const plain = try parseIdentList(allocator, lex, &idx.columns);
                    if (plain and idx.columns.items.len == 1) {
                        if (findCol(tbl, idx.columns.items[0])) |c| {
                            if (!c.primary_key) c.unique = true;
                            idx.deinit(allocator);
                        } else {
                            try tbl.indexes.append(allocator, idx);
                        }
                    } else if (plain and idx.columns.items.len > 0) {
                        try tbl.indexes.append(allocator, idx);
                    } else {
                        idx.deinit(allocator);
                    }
                }
            } else if (lex.eatKeyword("FOREIGN") and lex.eatKeyword("KEY")) {
                try parseForeignKeyTail(allocator, lex, tbl);
            }
        }

        // Skip remaining tokens of this ALTER action up to `,` or `;`.
        var depth: usize = 0;
        while (true) {
            const np = lex.peek();
            if (np.kind == .eof) return;
            if (depth == 0 and (np.kind == .comma or np.kind == .semicolon)) break;
            const skipped = lex.next();
            if (skipped.kind == .lparen) depth += 1 else if (skipped.kind == .rparen and depth > 0) depth -= 1;
        }
    }
}

fn findCol(tbl: *ParsedTable, name: []const u8) ?*ParsedColumn {
    for (tbl.columns.items) |*col| {
        if (std.ascii.eqlIgnoreCase(col.name, name)) return col;
    }
    return null;
}

/// Parse a parenthesized column list `(a, b DESC, c(10))`.
/// Returns `true` when every entry is a plain column identifier; returns
/// `false` if any entry is a functional or parenthesized expression such as
/// `(lower(email))` or `((a + b))`.
fn parseIdentList(allocator: std.mem.Allocator, lex: *Lexer, out: *std.ArrayListUnmanaged([]u8)) !bool {
    var all_plain = true;
    while (true) {
        const tok = lex.next();
        if (tok.kind == .eof or tok.kind == .rparen) return all_plain;
        if (tok.kind == .comma) continue;
        if (tok.kind == .word or tok.kind == .quoted_ident) {
            // Detect function call expression like `lower(email)` vs MySQL prefix `email(20)`.
            if (tok.kind == .word and lex.peek().kind == .lparen) {
                const saved = lex.pos;
                _ = lex.next(); // `(`
                const inner = lex.next();
                lex.pos = saved;
                if (inner.kind != .number) {
                    all_plain = false;
                    // Skip the rest of this expression until `,` or `)` at depth 0
                    while (true) {
                        const p = lex.peek();
                        if (p.kind == .eof or p.kind == .comma or p.kind == .rparen) break;
                        const skipped = lex.next();
                        if (skipped.kind == .lparen) lex.skipBalancedParens();
                    }
                    continue;
                }
            }
            const copy = try unescapeIdentAlloc(allocator, tok.text);
            {
                errdefer allocator.free(copy);
                try out.append(allocator, copy);
            }
            // Skip trailing direction/opclass/prefix length until `,` or `)`
            while (true) {
                const p = lex.peek();
                if (p.kind == .eof or p.kind == .comma or p.kind == .rparen) break;
                const skipped = lex.next();
                if (skipped.kind == .lparen) lex.skipBalancedParens();
            }
        } else if (tok.kind == .lparen) {
            all_plain = false;
            lex.skipBalancedParens();
        } else {
            all_plain = false;
        }
    }
}

fn parseForeignKeyTail(allocator: std.mem.Allocator, lex: *Lexer, tbl: *ParsedTable) !void {
    if (lex.peek().kind != .lparen) return;
    _ = lex.next(); // `(`
    var fk_cols: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (fk_cols.items) |s| allocator.free(s);
        fk_cols.deinit(allocator);
    }
    _ = try parseIdentList(allocator, lex, &fk_cols);
    if (!lex.eatKeyword("REFERENCES")) return;
    const ref_table = lex.readQualifiedName() orelse return;
    var ref_cols: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (ref_cols.items) |s| allocator.free(s);
        ref_cols.deinit(allocator);
    }
    if (lex.peek().kind == .lparen) {
        _ = lex.next();
        _ = try parseIdentList(allocator, lex, &ref_cols);
    }
    if (fk_cols.items.len > 0) {
        const col_copy = try allocator.dupe(u8, fk_cols.items[0]);
        errdefer allocator.free(col_copy);
        const rt_copy = try unescapeIdentAlloc(allocator, ref_table);
        errdefer allocator.free(rt_copy);
        const rc_copy = try allocator.dupe(u8, if (ref_cols.items.len > 0) ref_cols.items[0] else "id");
        errdefer allocator.free(rc_copy);
        try tbl.foreign_keys.append(allocator, .{
            .column = col_copy,
            .ref_table = rt_copy,
            .ref_column = rc_copy,
        });
    }
}

fn parseTableBody(allocator: std.mem.Allocator, lex: *Lexer, tbl: *ParsedTable) !void {
    while (true) {
        const p = lex.peek();
        if (p.kind == .eof or p.kind == .rparen) {
            if (p.kind == .rparen) _ = lex.next();
            return;
        }
        if (p.kind == .comma) {
            _ = lex.next();
            continue;
        }

        // Table-level constraints & MySQL inline indexes (disambiguated from
        // columns named `key`, `index`, `check`, `unique`, etc. via lookahead).
        if (looksLikeTableConstraint(lex)) {
            try parseTableConstraint(allocator, lex, tbl);
            skipToCommaOrClose(lex);
            continue;
        }

        // Column definition: `<name> <type> [constraints...]`
        const col_tok = lex.next();
        if (col_tok.kind != .word and col_tok.kind != .quoted_ident) {
            skipToCommaOrClose(lex);
            continue;
        }
        try parseColumnDef(allocator, lex, tbl, col_tok.text);
    }
}

fn looksLikeTableConstraint(lex: *Lexer) bool {
    const saved = lex.pos;
    defer lex.pos = saved;

    const first = lex.next();
    if (first.kind != .word) return false;

    if (std.ascii.eqlIgnoreCase(first.text, "CONSTRAINT")) {
        var next_t = lex.next();
        if (next_t.kind == .word or next_t.kind == .quoted_ident) {
            if (isPostConstraintKeyword(next_t.text)) return true;
            next_t = lex.next();
        }
        return next_t.kind == .word and isPostConstraintKeyword(next_t.text);
    }
    if (std.ascii.eqlIgnoreCase(first.text, "PRIMARY") or std.ascii.eqlIgnoreCase(first.text, "FOREIGN")) {
        const next_t = lex.next();
        return next_t.kind == .word and std.ascii.eqlIgnoreCase(next_t.text, "KEY");
    }
    if (std.ascii.eqlIgnoreCase(first.text, "CHECK")) {
        return lex.next().kind == .lparen;
    }
    if (std.ascii.eqlIgnoreCase(first.text, "UNIQUE")) {
        const next_t = lex.next();
        if (next_t.kind == .lparen) return true;
        if (next_t.kind == .word and (std.ascii.eqlIgnoreCase(next_t.text, "INDEX") or std.ascii.eqlIgnoreCase(next_t.text, "KEY"))) {
            return true;
        }
        if (next_t.kind == .word or next_t.kind == .quoted_ident) {
            return followsIndexTarget(lex);
        }
        return false;
    }
    if (std.ascii.eqlIgnoreCase(first.text, "FULLTEXT") or std.ascii.eqlIgnoreCase(first.text, "SPATIAL")) {
        _ = lex.eatKeyword("INDEX") or lex.eatKeyword("KEY");
        const next_t = lex.next();
        if (next_t.kind == .lparen) return true;
        if (next_t.kind == .word or next_t.kind == .quoted_ident) {
            return followsIndexTarget(lex);
        }
        return false;
    }
    if (std.ascii.eqlIgnoreCase(first.text, "INDEX") or std.ascii.eqlIgnoreCase(first.text, "KEY")) {
        const next_t = lex.next();
        if (next_t.kind == .lparen) return true;
        if (next_t.kind == .word or next_t.kind == .quoted_ident) {
            return followsIndexTarget(lex);
        }
        return false;
    }
    return false;
}

fn isPostConstraintKeyword(w: []const u8) bool {
    return std.ascii.eqlIgnoreCase(w, "PRIMARY") or
        std.ascii.eqlIgnoreCase(w, "UNIQUE") or
        std.ascii.eqlIgnoreCase(w, "FOREIGN") or
        std.ascii.eqlIgnoreCase(w, "CHECK") or
        std.ascii.eqlIgnoreCase(w, "EXCLUDE");
}

/// True when the tokens after an index name look like `(<col>, ...)` or
/// `USING <method> (...)`, and NOT a column type like `VARCHAR(64)`.
fn followsIndexTarget(lex: *Lexer) bool {
    const after = lex.next();
    if (after.kind == .word and std.ascii.eqlIgnoreCase(after.text, "USING")) return true;
    if (after.kind != .lparen) return false;
    const inner = lex.next();
    return inner.kind == .word or inner.kind == .quoted_ident;
}

fn skipToCommaOrClose(lex: *Lexer) void {
    var depth: usize = 0;
    while (true) {
        const p = lex.peek();
        if (p.kind == .eof) return;
        if (depth == 0 and (p.kind == .comma or p.kind == .rparen)) return;
        const tok = lex.next();
        if (tok.kind == .lparen) depth += 1 else if (tok.kind == .rparen and depth > 0) depth -= 1;
    }
}

fn parseTableConstraint(allocator: std.mem.Allocator, lex: *Lexer, tbl: *ParsedTable) !void {
    var cname: ?[]const u8 = null;
    if (lex.eatKeyword("CONSTRAINT")) {
        const nt = lex.next();
        if (nt.kind == .word or nt.kind == .quoted_ident) cname = nt.text;
    }

    if (lex.eatKeyword("PRIMARY") and lex.eatKeyword("KEY")) {
        if (lex.peek().kind == .lparen) {
            _ = lex.next();
            var cols: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (cols.items) |s| allocator.free(s);
                cols.deinit(allocator);
            }
            const plain = try parseIdentList(allocator, lex, &cols);
            if (plain) {
                for (cols.items) |col_name| {
                    if (findCol(tbl, col_name)) |c| {
                        c.primary_key = true;
                        c.nullable = false;
                    }
                }
            }
        }
        return;
    }

    if (lex.eatKeyword("UNIQUE")) {
        _ = lex.eatKeyword("INDEX") or lex.eatKeyword("KEY");
        if (lex.peek().kind == .word or lex.peek().kind == .quoted_ident) {
            cname = lex.next().text;
        }
        if (lex.peek().kind == .lparen) {
            _ = lex.next();
            var idx = ParsedIndex{
                .name = if (cname) |n| try unescapeIdentAlloc(allocator, n) else null,
                .unique = true,
            };
            errdefer idx.deinit(allocator);
            const plain = try parseIdentList(allocator, lex, &idx.columns);
            if (plain and idx.columns.items.len == 1) {
                if (findCol(tbl, idx.columns.items[0])) |c| {
                    c.unique = true;
                    idx.deinit(allocator);
                    return;
                }
            }
            if (plain and idx.columns.items.len > 0) {
                try tbl.indexes.append(allocator, idx);
            } else {
                idx.deinit(allocator);
            }
        }
        return;
    }

    if (lex.eatKeyword("FOREIGN") and lex.eatKeyword("KEY")) {
        try parseForeignKeyTail(allocator, lex, tbl);
        return;
    }

    if (lex.eatKeyword("INDEX") or lex.eatKeyword("KEY")) {
        if (lex.peek().kind == .word or lex.peek().kind == .quoted_ident) {
            cname = lex.next().text;
        }
        if (lex.peek().kind == .lparen) {
            _ = lex.next();
            var idx = ParsedIndex{
                .name = if (cname) |n| try unescapeIdentAlloc(allocator, n) else null,
                .unique = false,
            };
            errdefer idx.deinit(allocator);
            const plain = try parseIdentList(allocator, lex, &idx.columns);
            if (plain and idx.columns.items.len > 0) {
                try tbl.indexes.append(allocator, idx);
            } else {
                idx.deinit(allocator);
            }
        }
        return;
    }
}

fn isColumnConstraintWord(w: []const u8) bool {
    return std.ascii.eqlIgnoreCase(w, "NOT") or
        std.ascii.eqlIgnoreCase(w, "NULL") or
        std.ascii.eqlIgnoreCase(w, "PRIMARY") or
        std.ascii.eqlIgnoreCase(w, "UNIQUE") or
        std.ascii.eqlIgnoreCase(w, "DEFAULT") or
        std.ascii.eqlIgnoreCase(w, "REFERENCES") or
        std.ascii.eqlIgnoreCase(w, "CHECK") or
        std.ascii.eqlIgnoreCase(w, "CONSTRAINT") or
        std.ascii.eqlIgnoreCase(w, "AUTO_INCREMENT") or
        std.ascii.eqlIgnoreCase(w, "AUTOINCREMENT") or
        std.ascii.eqlIgnoreCase(w, "GENERATED") or
        std.ascii.eqlIgnoreCase(w, "COLLATE") or
        std.ascii.eqlIgnoreCase(w, "COMMENT") or
        std.ascii.eqlIgnoreCase(w, "ON");
}

fn parseColumnDef(allocator: std.mem.Allocator, lex: *Lexer, tbl: *ParsedTable, col_name: []const u8) !void {
    var type_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer type_buf.deinit(allocator);

    var enum_vals: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (enum_vals.items) |ev| allocator.free(ev);
        enum_vals.deinit(allocator);
    }

    // Collect type tokens until a column constraint keyword, `,`, or `)`.
    while (true) {
        const p = lex.peek();
        if (p.kind == .eof or p.kind == .comma or p.kind == .rparen) break;
        if (p.kind == .word and isColumnConstraintWord(p.text)) break;

        const tok = lex.next();
        if (tok.kind == .lparen) {
            // Capture parenthesized type arguments (`VARCHAR(64)`, `ENUM('a','b')`, `VECTOR(1536)`).
            const is_enum = std.ascii.eqlIgnoreCase(std.mem.trim(u8, type_buf.items, " "), "ENUM");
            try type_buf.append(allocator, '(');
            var depth: usize = 1;
            while (depth > 0) {
                const inner = lex.next();
                if (inner.kind == .eof) break;
                if (inner.kind == .lparen) {
                    depth += 1;
                    try type_buf.append(allocator, '(');
                } else if (inner.kind == .rparen) {
                    depth -= 1;
                    try type_buf.append(allocator, ')');
                } else if (inner.kind == .comma) {
                    try type_buf.appendSlice(allocator, ", ");
                } else if (inner.kind == .string) {
                    if (is_enum and depth == 1) {
                        const ev = try unescapeSqlStringAlloc(allocator, inner.text);
                        {
                            errdefer allocator.free(ev);
                            try enum_vals.append(allocator, ev);
                        }
                    }
                    try type_buf.append(allocator, '\'');
                    try type_buf.appendSlice(allocator, inner.text);
                    try type_buf.append(allocator, '\'');
                } else {
                    try type_buf.appendSlice(allocator, inner.text);
                }
            }
            continue;
        }
        if (tok.kind == .lbracket or tok.kind == .rbracket) {
            try type_buf.appendSlice(allocator, tok.text);
            continue;
        }
        if (tok.kind == .number and type_buf.items.len > 0 and type_buf.items[type_buf.items.len - 1] == '[') {
            try type_buf.appendSlice(allocator, tok.text);
            continue;
        }
        if (type_buf.items.len > 0) try type_buf.append(allocator, ' ');
        try type_buf.appendSlice(allocator, tok.text);
    }

    var col: ParsedColumn = blk: {
        const name_copy = try unescapeIdentAlloc(allocator, col_name);
        errdefer allocator.free(name_copy);
        const type_copy = try allocator.dupe(u8, if (type_buf.items.len > 0) type_buf.items else "TEXT");
        break :blk .{
            .name = name_copy,
            .raw_type = type_copy,
            .enum_values = enum_vals,
        };
    };
    // Ownership of `enum_vals` moved into `col`.
    enum_vals = .empty;
    errdefer col.deinit(allocator);

    try extractTypeMetadata(allocator, col.raw_type, &col);

    // Parse column constraints up to `,` or `)`
    while (true) {
        const p = lex.peek();
        if (p.kind == .eof or p.kind == .comma or p.kind == .rparen) break;

        if (lex.eatKeyword("NOT")) {
            if (lex.eatKeyword("NULL")) col.nullable = false;
            continue;
        }
        if (lex.eatKeyword("NULL")) {
            col.nullable = true;
            continue;
        }
        if (lex.eatKeyword("PRIMARY")) {
            if (lex.eatKeyword("KEY")) {
                col.primary_key = true;
                col.nullable = false;
            }
            continue;
        }
        if (lex.eatKeyword("UNIQUE")) {
            col.unique = true;
            continue;
        }
        if (lex.eatKeyword("AUTO_INCREMENT") or lex.eatKeyword("AUTOINCREMENT")) {
            col.auto_increment = true;
            continue;
        }
        if (lex.eatKeyword("DEFAULT")) {
            col.default.deinit(allocator);
            col.default = .none;
            col.default = try parseColumnDefaultFromLexer(allocator, lex);
            continue;
        }
        if (lex.eatKeyword("REFERENCES")) {
            const ref_table = lex.readQualifiedName() orelse continue;
            var ref_col: []const u8 = "id";
            if (lex.peek().kind == .lparen) {
                _ = lex.next();
                if (lex.peek().kind == .rparen) {
                    _ = lex.next();
                } else {
                    const rt = lex.next();
                    if (rt.kind == .word or rt.kind == .quoted_ident) ref_col = rt.text;
                    lex.skipBalancedParens();
                }
            }
            const col_copy = try allocator.dupe(u8, col.name);
            errdefer allocator.free(col_copy);
            const rt_copy = try unescapeIdentAlloc(allocator, ref_table);
            errdefer allocator.free(rt_copy);
            const rc_copy = try unescapeIdentAlloc(allocator, ref_col);
            errdefer allocator.free(rc_copy);
            try tbl.foreign_keys.append(allocator, .{
                .column = col_copy,
                .ref_table = rt_copy,
                .ref_column = rc_copy,
            });
            continue;
        }
        if (lex.eatKeyword("CHECK") or lex.eatKeyword("GENERATED")) {
            const next_t = lex.next();
            if (next_t.kind == .lparen) lex.skipBalancedParens();
            continue;
        }
        if (lex.eatKeyword("CONSTRAINT") or lex.eatKeyword("COLLATE") or lex.eatKeyword("COMMENT")) {
            _ = lex.next();
            continue;
        }
        // Skip anything else (e.g. `ON DELETE CASCADE`, `ON UPDATE CURRENT_TIMESTAMP`)
        const skipped = lex.next();
        if (skipped.kind == .lparen) lex.skipBalancedParens();
    }

    // SERIAL/BIGSERIAL/SMALLSERIAL imply NOT NULL & auto_increment.
    if (std.ascii.eqlIgnoreCase(col.raw_type, "SERIAL") or
        std.ascii.eqlIgnoreCase(col.raw_type, "BIGSERIAL") or
        std.ascii.eqlIgnoreCase(col.raw_type, "SMALLSERIAL"))
    {
        col.auto_increment = true;
        col.nullable = false;
    }

    if (findCol(tbl, col.name) != null) {
        col.deinit(allocator);
        return;
    }

    try tbl.columns.append(allocator, col);
}

fn unescapeSqlStringAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\'' and i + 1 < raw.len and raw[i + 1] == '\'') {
            out.appendAssumeCapacity('\'');
            i += 2;
        } else if (raw[i] == '\\' and i + 1 < raw.len) {
            const next_ch = raw[i + 1];
            const decoded: u8 = switch (next_ch) {
                '\'' => '\'',
                '\\' => '\\',
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => next_ch,
            };
            out.appendAssumeCapacity(decoded);
            i += 2;
        } else {
            out.appendAssumeCapacity(raw[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn parseColumnDefaultFromLexer(allocator: std.mem.Allocator, lex: *Lexer) !DefaultVal {
    const tok = lex.next();
    switch (tok.kind) {
        .string => {
            // Skip optional PG type cast (`'{}'::jsonb`)
            while (lex.peek().kind == .other and std.mem.eql(u8, lex.peek().text, ":")) {
                _ = lex.next();
                if (lex.peek().kind == .other and std.mem.eql(u8, lex.peek().text, ":")) _ = lex.next();
                _ = lex.next();
            }
            return .{ .string = try unescapeSqlStringAlloc(allocator, tok.text) };
        },
        .number => {
            return .{ .number = try allocator.dupe(u8, tok.text) };
        },
        .word => {
            if (std.ascii.eqlIgnoreCase(tok.text, "TRUE")) return .{ .bool = true };
            if (std.ascii.eqlIgnoreCase(tok.text, "FALSE")) return .{ .bool = false };
            if (std.ascii.eqlIgnoreCase(tok.text, "NULL")) return .none;
            // Function call expression like `NOW()`, `CURRENT_TIMESTAMP`, `gen_random_uuid()`
            var expr_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer expr_buf.deinit(allocator);
            try expr_buf.appendSlice(allocator, tok.text);
            if (lex.peek().kind == .lparen) {
                _ = lex.next();
                try expr_buf.appendSlice(allocator, "(...)");
                lex.skipBalancedParens();
            }
            return .{ .expr = try allocator.dupe(u8, expr_buf.items) };
        },
        .lparen => {
            lex.skipBalancedParens();
            return .{ .expr = try allocator.dupe(u8, "(...)") };
        },
        else => return .none,
    }
}

fn extractTypeMetadata(allocator: std.mem.Allocator, raw_type: []const u8, col: *ParsedColumn) !void {
    const lp = std.mem.indexOfScalar(u8, raw_type, '(') orelse return;
    const rp = std.mem.lastIndexOfScalar(u8, raw_type, ')') orelse return;
    if (rp <= lp) return;

    const base = std.mem.trim(u8, raw_type[0..lp], " ");
    const inside = std.mem.trim(u8, raw_type[lp + 1 .. rp], " ");

    if (std.ascii.eqlIgnoreCase(base, "VARCHAR") or
        std.ascii.eqlIgnoreCase(base, "CHARACTER VARYING") or
        std.ascii.eqlIgnoreCase(base, "NVARCHAR") or
        std.ascii.eqlIgnoreCase(base, "CHAR") or
        std.ascii.eqlIgnoreCase(base, "CHARACTER"))
    {
        if (std.fmt.parseInt(usize, inside, 10)) |n| {
            if (n > 0) col.max_length = n;
        } else |_| {}
    } else if (std.ascii.eqlIgnoreCase(base, "VECTOR")) {
        if (std.fmt.parseInt(usize, inside, 10)) |dims| {
            if (dims > 0) col.vector_dims = dims;
        } else |_| {}
    } else if (std.ascii.eqlIgnoreCase(base, "ENUM") and col.enum_values.items.len == 0) {
        // Live MySQL introspection reports `enum('a','b')` in data_type
        var it = std.mem.splitScalar(u8, inside, ',');
        while (it.next()) |part| {
            const p = std.mem.trim(u8, part, " '\"");
            if (p.len == 0) continue;
            const copy = try allocator.dupe(u8, p);
            {
                errdefer allocator.free(copy);
                try col.enum_values.append(allocator, copy);
            }
        }
    }
}

// ------------------------------------------------------------------
// SQL Type -> zent Field Kind Mapping & Zig Code Emitter
// ------------------------------------------------------------------

const MappedField = enum {
    bool_,
    int_,
    float_,
    decimal_,
    string_,
    text_,
    bytes_,
    time_,
    uuid_,
    json_,
    enum_,
    vector_,
    other_,
};

fn classifySqlType(col: *const ParsedColumn) MappedField {
    if (col.enum_values.items.len > 0) return .enum_;
    if (col.vector_dims != null) return .vector_;

    const raw = std.mem.trim(u8, col.raw_type, " ");
    // PostgreSQL array types (`integer[]`, `integer[3]`, `text[]`, `ARRAY`)
    if ((std.mem.indexOfScalar(u8, raw, '[') != null and std.mem.endsWith(u8, raw, "]")) or
        std.ascii.eqlIgnoreCase(raw, "ARRAY"))
    {
        return .other_;
    }

    // Base type name before `(`
    const head = if (std.mem.indexOfScalar(u8, raw, '(')) |lp|
        std.mem.trim(u8, raw[0..lp], " ")
    else
        raw;

    // MySQL `TINYINT(1)` is idiomatic BOOL
    if (std.ascii.eqlIgnoreCase(head, "TINYINT") and std.mem.indexOf(u8, raw, "(1)") != null) {
        return .bool_;
    }

    if (std.ascii.eqlIgnoreCase(head, "BOOL") or std.ascii.eqlIgnoreCase(head, "BOOLEAN")) return .bool_;

    if (std.ascii.eqlIgnoreCase(head, "INT") or
        std.ascii.eqlIgnoreCase(head, "INTEGER") or
        std.ascii.eqlIgnoreCase(head, "BIGINT") or
        std.ascii.eqlIgnoreCase(head, "SMALLINT") or
        std.ascii.eqlIgnoreCase(head, "TINYINT") or
        std.ascii.eqlIgnoreCase(head, "MEDIUMINT") or
        std.ascii.eqlIgnoreCase(head, "INT2") or
        std.ascii.eqlIgnoreCase(head, "INT4") or
        std.ascii.eqlIgnoreCase(head, "INT8") or
        std.ascii.eqlIgnoreCase(head, "SERIAL") or
        std.ascii.eqlIgnoreCase(head, "BIGSERIAL") or
        std.ascii.eqlIgnoreCase(head, "SMALLSERIAL") or
        std.ascii.startsWithIgnoreCase(head, "INT ") or
        std.ascii.startsWithIgnoreCase(head, "BIGINT ") or
        std.ascii.startsWithIgnoreCase(head, "SMALLINT ") or
        std.ascii.startsWithIgnoreCase(head, "TINYINT ") or
        std.ascii.startsWithIgnoreCase(head, "MEDIUMINT "))
    {
        return .int_;
    }

    if (std.ascii.eqlIgnoreCase(head, "FLOAT") or
        std.ascii.eqlIgnoreCase(head, "REAL") or
        std.ascii.eqlIgnoreCase(head, "DOUBLE") or
        std.ascii.eqlIgnoreCase(head, "DOUBLE PRECISION") or
        std.ascii.eqlIgnoreCase(head, "FLOAT4") or
        std.ascii.eqlIgnoreCase(head, "FLOAT8"))
    {
        return .float_;
    }

    if (std.ascii.eqlIgnoreCase(head, "DECIMAL") or
        std.ascii.eqlIgnoreCase(head, "NUMERIC") or
        std.ascii.eqlIgnoreCase(head, "MONEY"))
    {
        return .decimal_;
    }

    if (std.ascii.eqlIgnoreCase(head, "UUID")) return .uuid_;
    if (std.ascii.eqlIgnoreCase(head, "JSON") or std.ascii.eqlIgnoreCase(head, "JSONB")) return .json_;

    if (std.ascii.eqlIgnoreCase(head, "BYTEA") or
        std.ascii.eqlIgnoreCase(head, "BLOB") or
        std.ascii.eqlIgnoreCase(head, "TINYBLOB") or
        std.ascii.eqlIgnoreCase(head, "MEDIUMBLOB") or
        std.ascii.eqlIgnoreCase(head, "LONGBLOB") or
        std.ascii.eqlIgnoreCase(head, "BINARY") or
        std.ascii.eqlIgnoreCase(head, "VARBINARY"))
    {
        return .bytes_;
    }

    if (std.ascii.eqlIgnoreCase(head, "TIMESTAMP") or
        std.ascii.eqlIgnoreCase(head, "TIMESTAMPTZ") or
        std.ascii.startsWithIgnoreCase(head, "TIMESTAMP ") or
        std.ascii.eqlIgnoreCase(head, "DATETIME") or
        std.ascii.eqlIgnoreCase(head, "DATE") or
        std.ascii.eqlIgnoreCase(head, "TIME") or
        std.ascii.startsWithIgnoreCase(head, "TIME "))
    {
        return .time_;
    }

    if (std.ascii.eqlIgnoreCase(head, "TEXT") or
        std.ascii.eqlIgnoreCase(head, "TINYTEXT") or
        std.ascii.eqlIgnoreCase(head, "MEDIUMTEXT") or
        std.ascii.eqlIgnoreCase(head, "LONGTEXT") or
        std.ascii.eqlIgnoreCase(head, "CLOB"))
    {
        return .text_;
    }

    if (std.ascii.eqlIgnoreCase(head, "VARCHAR") or
        std.ascii.eqlIgnoreCase(head, "CHARACTER VARYING") or
        std.ascii.eqlIgnoreCase(head, "NVARCHAR") or
        std.ascii.eqlIgnoreCase(head, "CHAR") or
        std.ascii.eqlIgnoreCase(head, "CHARACTER"))
    {
        return .string_;
    }

    if (std.ascii.eqlIgnoreCase(head, "INET") or
        std.ascii.eqlIgnoreCase(head, "CIDR") or
        std.ascii.eqlIgnoreCase(head, "TSVECTOR") or
        std.ascii.eqlIgnoreCase(head, "CITEXT") or
        std.ascii.eqlIgnoreCase(head, "XML") or
        std.ascii.eqlIgnoreCase(head, "VECTOR"))
    {
        return .other_;
    }

    return .string_;
}

fn toPascalCaseAlloc(allocator: std.mem.Allocator, snake: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var cap_next = true;
    for (snake) |ch| {
        if (!std.ascii.isAlphanumeric(ch)) {
            cap_next = true;
            continue;
        }
        if (out.items.len == 0 and std.ascii.isDigit(ch)) {
            try out.append(allocator, 'T');
        }
        if (cap_next) {
            try out.append(allocator, std.ascii.toUpper(ch));
            cap_next = false;
        } else {
            try out.append(allocator, ch);
        }
    }
    if (out.items.len == 0) try out.appendSlice(allocator, "Entity");
    return out.toOwnedSlice(allocator);
}

fn isReservedTopLevelIdent(name: []const u8) bool {
    return std.mem.eql(u8, name, "zent") or
        std.mem.eql(u8, name, "field") or
        std.mem.eql(u8, name, "index") or
        std.mem.eql(u8, name, "Schema") or
        std.mem.eql(u8, name, "AllSchemas");
}

fn hasName(list: []const []u8, candidate: []const u8) bool {
    for (list) |existing| {
        if (std.mem.eql(u8, existing, candidate)) return true;
    }
    return false;
}

fn uniqueEntityNameAlloc(
    allocator: std.mem.Allocator,
    raw_table_name: []const u8,
    existing: []const []u8,
) ![]u8 {
    var base = try toPascalCaseAlloc(allocator, raw_table_name);
    if (isReservedTopLevelIdent(base)) {
        const old = base;
        defer allocator.free(old);
        base = try allocator.print("{s}Entity", .{old});
    }
    if (!hasName(existing, base)) return base;

    defer allocator.free(base);
    var suffix: usize = 2;
    while (true) : (suffix += 1) {
        const cand = try allocator.print("{s}_{d}", .{ base, suffix });
        if (!hasName(existing, cand) and !isReservedTopLevelIdent(cand)) return cand;
        allocator.free(cand);
    }
}

fn toSnakeCaseAlloc(allocator: std.mem.Allocator, pascal: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (pascal, 0..) |ch, i| {
        if (std.ascii.isUpper(ch)) {
            if (i > 0) try out.append(allocator, '_');
            try out.append(allocator, std.ascii.toLower(ch));
        } else {
            try out.append(allocator, ch);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn appendEscapedZigString(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => try buf.append(allocator, ch),
        }
    }
    try buf.append(allocator, '"');
}

fn indexIsValidForTable(tbl: *const ParsedTable, idx: *const ParsedIndex) bool {
    if (idx.columns.items.len == 0) return false;
    for (idx.columns.items) |cname| {
        var found = false;
        for (tbl.columns.items) |*col| {
            if (std.ascii.eqlIgnoreCase(col.name, cname)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

/// Render parsed tables as idiomatic, compile-ready Zig `zent` `Schema(...)` code.
pub fn emitZigSchemas(allocator: std.mem.Allocator, tables: []const ParsedTable, opts: Options) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var has_indexes = false;
    for (tables) |*t| {
        for (t.indexes.items) |*idx| {
            if (indexIsValidForTable(t, idx)) {
                has_indexes = true;
                break;
            }
        }
        if (has_indexes) break;
    }

    try out.appendSlice(allocator,
        \\// Generated by zent SQL -> Zig schema reverse generator.
        \\// Review field defaults, edges, and privacy policies before migrating.
        \\const zent = @import("zent");
        \\const field = zent.core.field;
        \\
    );
    if (has_indexes) {
        try out.appendSlice(allocator, "const index = zent.core.index;\n");
    }
    try out.appendSlice(allocator, "const Schema = zent.core.schema.Schema;\n");

    var entity_names: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (entity_names.items) |n| allocator.free(n);
        entity_names.deinit(allocator);
    }

    for (tables) |*tbl| {
        const entity_name = try uniqueEntityNameAlloc(allocator, tbl.name, entity_names.items);
        {
            errdefer allocator.free(entity_name);
            try entity_names.append(allocator, entity_name);
        }
        const default_table = try toSnakeCaseAlloc(allocator, entity_name);
        defer allocator.free(default_table);

        // Determine primary key column & soft_delete flag
        var pk_col: ?*const ParsedColumn = null;
        var pk_count: usize = 0;
        var has_soft_delete = false;
        for (tbl.columns.items) |*col| {
            if (col.primary_key) {
                pk_col = col;
                pk_count += 1;
            }
            const mapped = classifySqlType(col);
            if (std.ascii.eqlIgnoreCase(col.name, "deleted_at") and col.nullable and (mapped == .time_ or mapped == .int_)) {
                has_soft_delete = true;
            }
        }
        const custom_pk: ?[]const u8 = if (pk_count == 1 and pk_col != null and !std.mem.eql(u8, pk_col.?.name, "id"))
            pk_col.?.name
        else
            null;

        try out.append(allocator, '\n');
        for (tbl.foreign_keys.items) |fk| {
            const target_entity = try toPascalCaseAlloc(allocator, fk.ref_table);
            defer allocator.free(target_entity);
            const line = try allocator.print("// FK: {s} -> {s}({s})  [suggested edge to {s}]\n", .{
                fk.column,
                fk.ref_table,
                fk.ref_column,
                target_entity,
            });
            defer allocator.free(line);
            try out.appendSlice(allocator, line);
        }

        const header = try allocator.print("pub const {s} = Schema(\"{s}\", .{{\n", .{ entity_name, entity_name });
        defer allocator.free(header);
        try out.appendSlice(allocator, header);

        if (opts.always_emit_table_name or !std.mem.eql(u8, default_table, tbl.name)) {
            try out.appendSlice(allocator, "    .table_name = ");
            try appendEscapedZigString(&out, allocator, tbl.name);
            try out.appendSlice(allocator, ",\n");
        }
        if (custom_pk) |pk| {
            try out.appendSlice(allocator, "    .pk = ");
            try appendEscapedZigString(&out, allocator, pk);
            try out.appendSlice(allocator, ",\n");
        }
        if (has_soft_delete) {
            try out.appendSlice(allocator, "    .soft_delete = true,\n");
        }

        try out.appendSlice(allocator, "    .fields = &.{\n");
        for (tbl.columns.items) |*col| {
            const mapped = classifySqlType(col);
            // Default integer `id` PK is auto-injected by `zent.codegen.graph`.
            if (pk_count == 1 and col.primary_key and std.mem.eql(u8, col.name, "id") and mapped == .int_) {
                continue;
            }
            try out.appendSlice(allocator, "        ");
            try emitFieldExpr(&out, allocator, col, mapped);
            try out.appendSlice(allocator, ",\n");
        }
        try out.appendSlice(allocator, "    },\n");

        var valid_idx_count: usize = 0;
        for (tbl.indexes.items) |*idx| {
            if (indexIsValidForTable(tbl, idx)) valid_idx_count += 1;
        }
        if (valid_idx_count > 0) {
            try out.appendSlice(allocator, "    .indexes = &.{\n");
            for (tbl.indexes.items) |*idx| {
                if (!indexIsValidForTable(tbl, idx)) continue;
                try out.appendSlice(allocator, "        index.Fields(&.{ ");
                for (idx.columns.items, 0..) |cname, ci| {
                    if (ci > 0) try out.appendSlice(allocator, ", ");
                    try appendEscapedZigString(&out, allocator, cname);
                }
                try out.appendSlice(allocator, " })");
                if (idx.unique) try out.appendSlice(allocator, ".Unique()");
                try out.appendSlice(allocator, ",\n");
            }
            try out.appendSlice(allocator, "    },\n");
        }

        try out.appendSlice(allocator, "});\n");
    }

    if (entity_names.items.len > 0) {
        try out.appendSlice(allocator, "\npub const AllSchemas = .{ ");
        for (entity_names.items, 0..) |name, i| {
            if (i > 0) try out.appendSlice(allocator, ", ");
            try out.appendSlice(allocator, name);
        }
        try out.appendSlice(allocator, " };\n");
    }

    return out.toOwnedSlice(allocator);
}

fn emitFieldExpr(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    col: *const ParsedColumn,
    mapped: MappedField,
) !void {
    switch (mapped) {
        .bool_ => {
            try out.appendSlice(allocator, "field.Bool(");
            try appendEscapedZigString(out, allocator, col.name);
            try out.append(allocator, ')');
        },
        .int_ => {
            try out.appendSlice(allocator, "field.Int(");
            try appendEscapedZigString(out, allocator, col.name);
            try out.append(allocator, ')');
        },
        .float_ => {
            try out.appendSlice(allocator, "field.Float(");
            try appendEscapedZigString(out, allocator, col.name);
            try out.append(allocator, ')');
        },
        .decimal_ => {
            try out.appendSlice(allocator, "field.Decimal(");
            try appendEscapedZigString(out, allocator, col.name);
            try out.append(allocator, ')');
        },
        .string_ => {
            try out.appendSlice(allocator, "field.String(");
            try appendEscapedZigString(out, allocator, col.name);
            try out.append(allocator, ')');
            if (col.max_length) |n| {
                const vc = try allocator.print(".VarChar({d})", .{n});
                defer allocator.free(vc);
                try out.appendSlice(allocator, vc);
            }
        },
        .text_ => {
            try out.appendSlice(allocator, "field.Text(");
            try appendEscapedZigString(out, allocator, col.name);
            try out.append(allocator, ')');
        },
        .bytes_ => {
            try out.appendSlice(allocator, "field.Bytes(");
            try appendEscapedZigString(out, allocator, col.name);
            try out.append(allocator, ')');
        },
        .time_ => {
            try out.appendSlice(allocator, "field.Time(");
            try appendEscapedZigString(out, allocator, col.name);
            try out.append(allocator, ')');
        },
        .uuid_ => {
            try out.appendSlice(allocator, "field.UUID(");
            try appendEscapedZigString(out, allocator, col.name);
            try out.append(allocator, ')');
        },
        .json_ => {
            try out.appendSlice(allocator, "field.JSONValue(");
            try appendEscapedZigString(out, allocator, col.name);
            try out.append(allocator, ')');
        },
        .enum_ => {
            try out.appendSlice(allocator, "field.Enum(");
            try appendEscapedZigString(out, allocator, col.name);
            try out.appendSlice(allocator, ", &.{ ");
            for (col.enum_values.items, 0..) |ev, i| {
                if (i > 0) try out.appendSlice(allocator, ", ");
                try appendEscapedZigString(out, allocator, ev);
            }
            try out.appendSlice(allocator, " })");
        },
        .vector_ => {
            const dims = col.vector_dims orelse 1;
            try out.appendSlice(allocator, "field.Vector(");
            try appendEscapedZigString(out, allocator, col.name);
            const tail = try allocator.print(", {d})", .{dims});
            defer allocator.free(tail);
            try out.appendSlice(allocator, tail);
        },
        .other_ => {
            try out.appendSlice(allocator, "field.Other(");
            try appendEscapedZigString(out, allocator, col.name);
            try out.appendSlice(allocator, ", ");
            try appendEscapedZigString(out, allocator, col.raw_type);
            try out.append(allocator, ')');
        },
    }

    if (col.nullable and !col.primary_key) {
        try out.appendSlice(allocator, ".Optional()");
    }
    if (col.unique and !col.primary_key) {
        try out.appendSlice(allocator, ".Unique()");
    }

    // Emit type-compatible literal defaults only.
    switch (col.default) {
        .bool => |b| if (mapped == .bool_) {
            try out.appendSlice(allocator, if (b) ".Default(true)" else ".Default(false)");
        },
        .number => |raw_num| switch (mapped) {
            .int_ => {
                if (std.fmt.parseInt(i64, raw_num, 10)) |v| {
                    const d = try allocator.print(".Default(@as(i64, {d}))", .{v});
                    defer allocator.free(d);
                    try out.appendSlice(allocator, d);
                } else |_| {}
            },
            .bool_ => {
                if (std.fmt.parseInt(i64, raw_num, 10)) |v| {
                    try out.appendSlice(allocator, if (v != 0) ".Default(true)" else ".Default(false)");
                } else |_| {}
            },
            .float_ => {
                if (std.fmt.parseFloat(f64, raw_num)) |v| {
                    const d = try allocator.print(".Default(@as(f64, {d}))", .{v});
                    defer allocator.free(d);
                    try out.appendSlice(allocator, d);
                } else |_| {}
            },
            .decimal_ => {
                try out.appendSlice(allocator, ".Default(");
                try appendEscapedZigString(out, allocator, raw_num);
                try out.append(allocator, ')');
            },
            else => {},
        },
        .string => |s| switch (mapped) {
            .string_, .enum_, .decimal_ => {
                try out.appendSlice(allocator, ".Default(");
                try appendEscapedZigString(out, allocator, s);
                try out.append(allocator, ')');
            },
            else => {},
        },
        .expr, .none => {},
    }
}

// ------------------------------------------------------------------
// Unit tests
// ------------------------------------------------------------------

test "reverse: SQL DDL across SQLite, PostgreSQL, and MySQL emits valid zent schemas" {
    const allocator = std.testing.allocator;
    const sql_ddl =
        \\-- Multi-dialect e-commerce DDL
        \\CREATE TABLE IF NOT EXISTS "users" (
        \\    id BIGSERIAL PRIMARY KEY,
        \\    email VARCHAR(120) NOT NULL UNIQUE,
        \\    bio TEXT,
        \\    active BOOLEAN NOT NULL DEFAULT true,
        \\    balance NUMERIC(12, 2) NOT NULL DEFAULT '0.00',
        \\    meta JSONB,
        \\    embedding VECTOR(1536),
        \\    deleted_at TIMESTAMPTZ
        \\);
        \\
        \\CREATE TABLE `orders` (
        \\    order_id UUID PRIMARY KEY,
        \\    user_id BIGINT NOT NULL REFERENCES users(id),
        \\    status ENUM('pending', 'paid', 'shipped') NOT NULL DEFAULT 'pending',
        \\    total DOUBLE PRECISION NOT NULL DEFAULT 0.0,
        \\    payload BLOB,
        \\    tags TEXT[],
        \\    INDEX idx_orders_user_status (user_id, status)
        \\) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
        \\
        \\CREATE UNIQUE INDEX idx_users_email_active ON users (email, active);
    ;

    const zig_src = try generateFromSql(allocator, sql_ddl, .{});
    defer allocator.free(zig_src);

    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const Users = Schema(\"Users\", .{") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, ".soft_delete = true,") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.String(\"email\").VarChar(120).Unique(),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Text(\"bio\").Optional(),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Bool(\"active\").Default(true),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Decimal(\"balance\").Default(\"0.00\"),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.JSONValue(\"meta\").Optional(),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Vector(\"embedding\", 1536).Optional(),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "index.Fields(&.{ \"email\", \"active\" }).Unique(),") != null);

    // Orders table: custom UUID PK + ENUM + FK comment + inline MySQL index + PG array
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "// FK: user_id -> users(id)  [suggested edge to Users]") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, ".pk = \"order_id\",") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.UUID(\"order_id\"),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Enum(\"status\", &.{ \"pending\", \"paid\", \"shipped\" }).Default(\"pending\"),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Bytes(\"payload\").Optional(),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Other(\"tags\", \"TEXT[]\").Optional(),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "index.Fields(&.{ \"user_id\", \"status\" }),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const AllSchemas = .{ Users, Orders };") != null);
}

test "reverse: live SQLite database introspection generates matching zent schema" {
    const allocator = std.testing.allocator;
    const sqlite = @import("../sql/sqlite.zig");
    var drv = try sqlite.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec(
        \\CREATE TABLE products (
        \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\    sku VARCHAR(32) NOT NULL UNIQUE,
        \\    title TEXT NOT NULL,
        \\    price REAL NOT NULL DEFAULT 9.99,
        \\    raw BLOB
        \\)
    , &.{});
    _ = try drv.exec("CREATE INDEX idx_products_title ON products (title)", &.{});

    const zig_src = try generateFromDriver(allocator, drv.asDriver(), .{});
    defer allocator.free(zig_src);

    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const Products = Schema(\"Products\", .{") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.String(\"sku\").VarChar(32).Unique(),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Text(\"title\"),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Float(\"price\"),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Bytes(\"raw\").Optional(),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "index.Fields(&.{ \"title\" }),") != null);
}

test "reverse: generateFromSql leaks zero memory on any allocation failure" {
    const ddl =
        \\CREATE TABLE items (
        \\  id INTEGER PRIMARY KEY,
        \\  name VARCHAR(64) NOT NULL UNIQUE DEFAULT 'x',
        \\  parent_id INTEGER REFERENCES items(id)
        \\);
        \\CREATE INDEX idx_items_parent ON items (parent_id);
    ;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            const out = try generateFromSql(alloc, ddl, .{});
            alloc.free(out);
        }
    }.run, .{});
}

test "reverse: edge cases — keyword column names, escaped defaults, sized PG arrays, unquoted DECIMAL default, reserved/duplicate table names" {
    const allocator = std.testing.allocator;
    const ddl =
        \\CREATE TABLE "schema" (
        \\  id BIGINT PRIMARY KEY,
        \\  key VARCHAR(64) NOT NULL UNIQUE DEFAULT 'it''s',
        \\  index INTEGER NOT NULL DEFAULT 0,
        \\  check_note TEXT REFERENCES other(),
        \\  amount DECIMAL(12, 2) NOT NULL DEFAULT 0.00,
        \\  dims INTEGER[3]
        \\);
        \\CREATE TABLE "2025_events" (
        \\  id INTEGER PRIMARY KEY,
        \\  name TEXT NOT NULL
        \\);
        \\CREATE TABLE user_log (id INTEGER PRIMARY KEY, msg TEXT);
        \\CREATE TABLE "user-log" (id INTEGER PRIMARY KEY, msg TEXT);
    ;

    const zig_src = try generateFromSql(allocator, ddl, .{});
    defer allocator.free(zig_src);

    // Reserved top-level name `Schema` renamed to `SchemaEntity` with `.table_name = "schema"`
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const SchemaEntity = Schema(\"SchemaEntity\", .{") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, ".table_name = \"schema\",") != null);
    // Columns named `key` and `index` preserved (not eaten as MySQL table constraints!)
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.String(\"key\").VarChar(64).Unique().Default(\"it's\"),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Int(\"index\").Default(@as(i64, 0)),") != null);
    // Empty `REFERENCES other()` did not swallow remaining columns
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Text(\"check_note\").Optional(),") != null);
    // Unquoted DECIMAL numeric default keeps exact scale
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Decimal(\"amount\").Default(\"0.00\"),") != null);
    // PG sized array `INTEGER[3]` mapped to field.Other
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.Other(\"dims\", \"INTEGER[3]\").Optional(),") != null);
    // Leading-digit table prefixed with `T` and duplicate PascalCase names disambiguated
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const T2025Events = Schema(\"T2025Events\", .{") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, ".table_name = \"2025_events\",") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const UserLog = Schema(\"UserLog\", .{") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const UserLog_2 = Schema(\"UserLog_2\", .{") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const AllSchemas = .{ SchemaEntity, T2025Events, UserLog, UserLog_2 };") != null);
}

test "reverse: pg_dump ALTER TABLE PK/UNIQUE/multi-FK, out-of-order indexes, functional indexes, quoted escapes, and generateFromDriver OOM" {
    const allocator = std.testing.allocator;
    const ddl =
        \\-- Index declared BEFORE its table (e.g. multi-file CLI order)
        \\CREATE INDEX idx_invoices_customer_code ON public.invoices (customer_id, code);
        \\-- Functional index must be skipped rather than emitting `index.Fields(&.{ "lower" })`
        \\CREATE INDEX idx_invoices_lower_code ON public.invoices (lower(code));
        \\
        \\CREATE TABLE public.customers (
        \\    id BIGINT NOT NULL,
        \\    "my""code" VARCHAR(32) NOT NULL,
        \\    deleted_at BOOLEAN
        \\);
        \\CREATE TABLE public.invoices (
        \\    invoice_id UUID NOT NULL,
        \\    customer_id BIGINT NOT NULL,
        \\    payer_id BIGINT NOT NULL,
        \\    code VARCHAR(40) NOT NULL,
        \\    code VARCHAR(40) NOT NULL
        \\);
        \\ALTER TABLE ONLY public.customers
        \\    ADD CONSTRAINT customers_pkey PRIMARY KEY (id);
        \\ALTER TABLE ONLY public.invoices
        \\    ADD CONSTRAINT invoices_pkey PRIMARY KEY (invoice_id),
        \\    ADD CONSTRAINT invoices_code_key UNIQUE (code),
        \\    ADD CONSTRAINT invoices_customer_fkey FOREIGN KEY (customer_id) REFERENCES public.customers(id),
        \\    ADD CONSTRAINT invoices_payer_fkey FOREIGN KEY (payer_id) REFERENCES public.customers(id);
    ;

    const zig_src = try generateFromSql(allocator, ddl, .{});
    defer allocator.free(zig_src);

    // `pg_dump` ALTER TABLE PRIMARY KEY on `id` lets `id` auto-inject; non-time `deleted_at BOOLEAN` does NOT enable soft_delete.
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "pub const Customers = Schema(\"Customers\", .{") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, ".soft_delete = true") == null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.String(\"my\\\"code\").VarChar(32),") != null);
    // `pg_dump` ALTER TABLE custom PK, UNIQUE, multi-FK, and out-of-order index all attached cleanly.
    try std.testing.expect(std.mem.indexOf(u8, zig_src, ".pk = \"invoice_id\",") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "field.String(\"code\").VarChar(40).Unique(),") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "// FK: customer_id -> customers(id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "// FK: payer_id -> customers(id)") != null);
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "index.Fields(&.{ \"customer_id\", \"code\" }),") != null);
    // Functional index `lower(code)` was NOT emitted as a bogus column `"lower"`.
    try std.testing.expect(std.mem.indexOf(u8, zig_src, "\"lower\"") == null);
    // Duplicate column `code` emitted only once.
    const first_code = std.mem.indexOf(u8, zig_src, "field.String(\"code\")").?;
    try std.testing.expect(std.mem.indexOfPos(u8, zig_src, first_code + 1, "field.String(\"code\")") == null);

    // Live SQLite `generateFromDriver` OOM sweep: zero leaks on every allocation failure.
    const sqlite = @import("../sql/sqlite.zig");
    var drv = try sqlite.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    _ = try drv.exec("CREATE TABLE parents (id INTEGER PRIMARY KEY, name TEXT NOT NULL)", &.{});
    _ = try drv.exec("CREATE TABLE children (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES parents(id), tag VARCHAR(16) NOT NULL)", &.{});
    _ = try drv.exec("CREATE INDEX idx_children_tag ON children (parent_id, tag)", &.{});

    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(alloc: std.mem.Allocator, d: sql_driver.Driver) !void {
            const out = try generateFromDriver(alloc, d, .{});
            alloc.free(out);
        }
    }.run, .{drv.asDriver()});
}
