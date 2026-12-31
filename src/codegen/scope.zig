//! Read-contract fragments for **raw SQL**.
//!
//! The interceptor chain and the privacy policy only reach the fluent
//! builders: an injected predicate needs a `QueryView` sink, and the sinks are
//! per-builder. A caller holding a bare statement — `driver.query("SELECT …
//! FROM orders WHERE …", args)` — has no way to ask "what may this table
//! show?", so tenant scoping is silently skipped. That is not a hypothetical
//! hole: a multi-tenant consumer reported 56 cross-tenant reads spread over 15
//! files, all raw call sites.
//!
//! `forTable` closes it by rendering the *same* contract the fluent path uses
//! — `codegen.query.appendTargetScopePreds`, the single implementation of
//! soft-delete → privacy → interceptors — into a fragment the caller splices
//! into their statement:
//!
//! ```zig
//! var scope = try zent.scope.forClient(infos, "order", &client.order, .{ .alias = "o" });
//! defer scope.deinit();
//!
//! var buf = std.array_list.Managed(u8).init(allocator);
//! try buf.appendSlice("SELECT o.id FROM order o WHERE o.amount > ?");
//! try scope.write(buf.writer(testing.allocator), true);  // safe to call unconditionally
//! ```
//!
//! Two things it deliberately does not do. It cannot rewrite a statement for
//! you: only you know where the clause goes and what the aliases are, so the
//! fragment is append-only and `write` handles the `WHERE` / `AND` choice. And
//! it only knows the tables in the graph you pass — that is what makes
//! `forTable` a compile-time check instead of a runtime string lookup.

const std = @import("std");
const TypeInfo = @import("graph.zig").TypeInfo;
const sql = @import("../sql/builder.zig");
const sql_statement = @import("../sql/statement.zig");
const Dialect = @import("../base/dialect.zig").Dialect;
const privacy = @import("../privacy/policy.zig");
const intercept = @import("../runtime/intercept.zig");
const appendTargetScopePreds = @import("query.zig").appendTargetScopePreds;

pub const Error = error{ BuildFailed, PrivacyDenied, InterceptFailed, OutOfMemory, InvalidArgIndex };

/// Placeholder style for the fragment.
pub const Marker = enum {
    /// Follow the dialect: `$N` on PostgreSQL, `?` on SQLite/MySQL.
    dialect,
    /// Force `?` regardless of dialect, for a caller that renumbers the whole
    /// statement itself (a `?` placeholder carries no number, so nothing can
    /// collide). Identifiers are still quoted in the standard `"…"` style.
    question,
};

/// The operation enums are what the caller sees; re-exported so a call site
/// does not have to name the runtime module.
pub const Op = @import("../runtime/hook.zig").Op;

pub const Options = struct {
    /// The SQL alias the table carries in *your* statement (e.g. `o` for
    /// `FROM order o`). When set, every injected predicate is rendered
    /// qualified — `"o"."app_id" = ?` — because a bare column is rejected as
    /// ambiguous the moment your statement joins another table that owns the
    /// same column. Leave it null for a single-table statement.
    ///
    /// Aliases are quoted, so use the alias as the database will have folded
    /// it (lowercase unless you quoted it yourself).
    alias: ?[]const u8 = null,
    /// Include soft-deleted rows, as `WithTrashed` does for the fluent path.
    with_trashed: bool = false,
    /// What the privacy policy and the interceptors see. Use `.query` for
    /// SELECT, `.update`/`.delete` for the mutation you are about to run — the
    /// scope of a statement that writes is not the scope of one that reads.
    op: Op = .query,

    /// The placeholder number the fragment's **first** argument should get:
    /// `head_arg_count + 1` for a statement that already binds arguments
    /// (`1` when the head binds none, which is the default).
    ///
    /// PostgreSQL numbers its placeholders, so a fragment rendered from `$1`
    /// and spliced into `… WHERE amount > $1` produces two predicates sharing
    /// one parameter — the database accepts it and binds the tenant value to
    /// `amount`. Splicing only happens for a head that binds nothing, or with
    /// this offset. `?` dialects ignore it.
    ///
    /// Must be at least 1; `0` is `error.InvalidArgIndex` rather than a silent
    /// underflow.
    arg_index: usize = 1,

    /// Placeholder style; see `Marker`.
    marker: Marker = .dialect,
};

/// `forTable` by physical **table name** (`"order"`) or entity name
/// (`"Order"`); both resolve against `infos` at compile time.
///
/// Returns an owned fragment: `sql` is a parenthesised predicate list
/// (`("o"."deleted_at" IS NULL AND "o"."app_id" = ?)`), empty when this table
/// needs no scoping at all, and `args` are its bound values in SQL order.
/// Release with `deinit()`.
pub fn forTable(
    comptime infos: []const TypeInfo,
    comptime table_name: []const u8,
    allocator: std.mem.Allocator,
    dialect: Dialect,
    privacy_ctx: ?privacy.PrivacyContext,
    interceptors: ?*intercept.InterceptorChain,
    opts: Options,
) Error!sql.OwnedQuery {
    const info = comptime findTypeInfo(infos, table_name) orelse
        @compileError("zent.scope.forTable: no table or entity named '" ++ table_name ++ "' in this graph");

    var preds = std.ArrayListUnmanaged(sql.Predicate).empty;
    defer preds.deinit(allocator);
    try appendTargetScopePreds(info, &preds, allocator, privacy_ctx, interceptors, opts.with_trashed, opts.op);

    if (opts.arg_index == 0) return error.InvalidArgIndex;
    // Force `?` when asked: PostgreSQL uses `$N` so switch to SQLite's `?`
    // while keeping standard double-quote identifier quoting; MySQL already
    // uses `?` and must keep its own dialect for backticks and escaping.
    const render_dialect: Dialect = if (opts.marker == .question and dialect.kind() == .postgres)
        Dialect.sqlite
    else
        dialect;
    var b = try sql.Builder.initCapacity(allocator, 256, 8, render_dialect);
    b.arg_base = opts.arg_index - 1;
    defer b.deinit();
    if (preds.items.len > 0) {
        try b.writeByte('(');
        for (preds.items, 0..) |pred, i| {
            if (i > 0) try b.writeString(" AND ");
            // The same qualification the eager loader applies, from the same
            // helper, so the two cannot disagree about what a scoped
            // predicate looks like.
            sql.appendQualifiedPred(&b, pred, opts.alias) catch |err| return mapBuildError(err);
        }
        try b.writeByte(')');
    }
    var owned = b.takeQuery() catch |err| return mapBuildError(err);
    // Preserve the true caller dialect even when `.marker = .question`
    // rendered through SQLite's `?` placeholders on PostgreSQL, so `withClause`
    // applies the right lexical rules (e.g. MySQL `#`/`\'`, PG `E'`/nested `/*`)
    // even when `owned.sql` contains no quoted identifiers (such as `(1 = 0)`).
    owned.dialect = dialect;
    return owned;
}

/// Rendering a predicate can fail for reasons no caller can act on
/// differently (a placeholder buffer, a raw fragment's own error); collapse
/// them into `BuildFailed` the way the neighbour readers do, and keep
/// `OutOfMemory` distinct.
fn mapBuildError(err: anyerror) Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.BuildFailed;
}

/// `forTable` against an entity client, which already carries the allocator,
/// the driver (and therefore the dialect), the `privacy_ctx` and the
/// interceptor chain. This is the shape the fluent builders use internally, so
/// a raw statement scoped through it sees exactly what a builder would.
///
/// ```zig
/// var scope = try zent.scope.forClient(infos, "order", &client.order, .{});
/// ```
pub fn forClient(
    comptime infos: []const TypeInfo,
    comptime table_name: []const u8,
    client: anytype,
    opts: Options,
) Error!sql.OwnedQuery {
    return forTable(infos, table_name, client.allocator, client.driver.dialect(), client.privacy_ctx, client.interceptors, opts);
}

/// Write the fragment as a clause, given whether the statement already has a
/// `WHERE`. Emits `" WHERE (…)"`, `" AND (…)"` or nothing, so it is safe to
/// call unconditionally — forgetting to append the scope is the failure mode
/// this API exists to remove.
///
/// `writer` only needs a `writeAll([]const u8)` method (`std.Io.Writer`
/// qualifies; an `sql.Builder` does not, so render the fragment and splice it
/// into the statement you are already building).
///
/// ```zig
/// var out = std.array_list.Managed(u8).init(allocator);
/// try out.appendSlice("SELECT * FROM order o WHERE o.amount > ?");
/// try zent.scope.writeClause(scope, writerFor(&out), true);
/// ```
pub fn writeClause(fragment: sql.OwnedQuery, writer: anytype, has_where: bool) !void {
    if (fragment.sql.len == 0) return;
    try writer.writeAll(if (has_where) " AND " else " WHERE ");
    try writer.writeAll(fragment.sql);
}

/// `head` with the scope clause appended, as one owned statement ready to
/// hand to `driver.query(statement, args)`.
///
/// **Argument order.** The caller's own arguments come first, then
/// `fragment.args`; on PostgreSQL that is what `$N` resolves against, since
/// placeholders are read by number rather than by position. If the head binds
/// anything numbered, set `Options.arg_index` to `head_arg_count + 1` — a
/// fragment rendered from `$1` and appended to a head that already uses `$1`
/// makes both predicates share one parameter, and the database accepts it: the
/// tenant value is bound to whatever the head's first argument was. The head's
/// own numbering is the caller's to get right; this library does not rewrite SQL
/// text it did not write (a string literal may contain `$`).
///
/// On a `?` dialect there is nothing to number, so `arg_index` has no effect
/// there and the argument *order* is all that matters. The caller keeps writing
/// the part they know (tables, joins, their own predicates) and this decides
/// the `WHERE` / `AND` placement for them:
///
/// ```zig
/// var scope = try zent.scope.forClient(infos, "order", &client.order, .{});
/// defer scope.deinit();
/// const stmt = try zent.scope.withClause(scope, allocator, "SELECT o.id FROM order o WHERE o.amount > ?", true);
/// defer allocator.free(stmt);
/// var rows = try client.order.driver.query(stmt, scope.args);
/// ```
///
/// When the table contributes no scope at all the head is returned unchanged,
/// so this is safe to call unconditionally — forgetting to append the scope is
/// the failure mode this API exists to remove.
fn isSqlWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn matchDollarQuoteTag(sql_str: []const u8, start: usize) ?usize {
    if (start >= sql_str.len or sql_str[start] != '$') return null;
    if (start + 1 < sql_str.len and sql_str[start + 1] == '$') return start + 2;
    if (start + 1 >= sql_str.len) return null;
    const first = sql_str[start + 1];
    if (!(std.ascii.isAlphabetic(first) or first == '_')) return null;
    var j = start + 2;
    while (j < sql_str.len and (std.ascii.isAlphanumeric(sql_str[j]) or sql_str[j] == '_')) : (j += 1) {}
    if (j < sql_str.len and sql_str[j] == '$') return j + 1;
    return null;
}

fn isPgEscapeStringPrefix(sql_str: []const u8, quote_pos: usize) bool {
    if (quote_pos == 0) return false;
    const prev = sql_str[quote_pos - 1];
    if (prev != 'E' and prev != 'e') return false;
    if (quote_pos == 1) return true;
    return !isSqlWordChar(sql_str[quote_pos - 2]);
}

fn skipQuoted(sql_str: []const u8, start: usize, dialect: Dialect) usize {
    const quote = sql_str[start];
    const allow_backslash = quote == '\'' and
        (dialect.kind() == .mysql or (dialect.kind() == .postgres and isPgEscapeStringPrefix(sql_str, start)));
    var i = start + 1;
    while (i < sql_str.len) {
        const c = sql_str[i];
        i += 1;
        if (allow_backslash and c == '\\') {
            if (i < sql_str.len) i += 1;
            continue;
        }
        if (c == quote) {
            if (i < sql_str.len and sql_str[i] == quote) {
                i += 1;
            } else {
                return i;
            }
        }
    }
    return sql_str.len;
}

fn skipBlockComment(sql_str: []const u8, start: usize, nested: bool) usize {
    var i = start + 2;
    if (nested) {
        var depth: usize = 1;
        while (i + 1 < sql_str.len and depth > 0) {
            if (sql_str[i] == '/' and sql_str[i + 1] == '*') {
                depth += 1;
                i += 2;
            } else if (sql_str[i] == '*' and sql_str[i + 1] == '/') {
                depth -= 1;
                i += 2;
            } else {
                i += 1;
            }
        }
        return if (depth == 0) i else sql_str.len;
    }
    while (i + 1 < sql_str.len) : (i += 1) {
        if (sql_str[i] == '*' and sql_str[i + 1] == '/') {
            return i + 2;
        }
    }
    return sql_str.len;
}

fn isCompoundSetOp(word: []const u8) bool {
    return std.ascii.eqlIgnoreCase(word, "UNION") or
        std.ascii.eqlIgnoreCase(word, "INTERSECT") or
        std.ascii.eqlIgnoreCase(word, "EXCEPT");
}

fn isTrailingClauseKeyword(head: []const u8, word: []const u8, after_word: usize) bool {
    return ((std.ascii.eqlIgnoreCase(word, "GROUP") or std.ascii.eqlIgnoreCase(word, "ORDER")) and nextWordIs(head, after_word, "BY")) or
        std.ascii.eqlIgnoreCase(word, "HAVING") or
        std.ascii.eqlIgnoreCase(word, "WINDOW") or
        std.ascii.eqlIgnoreCase(word, "LIMIT") or
        std.ascii.eqlIgnoreCase(word, "OFFSET") or
        std.ascii.eqlIgnoreCase(word, "FOR") or
        std.ascii.eqlIgnoreCase(word, "FETCH") or
        std.ascii.eqlIgnoreCase(word, "RETURNING");
}

fn hasUnquotedQuestionMark(sql_str: []const u8, dialect: Dialect) bool {
    const is_mysql = dialect.kind() == .mysql;
    const is_postgres = dialect.kind() == .postgres;
    var i: usize = 0;
    while (i < sql_str.len) {
        const ch = sql_str[i];
        if (ch == '?') return true;
        if (ch == '\'' or ch == '"' or ch == '`') {
            i = skipQuoted(sql_str, i, dialect);
            continue;
        }
        if ((ch == '-' and i + 1 < sql_str.len and sql_str[i + 1] == '-') or (is_mysql and ch == '#')) {
            i += if (ch == '#') 1 else 2;
            while (i < sql_str.len and sql_str[i] != '\n') : (i += 1) {}
            if (i < sql_str.len) i += 1;
            continue;
        }
        if (ch == '/' and i + 1 < sql_str.len and sql_str[i + 1] == '*') {
            i = skipBlockComment(sql_str, i, is_postgres);
            continue;
        }
        if (ch == '$' and (i == 0 or !isSqlWordChar(sql_str[i - 1]))) {
            if (matchDollarQuoteTag(sql_str, i)) |tag_end| {
                const tag = sql_str[i..tag_end];
                i = if (std.mem.indexOfPos(u8, sql_str, tag_end, tag)) |close_pos|
                    close_pos + tag.len
                else
                    sql_str.len;
                continue;
            }
        }
        i += 1;
    }
    return false;
}

const WhereScan = struct {
    /// Byte offset right after the top-level `WHERE` keyword (including spaces).
    body_start: ?usize = null,
    /// Byte offset where the `WHERE` predicate ends (before GROUP/ORDER/LIMIT/etc. or EOF).
    body_end: usize = 0,
    /// Byte offset of the first top-level trailing clause (GROUP BY, HAVING,
    /// WINDOW, ORDER BY, LIMIT, OFFSET, FOR, FETCH, RETURNING, `;`), or `null`.
    first_trailing_clause: ?usize = null,
    /// True if a top-level `OR` appears inside `[body_start..body_end]`.
    has_top_level_or: bool = false,
    /// True if a top-level compound set operator (`UNION`, `INTERSECT`, `EXCEPT`) appears.
    has_compound_set_op: bool = false,
    /// True if the input ends inside an unterminated line comment (`--` or MySQL `#`).
    ends_in_line_comment: bool = false,
};

fn nextWordIs(head: []const u8, pos: usize, expected: []const u8) bool {
    var j = pos;
    while (j < head.len and (head[j] == ' ' or head[j] == '\t' or head[j] == '\r' or head[j] == '\n')) : (j += 1) {}
    const wstart = j;
    while (j < head.len and isSqlWordChar(head[j])) : (j += 1) {}
    return std.ascii.eqlIgnoreCase(head[wstart..j], expected);
}

fn scanWhereForClause(head: []const u8, dialect: Dialect) WhereScan {
    const is_mysql = dialect.kind() == .mysql;
    const is_postgres = dialect.kind() == .postgres;
    var out = WhereScan{ .body_end = head.len };
    var depth: usize = 0;
    var i: usize = 0;
    var in_where = false;
    var prev_non_ws: u8 = 0;

    while (i < head.len) {
        const ch = head[i];
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            i += 1;
            continue;
        }
        // Quoted strings / identifiers (`'...'`, `"..."`, `` `...` ``)
        if (ch == '\'' or ch == '"' or ch == '`') {
            i = skipQuoted(head, i, dialect);
            prev_non_ws = ch;
            continue;
        }
        // Line comment (`-- ...`, plus `# ...` on MySQL/MariaDB)
        if ((ch == '-' and i + 1 < head.len and head[i + 1] == '-') or (is_mysql and ch == '#')) {
            i += if (ch == '#') 1 else 2;
            while (i < head.len and head[i] != '\n') : (i += 1) {}
            if (i >= head.len) {
                out.ends_in_line_comment = true;
            } else {
                i += 1;
            }
            continue;
        }
        // Block comment (`/* ... */`; nested on PostgreSQL)
        if (ch == '/' and i + 1 < head.len and head[i + 1] == '*') {
            i = skipBlockComment(head, i, is_postgres);
            continue;
        }
        // PostgreSQL dollar-quoted string (`$$...$$` / `$tag$...$tag$`)
        if (ch == '$' and (i == 0 or !isSqlWordChar(head[i - 1]))) {
            if (matchDollarQuoteTag(head, i)) |tag_end| {
                const tag = head[i..tag_end];
                if (std.mem.indexOfPos(u8, head, tag_end, tag)) |close_pos| {
                    i = close_pos + tag.len;
                } else {
                    i = head.len;
                }
                prev_non_ws = '$';
                continue;
            }
        }
        if (ch == '(') {
            depth += 1;
            prev_non_ws = ch;
            i += 1;
            continue;
        }
        if (ch == ')') {
            if (depth > 0) depth -= 1;
            prev_non_ws = ch;
            i += 1;
            continue;
        }
        if (depth == 0 and isSqlWordChar(ch)) {
            const start = i;
            while (i < head.len and isSqlWordChar(head[i])) : (i += 1) {}
            const word = head[start..i];
            // Words immediately after `.` are qualified column/table names
            // (e.g. `o.group`, `o.limit`, `o.where`), never SQL clause keywords.
            if (prev_non_ws != '.') {
                if (isCompoundSetOp(word)) {
                    out.has_compound_set_op = true;
                    if (in_where) {
                        out.body_end = start;
                        in_where = false;
                    }
                } else if (std.ascii.eqlIgnoreCase(word, "WHERE")) {
                    var ws = i;
                    while (ws < head.len and (head[ws] == ' ' or head[ws] == '\t' or head[ws] == '\r' or head[ws] == '\n')) : (ws += 1) {}
                    out.body_start = ws;
                    out.body_end = head.len;
                    out.has_top_level_or = false;
                    in_where = true;
                } else if (isTrailingClauseKeyword(head, word, i)) {
                    if (out.first_trailing_clause == null) out.first_trailing_clause = start;
                    if (in_where) {
                        out.body_end = start;
                        in_where = false;
                    }
                } else if (in_where and std.ascii.eqlIgnoreCase(word, "OR")) {
                    out.has_top_level_or = true;
                }
            }
            prev_non_ws = head[i - 1];
            continue;
        }
        if (depth == 0 and ch == ';') {
            if (out.first_trailing_clause == null) out.first_trailing_clause = i;
            if (in_where) {
                out.body_end = i;
                in_where = false;
            }
        }
        prev_non_ws = ch;
        i += 1;
    }
    return out;
}

pub fn withClause(fragment: sql.OwnedQuery, allocator: std.mem.Allocator, head: []const u8, has_where: bool) ![]u8 {
    if (fragment.sql.len == 0) return allocator.dupe(u8, head);
    const dialect = fragment.dialect;
    const scan = scanWhereForClause(head, dialect);
    if (scan.has_compound_set_op) return error.CompoundQueryUnsupported;

    const uses_positional_qmark = fragment.args.len > 0 and
        (dialect.kind() != .postgres or hasUnquotedQuestionMark(fragment.sql, dialect));

    const nl: []const u8 = if (scan.ends_in_line_comment) "\n" else "";
    if (has_where) {
        if (scan.body_start) |body_start| {
            if (body_start < scan.body_end and (scan.has_top_level_or or scan.body_end < head.len)) {
                const suffix = head[scan.body_end..];
                if (uses_positional_qmark and hasUnquotedQuestionMark(suffix, dialect)) {
                    return error.PositionalArgReordered;
                }
                const prefix = head[0..body_start];
                const raw_body = std.mem.trimEnd(u8, head[body_start..scan.body_end], " \t\r\n");
                const body_nl: []const u8 = if (scanWhereForClause(raw_body, dialect).ends_in_line_comment) "\n" else "";
                const sep: []const u8 = if (suffix.len == 0 or suffix[0] == ';') "" else " ";
                if (scan.has_top_level_or) {
                    return allocator.print("{s}({s}{s}) AND {s}{s}{s}", .{ prefix, raw_body, body_nl, fragment.sql, sep, suffix });
                }
                return allocator.print("{s}{s}{s} AND {s}{s}{s}", .{ prefix, raw_body, body_nl, fragment.sql, sep, suffix });
            }
        }
    } else if (scan.first_trailing_clause) |split_pos| {
        const suffix = head[split_pos..];
        if (uses_positional_qmark and hasUnquotedQuestionMark(suffix, dialect)) {
            return error.PositionalArgReordered;
        }
        const prefix = std.mem.trimEnd(u8, head[0..split_pos], " \t\r\n");
        const prefix_nl: []const u8 = if (scanWhereForClause(prefix, dialect).ends_in_line_comment) "\n" else "";
        const sep: []const u8 = if (suffix.len == 0 or suffix[0] == ';') "" else " ";
        return allocator.print("{s}{s} WHERE {s}{s}{s}", .{ prefix, prefix_nl, fragment.sql, sep, suffix });
    }
    return allocator.print("{s}{s}{s}{s}", .{
        head,
        nl,
        if (has_where) " AND " else " WHERE ",
        fragment.sql,
    });
}

/// Owned result of `renderScoped`: final SQL text and merged argument list.
/// Free both with `deinit` using the allocator passed to `renderScoped`.
pub const ScopedQuery = struct {
    sql: []u8,
    args: []sql.Value,

    pub fn deinit(self: *ScopedQuery, allocator: std.mem.Allocator) void {
        allocator.free(self.sql);
        if (self.args.len > 0) allocator.free(self.args);
        self.* = undefined;
    }
};

/// Render a `?`-style head `template` (bound by `head_args`) and splice `scope`
/// into it **without `$n` collisions** — one call that never makes the caller
/// maintain `Options.arg_index` by hand.
///
/// Build `scope` with `forClient` / `forTable` using its normal options (leave
/// `arg_index` at its default `1`); this helper renders `template` with `?`
/// placeholders (`$1..$N` on PostgreSQL) and **rebases** the scope fragment's
/// `$n` placeholders by `head_args.len` on PostgreSQL before calling
/// `withClause`, then returns `args = head_args ++ scope.args`.
///
/// ```zig
/// var scope = try zent.scope.forClient(infos, "order", &client.order, .{ .alias = "o" });
/// defer scope.deinit();
/// var q = try zent.scope.renderScoped(scope, allocator,
///     "SELECT o.id FROM order o WHERE o.amount > ?", &.{.{ .int = 100 }}, true);
/// defer q.deinit(allocator);
/// ```
///
/// Write the head with `?`, not `$N`: `renderScoped` owns the numbering.
pub fn renderScoped(
    scope: sql.OwnedQuery,
    allocator: std.mem.Allocator,
    template: []const u8,
    head_args: []const sql.Value,
    has_where: bool,
) !ScopedQuery {
    var head = try sql_statement.render(scope.dialect, allocator, template, head_args);
    defer head.deinit(allocator);

    // Rebase the scope's `$n` placeholders past the head's arguments using the
    // same lexer the CTE rebasing uses (quotes/comments/identifiers skipped).
    var b = try sql.Builder.initCapacity(allocator, scope.sql.len + 16, 0, scope.dialect);
    defer b.deinit();
    try sql.appendRebasedSql(&b, scope.sql, head_args.len);

    // `withClause` only reads `fragment.sql`; `b` stays alive until it returns.
    const fragment: sql.OwnedQuery = .{
        .sql = @constCast(b.query().sql),
        .args = scope.args,
        .allocator = scope.allocator,
        .dialect = scope.dialect,
    };
    const stmt = try withClause(fragment, allocator, head.sql, has_where);
    errdefer allocator.free(stmt);
    const merged = try copyScopeArgs(allocator, head_args, scope.args);
    return .{ .sql = stmt, .args = merged };
}

fn copyScopeArgs(allocator: std.mem.Allocator, head_args: []const sql.Value, scope_args: []const sql.Value) ![]sql.Value {
    const merged = try allocator.alloc(sql.Value, head_args.len + scope_args.len);
    @memcpy(merged[0..head_args.len], head_args);
    @memcpy(merged[head_args.len..], scope_args);
    return merged;
}

/// True when this table contributed no scope at all — no soft-delete column,
/// no policy, no interceptor predicate. Callers that build SQL conditionally
/// can branch on it; `writeClause` already handles the case.
pub fn isEmpty(fragment: sql.OwnedQuery) bool {
    return fragment.sql.len == 0;
}

/// Opt-in scope for a table joined **inside** `Query.Modify`: appends the
/// same soft-delete → privacy → interceptor contract onto `selector` via
/// `whereQualified`, so a Modify-added JOIN does not silently widen past
/// the neighbour's read contract.
///
/// Default Modify behaviour stays unscoped (same as ent); call this when
/// the joined table is in `infos`. Prefer `joinEdge` when the edge is
/// admissible — it scopes automatically. `arg_index` / `marker` are unused
/// here (the Selector owns dialect rendering).
///
/// ```zig
/// _ = q.Modify(&client.order, struct {
///     fn modify(ctx: ?*anyopaque, s: *sql.Selector) anyerror!void {
///         const order = @as(*OrderClient, @ptrCast(@alignCast(ctx.?)));
///         _ = try s.join(.{ .kind = .left, .table = .{ .name = "order", .alias = "o" }, .on_columns = .{…} });
///         try zent.scope.appendForClient(infos, "order", order, s, .{ .alias = "o" });
///         _ = try s.setColumns(&.{…});
///         _ = try s.groupBy(&.{"customer.id"});
///     }
/// }.modify);
/// ```
pub fn appendToSelector(
    comptime infos: []const TypeInfo,
    comptime table_name: []const u8,
    selector: *sql.Selector,
    allocator: std.mem.Allocator,
    privacy_ctx: ?privacy.PrivacyContext,
    interceptors: ?*intercept.InterceptorChain,
    opts: Options,
) Error!void {
    const info = comptime findTypeInfo(infos, table_name) orelse
        @compileError("zent.scope.appendToSelector: no table or entity named '" ++ table_name ++ "' in this graph");

    var preds = std.ArrayListUnmanaged(sql.Predicate).empty;
    defer preds.deinit(allocator);
    try appendTargetScopePreds(info, &preds, allocator, privacy_ctx, interceptors, opts.with_trashed, opts.op);

    for (preds.items) |pred| {
        _ = selector.whereQualified(pred, opts.alias) catch |err| return mapBuildError(err);
    }
}

/// `appendToSelector` against an entity client (allocator / privacy /
/// interceptors already on it). Intended for Modify callbacks that receive
/// the client through `ctx`.
pub fn appendForClient(
    comptime infos: []const TypeInfo,
    comptime table_name: []const u8,
    client: anytype,
    selector: *sql.Selector,
    opts: Options,
) Error!void {
    return appendToSelector(
        infos,
        table_name,
        selector,
        client.allocator,
        client.privacy_ctx,
        client.interceptors,
        opts,
    );
}

/// Opt-in scope for a table joined inside `Update.Modify`: appends the same
/// soft-delete → privacy → interceptor contract onto `builder` via
/// `whereQualified`. Prefer `.{ .alias = "…", .op = .update }` so privacy /
/// interceptors see a write. `arg_index` / `marker` are unused (the
/// UpdateBuilder owns dialect rendering).
///
/// ```zig
/// _ = u.Modify(&client.customer, struct {
///     fn modify(ctx: ?*anyopaque, b: *sql.UpdateBuilder) anyerror!void {
///         const customer = @as(*CustomerClient, @ptrCast(@alignCast(ctx.?)));
///         _ = b.as("o");
///         _ = try b.join(.{ … });
///         try zent.scope.appendUpdateForClient(infos, "customer", customer, b, .{ .alias = "c", .op = .update });
///         _ = try b.set("o.status", .{ .string = "done" });
///     }
/// }.modify);
/// ```
pub fn appendToUpdate(
    comptime infos: []const TypeInfo,
    comptime table_name: []const u8,
    builder: *sql.UpdateBuilder,
    allocator: std.mem.Allocator,
    privacy_ctx: ?privacy.PrivacyContext,
    interceptors: ?*intercept.InterceptorChain,
    opts: Options,
) Error!void {
    const info = comptime findTypeInfo(infos, table_name) orelse
        @compileError("zent.scope.appendToUpdate: no table or entity named '" ++ table_name ++ "' in this graph");

    var preds = std.ArrayListUnmanaged(sql.Predicate).empty;
    defer preds.deinit(allocator);
    try appendTargetScopePreds(info, &preds, allocator, privacy_ctx, interceptors, opts.with_trashed, opts.op);

    for (preds.items) |pred| {
        _ = builder.whereQualified(pred, opts.alias) catch |err| return mapBuildError(err);
    }
}

/// `appendToUpdate` against an entity client. Intended for `Update.Modify`
/// callbacks that receive the client through `ctx`.
pub fn appendUpdateForClient(
    comptime infos: []const TypeInfo,
    comptime table_name: []const u8,
    client: anytype,
    builder: *sql.UpdateBuilder,
    opts: Options,
) Error!void {
    return appendToUpdate(
        infos,
        table_name,
        builder,
        client.allocator,
        client.privacy_ctx,
        client.interceptors,
        opts,
    );
}

fn findTypeInfo(comptime infos: []const TypeInfo, comptime name: []const u8) ?TypeInfo {
    for (infos) |ti| {
        if (std.mem.eql(u8, ti.table_name, name)) return ti;
    }
    for (infos) |ti| {
        if (std.mem.eql(u8, ti.name, name)) return ti;
    }
    return null;
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

const testing = std.testing;

/// Minimal `writeAll` sink: that single method is the whole contract of
/// `writeClause`, so the test does not depend on the std writer plumbing.
const TestWriter = struct {
    list: *std.array_list.Managed(u8),

    fn writeAll(self: *TestWriter, bytes: []const u8) !void {
        try self.list.appendSlice(bytes);
    }
};

const field = @import("../core/field.zig");
const mixin = @import("../core/mixin.zig");
const schema = @import("../core/schema.zig").Schema;
const buildGraph = @import("graph.zig").buildGraph;

test "scope.forTable renders the tenant and soft-delete contract" {
    const Order = schema("ScopeOrder", .{
        .fields = &.{ field.Int("app_id"), field.String("code") },
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;

    var chain = intercept.InterceptorChain.init(testing.allocator);
    defer chain.deinit();
    try chain.use(.{ .intercept = struct {
        fn f(_: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
            try view.whereEq("app_id", .{ .int = 7 });
        }
    }.f });

    // Unaliased: bare columns, one placeholder each, in contract order.
    {
        var fragment = try forTable(infos, "scope_order", testing.allocator, Dialect.sqlite, null, &chain, .{});
        defer fragment.deinit();
        try testing.expectEqualStrings("(\"deleted_at\" IS NULL AND \"app_id\" = ?)", fragment.sql);
        try testing.expectEqual(@as(usize, 1), fragment.args.len);
        try testing.expectEqual(@as(i64, 7), fragment.args[0].int);
        try testing.expect(!isEmpty(fragment));
    }

    // Aliased: every injected predicate is qualified, which is what keeps a
    // JOIN with a second `app_id` from failing at prepare time.
    {
        var fragment = try forTable(infos, "scope_order", testing.allocator, .{ .name = "mysql" }, null, &chain, .{ .alias = "o" });
        defer fragment.deinit();
        try testing.expectEqualStrings("(`o`.`deleted_at` IS NULL AND `o`.`app_id` = ?)", fragment.sql);
    }

    // The entity name resolves as well as the table name.
    {
        var fragment = try forTable(infos, "ScopeOrder", testing.allocator, Dialect.sqlite, null, &chain, .{});
        defer fragment.deinit();
        try testing.expectEqualStrings("(\"deleted_at\" IS NULL AND \"app_id\" = ?)", fragment.sql);
    }

    // `WithTrashed` drops the soft-delete half, like the fluent path.
    {
        var fragment = try forTable(infos, "scope_order", testing.allocator, Dialect.sqlite, null, &chain, .{ .with_trashed = true });
        defer fragment.deinit();
        try testing.expectEqualStrings("(\"app_id\" = ?)", fragment.sql);
    }

    // `arg_index` shifts the numbering: a fragment spliced into a statement that
    // already bound one argument must start at `$2`, or the two predicates share
    // `$1` and the database binds the tenant value to the caller's argument.
    {
        var fragment = try forTable(infos, "scope_order", testing.allocator, .{ .name = "postgres" }, null, &chain, .{ .alias = "o", .arg_index = 2 });
        defer fragment.deinit();
        try testing.expectEqualStrings("(\"o\".\"deleted_at\" IS NULL AND \"o\".\"app_id\" = $2)", fragment.sql);

        // The shift moves the whole fragment, and the bound args stay in SQL
        // order, so the caller appends `scope.args` after its own.
        var shifted = try forTable(infos, "scope_order", testing.allocator, .{ .name = "postgres" }, null, &chain, .{ .arg_index = 4 });
        defer shifted.deinit();
        try testing.expectEqualStrings("(\"deleted_at\" IS NULL AND \"app_id\" = $4)", shifted.sql);
        try testing.expectEqual(@as(usize, 1), shifted.args.len);
    }

    // `0` is not a placeholder number: rejected rather than underflowing into a
    // silently wrong statement.
    try testing.expectError(
        error.InvalidArgIndex,
        forTable(infos, "scope_order", testing.allocator, .{ .name = "postgres" }, null, &chain, .{ .arg_index = 0 }),
    );

    // `.marker = .question` forces `?` whatever the dialect, for a caller that
    // renumbers the whole statement itself.
    {
        var fragment = try forTable(infos, "scope_order", testing.allocator, .{ .name = "postgres" }, null, &chain, .{ .alias = "o", .marker = .question });
        defer fragment.deinit();
        try testing.expectEqualStrings("(\"o\".\"deleted_at\" IS NULL AND \"o\".\"app_id\" = ?)", fragment.sql);
    }

    // `arg_index` is a no-op on a `?` dialect, where placeholders carry no
    // number at all.
    {
        var fragment = try forTable(infos, "scope_order", testing.allocator, Dialect.sqlite, null, &chain, .{ .arg_index = 7 });
        defer fragment.deinit();
        try testing.expectEqualStrings("(\"deleted_at\" IS NULL AND \"app_id\" = ?)", fragment.sql);
    }

    // PostgreSQL placeholders follow the dialect, so the fragment is
    // interchangeable with the ones the builders emit.
    {
        var fragment = try forTable(infos, "scope_order", testing.allocator, .{ .name = "postgres" }, null, &chain, .{ .alias = "o" });
        defer fragment.deinit();
        try testing.expectEqualStrings("(\"o\".\"deleted_at\" IS NULL AND \"o\".\"app_id\" = $1)", fragment.sql);
    }

    // No chain, no policy, not soft-deletable in this configuration: an empty
    // fragment, and `writeClause` then writes nothing at all.
    {
        var fragment = try forTable(infos, "scope_order", testing.allocator, Dialect.sqlite, null, null, .{ .with_trashed = true });
        defer fragment.deinit();
        try testing.expectEqualStrings("", fragment.sql);
        try testing.expect(isEmpty(fragment));

        var buf = std.array_list.Managed(u8).init(testing.allocator);
        defer buf.deinit();
        var w = TestWriter{ .list = &buf };
        try buf.appendSlice("SELECT * FROM scope_order");
        try writeClause(fragment, &w, false);
        try testing.expectEqualStrings("SELECT * FROM scope_order", buf.items);
    }

    // `writeClause` works with any sink that has `writeAll([]const u8)` — the
    // doc claims `std.Io.Writer` qualifies, so exercise a real one instead of
    // only the test double.
    {
        var frag = try forTable(infos, "scope_order", testing.allocator, Dialect.sqlite, null, &chain, .{});
        defer frag.deinit();

        var buf: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try writeClause(frag, &w, false);
        try testing.expectEqualStrings(
            " WHERE (\"deleted_at\" IS NULL AND \"app_id\" = ?)",
            w.buffered(),
        );
    }

    // `writeClause` picks WHERE or AND, so the call site does not have to.
    {
        var fragment = try forTable(infos, "scope_order", testing.allocator, Dialect.sqlite, null, &chain, .{});
        defer fragment.deinit();

        var buf = std.array_list.Managed(u8).init(testing.allocator);
        defer buf.deinit();
        var w = TestWriter{ .list = &buf };
        try buf.appendSlice("SELECT * FROM scope_order");
        try writeClause(fragment, &w, false);
        try testing.expectEqualStrings(
            "SELECT * FROM scope_order WHERE (\"deleted_at\" IS NULL AND \"app_id\" = ?)",
            buf.items,
        );

        var buf2 = std.array_list.Managed(u8).init(testing.allocator);
        defer buf2.deinit();
        var w2 = TestWriter{ .list = &buf2 };
        try buf2.appendSlice("SELECT * FROM scope_order WHERE code = ?");
        try writeClause(fragment, &w2, true);
        try testing.expectEqualStrings(
            "SELECT * FROM scope_order WHERE code = ? AND (\"deleted_at\" IS NULL AND \"app_id\" = ?)",
            buf2.items,
        );
    }
}

test "scope.forTable is fail-closed for a policy-bearing table" {
    const Secret = schema("ScopeSecret", .{
        .fields = &.{field.Int("owner_id")},
        .policy = privacy.Policy{ .rules = &.{ privacy.Allow, privacy.Deny } },
    });
    const graph = comptime buildGraph(&.{Secret});
    const infos = graph.types;

    // No privacy context: deny, exactly as the fluent path does, rather than
    // returning an unscoped fragment.
    try testing.expectError(
        error.PrivacyDenied,
        forTable(infos, "scope_secret", testing.allocator, Dialect.sqlite, null, null, .{}),
    );

    // With a context the policy decides; here it denies the operation
    // outright, which must not degrade into "no fragment".
    try testing.expectError(
        error.PrivacyDenied,
        forTable(infos, "scope_secret", testing.allocator, Dialect.sqlite, privacy.PrivacyContext{ .user_id = 1 }, null, .{}),
    );
}

test "scope.forTable passes a policy filter through" {
    const Doc = schema("ScopeDoc", .{
        .fields = &.{field.Int("owner_id")},
        .policy = privacy.Policy{ .rules = &.{ privacy.Allow, privacy.Filter(docFilter) } },
    });
    const graph = comptime buildGraph(&.{Doc});
    const infos = graph.types;

    var fragment = try forTable(
        infos,
        "scope_doc",
        testing.allocator,
        Dialect.sqlite,
        privacy.PrivacyContext{ .user_id = 42 },
        null,
        .{ .alias = "d" },
    );
    defer fragment.deinit();
    try testing.expectEqualStrings("(\"d\".\"owner_id\" = ?)", fragment.sql);
    try testing.expectEqual(@as(i64, 42), fragment.args[0].int);
}

/// `privacy.Filter` hands back an opaque pointer that must stay valid for the
/// duration of the eval, so the predicate lives at file scope.
var filter_pred: sql.Predicate = undefined;

fn docFilter(ctx: privacy.PrivacyContext) ?*const anyopaque {
    const owner = ctx.user_id orelse return null;
    filter_pred = sql.EQ("owner_id", .{ .int = @intCast(owner) });
    return @ptrCast(&filter_pred);
}

test "scope.appendToSelector qualifies soft-delete and interceptor onto a Selector" {
    const Order = schema("ScopeSelOrder", .{
        .fields = &.{ field.Int("app_id"), field.String("code") },
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;

    var chain = intercept.InterceptorChain.init(testing.allocator);
    defer chain.deinit();
    try chain.use(.{ .intercept = struct {
        fn f(_: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
            try view.whereEq("app_id", .{ .int = 9 });
        }
    }.f });

    var selector = try sql.Select(testing.allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id", .raw = false }});
    defer selector.deinit();
    _ = selector.from(sql.Table("scope_sel_order"));
    try appendToSelector(infos, "scope_sel_order", &selector, testing.allocator, null, &chain, .{ .alias = "o" });

    try testing.expectEqual(@as(usize, 0), selector.predicates.items.len);
    try testing.expectEqual(@as(usize, 2), selector.qualified_preds.items.len);

    var owned = try selector.takeQuery();
    defer owned.deinit();
    try testing.expect(std.mem.indexOf(u8, owned.sql, "\"o\".\"deleted_at\" IS NULL") != null);
    try testing.expect(std.mem.indexOf(u8, owned.sql, "\"o\".\"app_id\" = ?") != null);
    try testing.expectEqual(@as(usize, 1), owned.args.len);
    try testing.expectEqual(@as(i64, 9), owned.args[0].int);
}

test "scope.appendToSelector is fail-closed for a policy-bearing table" {
    const Secret = schema("ScopeSelSecret", .{
        .fields = &.{field.Int("owner_id")},
        .policy = privacy.Policy{ .rules = &.{ privacy.Allow, privacy.Deny } },
    });
    const graph = comptime buildGraph(&.{Secret});
    const infos = graph.types;

    var selector = try sql.Select(testing.allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id", .raw = false }});
    defer selector.deinit();
    try testing.expectError(
        error.PrivacyDenied,
        appendToSelector(infos, "scope_sel_secret", &selector, testing.allocator, null, null, .{}),
    );
}

test "scope.appendToUpdate qualifies soft-delete onto an UpdateBuilder" {
    const Customer = schema("ScopeUpdCustomer", .{
        .fields = &.{field.String("name")},
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const graph = comptime buildGraph(&.{Customer});
    const infos = graph.types;

    var builder = sql.Update(testing.allocator, Dialect.sqlite, "orders");
    defer builder.deinit();
    _ = builder.as("o");
    _ = try builder.join(.{
        .kind = .inner,
        .table = .{ .name = "scope_upd_customer", .alias = "c" },
        .on_columns = .{
            .left = "buyer_id",
            .left_qualifier = "o",
            .right = "id",
            .right_qualifier = "c",
        },
    });
    try appendToUpdate(infos, "scope_upd_customer", &builder, testing.allocator, null, null, .{
        .alias = "c",
        .op = .update,
    });
    _ = try builder.set("o.status", .{ .string = "done" });

    try testing.expectEqual(@as(usize, 1), builder.qualified_wheres.items.len);
    var owned = try builder.takeQuery();
    defer owned.deinit();
    try testing.expect(std.mem.indexOf(u8, owned.sql, "\"c\".\"deleted_at\" IS NULL") != null);
}

test "Pass 25 scope: withClause wraps top-level OR, survives line comments, and preserves MySQL backticks under .question" {
    const Order = schema("ScopeP25Order", .{
        .fields = &.{field.Int("app_id")},
        .soft_delete = true,
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;

    // 1. `.marker = .question` keeps MySQL backtick quoting intact.
    {
        var frag = try forTable(infos, "scope_p25_order", testing.allocator, Dialect.mysql, null, null, .{
            .alias = "o",
            .marker = .question,
        });
        defer frag.deinit();
        try testing.expectEqualStrings("(`o`.`deleted_at` IS NULL)", frag.sql);
    }

    // 2. `withClause` wraps WHERE body containing top-level OR so scope applies to both branches.
    {
        var frag = try forTable(infos, "scope_p25_order", testing.allocator, Dialect.sqlite, null, null, .{});
        defer frag.deinit();
        const stmt = try withClause(frag, testing.allocator, "SELECT * FROM scope_p25_order WHERE a = 1 OR b = 2", true);
        defer testing.allocator.free(stmt);
        try testing.expectEqualStrings(
            "SELECT * FROM scope_p25_order WHERE (a = 1 OR b = 2) AND (\"deleted_at\" IS NULL)",
            stmt,
        );
    }

    // 3. Trailing `--` line comment does not swallow the appended scope clause.
    {
        var frag = try forTable(infos, "scope_p25_order", testing.allocator, Dialect.sqlite, null, null, .{});
        defer frag.deinit();
        const stmt = try withClause(frag, testing.allocator, "SELECT * FROM scope_p25_order -- note", false);
        defer testing.allocator.free(stmt);
        try testing.expectEqualStrings(
            "SELECT * FROM scope_p25_order -- note\n WHERE (\"deleted_at\" IS NULL)",
            stmt,
        );
    }
}

test "scope.withClause uses fragment dialect for MySQL # comments even on deny_pred without backticks" {
    const data_scope = @import("../privacy/data_scope.zig");
    const Order = schema("ScopeMysqlDenyOrder", .{
        .fields = &.{field.Int("dept_id")},
        .policy = data_scope.Policy,
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;

    // Missing `.extra` yields `deny_pred` (`(1 = 0)`): no backticks at all,
    // yet `fragment.dialect` is still `Dialect.mysql` so `#` is a line comment.
    var frag = try forTable(
        infos,
        "scope_mysql_deny_order",
        testing.allocator,
        Dialect.mysql,
        privacy.PrivacyContext{ .user_id = 1 },
        null,
        .{},
    );
    defer frag.deinit();
    try testing.expectEqualStrings("((1 = 0))", frag.sql);
    try testing.expectEqual(Dialect.Kind.mysql, frag.dialect.kind());

    {
        const stmt = try withClause(frag, testing.allocator, "SELECT * FROM scope_mysql_deny_order WHERE a = 1 # comment", true);
        defer testing.allocator.free(stmt);
        try testing.expectEqualStrings(
            "SELECT * FROM scope_mysql_deny_order WHERE a = 1 # comment\n AND ((1 = 0))",
            stmt,
        );
    }
    {
        const stmt = try withClause(frag, testing.allocator, "SELECT * FROM scope_mysql_deny_order WHERE a = 1 OR b = 2 # comment", true);
        defer testing.allocator.free(stmt);
        try testing.expectEqualStrings(
            "SELECT * FROM scope_mysql_deny_order WHERE (a = 1 OR b = 2 # comment\n) AND ((1 = 0))",
            stmt,
        );
    }
    {
        const stmt = try withClause(frag, testing.allocator, "SELECT * FROM scope_mysql_deny_order # comment", false);
        defer testing.allocator.free(stmt);
        try testing.expectEqualStrings(
            "SELECT * FROM scope_mysql_deny_order # comment\n WHERE ((1 = 0))",
            stmt,
        );
    }
}

test "scope.withClause handles MySQL backslash quotes, PostgreSQL E'...' quotes, and PG nested block comments" {
    const Order = schema("ScopeLexOrder", .{
        .fields = &.{field.Int("app_id")},
        .soft_delete = true,
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;

    // MySQL `\'` inside `'...'` must not close the string early before `OR`.
    {
        var frag = try forTable(infos, "scope_lex_order", testing.allocator, Dialect.mysql, null, null, .{});
        defer frag.deinit();
        const stmt = try withClause(frag, testing.allocator, "SELECT * FROM scope_lex_order WHERE a = '\\'' OR b = 2", true);
        defer testing.allocator.free(stmt);
        try testing.expectEqualStrings(
            "SELECT * FROM scope_lex_order WHERE (a = '\\'' OR b = 2) AND (`deleted_at` IS NULL)",
            stmt,
        );

        // Escaped quote before `OR` inside the string must NOT trigger OR wrapping.
        const inner = try withClause(frag, testing.allocator, "SELECT * FROM scope_lex_order WHERE a = 'it\\'s OR not'", true);
        defer testing.allocator.free(inner);
        try testing.expectEqualStrings(
            "SELECT * FROM scope_lex_order WHERE a = 'it\\'s OR not' AND (`deleted_at` IS NULL)",
            inner,
        );
    }

    // PostgreSQL `E'\''` and `e'\''` escape strings.
    {
        var frag = try forTable(infos, "scope_lex_order", testing.allocator, Dialect.postgres, null, null, .{});
        defer frag.deinit();
        const stmt_upper = try withClause(frag, testing.allocator, "SELECT * FROM scope_lex_order WHERE a = E'\\'' OR b = 2", true);
        defer testing.allocator.free(stmt_upper);
        try testing.expectEqualStrings(
            "SELECT * FROM scope_lex_order WHERE (a = E'\\'' OR b = 2) AND (\"deleted_at\" IS NULL)",
            stmt_upper,
        );

        const stmt_lower = try withClause(frag, testing.allocator, "SELECT * FROM scope_lex_order WHERE a = e'\\'' OR b = 2", true);
        defer testing.allocator.free(stmt_lower);
        try testing.expectEqualStrings(
            "SELECT * FROM scope_lex_order WHERE (a = e'\\'' OR b = 2) AND (\"deleted_at\" IS NULL)",
            stmt_lower,
        );
    }

    // PostgreSQL nested block comments: an apostrophe in the outer comment
    // after an inner `*/` must not start a fake string that hides `OR`.
    {
        var frag = try forTable(infos, "scope_lex_order", testing.allocator, Dialect.postgres, null, null, .{});
        defer frag.deinit();
        const stmt = try withClause(
            frag,
            testing.allocator,
            "SELECT * FROM scope_lex_order WHERE /* outer /* inner */ 'still comment */ a = 1 OR b = 2",
            true,
        );
        defer testing.allocator.free(stmt);
        try testing.expectEqualStrings(
            "SELECT * FROM scope_lex_order WHERE (/* outer /* inner */ 'still comment */ a = 1 OR b = 2) AND (\"deleted_at\" IS NULL)",
            stmt,
        );
    }
}

test "scope.withClause rejects compound queries, prevents positional ? arg reordering, and places WHERE before trailing clauses" {
    const Order = schema("ScopeClauseOrder", .{
        .fields = &.{field.Int("app_id")},
        .soft_delete = true,
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;

    var chain = intercept.InterceptorChain.init(testing.allocator);
    defer chain.deinit();
    try chain.use(.{ .intercept = struct {
        fn f(_: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
            try view.whereEq("app_id", .{ .int = 7 });
        }
    }.f });

    var sqlite_frag = try forTable(infos, "scope_clause_order", testing.allocator, Dialect.sqlite, null, &chain, .{});
    defer sqlite_frag.deinit();

    // 1. Top-level UNION / INTERSECT / EXCEPT fail closed when fragment is non-empty.
    try testing.expectError(
        error.CompoundQueryUnsupported,
        withClause(sqlite_frag, testing.allocator, "SELECT id FROM scope_clause_order UNION SELECT id FROM scope_clause_order", false),
    );
    try testing.expectError(
        error.CompoundQueryUnsupported,
        withClause(sqlite_frag, testing.allocator, "SELECT id FROM scope_clause_order WHERE a = 1 INTERSECT SELECT id FROM other", true),
    );
    try testing.expectError(
        error.CompoundQueryUnsupported,
        withClause(sqlite_frag, testing.allocator, "SELECT id FROM scope_clause_order EXCEPT SELECT id FROM archived", false),
    );

    // Subquery UNION inside parens is allowed.
    {
        const stmt = try withClause(
            sqlite_frag,
            testing.allocator,
            "SELECT id FROM scope_clause_order WHERE id IN (SELECT id FROM a UNION SELECT id FROM b)",
            true,
        );
        defer testing.allocator.free(stmt);
        try testing.expectEqualStrings(
            "SELECT id FROM scope_clause_order WHERE id IN (SELECT id FROM a UNION SELECT id FROM b) AND (\"deleted_at\" IS NULL AND \"app_id\" = ?)",
            stmt,
        );
    }

    // 2. Positional `?` reordering in suffix fails closed when fragment binds args.
    try testing.expectError(
        error.PositionalArgReordered,
        withClause(sqlite_frag, testing.allocator, "SELECT id FROM scope_clause_order WHERE a = ? LIMIT ?", true),
    );
    try testing.expectError(
        error.PositionalArgReordered,
        withClause(sqlite_frag, testing.allocator, "SELECT id FROM scope_clause_order GROUP BY id HAVING COUNT(*) > ?", false),
    );

    // PostgreSQL `.marker = .question` also preserves PG dialect AND rejects `?` suffix reordering.
    {
        var pg_q_frag = try forTable(infos, "scope_clause_order", testing.allocator, Dialect.postgres, null, &chain, .{ .marker = .question });
        defer pg_q_frag.deinit();
        try testing.expectEqual(Dialect.Kind.postgres, pg_q_frag.dialect.kind());
        try testing.expectError(
            error.PositionalArgReordered,
            withClause(pg_q_frag, testing.allocator, "SELECT id FROM scope_clause_order ORDER BY id LIMIT ?", false),
        );
    }

    // Numbered PostgreSQL `$N` does NOT reorder args when splicing before `LIMIT $2`.
    {
        var pg_frag = try forTable(infos, "scope_clause_order", testing.allocator, Dialect.postgres, null, &chain, .{ .arg_index = 3 });
        defer pg_frag.deinit();
        const stmt = try withClause(pg_frag, testing.allocator, "SELECT id FROM scope_clause_order WHERE a = $1 LIMIT $2", true);
        defer testing.allocator.free(stmt);
        try testing.expectEqualStrings(
            "SELECT id FROM scope_clause_order WHERE a = $1 AND (\"deleted_at\" IS NULL AND \"app_id\" = $3) LIMIT $2",
            stmt,
        );
    }

    // Zero-arg fragment (soft-delete only) does NOT reorder suffix `?`.
    {
        var no_arg_frag = try forTable(infos, "scope_clause_order", testing.allocator, Dialect.sqlite, null, null, .{});
        defer no_arg_frag.deinit();
        const stmt = try withClause(no_arg_frag, testing.allocator, "SELECT id FROM scope_clause_order ORDER BY id LIMIT ?", false);
        defer testing.allocator.free(stmt);
        try testing.expectEqualStrings(
            "SELECT id FROM scope_clause_order WHERE (\"deleted_at\" IS NULL) ORDER BY id LIMIT ?",
            stmt,
        );
    }

    // 3. `has_where = false` inserts WHERE before ORDER BY / LIMIT / WINDOW / RETURNING / `;`.
    {
        const s1 = try withClause(sqlite_frag, testing.allocator, "SELECT id FROM scope_clause_order ORDER BY id LIMIT 10", false);
        defer testing.allocator.free(s1);
        try testing.expectEqualStrings(
            "SELECT id FROM scope_clause_order WHERE (\"deleted_at\" IS NULL AND \"app_id\" = ?) ORDER BY id LIMIT 10",
            s1,
        );

        const s2 = try withClause(sqlite_frag, testing.allocator, "SELECT id FROM scope_clause_order WINDOW w AS (ORDER BY id)", false);
        defer testing.allocator.free(s2);
        try testing.expectEqualStrings(
            "SELECT id FROM scope_clause_order WHERE (\"deleted_at\" IS NULL AND \"app_id\" = ?) WINDOW w AS (ORDER BY id)",
            s2,
        );

        const s3 = try withClause(sqlite_frag, testing.allocator, "DELETE FROM scope_clause_order RETURNING id", false);
        defer testing.allocator.free(s3);
        try testing.expectEqualStrings(
            "DELETE FROM scope_clause_order WHERE (\"deleted_at\" IS NULL AND \"app_id\" = ?) RETURNING id",
            s3,
        );

        const s4 = try withClause(sqlite_frag, testing.allocator, "SELECT id FROM scope_clause_order;", false);
        defer testing.allocator.free(s4);
        try testing.expectEqualStrings(
            "SELECT id FROM scope_clause_order WHERE (\"deleted_at\" IS NULL AND \"app_id\" = ?);",
            s4,
        );
    }

    // 4. `RETURNING` and `WINDOW` also terminate an existing WHERE body (`has_where = true`).
    {
        const s1 = try withClause(sqlite_frag, testing.allocator, "DELETE FROM scope_clause_order WHERE a = 1 OR b = 2 RETURNING id", true);
        defer testing.allocator.free(s1);
        try testing.expectEqualStrings(
            "DELETE FROM scope_clause_order WHERE (a = 1 OR b = 2) AND (\"deleted_at\" IS NULL AND \"app_id\" = ?) RETURNING id",
            s1,
        );

        const s2 = try withClause(sqlite_frag, testing.allocator, "SELECT id FROM scope_clause_order WHERE a = 1 WINDOW w AS (ORDER BY id)", true);
        defer testing.allocator.free(s2);
        try testing.expectEqualStrings(
            "SELECT id FROM scope_clause_order WHERE a = 1 AND (\"deleted_at\" IS NULL AND \"app_id\" = ?) WINDOW w AS (ORDER BY id)",
            s2,
        );
    }
}

test "renderScoped rebases PG scope placeholders past head args and executes correctly on SQLite" {
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    const Item = schema("RenderScopedItem", .{
        .fields = &.{ field.Int("tenant_id"), field.Int("amount") },
    });
    const infos = comptime buildGraph(&.{Item}).types;

    var chain = intercept.InterceptorChain.init(testing.allocator);
    defer chain.deinit();
    try chain.use(.{ .intercept = struct {
        fn f(_: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
            try view.whereEq("tenant_id", .{ .int = 7 });
        }
    }.f });

    // PostgreSQL: head uses $1, scope's tenant predicate is rebased to $2,
    // and the merged args are [50, 7] — never [50, 7] bound to a shared $1.
    {
        var scope = try forTable(infos, "render_scoped_item", testing.allocator, Dialect.postgres, null, &chain, .{});
        defer scope.deinit();
        var q = try renderScoped(scope, testing.allocator, "SELECT id FROM render_scoped_item WHERE amount >= ?", &.{.{ .int = 50 }}, true);
        defer q.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, q.sql, "$1"));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, q.sql, "$2"));
        try testing.expectEqual(@as(usize, 0), std.mem.count(u8, q.sql, "$3"));
        try testing.expectEqual(@as(usize, 2), q.args.len);
        try testing.expectEqual(@as(i64, 50), q.args[0].int);
        try testing.expectEqual(@as(i64, 7), q.args[1].int);
    }

    // SQLite execution proves the tenant predicate binds 7 (not the head arg).
    var drv = try SQLiteDriver.open(testing.allocator, ":memory:");
    defer drv.close();
    _ = try drv.exec("CREATE TABLE render_scoped_item (id INTEGER PRIMARY KEY, tenant_id INTEGER, amount INTEGER)", &.{});
    _ = try drv.exec("INSERT INTO render_scoped_item (id, tenant_id, amount) VALUES (1, 7, 100), (2, 8, 100), (3, 7, 10)", &.{});

    var scope = try forTable(infos, "render_scoped_item", drv.allocator, Dialect.sqlite, null, &chain, .{});
    defer scope.deinit();
    var q = try renderScoped(scope, drv.allocator, "SELECT id FROM render_scoped_item WHERE amount >= ?", &.{.{ .int = 50 }}, true);
    defer q.deinit(drv.allocator);
    var rows = try drv.query(q.sql, q.args);
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 1), row.getInt(0).?);
    try testing.expect(rows.next() == null);
    try testing.expect(rows.nextError() == null);
}
