const std = @import("std");
const Dialect = @import("../base/dialect.zig").Dialect;
const sql = @import("../sql/builder.zig");
const Step = @import("../base/step.zig").Step;

// ------------------------------------------------------------------
// Internal helpers
// ------------------------------------------------------------------

/// Write `<qualifier.>column IN (?,?,…) [OR <qualifier.>column IN (?,?,…)]` —
/// parent id lists are chunked so eager loads never exceed the driver
/// parameter limit (e.g. SQLite 999).
///
/// `parent_ids` must be non-empty: a caller has already written the `WHERE `
/// this clause belongs to, so an empty list would leave a bare `WHERE ` and
/// the statement would fail to prepare on every dialect.
/// `appendSetNeighborsFiltered` rejects an empty list with
/// `error.EmptyParentIds` before it writes anything, so this helper is never
/// reached with one.
///
/// The column predicate is repeated for every chunk: `col IN (a, b) OR (c, d)`
/// is not valid SQL (PostgreSQL rejects a record as an OR operand, SQLite
/// reports "row value misused"), so a two-chunk eager load would fail.
fn writeInClauseChunked(
    b: *sql.Builder,
    qualifier: ?[]const u8,
    column: []const u8,
    parent_ids: []const sql.Value,
) !void {
    const chunk_size: usize = 500;
    const multi_chunk = parent_ids.len > chunk_size;
    // Parenthesise multi-chunk OR chains: callers append `AND <scope>` (soft
    // delete, privacy policy, tenant interceptor) and `AND (<filter>)` right
    // after this clause. Because `AND` binds tighter than `OR`, an unwrapped
    // `col IN (c1) OR col IN (c2) AND tenant_id = ?` applies the scope only to
    // the final chunk and leaks unscoped rows for all earlier chunks.
    if (multi_chunk) try b.writeByte('(');
    var start: usize = 0;
    var first = true;
    while (start < parent_ids.len) {
        const end = @min(start + chunk_size, parent_ids.len);
        if (!first) try b.writeString(" OR ");
        if (qualifier) |q| {
            // Aliases are introduced unquoted by the JOINs above; keep the
            // emitted form byte-compatible with the pre-chunking SQL.
            try b.writeString(q);
            try b.writeByte('.');
        }
        try b.ident(column);
        try b.writeString(" IN (");
        for (parent_ids[start..end], 0..) |id, i| {
            if (i > 0) try b.writeString(", ");
            try b.arg(id);
        }
        try b.writeByte(')');
        start = end;
        first = false;
    }
    if (multi_chunk) try b.writeByte(')');
}

fn writeEagerLoadColumns(b: *sql.Builder, step: Step, include_select: bool) !void {
    // The result set is the target's **data columns in field order**, plus a
    // computed `__fk` column identifying which parent row each result belongs
    // to. It used to be `<target>.*`, which follows the *table's* physical
    // column order — and `ALTER TABLE … ADD COLUMN` appends, so on a migrated
    // database the positional scan read every target's values into the wrong
    // fields. See `Step.to_columns`.
    if (include_select) try b.writeString("SELECT ");
    for (step.to_columns, 0..) |col, i| {
        if (i > 0) try b.writeString(", ");
        try b.ident(step.to_table);
        try b.writeByte('.');
        try b.ident(col);
    }
    if (step.to_columns.len == 0) {
        // A hand-built Step with no columns: keep the previous shape rather
        // than emitting a SELECT with no projection. `buildEdgeStep` always
        // fills `to_columns`, so this is only reachable from a Step a caller
        // constructed itself.
        try b.ident(step.to_table);
        try b.writeString(".*");
    }
    try b.writeString(", ");

    if (step.toEdgeOwner()) {
        // ToEdgeOwner (O2M, non-inverse O2O): FK resides in target table → FK column IS __fk.
        try b.ident(step.edge_columns[0]);
    } else if (step.fromEdgeOwner()) {
        // FromEdgeOwner (M2O, inverse O2O): FK in source table → source.pk column IS __fk.
        try b.ident("s");
        try b.writeByte('.');
        try b.ident(step.from_column);
    } else {
        // ThroughEdgeTable (M2M): via junction → junction.source_pk column IS __fk.
        try b.ident("j");
        try b.writeByte('.');
        try b.ident(step.sourcePK());
    }
    try b.writeString(" AS __fk");
}

// ------------------------------------------------------------------
// Public API — all functions write into a caller-owned Builder.
// ------------------------------------------------------------------

/// Append SQL to `b` that SELECTs all neighbors of a *set* of parent
/// entities (eager loading).  The result columns are `target.*` plus a
/// `__fk` alias that holds the parent row's primary-key value.
///
/// The caller owns `b` and is responsible for calling `b.query()` and
/// `b.deinit()`.
///
/// `parent_ids` must not be empty — callers short-circuit an empty page
/// themselves (`loadEdgePath` for eager loading, `queryTargetsImpl` for the
/// traversal helpers). An empty slice is rejected with
/// `error.EmptyParentIds` instead of emitting a statement with a bare
/// `WHERE `; nothing is written to `b` then.
pub fn appendSetNeighbors(b: *sql.Builder, step: Step, parent_ids: []const sql.Value) !void {
    return appendSetNeighborsFiltered(b, step, parent_ids, &.{});
}

/// Like `appendSetNeighbors`, but ANDs `extra_preds` into the neighbor
/// WHERE clause. They are emitted before any per-parent window ranking or
/// ORDER BY, so a per-parent `Limit` ranks only rows that pass the filters
/// (soft-delete / privacy / interceptor scopes) instead of a trashed or
/// foreign-tenant row consuming a limit slot. Predicates are rendered
/// through the caller's builder, so dialect placeholders and bound args
/// stay in text order.
///
/// An empty `parent_ids` returns `error.EmptyParentIds` before anything is
/// written: the statement already carries the `WHERE ` this clause fills, so
/// an empty list would otherwise produce unparsable SQL rather than the
/// empty result set an empty parent page means.
pub fn appendSetNeighborsFiltered(
    b: *sql.Builder,
    step: Step,
    parent_ids: []const sql.Value,
    extra_preds: []const sql.Predicate,
) !void {
    if (parent_ids.len == 0) return error.EmptyParentIds;

    const use_window = step.limit != null;
    if (use_window and !step.toEdgeOwner()) {
        return error.UnsupportedEdgeLimit;
    }

    if (use_window) {
        try b.writeString("SELECT * FROM (SELECT ");
    }
    try writeEagerLoadColumns(b, step, !use_window);
    if (use_window) {
        // Per-parent row number: PARTITION BY the FK, ordered by the edge's
        // declared order column (required when a limit is set).
        try b.writeString(", ROW_NUMBER() OVER (PARTITION BY ");
        try b.ident(step.edge_columns[0]);
        try b.writeString(" ORDER BY ");
        try b.ident(step.to_table);
        try b.writeByte('.');
        try b.ident(step.order_by orelse return error.MissingEdgeOrder);
        if (step.desc) try b.writeString(" DESC");
        try b.writeString(") AS __rn");
    }
    try b.writeString(" FROM ");
    try b.ident(step.to_table);

    if (step.toEdgeOwner()) {
        // ToEdgeOwner (O2M, non-inverse O2O): FK is in target table.
        //   SELECT t.*, t.fk AS __fk FROM target t WHERE t.fk IN (...)
        try b.writeString(" WHERE ");
        try writeInClauseChunked(b, null, step.edge_columns[0], parent_ids);
    } else if (step.fromEdgeOwner()) {
        // FromEdgeOwner (M2O, inverse O2O): FK is in source table.
        //   SELECT t.*, s.pk AS __fk FROM target t
        //     JOIN source s ON t.pk = s.fk
        //     WHERE s.pk IN (...)
        try b.writeString(" INNER JOIN ");
        try b.ident(step.from_table);
        try b.writeString(" s ON ");
        try b.ident(step.to_table);
        try b.writeByte('.');
        try b.ident(step.to_column);
        try b.writeString(" = s.");
        try b.ident(step.edge_columns[0]);
        try b.writeString(" WHERE ");
        try writeInClauseChunked(b, "s", step.from_column, parent_ids);
    } else {
        // ThroughEdgeTable: M2M via junction table.
        //   SELECT t.*, j.source_pk AS __fk FROM target t
        //     JOIN junction j ON t.pk = j.target_pk
        //     WHERE j.source_pk IN (...)
        try b.writeString(" INNER JOIN ");
        try b.ident(step.edge_table);
        try b.writeString(" j ON ");
        try b.ident(step.to_table);
        try b.writeByte('.');
        try b.ident(step.to_column);
        try b.writeString(" = j.");
        try b.ident(step.targetPK());
        try b.writeString(" WHERE ");
        try writeInClauseChunked(b, "j", step.sourcePK(), parent_ids);
    }

    if (step.filter) |*pred| {
        // Inner WHERE (before any window/order), so limits rank filtered rows.
        // Parenthesised so an `OR` inside the caller's filter cannot break
        // precedence with the `AND <scope>` predicates appended below.
        try b.writeString(" AND (");
        try sql.appendExprWithArgs(b, pred.sql, pred.args);
        try b.writeByte(')');
    }

    for (extra_preds) |pred| {
        try b.writeString(" AND ");
        // Interceptor-injected tenant scoping (`QueryView.whereEq`) arrives as
        // a bare-column EQ, and this query joins the source table, which may
        // own the same column (e.g. `app_id` on both sides). `appendQualifiedPred`
        // qualifies it with the eager-loaded target — otherwise the prepared
        // statement fails with "ambiguous column". Policy filters and raw
        // fragments pass through untouched.
        try sql.appendQualifiedPred(b, pred, step.to_table);
    }

    if (use_window) {
        var num_buf: [32]u8 = undefined;
        const n = try std.fmt.bufPrint(&num_buf, "{d}", .{step.limit.?});
        // Derived table alias is required by PostgreSQL (42601) and MySQL/MariaDB (1248).
        try b.writeString(") AS __w WHERE __rn <= ");
        try b.writeString(n);
    } else if (step.order_by) |col| {
        try b.writeString(" ORDER BY ");
        try b.ident(step.to_table);
        try b.writeByte('.');
        try b.ident(col);
        if (step.desc) try b.writeString(" DESC");
    }
}

/// Convenience: append a single-vertex neighbor query.
pub fn appendNeighbors(b: *sql.Builder, step: Step, parent_id: sql.Value) !void {
    const ids = &[_]sql.Value{parent_id};
    try appendSetNeighbors(b, step, ids);
}

/// Append the body of an EXISTS subquery that checks whether a row has
/// neighbors through the given edge.  The caller is responsible for
/// wrapping the result with `EXISTS (...)`.
///
/// Produces:
///   O2M:  SELECT 1 FROM target WHERE fk = source.id
///   M2O:  SELECT 1 FROM target   WHERE target.pk = source.fk
///   M2M:  SELECT 1 FROM junction WHERE junction.source_pk = source.id
///
/// `soft_delete` adds the target's `deleted_at IS NULL` to the subquery, so a
/// trashed row cannot satisfy an existence filter — the same leak the
/// eager-loading path closed in v0.35. It is a `bool` rather than a `TypeInfo`
/// because it must be known at comptime and the caller already has the target.
/// The column is qualified in the M2M branch, whose subquery joins two tables.
fn writeOuterQual(b: *sql.Builder, parent_qual: ?[]const u8, from_table: []const u8) !void {
    if (parent_qual) |q| {
        if (std.mem.startsWith(u8, q, "__t")) {
            try b.writeString(q);
        } else {
            try b.ident(q);
        }
    } else {
        try b.ident(from_table);
    }
}

pub fn appendHasNeighbors(b: *sql.Builder, step: Step, soft_delete: bool) anyerror!void {
    const parent_qual = b.parent_qual;
    const self_ref = std.mem.eql(u8, step.from_table, step.to_table);
    var alias_buf: [16]u8 = undefined;
    const self_alias: ?[]const u8 = if (self_ref) b.nextSubqueryAlias(&alias_buf) else null;
    if (step.toEdgeOwner()) {
        try b.writeString("SELECT 1 FROM ");
        try b.ident(step.edge_table);
        if (self_alias) |alias| {
            try b.writeByte(' ');
            try b.writeString(alias);
        }
        try b.writeString(" WHERE ");
        if (self_alias) |alias| {
            try b.writeString(alias);
            try b.writeByte('.');
        }
        try b.ident(step.edge_columns[0]);
        try b.writeString(" = ");
        try writeOuterQual(b, parent_qual, step.from_table);
        try b.writeByte('.');
        try b.ident(step.from_column);
    } else if (step.fromEdgeOwner()) {
        try b.writeString("SELECT 1 FROM ");
        try b.ident(step.to_table);
        if (self_alias) |alias| {
            try b.writeByte(' ');
            try b.writeString(alias);
        }
        try b.writeString(" WHERE ");
        if (self_alias) |alias| {
            try b.writeString(alias);
            try b.writeByte('.');
        } else {
            try b.ident(step.to_table);
            try b.writeByte('.');
        }
        try b.ident(step.to_column);
        try b.writeString(" = ");
        try writeOuterQual(b, parent_qual, step.from_table);
        try b.writeByte('.');
        try b.ident(step.edge_columns[0]);
    } else {
        if (soft_delete) {
            // Soft-delete lives on the target table, not the junction. Keep the
            // target unaliased unless self-referencing so table-qualified
            // predicates and nested multi-hop subqueries can reference it.
            try b.writeString("SELECT 1 FROM ");
            try b.ident(step.edge_table);
            try b.writeString(" j INNER JOIN ");
            try b.ident(step.to_table);
            if (self_alias) |alias| {
                try b.writeByte(' ');
                try b.writeString(alias);
                try b.writeString(" ON j.");
            } else {
                try b.writeString(" ON j.");
            }
            try b.ident(step.targetPK());
            try b.writeString(" = ");
            if (self_alias) |alias| {
                try b.writeString(alias);
                try b.writeByte('.');
            } else {
                try b.ident(step.to_table);
                try b.writeByte('.');
            }
            try b.ident(step.to_column);
            try b.writeString(" WHERE j.");
            try b.ident(step.sourcePK());
            try b.writeString(" = ");
            try writeOuterQual(b, parent_qual, step.from_table);
            try b.writeByte('.');
            try b.ident(step.from_column);
        } else {
            try b.writeString("SELECT 1 FROM ");
            try b.ident(step.edge_table);
            try b.writeString(" WHERE ");
            try b.ident(step.edge_table);
            try b.writeByte('.');
            try b.ident(step.sourcePK());
            try b.writeString(" = ");
            try writeOuterQual(b, parent_qual, step.from_table);
            try b.writeByte('.');
            try b.ident(step.from_column);
        }
    }
    if (soft_delete) try writeHasSoftDelete(b, step, self_alias);
}

/// ` AND <target>.<soft_delete_column> IS NULL`, qualified with `self_alias` on
/// self-refs or `<to_table>` on M2M where the subquery joins the junction and
/// target.
fn writeHasSoftDelete(b: *sql.Builder, step: Step, self_alias: ?[]const u8) !void {
    try b.writeString(" AND ");
    if (self_alias) |alias| {
        try b.writeString(alias);
        try b.writeByte('.');
    } else if (step.throughEdgeTable()) {
        try b.ident(step.to_table);
        try b.writeByte('.');
    }
    try b.ident(step.soft_delete_column);
    try b.writeString(" IS NULL");
}

/// Append the body of an EXISTS subquery with additional filter predicates
/// on the neighbor side.  The caller is responsible for wrapping with
/// `EXISTS (...)`.  Prefer using `.has_neighbors_with` on `sql.Predicate`
/// for new code.
pub fn appendHasNeighborsWith(b: *sql.Builder, step: Step, preds: []const sql.Predicate, soft_delete: bool) anyerror!void {
    const parent_qual = b.parent_qual;
    const self_ref = std.mem.eql(u8, step.from_table, step.to_table);
    var alias_buf: [16]u8 = undefined;
    const self_alias: ?[]const u8 = if (self_ref) b.nextSubqueryAlias(&alias_buf) else null;
    try b.writeString("SELECT 1 FROM ");
    if (step.toEdgeOwner()) {
        try b.ident(step.edge_table);
        if (self_alias) |alias| {
            try b.writeByte(' ');
            try b.writeString(alias);
        }
        try b.writeString(" WHERE ");
        if (self_alias) |alias| {
            try b.writeString(alias);
            try b.writeByte('.');
        }
        try b.ident(step.edge_columns[0]);
        try b.writeString(" = ");
        try writeOuterQual(b, parent_qual, step.from_table);
        try b.writeByte('.');
        try b.ident(step.from_column);
    } else if (step.fromEdgeOwner()) {
        try b.ident(step.to_table);
        if (self_alias) |alias| {
            try b.writeByte(' ');
            try b.writeString(alias);
        }
        try b.writeString(" WHERE ");
        if (self_alias) |alias| {
            try b.writeString(alias);
            try b.writeByte('.');
        } else {
            try b.ident(step.to_table);
            try b.writeByte('.');
        }
        try b.ident(step.to_column);
        try b.writeString(" = ");
        try writeOuterQual(b, parent_qual, step.from_table);
        try b.writeByte('.');
        try b.ident(step.edge_columns[0]);
    } else {
        try b.ident(step.edge_table);
        try b.writeString(" j INNER JOIN ");
        try b.ident(step.to_table);
        if (self_alias) |alias| {
            try b.writeByte(' ');
            try b.writeString(alias);
            try b.writeString(" ON j.");
        } else {
            try b.writeString(" ON j.");
        }
        try b.ident(step.targetPK());
        try b.writeString(" = ");
        if (self_alias) |alias| {
            try b.writeString(alias);
            try b.writeByte('.');
        } else {
            try b.ident(step.to_table);
            try b.writeByte('.');
        }
        try b.ident(step.to_column);
        try b.writeString(" WHERE j.");
        try b.ident(step.sourcePK());
        try b.writeString(" = ");
        try writeOuterQual(b, parent_qual, step.from_table);
        try b.writeByte('.');
        try b.ident(step.from_column);
    }
    if (soft_delete) try writeHasSoftDelete(b, step, self_alias);
    if (preds.len > 0) {
        try b.writeString(" AND (");
        const prev_parent_qual = b.parent_qual;
        b.parent_qual = self_alias;
        defer b.parent_qual = prev_parent_qual;
        const pred_qual: ?[]const u8 = if (self_alias) |alias| alias else if (step.throughEdgeTable()) step.to_table else null;
        for (preds, 0..) |pred, i| {
            if (i > 0) try b.writeString(" AND ");
            // The M2M body joins the junction `j` and the target table, so bare
            // columns are qualified with the target (or the self-ref alias on
            // self-refs) so they cannot bind to the junction or outer table.
            // Leaving non-self M2M targets unaliased lets both table-qualified
            // predicates and nested multi-hop `has(...)` subqueries reference
            // `<to_table>`.
            try sql.appendQualifiedPred(b, pred, pred_qual);
        }
        try b.writeByte(')');
    }
}

/// Append a scalar subquery that returns the count of neighbors for
/// the current row.  The resulting SQL is suitable for use in ORDER BY:
///
///   (SELECT COUNT(*) FROM "car" WHERE "car"."owner_id" = "user"."id")
///
/// The subquery references the source table via `step.from_table` /
/// `step.from_column`, so it must be used in a query where the source
/// table is in scope (typically the same FROM clause).
pub fn appendEdgeCount(b: *sql.Builder, step: Step) !void {
    return appendEdgeCountFiltered(b, step, false, &.{});
}

pub fn appendEdgeCountScoped(b: *sql.Builder, step: Step, soft_delete: bool) !void {
    return appendEdgeCountFiltered(b, step, soft_delete, &.{});
}

/// Like `appendEdgeCountScoped`, additionally ANDing `extra_preds` into the
/// COUNT subquery WHERE clause, qualified with the target table (or `__t` on
/// self-referencing edges). On M2M edges, joins the target table whenever
/// `soft_delete` is true or `extra_preds` is non-empty so target-table
/// predicates (soft-delete, privacy filters, tenant interceptors) are enforced.
pub fn appendEdgeCountFiltered(
    b: *sql.Builder,
    step: Step,
    soft_delete: bool,
    extra_preds: []const sql.Predicate,
) !void {
    return appendEdgeCountFilteredOuter(b, step, soft_delete, extra_preds, null);
}

/// Like `appendEdgeCountFiltered`, allowing the caller to supply an explicit
/// outer-table qualifier (`outer_qual`, e.g. a JOIN alias) to correlate the
/// scalar COUNT subquery against instead of `step.from_table`.
pub fn appendEdgeCountFilteredOuter(
    b: *sql.Builder,
    step: Step,
    soft_delete: bool,
    extra_preds: []const sql.Predicate,
    outer_qual: ?[]const u8,
) !void {
    const outer_ref = outer_qual orelse step.from_table;
    const self_ref = std.mem.eql(u8, step.from_table, step.to_table) or std.mem.eql(u8, outer_ref, step.to_table);
    const pred_qual: []const u8 = if (self_ref) "__t" else step.to_table;
    try b.writeString("(SELECT COUNT(*) FROM ");
    if (step.toEdgeOwner()) {
        // FK lives in target table: COUNT(*) FROM target WHERE fk = outer.pk
        try b.ident(step.edge_table);
        if (self_ref) try b.writeString(" __t");
        try b.writeString(" WHERE ");
        if (self_ref) try b.writeString("__t.");
        try b.ident(step.edge_columns[0]);
        try b.writeString(" = ");
        try b.ident(outer_ref);
        try b.writeByte('.');
        try b.ident(step.from_column);
        if (soft_delete) try writeHasSoftDelete(b, step, if (self_ref) "__t" else null);
    } else if (step.fromEdgeOwner()) {
        // FK lives in source table: COUNT(*) FROM target WHERE target.pk = outer.fk
        try b.ident(step.to_table);
        if (self_ref) try b.writeString(" __t");
        try b.writeString(" WHERE ");
        if (self_ref) {
            try b.writeString("__t.");
        } else {
            try b.ident(step.to_table);
            try b.writeByte('.');
        }
        try b.ident(step.to_column);
        try b.writeString(" = ");
        try b.ident(outer_ref);
        try b.writeByte('.');
        try b.ident(step.edge_columns[0]);
        if (soft_delete) try writeHasSoftDelete(b, step, if (self_ref) "__t" else null);
    } else {
        // Via junction: join target table when soft_delete or extra_preds is
        // present so trashed / unscoped neighbors are excluded from the count.
        try b.ident(step.edge_table);
        if (soft_delete or extra_preds.len > 0) {
            try b.writeString(" INNER JOIN ");
            try b.ident(step.to_table);
            if (self_ref) try b.writeString(" __t");
            try b.writeString(" ON ");
            if (self_ref) {
                try b.writeString("__t.");
            } else {
                try b.ident(step.to_table);
                try b.writeByte('.');
            }
            try b.ident(step.to_column);
            try b.writeString(" = ");
            try b.ident(step.edge_table);
            try b.writeByte('.');
            try b.ident(step.targetPK());
        }
        try b.writeString(" WHERE ");
        try b.ident(step.edge_table);
        try b.writeByte('.');
        try b.ident(step.sourcePK());
        try b.writeString(" = ");
        try b.ident(outer_ref);
        try b.writeByte('.');
        try b.ident(step.from_column);
        if (soft_delete) try writeHasSoftDelete(b, step, if (self_ref) "__t" else null);
    }
    for (extra_preds) |pred| {
        try b.writeString(" AND ");
        try sql.appendQualifiedPred(b, pred, pred_qual);
    }
    try b.writeByte(')');
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

const testing = std.testing;

fn runSQL(allocator: std.mem.Allocator, comptime f: anytype, step: Step, extra: anytype) !sql.QueryResult {
    var b = sql.Builder.init(allocator, Dialect.sqlite);
    defer b.deinit();
    if (@typeInfo(@TypeOf(extra)) == .@"struct" and @typeInfo(@TypeOf(extra)).@"struct".fields.len > 0) {
        try @call(.auto, f, .{ &b, step } ++ extra);
    } else {
        try @call(.auto, f, .{ &b, step });
    }
    return b.query();
}

test "appendSetNeighbors O2M" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "car",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "car",
        .edge_columns = &[_][]const u8{"owner_id"},
        .inverse = false,
    };
    const ids = &[_]sql.Value{ .{ .int = 1 }, .{ .int = 2 } };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try appendSetNeighbors(&b, step, ids);
    const result = b.query();

    try testing.expectEqual(2, result.args.len);
    try testing.expectEqual(@as(i64, 1), result.args[0].int);
    try testing.expectEqual(@as(i64, 2), result.args[1].int);
    try testing.expect(std.mem.indexOf(u8, result.sql, "SELECT \"car\".*, \"owner_id\" AS __fk") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, "FROM \"car\"") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, "WHERE \"owner_id\" IN (?, ?)") != null);
}

test "appendSetNeighbors M2M" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "group",
        .to_column = "id",
        .edge_rel = .m2m,
        .edge_table = "user_group",
        .edge_columns = &[_][]const u8{ "group_id", "user_id" },
        .inverse = false,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try appendSetNeighbors(&b, step, &[_]sql.Value{.{ .int = 1 }});
    const result = b.query();

    try testing.expect(std.mem.indexOf(u8, result.sql, "SELECT \"group\".*, \"j\".\"user_id\" AS __fk") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, "INNER JOIN \"user_group\" j") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, "WHERE j.\"user_id\" IN (?)") != null);
}

test "appendSetNeighbors M2O" {
    const step = Step{
        .from_table = "car",
        .from_column = "owner_id",
        .to_table = "user",
        .to_column = "id",
        .edge_rel = .m2o,
        .edge_table = "car",
        .edge_columns = &[_][]const u8{"owner_id"},
        .inverse = false,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try appendSetNeighbors(&b, step, &[_]sql.Value{.{ .int = 1 }});
    const result = b.query();

    try testing.expect(std.mem.indexOf(u8, result.sql, "INNER JOIN \"car\" s ON \"user\".\"id\" = s.\"owner_id\"") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, "WHERE s.\"owner_id\" IN (?)") != null);
}

test "appendSetNeighbors order + per-parent limit uses window function" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "post",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "post",
        .edge_columns = &[_][]const u8{"author_id"},
        .inverse = false,
        .order_by = "created_at",
        .desc = true,
        .limit = 2,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try appendSetNeighbors(&b, step, &[_]sql.Value{.{ .int = 1 }});
    const result = b.query();
    try testing.expect(std.mem.indexOf(u8, result.sql, "SELECT * FROM (SELECT") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, "ROW_NUMBER() OVER (PARTITION BY \"author_id\" ORDER BY \"post\".\"created_at\" DESC) AS __rn") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, ") AS __w WHERE __rn <= 2") != null);
}

test "appendSetNeighborsFiltered qualifies interceptor EQ with the target table (m2o join)" {
    // Regression: v0.35 started running the interceptor chain on eager-loaded
    // targets. The m2o neighbour query joins the source table, so an
    // unqualified tenant column (`app_id`) made the prepared statement
    // ambiguous. The injected EQ must be qualified with the target table.
    const step = Step{
        .from_table = "product_image",
        .from_column = "id",
        .to_table = "upload_file",
        .to_column = "file_id",
        .edge_rel = .m2o,
        .edge_table = "upload_file",
        .edge_columns = &[_][]const u8{"image_id"},
        .inverse = false,
        .order_by = null,
        .desc = false,
        .limit = null,
    };
    var b = sql.Builder.init(testing.allocator, .{ .name = "mysql" });
    defer b.deinit();
    const extra = [_]sql.Predicate{sql.EQ("app_id", .{ .int = 1 })};
    try appendSetNeighborsFiltered(&b, step, &[_]sql.Value{.{ .int = 5 }}, &extra);
    const result = b.query();
    try testing.expect(std.mem.indexOf(u8, result.sql, "AND `upload_file`.`app_id` = ?") != null);
}

test "appendSetNeighborsFiltered qualifies a soft-delete filter on the m2o join" {
    // Same shape as the tenant EQ above, for the other predicate the read
    // contract injects by itself: a source and target that are both
    // soft-deletable own `deleted_at` on each side of the join.
    const step = Step{
        .from_table = "product_image",
        .from_column = "id",
        .to_table = "upload_file",
        .to_column = "file_id",
        .edge_rel = .m2o,
        .edge_table = "upload_file",
        .edge_columns = &[_][]const u8{"image_id"},
        .inverse = false,
        .order_by = null,
        .desc = false,
        .limit = null,
    };
    var b = sql.Builder.init(testing.allocator, .{ .name = "postgres" });
    defer b.deinit();
    const extra = [_]sql.Predicate{sql.IsNull("deleted_at")};
    try appendSetNeighborsFiltered(&b, step, &[_]sql.Value{.{ .int = 5 }}, &extra);
    const result = b.query();
    try testing.expect(std.mem.indexOf(u8, result.sql, "AND \"upload_file\".\"deleted_at\" IS NULL") != null);

    // A predicate that already carries a qualifier is left alone.
    var b2 = sql.Builder.init(testing.allocator, .{ .name = "postgres" });
    defer b2.deinit();
    const extra2 = [_]sql.Predicate{sql.IsNull("s.deleted_at")};
    try appendSetNeighborsFiltered(&b2, step, &[_]sql.Value{.{ .int = 5 }}, &extra2);
    const result2 = b2.query();
    try testing.expect(std.mem.indexOf(u8, result2.sql, "AND \"s\".\"deleted_at\" IS NULL") != null);
    try testing.expect(std.mem.indexOf(u8, result2.sql, "\"upload_file\".\"s\"") == null);
}

test "appendSetNeighborsFiltered applies extra predicates before the window rank" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "post",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "post",
        .edge_columns = &[_][]const u8{"author_id"},
        .inverse = false,
        .order_by = "created_at",
        .desc = true,
        .limit = 2,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    const extra = [_]sql.Predicate{sql.IsNull("deleted_at")};
    try appendSetNeighborsFiltered(&b, step, &[_]sql.Value{.{ .int = 1 }}, &extra);
    const result = b.query();

    // Qualified with the target table like every other injected predicate:
    // when both sides of the join are soft-deletable, a bare `deleted_at`
    // is exactly as ambiguous as a bare tenant column.
    const filter_idx = std.mem.indexOf(u8, result.sql, "AND \"post\".\"deleted_at\" IS NULL");
    const rank_idx = std.mem.indexOf(u8, result.sql, ") AS __w WHERE __rn <=");
    try testing.expect(filter_idx != null);
    try testing.expect(rank_idx != null);
    // The filter must run inside the derived table, before the per-parent
    // rank, so a filtered row cannot consume a limit slot.
    try testing.expect(filter_idx.? < rank_idx.?);
}

test "appendSetNeighbors chunks parent ids and repeats the column predicate" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "post",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "post",
        .edge_columns = &[_][]const u8{"author_id"},
        .inverse = false,
    };

    const allocator = testing.allocator;
    // 501 ids → two chunks (chunk_size = 500).
    const ids = try allocator.alloc(sql.Value, 501);
    defer allocator.free(ids);
    for (ids, 0..) |*v, i| v.* = .{ .int = @intCast(i + 1) };

    var b = sql.Builder.init(allocator, Dialect.sqlite);
    defer b.deinit();
    try appendSetNeighbors(&b, step, ids);
    const result = b.query();

    // Each chunk must repeat the column: `col IN (…) OR (…)` is not valid SQL
    // (PostgreSQL rejects a record as an OR operand; SQLite reports
    // "row value misused"), so the predicate is emitted once per chunk.
    const in_count = std.mem.count(u8, result.sql, "\"author_id\" IN (");
    try testing.expectEqual(@as(usize, 2), in_count);
    try testing.expect(std.mem.indexOf(u8, result.sql, ") OR \"author_id\" IN (") != null);
    try testing.expectEqual(@as(usize, 501), result.args.len);

    // The second chunk must still be a plain parenthesised list, never a
    // bare row-value constructor.
    try testing.expect(std.mem.indexOf(u8, result.sql, " OR (") == null);
}

test "appendSetNeighbors rejects an empty parent id list" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "car",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "car",
        .edge_columns = &[_][]const u8{"owner_id"},
        .inverse = false,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();

    // No parents means "no neighbors", and the clause this function writes
    // hangs off a `WHERE ` the caller already emitted — so an empty list is
    // refused up front rather than leaving a bare `WHERE ` behind.
    try testing.expectError(error.EmptyParentIds, appendSetNeighbors(&b, step, &.{}));
    try testing.expectError(error.EmptyParentIds, appendSetNeighborsFiltered(&b, step, &.{}, &.{}));

    // "Up front" is part of the contract: nothing may have been written, so a
    // caller that ignores the error cannot end up with half a statement.
    try testing.expectEqual(@as(usize, 0), b.query().sql.len);
}

test "appendSetNeighbors rejects limit on m2m" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "group",
        .to_column = "id",
        .edge_rel = .m2m,
        .edge_table = "user_group",
        .edge_columns = &[_][]const u8{ "group_id", "user_id" },
        .inverse = false,
        .limit = 2,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try testing.expectError(error.UnsupportedEdgeLimit, appendSetNeighbors(&b, step, &[_]sql.Value{.{ .int = 1 }}));
}

test "appendSetNeighbors applies filter fragment with args" {
    const step = Step{
        .from_table = "post",
        .from_column = "id",
        .to_table = "comment",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "comment",
        .edge_columns = &[_][]const u8{"post_id"},
        .inverse = false,
        .filter = .{ .sql = "\"status\" = ?", .args = &.{.{ .string = "visible" }} },
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try appendSetNeighbors(&b, step, &[_]sql.Value{.{ .int = 1 }});
    const result = b.query();
    try testing.expect(std.mem.indexOf(u8, result.sql, "AND (\"status\" = ?)") != null);
    try testing.expectEqual(@as(usize, 2), result.args.len);
    try testing.expectEqualStrings("visible", result.args[1].string);
}

test "appendHasNeighbors O2M" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "car",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "car",
        .edge_columns = &[_][]const u8{"owner_id"},
        .inverse = false,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try appendHasNeighbors(&b, step, false);
    const result = b.query();

    try testing.expect(std.mem.indexOf(u8, result.sql, "SELECT 1 FROM \"car\"") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, "\"owner_id\" = \"user\".\"id\"") != null);
}

test "appendHasNeighbors M2M" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "group",
        .to_column = "id",
        .edge_rel = .m2m,
        .edge_table = "user_group",
        .edge_columns = &[_][]const u8{ "group_id", "user_id" },
        .inverse = false,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try appendHasNeighbors(&b, step, false);
    const result = b.query();

    try testing.expect(std.mem.indexOf(u8, result.sql, "SELECT 1 FROM \"user_group\"") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, "\"user_group\".\"user_id\" = \"user\".\"id\"") != null);
}

test "appendHasNeighborsWith M2M" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "group",
        .to_column = "id",
        .edge_rel = .m2m,
        .edge_table = "user_group",
        .edge_columns = &[_][]const u8{ "group_id", "user_id" },
        .inverse = false,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    const pred = sql.EQ("group.name", .{ .string = "admins" });
    try appendHasNeighborsWith(&b, step, &.{pred}, false);
    const result = b.query();

    try testing.expect(std.mem.indexOf(u8, result.sql, "AND (") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, "\"group\".\"name\" = ?") != null);
    try testing.expectEqual(@as(usize, 1), result.args.len);
    try testing.expectEqualStrings("admins", result.args[0].string);
}

test "appendEdgeCount O2M" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "car",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "car",
        .edge_columns = &[_][]const u8{"owner_id"},
        .inverse = false,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try appendEdgeCount(&b, step);
    const result = b.query();

    try testing.expect(std.mem.indexOf(u8, result.sql, "SELECT COUNT(*)") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, "\"owner_id\" = \"user\".\"id\"") != null);
}

test "appendEdgeCount M2M" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "group",
        .to_column = "id",
        .edge_rel = .m2m,
        .edge_table = "user_group",
        .edge_columns = &[_][]const u8{ "group_id", "user_id" },
        .inverse = false,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try appendEdgeCount(&b, step);
    const result = b.query();

    try testing.expect(std.mem.indexOf(u8, result.sql, "SELECT COUNT(*)") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, "\"user_group\".\"user_id\" = \"user\".\"id\"") != null);
}

test "appendEdgeCount M2O" {
    const step = Step{
        .from_table = "car",
        .from_column = "owner_id",
        .to_table = "user",
        .to_column = "id",
        .edge_rel = .m2o,
        .edge_table = "car",
        .edge_columns = &[_][]const u8{"owner_id"},
        .inverse = false,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try appendEdgeCount(&b, step);
    const result = b.query();

    try testing.expect(std.mem.indexOf(u8, result.sql, "SELECT COUNT(*)") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, "\"user\".\"id\" = \"car\".\"owner_id\"") != null);
}

test "appendSetNeighborsFiltered parenthesizes multi-chunk parent_ids and step.filter against tenant scope" {
    const allocator = testing.allocator;
    const filter_args = [_]sql.Value{ .{ .int = 1 }, .{ .int = 2 } };
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "post",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "post",
        .edge_columns = &[_][]const u8{"author_id"},
        .inverse = false,
        .filter = .{
            .sql = "status = ? OR priority = ?",
            .args = &filter_args,
        },
    };

    const ids = try allocator.alloc(sql.Value, 501);
    defer allocator.free(ids);
    for (ids, 0..) |*v, i| v.* = .{ .int = @intCast(i + 1) };

    var b = sql.Builder.init(allocator, Dialect.postgres);
    defer b.deinit();
    const extra = [_]sql.Predicate{ sql.EQ("tenant_id", .{ .int = 7 }), sql.IsNull("deleted_at") };
    try appendSetNeighborsFiltered(&b, step, ids, &extra);
    const result = b.query();

    // Multi-chunk OR chain must be parenthesised right after WHERE so the
    // trailing AND filter + tenant/soft-delete predicates constrain ALL chunks.
    try testing.expect(std.mem.indexOf(u8, result.sql, "WHERE (\"author_id\" IN (") != null);
    try testing.expect(std.mem.indexOf(u8, result.sql, ")) AND (status = $502 OR priority = $503) AND \"post\".\"tenant_id\" = $504 AND \"post\".\"deleted_at\" IS NULL") != null);
}

test "appendHasNeighbors M2M with soft_delete joins target table without shadowing name" {
    const step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "group",
        .to_column = "id",
        .edge_rel = .m2m,
        .edge_table = "user_group",
        .edge_columns = &[_][]const u8{ "group_id", "user_id" },
        .inverse = false,
    };
    var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try appendHasNeighbors(&b, step, true);
    const result = b.query();

    try testing.expectEqualStrings(
        "SELECT 1 FROM \"user_group\" j INNER JOIN \"group\" ON j.\"group_id\" = \"group\".\"id\" WHERE j.\"user_id\" = \"user\".\"id\" AND \"group\".\"deleted_at\" IS NULL",
        result.sql,
    );
}

test "Pass 25 neighbors: inverse O2O dispatches as fromEdgeOwner and self-ref aliases inner table" {
    // Inverse O2O (FK on source table) must use fromEdgeOwner path.
    const inv_o2o = Step{
        .from_table = "profile",
        .from_column = "id",
        .to_table = "user",
        .to_column = "id",
        .edge_rel = .o2o,
        .edge_table = "profile",
        .edge_columns = &[_][]const u8{"user_id"},
        .inverse = true,
    };
    {
        var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b.deinit();
        try appendHasNeighbors(&b, inv_o2o, false);
        try testing.expectEqualStrings(
            "SELECT 1 FROM \"user\" WHERE \"user\".\"id\" = \"profile\".\"user_id\"",
            b.query().sql,
        );
    }
    {
        var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b.deinit();
        try appendEdgeCount(&b, inv_o2o);
        try testing.expectEqualStrings(
            "(SELECT COUNT(*) FROM \"user\" WHERE \"user\".\"id\" = \"profile\".\"user_id\")",
            b.query().sql,
        );
    }

    // Self-referencing O2M aliases inner table as __t so outer table is never shadowed.
    const self_o2m = Step{
        .from_table = "category",
        .from_column = "id",
        .to_table = "category",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "category",
        .edge_columns = &[_][]const u8{"parent_id"},
        .inverse = false,
    };
    {
        var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b.deinit();
        const pred = sql.EQ("active", .{ .bool = true });
        try appendHasNeighborsWith(&b, self_o2m, &.{pred}, true);
        try testing.expectEqualStrings(
            "SELECT 1 FROM \"category\" __t WHERE __t.\"parent_id\" = \"category\".\"id\" AND __t.\"deleted_at\" IS NULL AND (\"__t\".\"active\" = ?)",
            b.query().sql,
        );
    }
}

test "nested self-ref has_neighbors_with preserves outer qualifiers and avoids __t collisions" {
    const children_step = Step{
        .from_table = "category",
        .from_column = "id",
        .to_table = "category",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "category",
        .edge_columns = &[_][]const u8{"parent_id"},
        .inverse = false,
    };
    const posts_step = Step{
        .from_table = "category",
        .from_column = "id",
        .to_table = "post",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "post",
        .edge_columns = &[_][]const u8{"category_id"},
        .inverse = false,
    };
    const comments_step = Step{
        .from_table = "post",
        .from_column = "id",
        .to_table = "comment",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "comment",
        .edge_columns = &[_][]const u8{"post_id"},
        .inverse = false,
    };
    const orders_step = Step{
        .from_table = "user",
        .from_column = "id",
        .to_table = "order",
        .to_column = "id",
        .edge_rel = .o2m,
        .edge_table = "order",
        .edge_columns = &[_][]const u8{"buyer_id"},
        .inverse = false,
    };

    // 1. 2-hop self_ref -> normal: has(children, has(posts)) correlates post.category_id to __t."id".
    {
        const has_posts = sql.Predicate{ .has_neighbors_with = .{
            .render = appendHasNeighborsWith,
            .step = posts_step,
            .preds = &.{sql.EQ("published", .{ .bool = true })},
            .soft_delete = false,
        } };
        var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b.deinit();
        try appendHasNeighborsWith(&b, children_step, &.{has_posts}, false);
        try testing.expectEqualStrings(
            "SELECT 1 FROM \"category\" __t WHERE __t.\"parent_id\" = \"category\".\"id\" AND (EXISTS (SELECT 1 FROM \"post\" WHERE \"category_id\" = __t.\"id\" AND (\"published\" = ?)))",
            b.query().sql,
        );
    }

    // 2. 2-hop self_ref -> self_ref: has(children, has(children)) uses __t and __t1 without collision.
    {
        const inner_children = sql.Predicate{ .has_neighbors_with = .{
            .render = appendHasNeighborsWith,
            .step = children_step,
            .preds = &.{sql.EQ("active", .{ .bool = true })},
            .soft_delete = true,
        } };
        var sel = try sql.Select(testing.allocator, Dialect.sqlite, &.{.{ .table = null, .name = "id" }});
        defer sel.deinit();
        _ = sel.from(sql.Table("category"));
        _ = try sel.where(.{ .has_neighbors_with = .{
            .render = appendHasNeighborsWith,
            .step = children_step,
            .preds = &.{inner_children},
            .soft_delete = true,
        } });
        const expected =
            "SELECT \"id\" FROM \"category\" WHERE EXISTS (" ++
            "SELECT 1 FROM \"category\" __t WHERE __t.\"parent_id\" = \"category\".\"id\" AND __t.\"deleted_at\" IS NULL AND (" ++
            "EXISTS (SELECT 1 FROM \"category\" __t1 WHERE __t1.\"parent_id\" = __t.\"id\" AND __t1.\"deleted_at\" IS NULL AND (\"__t1\".\"active\" = ?))" ++
            "))";
        try testing.expectEqualStrings(expected, (try sel.query()).sql);
        // Repeated query() resets subquery_alias_seq and stays byte-identical.
        try testing.expectEqualStrings(expected, (try sel.query()).sql);
    }

    // 3. 3-hop self_ref -> normal -> normal: comments correlates to "post"."id", NOT __t."id".
    {
        const has_comments = sql.Predicate{ .has_neighbors_with = .{
            .render = appendHasNeighborsWith,
            .step = comments_step,
            .preds = &.{},
            .soft_delete = false,
        } };
        const has_posts = sql.Predicate{ .has_neighbors_with = .{
            .render = appendHasNeighborsWith,
            .step = posts_step,
            .preds = &.{has_comments},
            .soft_delete = false,
        } };
        var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b.deinit();
        try appendHasNeighborsWith(&b, children_step, &.{has_posts}, false);
        try testing.expectEqualStrings(
            "SELECT 1 FROM \"category\" __t WHERE __t.\"parent_id\" = \"category\".\"id\" AND (" ++
                "EXISTS (SELECT 1 FROM \"post\" WHERE \"category_id\" = __t.\"id\" AND (" ++
                "EXISTS (SELECT 1 FROM \"comment\" WHERE \"post_id\" = \"post\".\"id\")" ++
                ")))",
            b.query().sql,
        );
    }

    // 4. appendQualifiedPred with qualifier="buyer" around .has_neighbors_with correlates to "buyer"."id".
    {
        const has_orders = sql.Predicate{ .has_neighbors_with = .{
            .render = appendHasNeighborsWith,
            .step = orders_step,
            .preds = &.{sql.GT("total", .{ .int = 100 })},
            .soft_delete = false,
        } };
        var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b.deinit();
        try sql.appendQualifiedPred(&b, has_orders, "buyer");
        try testing.expectEqualStrings(
            "EXISTS (SELECT 1 FROM \"order\" WHERE \"buyer_id\" = \"buyer\".\"id\" AND (\"total\" > ?))",
            b.query().sql,
        );
        try testing.expect(b.parent_qual == null);
    }
}

test "appendEdgeCountFiltered qualifies extra_preds on O2M, M2O, M2M, and self-ref" {
    const extra = [_]sql.Predicate{sql.EQ("tenant_id", .{ .int = 7 })};

    // O2M
    {
        const step = Step{
            .from_table = "user",
            .from_column = "id",
            .to_table = "car",
            .to_column = "id",
            .edge_rel = .o2m,
            .edge_table = "car",
            .edge_columns = &[_][]const u8{"owner_id"},
            .inverse = false,
        };
        var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b.deinit();
        try appendEdgeCountFiltered(&b, step, false, &extra);
        try testing.expectEqualStrings(
            "(SELECT COUNT(*) FROM \"car\" WHERE \"owner_id\" = \"user\".\"id\" AND \"car\".\"tenant_id\" = ?)",
            b.query().sql,
        );
        try testing.expectEqual(@as(usize, 1), b.query().args.len);
    }

    // M2O
    {
        const step = Step{
            .from_table = "car",
            .from_column = "id",
            .to_table = "user",
            .to_column = "id",
            .edge_rel = .m2o,
            .edge_table = "car",
            .edge_columns = &[_][]const u8{"owner_id"},
            .inverse = false,
        };
        var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b.deinit();
        try appendEdgeCountFiltered(&b, step, false, &extra);
        try testing.expectEqualStrings(
            "(SELECT COUNT(*) FROM \"user\" WHERE \"user\".\"id\" = \"car\".\"owner_id\" AND \"user\".\"tenant_id\" = ?)",
            b.query().sql,
        );
    }

    // M2M: extra_preds triggers INNER JOIN target table even when soft_delete=false.
    {
        const step = Step{
            .from_table = "user",
            .from_column = "id",
            .to_table = "group",
            .to_column = "id",
            .edge_rel = .m2m,
            .edge_table = "user_group",
            .edge_columns = &[_][]const u8{ "group_id", "user_id" },
            .inverse = false,
        };
        var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b.deinit();
        try appendEdgeCountFiltered(&b, step, false, &extra);
        try testing.expectEqualStrings(
            "(SELECT COUNT(*) FROM \"user_group\" INNER JOIN \"group\" ON \"group\".\"id\" = \"user_group\".\"group_id\" WHERE \"user_group\".\"user_id\" = \"user\".\"id\" AND \"group\".\"tenant_id\" = ?)",
            b.query().sql,
        );
    }

    // Self-ref M2M: aliases inner target as __t and qualifies extra_preds with __t.
    {
        const step = Step{
            .from_table = "user",
            .from_column = "id",
            .to_table = "user",
            .to_column = "id",
            .edge_rel = .m2m,
            .edge_table = "user_friend",
            .edge_columns = &[_][]const u8{ "friend_id", "user_id" },
            .inverse = false,
        };
        var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b.deinit();
        try appendEdgeCountFiltered(&b, step, false, &extra);
        try testing.expectEqualStrings(
            "(SELECT COUNT(*) FROM \"user_friend\" INNER JOIN \"user\" __t ON __t.\"id\" = \"user_friend\".\"friend_id\" WHERE \"user_friend\".\"user_id\" = \"user\".\"id\" AND \"__t\".\"tenant_id\" = ?)",
            b.query().sql,
        );
    }
}

test "Wave2a BUG-13: custom soft_delete_column and appendEdgeCountFilteredOuter correlate cleanly" {
    const extra = [_]sql.Predicate{sql.EQ("tenant_id", .{ .int = 42 })};

    // O2M with custom soft_delete_column + outer_qual
    {
        const step = Step{
            .from_table = "user",
            .from_column = "id",
            .to_table = "car",
            .to_column = "id",
            .edge_rel = .o2m,
            .edge_table = "car",
            .edge_columns = &[_][]const u8{"owner_id"},
            .inverse = false,
            .soft_delete_column = "removed_at",
        };
        var b1 = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b1.deinit();
        try appendHasNeighbors(&b1, step, true);
        try testing.expectEqualStrings(
            "SELECT 1 FROM \"car\" WHERE \"owner_id\" = \"user\".\"id\" AND \"removed_at\" IS NULL",
            b1.query().sql,
        );

        var b2 = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b2.deinit();
        try appendEdgeCountFilteredOuter(&b2, step, true, &extra, "u_alias");
        try testing.expectEqualStrings(
            "(SELECT COUNT(*) FROM \"car\" WHERE \"owner_id\" = \"u_alias\".\"id\" AND \"removed_at\" IS NULL AND \"car\".\"tenant_id\" = ?)",
            b2.query().sql,
        );
    }

    // M2O with outer_qual
    {
        const step = Step{
            .from_table = "car",
            .from_column = "id",
            .to_table = "user",
            .to_column = "id",
            .edge_rel = .m2o,
            .edge_table = "car",
            .edge_columns = &[_][]const u8{"owner_id"},
            .inverse = false,
            .soft_delete_column = "archived_at",
        };
        var b = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b.deinit();
        try appendEdgeCountFilteredOuter(&b, step, true, &.{}, "c_alias");
        try testing.expectEqualStrings(
            "(SELECT COUNT(*) FROM \"user\" WHERE \"user\".\"id\" = \"c_alias\".\"owner_id\" AND \"archived_at\" IS NULL)",
            b.query().sql,
        );
    }

    // M2M with custom soft_delete_column + outer_qual
    {
        const step = Step{
            .from_table = "user",
            .from_column = "id",
            .to_table = "group",
            .to_column = "id",
            .edge_rel = .m2m,
            .edge_table = "user_group",
            .edge_columns = &[_][]const u8{ "group_id", "user_id" },
            .inverse = false,
            .soft_delete_column = "removed_at",
        };
        var b1 = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b1.deinit();
        try appendHasNeighbors(&b1, step, true);
        try testing.expectEqualStrings(
            "SELECT 1 FROM \"user_group\" j INNER JOIN \"group\" ON j.\"group_id\" = \"group\".\"id\" WHERE j.\"user_id\" = \"user\".\"id\" AND \"group\".\"removed_at\" IS NULL",
            b1.query().sql,
        );

        var b2 = sql.Builder.init(testing.allocator, Dialect.sqlite);
        defer b2.deinit();
        try appendEdgeCountFilteredOuter(&b2, step, true, &extra, "u0");
        try testing.expectEqualStrings(
            "(SELECT COUNT(*) FROM \"user_group\" INNER JOIN \"group\" ON \"group\".\"id\" = \"user_group\".\"group_id\" WHERE \"user_group\".\"user_id\" = \"u0\".\"id\" AND \"group\".\"removed_at\" IS NULL AND \"group\".\"tenant_id\" = ?)",
            b2.query().sql,
        );
    }
}
