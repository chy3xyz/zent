const std = @import("std");
const edgeTargetInfo = @import("graph.zig").edgeTargetInfo;
const TypeInfo = @import("graph.zig").TypeInfo;
const FieldInfo = @import("graph.zig").FieldInfo;
const EdgeInfo = @import("graph.zig").EdgeInfo;
const buildEdgeStep = @import("graph.zig").buildEdgeStep;
const columnName = @import("graph.zig").columnName;
const pkColumn = @import("graph.zig").pkColumn;
const softDeleteColumn = @import("graph.zig").softDeleteColumn;
const entity_mod = @import("entity.zig");
const sql = @import("../sql/builder.zig");
const sql_driver = @import("../sql/driver.zig");
const sql_scan = @import("../sql/scan.zig");
const builder_util = @import("builder_util.zig");
const field_suggest = @import("field_suggest.zig");

/// Alias of the windowed total column appended by `paged()` when it folds
/// `COUNT(*) OVER()` into the page query. Reserved: `fillSelectValues` skips
/// it so it never leaks into an entity's `select_values` bag.
const paged_total_alias = "__zent_total";

/// Offset for a 1-based page, clamped to the SQL integer range.
///
/// A page number is caller data, so `(page - 1) * page_size` can overflow
/// `usize` (and a debug build would panic on the multiply, while an
/// out-of-range OFFSET is rejected by some dialects). Mirrors
/// `services/crud_helpers.paginated`'s clamping: `page == 0` is treated as the
/// first page and an overflowing product saturates at `i64` max.
pub fn pageOffset(page: usize, page_size: usize) usize {
    const max_sql_int: usize = @intCast(std.math.maxInt(i64));
    const zero_based = if (page == 0) 0 else page - 1;
    return @min(std.math.mul(usize, zero_based, page_size) catch max_sql_int, max_sql_int);
}

/// Canonical named option bag for `QueryBuilder.apply`.
///
/// Prefer this over an anonymous struct when generating code: every field is
/// discoverable via completion and misspellings are compile errors. Every field
/// is optional (`null` / `false` is a no-op); `where`, `where_entql`, `group_by`
/// and `order_by` append, while `limit` / `offset` overwrite. Comptime-only
/// features (`Select`, `WithEdge`, `joinEdge`, `Aggregate`, `Modify`,
/// `OrderByEdgeCount`, `CursorKeyset`) still call their methods directly.
pub const QueryOptions = struct {
    where: ?[]const sql.Predicate = null,
    where_entql: ?[]const u8 = null,
    order_by: ?[]const sql.Order = null,
    group_by: ?[]const []const u8 = null,
    having: ?sql.Predicate = null,
    limit: ?usize = null,
    offset: ?usize = null,
    distinct: bool = false,
    with_trashed: bool = false,
    for_update: bool = false,
    for_share: bool = false,
    for_update_with: ?sql.Selector.LockOpts = null,
    timeout_ms: ?u32 = null,
    stats: ?*sql_driver.QueryStats = null,
};

/// Callback for `QueryBuilder.Modify` — same shape as interceptor sinks
/// (`?*anyopaque` + fn pointer). Mutate the assembled `*sql.Selector` in
/// place; do not shrink its predicate lists (see design §3).
pub const ModifyFn = *const fn (?*anyopaque, *sql.Selector) anyerror!void;

/// One aggregate expression for `QueryBuilder.Aggregate` (ent
/// `Aggregate(ent.Sum(...))`). `as` is the result alias and the `Scan` DTO
/// field name. Never interpolate user input into `expr`.
///
/// Helpers set `column` + `fn_name` (`"SUM"`, `"COUNT_DISTINCT"`, …).
/// `applyAggregateProjection` dialect-quotes the column and concatenates
/// so MySQL gets `` SUM(`amount`) `` and PG/SQLite get `SUM("amount")` —
/// hardcoded `"col"` would be a string literal on MySQL (unless
/// `ANSI_QUOTES`). Raw `AggExpr{ .expr, .as }` leave `column` null and
/// emit `expr` verbatim. `Sum`/`Avg`/… also quote via `Dialect.quoteIdent`.
pub const AggExpr = struct {
    expr: []const u8 = "",
    as: []const u8,
    /// When non-null with `fn_name`, rendered as `FN(quoted_col)` at apply.
    column: ?[]const u8 = null,
    /// `"SUM"` / `"AVG"` / `"MIN"` / `"MAX"` / `"COUNT_DISTINCT"`.
    fn_name: ?[]const u8 = null,

    pub fn count(comptime as: []const u8) AggExpr {
        return .{ .expr = "COUNT(*)", .as = as };
    }
    pub fn countDistinct(comptime column: []const u8, comptime as: []const u8) AggExpr {
        return .{ .as = as, .column = column, .fn_name = "COUNT_DISTINCT" };
    }
    pub fn sum(comptime column: []const u8, comptime as: []const u8) AggExpr {
        return .{ .as = as, .column = column, .fn_name = "SUM" };
    }
    pub fn avg(comptime column: []const u8, comptime as: []const u8) AggExpr {
        return .{ .as = as, .column = column, .fn_name = "AVG" };
    }
    pub fn min(comptime column: []const u8, comptime as: []const u8) AggExpr {
        return .{ .as = as, .column = column, .fn_name = "MIN" };
    }
    pub fn max(comptime column: []const u8, comptime as: []const u8) AggExpr {
        return .{ .as = as, .column = column, .fn_name = "MAX" };
    }
};

/// Free every row of a `Scan` page (owned strings via `freeDto`), then the
/// list. The list is re-inited empty so a second call is a no-op — same
/// shape as `deinitEntityList` / `deinitRows`.
pub fn deinitScanRows(comptime Row: type, rows: *std.array_list.Managed(Row)) void {
    const allocator = rows.allocator;
    for (rows.items) |*r| sql_scan.freeDto(Row, allocator, r);
    rows.deinit();
    rows.* = std.array_list.Managed(Row).init(allocator);
}

/// Scan an entity row, routing JSON struct fields into a per-entity arena
/// that deinitEntity releases — the same ownership contract as the Create
/// path. Bare (non-entity) scans keep the caller-owned behavior.
fn scanEntity(comptime info: TypeInfo, comptime T: type, allocator: std.mem.Allocator, row: sql_driver.Row) !T {
    if (comptime @hasField(T, "json_arena")) {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer {
            arena.deinit();
            allocator.destroy(arena);
        }
        return sql_scan.scanRowWithArena(T, allocator, row, arena) catch |err| {
            if (err == error.TypeMismatch) explainScanFailure(info, T, row);
            return err;
        };
    }
    return sql_scan.scanRow(T, allocator, row) catch |err| {
        if (err == error.TypeMismatch) explainScanFailure(info, T, row);
        return err;
    };
}

/// Explain a failed row scan in terms of the schema, because `error.TypeMismatch`
/// on its own names neither the table nor the column it came from.
///
/// Emitted at `warn` level, not `err`: the error itself is already returned to
/// the caller, this is the context that error lacks, and the Zig test runner
/// treats a logged error as a test failure (which would make the diagnostic
/// untestable).
///
/// Runs **only on failure** — the happy path pays nothing — and walks the
/// struct's fields against the row to say which one did not fit. The common
/// cause in a schema-over-legacy-DB setup is a NULL in a column the schema
/// declares non-optional, which is reported as exactly that rather than as a
/// bare type mismatch.
/// Capture result columns that are neither schema fields nor `joinEdge`
/// projections into `entity.select_values` (ent `selectValues` / `Value`).
fn fillSelectValues(
    comptime info: TypeInfo,
    alloc: std.mem.Allocator,
    row: sql_driver.Row,
    entity: anytype,
    join_edges: []const JoinEdgeEntry,
) !void {
    if (comptime !@hasField(@TypeOf(entity.*), "select_values")) return;

    var list: std.ArrayListUnmanaged(SelectValues.Entry) = .empty;
    errdefer {
        for (list.items) |*e| {
            alloc.free(e.name);
            switch (e.value) {
                .string => |s| alloc.free(s),
                .bytes => |b| alloc.free(b),
                else => {},
            }
        }
        list.deinit(alloc);
    }

    const n = row.columnCount();
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const name = row.columnName(i);
        if (isSchemaResultColumn(info, name)) continue;
        if (std.mem.eql(u8, name, paged_total_alias)) continue;
        if (isJoinResultAlias(join_edges, name)) continue;
        const name_copy = try alloc.dupe(u8, name);
        errdefer alloc.free(name_copy);
        const value = try readDynamicColumn(row, i, alloc);
        errdefer switch (value) {
            .string => |s| alloc.free(s),
            .bytes => |b| alloc.free(b),
            else => {},
        };
        try list.append(alloc, .{ .name = name_copy, .value = value });
    }
    if (list.items.len == 0) {
        list.deinit(alloc);
        return;
    }
    entity.select_values.entries = try list.toOwnedSlice(alloc);
}

fn isSchemaResultColumn(comptime info: TypeInfo, name: []const u8) bool {
    inline for (info.fields) |f| {
        if (std.mem.eql(u8, f.column_name, name)) return true;
        if (std.mem.eql(u8, f.name, name)) return true;
    }
    return false;
}

fn isJoinResultAlias(join_edges: []const JoinEdgeEntry, name: []const u8) bool {
    for (join_edges) |je| {
        if (std.mem.eql(u8, je.pk_result_alias, name)) return true;
        for (je.scan_map) |m| {
            if (std.mem.eql(u8, m.column, name)) return true;
        }
    }
    return false;
}

fn readDynamicColumn(row: sql_driver.Row, col: usize, allocator: std.mem.Allocator) !sql.Value {
    // Same order as `readAggValue`: int before bool. SQLite stores booleans
    // as 0/1 integers, so a leading `getBool` would swallow every integer
    // column into `.bool`.
    if (row.isNull(col)) return .null;
    if (row.getInt(col)) |v| return .{ .int = v };
    if (row.getFloat(col)) |v| return .{ .float = v };
    if (try row.textDup(allocator, col)) |v| return .{ .string = v };
    if (try row.blobDup(allocator, col)) |v| return .{ .bytes = v };
    return error.TypeMismatch;
}

fn explainScanFailure(comptime info: TypeInfo, comptime T: type, row: sql_driver.Row) void {
    const field_names = @typeInfo(T).@"struct".field_names;
    const field_types = @typeInfo(T).@"struct".field_types;
    var col: usize = 0;
    inline for (field_names, field_types) |fname, ftype| {
        if (comptime sql_scan.isSyntheticField(fname)) continue;
        const idx = col;
        col += 1;
        if (idx >= row.columnCount()) {
            zent_log.warn("zent: scanning table '{s}' failed: the result set has {d} column(s) but field '{s}' needs column {d} ({s})", .{ info.table_name, row.columnCount(), fname, idx + 1, @typeName(ftype) });
            return;
        }
        if (@typeInfo(ftype) == .optional) continue;
        if (row.isNull(idx)) {
            zent_log.warn("zent: table '{s}' column '{s}' is NULL, but field '{s}' ({s}) is not optional — the database allows NULL where the schema does not; make the field Optional()/Nillable(), or fix the column", .{ info.table_name, row.columnName(idx), fname, @typeName(ftype) });
            return;
        }
    }
    // No NULL explains it (and the field types are optional-tolerant), so a
    // value does not fit its field. Find which one: replay the scan field by
    // field in the same order and report the first that throws. Without this
    // the message named no column at all, which left a misaligned projection —
    // e.g. an eager-loaded target read in table order instead of field order —
    // to be found by bisecting the query shape by hand.
    const Scratch = struct {
        var arena: ?*std.heap.ArenaAllocator = null;
    };
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    _ = &Scratch;
    var idx2: usize = 0;
    inline for (field_names, field_types) |fname, ftype| {
        if (comptime sql_scan.isSyntheticField(fname)) continue;
        const col2 = idx2;
        idx2 += 1;
        _ = sql_scan.scanColumn(ftype, arena.allocator(), row, col2, null) catch {
            const col_name = if (col2 < row.columnCount()) row.columnName(col2) else "<past the end>";
            const value = if (col2 < row.columnCount()) (row.getText(col2) orelse "<null>") else "<none>";
            zent_log.warn("zent: scanning table '{s}' failed: column {d} is '{s}' with value '{s}', which field '{s}' ({s}) cannot hold — the projection does not line up with the schema's field order (an eager-loaded target is scanned positionally, so its SELECT list must be the target's columns in field order)", .{ info.table_name, col2 + 1, col_name, value, fname, @typeName(ftype) });
            return;
        };
    }
    zent_log.warn("zent: scanning table '{s}' failed: no NULL found among the {d} projected column(s), so a value does not fit its field's type (check the SELECT projection order against the schema)", .{ info.table_name, row.columnCount() });
}

/// Like `scanEntity` for the name-based (partial projection) scanner. The
/// projection emits physical column names, so the row is matched by
/// `column_name` while values are written back to the Zig `name` fields.
fn entityColumnMaps(comptime info: TypeInfo) [info.fields.len]sql_scan.ColumnMap {
    return comptime blk: {
        var m: [info.fields.len]sql_scan.ColumnMap = undefined;
        for (info.fields, 0..) |f, i| m[i] = .{ .name = f.name, .column = f.column_name };
        break :blk m;
    };
}

fn scanEntityNamedWithPlan(comptime T: type, allocator: std.mem.Allocator, row: sql_driver.Row, plan: *const sql_scan.NamedColumnPlan(T)) !T {
    if (comptime @hasField(T, "json_arena")) {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer {
            arena.deinit();
            allocator.destroy(arena);
        }
        return try sql_scan.scanRowWithPlan(T, allocator, row, plan, arena, false, false);
    }
    return sql_scan.scanRowWithPlan(T, allocator, row, plan, null, false, false);
}

fn scanEntityNamed(comptime info: TypeInfo, comptime T: type, allocator: std.mem.Allocator, row: sql_driver.Row) !T {
    const maps = comptime entityColumnMaps(info);
    const plan = sql_scan.resolveNamedColumns(T, row, &maps);
    return scanEntityNamedWithPlan(T, allocator, row, &plan);
}
const Dialect = @import("../base/dialect.zig").Dialect;
const privacy = @import("../privacy/policy.zig");
const intercept_op = @import("../runtime/hook.zig");
const privacy_op = @import("../runtime/privacy.zig");

/// `PrivacyContext.op` and `QueryView.op` are the same four operations as two
/// distinct enums. Mapped explicitly rather than by ordinal, so adding a
/// member to either one is a compile error instead of a silent
/// reinterpretation.
fn toPrivacyOp(op: intercept_op.Op) privacy_op.Op {
    return switch (op) {
        .create => .create,
        .update => .update,
        .delete => .delete,
        .query => .query,
    };
}
const hook = @import("../runtime/hook.zig");
const intercept = @import("../runtime/intercept.zig");
const zent_log = @import("../base/log.zig");
const Logger = @import("../sql/logger.zig").Logger;
const LogContext = @import("../sql/logger.zig").LogContext;
const nowUs = @import("../sql/logger.zig").nowUs;
const deinitEntity = @import("entity.zig").deinitEntity;
const deinitEntityList = @import("entity.zig").deinitEntityList;
const SelectValues = @import("entity.zig").SelectValues;
const deinitEagerTarget = @import("entity.zig").deinitEagerTarget;
const EntityGen = @import("entity.zig").Entity;
const graph_step = @import("../base/step.zig");
const graph_neighbors = @import("../graph/neighbors.zig");
const explain = @import("../sql/explain.zig");

fn findEdgeInfo(comptime info: TypeInfo, comptime name: []const u8) EdgeInfo {
    for (info.edges) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    @compileError("Edge not found: " ++ name ++ " on " ++ info.name);
}

/// QueryView sink for an eager-loaded target: validates the field against the
/// target schema and collects `field = value` predicates to AND into the
/// neighbor WHERE. `tinfo` is comptime so the field list can be scanned with
/// `inline for` (FieldInfo carries a `type` and cannot be read at runtime).
///
/// Shared by `QueryBuilder.WithEdge` and `client.queryTargets*` so both
/// neighbour readers accept exactly the same interceptor fields.
pub fn EdgeInterceptorSink(comptime tinfo: TypeInfo) type {
    return struct {
        preds: *std.ArrayListUnmanaged(sql.Predicate),
        allocator: std.mem.Allocator,

        fn addEq(sink: *anyopaque, field_name: []const u8, value: sql.Value) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(sink));
            var found = false;
            inline for (tinfo.fields) |f| {
                if (std.mem.eql(u8, f.name, field_name)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                field_suggest.warnUnknownField(tinfo, field_name, "interceptor whereEq");
                return error.UnknownField;
            }
            // Same dedupe rule as every other interceptor sink: the pair,
            // never the column alone (see `sql.eqUnlessPresent`). Without it an
            // interceptor chain that scopes twice emits the duplicated injected
            // predicate that previously made an eager-loaded target query fail
            // with "Column ... is ambiguous".
            try sql.appendEqUnlessPresentUnmanaged(self.preds, self.allocator, columnName(tinfo, field_name), value);
        }
    };
}

/// Append the read-contract predicates that scope a batch of neighbour rows
/// addressed by parent id: soft-delete scope, then the target's privacy
/// policy, then the interceptor chain (multi-tenant rewriting and friends).
///
/// This is the single implementation of "what may an edge-loaded target
/// show?". `QueryBuilder.WithEdge` and `client.queryTargets*` both call it so
/// the two bulk-neighbour readers cannot drift into different security
/// postures again — the divergence that previously left `queryTargets`
/// fail-open while eager loading was fail-closed.
///
/// `op` is what the privacy policy and the interceptors see, so a raw
/// UPDATE/DELETE can scope itself with the same fragment a SELECT uses
/// (`zent.scope`).
///
/// Errors: `PrivacyDenied` when the target carries a policy but no context
/// was supplied (fail-closed), `InterceptFailed` when the chain rejects.
pub const HasScopeBuf = struct {
    slices: std.ArrayListUnmanaged([]sql.Predicate) = .empty,
    nodes: std.ArrayListUnmanaged(*sql.Predicate) = .empty,

    pub fn deinit(self: *HasScopeBuf, allocator: std.mem.Allocator) void {
        for (self.slices.items) |sl| allocator.free(sl);
        self.slices.deinit(allocator);
        for (self.nodes.items) |nd| allocator.destroy(nd);
        self.nodes.deinit(allocator);
    }
};

fn containsHasNeighbors(pred: sql.Predicate) bool {
    return switch (pred) {
        .has_neighbors_with => true,
        .and_ => |pair| containsHasNeighbors(pair.left.*) or containsHasNeighbors(pair.right.*),
        .or_ => |pair| containsHasNeighbors(pair.left.*) or containsHasNeighbors(pair.right.*),
        .not_ => |inner| containsHasNeighbors(inner.*),
        else => false,
    };
}

/// Enforce target-table privacy policies and query interceptors inside
/// `.has_neighbors_with` EXISTS predicates (`WhereEntQL("has(...)" /
/// "not_has(...)")` and typed `Has<Edge>With(...)`), recursing into
/// compound trees and multi-hop `has(a, has(b))`. Temporary slices/nodes
/// live in `buf` for the duration of SQL generation only — never handed
/// to `entql.deinitPred`, so policy-owned slices are never freed.
///
/// Shared by `QueryBuilder`, `UpdateBuilder`, `DeleteBuilder`, and
/// `BulkDeleteBuilder` so every WHERE path enforces target-table read scope.
fn mapTargetColumn(comptime target: TypeInfo, name: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, name, '.') != null) return name;
    inline for (target.fields) |f| {
        if (std.mem.eql(u8, f.name, name)) return f.column_name;
    }
    return name;
}

/// Rewrite any column-bearing predicate addressing a target entity's API field
/// name (`StorageKey` mismatch) to its physical `column_name`. Allocates new
/// nodes into `nodes` only for compound `.and_`/`.or_`/`.not_` predicates.
fn rewriteTargetPred(
    comptime target: TypeInfo,
    allocator: std.mem.Allocator,
    pred: sql.Predicate,
    nodes: *std.ArrayListUnmanaged(*sql.Predicate),
) std.mem.Allocator.Error!sql.Predicate {
    return switch (pred) {
        .eq => |op| .{ .eq = .{ .column = mapTargetColumn(target, op.column), .value = op.value } },
        .ne => |op| .{ .ne = .{ .column = mapTargetColumn(target, op.column), .value = op.value } },
        .gt => |op| .{ .gt = .{ .column = mapTargetColumn(target, op.column), .value = op.value } },
        .lt => |op| .{ .lt = .{ .column = mapTargetColumn(target, op.column), .value = op.value } },
        .gte => |op| .{ .gte = .{ .column = mapTargetColumn(target, op.column), .value = op.value } },
        .lte => |op| .{ .lte = .{ .column = mapTargetColumn(target, op.column), .value = op.value } },
        .like => |op| .{ .like = .{ .column = mapTargetColumn(target, op.column), .value = op.value } },
        .eq_fold => |op| .{ .eq_fold = .{ .column = mapTargetColumn(target, op.column), .value = op.value } },
        .like_escaped => |op| .{ .like_escaped = .{
            .column = mapTargetColumn(target, op.column),
            .needle = op.needle,
            .escape = op.escape,
            .mode = op.mode,
            .fold = op.fold,
        } },
        .in => |op| .{ .in = .{ .column = mapTargetColumn(target, op.column), .values = op.values } },
        .not_in => |op| .{ .not_in = .{ .column = mapTargetColumn(target, op.column), .values = op.values } },
        .or_in => |op| .{ .or_in = .{ .column = mapTargetColumn(target, op.column), .chunks = op.chunks } },
        .vector_distance => |op| .{ .vector_distance = .{
            .column = mapTargetColumn(target, op.column),
            .op = op.op,
            .value = op.value,
            .cmp = op.cmp,
            .threshold = op.threshold,
        } },
        .in_subquery => |op| .{ .in_subquery = .{ .column = mapTargetColumn(target, op.column), .sql = op.sql } },
        .in_select => |op| .{ .in_select = .{
            .column = mapTargetColumn(target, op.column),
            .table = op.table,
            .select_column = op.select_column,
            .preds = op.preds,
        } },
        .is_null => |col| .{ .is_null = mapTargetColumn(target, col) },
        .is_not_null => |col| .{ .is_not_null = mapTargetColumn(target, col) },
        .and_ => |pair| blk: {
            const left_rw = try rewriteTargetPred(target, allocator, pair.left.*, nodes);
            const right_rw = try rewriteTargetPred(target, allocator, pair.right.*, nodes);
            const left_node = try allocator.create(sql.Predicate);
            {
                errdefer allocator.destroy(left_node);
                left_node.* = left_rw;
                try nodes.append(allocator, left_node);
            }
            const right_node = try allocator.create(sql.Predicate);
            {
                errdefer allocator.destroy(right_node);
                right_node.* = right_rw;
                try nodes.append(allocator, right_node);
            }
            break :blk .{ .and_ = .{ .left = left_node, .right = right_node } };
        },
        .or_ => |pair| blk: {
            const left_rw = try rewriteTargetPred(target, allocator, pair.left.*, nodes);
            const right_rw = try rewriteTargetPred(target, allocator, pair.right.*, nodes);
            const left_node = try allocator.create(sql.Predicate);
            {
                errdefer allocator.destroy(left_node);
                left_node.* = left_rw;
                try nodes.append(allocator, left_node);
            }
            const right_node = try allocator.create(sql.Predicate);
            {
                errdefer allocator.destroy(right_node);
                right_node.* = right_rw;
                try nodes.append(allocator, right_node);
            }
            break :blk .{ .or_ = .{ .left = left_node, .right = right_node } };
        },
        .not_ => |inner| blk: {
            const inner_rw = try rewriteTargetPred(target, allocator, inner.*, nodes);
            const inner_node = try allocator.create(sql.Predicate);
            {
                errdefer allocator.destroy(inner_node);
                inner_node.* = inner_rw;
                try nodes.append(allocator, inner_node);
            }
            break :blk .{ .not_ = inner_node };
        },
        else => pred,
    };
}

pub fn scopeHasNeighborsPred(
    comptime infos: []const TypeInfo,
    allocator: std.mem.Allocator,
    pred: sql.Predicate,
    buf: *HasScopeBuf,
    privacy_ctx: ?privacy.PrivacyContext,
    interceptors: ?*intercept.InterceptorChain,
) !sql.Predicate {
    if (!containsHasNeighbors(pred)) return pred;
    return switch (pred) {
        .has_neighbors_with => |h| blk: {
            var combined: std.ArrayListUnmanaged(sql.Predicate) = .empty;
            errdefer combined.deinit(allocator);
            var matched_target = false;
            inline for (infos) |ti| {
                if (!matched_target and std.mem.eql(u8, ti.table_name, h.step.to_table)) {
                    for (h.preds) |child| {
                        const scoped_child = try scopeHasNeighborsPred(infos, allocator, child, buf, privacy_ctx, interceptors);
                        const mapped_child = try rewriteTargetPred(ti, allocator, scoped_child, &buf.nodes);
                        try combined.append(allocator, mapped_child);
                    }
                    // `h.soft_delete` already carries the target's soft-delete
                    // filter inside `appendHasNeighborsWith`; pass
                    // `with_trashed = true` here so `deleted_at IS NULL` is
                    // not emitted twice.
                    try appendTargetScopePreds(
                        ti,
                        &combined,
                        allocator,
                        privacy_ctx,
                        interceptors,
                        true,
                        .query,
                    );
                    matched_target = true;
                }
            }
            if (!matched_target) {
                for (h.preds) |child| {
                    const scoped_child = try scopeHasNeighborsPred(infos, allocator, child, buf, privacy_ctx, interceptors);
                    try combined.append(allocator, scoped_child);
                }
            }
            if (combined.items.len == 0) {
                combined.deinit(allocator);
                break :blk pred;
            }
            const slice = try combined.toOwnedSlice(allocator);
            {
                errdefer allocator.free(slice);
                try buf.slices.append(allocator, slice);
            }
            var copy = h;
            copy.preds = slice;
            break :blk .{ .has_neighbors_with = copy };
        },
        .and_ => |pair| blk: {
            const left_scoped = try scopeHasNeighborsPred(infos, allocator, pair.left.*, buf, privacy_ctx, interceptors);
            const right_scoped = try scopeHasNeighborsPred(infos, allocator, pair.right.*, buf, privacy_ctx, interceptors);
            const left_node = try allocator.create(sql.Predicate);
            {
                errdefer allocator.destroy(left_node);
                left_node.* = left_scoped;
                try buf.nodes.append(allocator, left_node);
            }
            const right_node = try allocator.create(sql.Predicate);
            {
                errdefer allocator.destroy(right_node);
                right_node.* = right_scoped;
                try buf.nodes.append(allocator, right_node);
            }
            break :blk .{ .and_ = .{ .left = left_node, .right = right_node } };
        },
        .or_ => |pair| blk: {
            const left_scoped = try scopeHasNeighborsPred(infos, allocator, pair.left.*, buf, privacy_ctx, interceptors);
            const right_scoped = try scopeHasNeighborsPred(infos, allocator, pair.right.*, buf, privacy_ctx, interceptors);
            const left_node = try allocator.create(sql.Predicate);
            {
                errdefer allocator.destroy(left_node);
                left_node.* = left_scoped;
                try buf.nodes.append(allocator, left_node);
            }
            const right_node = try allocator.create(sql.Predicate);
            {
                errdefer allocator.destroy(right_node);
                right_node.* = right_scoped;
                try buf.nodes.append(allocator, right_node);
            }
            break :blk .{ .or_ = .{ .left = left_node, .right = right_node } };
        },
        .not_ => |inner| blk: {
            const scoped_inner = try scopeHasNeighborsPred(infos, allocator, inner.*, buf, privacy_ctx, interceptors);
            const node = try allocator.create(sql.Predicate);
            {
                errdefer allocator.destroy(node);
                node.* = scoped_inner;
                try buf.nodes.append(allocator, node);
            }
            break :blk .{ .not_ = node };
        },
        else => pred,
    };
}

pub fn appendTargetScopePreds(
    comptime target_info: TypeInfo,
    preds: *std.ArrayListUnmanaged(sql.Predicate),
    allocator: std.mem.Allocator,
    privacy_ctx: ?privacy.PrivacyContext,
    interceptors: ?*intercept.InterceptorChain,
    with_trashed: bool,
    op: intercept_op.Op,
) !void {
    if (target_info.soft_delete and !with_trashed) {
        try preds.append(allocator, sql.IsNull(comptime softDeleteColumn(target_info)));
    }

    if (target_info.policy) |policy| {
        var ctx = privacy_ctx orelse return error.PrivacyDenied;
        ctx.op = toPrivacyOp(op);
        const decision_set = policy.eval(ctx);
        if (decision_set.decision == .deny) return error.PrivacyDenied;
        for (decision_set.getFilters()) |opaque_ptr| {
            const pred: *const sql.Predicate = @ptrCast(@alignCast(opaque_ptr));
            try preds.append(allocator, pred.*);
        }
    }

    if (interceptors) |chain| {
        const Sink = EdgeInterceptorSink(target_info);
        var sink = Sink{ .preds = preds, .allocator = allocator };
        var view = intercept.QueryView{
            .op = op,
            .table_name = target_info.table_name,
            .sink = &sink,
            .add_eq_fn = Sink.addEq,
        };
        chain.run(&view) catch return error.InterceptFailed;
    }
}

fn splitEdgePath(path: []const u8) struct { head: []const u8, rest: []const u8 } {
    if (std.mem.indexOfScalar(u8, path, '.')) |dot| {
        return .{ .head = path[0..dot], .rest = path[dot + 1 ..] };
    }
    return .{ .head = path, .rest = "" };
}

/// Convert an entity primary key to a SQL value, supporting numeric (i64)
/// and textual (uuid) keys.
fn idValue(id: anytype) sql.Value {
    const T = @TypeOf(id);
    return if (comptime T == i64)
        .{ .int = id }
    else if (comptime T == []const u8 or T == [:0]const u8)
        .{ .string = id }
    else
        @compileError("Unsupported primary key type: " ++ @typeName(T));
}

/// Eager-load one or two levels of edges for a set of parent entities.
/// A dot path (`"posts.comments"`) recurses once into the loaded targets;
/// the terminal target type has no edges container, so deeper paths are a
/// compile error.
fn loadEdgePath(
    comptime infos: []const TypeInfo,
    comptime ParentInfo: TypeInfo,
    comptime ParentEntity: type,
    /// Temporary query-assembly and grouping buffers (`parent_id_values`,
    /// `sql.Builder`, `extra_preds`, the parent-id `HashMap`, temp lists,
    /// temp textual keys, and recursion pointer lists). Always the builder's
    /// general allocator so arena-backed `AllIn`/`FirstIn`/`OnlyIn` calls do
    /// not strand transient scratch in the caller's arena.
    scratch_alloc: std.mem.Allocator,
    /// Owns the retained eager-loaded targets (`TargetEntity` strings,
    /// `json_arena`, and the final slices attached to `e.edges`).
    row_alloc: std.mem.Allocator,
    driver: sql_driver.Driver,
    execution_context: sql_driver.ExecutionContext,
    /// Parents addressed by pointer: the loaded edge slices are written back
    /// into these elements, so a copy would silently lose them.
    entities: []const *ParentEntity,
    path: []const u8,
    privacy_ctx: ?privacy.PrivacyContext,
    interceptors: ?*intercept.InterceptorChain,
    with_trashed: bool,
) !void {
    if (entities.len == 0 or path.len == 0) return;
    const split = splitEdgePath(path);

    // Support both integer and textual (uuid) primary keys: the neighbor map
    // and __fk read are selected at compile time.
    const IdType = @FieldType(ParentEntity, ParentInfo.pk_field);

    inline for (ParentInfo.edges) |edge| {
        if (std.mem.eql(u8, edge.name, split.head)) {
            const target_info = comptime edgeTargetInfo(infos, ParentInfo, edge);
            // Target type mirrors the parent's edges field: LightEntity for
            // the first level (so nesting can continue), PlainFields for the
            // terminal level.
            const EdgeFieldType = @FieldType(@FieldType(ParentEntity, "edges"), edge.name);
            const TargetEntity = @typeInfo(@typeInfo(EdgeFieldType).optional.child).pointer.child;
            const step = comptime buildEdgeStep(edge, ParentInfo, target_info);
            const MapT = if (comptime IdType == i64)
                std.AutoHashMap(i64, std.ArrayListUnmanaged(TargetEntity))
            else if (comptime IdType == []const u8 or IdType == [:0]const u8)
                std.StringHashMap(std.ArrayListUnmanaged(TargetEntity))
            else
                @compileError("Unsupported primary key type for edges: " ++ @typeName(IdType));

            var parent_id_values = try scratch_alloc.alloc(sql.Value, entities.len);
            defer scratch_alloc.free(parent_id_values);
            for (entities, 0..) |e, i| {
                parent_id_values[i] = idValue(@field(e.*, ParentInfo.pk_field));
            }

            var b = try sql.Builder.initCapacity(scratch_alloc, 256, 8, driver.dialect());
            defer b.deinit();

            // Eager-loaded neighbors honor the same read contract as the
            // parent query: soft-delete scope, privacy policy filters, and
            // registered interceptors (e.g. multi-tenant rewriting). They are
            // ANDed into the neighbor WHERE before any per-parent limit, so a
            // trashed or foreign-tenant row cannot consume a limit slot.
            // The contract itself lives in `appendTargetScopePreds` so
            // `client.queryTargets*` applies the identical set.
            var extra_preds = std.ArrayListUnmanaged(sql.Predicate).empty;
            defer extra_preds.deinit(scratch_alloc);
            try appendTargetScopePreds(target_info, &extra_preds, scratch_alloc, privacy_ctx, interceptors, with_trashed, .query);

            graph_neighbors.appendSetNeighborsFiltered(&b, step, parent_id_values, extra_preds.items) catch |err| {
                return if (err == error.OutOfMemory) error.OutOfMemory else error.BuildFailed;
            };
            const qr = b.query();

            var rows = try driver.queryCtx(&execution_context, qr.sql, qr.args);
            defer rows.deinit();

            var map = MapT.init(scratch_alloc);
            // The map owns every scanned target until the transfer loop below
            // hands a parent its slice. `deinit` on a list releases only the
            // buffer, so whatever is still in a list here — a failure before
            // the transfer, or a parent the transfer loop never reached — has
            // to be freed item by item first. The transfer loop empties the
            // lists it has already handed over, so nothing is released twice.
            defer {
                var it = map.iterator();
                while (it.next()) |entry| {
                    if (comptime IdType != i64) scratch_alloc.free(entry.key_ptr.*);
                    for (entry.value_ptr.items) |*item| deinitEagerTarget(infos, target_info, item, row_alloc);
                    entry.value_ptr.deinit(scratch_alloc);
                }
                map.deinit();
            }

            // `__fk` sits at a fixed offset for every row of this result set —
            // resolve it once on the first row rather than re-scanning names.
            var cached_fk_idx: ?usize = null;
            while (rows.next()) |row| {
                // Eager-loaded targets get the same arena-based JSON ownership
                // contract as full entities (`deinitEagerTarget` releases it
                // here, `deinitEntityEdges` once it is in an edge slice).
                var target = if (comptime @hasField(TargetEntity, "json_arena")) blk: {
                    const arena = try row_alloc.create(std.heap.ArenaAllocator);
                    arena.* = std.heap.ArenaAllocator.init(row_alloc);
                    errdefer {
                        arena.deinit();
                        row_alloc.destroy(arena);
                    }
                    break :blk sql_scan.scanRowWithArena(TargetEntity, row_alloc, row, arena) catch |err| {
                        if (err == error.TypeMismatch) explainScanFailure(target_info, TargetEntity, row);
                        return err;
                    };
                } else sql_scan.scanRow(TargetEntity, row_alloc, row) catch |err| {
                    if (err == error.TypeMismatch) explainScanFailure(target_info, TargetEntity, row);
                    return err;
                };
                // The scanned target — its duplicated strings and the arena
                // above — belongs to this frame until the append below hands
                // it to the map's list. Nothing else owns it across the
                // `getOrPut` / `append` failures in between, so the guard
                // travels with the iteration.
                errdefer deinitEagerTarget(infos, target_info, &target, row_alloc);

                const fk_idx = cached_fk_idx orelse blk: {
                    const idx = sql_scan.findColumnIndex(row, "__fk") orelse return error.MissingColumn;
                    cached_fk_idx = idx;
                    break :blk idx;
                };
                const parent_id: IdType = if (comptime IdType == i64)
                    row.getInt(fk_idx) orelse return error.TypeMismatch
                else blk: {
                    const text = row.getText(fk_idx) orelse return error.TypeMismatch;
                    break :blk try scratch_alloc.dupe(u8, text);
                };

                // A textual key is a second owned value: the map stores the
                // slice as the key rather than copying it, so the dupe belongs
                // to this frame until `getOrPut` decides. An integer key owns
                // nothing. The guard is scoped to the block, so a failure of
                // the append after it cannot double free the key — the map has
                // taken it (new insert) or the `found_existing` branch below
                // has freed it.
                var gop = blk: {
                    errdefer {
                        if (comptime IdType != i64) scratch_alloc.free(parent_id);
                    }
                    break :blk try map.getOrPut(parent_id);
                };
                if (gop.found_existing) {
                    if (comptime IdType != i64) scratch_alloc.free(parent_id);
                } else {
                    gop.value_ptr.* = std.ArrayListUnmanaged(TargetEntity).empty;
                }
                try gop.value_ptr.append(scratch_alloc, target);
            }
            if (rows.nextError()) |e| return e;

            for (entities, 0..) |e, ei| {
                const pk = @field(e.*, ParentInfo.pk_field);
                if (map.getPtr(pk)) |list| {
                    var has_later_same_pk = false;
                    for (entities[ei + 1 ..]) |other| {
                        if (@field(other.edges, edge.name) != null) continue;
                        const other_pk = @field(other.*, ParentInfo.pk_field);
                        const same = if (comptime IdType == i64)
                            pk == other_pk
                        else
                            std.mem.eql(u8, pk, other_pk);
                        if (same) {
                            has_later_same_pk = true;
                            break;
                        }
                    }
                    if (@field(e.edges, edge.name) == null) {
                        if (has_later_same_pk) {
                            const slice = try row_alloc.alloc(TargetEntity, list.items.len);
                            var copied: usize = 0;
                            errdefer {
                                for (slice[0..copied]) |*item| deinitEagerTarget(infos, target_info, item, row_alloc);
                                row_alloc.free(slice);
                            }
                            for (list.items, 0..) |item, idx| {
                                slice[idx] = try entity_mod.ownedCopy(infos, target_info, row_alloc, item);
                                copied += 1;
                            }
                            @field(e.edges, edge.name) = slice;
                        } else {
                            const slice = try row_alloc.dupe(TargetEntity, list.items);
                            @field(e.edges, edge.name) = slice;
                            // Ownership of the items moved into the edge slice; empty
                            // the list so the teardown above cannot free them again.
                            list.deinit(scratch_alloc);
                            list.* = .empty;
                        }
                    } else if (!has_later_same_pk) {
                        // Already loaded by an earlier `WithEdge` (e.g. sibling
                        // nested paths `posts.comments` + `posts.tags`): keep the
                        // existing slice (and any nested edges already attached to
                        // it) and release the duplicate items fetched here.
                        for (list.items) |*item| deinitEagerTarget(infos, target_info, item, row_alloc);
                        list.deinit(scratch_alloc);
                        list.* = .empty;
                    }
                }
            }

            // Recurse one level into the loaded targets. The terminal
            // eager-load target (PlainFields) carries no edges container;
            // the comptime guard stops its instantiation from being
            // analyzed (a third nesting level stays a compile error).
            // Recurse one level into the loaded targets. Every level-1 target
            // goes into one pointer list so the next level is a single query;
            // recursing per parent issued one query per parent (N+1).
            if (comptime @hasField(TargetEntity, "edges")) {
                if (split.rest.len > 0) {
                    var next: std.ArrayListUnmanaged(*TargetEntity) = .empty;
                    defer next.deinit(scratch_alloc);
                    for (entities) |e| {
                        if (@field(e.edges, edge.name)) |items| {
                            try next.ensureUnusedCapacity(scratch_alloc, items.len);
                            for (items) |*t| next.appendAssumeCapacity(t);
                        }
                    }
                    if (next.items.len > 0) {
                        try loadEdgePath(infos, target_info, TargetEntity, scratch_alloc, row_alloc, driver, execution_context, next.items, split.rest, privacy_ctx, interceptors, with_trashed);
                    }
                }
            }
            return;
        }
    }
    return error.InvalidEdge;
}

/// How `WithEdgeOptions` joins an eager-loaded edge.
///
/// This kind *filters* the parent query (the `.inner` shape is a schema-aware
/// EXISTS) and the target itself arrives through the second eager-load query.
/// The controlled JOIN is a different feature with different machinery: see
/// `JoinEdgeKind` / `QueryBuilder.joinEdge`, which JOINs the target into the
/// parent statement, materialises it in one round trip, and keeps only this
/// enum's inner/left vocabulary — the two are deliberately not folded
/// together (design §5).
pub const EdgeJoinKind = enum {
    /// Keep parents with no matching edge targets (edge slice stays null).
    left,
    /// Filter the parent query with a schema-aware EXISTS subquery so only
    /// parents with at least one edge target are returned. SQL LIMIT then
    /// applies after the filter — no limit skew.
    inner,
};

/// Controls when the parent LIMIT applies relative to edge filtering.
pub const EdgeLimitMode = enum {
    /// LIMIT in the parent SQL (default).
    before_edges,
    /// With `.inner` joins the EXISTS filter runs in SQL, so LIMIT already
    /// applies after the edge filter — this flag documents that intent.
    /// With `.left` joins edge loading never changes the parent set, so
    /// this mode is a no-op.
    after_edges,
};

/// Options for `QueryBuilder.WithEdgeOptions`.
pub const WithEdgeOpts = struct {
    join: EdgeJoinKind = .left,
    limit_mode: EdgeLimitMode = .before_edges,
};

const WithEdgeEntry = struct {
    path: []const u8,
    opts: WithEdgeOpts,
};

/// How `joinEdge` joins an edge target into the parent query. Type-level
/// whitelist: right/full joins are not representable, and the fan-out kinds
/// (o2m/m2m) are rejected at comptime before this enum is ever consulted —
/// a join that multiplies rows under LIMIT is exactly what v1 refuses (see
/// `joinEdge`).
pub const JoinEdgeKind = enum {
    /// Drop parent rows with no matching target.
    inner,
    /// Keep them; the eager edge field stays null.
    left,
};

/// Options for `QueryBuilder.joinEdge`.
pub const JoinEdgeOpts = struct {
    /// Predicates over the **target** entity, ANDed into the statement. Every
    /// column-bearing shape must address the target (API field name or
    /// physical column); raw fragments pass through unvalidated — anything
    /// else answers `error.UnknownField` from `joinEdge`.
    where: ?[]const sql.Predicate = null,
    /// Target fields to project; `null` = all, in field order. The target's
    /// primary key is always projected: it is what a LEFT JOIN's match
    /// detection reads. Unknown names answer `error.UnknownField`.
    select: ?[]const []const u8 = null,
    /// SQL alias for the joined table; defaults to the edge name, which is
    /// also what disambiguates a self-join.
    alias: ?[]const u8 = null,
};

/// The comptime admission predicate of `joinEdge`: the same test
/// `addEdgeFields` (codegen/graph.zig) applies before injecting a FK column —
/// the FK lives in the outer table, so a join matches at most one target row
/// per outer row and `Limit`/`Offset`/`Page`/`Cursor*` semantics do not move.
fn joinEdgeAdmissible(comptime edge: EdgeInfo) bool {
    return edge.kind == .from and (edge.relation == .m2o or edge.relation == .o2o);
}

/// Whether `name` can address a column of a joinEdge's target: the target's
/// API field name, its physical column name (`StorageKey`), or a
/// caller-qualified `t.col` — a dotted name carries its own table, exactly as
/// `sql.appendQualifiedPred` treats it, so it is not second-guessed here.
fn joinEdgeColumnKnown(comptime target: TypeInfo, name: []const u8) bool {
    if (std.mem.indexOfScalar(u8, name, '.') != null) return true;
    inline for (target.fields) |f| {
        if (std.mem.eql(u8, f.name, name) or std.mem.eql(u8, f.column_name, name)) return true;
    }
    return false;
}

/// The first column identifier in `pred` that addresses nothing the joinEdge
/// target has, or `null` when every column-bearing predicate addresses it.
/// Shape-for-shape the `hasWithPredOffender` walk (codegen/predicate.zig —
/// private there, so this is the joinEdge-scoped twin, kept to the same
/// prong list on purpose): fragments carrying their own SQL (`raw`,
/// `raw_args`, subqueries, function-generated EXISTS) are not second-guessed,
/// and `.has_neighbors_with` addresses its own target one hop further.
fn joinEdgePredOffender(comptime target: TypeInfo, pred: sql.Predicate) ?[]const u8 {
    switch (pred) {
        .eq, .ne, .gt, .lt, .gte, .lte, .like, .eq_fold => |op| {
            if (!joinEdgeColumnKnown(target, op.column)) return op.column;
        },
        .in, .not_in => |op| {
            if (!joinEdgeColumnKnown(target, op.column)) return op.column;
        },
        .or_in => |op| {
            if (!joinEdgeColumnKnown(target, op.column)) return op.column;
        },
        .like_escaped => |op| {
            if (!joinEdgeColumnKnown(target, op.column)) return op.column;
        },
        // Checked like `.like_escaped`: a distance predicate's column is a
        // plain name, so it gets the same validation the other name-bearing
        // prongs do (the twin of `hasWithPredOffender`'s arm).
        .vector_distance => |op| {
            if (!joinEdgeColumnKnown(target, op.column)) return op.column;
        },
        .is_null, .is_not_null => |column| {
            if (!joinEdgeColumnKnown(target, column)) return column;
        },
        .in_subquery => |op| {
            if (!joinEdgeColumnKnown(target, op.column)) return op.column;
        },
        .and_ => |op| {
            if (joinEdgePredOffender(target, op.left.*)) |column| return column;
            if (joinEdgePredOffender(target, op.right.*)) |column| return column;
        },
        .or_ => |op| {
            if (joinEdgePredOffender(target, op.left.*)) |column| return column;
            if (joinEdgePredOffender(target, op.right.*)) |column| return column;
        },
        .not_ => |inner| return joinEdgePredOffender(target, inner.*),
        .in_select => |op| {
            if (!joinEdgeColumnKnown(target, op.column)) return op.column;
        },
        .not_has_edge,
        .raw,
        .raw_args,
        .exists_subquery,
        .exists_fn,
        .not_exists_fn,
        .has_neighbors_with,
        .has_edge,
        => {},
    }
    return null;
}

/// Builder-side record of one `joinEdge` call. Everything the assembly and
/// the loader need is resolved here, where the edge is comptime — the two
/// consumers below run on runtime entries and cannot re-derive a
/// `TypeInfo` from a runtime edge name.
const JoinEdgeEntry = struct {
    /// The comptime call-site string (static storage).
    edge_name: []const u8,
    kind: JoinEdgeKind,
    /// SQL alias: `opts.alias` or the edge name. Owned.
    alias: []u8,
    /// Target table (static schema string) and the two join columns
    /// (target PK, source FK — both static).
    target_table: []const u8,
    target_pk_column: []const u8,
    source_fk_column: []const u8,
    /// Physical columns projected from the target, in target field order
    /// (the `select` subset plus the primary key). Elements are static; the
    /// slice is owned.
    target_columns: []const []const u8,
    /// Name-based scanner map, parallel to `target_columns`:
    /// Zig field name -> result-set alias `<alias>__<column>` (owned strings).
    scan_map: []const sql_scan.ColumnMap,
    /// Result-set alias of the target's primary key (LEFT-join match probe).
    pk_result_alias: []const u8,
    /// Column index of `pk_result_alias` in the result set, filled on the
    /// first `loadJoinedEdges` call and reused for every subsequent row —
    /// the projection is fixed for the life of the query.
    cached_pk_idx: ?usize = null,
    /// Caller `where` predicates, owned shallow copies (the caller's slice
    /// may be a temporary, mirroring what `Where` copies into
    /// `self.predicates`).
    preds: std.ArrayListUnmanaged(sql.Predicate),
    /// Every heap string this entry allocated (the alias and each
    /// `<alias>__<column>` result name) — `alias` is `owned_strings[0]`, so
    /// this one loop is the whole release.
    owned_strings: std.ArrayListUnmanaged([]u8),
    /// Heap-allocated compound predicate nodes from `rewriteTargetPred`.
    owned_pred_nodes: std.ArrayListUnmanaged(*sql.Predicate) = .empty,

    fn deinitStrings(entry: *JoinEdgeEntry, allocator: std.mem.Allocator) void {
        for (entry.owned_strings.items) |s| allocator.free(s);
        entry.owned_strings.deinit(allocator);
        for (entry.owned_pred_nodes.items) |n| allocator.destroy(n);
        entry.owned_pred_nodes.deinit(allocator);
    }

    fn deinit(entry: *JoinEdgeEntry, allocator: std.mem.Allocator) void {
        allocator.free(entry.target_columns);
        allocator.free(entry.scan_map);
        entry.deinitStrings(allocator);
        entry.preds.deinit(allocator);
    }
};

fn deinitJoinEdges(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged(JoinEdgeEntry)) void {
    for (list.items) |*entry| entry.deinit(allocator);
    list.deinit(allocator);
    list.* = .empty;
}

const TargetScopeError = error{ OutOfMemory, PrivacyDenied, InterceptFailed };

const PendingEdgeCount = struct {
    order_idx: usize,
    step: graph_step.Step,
    desc: bool,
    collect_scope: *const fn (
        preds: *std.ArrayListUnmanaged(sql.Predicate),
        allocator: std.mem.Allocator,
        privacy_ctx: ?privacy.PrivacyContext,
        interceptors: ?*intercept.InterceptorChain,
        with_trashed: bool,
        op: intercept_op.Op,
    ) TargetScopeError!void,
};

const ResolvedEdgeCount = struct {
    step: graph_step.Step,
    preds: std.ArrayListUnmanaged(sql.Predicate) = .empty,
};

const ActiveEdgeCountCtx = struct {
    items: []const ResolvedEdgeCount,
    cursor: usize = 0,
    outer_qual: ?[]const u8 = null,
};

threadlocal var active_edge_count_ctx: ?*ActiveEdgeCountCtx = null;

fn renderActiveEdgeCount(b: *sql.Builder) anyerror!void {
    const ctx = active_edge_count_ctx orelse return error.BuildFailed;
    if (ctx.items.len == 0) return error.BuildFailed;
    const idx = ctx.cursor % ctx.items.len;
    ctx.cursor += 1;
    const item = ctx.items[idx];
    try graph_neighbors.appendEdgeCountFilteredOuter(b, item.step, false, item.preds.items, ctx.outer_qual);
}

/// Function-scoped storage for composite keyset cursor predicate nodes
/// (`sql.Or`/`sql.And` hold `*const Predicate` pointers that must outlive
/// `selector.takeQuery()`).
const CursorPredStorage = struct {
    col_cmp: sql.Predicate = undefined,
    col_eq: sql.Predicate = undefined,
    id_cmp: sql.Predicate = undefined,
    and_pred: sql.Predicate = undefined,
};

/// Generate a Query builder for an entity.
pub fn QueryBuilder(comptime infos: []const TypeInfo, comptime info: TypeInfo, comptime Entity: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        driver: sql_driver.Driver,
        predicates: std.array_list.Managed(sql.Predicate),
        /// EntQL predicate trees owned by this builder (added via WhereEntQL).
        /// The element values are shallow copies of the ones in `predicates`;
        /// deinit releases their internal allocations here, then the array.
        entql_owned: std.array_list.Managed(sql.Predicate),
        /// Owned copies of EntQL input strings backing slices inside `entql_owned`.
        entql_inputs: std.ArrayListUnmanaged([]u8) = .empty,
        order_terms: std.array_list.Managed(sql.Order),
        /// Deferred edge-count order specifications recorded by
        /// `OrderByEdgeCount` so target privacy policies, multi-tenant
        /// interceptors, and `WithTrashed()` are evaluated at query-build time.
        order_edge_counts: std.ArrayListUnmanaged(PendingEdgeCount) = .empty,
        limit_val: ?usize,
        offset_val: ?usize,
        cursor_col: ?[]const u8 = null,
        cursor_val: ?sql.Value = null,
        cursor_id: ?sql.Value = null,
        cursor_desc: bool = false,
        distinct: bool,
        with_trashed: bool,
        with_edges: std.ArrayListUnmanaged(WithEdgeEntry),
        /// Controlled JOINs registered by `joinEdge`. Resolved per call into
        /// runtime entries (see `JoinEdgeEntry`); the assembly and the loader
        /// consume them from here.
        join_edges: std.ArrayListUnmanaged(JoinEdgeEntry),
        group_cols: std.ArrayListUnmanaged([]const u8),
        /// ent-style aggregate projection for `Scan` / `ScanOne` (group
        /// columns + these expressions). Empty means ordinary entity SELECT.
        aggregate_exprs: std.ArrayListUnmanaged(AggExpr),
        or_in_chunks: std.ArrayListUnmanaged([]const []const sql.Value),
        having_pred: ?sql.Predicate,
        /// Optional column projection (Select); rows are scanned by column
        /// name and unselected fields keep zero values (read-only entities).
        select_cols: ?[]const []const u8 = null,
        for_update: bool,
        for_share: bool,
        for_update_of: ?[]const u8 = null,
        skip_locked: bool = false,
        nowait: bool = false,
        privacy_ctx: ?privacy.PrivacyContext = null,
        /// Shared interceptor chain borrowed from the entity client; run
        /// before every execution method (after privacy filter injection).
        interceptors: ?*intercept.InterceptorChain = null,
        /// Optional SQL modifier (ent `Query.Modify`): runs on the assembled
        /// `Selector` after privacy / interceptors / soft-delete, before
        /// `takeQuery`. See `docs/superpowers/specs/2026-12-01-query-modify-design.md`.
        modify_ctx: ?*anyopaque = null,
        modify_fn: ?ModifyFn = null,
        logger: Logger = .{},
        timeout_ms: ?u32 = null,
        execution_context: sql_driver.ExecutionContext = .{},
        /// Set only around a windowed `paged()` fetch; `buildQueryImpl` then
        /// appends `COUNT(*) OVER() AS __zent_total` to the SELECT list.
        want_total_window: bool = false,
        /// Total captured from the window column by the last windowed fetch
        /// (`null` when the page returned no rows).
        captured_total: ?i64 = null,

        pub fn init(allocator: std.mem.Allocator, driver: sql_driver.Driver, privacy_ctx: ?privacy.PrivacyContext) Self {
            return .{
                .allocator = allocator,
                .driver = driver,
                .predicates = std.array_list.Managed(sql.Predicate).init(allocator),
                .entql_owned = std.array_list.Managed(sql.Predicate).init(allocator),
                .order_terms = std.array_list.Managed(sql.Order).init(allocator),
                .limit_val = null,
                .offset_val = null,
                .distinct = false,
                .with_trashed = false,
                .with_edges = .empty,
                .join_edges = .empty,
                .group_cols = .empty,
                .aggregate_exprs = .empty,
                .or_in_chunks = .empty,
                .having_pred = null,
                .for_update = false,
                .for_share = false,
                .privacy_ctx = privacy_ctx,
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.or_in_chunks.items) |chunks| self.allocator.free(chunks);
            self.or_in_chunks.deinit(self.allocator);
            // Release internal allocations of EntQL trees (predicates array
            // itself only holds shallow copies).
            const entql = @import("../entql/parser.zig");
            for (self.entql_owned.items) |*p| entql.deinitPred(self.allocator, p);
            self.entql_owned.deinit();
            for (self.entql_inputs.items) |src| self.allocator.free(src);
            self.entql_inputs.deinit(self.allocator);
            self.predicates.deinit();
            self.order_terms.deinit();
            self.order_edge_counts.deinit(self.allocator);
            self.with_edges.deinit(self.allocator);
            deinitJoinEdges(self.allocator, &self.join_edges);
            self.group_cols.deinit(self.allocator);
            self.aggregate_exprs.deinit(self.allocator);
        }

        /// Set a per-query timeout in milliseconds. The deadline is computed
        /// immediately before the query is executed and passed to the driver.
        pub fn withTimeout(self: *Self, ms: u32) *Self {
            self.timeout_ms = ms;
            return self;
        }

        /// Attach per-request statement accounting (`sql_driver.QueryStats`).
        /// Statements executed by a pooled driver (including a `Lease` or
        /// pooled transaction) update the counters in place; read them once
        /// the request finishes.
        pub fn withStats(self: *Self, stats: *sql_driver.QueryStats) *Self {
            self.execution_context.stats = stats;
            return self;
        }

        fn isKnownApplyOption(comptime name: []const u8) bool {
            inline for (.{
                "where",
                "where_entql",
                "order_by",
                "group_by",
                "having",
                "limit",
                "offset",
                "distinct",
                "with_trashed",
                "for_update",
                "for_share",
                "for_update_with",
                "timeout_ms",
                "stats",
            }) |known| {
                if (comptime std.mem.eql(u8, name, known)) return true;
            }
            return false;
        }

        /// Apply a group of query options in one call.
        ///
        /// `opts` is a struct value — an anonymous struct literal or a named
        /// struct — whose field names are option names. Unknown field names
        /// are a compile error. Omitted fields are no-ops; an optional field
        /// set to `null` is also skipped. Supported fields:
        ///
        ///  * `where` — any shape accepted by `Where` (single predicate,
        ///    tuple/array/slice, or a pointer to one)
        ///  * `where_entql` — `[]const u8` passed to `WhereEntQL`
        ///  * `order_by` — `[]const sql.Order` passed to `OrderBy`
        ///  * `group_by` — `[]const []const u8` passed to `GroupBy`
        ///  * `having` — `sql.Predicate` (or `?sql.Predicate`)
        ///  * `limit` / `offset` — `usize` (or `?usize`), overwritten
        ///  * `distinct`, `with_trashed`, `for_update`, `for_share` — `bool`;
        ///    `true` applies the setter, `false` is a no-op
        ///  * `for_update_with` — `sql.Selector.LockOpts` (or optional)
        ///  * `timeout_ms` — `u32` (or `?u32`) set via `withTimeout`
        ///  * `stats` — `*sql_driver.QueryStats` (or optional) set via
        ///    `withStats`
        ///
        /// `where`, `where_entql`, `order_by` and `group_by` append, matching
        /// the individual methods; `limit`/`offset` overwrite. `apply` may be
        /// called more than once. Options that require comptime arguments
        /// (`Select`, `WithEdge`, `WithEdgeOptions`, `joinEdge`,
        /// `OrderByEdgeCount`, `Aggregate`, `Modify`, `CursorKeyset`) are
        /// deliberately not fields here — call those methods directly.
        ///
        /// Fields are applied in a fixed order: timeout/stats, flags, `where`,
        /// `where_entql`, `group_by`, `having`, `order_by`, `limit`, `offset`.
        /// On error, options already applied remain on the builder; discard it
        /// via `deinit`, the same contract as a failed `Where`/`OrderBy` call.
        pub fn apply(self: *Self, opts: anytype) !void {
            const Opts = @TypeOf(opts);
            comptime {
                switch (@typeInfo(Opts)) {
                    .@"struct" => |oi| {
                        for (oi.field_names) |name| {
                            if (!isKnownApplyOption(name)) {
                                @compileError("Unknown QueryBuilder.apply option: " ++ name);
                            }
                        }
                    },
                    else => @compileError("QueryBuilder.apply expects a struct of options, got " ++ @typeName(Opts)),
                }
            }

            if (comptime @hasField(Opts, "timeout_ms")) {
                if (builder_util.optionValue(@TypeOf(opts.timeout_ms), opts.timeout_ms)) |ms| {
                    _ = self.withTimeout(ms);
                }
            }
            if (comptime @hasField(Opts, "stats")) {
                if (builder_util.optionValue(@TypeOf(opts.stats), opts.stats)) |st| {
                    _ = self.withStats(st);
                }
            }
            if (comptime @hasField(Opts, "distinct")) {
                if (opts.distinct) _ = self.Distinct();
            }
            if (comptime @hasField(Opts, "with_trashed")) {
                if (opts.with_trashed) _ = self.WithTrashed();
            }
            if (comptime @hasField(Opts, "for_update")) {
                if (opts.for_update) _ = self.ForUpdate();
            }
            if (comptime @hasField(Opts, "for_share")) {
                if (opts.for_share) _ = self.ForShare();
            }
            if (comptime @hasField(Opts, "for_update_with")) {
                if (builder_util.optionValue(@TypeOf(opts.for_update_with), opts.for_update_with)) |lock| {
                    _ = self.ForUpdateWith(lock);
                }
            }
            if (comptime @hasField(Opts, "where")) {
                if (builder_util.optionValue(@TypeOf(opts.where), opts.where)) |preds| {
                    _ = try self.Where(preds);
                }
            }
            if (comptime @hasField(Opts, "where_entql")) {
                if (builder_util.optionValue(@TypeOf(opts.where_entql), opts.where_entql)) |input| {
                    _ = try self.WhereEntQL(input);
                }
            }
            if (comptime @hasField(Opts, "group_by")) {
                if (builder_util.optionValue(@TypeOf(opts.group_by), opts.group_by)) |cols| {
                    _ = try self.GroupBy(cols);
                }
            }
            if (comptime @hasField(Opts, "having")) {
                if (builder_util.optionValue(@TypeOf(opts.having), opts.having)) |pred| {
                    _ = self.Having(pred);
                }
            }
            if (comptime @hasField(Opts, "order_by")) {
                if (builder_util.optionValue(@TypeOf(opts.order_by), opts.order_by)) |terms| {
                    _ = try self.OrderBy(terms);
                }
            }
            if (comptime @hasField(Opts, "limit")) {
                if (builder_util.optionValue(@TypeOf(opts.limit), opts.limit)) |n| {
                    _ = self.Limit(n);
                }
            }
            if (comptime @hasField(Opts, "offset")) {
                if (builder_util.optionValue(@TypeOf(opts.offset), opts.offset)) |n| {
                    _ = self.Offset(n);
                }
            }
        }

        fn ensureDeadline(self: *Self) void {
            if (self.timeout_ms) |ms| {
                self.execution_context.deadline_ns = sql_driver.monotonicNs() + @as(i64, ms) * std.time.ns_per_ms;
            }
        }

        /// Add predicates to the WHERE clause.
        ///
        /// Accepts a single `sql.Predicate`, a tuple/array/slice of them, or a
        /// pointer to any of those (`&.{ … }` is the common literal form). The
        /// full shape table lives on `sql.appendPredicates`, which is the one
        /// implementation all builders delegate to.
        pub fn Where(self: *Self, predicates: anytype) !*Self {
            try sql.appendPredicates(&self.predicates, predicates, "QueryBuilder.Where");
            return self;
        }

        /// Parse an EntQL expression string and add it as a WHERE predicate.
        /// `has(edge)` / `not_has(edge)` / `has(edge, expr)` are lowered to
        /// schema-aware EXISTS subqueries (see predicate.lowerHasEdge).
        /// The predicate tree is owned by the builder and freed on deinit.
        pub fn WhereEntQL(self: *Self, input: []const u8) !*Self {
            const entql = @import("../entql/parser.zig");
            const lowerHasEdge = @import("predicate.zig").lowerHasEdge;
            var owned = try entql.parseOwned(self.allocator, input);
            errdefer owned.deinit();
            // Validated and rewritten before lowering: that step rewrites
            // `has(...)` into the tuple form, and the edge name — the only
            // thing that says which entity a nested ident belongs to — is
            // gone from it afterwards. The rewrite here is also what maps an
            // API-name ident onto its physical column (StorageKey).
            try validateEntqlFields(infos, info, &owned.pred);
            try lowerHasEdge(infos, info, self.allocator, &owned.pred);
            // Reserve all slots before moving ownership so an OOM cannot leave
            // a freed predicate tree or leaked source buffer behind.
            try self.entql_owned.ensureUnusedCapacity(1);
            try self.entql_inputs.ensureUnusedCapacity(self.allocator, 1);
            try self.predicates.ensureUnusedCapacity(1);
            self.predicates.appendAssumeCapacity(owned.pred);
            self.entql_owned.appendAssumeCapacity(owned.pred);
            if (owned.source) |src| {
                self.entql_inputs.appendAssumeCapacity(src);
                owned.source = null;
            }
            return self;
        }

        /// Add `column IN (…)` with automatic chunking (drivers cap parameter
        /// counts), OR-joined across chunks.
        pub fn WhereIn(self: *Self, column: []const u8, values: []const sql.Value) !*Self {
            if (values.len == 0) return error.EmptyInValues;
            const chunk_size: usize = 500;
            const count = (values.len + chunk_size - 1) / chunk_size;
            // Chunks outlive WhereIn: owned by the query builder (freed in
            // deinit), so the value-semantics or_in predicate is safe.
            const chunks = try self.allocator.alloc([]const sql.Value, count);
            errdefer self.allocator.free(chunks);
            var start: usize = 0;
            var i: usize = 0;
            while (start < values.len) : (start += chunk_size) {
                const end = @min(start + chunk_size, values.len);
                chunks[i] = values[start..end];
                i += 1;
            }
            // Reserve both slots before transferring ownership of `chunks` so
            // an OOM on `predicates` cannot trigger `errdefer free(chunks)`
            // while `chunks` is already registered in `or_in_chunks`.
            try self.or_in_chunks.ensureUnusedCapacity(self.allocator, 1);
            try self.predicates.ensureUnusedCapacity(1);
            self.or_in_chunks.appendAssumeCapacity(chunks);
            self.predicates.appendAssumeCapacity(sql.OrIn(columnName(info, column), chunks));
            return self;
        }

        /// Append ORDER BY terms. A plain `.column` term is treated as a
        /// field name and mapped to its physical column, and so is a
        /// `.vector_distance` term's column; `.expr`/`.raw` are emitted
        /// verbatim.
        pub fn OrderBy(self: *Self, terms: []const sql.Order) !*Self {
            for (terms) |t| {
                switch (t) {
                    .column => |o| try self.order_terms.append(.{ .column = .{
                        .name = columnName(info, o.name),
                        .desc = o.desc,
                    } }),
                    .vector_distance => |o| try self.order_terms.append(.{ .vector_distance = .{
                        .column = columnName(info, o.column),
                        .op = o.op,
                        .value = o.value,
                        .desc = o.desc,
                    } }),
                    else => try self.order_terms.append(t),
                }
            }
            return self;
        }

        /// Order results by the count of neighbors reachable via `edge_name`.
        /// For example, `OrderByEdgeCount("cars", .desc)` produces:
        ///   ORDER BY (SELECT COUNT(*) FROM "car" WHERE "car"."owner_id" = "user"."id") DESC
        ///
        /// Target privacy policies, multi-tenant interceptors, and
        /// `WithTrashed()` are evaluated at query-build time through
        /// `appendTargetScopePreds` (failing closed on `PrivacyDenied`).
        pub fn OrderByEdgeCount(self: *Self, comptime edge_name: []const u8, comptime desc: bool) !*Self {
            const edge = comptime findEdgeInfo(info, edge_name);
            const target_info = comptime edgeTargetInfo(infos, info, edge);
            const step = comptime buildEdgeStep(edge, info, target_info);
            const collect = struct {
                fn f(
                    preds: *std.ArrayListUnmanaged(sql.Predicate),
                    allocator: std.mem.Allocator,
                    privacy_ctx: ?privacy.PrivacyContext,
                    interceptors: ?*intercept.InterceptorChain,
                    with_trashed: bool,
                    op: intercept_op.Op,
                ) TargetScopeError!void {
                    try appendTargetScopePreds(target_info, preds, allocator, privacy_ctx, interceptors, with_trashed, op);
                }
            }.f;
            // Reserve both slots upfront so an OOM cannot leave the two lists
            // out of sync.
            try self.order_terms.ensureUnusedCapacity(1);
            try self.order_edge_counts.ensureUnusedCapacity(self.allocator, 1);
            const idx = self.order_terms.items.len;
            self.order_terms.appendAssumeCapacity(sql.OrderExpr(renderActiveEdgeCount, desc));
            self.order_edge_counts.appendAssumeCapacity(.{
                .order_idx = idx,
                .step = step,
                .desc = desc,
                .collect_scope = collect,
            });
            return self;
        }

        pub fn Limit(self: *Self, n: usize) *Self {
            self.limit_val = n;
            return self;
        }

        pub fn Offset(self: *Self, n: usize) *Self {
            self.offset_val = n;
            return self;
        }

        /// Limit/offset for a 1-based page. Does **not** set an `ORDER BY`:
        /// paginating without a deterministic order (and a unique tiebreaker
        /// such as `id` on the last key) can repeat or skip rows across pages.
        pub fn Page(self: *Self, page_num: usize, per_page: usize) *Self {
            self.limit_val = per_page;
            self.offset_val = pageOffset(page_num, per_page);
            return self;
        }

        /// Set a cursor column and value for keyset/cursor-based pagination.
        /// When set, the generated query appends `WHERE (col > ?) ORDER BY col ASC`
        /// and uses `limit_val` as the page size. Offset is cleared to enforce
        /// mutual exclusion with offset pagination.
        pub fn Cursor(self: *Self, column: []const u8, value: sql.Value) *Self {
            self.cursor_col = column;
            self.cursor_val = value;
            self.cursor_id = null;
            self.cursor_desc = false;
            self.offset_val = null;
            return self;
        }

        /// Composite keyset pagination on `(column, pk)`: the generated
        /// query appends `WHERE (col > ?) OR (col = ? AND pk > ?)
        /// ORDER BY col ASC, pk ASC` (desc variants with `<`). Ties on the
        /// cursor column no longer drop rows between pages.
        /// Supports both integer (`i64`) and textual (`[]const u8` / UUID)
        /// primary keys; textual slices are borrowed for the lifetime of the
        /// query build (same contract as `value: sql.Value`).
        pub fn CursorKeyset(self: *Self, column: []const u8, value: sql.Value, id_value: @FieldType(Entity, info.pk_field), desc: bool) *Self {
            self.cursor_col = column;
            self.cursor_val = value;
            self.cursor_id = idValue(id_value);
            self.cursor_desc = desc;
            self.offset_val = null;
            return self;
        }

        /// Set a descending cursor column and value for reverse keyset pagination.
        /// Uses `WHERE (col < ?) ORDER BY col DESC` instead of the ascending variant.
        pub fn CursorDesc(self: *Self, column: []const u8, value: sql.Value) *Self {
            self.cursor_col = column;
            self.cursor_val = value;
            self.cursor_id = null;
            self.cursor_desc = true;
            self.offset_val = null;
            return self;
        }

        /// Set a cursor to page after a given entity, using its primary-key field.
        pub fn CursorAfter(self: *Self, entity: Entity) *Self {
            self.cursor_col = info.pk_field;
            self.cursor_val = idValue(@field(entity, info.pk_field));
            self.cursor_id = null;
            self.cursor_desc = false;
            self.offset_val = null;
            return self;
        }

        pub fn Distinct(self: *Self) *Self {
            self.distinct = true;
            return self;
        }

        /// Restrict the query to a column subset (skips large text/blob
        /// fields). Projected entities have zero values for unselected
        /// fields — treat them as read-only (do not deinit string fields).
        ///
        /// Projection order (later wins): `Select` → `Aggregate` →
        /// `Modify`/`setColumns`. Pair a replaced SELECT with `Scan` /
        /// `ScanStrict`, not `All`.
        pub fn Select(self: *Self, comptime cols: []const []const u8) *Self {
            comptime {
                if (cols.len == 0) @compileError("Select requires at least one column");
                for (cols, 0..) |c, i| {
                    var found = false;
                    for (info.fields) |f| {
                        if (std.mem.eql(u8, f.name, c)) {
                            found = true;
                            break;
                        }
                    }
                    if (!found) @compileError("Unknown column in Select: " ++ c);
                    for (cols[0..i]) |prev| {
                        if (std.mem.eql(u8, prev, c)) @compileError("Duplicate column in Select: " ++ c);
                    }
                }
            }
            self.select_cols = cols;
            return self;
        }

        pub fn WithTrashed(self: *Self) *Self {
            self.with_trashed = true;
            return self;
        }

        /// Eager-load one or two levels of edges. Dot paths preload nested
        /// relations, e.g. `WithEdge("posts.comments")` loads each row's
        /// posts and each post's comments (two levels max).
        pub fn WithEdge(self: *Self, comptime edge_path: []const u8) !*Self {
            return self.WithEdgeOptions(edge_path, .{});
        }

        /// Eager-load an edge with options. `.join = .inner` adds a
        /// schema-aware EXISTS filter on the head edge: parents without
        /// targets are excluded in SQL, so LIMIT applies after the filter
        /// (no limit skew from post-load filtering). Nested dot paths
        /// filter on the head edge only.
        pub fn WithEdgeOptions(self: *Self, comptime edge_path: []const u8, opts: WithEdgeOpts) !*Self {
            const head = comptime blk: {
                if (std.mem.indexOfScalar(u8, edge_path, '.')) |dot| break :blk edge_path[0..dot];
                break :blk edge_path;
            };
            _ = comptime findEdgeInfo(info, head);
            if (opts.join == .inner) {
                const lowerHasEdge = @import("predicate.zig").lowerHasEdge;
                var pred = sql.Predicate{ .has_edge = .{ .edge_name = head, .fk_col = "", .pred = null } };
                try lowerHasEdge(infos, info, self.allocator, &pred);
                try self.predicates.append(pred);
            }
            try self.with_edges.append(self.allocator, .{ .path = edge_path, .opts = opts });
            return self;
        }

        /// Controlled JOIN (v1): join the edge's target table into this
        /// query's statement and materialise each parent's target into the
        /// eager edge field (`row.edges.<edge>.?[0]`) — one round trip, the
        /// same release path as `WithEdge` (`deinitRows` frees it).
        ///
        /// Admission is comptime, with the same predicate `addEdgeFields`
        /// uses for FK injection (graph.zig): the edge must be `edge.From`
        /// (relation m2o or o2o) — the FK lives in *this* table, so a join
        /// matches at most one target per parent row and `Limit`/`Offset`/
        /// `Page`/`Cursor*` semantics do not move. o2m/m2m edges would
        /// multiply rows under LIMIT and are a `@compileError` naming the
        /// alternatives (`WithEdge` / `WithEdgeOptions(.{ .join = .inner })`).
        ///
        /// Runtime contract:
        ///  - `opts.where` predicates are validated against the **target**
        ///    schema (field name or physical column; raw fragments exempt)
        ///    and — with the target's own scope chain — qualify at render
        ///    time with the join alias. On a LEFT JOIN they go into the ON
        ///    clause, not WHERE: in WHERE they would turn the left join into
        ///    an inner one (R2 — the one deliberate deviation from the three
        ///    `appendQualifiedPred` precedents, pinned by tests).
        ///  - `opts.select` names the projected target fields; the target's
        ///    primary key is always projected (LEFT-join match probe).
        ///    Unknown names, like unknown `where` columns, answer
        ///    `error.UnknownField`.
        ///  - The alias defaults to the edge name (self-join-safe).
        ///  - `GroupBy` / `Aggregate` may combine with `joinEdge` for a
        ///    `Scan` report (JOIN filters/scopes the neighbour; Aggregate
        ///    replaces the SELECT list). Entity readers refuse
        ///    `joinEdge`+`GroupBy` without `Aggregate` with
        ///    `error.JoinWithGroupBy` (in `QueryError`); `Aggregate` alone
        ///    still forces `Scan` via `AggregateRequiresScan`.
        ///  - `Count`/`IDs`/fixed aggregates never assemble joins (their
        ///    selectors are independent), so they silently ignore `joinEdge`
        ///    the way they ignore `WithEdge`.
        ///  - `ForUpdate` on PostgreSQL automatically scopes the lock with
        ///    `FOR UPDATE OF <source table>` (R5); SQLite/MySQL are
        ///    unchanged.
        ///  - `loadEdgePath` skips a head edge already served here, so
        ///    `WithEdge` and `joinEdge` on the same edge do not double-load.
        ///
        /// One entry per edge: calling `joinEdge` again on the same edge
        /// re-opens it with the new options.
        pub fn joinEdge(self: *Self, comptime edge_name: []const u8, kind: JoinEdgeKind, opts: JoinEdgeOpts) !*Self {
            const edge = comptime blk: {
                for (info.edges) |e| {
                    if (std.mem.eql(u8, e.name, edge_name)) break :blk e;
                }
                @compileError("Edge not found: " ++ edge_name ++ " on " ++ info.name);
            };
            if (comptime !joinEdgeAdmissible(edge)) {
                @compileError("zent: joinEdge('" ++ edge_name ++ "') on '" ++ info.name ++
                    "' is only defined for FK-in-this-table edges (edge.From with relation m2o/o2o);" ++
                    " this edge is a " ++ @tagName(edge.relation) ++ " edge whose foreign key lives in the target," ++
                    " so a join would multiply rows under LIMIT. Alternatives: WithEdge(\"" ++ edge_name ++
                    "\") to eager-load it, or WithEdgeOptions(\"" ++ edge_name ++ "\", .{ .join = .inner })" ++
                    " to filter parents by it in SQL.");
            }
            const target_info = comptime edgeTargetInfo(infos, info, edge);
            const step = comptime buildEdgeStep(edge, info, target_info);

            if (opts.select) |sel| {
                for (sel) |name| {
                    var known = false;
                    inline for (target_info.fields) |f| {
                        if (std.mem.eql(u8, f.name, name) or std.mem.eql(u8, f.column_name, name)) known = true;
                    }
                    if (!known) return error.UnknownField;
                }
            }
            if (opts.where) |preds| {
                for (preds) |pred| {
                    if (joinEdgePredOffender(target_info, pred)) |_| return error.UnknownField;
                }
            }

            var entry = JoinEdgeEntry{
                .edge_name = edge_name,
                .kind = kind,
                .alias = undefined,
                .target_table = target_info.table_name,
                .target_pk_column = pkColumn(target_info),
                .source_fk_column = step.edge_columns[0],
                // Empty until their real slices land below, so a failure in an
                // earlier allocation finds a no-op free instead of `undefined`.
                .target_columns = &.{},
                .scan_map = &.{},
                .pk_result_alias = undefined,
                .preds = .empty,
                .owned_strings = .empty,
            };
            // One owner for every allocation below: `commit` guards the
            // hand-over into `join_edges` (and the replace path frees the old
            // entry only after the new one is complete).
            var committed = false;
            errdefer if (!committed) entry.deinit(self.allocator);

            // Copy-then-append: a failure between the two would leave the
            // copy owned by nobody (`deinitStrings` only sees what is in the
            // list), so the block keeps its own errdefer.
            {
                const alias_copy = try self.allocator.dupe(u8, opts.alias orelse edge_name);
                errdefer self.allocator.free(alias_copy);
                try entry.owned_strings.append(self.allocator, alias_copy);
                entry.alias = alias_copy;
            }

            // Target projection: the select subset (or every field) in target
            // field order, plus the primary key — always. Each projected
            // column carries the `<alias>__<column>` result name the loader
            // scans by.
            var cols = std.ArrayListUnmanaged([]const u8).empty;
            errdefer cols.deinit(self.allocator);
            var maps = std.ArrayListUnmanaged(sql_scan.ColumnMap).empty;
            errdefer maps.deinit(self.allocator);
            inline for (target_info.fields) |f| {
                const wanted = if (opts.select) |sel| blk: {
                    var found = false;
                    for (sel) |name| {
                        if (std.mem.eql(u8, f.name, name) or std.mem.eql(u8, f.column_name, name)) found = true;
                    }
                    break :blk found;
                } else true;
                const is_pk = comptime std.mem.eql(u8, f.name, target_info.pk_field);
                // The primary key is always projected so the loader can tell
                // "no match" (LEFT JOIN) from a match, even when `select`
                // leaves it out of the caller's list.
                if (wanted or is_pk) {
                    const result_alias = try self.allocator.print("{s}__{s}", .{ entry.alias, f.column_name });
                    // The guard is scoped to the append: once the copy is in
                    // the list the entry's own cleanup owns it, and a later
                    // failure in this iteration must not free it again.
                    {
                        errdefer self.allocator.free(result_alias);
                        try entry.owned_strings.append(self.allocator, result_alias);
                    }
                    try cols.append(self.allocator, f.column_name);
                    try maps.append(self.allocator, .{ .name = f.name, .column = result_alias });
                    if (is_pk) entry.pk_result_alias = result_alias;
                }
            }
            entry.target_columns = try cols.toOwnedSlice(self.allocator);
            entry.scan_map = try maps.toOwnedSlice(self.allocator);

            if (opts.where) |preds| {
                for (preds) |pred| {
                    const mapped = try rewriteTargetPred(target_info, self.allocator, pred, &entry.owned_pred_nodes);
                    try entry.preds.append(self.allocator, mapped);
                }
            }

            // One entry per edge: a second `joinEdge` on the same edge
            // re-opens it, releasing the replaced entry's allocations.
            for (self.join_edges.items) |*existing| {
                if (std.mem.eql(u8, existing.edge_name, edge_name)) {
                    existing.deinit(self.allocator);
                    existing.* = entry;
                    committed = true;
                    return self;
                }
            }
            try self.join_edges.append(self.allocator, entry);
            committed = true;
            return self;
        }

        /// GROUP BY the given columns. Combines with `joinEdge` for a `Scan`
        /// report when `Aggregate` is also set; entity readers and `Scan`
        /// without `Aggregate` refuse that shape with `JoinWithGroupBy`.
        pub fn GroupBy(self: *Self, columns: []const []const u8) !*Self {
            for (columns) |c| {
                try self.group_cols.append(self.allocator, columnName(info, c));
            }
            return self;
        }

        /// Append aggregate expressions for a `Scan` / `ScanStrict`
        /// projection (ent `GroupBy(...).Aggregate(…).Scan`). With
        /// `GroupBy`, the SELECT list becomes the group columns plus these
        /// expressions; without, a single aggregate row. A later `Modify`
        /// that calls `setColumns` replaces this projection again.
        /// Combines with `joinEdge` (JOIN + aggregate report via `Scan`).
        /// Entity readers answer `error.AggregateRequiresScan`. Prefer
        /// `AggExpr.sum`/`count`/… (helpers dialect-quote at apply) over raw strings.
        pub fn Aggregate(self: *Self, comptime specs: []const AggExpr) !*Self {
            try self.aggregate_exprs.appendSlice(self.allocator, specs);
            return self;
        }

        pub fn Having(self: *Self, pred: sql.Predicate) *Self {
            self.having_pred = pred;
            return self;
        }

        pub fn ForUpdate(self: *Self) *Self {
            self.for_update = true;
            return self;
        }

        pub fn ForShare(self: *Self) *Self {
            self.for_share = true;
            return self;
        }

        /// Row-lock variants: `of` scopes the lock (PostgreSQL only),
        /// `skip_locked`/`nowait` avoid blocking (PostgreSQL 9.5+, MySQL 8+).
        pub fn ForUpdateWith(self: *Self, opts: sql.Selector.LockOpts) *Self {
            self.for_update = true;
            self.for_update_of = opts.of;
            self.skip_locked = opts.skip_locked;
            self.nowait = opts.nowait;
            return self;
        }

        /// Free every entity `All()` / `First()` handed back, plus the list
        /// itself — the one-call form of the loop every call site writes out:
        ///
        /// ```zig
        /// var users = try q.All();
        /// defer q.deinitRows(&users);
        /// ```
        ///
        /// Safe to call twice (the list is left empty and reusable), and safe
        /// after `q.deinit()` — the graph is comptime and the allocator is a
        /// plain copy. `client.<entity>.deinitRows` is the same call when the
        /// builder is already out of scope.
        pub fn deinitRows(self: *Self, rows: *std.array_list.Managed(Entity)) void {
            deinitEntityList(infos, info, self.allocator, rows);
        }

        /// Free all eagerly-loaded edge slices and their owned target payloads
        /// on the given entities.
        pub fn deinitEdges(self: *Self, entities: []Entity) void {
            inline for (info.edges) |edge| {
                const target_info = comptime edgeTargetInfo(infos, info, edge);
                for (entities) |*e| {
                    if (@field(e.edges, edge.name)) |slice| {
                        for (slice) |*item| deinitEagerTarget(infos, target_info, item, self.allocator);
                        self.allocator.free(slice);
                        @field(e.edges, edge.name) = null;
                    }
                }
            }
        }

        const QueryError = sql_driver.Error || error{ PrivacyDenied, NotFound, NotSingular, TypeMismatch, ColumnCountMismatch, MissingColumn, InvalidEdge, InvalidCursor, BuildFailed, UuidEdgesUnsupported, InterceptFailed, ModifyRemovedPredicates, ModifyFailed, AggregateRequiresScan, PagedIncompatibleWithModify, JoinWithGroupBy };
        const BuildError = error{ OutOfMemory, BuildFailed, ModifyRemovedPredicates, ModifyFailed };
        const ExplainError = QueryError || error{UnsupportedDialect};
        /// `Sum` / `Avg` / `Max` / `Min`: the four methods that answer from a
        /// single aggregate value. A separate set rather than a member of
        /// `QueryError`, which every reader shares: adding to that one would
        /// widen `All()`, `First()` and the rest with an error none of them can
        /// return, and break callers that switch over the set exhaustively.
        ///
        /// The members are not uniform across the seven methods that share it.
        /// `Sum` / `Avg` answer `error.EmptyAggregate` on an empty set — SQL's
        /// `SUM`/`AVG` is NULL there — while `Max`, `Min`, `SumOrZero`,
        /// `AggregateOne` and `AggregateText` hand that NULL back in their value
        /// (`sql.Value.null`, a coalesced `0`, a null slice), so for them the
        /// member is not reachable. All seven answer
        /// `error.GroupByNotSupported`, because a grouped query has one
        /// aggregate value per group and each of these returns exactly one.
        const AggregateError = QueryError || error{ EmptyAggregate, GroupByNotSupported };

        /// Return the dialect-prefixed EXPLAIN SQL for the current query.
        /// Evaluates privacy policies and query interceptors so the explained
        /// statement matches the scoped SQL `All()` / `First()` will execute.
        /// The caller owns the returned `ExplainResult` and must call `deinit`.
        pub fn Explain(self: *Self, allocator: std.mem.Allocator, format: explain.Format) ExplainError!explain.ExplainResult {
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            var q = try self.buildQuery(info.fields.len);
            defer q.deinit();
            return explain.explainSql(allocator, self.driver.dialect(), q.sql, format);
        }

        /// Streaming row iterator. Wraps driver.Rows and advances one entity
        /// at a time. Each call to `next()` frees the previous entity, so only
        /// one entity is held in memory at a time — safe for large result sets.
        pub const QueryIterator = struct {
            rows: sql_driver.Rows,
            allocator: std.mem.Allocator,
            select_cols: ?[]const []const u8 = null,
            /// Owned `joinEdge` descriptors moved from the parent builder in
            /// `Iterate()` so the iterator stays self-contained even after the
            /// builder is deinited.
            join_edges: std.ArrayListUnmanaged(JoinEdgeEntry) = .empty,
            current: ?Entity = null,

            const IterSelf = @This();

            /// Advance to the next row. Frees the previous entity automatically.
            /// Returns null when exhausted. After null, call deinit() to release
            /// driver resources.
            pub fn next(self: *IterSelf) QueryError!?Entity {
                if (self.current) |*e| {
                    deinitEntity(infos, info, e, self.allocator);
                }
                self.current = null;

                const row = self.rows.next() orelse {
                    if (self.rows.nextError()) |e| return e;
                    return null;
                };
                var entity = if (self.select_cols != null)
                    try scanEntityNamed(info, Entity, self.allocator, row)
                else
                    try scanEntity(info, Entity, self.allocator, row);
                errdefer deinitEntity(infos, info, &entity, self.allocator);
                try loadJoinedEdgesSlice(self.join_edges.items, self.allocator, row, &entity);
                try fillSelectValues(info, self.allocator, row, &entity, self.join_edges.items);
                self.current = entity;
                return entity;
            }

            /// Release all resources. Safe to call even if partially consumed.
            /// Frees the current entity (if any), drains remaining rows, and
            /// calls rows.deinit().
            pub fn deinit(self: *IterSelf) void {
                if (self.current) |*e| {
                    deinitEntity(infos, info, e, self.allocator);
                    self.current = null;
                }
                // Drain so the driver's statement is finished before `deinit`.
                // A mid-drain driver break is discarded here on purpose: this
                // is a release path, not a reader — `next()` already surfaced
                // `nextError` to the caller that stopped early, and there is
                // no `!void` to report into. Clearing the sticky error keeps
                // a reused handle from seeing a stale failure.
                while (self.rows.next()) |_| {}
                _ = self.rows.nextError();
                self.rows.deinit();
                deinitJoinEdges(self.allocator, &self.join_edges);
            }
        };

        fn mapBuildError(err: anyerror) BuildError {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.ModifyRemovedPredicates => error.ModifyRemovedPredicates,
                error.ModifyFailed => error.ModifyFailed,
                else => error.BuildFailed,
            };
        }

        /// Register a SQL modifier (ent `Modify`). The callback receives the
        /// fully assembled `Selector` — root soft-delete, privacy filters and
        /// interceptor `whereEq` predicates are already present — and may
        /// replace the SELECT list (`setColumns`), append joins / group-by /
        /// order, or add predicates. Shrinking `predicates` or
        /// `qualified_preds` answers `error.ModifyRemovedPredicates`.
        ///
        /// Tables joined inside the callback are **not** auto-scoped (same as
        /// ent); use `joinEdge` for a scoped neighbour. `Count` /
        /// `AggregateBy` ignore Modify — put aggregates in the callback and
        /// read them with `Scan`. Replacing the projection → use `Scan`, not
        /// `All`/`First`.
        pub fn Modify(self: *Self, ctx: ?*anyopaque, modify_fn: ModifyFn) *Self {
            self.modify_ctx = ctx;
            self.modify_fn = modify_fn;
            return self;
        }

        fn applyModify(self: *Self, selector: *sql.Selector) BuildError!void {
            const f = self.modify_fn orelse return;
            const pred_len = selector.predicates.items.len;
            const qual_len = selector.qualified_preds.items.len;
            f(self.modify_ctx, selector) catch |err| {
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.ModifyFailed,
                };
            };
            if (selector.predicates.items.len < pred_len or
                selector.qualified_preds.items.len < qual_len)
                return error.ModifyRemovedPredicates;
        }

        /// Run `Modify` and, if the callback introduced a JOIN onto a
        /// previously single-table selector, migrate pre-Modify root
        /// predicates (`Where`, privacy filters, tenant interceptors, cursor,
        /// soft-delete) into `selector.qualified_preds` qualified with the
        /// root table (or its alias) so shared columns are not ambiguous.
        fn applyModifyAndQualifyRoot(self: *Self, selector: *sql.Selector, joins_active: bool) BuildError!void {
            const pre_len = selector.predicates.items.len;
            try self.applyModify(selector);
            if (!joins_active and selector.joins.items.len > 0 and pre_len > 0) {
                const root_qual = if (selector.table) |tbl| (tbl.alias orelse info.table_name) else info.table_name;
                try selector.qualified_preds.ensureUnusedCapacity(pre_len);
                for (selector.predicates.items[0..pre_len]) |p| {
                    selector.qualified_preds.appendAssumeCapacity(.{ .pred = p, .qualifier = root_qual });
                }
                const remaining = selector.predicates.items.len - pre_len;
                if (remaining > 0) {
                    std.mem.copyForwards(sql.Predicate, selector.predicates.items[0..remaining], selector.predicates.items[pre_len..]);
                }
                selector.predicates.shrinkRetainingCapacity(remaining);
            }
        }

        fn checkPolicy(self: *const Self) error{PrivacyDenied}!privacy.DecisionSet {
            if (info.policy) |p| {
                var ctx = self.privacy_ctx orelse return error.PrivacyDenied;
                ctx.op = .query;
                const result = p.eval(ctx);
                if (result.decision == .deny) return error.PrivacyDenied;
                return result;
            }
            return privacy.DecisionSet{ .decision = .allow };
        }

        /// Inject privacy row-level filters (DecisionSet.filters) into the query predicates.
        fn injectPrivacyFilters(self: *Self, decision_set: privacy.DecisionSet) !void {
            const filters = decision_set.getFilters();
            for (filters) |opaque_ptr| {
                const pred: *const sql.Predicate = @ptrCast(@alignCast(opaque_ptr));
                try self.predicates.append(pred.*);
            }
        }

        /// Run the interceptor chain against this query. Interceptor errors
        /// collapse to `error.InterceptFailed` so execution methods keep
        /// their explicit error sets.
        fn runInterceptors(self: *Self, op: hook.Op) error{InterceptFailed}!void {
            const chain = self.interceptors orelse return;
            var view = intercept.QueryView{
                .op = op,
                .table_name = info.table_name,
                .sink = self,
                .add_eq_fn = addEqPredicate,
            };
            chain.run(&view) catch return error.InterceptFailed;
        }

        /// QueryView sink: append `field_name = value` after validating the
        /// field against the entity schema (unknown fields are rejected).
        fn addEqPredicate(sink: *anyopaque, field_name: []const u8, value: sql.Value) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(sink));
            var found = false;
            inline for (info.fields) |f| {
                if (std.mem.eql(u8, f.name, field_name)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                field_suggest.warnUnknownField(info, field_name, "interceptor whereEq");
                return error.UnknownField;
            }
            try sql.appendEqUnlessPresent(&self.predicates, columnName(info, field_name), value);
        }

        /// Fetch every matching row. Returns `std.array_list.Managed(Entity)`:
        /// iterate via `result.items` (a slice) and free each entity with
        /// `deinitEntity(infos, info, &item, allocator)` before `result.deinit()`.
        /// Contrast with `paged()`, which returns a `PagedResult` whose rows
        /// live at `result.items.items` and whose `deinit()` frees the entities.
        ///
        /// For a page whose whole lifetime is one arena, use `AllIn`.
        pub fn All(self: *Self) QueryError!std.array_list.Managed(Entity) {
            return std.array_list.Managed(Entity).fromOwnedSlice(
                self.allocator,
                try self.readAll(self.allocator),
            );
        }

        /// A page that owns its list as well as its rows: `deinit()` is the
        /// whole release, with no per-entity loop and no separate
        /// `deinitRows(&rows)` call to pair up with the right page.
        ///
        /// `items` is the same `std.array_list.Managed(Entity)` `All()` hands
        /// back, so reading a page is identical either way.
        pub const OwnedRows = struct {
            items: std.array_list.Managed(Entity),

            /// Free every entity and then the list. The list is left empty and
            /// reusable (allocator kept, capacity zero), so calling this twice
            /// is a no-op rather than a double free — the same guarantee
            /// `deinitRows` makes, through the same helper.
            pub fn deinit(self: *OwnedRows) void {
                deinitEntityList(infos, info, self.items.allocator, &self.items);
            }
        };

        /// Fetch every matching row with the page and its list under one owner.
        ///
        /// This is the recommended entry for new code: one name owns both the
        /// rows and the list, where `All()` hands the rows back bare for a
        /// separate `deinitRows(&rows)`, and `paged()` answers a third shape — a
        /// `PagedResult` whose `deinit()` also frees rows and list, but which
        /// additionally carries a `total`. `OwnedRows` exists so a caller
        /// migrating between those two cannot pair one shape's release with
        /// another shape's page — `docs/OPEN_ITEMS.md` records the consumer's
        /// side of that, where `paged` was the one "touch nothing" special case
        /// across 177 migrated call sites.
        ///
        /// For a page whose whole lifetime is one arena, use `AllIn`.
        pub fn AllOwned(self: *Self) QueryError!OwnedRows {
            return .{ .items = try self.All() };
        }

        /// Execute the query and scan each row into `Row` by column / alias
        /// name (**lenient**: NULL or a missing column leaves the field at
        /// its default — a mistyped `AggExpr.as` therefore looks like a
        /// successful `0`/`""`). Prefer `ScanStrict` for report DTOs.
        ///
        /// Projection contract (later steps win):
        /// 1. default entity columns (or `Select` field→column subset)
        /// 2. `Aggregate` replaces with `group_cols` + agg expressions
        /// 3. `Modify` / `setColumns` replaces again
        ///
        /// DTO field names must match **result** names (`AggExpr.as`, column
        /// name, or `SelectExpr` alias) — not Zig field names when
        /// `StorageKey` differs. Does **not** materialise `joinEdge` /
        /// `WithEdge`. Owned strings: `deinitScanRows`.
        pub fn Scan(self: *Self, comptime Row: type) QueryError!std.array_list.Managed(Row) {
            var result = std.array_list.Managed(Row).init(self.allocator);
            errdefer deinitScanRows(Row, &result);
            try self.scanIntoList(Row, false, &result);
            return result;
        }

        /// Like `Scan`, but every DTO field must resolve to a result column —
        /// a missing alias answers `error.MissingColumn` instead of a silent
        /// default. Use for `Aggregate` / `Modify` report pages.
        pub fn ScanStrict(self: *Self, comptime Row: type) QueryError!std.array_list.Managed(Row) {
            var result = std.array_list.Managed(Row).init(self.allocator);
            errdefer deinitScanRows(Row, &result);
            try self.scanIntoList(Row, true, &result);
            return result;
        }

        /// Arena-owned twin of `Scan`: DTO strings and the result slice live
        /// in `arena`. Release with `arena.deinit()` only — never
        /// `deinitScanRows` / `freeDto` (double free). Same contract as
        /// `AllIn` / `OnlyIn`.
        pub fn ScanIn(self: *Self, comptime Row: type, arena: *std.heap.ArenaAllocator) QueryError![]Row {
            return self.scanSlice(Row, false, arena.allocator());
        }

        /// Arena-owned twin of `ScanStrict`.
        pub fn ScanStrictIn(self: *Self, comptime Row: type, arena: *std.heap.ArenaAllocator) QueryError![]Row {
            return self.scanSlice(Row, true, arena.allocator());
        }

        fn scanSlice(self: *Self, comptime Row: type, comptime require_columns: bool, alloc: std.mem.Allocator) QueryError![]Row {
            var result = std.array_list.Managed(Row).init(alloc);
            errdefer {
                for (result.items) |*r| sql_scan.freeDto(Row, alloc, r);
                result.deinit();
            }
            try self.scanIntoList(Row, require_columns, &result);
            return try result.toOwnedSlice();
        }

        /// `joinEdge` + `GroupBy` without `Aggregate` has no defined projection
        /// (entity columns + joined targets cannot GROUP BY). `Scan` with
        /// `Aggregate` is the report path; entity readers use
        /// `refuseAggregateOrJoinGroup`.
        fn refuseJoinGroupWithoutAggregate(self: *const Self) QueryError!void {
            if (self.join_edges.items.len > 0 and self.group_cols.items.len > 0 and self.aggregate_exprs.items.len == 0)
                return error.JoinWithGroupBy;
        }

        /// Entity readers: `Aggregate` → `Scan`; `joinEdge`+`GroupBy` without
        /// `Aggregate` → undefined SELECT/GROUP BY shape.
        fn refuseAggregateOrJoinGroup(self: *const Self) QueryError!void {
            if (self.aggregate_exprs.items.len > 0) return error.AggregateRequiresScan;
            try self.refuseJoinGroupWithoutAggregate();
        }

        fn scanIntoList(self: *Self, comptime Row: type, comptime require_columns: bool, result: *std.array_list.Managed(Row)) QueryError!void {
            try self.refuseJoinGroupWithoutAggregate();
            const alloc = result.allocator;
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            var q = try self.buildQuery(info.fields.len);
            defer q.deinit();
            self.ensureDeadline();
            const start = nowUs();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();

            if (self.limit_val) |lim| {
                const cap: usize = @min(lim, 256);
                if (cap > 0) try result.ensureTotalCapacity(cap);
            }

            var plan: ?sql_scan.NamedColumnPlan(Row) = null;
            while (rows.next()) |row| {
                if (plan == null) plan = sql_scan.resolveNamedColumns(Row, row, &.{});
                const item = try sql_scan.scanRowWithPlan(Row, alloc, row, &plan.?, null, !require_columns, require_columns);
                {
                    errdefer sql_scan.freeDto(Row, alloc, &item);
                    try result.append(item);
                }
            }
            if (rows.nextError()) |e| return e;

            const duration_us: u64 = nowUs() - start;
            if (self.logger.onQuery) |log| {
                log(.{
                    .sql = q.sql,
                    .args = q.args,
                    .duration_us = duration_us,
                    .rows_affected = result.items.len,
                    .table_name = info.table_name,
                });
            }
        }

        /// Exactly one `Scan` row (ent `Only` semantics for DTOs): empty →
        /// `NotFound`, two or more → `NotSingular`. Caps the fetch at 2 rows
        /// (same as `Only`) so a multi-row match fails without materialising
        /// the whole page. Caller owns string fields (`freeDto` / pair with a
        /// single-element `deinitScanRows` if preferred).
        pub fn ScanOne(self: *Self, comptime Row: type) QueryError!Row {
            const prev_limit = self.limit_val;
            defer self.limit_val = prev_limit;
            self.limit_val = @min(prev_limit orelse 2, 2);
            var rows = try self.Scan(Row);
            errdefer deinitScanRows(Row, &rows);
            if (rows.items.len == 0) return error.NotFound;
            if (rows.items.len > 1) return error.NotSingular;
            const item = rows.orderedRemove(0);
            deinitScanRows(Row, &rows);
            return item;
        }

        /// Exactly one `ScanStrict` row — same `Limit(2)` / `NotSingular`
        /// contract as `ScanOne`.
        pub fn ScanOneStrict(self: *Self, comptime Row: type) QueryError!Row {
            const prev_limit = self.limit_val;
            defer self.limit_val = prev_limit;
            self.limit_val = @min(prev_limit orelse 2, 2);
            var rows = try self.ScanStrict(Row);
            errdefer deinitScanRows(Row, &rows);
            if (rows.items.len == 0) return error.NotFound;
            if (rows.items.len > 1) return error.NotSingular;
            const item = rows.orderedRemove(0);
            deinitScanRows(Row, &rows);
            return item;
        }

        /// Arena-owned twin of `ScanOne` (`OnlyIn` for report DTOs). Strings
        /// live in `arena`; release with `arena.deinit()` only — never
        /// `freeDto` / `deinitScanRows`. Empty → `NotFound`; two or more →
        /// `NotSingular` (the arena still owns the scanned rows either way).
        pub fn ScanOneIn(self: *Self, comptime Row: type, arena: *std.heap.ArenaAllocator) QueryError!Row {
            const prev_limit = self.limit_val;
            defer self.limit_val = prev_limit;
            self.limit_val = @min(prev_limit orelse 2, 2);
            const rows = try self.ScanIn(Row, arena);
            if (rows.len == 0) return error.NotFound;
            if (rows.len > 1) return error.NotSingular;
            return rows[0];
        }

        /// Arena-owned twin of `ScanOneStrict`.
        pub fn ScanOneStrictIn(self: *Self, comptime Row: type, arena: *std.heap.ArenaAllocator) QueryError!Row {
            const prev_limit = self.limit_val;
            defer self.limit_val = prev_limit;
            self.limit_val = @min(prev_limit orelse 2, 2);
            const rows = try self.ScanStrictIn(Row, arena);
            if (rows.len == 0) return error.NotFound;
            if (rows.len > 1) return error.NotSingular;
            return rows[0];
        }

        /// First column of the first result row as `i64` (ent `Modify(…).Int()` /
        /// single-value aggregate). Empty → `NotFound`; a second row →
        /// `NotSingular`. Caps the fetch at 2 rows (same as `Only` /
        /// `ScanOne`) so a multi-row match fails without streaming the rest.
        /// Honors `Aggregate` projection and `Modify`. Same `JoinWithGroupBy`
        /// refuse as `Scan` when `joinEdge`+`GroupBy` has no `Aggregate`.
        pub fn ScanInt(self: *Self) QueryError!i64 {
            try self.refuseJoinGroupWithoutAggregate();
            const prev_limit = self.limit_val;
            defer self.limit_val = prev_limit;
            self.limit_val = @min(prev_limit orelse 2, 2);
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            var q = try self.buildQuery(info.fields.len);
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();
            const row = rows.next() orelse {
                if (rows.nextError()) |e| return e;
                return error.NotFound;
            };
            const v = row.getInt(0) orelse return error.TypeMismatch;
            if (rows.next()) |_| return error.NotSingular;
            if (rows.nextError()) |e| return e;
            return v;
        }

        /// Arena-session twin of `ScanInt`. The scalar itself needs no owner;
        /// `arena` is accepted so request handlers can keep one shape
        /// (`AllIn` / `ScanIn` / `ScanIntIn`) without a second code path.
        /// Same errors and `JoinWithGroupBy` refuse as `ScanInt`.
        pub fn ScanIntIn(self: *Self, arena: *std.heap.ArenaAllocator) QueryError!i64 {
            _ = arena;
            return self.ScanInt();
        }

        /// `All`, with every byte the page owns coming from `arena`: the row
        /// slice, every `[]const u8` / slice field, every JSON payload (its
        /// per-entity arena is a child of `arena`), and every eager-loaded
        /// edge. Nothing needs freeing — `arena.deinit()` is the release, and
        /// the rows must **not** be passed to `deinitRows`/`deinitEntity`,
        /// which would free them into the wrong allocator.
        ///
        /// Use it when the request itself owns a `std.heap.ArenaAllocator`
        /// (HTTP handlers, one-shot reports): the whole page disappears with
        /// the request, instead of a per-entity teardown the caller has to
        /// remember. `All`'s caller-owned contract is unchanged.
        pub fn AllIn(self: *Self, arena: *std.heap.ArenaAllocator) QueryError![]Entity {
            return self.readAll(arena.allocator());
        }

        /// Shared implementation of `All` / `AllIn`. `alloc` is the *scan*
        /// allocator — the one that owns the rows — as distinct from
        /// `self.allocator`, which still owns the SQL text and the argument
        /// list released by `q.deinit()` below.
        fn readAll(self: *Self, alloc: std.mem.Allocator) QueryError![]Entity {
            return self.readAllCapture(alloc, false);
        }

        /// `capture_total` (comptime) reads the trailing `COUNT(*) OVER()`
        /// column on the first row into `self.captured_total`.
        fn readAllCapture(self: *Self, alloc: std.mem.Allocator, comptime capture_total: bool) QueryError![]Entity {
            if (comptime capture_total) self.captured_total = null;
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            var q = try self.buildQuery(info.fields.len);
            defer q.deinit();
            self.ensureDeadline();
            const start = nowUs();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();

            const init_cap: usize = if (self.limit_val) |lim| @min(lim, 256) else 0;
            var result = if (init_cap > 0)
                try std.array_list.Managed(Entity).initCapacity(alloc, init_cap)
            else
                std.array_list.Managed(Entity).init(alloc);
            errdefer {
                for (result.items) |*e| deinitEntity(infos, info, e, alloc);
                result.deinit();
            }

            var entity_plan: ?sql_scan.NamedColumnPlan(Entity) = null;
            while (rows.next()) |row| {
                if (comptime capture_total) {
                    if (self.captured_total == null) {
                        const total_idx = row.columnCount() -| 1;
                        self.captured_total = row.getInt(total_idx) orelse return error.TypeMismatch;
                    }
                }
                var entity = if (self.select_cols != null) blk: {
                    if (entity_plan == null) {
                        const maps = comptime entityColumnMaps(info);
                        entity_plan = sql_scan.resolveNamedColumns(Entity, row, &maps);
                    }
                    break :blk try scanEntityNamedWithPlan(Entity, alloc, row, &entity_plan.?);
                } else try scanEntity(info, Entity, alloc, row);
                errdefer deinitEntity(infos, info, &entity, alloc);
                // Joined targets ride the same row; a failure here frees the
                // entity (and any targets scanned before it) via the errdefer.
                try self.loadJoinedEdges(alloc, row, &entity);
                try fillSelectValues(info, alloc, row, &entity, self.join_edges.items);
                try result.append(entity);
            }
            if (rows.nextError()) |e| return e;

            const duration_us: u64 = nowUs() - start;
            if (self.logger.onQuery) |log| {
                log(.{
                    .sql = q.sql,
                    .args = q.args,
                    .duration_us = duration_us,
                    .rows_affected = result.items.len,
                    .table_name = info.table_name,
                });
            }

            for (self.with_edges.items) |we| {
                try self.loadEdges(alloc, we.path, result.items);
            }
            // The backing slice is handed back as-is: with the caller's
            // allocator the page still owns it (`deinitRows` frees it), with
            // an arena the arena does.
            return try result.toOwnedSlice();
        }

        /// Execute the query and return a streaming iterator that yields entities
        /// one row at a time. Unlike All(), this does not load the full result set
        /// into memory — safe for large tables.
        ///
        /// The returned QueryIterator MUST be deinited. Does NOT support
        /// two-query eager edge loading (`WithEdge`); use `All()` for that.
        /// `joinEdge` targets ARE hydrated on each yielded entity, and the
        /// iterator takes ownership of the builder's `joinEdge` descriptors so
        /// it remains self-contained even if the `QueryBuilder` is deinited
        /// before iteration finishes (do not reuse the builder for another
        /// `joinEdge` read after `Iterate()`).
        pub fn Iterate(self: *Self) QueryError!QueryIterator {
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            var q = try self.buildQuery(info.fields.len);
            defer q.deinit();
            self.ensureDeadline();
            const start = nowUs();
            const rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);

            const duration_us: u64 = nowUs() - start;
            if (self.logger.onQuery) |log| {
                log(.{
                    .sql = q.sql,
                    .args = q.args,
                    .duration_us = duration_us,
                    // No row has been read yet — the iterator the caller gets
                    // back has not run — so there is no count to report. `0`
                    // here would read as "the query matched nothing".
                    .rows_affected = 0,
                    .rows_affected_known = false,
                    .table_name = info.table_name,
                });
            }

            const moved_join_edges = self.join_edges;
            self.join_edges = .empty;
            return QueryIterator{
                .rows = rows,
                .allocator = self.allocator,
                .select_cols = self.select_cols,
                .join_edges = moved_join_edges,
            };
        }

        pub fn First(self: *Self) QueryError!?Entity {
            return self.readFirst(self.allocator);
        }

        /// `First`, with the entity owned by `arena` instead of the builder's
        /// allocator: every string/slice field, its JSON payload and its
        /// eager-loaded edges come from `arena`, so `arena.deinit()` is the
        /// release and `deinitEntity` must not be called on the result.
        ///
        /// Returns `null` when nothing matches; the arena is untouched then.
        pub fn FirstIn(self: *Self, arena: *std.heap.ArenaAllocator) QueryError!?Entity {
            return self.readFirst(arena.allocator());
        }

        /// Shared implementation of `First` / `FirstIn`; `alloc` owns the
        /// returned entity (see `readAll`).
        fn readFirst(self: *Self, alloc: std.mem.Allocator) QueryError!?Entity {
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            const prev_limit = self.limit_val;
            defer self.limit_val = prev_limit;
            self.limit_val = @min(prev_limit orelse 1, 1);
            var q = try self.buildQuery(info.fields.len);
            defer q.deinit();
            self.ensureDeadline();
            const start = nowUs();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();

            const row = rows.next() orelse {
                if (rows.nextError()) |e| return e;
                return null;
            };
            var entity = if (self.select_cols != null)
                try scanEntityNamed(info, Entity, alloc, row)
            else
                try scanEntity(info, Entity, alloc, row);
            errdefer deinitEntity(infos, info, &entity, alloc);
            try self.loadJoinedEdges(alloc, row, &entity);
            try fillSelectValues(info, alloc, row, &entity, self.join_edges.items);

            const duration_us: u64 = nowUs() - start;
            if (self.logger.onQuery) |log| {
                log(.{
                    .sql = q.sql,
                    .args = q.args,
                    .duration_us = duration_us,
                    .rows_affected = 1,
                    .table_name = info.table_name,
                });
            }

            for (self.with_edges.items) |we| {
                try self.loadEdges(alloc, we.path, (&entity)[0..1]);
            }
            return entity;
        }

        pub fn Only(self: *Self) QueryError!Entity {
            return self.readOnly(self.allocator);
        }

        /// `Only`, with the entity owned by `arena` instead of the builder's
        /// allocator: every string/slice field, its JSON payload and its
        /// eager-loaded edges come from `arena`, so `arena.deinit()` is the
        /// release and `deinitEntity` must not be called on the result.
        pub fn OnlyIn(self: *Self, arena: *std.heap.ArenaAllocator) QueryError!Entity {
            return self.readOnly(arena.allocator());
        }

        /// Shared implementation of `Only` / `OnlyIn`; `alloc` owns the
        /// returned entity (see `readAll`).
        fn readOnly(self: *Self, alloc: std.mem.Allocator) QueryError!Entity {
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            // Need the first row plus one more to detect NotSingular; without
            // this a mismatched table would stream every row before failing.
            const prev_limit = self.limit_val;
            defer self.limit_val = prev_limit;
            self.limit_val = @min(prev_limit orelse 2, 2);
            var q = try self.buildQuery(info.fields.len);
            defer q.deinit();
            self.ensureDeadline();
            const start = nowUs();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();

            const row = rows.next() orelse {
                if (rows.nextError()) |e| return e;
                return error.NotFound;
            };
            var entity = if (self.select_cols != null)
                try scanEntityNamed(info, Entity, alloc, row)
            else
                try scanEntity(info, Entity, alloc, row);
            errdefer deinitEntity(infos, info, &entity, alloc);
            // Joined targets are scanned from `row` while the driver still
            // holds the first result: a second `next()` (the singularity
            // check below) advances SQLite/MySQL past EOF and leaves the
            // statement/row buffers unusable — loadJoinedEdges after that
            // would silently drop the eager edge. First/All load joins
            // immediately for the same reason.
            try self.loadJoinedEdges(alloc, row, &entity);
            try fillSelectValues(info, alloc, row, &entity, self.join_edges.items);
            if (rows.next()) |_| return error.NotSingular;
            if (rows.nextError()) |e| return e;

            const duration_us: u64 = nowUs() - start;
            if (self.logger.onQuery) |log| {
                log(.{
                    .sql = q.sql,
                    .args = q.args,
                    .duration_us = duration_us,
                    .rows_affected = 1,
                    .table_name = info.table_name,
                });
            }

            for (self.with_edges.items) |we| {
                try self.loadEdges(alloc, we.path, (&entity)[0..1]);
            }
            return entity;
        }

        pub fn IDs(self: *Self) QueryError!std.array_list.Managed(i64) {
            // A textual (uuid) primary key has no id to hand back: SQLite
            // coerces the text to a number (a leading-digit prefix, else 0)
            // and the other dialects would refuse outright, so a list of
            // integers that name no row is the one answer this must not give.
            if (comptime @FieldType(Entity, info.pk_field) != i64) {
                @compileError("IDs() requires an i64 primary key; a textual key has no id to return");
            }
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            // The primary key, not the first declared field: a custom `pk`
            // keeps the declaration order (`fromSchema` injects `id` first only
            // for the default key), so `fields[0]` is the key only by
            // convention.
            var q = try self.buildQueryWithFirst(1, pkColumn(info));
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();

            var result = std.array_list.Managed(i64).init(self.allocator);
            errdefer result.deinit();

            while (rows.next()) |row| {
                const id = row.getInt(0) orelse return error.TypeMismatch;
                try result.append(id);
            }
            if (rows.nextError()) |e| return e;
            return result;
        }

        pub fn Count(self: *Self) QueryError!i64 {
            // Fixed `COUNT(*)` SELECT — does not run `Aggregate(...)` or Modify.
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            var q = try self.buildCountQuery();
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();

            const row = rows.next() orelse {
                if (rows.nextError()) |e| return e;
                // A groupless `HAVING` predicate filters the single aggregate
                // row itself: when it evaluates to false, SQL returns 0 rows
                // rather than a single row with 0.
                if (self.having_pred != null) return 0;
                return error.NotFound;
            };
            return row.getInt(0) orelse return error.TypeMismatch;
        }

        /// Owned paged result: rows + total. Eligible queries fill both from
        /// one windowed `LIMIT/OFFSET` statement; see `paged`.
        /// Callers release entities with `deinit`.
        pub const PagedResult = struct {
            items: std.array_list.Managed(Entity),
            total: i64,

            pub fn deinit(self: *PagedResult) void {
                const allocator = self.items.allocator;
                for (self.items.items) |*e| deinitEntity(infos, info, e, allocator);
                self.items.deinit();
                self.* = undefined;
            }
        };

        /// One-call pagination. When the query shape allows it (single table,
        /// no join/aggregate/group/distinct/having/modify) the total is folded
        /// into the page statement as `COUNT(*) OVER() AS __zent_total`, so
        /// the whole call is **one** SQL round trip. Other shapes fall back to
        /// `Count()` + `All()` (two statements), preserving the unjoined-count
        /// semantics of `Count` under `joinEdge`. An empty page past the first
        /// also asks `Count()` for the real total.
        ///
        /// Returns a `PagedResult`: rows live at `result.items.items` (the
        /// inner `std.array_list.Managed(Entity)`), `result.total` is the
        /// count, and `result.deinit()` frees both entities and the list —
        /// do NOT call `deinitEntity` per row yourself. Contrast with `All()`,
        /// which returns the plain `std.array_list.Managed(Entity)`.
        ///
        /// Refuses `Modify`: `Count` ignores Modify while `All` runs it, so a
        /// callback that adds WHERE/LIMIT would make `total` and `items`
        /// disagree. Use `Count` + `All`/`Scan` yourself when Modify is set.
        ///
        /// Deterministic-order requirement: `paged()` never adds an implicit
        /// `ORDER BY`. Set `OrderBy` / `order_by` yourself, ending with a
        /// unique tiebreaker column (`ORDER BY created_at DESC, id DESC`), or
        /// page boundaries can shift between calls.
        pub fn paged(self: *Self, page: usize, page_size: usize) (QueryError || error{InvalidPageSize})!PagedResult {
            if (page_size == 0) return error.InvalidPageSize;
            // Refuse before Count: Aggregate does not widen Count, but All
            // would then fail mid-call with AggregateRequiresScan.
            try self.refuseAggregateOrJoinGroup();
            if (self.modify_fn != null) return error.PagedIncompatibleWithModify;

            if (self.pagedWindowEligible()) {
                const offset = pageOffset(page, page_size);
                const prev_limit = self.limit_val;
                const prev_offset = self.offset_val;
                const prev_window = self.want_total_window;
                defer {
                    self.limit_val = prev_limit;
                    self.offset_val = prev_offset;
                    self.want_total_window = prev_window;
                }
                self.limit_val = page_size;
                self.offset_val = offset;
                self.want_total_window = true;
                const slice = try self.readAllCapture(self.allocator, true);
                var items = std.array_list.Managed(Entity).fromOwnedSlice(self.allocator, slice);
                if (items.items.len == 0 and offset > 0) {
                    self.want_total_window = false;
                    const total = self.Count() catch |err| {
                        items.deinit();
                        return err;
                    };
                    return .{ .items = items, .total = total };
                }
                return .{
                    .items = items,
                    .total = self.captured_total orelse 0,
                };
            }

            const total = try self.Count();
            if (total == 0) {
                return .{ .items = std.array_list.Managed(Entity).init(self.allocator), .total = 0 };
            }
            const prev_limit = self.limit_val;
            const prev_offset = self.offset_val;
            defer {
                self.limit_val = prev_limit;
                self.offset_val = prev_offset;
            }
            self.limit_val = page_size;
            self.offset_val = pageOffset(page, page_size);
            const items = try self.All();
            return .{ .items = items, .total = total };
        }

        /// `COUNT(*) OVER()` is only equivalent to `Count()` over the same
        /// rows when the page statement has no join/aggregate/group/distinct/
        /// having/modify rewriting the row set or projection. Row-locking
        /// reads (`FOR UPDATE` / `FOR SHARE`) are excluded too: PostgreSQL
        /// rejects window functions in a locking SELECT, and the plain
        /// `Count()` + `All()` split keeps the lock on the page statement.
        fn pagedWindowEligible(self: *const Self) bool {
            return self.join_edges.items.len == 0 and
                self.aggregate_exprs.items.len == 0 and
                self.group_cols.items.len == 0 and
                self.having_pred == null and
                !self.distinct and
                !self.for_update and
                !self.for_share and
                self.modify_fn == null;
        }

        /// One GROUP BY query: `SELECT <col>, COUNT(*) FROM … WHERE … GROUP BY <col>`.
        /// Replaces N separate Count() calls with a single round trip.
        pub const GroupCount = struct { key: i64, count: i64 };

        /// One group row from `AggregateBy`: the group key and the aggregate
        /// result. String/bytes payloads are duped — free with
        /// `freeGroupMetrics`.
        pub const GroupMetric = struct { key: sql.Value, value: sql.Value };

        /// Free duped string/bytes payloads in each entry, then the list.
        pub fn freeGroupMetrics(list: *std.array_list.Managed(GroupMetric)) void {
            for (list.items) |*m| {
                if (m.key == .string) list.allocator.free(m.key.string);
                if (m.key == .bytes) list.allocator.free(m.key.bytes);
                if (m.value == .string) list.allocator.free(m.value.string);
                if (m.value == .bytes) list.allocator.free(m.value.bytes);
            }
            list.deinit();
        }

        fn readAggValue(row: sql_driver.Row, col: usize, allocator: std.mem.Allocator) QueryError!sql.Value {
            if (row.isNull(col)) return .null;
            if (row.getInt(col)) |v| return .{ .int = v };
            if (row.getFloat(col)) |v| return .{ .float = v };
            // The owned getters carry the "copy while the row is current"
            // rule, so the lifetime contract lives in one place.
            if (try row.textDup(allocator, col)) |v| return .{ .string = v };
            if (try row.blobDup(allocator, col)) |v| return .{ .bytes = v };
            return error.TypeMismatch;
        }

        fn findFieldInfo(comptime field_name: []const u8) ?FieldInfo {
            inline for (info.fields) |f| {
                if (std.mem.eql(u8, f.name, field_name) or std.mem.eql(u8, f.column_name, field_name)) return f;
            }
            return null;
        }

        /// Extract a scalar aggregate cell (`Max` / `Min`) dispatched by the
        /// comptime-known schema `FieldType` so type-permissive drivers like
        /// SQLite do not coerce `String` to `.int = 0` or truncate `Float` to
        /// `.int`. Falls back to `readAggValue` when `field_name` is not a
        /// declared field or a mock driver supplies another value kind.
        fn readTypedAggValue(comptime field_name: []const u8, row: sql_driver.Row, col: usize, allocator: std.mem.Allocator) QueryError!sql.Value {
            if (row.isNull(col)) return .null;
            if (comptime findFieldInfo(field_name)) |f| {
                switch (f.field_type) {
                    .int, .time => if (row.getInt(col)) |v| return .{ .int = v },
                    .float => if (row.getFloat(col)) |v| return .{ .float = v },
                    .bool => {
                        if (row.getBool(col)) |v| return .{ .bool = v };
                        if (row.getInt(col)) |v| return .{ .bool = v != 0 };
                    },
                    .bytes => if (row.getBlob(col)) |b| return .{ .bytes = try allocator.dupe(u8, b) },
                    .string, .text, .uuid, .enum_, .decimal, .json, .vector, .other => {
                        if (row.getText(col)) |t| return .{ .string = try allocator.dupe(u8, t) };
                    },
                }
            }
            return readAggValue(row, col, allocator);
        }

        pub fn CountBy(self: *Self, comptime field_name: []const u8) QueryError!std.array_list.Managed(GroupCount) {
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            var q = try self.buildGroupedCountQuery(field_name);
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();

            var result = std.array_list.Managed(GroupCount).init(self.allocator);
            errdefer result.deinit();
            while (rows.next()) |row| {
                try result.append(.{
                    .key = row.getInt(0) orelse return error.TypeMismatch,
                    .count = row.getInt(1) orelse return error.TypeMismatch,
                });
            }
            if (rows.nextError()) |e| return e;
            return result;
        }

        fn scopeHasNeighborsPredLocal(self: *Self, pred: sql.Predicate, buf: *HasScopeBuf) !sql.Predicate {
            return scopeHasNeighborsPred(infos, self.allocator, pred, buf, self.privacy_ctx, self.interceptors);
        }

        fn appendScopedPredicates(self: *Self, selector: *sql.Selector, buf: *HasScopeBuf, qualifier: ?[]const u8) !void {
            if (self.predicates.items.len == 0) return;
            for (self.predicates.items) |pred| {
                const scoped = try self.scopeHasNeighborsPredLocal(pred, buf);
                if (qualifier) |q| {
                    _ = try selector.whereQualified(scoped, q);
                } else {
                    _ = try selector.where(scoped);
                }
            }
        }

        fn appendCursorPredicates(
            self: *const Self,
            selector: *sql.Selector,
            storage: *CursorPredStorage,
            col_sql_override: ?[]const u8,
            pk_col_override: ?[]const u8,
        ) error{ OutOfMemory, InvalidCursor }!void {
            const col = self.cursor_col orelse return;
            const val = self.cursor_val orelse return;
            if (val == .null) return error.InvalidCursor;
            // Validate cursor column against entity fields
            var col_valid = false;
            inline for (info.fields) |f| {
                if (std.mem.eql(u8, f.name, col)) {
                    col_valid = true;
                    break;
                }
            }
            if (!col_valid) return error.InvalidCursor;
            const col_sql = col_sql_override orelse columnName(info, col);
            const pk_col = pk_col_override orelse pkColumn(info);
            if (self.cursor_id) |id_val| {
                // Composite keyset: (col > ?) OR (col = ? AND pk > ?)
                // — ties on the cursor column never drop rows.
                storage.col_cmp = if (self.cursor_desc) sql.LT(col_sql, val) else sql.GT(col_sql, val);
                storage.col_eq = sql.EQ(col_sql, val);
                storage.id_cmp = if (self.cursor_desc)
                    sql.LT(pk_col, id_val)
                else
                    sql.GT(pk_col, id_val);
                storage.and_pred = sql.And(&storage.col_eq, &storage.id_cmp);
                _ = try selector.where(sql.Or(&storage.col_cmp, &storage.and_pred));
            } else {
                // Single-column cursor (backward compatible).
                if (self.cursor_desc) {
                    _ = try selector.where(sql.LT(col_sql, val));
                } else {
                    _ = try selector.where(sql.GT(col_sql, val));
                }
            }
        }

        fn buildGroupedCountQuery(self: *Self, comptime field_name: []const u8) !sql.OwnedQuery {
            const t = sql.Table(info.table_name);
            const col = comptime columnName(info, field_name);
            const key_col = sql.ColumnRef{ .table = null, .name = col, .raw = false };
            const cnt_col = sql.ColumnRef{ .table = null, .name = "COUNT(*)", .raw = true };
            var selector = try sql.Select(self.allocator, self.driver.dialect(), &.{ key_col, cnt_col });
            errdefer selector.deinit();
            _ = selector.from(t);
            var has_scope: HasScopeBuf = .{};
            defer has_scope.deinit(self.allocator);
            try self.appendScopedPredicates(&selector, &has_scope, null);
            var cursor_storage: CursorPredStorage = .{};
            try self.appendCursorPredicates(&selector, &cursor_storage, null, null);
            if (info.soft_delete and !self.with_trashed) {
                _ = try selector.where(sql.IsNull(comptime softDeleteColumn(info)));
            }
            _ = try selector.groupBy(&.{col});
            if (self.having_pred) |pred| {
                _ = selector.having(pred);
            }
            return selector.takeQuery() catch |err| return mapBuildError(err);
        }

        pub fn Exist(self: *Self) QueryError!bool {
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            const prev_limit = self.limit_val;
            defer self.limit_val = prev_limit;
            self.limit_val = @min(prev_limit orelse 1, 1);
            var q = try self.buildQueryImpl(1, null, true);
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();
            const maybe_row = rows.next();
            if (maybe_row == null) {
                if (rows.nextError()) |e| return e;
                return false;
            }
            return true;
        }

        /// `SUM(col)` over the matching rows, as `f64`.
        ///
        /// `error.EmptyAggregate` when no row matched (or every value is NULL):
        /// SQL's `SUM` is NULL there, and "there is no data" is a different
        /// statement from `error.TypeMismatch`, which means a value came back
        /// that is not a number. `SumOrZero` is the variant that answers `0`
        /// instead of the error, and `Max` / `Min` answer `sql.Value` so their
        /// NULL stays visible in the value.
        ///
        /// `error.GroupByNotSupported` on a grouped query: `GROUP BY` yields one
        /// SUM per group and this returns one value, so it would answer for the
        /// first group alone. `AggregateBy` is the grouped form.
        pub fn Sum(self: *Self, comptime field_name: []const u8) AggregateError!f64 {
            if (self.group_cols.items.len > 0) return error.GroupByNotSupported;
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            const col = comptime columnName(info, field_name);
            var qbuf: [128]u8 = undefined;
            const quoted = self.driver.dialect().quoteIdent(&qbuf, col) catch return error.BuildFailed;
            var expr_buf: [160]u8 = undefined;
            const expr = std.fmt.bufPrint(&expr_buf, "SUM({s})", .{quoted}) catch return error.BuildFailed;
            var q = try self.buildAggregateQueryInner(expr, "SUM", col);
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();
            const row = rows.next() orelse {
                if (rows.nextError()) |e| return e;
                return error.NotFound;
            };
            // empty set (or an all-NULL column) makes SQL's SUM NULL; the
            // numeric result parses via the text representation.
            return row.getFloat(0) orelse if (row.isNull(0)) error.EmptyAggregate else error.TypeMismatch;
        }

        /// `AVG(col)` over the matching rows — `error.EmptyAggregate` on an
        /// empty set, exactly as `Sum` (see its doc; `getFloat` answers null
        /// both for a SQL NULL and for a value it cannot read as a number, so
        /// the column's own null check is what tells the two apart).
        ///
        /// `error.GroupByNotSupported` on a grouped query, as `Sum`.
        pub fn Avg(self: *Self, comptime field_name: []const u8) AggregateError!f64 {
            if (self.group_cols.items.len > 0) return error.GroupByNotSupported;
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            const col = comptime columnName(info, field_name);
            var qbuf: [128]u8 = undefined;
            const quoted = self.driver.dialect().quoteIdent(&qbuf, col) catch return error.BuildFailed;
            var expr_buf: [160]u8 = undefined;
            const expr = std.fmt.bufPrint(&expr_buf, "AVG({s})", .{quoted}) catch return error.BuildFailed;
            var q = try self.buildAggregateQueryInner(expr, "AVG", col);
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();
            const row = rows.next() orelse {
                if (rows.nextError()) |e| return e;
                return error.NotFound;
            };
            // As in `Sum`: an empty set is NULL, not a type problem.
            return row.getFloat(0) orelse if (row.isNull(0)) error.EmptyAggregate else error.TypeMismatch;
        }

        /// `MAX(col)` over the matching rows, as `sql.Value` so an empty set
        /// stays the SQL NULL it is (`Sum` names it `error.EmptyAggregate`
        /// instead, having no value to carry it in).
        ///
        /// `error.GroupByNotSupported` on a grouped query, as `Sum`: one
        /// MAX per group, one value returned.
        pub fn Max(self: *Self, comptime field_name: []const u8) AggregateError!sql.Value {
            if (self.group_cols.items.len > 0) return error.GroupByNotSupported;
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            const col = comptime columnName(info, field_name);
            var qbuf: [128]u8 = undefined;
            const quoted = self.driver.dialect().quoteIdent(&qbuf, col) catch return error.BuildFailed;
            var expr_buf: [160]u8 = undefined;
            const expr = std.fmt.bufPrint(&expr_buf, "MAX({s})", .{quoted}) catch return error.BuildFailed;
            var q = try self.buildAggregateQueryInner(expr, "MAX", col);
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();
            const row = rows.next() orelse {
                if (rows.nextError()) |e| return e;
                return error.NotFound;
            };
            return readTypedAggValue(field_name, row, 0, self.allocator);
        }

        /// `MIN(col)` over the matching rows — `Max`'s mirror, `sql.Value.null`
        /// on an empty set and `error.GroupByNotSupported` on a grouped query.
        pub fn Min(self: *Self, comptime field_name: []const u8) AggregateError!sql.Value {
            if (self.group_cols.items.len > 0) return error.GroupByNotSupported;
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            const col = comptime columnName(info, field_name);
            var qbuf: [128]u8 = undefined;
            const quoted = self.driver.dialect().quoteIdent(&qbuf, col) catch return error.BuildFailed;
            var expr_buf: [160]u8 = undefined;
            const expr = std.fmt.bufPrint(&expr_buf, "MIN({s})", .{quoted}) catch return error.BuildFailed;
            var q = try self.buildAggregateQueryInner(expr, "MIN", col);
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();
            const row = rows.next() orelse {
                if (rows.nextError()) |e| return e;
                return error.NotFound;
            };
            return readTypedAggValue(field_name, row, 0, self.allocator);
        }

        /// COALESCE(SUM(field), 0): an empty set yields 0 instead of the
        /// `error.TypeMismatch` a bare `Sum` returns on SQL NULL.
        pub fn SumOrZero(self: *Self, comptime field_name: []const u8) AggregateError!f64 {
            // As the four aggregates above: one value cannot answer a grouped
            // query, where there is one aggregate per group. `AggregateBy` is
            // the API for that.
            if (self.group_cols.items.len > 0) return error.GroupByNotSupported;
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            const col = comptime columnName(info, field_name);
            var qbuf: [128]u8 = undefined;
            const quoted = self.driver.dialect().quoteIdent(&qbuf, col) catch return error.BuildFailed;
            var expr_buf: [180]u8 = undefined;
            const expr = std.fmt.bufPrint(&expr_buf, "COALESCE(SUM({s}), 0)", .{quoted}) catch return error.BuildFailed;
            var q = try self.buildAggregateQueryInner(expr, "COALESCE_SUM", col);
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();
            const row = rows.next() orelse {
                if (rows.nextError()) |e| return e;
                return error.NotFound;
            };
            return row.getFloat(0) orelse return error.TypeMismatch;
        }

        /// Generic single-expression aggregate, e.g. `AggregateOne("COUNT(DISTINCT user_id)")`.
        /// The expression is emitted verbatim — never interpolate user input.
        /// String results are duped; free with the query allocator when
        /// the returned value is `.string`/`.bytes`.
        pub fn AggregateOne(self: *Self, comptime agg_expr: []const u8) AggregateError!sql.Value {
            // As the four aggregates above: one value cannot answer a grouped
            // query, where there is one aggregate per group. `AggregateBy` is
            // the API for that.
            if (self.group_cols.items.len > 0) return error.GroupByNotSupported;
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            var q = try self.buildAggregateQuery(agg_expr);
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();
            const row = rows.next() orelse {
                if (rows.nextError()) |e| return e;
                return error.NotFound;
            };
            return readAggValue(row, 0, self.allocator);
        }

        /// Exact text form of an aggregate (e.g. DECIMAL `SUM`), avoiding
        /// float rounding for money columns. Returns null on SQL NULL.
        /// Caller owns the returned slice (free with the query allocator).
        pub fn AggregateText(self: *Self, comptime agg_expr: []const u8) AggregateError!?[]u8 {
            // As the four aggregates above: one value cannot answer a grouped
            // query, where there is one aggregate per group. `AggregateBy` is
            // the API for that.
            if (self.group_cols.items.len > 0) return error.GroupByNotSupported;
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            var q = try self.buildAggregateQuery(agg_expr);
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();
            const row = rows.next() orelse {
                if (rows.nextError()) |e| return e;
                return error.NotFound;
            };
            if (row.isNull(0)) return null;
            const text = row.getText(0) orelse return error.TypeMismatch;
            return try self.allocator.dupe(u8, text);
        }

        /// Grouped aggregate: `SELECT group_field, <agg_expr> ... GROUP BY
        /// group_field`. When `GroupBy` was already called with extra columns
        /// they are appended after `group_field`. Honors Where/Having and
        /// soft-delete filtering like `CountBy`. `agg_expr` is emitted
        /// verbatim — never interpolate user input.
        /// Caller frees the result with `freeGroupMetrics`.
        pub fn AggregateBy(self: *Self, comptime agg_expr: []const u8, comptime group_field: []const u8) QueryError!std.array_list.Managed(GroupMetric) {
            try self.refuseAggregateOrJoinGroup();
            const pol = try self.checkPolicy();
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            try self.injectPrivacyFilters(pol);
            try self.runInterceptors(.query);
            const t = sql.Table(info.table_name);
            const group_col = comptime columnName(info, group_field);
            const key_col = sql.ColumnRef{ .table = null, .name = group_col, .raw = false };
            const val_col = sql.ColumnRef{ .table = null, .name = agg_expr, .raw = true };
            var selector = try sql.Select(self.allocator, self.driver.dialect(), &.{ key_col, val_col });
            errdefer selector.deinit();
            _ = selector.from(t);
            var has_scope: HasScopeBuf = .{};
            defer has_scope.deinit(self.allocator);
            try self.appendScopedPredicates(&selector, &has_scope, null);
            var cursor_storage: CursorPredStorage = .{};
            try self.appendCursorPredicates(&selector, &cursor_storage, null, null);
            if (info.soft_delete and !self.with_trashed) {
                _ = try selector.where(sql.IsNull(comptime softDeleteColumn(info)));
            }
            if (self.group_cols.items.len > 0) {
                var has_group_col = false;
                for (self.group_cols.items) |gc| {
                    if (std.mem.eql(u8, gc, group_col)) {
                        has_group_col = true;
                        break;
                    }
                }
                if (has_group_col) {
                    _ = try selector.groupBy(self.group_cols.items);
                } else {
                    _ = try selector.groupBy(&.{group_col});
                    _ = try selector.groupBy(self.group_cols.items);
                }
            } else {
                _ = try selector.groupBy(&.{group_col});
            }
            if (self.having_pred) |pred| {
                _ = selector.having(pred);
            }
            var q = selector.takeQuery() catch |err| return mapBuildError(err);
            defer q.deinit();
            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, q.sql, q.args);
            defer rows.deinit();
            var result = std.array_list.Managed(GroupMetric).init(self.allocator);
            errdefer freeGroupMetrics(&result);
            while (rows.next()) |row| {
                const key = try readTypedAggValue(group_field, row, 0, self.allocator);
                errdefer {
                    if (key == .string) self.allocator.free(key.string);
                    if (key == .bytes) self.allocator.free(key.bytes);
                }
                const value = try readAggValue(row, 1, self.allocator);
                errdefer {
                    if (value == .string) self.allocator.free(value.string);
                    if (value == .bytes) self.allocator.free(value.bytes);
                }
                try result.append(.{ .key = key, .value = value });
            }
            if (rows.nextError()) |e| return e;
            return result;
        }

        /// Eager-load `edge_path` for `entities`. `alloc` owns every byte the
        /// loaded edges keep: the slice written back into each parent, the
        /// neighbour rows' strings, and their JSON arenas. It is
        /// `self.allocator` for `All`/`First`/`Only`, and the caller's arena
        /// for `AllIn`/`FirstIn`/`OnlyIn`.
        fn loadEdges(self: *Self, alloc: std.mem.Allocator, edge_path: []const u8, entities: []Entity) !void {
            if (entities.len == 0) return;
            // A head edge served by `joinEdge` is already materialised in the
            // eager field; loading it again would run a second query and
            // overwrite (then double-free) the joined rows (design §5). Dot
            // paths into a joined edge are skipped wholesale — nested loads
            // off a joined target are a v2 shape.
            {
                const head = splitEdgePath(edge_path).head;
                for (self.join_edges.items) |je| {
                    if (std.mem.eql(u8, je.edge_name, head)) return;
                }
            }
            const ptrs = try self.allocator.alloc(*Entity, entities.len);
            defer self.allocator.free(ptrs);
            for (entities, 0..) |*e, i| ptrs[i] = e;
            return loadEdgePath(infos, info, Entity, self.allocator, alloc, self.driver, self.execution_context, ptrs, edge_path, self.privacy_ctx, self.interceptors, self.with_trashed);
        }

        /// Scan a joined target row into the entity's eager edge field — the
        /// one-round-trip counterpart of `loadEdgePath`. m2o/o2o joins match
        /// at most one target, so the slice is a single element. The target's
        /// columns arrive under their `<alias>__<column>` result names and are
        /// read by name (`scan_map`), so a `select` subset scans exactly its
        /// projection; a NULL in the target's primary key means the outer row
        /// matched nothing (LEFT JOIN) and the eager field stays null. The
        /// JSON-arena ownership contract is loadEdgePath's: the target's
        /// document bytes live in a per-entity arena that
        /// `deinitEntityEdges` releases, its strings dupe into `alloc`.
        fn loadJoinedEdges(self: *Self, alloc: std.mem.Allocator, row: sql_driver.Row, entity: *Entity) !void {
            return loadJoinedEdgesSlice(self.join_edges.items, alloc, row, entity);
        }

        fn loadJoinedEdgesSlice(join_edges: []JoinEdgeEntry, alloc: std.mem.Allocator, row: sql_driver.Row, entity: *Entity) !void {
            if (join_edges.len == 0) return;
            inline for (info.edges) |edge| {
                for (join_edges) |*je| {
                    if (!std.mem.eql(u8, je.edge_name, edge.name)) continue;
                    const target_info = comptime edgeTargetInfo(infos, info, edge);
                    const EdgeFieldType = @FieldType(@FieldType(Entity, "edges"), edge.name);
                    const TargetEntity = @typeInfo(@typeInfo(EdgeFieldType).optional.child).pointer.child;
                    // Result-set layout is fixed for the life of this query —
                    // resolve the PK probe once and reuse across All() rows.
                    const pk_idx = je.cached_pk_idx orelse blk: {
                        const idx = sql_scan.findColumnIndex(row, je.pk_result_alias) orelse return error.MissingColumn;
                        je.cached_pk_idx = idx;
                        break :blk idx;
                    };
                    if (row.isNull(pk_idx)) continue;
                    var target = if (comptime @hasField(TargetEntity, "json_arena")) blk: {
                        const arena = try alloc.create(std.heap.ArenaAllocator);
                        arena.* = std.heap.ArenaAllocator.init(alloc);
                        break :blk sql_scan.scanRowNamedMappedWithArena(TargetEntity, alloc, row, je.scan_map, arena) catch |err| {
                            arena.deinit();
                            alloc.destroy(arena);
                            if (err == error.TypeMismatch) explainScanFailure(target_info, TargetEntity, row);
                            return err;
                        };
                    } else sql_scan.scanRowNamedMapped(TargetEntity, alloc, row, je.scan_map) catch |err| {
                        if (err == error.TypeMismatch) explainScanFailure(target_info, TargetEntity, row);
                        return err;
                    };
                    // When an arena was created, `scanRowNamedMappedWithArena`
                    // already attached it to the target; releasing the target
                    // frees the arena and any owning string fields — do not
                    // tear the arena down by hand.
                    errdefer deinitEagerTarget(infos, target_info, &target, alloc);
                    const slice = try alloc.alloc(TargetEntity, 1);
                    slice[0] = target;
                    @field(entity.edges, edge.name) = slice;
                }
            }
        }

        fn buildQuery(self: *Self, comptime column_count: usize) !sql.OwnedQuery {
            return self.buildQueryImpl(column_count, null, false);
        }

        /// `buildQuery`, with the first projected column named explicitly.
        /// `IDs()` uses it to project the primary key — which is not
        /// necessarily the first declared field — and, by naming its own
        /// column, also ignores a caller-supplied `Select(...)`: the method's
        /// contract is the keys of the matching rows, not a projection. A
        /// non-null `first_col` also disables join assembly: an IDs page has
        /// no place to put a joined target.
        fn buildQueryWithFirst(self: *Self, comptime column_count: usize, comptime first_col: ?[]const u8) !sql.OwnedQuery {
            return self.buildQueryImpl(column_count, first_col, false);
        }

        fn buildQueryImpl(
            self: *Self,
            comptime column_count: usize,
            comptime first_col: ?[]const u8,
            comptime exist_one: bool,
        ) !sql.OwnedQuery {
            // Reset per-execution column-index cache in case the caller reuses
            // the same QueryBuilder after modifying its projection/joins.
            for (self.join_edges.items) |*je| je.cached_pk_idx = null;
            // Join assembly for entity reads and for Aggregate+Scan reports.
            // When Aggregate replaces the SELECT (or `exist_one` projects
            // constant `1`), target columns are not projected
            // (`project_join_cols`); the JOINs still run for filter/scope.
            const with_joins = comptime first_col == null;
            const joins_active = with_joins and self.join_edges.items.len > 0;
            const project_join_cols = (!exist_one) and joins_active and self.aggregate_exprs.items.len == 0;
            const t = sql.Table(info.table_name);
            var all_cols: [column_count][]const u8 = undefined;
            inline for (info.fields[0..column_count], 0..) |f, i| all_cols[i] = f.column_name;
            if (comptime first_col) |fc| all_cols[0] = fc;
            const cols: []const []const u8 = if (comptime first_col != null)
                all_cols[0..column_count]
            else
                self.select_cols orelse all_cols[0..column_count];

            // With a join in the statement, every outer-side reference this
            // Owned qualified identifier strings (`table.col` unquoted for
            // `qualifiedIdent` consumers like predicates/`groupBy`, and
            // dialect-quoted `"table"."col"` for `.raw` `ORDER BY` terms).
            // Each entry is its own allocation rather than a slice into one
            // growing `sql.Builder` buffer, so appending more columns can never
            // reallocate and invalidate slices already stored in `selector`.
            var owned_idents: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (owned_idents.items) |s| self.allocator.free(s);
                owned_idents.deinit(self.allocator);
            }
            const allocDotted = struct {
                fn f(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged([]u8), table: []const u8, name: []const u8) ![]const u8 {
                    const s = try allocator.print("{s}.{s}", .{ table, name });
                    {
                        errdefer allocator.free(s);
                        try list.append(allocator, s);
                    }
                    return s;
                }
            }.f;
            const allocQuotedDotted = struct {
                fn f(allocator: std.mem.Allocator, list: *std.ArrayListUnmanaged([]u8), dialect: Dialect, table: []const u8, name: []const u8) ![]const u8 {
                    var b = try sql.Builder.initCapacity(allocator, table.len + name.len + 8, 0, dialect);
                    defer b.deinit();
                    try b.ident(table);
                    try b.writeByte('.');
                    try b.ident(name);
                    const s = try allocator.dupe(u8, b.query().sql);
                    {
                        errdefer allocator.free(s);
                        try list.append(allocator, s);
                    }
                    return s;
                }
            }.f;

            // Function-scoped storage for composite keyset cursor predicate
            // nodes (`sql.Or`/`sql.And` store `*const Predicate`, which must
            // outlive `selector.takeQuery()` below).
            var cursor_storage: CursorPredStorage = .{};

            // Per-join ON-scope slices (LEFT joins): Join values stored in the
            // selector borrow them until `takeQuery` renders, so the release
            // must sit at function scope, not inside the join loop.
            var on_allocs: std.ArrayListUnmanaged([]sql.QualPred) = .empty;
            defer {
                for (on_allocs.items) |s| self.allocator.free(s);
                on_allocs.deinit(self.allocator);
            }

            var joined_columns: ?[]sql.ColumnRef = null;
            defer if (joined_columns) |jc| self.allocator.free(jc);
            var selector = blk: {
                if (comptime exist_one) {
                    const one_col = [_]sql.ColumnRef{.{ .table = null, .name = "1", .raw = true }};
                    break :blk try sql.Select(self.allocator, self.driver.dialect(), &one_col);
                }
                // `all_cols` (and `first_col`) already carry physical column
                // names; only caller-supplied `self.select_cols` holds logical
                // field names that need `columnName` resolution (calling it a
                // second time on `all_cols` corrupts a column whose physical
                // name collides with another field's logical name).
                const resolve_cols = (comptime first_col == null) and self.select_cols != null;
                if (!joins_active) {
                    var columns: [info.fields.len]sql.ColumnRef = undefined;
                    for (cols, 0..) |cname, i| {
                        columns[i] = t.c(if (resolve_cols) columnName(info, cname) else cname);
                    }
                    break :blk try sql.Select(self.allocator, self.driver.dialect(), columns[0..cols.len]);
                }
                // R4: with a join present, outer projections carry the source
                // table qualifier. Target columns project under `<alias>__<column>`
                // for entity reads; Aggregate+Scan skips them (replaced next).
                var count: usize = cols.len;
                if (project_join_cols) {
                    for (self.join_edges.items) |je| count += je.target_columns.len;
                }
                const columns = try self.allocator.alloc(sql.ColumnRef, count);
                joined_columns = columns;
                var n: usize = 0;
                for (cols) |cname| {
                    columns[n] = .{ .table = info.table_name, .name = if (resolve_cols) columnName(info, cname) else cname };
                    n += 1;
                }
                if (project_join_cols) {
                    for (self.join_edges.items) |je| {
                        for (je.target_columns, je.scan_map) |col, m| {
                            columns[n] = .{ .table = je.alias, .name = col, .alias = m.column };
                            n += 1;
                        }
                    }
                }
                break :blk try sql.Select(self.allocator, self.driver.dialect(), columns[0..n]);
            };
            errdefer selector.deinit();
            _ = selector.from(t);
            _ = selector.setDistinct(self.distinct);
            if (self.want_total_window) {
                _ = try selector.addColumn(sql.SelectExpr("COUNT(*) OVER()", paged_total_alias));
            }

            var has_scope: HasScopeBuf = .{};
            defer has_scope.deinit(self.allocator);
            try self.appendScopedPredicates(&selector, &has_scope, if (joins_active) info.table_name else null);
            // The cursor's column spellings qualify like every outer-side
            // reference when a join is present (a bare `id` is ambiguous the
            // moment both sides of the join own one). Unquoted `table.col`
            // because `sql.LT`/`GT`/`EQ` render through `qualifiedIdent`,
            // while cursor `ORDER BY` terms below render dialect-quoted `.raw`
            // SQL when joined.
            const cursor_col_sql: ?[]const u8 = if (self.cursor_col) |col|
                if (joins_active) try allocDotted(self.allocator, &owned_idents, info.table_name, columnName(info, col)) else columnName(info, col)
            else
                null;
            const pk_col_sql = if (joins_active) try allocDotted(self.allocator, &owned_idents, info.table_name, pkColumn(info)) else pkColumn(info);
            try self.appendCursorPredicates(&selector, &cursor_storage, cursor_col_sql, pk_col_sql);
            if (info.soft_delete and !self.with_trashed) {
                // The source's own soft-delete scope qualifies with the source
                // table under a join (both sides may carry the column).
                const sd_col = comptime softDeleteColumn(info);
                const sd_col_joined = comptime (info.table_name ++ "." ++ sd_col);
                _ = try selector.where(sql.IsNull(if (joins_active) sd_col_joined else sd_col));
            }
            if (self.group_cols.items.len > 0) {
                if (joins_active) {
                    // Unquoted `table.col` — `Selector.groupBy` runs
                    // `qualifiedIdent` at render time (same as soft-delete's
                    // `table.deleted_at`).
                    const gcols = try self.allocator.alloc([]const u8, self.group_cols.items.len);
                    defer self.allocator.free(gcols);
                    for (self.group_cols.items, 0..) |gc, i| {
                        gcols[i] = try allocDotted(self.allocator, &owned_idents, info.table_name, gc);
                    }
                    _ = try selector.groupBy(gcols);
                } else {
                    _ = try selector.groupBy(self.group_cols.items);
                }
            }
            if (self.having_pred) |pred| {
                _ = selector.having(pred);
            }
            var resolved_edge_counts: []ResolvedEdgeCount = &.{};
            defer {
                if (resolved_edge_counts.len > 0) {
                    for (resolved_edge_counts) |*rc| rc.preds.deinit(self.allocator);
                    self.allocator.free(resolved_edge_counts);
                }
            }
            if (self.order_edge_counts.items.len > 0) {
                resolved_edge_counts = try self.allocator.alloc(ResolvedEdgeCount, self.order_edge_counts.items.len);
                for (resolved_edge_counts) |*rc| rc.* = .{ .step = undefined, .preds = .empty };
                for (self.order_edge_counts.items, 0..) |pending, i| {
                    resolved_edge_counts[i].step = pending.step;
                    try pending.collect_scope(
                        &resolved_edge_counts[i].preds,
                        self.allocator,
                        self.privacy_ctx,
                        self.interceptors,
                        self.with_trashed,
                        .query,
                    );
                }
            }
            if (self.order_terms.items.len > 0) {
                for (self.order_terms.items) |term| {
                    // A `.column` term qualifies with the source table under a
                    // join (R4); the qualified spelling is rendered raw, since
                    // a `.column` term emits a single identifier.
                    if (joins_active) {
                        switch (term) {
                            .column => |o| {
                                _ = try selector.orderBy(.{ .raw = .{
                                    .sql = try allocQuotedDotted(self.allocator, &owned_idents, self.driver.dialect(), info.table_name, o.name),
                                    .desc = o.desc,
                                } });
                                continue;
                            },
                            // `.expr` / `.raw` carry their own SQL and a
                            // `.vector_distance` term carries a bound value,
                            // which a `.raw` rewrite has no binding site for —
                            // so a distance term is emitted unqualified under a
                            // join. A column both sides own then fails as an
                            // ambiguous reference (loud), never as a wrong
                            // table's values.
                            .expr, .raw, .vector_distance => {},
                        }
                    }
                    _ = try selector.orderBy(term);
                }
            }
            if (self.cursor_col) |col| {
                const col_sql = cursor_col_sql.?;
                const pk_col = pk_col_sql;
                // When cursor pagination is active and the caller did not set
                // explicit ORDER BY terms, default to ORDER BY col ASC/DESC.
                if (self.order_terms.items.len == 0) {
                    if (joins_active) {
                        const quoted = try allocQuotedDotted(self.allocator, &owned_idents, self.driver.dialect(), info.table_name, columnName(info, col));
                        _ = try selector.orderBy(.{ .raw = .{ .sql = quoted, .desc = self.cursor_desc } });
                    } else if (self.cursor_desc) {
                        _ = try selector.orderBy(sql.OrderDesc(col_sql));
                    } else {
                        _ = try selector.orderBy(sql.OrderAsc(col_sql));
                    }
                }
                // Auto-add pk tie-breaker AFTER explicit order terms so user
                // ordering is preserved while keeping keyset pagination stable.
                if (!std.mem.eql(u8, col, info.pk_field)) {
                    var has_id: bool = false;
                    for (self.order_terms.items) |term| {
                        switch (term) {
                            .column => |o| {
                                if (std.mem.eql(u8, o.name, pkColumn(info))) {
                                    has_id = true;
                                    break;
                                }
                            },
                            else => {},
                        }
                    }
                    if (!has_id) {
                        if (joins_active) {
                            const quoted_pk = try allocQuotedDotted(self.allocator, &owned_idents, self.driver.dialect(), info.table_name, pkColumn(info));
                            _ = try selector.orderBy(.{ .raw = .{ .sql = quoted_pk, .desc = self.cursor_desc } });
                        } else if (self.cursor_desc) {
                            _ = try selector.orderBy(sql.OrderDesc(pk_col));
                        } else {
                            _ = try selector.orderBy(sql.OrderAsc(pk_col));
                        }
                    }
                }
            }
            if (joins_active) {
                // One JOIN per entry; the ON is the FK equality (dialect-quoted
                // through qualifiedIdent, schema constants on both sides, no
                // bound argument), and the target's scope chain — soft delete,
                // privacy policy, interceptor chain, then the caller's
                // `where` — qualifies with the join alias at render time.
                // Placement per kind (R2, the deliberate deviation from the
                // three appendQualifiedPred precedents):
                //   INNER → WHERE (same row set as the eager-load contract);
                //   LEFT  → ON, because in WHERE those predicates would turn
                //           the left join into an inner one.
                inline for (info.edges) |edge| {
                    for (self.join_edges.items) |*je| {
                        if (!std.mem.eql(u8, je.edge_name, edge.name)) continue;
                        const target_info = comptime edgeTargetInfo(infos, info, edge);
                        var scope: std.ArrayListUnmanaged(sql.Predicate) = .empty;
                        defer scope.deinit(self.allocator);
                        try appendTargetScopePreds(target_info, &scope, self.allocator, self.privacy_ctx, self.interceptors, self.with_trashed, .query);
                        var join_val = sql.Join{
                            .kind = if (je.kind == .inner) .inner else .left,
                            .table = .{ .name = target_info.table_name, .alias = je.alias },
                            .on_columns = .{
                                .left = je.target_pk_column,
                                .left_qualifier = je.alias,
                                .right = je.source_fk_column,
                                .right_qualifier = info.table_name,
                            },
                        };
                        if (je.kind == .inner) {
                            for (scope.items) |p| _ = try selector.whereQualified(p, je.alias);
                            for (je.preds.items) |p| {
                                const scoped_p = try self.scopeHasNeighborsPredLocal(p, &has_scope);
                                _ = try selector.whereQualified(scoped_p, je.alias);
                            }
                        } else {
                            // The slice outlives `scope` (freed at the end of
                            // this prong): `QualifiedPred` holds copies of the
                            // predicate *values*, and the only pointer-bearing
                            // shapes (`and_`/`or_`/`not_`) point at storage the
                            // policy/interceptor layers already keep alive for
                            // the whole build — the same borrowed-until-render
                            // contract every WHERE predicate has.
                            const qpreds = try self.allocator.alloc(sql.QualPred, scope.items.len + je.preds.items.len);
                            // Copy-then-append again: the batch cleanup only
                            // walks what reached `on_allocs`.
                            {
                                errdefer self.allocator.free(qpreds);
                                try on_allocs.append(self.allocator, qpreds);
                            }
                            var qi: usize = 0;
                            for (scope.items) |p| {
                                qpreds[qi] = .{ .pred = p, .qualifier = je.alias };
                                qi += 1;
                            }
                            for (je.preds.items) |p| {
                                const scoped_p = try self.scopeHasNeighborsPredLocal(p, &has_scope);
                                qpreds[qi] = .{ .pred = scoped_p, .qualifier = je.alias };
                                qi += 1;
                            }
                            join_val.on_qualified = qpreds;
                        }
                        _ = try selector.join(join_val);
                    }
                }
            }
            if (self.limit_val) |n| {
                _ = selector.limit(n);
            }
            if (self.offset_val) |n| {
                _ = selector.offset(n);
            }
            if (self.for_update) {
                // R5: with a join in the statement, PostgreSQL's row lock
                // must stay on the source table — locking the joined
                // target too would be a wider lock than the unjoined read.
                // The source is never aliased, so its alias IS its table
                // name; `writeLockSuffix` emits OF on PostgreSQL only, so
                // SQLite/MySQL are unchanged either way.
                const of: ?[]const u8 = self.for_update_of;
                _ = selector.forUpdateWith(.{
                    .of = if (of) |locked| locked else if (joins_active) info.table_name else null,
                    .skip_locked = self.skip_locked,
                    .nowait = self.nowait,
                });
            } else if (self.for_share) {
                _ = selector.forShare();
            }
            // Dialect-quoted AggExpr helpers allocate into `owned_aggs`; free
            // only after `takeQuery` has copied the SQL (ColumnRef borrows).
            var owned_aggs: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (owned_aggs.items) |s| self.allocator.free(s);
                owned_aggs.deinit(self.allocator);
            }
            try self.applyAggregateProjection(&selector, &owned_aggs);

            var edge_count_ctx = ActiveEdgeCountCtx{ .items = resolved_edge_counts };
            const prev_edge_count_ctx = active_edge_count_ctx;
            if (resolved_edge_counts.len > 0) active_edge_count_ctx = &edge_count_ctx;
            defer active_edge_count_ctx = prev_edge_count_ctx;

            const pre_group_len = selector.group_cols.items.len;
            const pre_order_len = selector.order_terms.items.len;
            try self.applyModifyAndQualifyRoot(&selector, joins_active);
            // If `Modify` aliased the root table (`selector.table.?.alias`),
            // rewrite pre-populated root SELECT columns so they reference the
            // alias instead of the shadowed table name.
            if (selector.table) |tbl| {
                if (tbl.alias) |alias| {
                    for (selector.columns.items) |*col| {
                        if (col.table) |ct| {
                            if (std.mem.eql(u8, ct, info.table_name)) {
                                col.table = alias;
                            }
                        }
                    }
                }
            }
            // If `Modify` introduced a JOIN onto a previously single-table
            // selector, qualify pre-Modify root GROUP BY and ORDER BY columns
            // with `root_qual` so shared columns are not ambiguous.
            if (!joins_active and selector.joins.items.len > 0) {
                const root_qual = if (selector.table) |tbl| (tbl.alias orelse info.table_name) else info.table_name;
                const g_end = @min(pre_group_len, selector.group_cols.items.len);
                for (selector.group_cols.items[0..g_end]) |*gc| {
                    if (std.mem.indexOfScalar(u8, gc.*, '.') == null) {
                        gc.* = try allocDotted(self.allocator, &owned_idents, root_qual, gc.*);
                    }
                }
                const o_end = @min(pre_order_len, selector.order_terms.items.len);
                for (selector.order_terms.items[0..o_end]) |*term| {
                    switch (term.*) {
                        .column => |*o| {
                            if (std.mem.indexOfScalar(u8, o.name, '.') == null) {
                                o.name = try allocDotted(self.allocator, &owned_idents, root_qual, o.name);
                            }
                        },
                        .vector_distance => |*o| {
                            if (std.mem.indexOfScalar(u8, o.column, '.') == null) {
                                o.column = try allocDotted(self.allocator, &owned_idents, root_qual, o.column);
                            }
                        },
                        .expr, .raw => {},
                    }
                }
            }
            // `IDs()` pins the PK projection the same way it ignores
            // `Select(...)`: Modify may append WHERE / order, but must not
            // replace the key column (`setColumns` would otherwise hand back
            // a non-id first column → wrong ints / TypeMismatch).
            if (comptime first_col) |fc| {
                const id_table: ?[]const u8 = if (selector.joins.items.len > 0)
                    (if (selector.table) |tbl| (tbl.alias orelse info.table_name) else info.table_name)
                else
                    null;
                _ = selector.setColumns(&.{.{ .table = id_table, .name = fc, .raw = false }}) catch |err| return mapBuildError(err);
            }
            edge_count_ctx.outer_qual = if (selector.table) |tbl| tbl.alias else null;
            edge_count_ctx.cursor = 0;
            return selector.takeQuery() catch |err| return mapBuildError(err);
        }

        /// When `Aggregate(...)` was called, replace the entity SELECT list
        /// with `group_cols` + aggregate expressions (ent GroupBy+Aggregate).
        /// Runs before `Modify` so a callback can still tweak the statement.
        /// Helper `AggExpr`s with `.column` are rendered through
        /// `Dialect.quoteIdent` into `owned_aggs` (caller frees after SQL build).
        fn applyAggregateProjection(
            self: *Self,
            selector: *sql.Selector,
            owned_aggs: *std.ArrayListUnmanaged([]u8),
        ) BuildError!void {
            if (self.aggregate_exprs.items.len == 0) return;
            const n = self.group_cols.items.len + self.aggregate_exprs.items.len;
            var cols = try std.array_list.Managed(sql.ColumnRef).initCapacity(self.allocator, n);
            defer cols.deinit();
            const qualify = self.join_edges.items.len > 0;
            for (self.group_cols.items) |gc| {
                cols.appendAssumeCapacity(.{
                    .table = if (qualify) info.table_name else null,
                    .name = gc,
                    .raw = false,
                });
            }
            for (self.aggregate_exprs.items) |ae| {
                if (ae.column) |col| {
                    const fn_name = ae.fn_name orelse return error.BuildFailed;
                    const phys_col = columnName(info, col);
                    var qbuf: [128]u8 = undefined;
                    const quoted_col = self.driver.dialect().quoteIdent(&qbuf, phys_col) catch return error.BuildFailed;
                    var tbuf: [128]u8 = undefined;
                    const rendered = if (qualify) blk: {
                        const quoted_tbl = self.driver.dialect().quoteIdent(&tbuf, info.table_name) catch return error.BuildFailed;
                        break :blk if (std.mem.eql(u8, fn_name, "COUNT_DISTINCT"))
                            self.allocator.print("COUNT(DISTINCT {s}.{s})", .{ quoted_tbl, quoted_col }) catch |err| return mapBuildError(err)
                        else
                            self.allocator.print("{s}({s}.{s})", .{ fn_name, quoted_tbl, quoted_col }) catch |err| return mapBuildError(err);
                    } else if (std.mem.eql(u8, fn_name, "COUNT_DISTINCT"))
                        self.allocator.print("COUNT(DISTINCT {s})", .{quoted_col}) catch |err| return mapBuildError(err)
                    else
                        self.allocator.print("{s}({s})", .{ fn_name, quoted_col }) catch |err| return mapBuildError(err);
                    {
                        errdefer self.allocator.free(rendered);
                        try owned_aggs.append(self.allocator, rendered);
                    }
                    cols.appendAssumeCapacity(sql.SelectExpr(rendered, ae.as));
                } else {
                    cols.appendAssumeCapacity(sql.SelectExpr(ae.expr, ae.as));
                }
            }
            _ = selector.setColumns(cols.items) catch |err| return mapBuildError(err);
        }

        fn buildCountQuery(self: *Self) !sql.OwnedQuery {
            // A grouped count is the number of groups, not the size of one
            // group. `SELECT COUNT(*) … GROUP BY …` answers one row per group,
            // so reading its first row counts the first group only, and a
            // predicate that matches nothing produces no row at all — which the
            // caller would see as `error.NotFound` rather than a count of zero.
            // Project a constant per group and count the rows of that derived
            // table: one number either way, and 0 when there is no group.
            //
            // Similarly, `Distinct()` without `GroupBy` must count distinct
            // projected rows rather than `SELECT COUNT(*)` over raw rows.
            const grouped = self.group_cols.items.len > 0;
            const distinct_wrap = self.distinct and !grouped;
            const t = sql.Table(info.table_name);
            var selector = blk: {
                if (distinct_wrap) {
                    var cols_buf: [info.fields.len]sql.ColumnRef = undefined;
                    if (self.select_cols) |scols| {
                        for (scols, 0..) |cname, i| {
                            cols_buf[i] = t.c(columnName(info, cname));
                        }
                        break :blk try sql.Select(self.allocator, self.driver.dialect(), cols_buf[0..scols.len]);
                    } else {
                        inline for (info.fields, 0..) |f, i| {
                            cols_buf[i] = t.c(f.column_name);
                        }
                        break :blk try sql.Select(self.allocator, self.driver.dialect(), cols_buf[0..info.fields.len]);
                    }
                }
                const count_col = sql.ColumnRef{ .table = null, .name = if (grouped) "1" else "COUNT(*)", .raw = true };
                break :blk try sql.Select(self.allocator, self.driver.dialect(), &.{count_col});
            };
            errdefer selector.deinit();
            _ = selector.from(t);
            if (distinct_wrap) _ = selector.setDistinct(true);
            var has_scope: HasScopeBuf = .{};
            defer has_scope.deinit(self.allocator);
            try self.appendScopedPredicates(&selector, &has_scope, null);
            var cursor_storage: CursorPredStorage = .{};
            try self.appendCursorPredicates(&selector, &cursor_storage, null, null);
            if (info.soft_delete and !self.with_trashed) {
                _ = try selector.where(sql.IsNull(comptime softDeleteColumn(info)));
            }
            if (self.group_cols.items.len > 0) {
                _ = try selector.groupBy(self.group_cols.items);
            }
            if (self.having_pred) |pred| {
                _ = selector.having(pred);
            }
            if (!grouped and !distinct_wrap) return selector.takeQuery() catch |err| return mapBuildError(err);

            var inner = selector.takeQuery() catch |err| return mapBuildError(err);
            defer inner.deinit();
            // The alias is load-bearing: PostgreSQL refuses a derived table
            // without one (42601), and it is the spelling SQLite and MySQL
            // accept too. The wrapper binds no argument of its own, so the
            // inner statement's list is the outer's list in the same order —
            // copied, because `inner` owns the original.
            const alias = if (distinct_wrap) "__zent_distinct" else "__zent_groups";
            const text = try self.allocator.print("SELECT COUNT(*) FROM ({s}) AS {s}", .{ inner.sql, alias });
            errdefer self.allocator.free(text);
            return .{
                .sql = text,
                .args = try self.allocator.dupe(sql.Value, inner.args),
                .allocator = self.allocator,
                .dialect = self.driver.dialect(),
            };
        }

        fn buildAggregateQuery(self: *Self, agg_expr: []const u8) !sql.OwnedQuery {
            return self.buildAggregateQueryInner(agg_expr, null, null);
        }

        fn buildAggregateQueryInner(
            self: *Self,
            agg_expr: []const u8,
            comptime agg_fn: ?[]const u8,
            comptime agg_col: ?[]const u8,
        ) !sql.OwnedQuery {
            const t = sql.Table(info.table_name);
            const agg_col_ref = sql.ColumnRef{ .table = null, .name = agg_expr, .raw = true };
            var selector = try sql.Select(self.allocator, self.driver.dialect(), &.{agg_col_ref});
            errdefer selector.deinit();
            _ = selector.from(t);
            var has_scope: HasScopeBuf = .{};
            defer has_scope.deinit(self.allocator);
            try self.appendScopedPredicates(&selector, &has_scope, null);
            var cursor_storage: CursorPredStorage = .{};
            try self.appendCursorPredicates(&selector, &cursor_storage, null, null);
            if (info.soft_delete and !self.with_trashed) {
                _ = try selector.where(sql.IsNull(comptime softDeleteColumn(info)));
            }
            if (self.group_cols.items.len > 0) {
                _ = try selector.groupBy(self.group_cols.items);
            }
            if (self.having_pred) |pred| {
                _ = selector.having(pred);
            }
            try self.applyModifyAndQualifyRoot(&selector, false);
            var qexpr_buf: [320]u8 = undefined;
            if (comptime agg_fn != null and agg_col != null) {
                const has_alias = if (selector.table) |tbl| tbl.alias != null else false;
                if ((selector.joins.items.len > 0 or has_alias) and
                    selector.columns.items.len == 1 and
                    selector.columns.items[0].raw and
                    std.mem.eql(u8, selector.columns.items[0].name, agg_expr))
                {
                    const root_qual = if (selector.table) |tbl| (tbl.alias orelse info.table_name) else info.table_name;
                    var tbuf: [128]u8 = undefined;
                    var cbuf: [128]u8 = undefined;
                    const qt = self.driver.dialect().quoteIdent(&tbuf, root_qual) catch return error.BuildFailed;
                    const qc = self.driver.dialect().quoteIdent(&cbuf, agg_col.?) catch return error.BuildFailed;
                    const qexpr = if (comptime std.mem.eql(u8, agg_fn.?, "COALESCE_SUM"))
                        std.fmt.bufPrint(&qexpr_buf, "COALESCE(SUM({s}.{s}), 0)", .{ qt, qc }) catch return error.BuildFailed
                    else
                        std.fmt.bufPrint(&qexpr_buf, "{s}({s}.{s})", .{ agg_fn.?, qt, qc }) catch return error.BuildFailed;
                    selector.columns.items[0].name = qexpr;
                }
            }
            return selector.takeQuery() catch |err| return mapBuildError(err);
        }
    };
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "EdgeInterceptorSink.addEq dedupes the (column, value) pair" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;

    const Widget = schema("EdgeSinkWidget", .{
        .fields = &.{ field.Int("app_id"), field.String("name") },
    });
    const graph = comptime buildGraph(&.{Widget});
    const info = graph.types[0];

    var preds: std.ArrayListUnmanaged(sql.Predicate) = .empty;
    defer preds.deinit(allocator);

    const Sink = EdgeInterceptorSink(info);
    var sink = Sink{ .preds = &preds, .allocator = allocator };

    // The same interceptor applied twice must collapse: before the fix this
    // emitted `... AND app_id = ? AND app_id = ?` for an eager-loaded target
    // query (the duplicated injected predicate that caused the ambiguity
    // incident).
    try Sink.addEq(&sink, "app_id", .{ .int = 1 });
    try std.testing.expectEqual(@as(usize, 1), preds.items.len);
    try Sink.addEq(&sink, "app_id", .{ .int = 1 });
    try std.testing.expectEqual(@as(usize, 1), preds.items.len);

    // Same column, different value: MUST be kept. Column-only dedupe would let
    // a caller predicate suppress the interceptor-injected tenant value.
    try Sink.addEq(&sink, "app_id", .{ .int = 2 });
    try std.testing.expectEqual(@as(usize, 2), preds.items.len);
}

test "Query builder basic" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGenerator = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGenerator(infos, info);
    const UserQuery = QueryBuilder(infos, info, UserEntity);

    var q = UserQuery.init(std.testing.allocator, undefined, null);
    defer q.deinit();

    _ = try q.Where(&.{sql.EQ("age", .{ .int = 30 })});
    try std.testing.expectEqual(@as(usize, 1), q.predicates.items.len);
}

test "Query builder WithEdge compiles" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGenerator = @import("entity.zig").Entity;

    const Car = schema("Car", .{
        .fields = &.{field.String("model")},
    });

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
        .edges = &.{edge.To("cars", Car)},
    });

    const user_info = comptime fromSchema(User);
    const car_info = comptime fromSchema(Car);
    const infos = &[_]TypeInfo{ user_info, car_info };
    const UserEntity = comptime EntityGenerator(infos, user_info);
    const UserQuery = QueryBuilder(infos, user_info, UserEntity);

    var q = UserQuery.init(std.testing.allocator, undefined, null);
    defer q.deinit();

    _ = try q.WithEdge("cars");
    try std.testing.expectEqual(@as(usize, 1), q.with_edges.items.len);
    try std.testing.expectEqualStrings("cars", q.with_edges.items[0].path);
}

test "WithEdge nested two-level preload" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Comment = schema("Comment", .{
        .fields = &.{
            field.Int("post_id"),
            field.String("body"),
        },
    });
    const Post = schema("Post", .{
        .fields = &.{
            field.Int("user_id"),
            field.String("title"),
        },
        .edges = &.{edge.To("comments", Comment)},
    });
    const User = schema("User", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("posts", Post)},
    });

    const graph = comptime buildGraph(&.{ User, Post, Comment });
    const infos = graph.types;
    const user_info = comptime fromSchema(User);
    const post_info = comptime fromSchema(Post);
    const comment_info = comptime fromSchema(Comment);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    // Seed: user 1 with two posts; post 1 has two comments, post 2 has one.
    const alice_id = id: {
        var b = try root.user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "alice");
        var row = try b.Save();
        defer deinitEntity(infos, user_info, &row, allocator);
        break :id row.id;
    };
    const p1 = id: {
        var b = try root.post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("user_id", alice_id);
        _ = try b.setFieldValue("title", "hello");
        var row = try b.Save();
        defer deinitEntity(infos, post_info, &row, allocator);
        break :id row.id;
    };
    const p2 = id: {
        var b = try root.post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("user_id", alice_id);
        _ = try b.setFieldValue("title", "world");
        var row = try b.Save();
        defer deinitEntity(infos, post_info, &row, allocator);
        break :id row.id;
    };
    {
        var b = try root.comment.Create();
        defer b.deinit();
        _ = try b.setFieldValue("post_id", p1);
        _ = try b.setFieldValue("body", "first");
        var row = try b.Save();
        defer deinitEntity(infos, comment_info, &row, allocator);
    }
    {
        var b = try root.comment.Create();
        defer b.deinit();
        _ = try b.setFieldValue("post_id", p1);
        _ = try b.setFieldValue("body", "second");
        var row = try b.Save();
        defer deinitEntity(infos, comment_info, &row, allocator);
    }
    {
        var b = try root.comment.Create();
        defer b.deinit();
        _ = try b.setFieldValue("post_id", p2);
        _ = try b.setFieldValue("body", "only");
        var row = try b.Save();
        defer deinitEntity(infos, comment_info, &row, allocator);
    }
    // Two-level eager load: user.posts[].comments[] populated in 3 queries.
    var q = root.user.Query();
    defer q.deinit();
    _ = try q.WithEdge("posts.comments");
    const users = try q.All();
    defer {
        for (users.items) |*e| deinitEntity(infos, user_info, e, allocator);
        users.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), users.items.len);
    const posts = users.items[0].edges.posts.?;
    try std.testing.expectEqual(@as(usize, 2), posts.len);
    // Post 1 -> two comments; post 2 -> one comment.
    const c1 = posts[0].edges.comments.?;
    const c2 = posts[1].edges.comments.?;
    try std.testing.expectEqual(@as(usize, 2), c1.len);
    try std.testing.expectEqual(@as(usize, 1), c2.len);
    try std.testing.expectEqualStrings("second", c1[1].body);
    try std.testing.expectEqualStrings("only", c2[0].body);
    try std.testing.expectEqual(@as(i64, p1), posts[0].id);
    try std.testing.expectEqual(@as(i64, p2), posts[1].id);
}

test "WithEdge honors edge order_by + limit" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Comment = schema("FeedComment", .{
        .fields = &.{
            field.Int("post_id"),
            field.String("body"),
        },
    });
    const Post = schema("FeedPost", .{
        .fields = &.{
            field.Int("author_id"),
            field.String("title"),
        },
        .edges = &.{edge.To("comments", Comment).OrderBy("id").Desc().Limit(1).Field("post_id")},
    });

    const graph = comptime buildGraph(&.{ Post, Comment });
    const infos = graph.types;
    const post_info = comptime fromSchema(Post);
    const comment_info = comptime fromSchema(Comment);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    const pid = id: {
        var b = try root.feed_post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("author_id", @as(i64, 1));
        _ = try b.setFieldValue("title", "t");
        var row = try b.Save();
        defer deinitEntity(infos, post_info, &row, allocator);
        break :id row.id;
    };
    inline for (.{ "c1", "c2", "c3" }) |body| {
        var b = try root.feed_comment.Create();
        defer b.deinit();
        _ = try b.setFieldValue("post_id", pid);
        _ = try b.setFieldValue("body", body);
        var row = try b.Save();
        defer deinitEntity(infos, comment_info, &row, allocator);
    }

    var q = root.feed_post.Query();
    defer q.deinit();
    _ = try q.WithEdge("comments");
    const posts = try q.All();
    defer {
        for (posts.items) |*p| deinitEntity(infos, post_info, p, allocator);
        posts.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), posts.items.len);
    const comments = posts.items[0].edges.comments.?;
    // Limit(1) + Desc: only the newest comment per post.
    try std.testing.expectEqual(@as(usize, 1), comments.len);
    try std.testing.expectEqualStrings("c3", comments[0].body);
}

test "Query builder GroupBy and Having" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGenerator = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGenerator(infos, info);
    const UserQuery = QueryBuilder(infos, info, UserEntity);

    var q = UserQuery.init(std.testing.allocator, undefined, null);
    defer q.deinit();

    // Aggregate expressions in HAVING must be Raw — GT quotes the column.
    _ = (try q.GroupBy(&.{"age"})).Having(sql.Raw("COUNT(*) > 1"));
    try std.testing.expectEqual(@as(usize, 1), q.group_cols.items.len);
    try std.testing.expectEqualStrings("age", q.group_cols.items[0]);
    try std.testing.expect(q.having_pred != null);
}

test "Count() on a grouped query answers the group count, not one group's rows" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const CountGroup = schema("CountGroup", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });
    const graph = comptime buildGraph(&.{CountGroup});
    const infos = graph.types;
    const info = comptime fromSchema(CountGroup);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    // Three rows in "a" and one in "b": the number of groups (2) and the size
    // of the first group (3) are different numbers on purpose, so a count that
    // reads one group's row cannot come out looking right.
    inline for (.{ "a", "a", "a", "b" }) |name| {
        var b = try root.count_group.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", name);
        _ = try b.setFieldValue("age", @as(i64, 1));
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }

    var q = root.count_group.Query();
    defer q.deinit();
    _ = try q.GroupBy(&.{"name"});
    try std.testing.expectEqual(@as(i64, 2), try q.Count());

    // A predicate that matches nothing must answer 0. The aggregate spelling
    // produces no group row to read, so this call used to fail with
    // `error.NotFound` — "the query broke", not "the answer is zero".
    var q_none = root.count_group.Query();
    defer q_none.deinit();
    _ = try q_none.GroupBy(&.{"name"});
    _ = try q_none.Where(.{root.count_group.predicates.nameEQ(.{ .string = "zzz" })});
    try std.testing.expectEqual(@as(i64, 0), try q_none.Count());

    // Ungrouped Count() stays the plain row count: the derived table is only
    // for a grouped query, and must not change what an ordinary count means.
    var q_all = root.count_group.Query();
    defer q_all.deinit();
    try std.testing.expectEqual(@as(i64, 4), try q_all.Count());
}

test "Query builder execution methods expose explicit driver error union" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGenerator = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGenerator(infos, info);
    const UserQuery = QueryBuilder(infos, info, UserEntity);
    const QueryError = sql_driver.Error || error{ PrivacyDenied, NotFound, NotSingular, TypeMismatch, ColumnCountMismatch, MissingColumn, InvalidEdge, InvalidCursor, BuildFailed, UuidEdgesUnsupported, InterceptFailed, ModifyRemovedPredicates, ModifyFailed, AggregateRequiresScan, PagedIncompatibleWithModify, JoinWithGroupBy };

    comptime {
        const method_names = .{ "All", "Iterate", "First", "Only", "IDs", "Count", "Exist", "ScanInt" };
        for (method_names) |method_name| {
            const return_type = @typeInfo(@TypeOf(@field(UserQuery, method_name))).@"fn".return_type.?;
            if (@typeInfo(return_type).error_union.error_set != QueryError) {
                @compileError("QueryBuilder." ++ method_name ++ " error set is not explicit");
            }
        }
        // Generic Scan* — pin by monomorphising with a stand-in DTO.
        {
            const Row = struct { n: i64 = 0 };
            const Pin = struct {
                fn scan(q: *UserQuery) QueryError!std.array_list.Managed(Row) {
                    return q.Scan(Row);
                }
                fn scanStrict(q: *UserQuery) QueryError!std.array_list.Managed(Row) {
                    return q.ScanStrict(Row);
                }
                fn scanOne(q: *UserQuery) QueryError!Row {
                    return q.ScanOne(Row);
                }
                fn scanOneStrict(q: *UserQuery) QueryError!Row {
                    return q.ScanOneStrict(Row);
                }
                fn scanIn(q: *UserQuery, arena: *std.heap.ArenaAllocator) QueryError![]Row {
                    return q.ScanIn(Row, arena);
                }
                fn scanStrictIn(q: *UserQuery, arena: *std.heap.ArenaAllocator) QueryError![]Row {
                    return q.ScanStrictIn(Row, arena);
                }
                fn scanOneIn(q: *UserQuery, arena: *std.heap.ArenaAllocator) QueryError!Row {
                    return q.ScanOneIn(Row, arena);
                }
                fn scanOneStrictIn(q: *UserQuery, arena: *std.heap.ArenaAllocator) QueryError!Row {
                    return q.ScanOneStrictIn(Row, arena);
                }
                fn scanIntIn(q: *UserQuery, arena: *std.heap.ArenaAllocator) QueryError!i64 {
                    return q.ScanIntIn(arena);
                }
            };
            for (.{ "scan", "scanStrict", "scanOne", "scanOneStrict", "scanIn", "scanStrictIn", "scanOneIn", "scanOneStrictIn", "scanIntIn" }) |name| {
                const ret = @typeInfo(@TypeOf(@field(Pin, name))).@"fn".return_type.?;
                if (@typeInfo(ret).error_union.error_set != QueryError)
                    @compileError("QueryBuilder." ++ name ++ " error set is not QueryError");
            }
        }
        {
            const paged_ret = @typeInfo(@TypeOf(UserQuery.paged)).@"fn".return_type.?;
            const PagedErr = QueryError || error{InvalidPageSize};
            if (@typeInfo(paged_ret).error_union.error_set != PagedErr)
                @compileError("QueryBuilder.paged error set is not QueryError || InvalidPageSize");
        }
    }

    comptime {
        // The seven single-value aggregates carry two extra members. `Sum` / `Avg`
        // name an empty set `error.EmptyAggregate` — SQL's `SUM`/`AVG` is NULL
        // there, which is not the type problem `TypeMismatch` names. All four
        // refuse a grouped query with `error.GroupByNotSupported`, because
        // `GROUP BY` yields one aggregate per group while these answer with one
        // value, i.e. the first group's. The readers above keep the set they had,
        // so a caller switching over `QueryError` is disturbed by neither member.
        const AggregateError = QueryError || error{ EmptyAggregate, GroupByNotSupported };
        const aggregate_names = .{ "Sum", "Avg", "Max", "Min", "SumOrZero", "AggregateOne", "AggregateText" };
        for (aggregate_names) |method_name| {
            const return_type = @typeInfo(@TypeOf(@field(UserQuery, method_name))).@"fn".return_type.?;
            if (@typeInfo(return_type).error_union.error_set != AggregateError) {
                @compileError("QueryBuilder." ++ method_name ++ " error set is not AggregateError");
            }
        }
    }
}

test "Query builder cursor pagination" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGenerator = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGenerator(infos, info);
    const UserQuery = QueryBuilder(infos, info, UserEntity);

    var q = UserQuery.init(std.testing.allocator, undefined, null);
    defer q.deinit();

    _ = q.Cursor("id", .{ .int = 42 }).Limit(10);
    try std.testing.expectEqualStrings("id", q.cursor_col.?);
    try std.testing.expectEqual(@as(i64, 42), q.cursor_val.?.int);
    try std.testing.expectEqual(@as(usize, 10), q.limit_val.?);
}

test "Query builder CursorAfter sets id" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGenerator = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGenerator(infos, info);
    const UserQuery = QueryBuilder(infos, info, UserEntity);

    var q = UserQuery.init(std.testing.allocator, undefined, null);
    defer q.deinit();

    const entity = UserEntity{ .id = 99, .name = "", .age = 0 };
    _ = q.CursorAfter(entity).Limit(5);
    try std.testing.expectEqualStrings("id", q.cursor_col.?);
    try std.testing.expectEqual(@as(i64, 99), q.cursor_val.?.int);
}

test "query contract tests" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGenerator = @import("entity.zig").Entity;

    const User = schema("User", .{ .fields = &.{ field.String("name"), field.Int("age") } });
    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGenerator(infos, info);
    const QB = QueryBuilder(infos, info, UserEntity);
    const QE = sql_driver.Error || error{ PrivacyDenied, NotFound, NotSingular, TypeMismatch, ColumnCountMismatch, MissingColumn, InvalidEdge, BuildFailed, InvalidCursor, UuidEdgesUnsupported, InterceptFailed, ModifyRemovedPredicates, ModifyFailed, AggregateRequiresScan, PagedIncompatibleWithModify, JoinWithGroupBy };

    comptime {
        // Verify all public query method error sets are explicit
        if (@typeInfo(@typeInfo(@TypeOf(QB.All)).@"fn".return_type.?).error_union.error_set != QE) @compileError("Query.All error set");
        if (@typeInfo(@typeInfo(@TypeOf(QB.Iterate)).@"fn".return_type.?).error_union.error_set != QE) @compileError("Query.Iterate error set");
        if (@typeInfo(@typeInfo(@TypeOf(QB.First)).@"fn".return_type.?).error_union.error_set != QE) @compileError("Query.First error set");
        if (@typeInfo(@typeInfo(@TypeOf(QB.Only)).@"fn".return_type.?).error_union.error_set != QE) @compileError("Query.Only error set");
        if (@typeInfo(@typeInfo(@TypeOf(QB.IDs)).@"fn".return_type.?).error_union.error_set != QE) @compileError("Query.IDs error set");
        if (@typeInfo(@typeInfo(@TypeOf(QB.Count)).@"fn".return_type.?).error_union.error_set != QE) @compileError("Query.Count error set");
        if (@typeInfo(@typeInfo(@TypeOf(QB.Exist)).@"fn".return_type.?).error_union.error_set != QE) @compileError("Query.Exist error set");
        if (@typeInfo(@typeInfo(@TypeOf(QB.ScanInt)).@"fn".return_type.?).error_union.error_set != QE) @compileError("Query.ScanInt error set");
        {
            const Row = struct { n: i64 = 0 };
            const Pin = struct {
                fn scanIn(q: *QB, arena: *std.heap.ArenaAllocator) QE![]Row {
                    return q.ScanIn(Row, arena);
                }
                fn scanStrictIn(q: *QB, arena: *std.heap.ArenaAllocator) QE![]Row {
                    return q.ScanStrictIn(Row, arena);
                }
                fn scanOneIn(q: *QB, arena: *std.heap.ArenaAllocator) QE!Row {
                    return q.ScanOneIn(Row, arena);
                }
                fn scanOneStrictIn(q: *QB, arena: *std.heap.ArenaAllocator) QE!Row {
                    return q.ScanOneStrictIn(Row, arena);
                }
                fn scanIntIn(q: *QB, arena: *std.heap.ArenaAllocator) QE!i64 {
                    return q.ScanIntIn(arena);
                }
            };
            for (.{ "scanIn", "scanStrictIn", "scanOneIn", "scanOneStrictIn", "scanIntIn" }) |name| {
                const ret = @typeInfo(@TypeOf(@field(Pin, name))).@"fn".return_type.?;
                if (@typeInfo(ret).error_union.error_set != QE) @compileError("Query." ++ name ++ " error set");
            }
        }
        const PagedErr = QE || error{InvalidPageSize};
        if (@typeInfo(@typeInfo(@TypeOf(QB.paged)).@"fn".return_type.?).error_union.error_set != PagedErr) @compileError("Query.paged error set");
    }
}

/// Validate **and rewrite** an EntQL expression's idents against the entity
/// in scope. The parser is schema-unaware, so an ident reaches the statement
/// exactly as written; this pass is what gives the expression its addressing
/// semantics. It runs before lowering — that step rewrites `has(...)` into the
/// tuple form, and the edge name, the only thing that says which entity a
/// nested ident belongs to, is gone from it afterwards.
///
/// One ident on a column-bearing predicate resolves by three rules:
///
///   1. Matches a field's API name (`f.name`) → the predicate's column side
///      is rewritten to the field's physical column (`f.column_name`), so a
///      `.StorageKey` field addressed by its API name filters the declared
///      column instead of failing prepare on one that does not exist.
///   2. Matches a physical column name, but no field name → left as written;
///      the physical spelling stays a working address.
///   3. Neither → `error.UnknownField`, the answer `QueryView.whereEq`'s sink
///      gives for the same mistake.
///
/// A name matching one field's API name *and* another field's column name
/// resolves by rule 1: the API name wins, deterministically. Edge names are
/// validated as before, by `lowerHasEdge`'s own `error.UnknownEdge`; the
/// nested expression of `has(...)` is validated and rewritten against the
/// *target* entity, the scope switching with the edge.
fn entqlColumnChecked(comptime scoped: TypeInfo, name: []const u8) ?[]const u8 {
    if (entqlColumnFor(scoped, name)) |col| return col;
    field_suggest.warnUnknownField(scoped, name, "WhereEntQL");
    return null;
}

fn validateEntqlFields(comptime infos: []const TypeInfo, comptime scoped: TypeInfo, pred: *sql.Predicate) error{UnknownField}!void {
    switch (pred.*) {
        .eq, .ne, .gt, .lt, .gte, .lte, .like, .eq_fold => |*op| {
            op.column = entqlColumnChecked(scoped, op.column) orelse return error.UnknownField;
        },
        .in, .not_in => |*op| {
            op.column = entqlColumnChecked(scoped, op.column) orelse return error.UnknownField;
        },
        .or_in => |*op| {
            op.column = entqlColumnChecked(scoped, op.column) orelse return error.UnknownField;
        },
        .like_escaped => |*op| {
            op.column = entqlColumnChecked(scoped, op.column) orelse return error.UnknownField;
        },
        // The EntQL grammar has no vector literal and no distance operator, so
        // the current parser cannot produce this shape. It is validated
        // anyway, exactly like `.like_escaped` next to it, so the three walks
        // over `sql.Predicate` (`hasWithPredOffender`,
        // `joinEdgePredOffender`, this one) stay shape-for-shape — the
        // alternative is a prong that silently skips a name-bearing predicate
        // the day the grammar grows one.
        .vector_distance => |*op| {
            op.column = entqlColumnChecked(scoped, op.column) orelse return error.UnknownField;
        },
        .is_null, .is_not_null => |*column| {
            column.* = entqlColumnChecked(scoped, column.*) orelse return error.UnknownField;
        },
        .in_subquery => |*op| {
            op.column = entqlColumnChecked(scoped, op.column) orelse return error.UnknownField;
        },
        .and_ => |*op| {
            try validateEntqlFields(infos, scoped, @constCast(op.left));
            try validateEntqlFields(infos, scoped, @constCast(op.right));
        },
        .or_ => |*op| {
            try validateEntqlFields(infos, scoped, @constCast(op.left));
            try validateEntqlFields(infos, scoped, @constCast(op.right));
        },
        .not_ => |*inner| try validateEntqlFields(infos, scoped, @constCast(inner.*)),
        // The nested expression addresses the *target* entity, so the scope
        // switches with the edge — which is why this runs before lowering. An
        // unknown edge is not an error here: `lowerHasEdge` answers
        // `error.UnknownEdge` for it, as before.
        .has_edge => |*h| {
            if (h.pred) |nested| {
                inline for (scoped.edges) |e| {
                    if (std.mem.eql(u8, e.name, h.edge_name)) {
                        try validateEntqlFields(infos, edgeTargetInfo(infos, scoped, e), @constCast(nested));
                    }
                }
            }
        },
        // Nothing to address: no column of ours, or a fragment the library did
        // not build (`raw`, policy filters, subquery text).
        .not_has_edge,
        .raw,
        .raw_args,
        .exists_subquery,
        .exists_fn,
        .not_exists_fn,
        .has_neighbors_with,
        .in_select,
        => {},
    }
}

/// The physical column an EntQL ident addresses under the entity in scope, or
/// `null` when nothing does. The rewrite hands back the schema's own string,
/// so nothing is allocated and nothing new needs freeing — the parser's
/// idents are slices of the caller's input, and nothing frees columns.
fn entqlColumnFor(comptime scoped: TypeInfo, name: []const u8) ?[]const u8 {
    // Two loops, field names first: an ident matching one field's API name
    // and another field's `StorageKey` resolves to the *field*, never to the
    // coincidental column.
    inline for (scoped.fields) |f| {
        if (std.mem.eql(u8, f.name, name)) return f.column_name;
    }
    inline for (scoped.fields) |f| {
        if (std.mem.eql(u8, f.column_name, name)) return f.column_name;
    }
    return null;
}

test "Query builder Explain prefixes SQL" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGenerator = @import("entity.zig").Entity;

    const MockDriver = struct {
        pub fn asDriver(self: *@This()) sql_driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn mockExec(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
            unreachable;
        }
        fn mockQuery(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
            unreachable;
        }
        fn mockBeginTx(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) sql_driver.Error!void {
            unreachable;
        }
        fn mockInTransaction(_: *anyopaque) bool {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
            unreachable;
        }

        const vtable = sql_driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };

    var mock = MockDriver{};

    const User = schema("User", .{ .fields = &.{ field.String("name"), field.Int("age") } });
    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGenerator(infos, info);
    const UserQuery = QueryBuilder(infos, info, UserEntity);

    var q = UserQuery.init(std.testing.allocator, mock.asDriver(), null);
    defer q.deinit();

    var plan = try q.Explain(std.testing.allocator, .text);
    defer plan.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("EXPLAIN QUERY PLAN SELECT \"user\".\"id\", \"user\".\"name\", \"user\".\"age\" FROM \"user\"", plan.sql);
}

test "an unread streaming page reaches the log without a row count" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGenerator = @import("entity.zig").Entity;
    const sql_logger = @import("../sql/logger.zig");

    // What the logger saw lives at container level: the callbacks carry no
    // user pointer (same shape as `client.zig`'s SqlSink).
    const Seen = struct {
        var calls: usize = 0;
        var rows: usize = 0;
        var known: bool = false;

        fn onQuery(ctx: sql_logger.LogContext) void {
            calls += 1;
            rows = ctx.rows_affected;
            known = ctx.rows_affected_known;
        }
    };

    const EmptyRows = struct {
        fn next(_: *anyopaque) ?sql_driver.Row {
            return null;
        }
        fn deinit(_: *anyopaque) void {}
        const vtable = sql_driver.Rows.VTable{ .next = next, .deinit = deinit };
    };

    const MockDriver = struct {
        pub fn asDriver(self: *@This()) sql_driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn mockExec(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
            unreachable;
        }
        fn mockQuery(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
            return .{ .ptr = ptr, .vtable = &EmptyRows.vtable };
        }
        fn mockBeginTx(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) sql_driver.Error!void {
            unreachable;
        }
        fn mockInTransaction(_: *anyopaque) bool {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
            unreachable;
        }

        const vtable = sql_driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };

    var mock = MockDriver{};

    const User = schema("User", .{ .fields = &.{ field.String("name"), field.Int("age") } });
    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGenerator(infos, info);
    const UserQuery = QueryBuilder(infos, info, UserEntity);

    var q = UserQuery.init(std.testing.allocator, mock.asDriver(), null);
    defer q.deinit();
    q.logger = .{ .onQuery = Seen.onQuery };

    Seen.calls = 0;
    Seen.known = true;

    // `Iterate` hands the caller a stream that has not been read yet, so no
    // row count exists at the moment of the log call. Shipping the `0`
    // placeholder as a known count is the "statement matched nothing" claim
    // the drivers stopped making in v0.63.0, and the log is the last layer
    // that still made it.
    var it = try q.Iterate();
    defer it.deinit();

    try std.testing.expectEqual(@as(usize, 1), Seen.calls);
    try std.testing.expect(!Seen.known);
    try std.testing.expectEqual(@as(usize, 0), Seen.rows);
}

test "CursorKeyset composite pagination does not drop rows on ties" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const FeedItem = schema("FeedItem", .{
        .fields = &.{
            field.Time("created_at"),
            field.String("body"),
        },
    });
    const graph = comptime buildGraph(&.{FeedItem});
    const infos = graph.types;
    const info = comptime fromSchema(FeedItem);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    // Seed 6 rows with duplicate timestamps (ties the naive cursor drops).
    const times = [_]i64{ 100, 100, 100, 200, 200, 300 };
    for (times) |t| {
        var b = try root.feed_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("created_at", t);
        _ = try b.setFieldValue("body", "x");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }

    var seen = std.AutoHashMap(i64, void).init(allocator);
    defer seen.deinit();
    var collected: usize = 0;
    var cursor_col: []const u8 = "created_at";
    var cursor_val: i64 = 0;
    var cursor_id: i64 = 0;

    while (true) {
        var q = root.feed_item.Query();
        defer q.deinit();
        _ = q.CursorKeyset(cursor_col, .{ .int = cursor_val }, cursor_id, false);
        _ = q.Limit(2);
        const rows = try q.All();
        defer {
            for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
            rows.deinit();
        }
        if (rows.items.len == 0) break;
        for (rows.items) |*e| {
            try std.testing.expect(!seen.contains(e.id));
            try seen.put(e.id, {});
            collected += 1;
            cursor_col = "created_at";
            cursor_val = e.created_at;
            cursor_id = e.id;
        }
    }
    try std.testing.expectEqual(@as(usize, 6), collected);
}

test "WithEdge applies edge filter (only visible comments)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const FComment = schema("FComment", .{
        .fields = &.{
            field.Int("post_id"),
            field.String("body"),
            field.String("status"),
        },
    });
    const FPost = schema("FPost", .{
        .fields = &.{field.String("title")},
        .edges = &.{edge.To("comments", FComment)
            .Field("post_id")
            .WhereRaw("\"status\" = ?", &.{.{ .string = "visible" }})},
    });
    const graph = comptime buildGraph(&.{ FPost, FComment });
    const infos = graph.types;
    const post_info = comptime fromSchema(FPost);
    const comment_info = comptime fromSchema(FComment);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    const pid = id: {
        var b = try root.f_post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("title", "t");
        var row = try b.Save();
        defer deinitEntity(infos, post_info, &row, allocator);
        break :id row.id;
    };
    inline for (.{ .{ "v1", "visible" }, .{ "v2", "visible" }, .{ "h1", "hidden" } }) |seed| {
        var b = try root.f_comment.Create();
        defer b.deinit();
        _ = try b.setFieldValue("post_id", pid);
        _ = try b.setFieldValue("body", seed[0]);
        _ = try b.setFieldValue("status", seed[1]);
        var row = try b.Save();
        defer deinitEntity(infos, comment_info, &row, allocator);
    }

    var q = root.f_post.Query();
    defer q.deinit();
    _ = try q.WithEdge("comments");
    const posts = try q.All();
    defer {
        for (posts.items) |*p| deinitEntity(infos, post_info, p, allocator);
        posts.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), posts.items.len);
    const comments = posts.items[0].edges.comments.?;
    try std.testing.expectEqual(@as(usize, 2), comments.len);
    for (comments) |c| try std.testing.expectEqualStrings("visible", c.status);
}

test "uuid primary key works with create, query and CursorAfter" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const idgen = @import("../core/id.zig");

    const UComment = schema("UComment", .{
        .fields = &.{
            field.String("post_id"),
            field.String("body"),
        },
    });
    const UPost = schema("UPost", .{
        .fields = &.{
            field.UUID("id"),
            field.String("title"),
        },
        .edges = &.{edge.To("comments", UComment).Field("post_id")},
    });
    const graph = comptime buildGraph(&.{ UPost, UComment });
    const infos = graph.types;
    const post_info = comptime fromSchema(UPost);
    const comment_info = comptime fromSchema(UComment);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var uuid_buf: [36]u8 = undefined;
    const pid_str = idgen.format(idgen.uuidv7(1000), &uuid_buf);
    const pid = id: {
        var b = try root.u_post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("id", pid_str);
        _ = try b.setFieldValue("title", "u");
        var row = try b.Save();
        const id_copy = try allocator.dupe(u8, row.id);
        defer deinitEntity(infos, post_info, &row, allocator);
        break :id id_copy;
    };
    defer allocator.free(pid);
    try std.testing.expectEqualStrings(pid_str, pid);

    inline for (.{ "c1", "c2" }) |body| {
        var b = try root.u_comment.Create();
        defer b.deinit();
        _ = try b.setFieldValue("post_id", pid_str);
        _ = try b.setFieldValue("body", body);
        var row = try b.Save();
        defer deinitEntity(infos, comment_info, &row, allocator);
    }

    // Query by uuid id.
    var q = root.u_post.Query();
    defer q.deinit();
    _ = try q.Where(.{root.u_post.predicates.idEQ(.{ .string = pid_str })});
    var posts = try q.All();
    defer {
        for (posts.items) |*p| deinitEntity(infos, post_info, p, allocator);
        posts.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), posts.items.len);

    // Eager edges on a uuid-keyed parent.
    var qe = root.u_post.Query();
    defer qe.deinit();
    _ = try qe.WithEdge("comments");
    const posts_with_edges = try qe.All();
    defer {
        for (posts_with_edges.items) |*p| deinitEntity(infos, post_info, p, allocator);
        posts_with_edges.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), posts_with_edges.items.len);
    const comments = posts_with_edges.items[0].edges.comments.?;
    try std.testing.expectEqual(@as(usize, 2), comments.len);

    // CursorAfter uses the textual id value.
    var q2 = root.u_post.Query();
    defer q2.deinit();
    _ = q2.CursorAfter(posts.items[0]).Limit(10);
    try std.testing.expectEqualStrings(pid_str, q2.cursor_val.?.string);
}

test "Select projects columns and leaves others zero" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Doc = schema("DocProj", .{
        .fields = &.{
            field.String("title"),
            field.String("body"),
        },
    });
    const graph = comptime buildGraph(&.{Doc});
    const infos = graph.types;
    const info = comptime fromSchema(Doc);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    {
        var b = try root.doc_proj.Create();
        defer b.deinit();
        _ = try b.setFieldValue("title", "t1");
        _ = try b.setFieldValue("body", "long body text");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }

    var q = root.doc_proj.Query();
    defer q.deinit();
    _ = q.Select(&.{ "id", "title" });
    const rows = try q.All();
    defer {
        for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
        rows.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    try std.testing.expectEqualStrings("t1", rows.items[0].title);
    // Unselected string field keeps its zero value (empty, read-only).
    try std.testing.expectEqual(@as(usize, 0), rows.items[0].body.len);
}

test "WithEdgeOptions inner join filters parents and honors SQL limit" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");

    const User = Schema("InnerUser", .{
        .fields = &.{field.String("name")},
    });
    const Post = Schema("InnerPost", .{
        .fields = &.{
            field.Int("inner_user_id"),
            field.String("title"),
        },
        .edges = &.{edge.From("author", User).Field("inner_user_id")},
    });
    const UserWithEdge = Schema("InnerUser", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("posts", Post)},
    });

    const graph = comptime buildGraph(&.{ UserWithEdge, Post });
    const infos = graph.types;
    const user_info = comptime fromSchema(UserWithEdge);
    const post_info = comptime fromSchema(Post);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    // Seed: u1 no posts, u2 two posts, u3 no posts.
    for (1..4) |i| {
        var b = try root.inner_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", switch (i) {
            1 => "u1",
            2 => "u2",
            else => "u3",
        });
        var row = try b.Save();
        defer deinitEntity(infos, user_info, &row, allocator);
        if (i == 2) {
            for (0..2) |j| {
                var pb = try root.inner_post.Create();
                defer pb.deinit();
                _ = try pb.setFieldValue("inner_user_id", row.id);
                _ = try pb.setFieldValue("title", if (j == 0) "p1" else "p2");
                var prow = try pb.Save();
                defer deinitEntity(infos, post_info, &prow, allocator);
            }
        }
    }

    // Inner join: only u2 survives; its posts are loaded.
    {
        var q = root.inner_user.Query();
        defer q.deinit();
        _ = try q.WithEdgeOptions("posts", .{ .join = .inner });
        const users = try q.All();
        defer {
            for (users.items) |*e| deinitEntity(infos, user_info, e, allocator);
            users.deinit();
        }
        try std.testing.expectEqual(@as(usize, 1), users.items.len);
        try std.testing.expectEqualStrings("u2", users.items[0].name);
        try std.testing.expectEqual(@as(usize, 2), users.items[0].edges.posts.?.len);
    }

    // Limit skew fix: LIMIT 1 with the inner filter returns u2, not u1.
    {
        var q = root.inner_user.Query();
        defer q.deinit();
        _ = try q.OrderBy(&.{sql.OrderAsc("id")});
        _ = q.Limit(1);
        _ = try q.WithEdgeOptions("posts", .{ .join = .inner, .limit_mode = .after_edges });
        const users = try q.All();
        defer {
            for (users.items) |*e| deinitEntity(infos, user_info, e, allocator);
            users.deinit();
        }
        try std.testing.expectEqual(@as(usize, 1), users.items.len);
        try std.testing.expectEqualStrings("u2", users.items[0].name);
    }

    // Default (left) join keeps everyone.
    {
        var q = root.inner_user.Query();
        defer q.deinit();
        _ = try q.WithEdge("posts");
        const users = try q.All();
        defer {
            for (users.items) |*e| deinitEntity(infos, user_info, e, allocator);
            users.deinit();
        }
        try std.testing.expectEqual(@as(usize, 3), users.items.len);
    }
}

test "IDs projects the primary key, not the first declared field" {
    // `buildQuery(1)` projected `info.fields[0]`, and a custom `pk` keeps the
    // declaration order (`fromSchema` injects `id` first only for the default
    // key), so `IDs()` answered with whatever the first declared field held.
    // Nothing in the tree exercised `IDs()`, which is why it went unnoticed.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Item = schema("IdsItem", .{
        .table_name = "ids_item",
        .pk = "push_id",
        .fields = &.{ field.Int("age"), field.Int("push_id") },
    });
    const info = comptime fromSchema(Item);
    const infos = &[_]TypeInfo{info};

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const Client = client_mod.EntityClient(infos, info);
    const client = Client.init(allocator, driver.asDriver());

    for ([_][2]i64{ .{ 7, 100 }, .{ 9, 200 } }) |pair| {
        var b = try client.Create();
        defer b.deinit();
        _ = try b.setFieldValue("age", pair[0]);
        _ = try b.setFieldValue("push_id", pair[1]);
        var row = try b.Save();
        deinitEntity(infos, info, &row, allocator);
    }

    var q = client.Query();
    defer q.deinit();
    var ids = try q.IDs();
    defer ids.deinit();
    try std.testing.expectEqual(@as(usize, 2), ids.items.len);
    // Sorted here rather than ordered by the query: the assertion is about
    // *which* column came back, not about the rows' order.
    std.mem.sort(i64, ids.items, {}, std.sort.asc(i64));
    try std.testing.expectEqualSlices(i64, &.{ 100, 200 }, ids.items);
}

test "EntQL has/not_has and WithEdgeOptions inner join keep the target's soft-delete scope" {
    // The lowers built `.has_neighbors_with` without the target's soft-delete
    // flag (the payload defaults to false), while the typed `Has{Edge}()` /
    // `NotHas{Edge}()` predicates have always carried it — "a trashed row
    // cannot satisfy an existence filter". So `has(cars)` passed for a parent
    // whose only car was trashed and `not_has(cars)` failed, both disagreeing
    // with the typed predicates, and an inner-joined eager load kept a parent
    // whose `edges.cars` then came back null.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SoftDeleteMixin = @import("../core/mixin.zig").SoftDeleteMixin;

    const UserBase = Schema("SoftUser", .{ .fields = &.{field.String("name")} });
    const Car = Schema("SoftCar", .{
        .fields = &.{ field.Int("soft_user_id"), field.String("model") },
        .edges = &.{edge.From("owner", UserBase).Field("soft_user_id")},
        .mixins = &.{SoftDeleteMixin},
        .soft_delete = true,
    });
    const User = Schema("SoftUser", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("cars", Car)},
    });

    const graph = comptime buildGraph(&.{ User, Car });
    const infos = graph.types;
    const user_info = comptime fromSchema(User);
    const preds = comptime @import("predicate.zig").makePredicates(infos, user_info);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    // One user with exactly one car, then the car is trashed — the user has no
    // live car left, so no existence filter may be satisfied by it.
    var user_id: i64 = 0;
    {
        var b = try root.soft_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "u1");
        var row = try b.Save();
        defer deinitEntity(infos, user_info, &row, allocator);
        user_id = row.id;
    }
    {
        var b = try root.soft_car.Create();
        defer b.deinit();
        _ = try b.setFieldValue("soft_user_id", user_id);
        _ = try b.setFieldValue("model", "c1");
        var row = try b.Save();
        defer deinitEntity(infos, fromSchema(Car), &row, allocator);
    }
    {
        var d = root.soft_car.Delete();
        defer d.deinit();
        try std.testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    // The typed predicates are the reference answer: one user, no live car.
    {
        var q = root.soft_user.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.HasCars()});
        const users = try q.All();
        defer {
            for (users.items) |*e| deinitEntity(infos, user_info, e, allocator);
            users.deinit();
        }
        try std.testing.expectEqual(@as(usize, 0), users.items.len);
    }
    {
        var q = root.soft_user.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.NotHasCars()});
        const users = try q.All();
        defer {
            for (users.items) |*e| deinitEntity(infos, user_info, e, allocator);
            users.deinit();
        }
        try std.testing.expectEqual(@as(usize, 1), users.items.len);
    }

    // The EntQL lowering must answer the same as the typed predicates.
    {
        var q = root.soft_user.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(cars)");
        const users = try q.All();
        defer {
            for (users.items) |*e| deinitEntity(infos, user_info, e, allocator);
            users.deinit();
        }
        try std.testing.expectEqual(@as(usize, 0), users.items.len);
    }
    {
        var q = root.soft_user.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("not_has(cars)");
        const users = try q.All();
        defer {
            for (users.items) |*e| deinitEntity(infos, user_info, e, allocator);
            users.deinit();
        }
        try std.testing.expectEqual(@as(usize, 1), users.items.len);
    }

    // The inner-joined eager load applies the same EXISTS, so the parent is
    // gone from the page rather than present with a null `edges.cars`.
    {
        var q = root.soft_user.Query();
        defer q.deinit();
        _ = try q.WithEdgeOptions("cars", .{ .join = .inner });
        const users = try q.All();
        defer {
            for (users.items) |*e| deinitEntity(infos, user_info, e, allocator);
            users.deinit();
        }
        try std.testing.expectEqual(@as(usize, 0), users.items.len);
    }
}

test "an m2m has() predicate is qualified to the target table" {
    // The M2M EXISTS body joins the junction `j` and the target `t`, and the
    // junction's columns are literally `<table>_id`. The caller's predicates
    // were rendered bare, so an EntQL `has(groups, user_id = …)` — a field
    // Group does not have — bound to `j.user_id`, and since `j.user_id =
    // <outer>.id` is already in the statement the filter degenerated into "the
    // outer row's id is …" and answered without an error. A predicate about the
    // target belongs qualified to it, which makes the unknown field fail at
    // prepare time instead.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");

    const GroupBase = Schema("D5QualGroup", .{ .fields = &.{field.String("name")} });
    const UserBase = Schema("D5QualUser", .{ .fields = &.{field.String("name")} });
    const Group = struct {
        pub const schema_name = GroupBase.schema_name;
        pub const fields = GroupBase.fields;
        pub const edges = &.{edge.To("users", UserBase)};
        pub const indexes = GroupBase.indexes;
    };
    const User = struct {
        pub const schema_name = UserBase.schema_name;
        pub const fields = UserBase.fields;
        pub const edges = &.{edge.To("groups", GroupBase)};
        pub const indexes = UserBase.indexes;
    };

    const graph = comptime buildGraph(&.{ User, Group });
    const infos = graph.types;
    const user_info = comptime fromSchema(User);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var group_ids: [2]i64 = undefined;
    for ([_][]const u8{ "x", "y" }, 0..) |name, i| {
        var b = try root.d5_qual_group.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", name);
        var row = try b.Save();
        defer deinitEntity(infos, fromSchema(Group), &row, allocator);
        group_ids[i] = row.id;
    }
    var user_ids: [2]i64 = undefined;
    for ([_][]const u8{ "u1", "u2" }, 0..) |name, i| {
        var b = try root.d5_qual_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", name);
        var row = try b.Save();
        defer deinitEntity(infos, user_info, &row, allocator);
        user_ids[i] = row.id;
    }
    // u1 belongs to group "x", u2 to group "y".
    for (0..2) |i| {
        var u = root.d5_qual_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", if (i == 0) "u1" else "u2");
        _ = try u.Where(.{root.d5_qual_user.predicates.idEQ(.{ .int = user_ids[i] })});
        _ = try u.AddEdgeIDs("groups", &.{group_ids[i]});
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }

    // A predicate on a real target column keeps working — the qualification
    // does not cost the ordinary case. (This half passes unqualified too: only
    // the target has a `name` column, so it is a regression guard.)
    {
        var q = root.d5_qual_user.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(groups, name = \"x\")");
        const users = try q.All();
        defer {
            for (users.items) |*e| deinitEntity(infos, user_info, e, allocator);
            users.deinit();
        }
        try std.testing.expectEqual(@as(usize, 1), users.items.len);
        try std.testing.expectEqualStrings("u1", users.items[0].name);
    }

    // The field Group does not have must not resolve to the junction's column.
    // It is rejected while the expression is being read — before any SQL is
    // built — because the ident's scope (the target entity) is only known
    // there; after lowering, the tuple form no longer says which entity the
    // column belonged to. (Before the qualification fix this answered a
    // filtered-by-accident row set with no error at all.)
    {
        const entql_sql = try allocator.print("has(groups, user_id = {d})", .{user_ids[0]});
        defer allocator.free(entql_sql);
        var q = root.d5_qual_user.Query();
        defer q.deinit();
        try std.testing.expectError(error.UnknownField, q.WhereEntQL(entql_sql));
    }
}

test "WhereEntQL rejects a field the entity does not have" {
    // The parser is schema-unaware, so an ident used to reach the statement as
    // written: a typo failed at the server (loud, but late and per-dialect),
    // and inside `has(...)` an ident naming a junction column bound to the
    // junction and answered without an error. The pass on the parsed tree,
    // before lowering, now also fixes the addressing: an ident naming a field
    // by its API name is rewritten to the field's physical column, the
    // physical spelling passes through, and anything else is `UnknownField`.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");

    const Pet = Schema("VfPet", .{
        .fields = &.{ field.String("nick"), field.Int("age"), field.String("tag").StorageKey("pet_tag") },
    });
    const OwnerBase = Schema("VfOwner", .{
        .fields = &.{ field.String("name"), field.String("display").StorageKey("full_name") },
    });
    const Owner = struct {
        pub const schema_name = OwnerBase.schema_name;
        pub const fields = OwnerBase.fields;
        pub const edges = &.{edge.To("pets", Pet)};
        pub const indexes = OwnerBase.indexes;
    };
    // Rule-1-vs-rule-2 collision: `display` is one field's API name and — via
    // `StorageKey` — another field's physical column. The table is still
    // creatable: the physical columns (`full_name`, `display`) are distinct.
    const MarkedBase = Schema("VfMarked", .{
        .fields = &.{
            field.String("display").StorageKey("full_name"),
            field.String("remark").StorageKey("display"),
        },
    });

    const graph = comptime buildGraph(&.{ Owner, Pet, MarkedBase });
    const infos = graph.types;

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    // A name the entity does not carry, at the top level and inside `has(...)`.
    {
        var q = root.vf_owner.Query();
        defer q.deinit();
        try std.testing.expectError(error.UnknownField, q.WhereEntQL("nope = 1"));
    }
    {
        var q = root.vf_owner.Query();
        defer q.deinit();
        try std.testing.expectError(error.UnknownField, q.WhereEntQL("has(pets, nope = 1)"));
    }
    {
        // The nested ident is checked against the *target*: `name` is the
        // owner's field, not the pet's.
        var q = root.vf_owner.Query();
        defer q.deinit();
        try std.testing.expectError(error.UnknownField, q.WhereEntQL("has(pets, name = \"x\")"));
    }

    // Rule 1: a `StorageKey` field addressed by its API name is rewritten, so
    // the SQL filters `full_name` — the literal API spelling, a column the
    // `VfOwner` table does not have, is gone from the statement.
    {
        var q = root.vf_owner.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("display = \"x\"");
        var plan = try q.Explain(allocator, .text);
        defer plan.deinit(allocator);
        try std.testing.expect(std.mem.indexOf(u8, plan.sql, "\"full_name\" = ?") != null);
        try std.testing.expect(std.mem.indexOf(u8, plan.sql, "\"display\"") == null);
    }
    // Rule 2: the physical spelling keeps working, untouched.
    {
        var q = root.vf_owner.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("full_name = \"x\"");
        var plan = try q.Explain(allocator, .text);
        defer plan.deinit(allocator);
        try std.testing.expect(std.mem.indexOf(u8, plan.sql, "\"full_name\" = ?") != null);
    }
    // Rule 1 inside `has(...)`: the nested scope is the *target*, and its
    // `StorageKey` field is rewritten the same way.
    {
        var q = root.vf_owner.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(pets, tag = \"x\")");
        var plan = try q.Explain(allocator, .text);
        defer plan.deinit(allocator);
        try std.testing.expect(std.mem.indexOf(u8, plan.sql, "\"pet_tag\" = ?") != null);
    }
    {
        var q = root.vf_owner.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(pets, nick = \"x\") AND name = \"y\"");
        // `age` belongs to the pet, not to the owner a top-level AND is read
        // against — the same scope rule, from the other side.
        var q2 = root.vf_owner.Query();
        defer q2.deinit();
        try std.testing.expectError(error.UnknownField, q2.WhereEntQL("has(pets, nick = \"x\") AND age > 3"));
    }
    // Field name wins over a coincidental column name: `display` is the API
    // name of one `VfMarked` field and the physical column of another. The
    // field spelling resolves, so the predicate addresses `full_name`, not
    // the column that happens to be called `display` (which the SELECT list
    // still carries — the `= ?` suffix is what pins the predicate here).
    {
        var q = root.vf_marked.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("display = \"x\"");
        var plan = try q.Explain(allocator, .text);
        defer plan.deinit(allocator);
        try std.testing.expect(std.mem.indexOf(u8, plan.sql, "\"full_name\" = ?") != null);
        try std.testing.expect(std.mem.indexOf(u8, plan.sql, "\"display\" = ") == null);
    }
}

test "AllOwned answers the same rows as All under one release" {
    // The additive contract has to be behaviour-identical to `All()` or a
    // migration onto it changes what a caller sees; only the release differs,
    // so the rows are compared one by one. `owned.deinit()` frees every
    // string field as well as the list, which `std.testing.allocator` reports
    // as a leak if it does not.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const User = Schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    const user_info = comptime fromSchema(User);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());
    for (0..3) |i| {
        var b = try root.user.Create();
        defer b.deinit();
        const name = try allocator.print("u{d}", .{i});
        defer allocator.free(name);
        _ = try b.setFieldValue("name", name);
        _ = try b.setFieldValue("age", 30);
        var row = try b.Save();
        defer deinitEntity(infos, user_info, &row, allocator);
    }

    var q = root.user.Query();
    defer q.deinit();
    var owned = try q.AllOwned();
    defer owned.deinit();

    var q_plain = root.user.Query();
    defer q_plain.deinit();
    var plain = try q_plain.All();
    defer q_plain.deinitRows(&plain);

    try std.testing.expectEqual(@as(usize, 3), owned.items.items.len);
    try std.testing.expectEqual(plain.items.len, owned.items.items.len);
    for (plain.items, owned.items.items) |expected, actual| {
        try std.testing.expectEqual(expected.id, actual.id);
        try std.testing.expectEqualStrings(expected.name, actual.name);
        try std.testing.expectEqual(expected.age, actual.age);
    }
}

test "OwnedRows deinit twice is a no-op, not a double free" {
    // The list comes back empty from the shared helper, so the second call
    // finds nothing to free — the same guarantee `deinitRows` gives a bare
    // page. A caller that runs both `defer owned.deinit()` and an explicit
    // call must not crash.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const User = Schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    const user_info = comptime fromSchema(User);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());
    for (0..2) |i| {
        var b = try root.user.Create();
        defer b.deinit();
        const name = try allocator.print("u{d}", .{i});
        defer allocator.free(name);
        _ = try b.setFieldValue("name", name);
        _ = try b.setFieldValue("age", 30);
        var row = try b.Save();
        defer deinitEntity(infos, user_info, &row, allocator);
    }

    var q = root.user.Query();
    defer q.deinit();
    var owned = try q.AllOwned();
    // Non-empty first: a second deinit of an empty page proves nothing about
    // whether the first one released the rows.
    try std.testing.expectEqual(@as(usize, 2), owned.items.items.len);

    owned.deinit();
    try std.testing.expectEqual(@as(usize, 0), owned.items.items.len);
    owned.deinit();
    try std.testing.expectEqual(@as(usize, 0), owned.items.items.len);
}

test "paged folds the total into one windowed statement (and falls back to Count on an empty later page)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const ConnPool = @import("../sql/pool.zig").ConnPool;

    const User = Schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });
    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    const user_info = comptime fromSchema(User);

    var pool = try ConnPool(sqlite_driver.SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !sqlite_driver.SQLiteDriver {
                return sqlite_driver.SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 4,
        .health_check_on_borrow = false,
        .statement_cache = false,
        .max_retries = 0,
    });
    defer pool.deinit();
    const drv = pool.asDriver();
    try migrate.migrateSchema(allocator, drv, infos);
    const root = client_mod.makeClient(infos, allocator, drv);
    for (0..3) |i| {
        var b = try root.user.Create();
        defer b.deinit();
        const name = try allocator.print("u{d}", .{i});
        defer allocator.free(name);
        _ = try b.setFieldValue("name", name);
        _ = try b.setFieldValue("age", 30);
        var row = try b.Save();
        defer deinitEntity(infos, user_info, &row, allocator);
    }

    // Eligible page: one statement carries both rows and total.
    var stats: sql_driver.QueryStats = .{};
    var q = root.user.Query();
    defer q.deinit();
    _ = q.withStats(&stats);
    var page = try q.paged(1, 2);
    defer page.deinit();
    try std.testing.expectEqual(@as(i64, 3), page.total);
    try std.testing.expectEqual(@as(usize, 2), page.items.items.len);
    try std.testing.expectEqual(@as(usize, 1), stats.statementCount());

    // Offset past the end: windowed page returns no rows, so Count resolves
    // the real total (two statements).
    var stats_empty: sql_driver.QueryStats = .{};
    var q2 = root.user.Query();
    defer q2.deinit();
    _ = q2.withStats(&stats_empty);
    var empty = try q2.paged(3, 2);
    defer empty.deinit();
    try std.testing.expectEqual(@as(i64, 3), empty.total);
    try std.testing.expectEqual(@as(usize, 0), empty.items.items.len);
    try std.testing.expectEqual(@as(usize, 2), stats_empty.statementCount());

    // Row-locked reads cannot carry a window function on PostgreSQL, so they
    // stay on the Count() + All() path.
    var lock_q = root.user.Query();
    defer lock_q.deinit();
    _ = lock_q.ForUpdate();
    try std.testing.expect(!lock_q.pagedWindowEligible());
    var share_q = root.user.Query();
    defer share_q.deinit();
    _ = share_q.ForShare();
    try std.testing.expect(!share_q.pagedWindowEligible());

    // A page number is caller data: an overflowing offset clamps at the SQL
    // integer range instead of panicking on `(page - 1) * page_size`.
    var big_q = root.user.Query();
    defer big_q.deinit();
    _ = big_q.Page(std.math.maxInt(usize), 4);
    try std.testing.expectEqual(@as(?usize, @intCast(std.math.maxInt(i64))), big_q.offset_val);
    _ = big_q.Page(0, 4);
    try std.testing.expectEqual(@as(?usize, 0), big_q.offset_val);
    try std.testing.expectEqual(@as(usize, 0), pageOffset(0, 4));
    try std.testing.expectEqual(@as(usize, @intCast(std.math.maxInt(i64))), pageOffset(std.math.maxInt(usize), 4));

    // End to end: the clamped offset yields an empty windowed page and the
    // fallback Count still reports the real total.
    var q3 = root.user.Query();
    defer q3.deinit();
    var far = try q3.paged(std.math.maxInt(usize), 4);
    defer far.deinit();
    try std.testing.expectEqual(@as(i64, 3), far.total);
    try std.testing.expectEqual(@as(usize, 0), far.items.items.len);
}

test "an OwnedRows and a PagedResult release in either order" {
    // The confusion this type exists to prevent: both shapes are released by
    // one `deinit()`, and reading the wrong one's release for the other is a
    // double free. They own disjoint memory, so either order works — and the
    // memory of whichever is still alive stays readable after the other is
    // released.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const User = Schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    const user_info = comptime fromSchema(User);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());
    for (0..3) |i| {
        var b = try root.user.Create();
        defer b.deinit();
        const name = try allocator.print("u{d}", .{i});
        defer allocator.free(name);
        _ = try b.setFieldValue("name", name);
        _ = try b.setFieldValue("age", 30);
        var row = try b.Save();
        defer deinitEntity(infos, user_info, &row, allocator);
    }

    // Rows first, then the page.
    {
        var q = root.user.Query();
        defer q.deinit();
        var owned = try q.AllOwned();

        var q_paged = root.user.Query();
        defer q_paged.deinit();
        var page = try q_paged.paged(1, 2);
        try std.testing.expectEqual(@as(i64, 3), page.total);
        try std.testing.expectEqual(@as(usize, 2), page.items.items.len);

        owned.deinit();
        // The page is its own list and its own entities; releasing the page
        // here would be the migration bug, so it is still fully readable.
        try std.testing.expectEqualStrings("u0", page.items.items[0].name);
        page.deinit();
    }

    // Page first, then the rows.
    {
        var q = root.user.Query();
        defer q.deinit();
        var owned = try q.AllOwned();

        var q_paged = root.user.Query();
        defer q_paged.deinit();
        var page = try q_paged.paged(2, 2);
        try std.testing.expectEqual(@as(usize, 1), page.items.items.len);

        page.deinit();
        try std.testing.expectEqual(@as(usize, 3), owned.items.items.len);
        try std.testing.expectEqualStrings("u2", owned.items.items[2].name);
        owned.deinit();
    }
}

// ------------------------------------------------------------------
// Controlled JOIN (joinEdge) — v1
// ------------------------------------------------------------------

const JoinMockDriver = struct {
    dialect_value: Dialect = .sqlite,

    pub fn asDriver(self: *@This()) sql_driver.Driver {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn mockExec(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
        unreachable;
    }
    fn mockQuery(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
        unreachable;
    }
    fn mockBeginTx(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
        unreachable;
    }
    fn mockClose(_: *anyopaque) void {}
    fn mockDialect(ptr: *anyopaque) Dialect {
        const self: *JoinMockDriver = @ptrCast(@alignCast(ptr));
        return self.dialect_value;
    }
    fn mockPing(_: *anyopaque) sql_driver.Error!void {
        unreachable;
    }
    fn mockInTransaction(_: *anyopaque) bool {
        unreachable;
    }
    fn mockBeginSavepoint(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
        unreachable;
    }

    const vtable = sql_driver.Driver.VTable{
        .exec = mockExec,
        .query = mockQuery,
        .beginTx = mockBeginTx,
        .close = mockClose,
        .dialect = mockDialect,
        .ping = mockPing,
        .inTransaction = mockInTransaction,
        .beginSavepoint = mockBeginSavepoint,
    };
};

test "joinEdge admission mirrors addEdgeFields' FK injection (o2m/m2m are a compile error)" {
    // The @compileError itself cannot be exercised in-tree (it fails the
    // build by design), so this pins the *predicate* that guard branches on:
    // the exact admission test addEdgeFields (codegen/graph.zig) applies
    // before injecting a FK column. A To edge's FK lives in the target, so a
    // join there would multiply rows under LIMIT — never admissible.
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;

    const AdmCustomer = schema("JoinAdmCustomer", .{ .fields = &.{field.String("name")} });
    const AdmOrder = schema("JoinAdmOrder", .{
        .fields = &.{field.Int("buyer_id")},
        .edges = &.{edge.From("buyer", AdmCustomer).Field("buyer_id")},
    });
    const AdmCustomerTo = schema("JoinAdmCustomerTo", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("orders", AdmOrder)},
    });

    const graph = comptime buildGraph(&.{ AdmCustomer, AdmOrder, AdmCustomerTo });
    const infos = graph.types;
    comptime {
        if (!joinEdgeAdmissible(infos[1].edges[0])) @compileError("an m2o From edge must be joinEdge-admissible");
        if (joinEdgeAdmissible(infos[2].edges[0])) @compileError("an o2m To edge must not be joinEdge-admissible");
    }
}

test "joinEdge SQL: m2o inner pins projection aliases, ON columns and outer qualification" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const EntityGenerator = @import("entity.zig").Entity;

    const PinCustomer = schema("JoinPinCustomer", .{ .fields = &.{field.String("name")} });
    const PinOrder = schema("JoinPinOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.Int("amount") },
        .edges = &.{edge.From("buyer", PinCustomer).Field("buyer_id")},
    });

    const graph = comptime buildGraph(&.{ PinCustomer, PinOrder });
    const infos = graph.types;
    const order_info = infos[1];
    const OrderEntity = comptime EntityGenerator(infos, order_info);
    const OrderQuery = QueryBuilder(infos, order_info, OrderEntity);

    var mock = JoinMockDriver{};
    var q = OrderQuery.init(allocator, mock.asDriver(), null);
    defer q.deinit();
    _ = try q.joinEdge("buyer", .inner, .{});
    const built = try q.buildQuery(order_info.fields.len);
    defer built.deinit();

    // R4: the outer projection is source-qualified; the target projects its
    // fields in field order under `<alias>__<column>` (the alias defaults to
    // the edge *name* — "buyer", not the table name); the ON is the FK
    // equality with no bound argument. Never `*`.
    try std.testing.expectEqualStrings(
        "SELECT \"join_pin_order\".\"id\", \"join_pin_order\".\"buyer_id\", \"join_pin_order\".\"amount\", " ++
            "\"buyer\".\"id\" AS \"buyer__id\", \"buyer\".\"name\" AS \"buyer__name\" " ++
            "FROM \"join_pin_order\" INNER JOIN \"join_pin_customer\" \"buyer\" " ++
            "ON \"buyer\".\"id\" = \"join_pin_order\".\"buyer_id\"",
        built.sql,
    );
    try std.testing.expectEqual(@as(usize, 0), built.args.len);
}

test "joinEdge SQL: LEFT puts the target scope in ON, INNER in WHERE (R2)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const mixin = @import("../core/mixin.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const EntityGenerator = @import("entity.zig").Entity;

    const SoftCustomer = schema("JoinPinSoftCustomer", .{
        .fields = &.{field.String("name")},
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const SoftOrder = schema("JoinPinSoftOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.Int("amount") },
        .edges = &.{edge.From("buyer", SoftCustomer).Field("buyer_id")},
    });

    const graph = comptime buildGraph(&.{ SoftCustomer, SoftOrder });
    const infos = graph.types;
    const order_info = infos[1];
    const OrderEntity = comptime EntityGenerator(infos, order_info);
    const OrderQuery = QueryBuilder(infos, order_info, OrderEntity);

    // LEFT: the target's soft-delete scope is part of the ON clause — in
    // WHERE it would turn the left join into an inner one. There is no WHERE
    // at all in this statement (the source is not soft-deleting).
    {
        var mock = JoinMockDriver{};
        var q = OrderQuery.init(allocator, mock.asDriver(), null);
        defer q.deinit();
        _ = try q.joinEdge("buyer", .left, .{});
        const built = try q.buildQuery(order_info.fields.len);
        defer built.deinit();
        try std.testing.expectEqualStrings(
            "SELECT \"join_pin_soft_order\".\"id\", \"join_pin_soft_order\".\"buyer_id\", \"join_pin_soft_order\".\"amount\", " ++
                "\"buyer\".\"id\" AS \"buyer__id\", \"buyer\".\"name\" AS \"buyer__name\", " ++
                "\"buyer\".\"deleted_at\" AS \"buyer__deleted_at\" " ++
                "FROM \"join_pin_soft_order\" LEFT JOIN \"join_pin_soft_customer\" \"buyer\" " ++
                "ON \"buyer\".\"id\" = \"join_pin_soft_order\".\"buyer_id\" AND \"buyer\".\"deleted_at\" IS NULL",
            built.sql,
        );
        try std.testing.expectEqual(@as(usize, 0), built.args.len);
        try std.testing.expect(std.mem.indexOf(u8, built.sql, " WHERE ") == null);
    }

    // INNER: the same predicate is a WHERE condition, exactly as the
    // three appendQualifiedPred precedents render it.
    {
        var mock = JoinMockDriver{};
        var q = OrderQuery.init(allocator, mock.asDriver(), null);
        defer q.deinit();
        _ = try q.joinEdge("buyer", .inner, .{});
        const built = try q.buildQuery(order_info.fields.len);
        defer built.deinit();
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "INNER JOIN \"join_pin_soft_customer\" \"buyer\" ON \"buyer\".\"id\" = \"join_pin_soft_order\".\"buyer_id\" WHERE \"buyer\".\"deleted_at\" IS NULL") != null);
    }
}

test "joinEdge SQL: select subset, custom alias, caller where and interceptor all qualify with the alias" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const mixin = @import("../core/mixin.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const EntityGenerator = @import("entity.zig").Entity;

    const SoftCustomer = schema("JoinPinSoft2Customer", .{
        .fields = &.{field.String("name")},
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const SoftOrder = schema("JoinPinSoft2Order", .{
        .fields = &.{ field.Int("buyer_id"), field.Int("amount") },
        .edges = &.{edge.From("buyer", SoftCustomer).Field("buyer_id")},
    });

    const graph = comptime buildGraph(&.{ SoftCustomer, SoftOrder });
    const infos = graph.types;
    const order_info = infos[1];
    const OrderEntity = comptime EntityGenerator(infos, order_info);
    const OrderQuery = QueryBuilder(infos, order_info, OrderEntity);

    // A multi-tenant interceptor writes app-level equality through the
    // target's own sink; a caller `where` refines it. Both must qualify with
    // the *custom* alias ("c"), and the target's pk stays in the projection —
    // it is what LEFT-join match detection reads.
    var mock = JoinMockDriver{};
    var q = OrderQuery.init(allocator, mock.asDriver(), null);
    defer q.deinit();
    var chain = intercept.InterceptorChain.init(allocator);
    defer chain.deinit();
    try chain.use(.{ .intercept = struct {
        fn inject(ctx: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
            _ = ctx;
            try view.whereEq("name", .{ .string = "acme" });
        }
    }.inject });
    q.interceptors = &chain;

    _ = try q.joinEdge("buyer", .inner, .{
        .where = &.{sql.EQ("name", .{ .string = "zzz" })},
        .select = &.{"name"},
        .alias = "c",
    });
    const built = try q.buildQuery(order_info.fields.len);
    defer built.deinit();

    try std.testing.expectEqualStrings(
        "SELECT \"join_pin_soft2_order\".\"id\", \"join_pin_soft2_order\".\"buyer_id\", \"join_pin_soft2_order\".\"amount\", " ++
            "\"c\".\"id\" AS \"c__id\", \"c\".\"name\" AS \"c__name\" " ++
            "FROM \"join_pin_soft2_order\" INNER JOIN \"join_pin_soft2_customer\" \"c\" " ++
            "ON \"c\".\"id\" = \"join_pin_soft2_order\".\"buyer_id\" " ++
            "WHERE \"c\".\"deleted_at\" IS NULL AND \"c\".\"name\" = ? AND \"c\".\"name\" = ?",
        built.sql,
    );
    try std.testing.expectEqual(@as(usize, 2), built.args.len);
    try std.testing.expectEqualStrings("acme", built.args[0].string);
    try std.testing.expectEqualStrings("zzz", built.args[1].string);

    // PostgreSQL: the qualified predicates' placeholders stay in SQL order.
    var pg_mock = JoinMockDriver{ .dialect_value = .postgres };
    var pq = OrderQuery.init(allocator, pg_mock.asDriver(), null);
    defer pq.deinit();
    _ = try pq.joinEdge("buyer", .inner, .{});
    const pbuilt = try pq.buildQuery(order_info.fields.len);
    defer pbuilt.deinit();
    try std.testing.expect(std.mem.indexOf(u8, pbuilt.sql, "WHERE \"buyer\".\"deleted_at\" IS NULL") != null);
    try std.testing.expectEqual(@as(usize, 0), pbuilt.args.len);
}

test "joinEdge + Aggregate + GroupBy configures; Scan without Aggregate refuses JoinWithGroupBy" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const EntityGenerator = @import("entity.zig").Entity;

    const PinCustomer = schema("JoinAggCustomer", .{ .fields = &.{field.String("name")} });
    const PinOrder = schema("JoinAggOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.Int("amount") },
        .edges = &.{edge.From("buyer", PinCustomer).Field("buyer_id")},
    });

    const graph = comptime buildGraph(&.{ PinCustomer, PinOrder });
    const infos = graph.types;
    const order_info = infos[1];
    const OrderEntity = comptime EntityGenerator(infos, order_info);
    const OrderQuery = QueryBuilder(infos, order_info, OrderEntity);

    // Config-time: joinEdge ↔ Aggregate / GroupBy is allowed (Scan report path).
    {
        var q = OrderQuery.init(allocator, undefined, null);
        defer q.deinit();
        _ = try q.joinEdge("buyer", .inner, .{});
        _ = try q.Aggregate(&.{AggExpr.count("n")});
        try std.testing.expectEqual(@as(usize, 1), q.aggregate_exprs.items.len);
        try std.testing.expectEqual(@as(usize, 1), q.join_edges.items.len);
    }
    {
        var q = OrderQuery.init(allocator, undefined, null);
        defer q.deinit();
        _ = try q.Aggregate(&.{AggExpr.count("n")});
        _ = try q.joinEdge("buyer", .inner, .{});
        try std.testing.expectEqual(@as(usize, 1), q.join_edges.items.len);
    }
    {
        var q = OrderQuery.init(allocator, undefined, null);
        defer q.deinit();
        _ = try q.joinEdge("buyer", .inner, .{});
        _ = try q.GroupBy(&.{"amount"});
        try std.testing.expectEqual(@as(usize, 1), q.group_cols.items.len);
        // Scan / ScanInt / entity readers refuse — no defined projection.
        try std.testing.expectError(error.JoinWithGroupBy, q.Scan(struct { amount: i64 = 0 }));
        try std.testing.expectError(error.JoinWithGroupBy, q.ScanInt());
        try std.testing.expectError(error.JoinWithGroupBy, q.All());
    }
    // joinEdge on an unknown select field answers UnknownField (validated
    // against the target schema, like the generated With-predicates).
    {
        var q = OrderQuery.init(allocator, undefined, null);
        defer q.deinit();
        try std.testing.expectError(error.UnknownField, q.joinEdge("buyer", .inner, .{ .select = &.{"nope"} }));
        try std.testing.expectError(error.UnknownField, q.joinEdge("buyer", .inner, .{ .where = &.{sql.EQ("nope", .{ .int = 1 })} }));
        // Raw fragments are exempt from the column walk, by contract.
        _ = try q.joinEdge("buyer", .inner, .{ .where = &.{sql.Raw("1 = 1")} });
    }
}

test "joinEdge GroupBy Aggregate Scan counts per status with scoped neighbour" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const mixin = @import("../core/mixin.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Customer = Schema("JoinGbCustomer", .{
        .fields = &.{field.String("name")},
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const Order = Schema("JoinGbOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.String("status"), field.Int("amount") },
        .edges = &.{edge.From("buyer", Customer).Field("buyer_id")},
    });
    const graph = comptime buildGraph(&.{ Customer, Order });
    const infos = graph.types;
    const customer_info = comptime fromSchema(Customer);
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var c = try root.join_gb_customer.Create();
    defer c.deinit();
    _ = try c.setFieldValue("name", "alice");
    var cust = try c.Save();
    defer deinitEntity(infos, customer_info, &cust, allocator);

    inline for (.{ .{ "paid", 10 }, .{ "paid", 5 }, .{ "open", 7 } }) |spec| {
        var b = try root.join_gb_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", cust.id);
        _ = try b.setFieldValue("status", spec[0]);
        _ = try b.setFieldValue("amount", spec[1]);
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }

    const Row = struct {
        status: []const u8 = "",
        n: i64 = 0,
        total: i64 = 0,
    };

    var q = root.join_gb_order.Query();
    defer q.deinit();
    _ = try q.joinEdge("buyer", .inner, .{});
    _ = try q.GroupBy(&.{"status"});
    _ = try q.Aggregate(&.{
        AggExpr.count("n"),
        AggExpr.sum("amount", "total"),
    });
    var rows = try q.ScanStrict(Row);
    defer deinitScanRows(Row, &rows);
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
    var paid_n: ?i64 = null;
    var paid_total: ?i64 = null;
    var open_n: ?i64 = null;
    for (rows.items) |r| {
        if (std.mem.eql(u8, r.status, "paid")) {
            paid_n = r.n;
            paid_total = r.total;
        } else if (std.mem.eql(u8, r.status, "open")) {
            open_n = r.n;
        }
    }
    try std.testing.expectEqual(@as(i64, 2), paid_n.?);
    try std.testing.expectEqual(@as(i64, 15), paid_total.?);
    try std.testing.expectEqual(@as(i64, 1), open_n.?);

    // Soft-deleted buyer drops every order from the inner join.
    {
        var d = root.join_gb_customer.Delete();
        defer d.deinit();
        _ = try d.Where(sql.EQ("id", .{ .int = cust.id }));
        _ = try d.Exec();
    }
    var q2 = root.join_gb_order.Query();
    defer q2.deinit();
    _ = try q2.joinEdge("buyer", .inner, .{});
    _ = try q2.GroupBy(&.{"status"});
    _ = try q2.Aggregate(&.{AggExpr.count("n")});
    const Row2 = struct { status: []const u8 = "", n: i64 = 0 };
    var rows2 = try q2.ScanStrict(Row2);
    defer deinitScanRows(Row2, &rows2);
    try std.testing.expectEqual(@as(usize, 0), rows2.items.len);
}

test "joinEdge round trip fills the eager edge, releases cleanly and skips re-loading" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Customer = schema("JoinRtCustomer", .{ .fields = &.{field.String("name")} });
    const Order = schema("JoinRtOrder", .{
        // Optional FK: the NULL row is what a LEFT JOIN must keep and an
        // INNER JOIN must drop.
        .fields = &.{ field.Int("buyer_id").Optional(), field.Int("amount") },
        .edges = &.{edge.From("buyer", Customer).Field("buyer_id")},
    });

    const graph = comptime buildGraph(&.{ Customer, Order });
    const infos = graph.types;
    const customer_info = comptime fromSchema(Customer);
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    const cid: i64 = cid: {
        var b = try root.join_rt_customer.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "acme");
        var row = try b.Save();
        defer deinitEntity(infos, customer_info, &row, allocator);
        break :cid row.id;
    };
    {
        var b = try root.join_rt_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", cid);
        _ = try b.setFieldValue("amount", @as(i64, 10));
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }
    {
        // No buyer: the unmatched LEFT row.
        var b = try root.join_rt_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("amount", @as(i64, 20));
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }

    // INNER: one round trip; the target lands in the eager edge field as a
    // single-element slice; deinitRows releases rows *and* targets (the
    // testing allocator fails the test on any leak).
    {
        var q = root.join_rt_order.Query();
        defer q.deinit();
        _ = try q.joinEdge("buyer", .inner, .{});
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        const buyer = rows.items[0].edges.buyer.?;
        try std.testing.expectEqual(@as(usize, 1), buyer.len);
        try std.testing.expectEqual(cid, buyer[0].id);
        try std.testing.expectEqualStrings("acme", buyer[0].name);
    }

    // select subset: the projection scans by its `alias__field` names; the
    // pk is still there (forced), unselected fields keep zero values.
    {
        var q = root.join_rt_order.Query();
        defer q.deinit();
        _ = try q.joinEdge("buyer", .inner, .{ .select = &.{"name"} });
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        const buyer = rows.items[0].edges.buyer.?;
        try std.testing.expectEqualStrings("acme", buyer[0].name);
        try std.testing.expectEqual(cid, buyer[0].id);
    }

    // LEFT: the unmatched outer row stays, its eager edge field null; the
    // matched row is filled as before.
    {
        var q = root.join_rt_order.Query();
        defer q.deinit();
        _ = try q.joinEdge("buyer", .left, .{});
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 2), rows.items.len);
        for (rows.items) |*o| {
            if (o.amount == 10) {
                try std.testing.expect(o.edges.buyer != null);
                try std.testing.expectEqualStrings("acme", o.edges.buyer.?[0].name);
            } else {
                try std.testing.expect(o.edges.buyer == null);
            }
        }
    }

    // IDs() never assembles the join: it answers the keys of every matching
    // row, including the one INNER would have dropped.
    {
        var q = root.join_rt_order.Query();
        defer q.deinit();
        _ = try q.joinEdge("buyer", .inner, .{});
        var ids = try q.IDs();
        defer ids.deinit();
        try std.testing.expectEqual(@as(usize, 2), ids.items.len);
    }

    // WithEdge on a join-served head edge is skipped, not re-loaded (§5):
    // the eager field still holds exactly the joined single target.
    {
        var q = root.join_rt_order.Query();
        defer q.deinit();
        _ = try q.joinEdge("buyer", .inner, .{});
        _ = try q.WithEdge("buyer");
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqual(@as(usize, 1), rows.items[0].edges.buyer.?.len);
    }

    // Only() must load the joined edge from the first row before the
    // singularity `next()` — otherwise SQLite/MySQL have already stepped
    // past EOF and the eager field lands null.
    {
        var q = root.join_rt_order.Query();
        defer q.deinit();
        _ = try q.Where(&.{sql.EQ("amount", .{ .int = 10 })});
        _ = try q.joinEdge("buyer", .inner, .{});
        var row = try q.Only();
        defer deinitEntity(infos, order_info, &row, allocator);
        try std.testing.expect(row.edges.buyer != null);
        try std.testing.expectEqual(cid, row.edges.buyer.?[0].id);
        try std.testing.expectEqualStrings("acme", row.edges.buyer.?[0].name);
    }

    // OnlyIn mirrors Only on a caller arena — arena.deinit is the release.
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var q = root.join_rt_order.Query();
        defer q.deinit();
        _ = try q.Where(&.{sql.EQ("amount", .{ .int = 10 })});
        _ = try q.joinEdge("buyer", .inner, .{});
        const row = try q.OnlyIn(&arena);
        try std.testing.expect(row.edges.buyer != null);
        try std.testing.expectEqual(cid, row.edges.buyer.?[0].id);
        try std.testing.expectEqualStrings("acme", row.edges.buyer.?[0].name);
    }
}

test "joinEdge SQL: ForUpdate scopes the PG row lock to the source table (R5)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const EntityGenerator = @import("entity.zig").Entity;

    const PinCustomer = schema("JoinLockCustomer", .{ .fields = &.{field.String("name")} });
    const PinOrder = schema("JoinLockOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.Int("amount") },
        .edges = &.{edge.From("buyer", PinCustomer).Field("buyer_id")},
    });

    const graph = comptime buildGraph(&.{ PinCustomer, PinOrder });
    const infos = graph.types;
    const order_info = infos[1];
    const OrderEntity = comptime EntityGenerator(infos, order_info);
    const OrderQuery = QueryBuilder(infos, order_info, OrderEntity);

    // PostgreSQL: the lock names the (unaliased) source table, never the
    // joined target.
    {
        var mock = JoinMockDriver{ .dialect_value = .postgres };
        var q = OrderQuery.init(allocator, mock.asDriver(), null);
        defer q.deinit();
        _ = try q.joinEdge("buyer", .inner, .{});
        _ = q.ForUpdate();
        const built = try q.buildQuery(order_info.fields.len);
        defer built.deinit();
        try std.testing.expect(std.mem.indexOf(u8, built.sql, " FOR UPDATE OF \"join_lock_order\"") != null);
    }
    // A caller-supplied `OF` wins over the automatic one.
    {
        var mock = JoinMockDriver{ .dialect_value = .postgres };
        var q = OrderQuery.init(allocator, mock.asDriver(), null);
        defer q.deinit();
        _ = try q.joinEdge("buyer", .inner, .{});
        _ = q.ForUpdateWith(.{ .of = "custom" });
        const built = try q.buildQuery(order_info.fields.len);
        defer built.deinit();
        try std.testing.expect(std.mem.indexOf(u8, built.sql, " FOR UPDATE OF \"custom\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, built.sql, " OF \"join_lock_order\"") == null);
    }
    // SQLite and MySQL keep the plain suffix (`writeLockSuffix` emits OF on
    // PostgreSQL only) — unchanged behaviour, join or not.
    {
        var mock = JoinMockDriver{};
        var q = OrderQuery.init(allocator, mock.asDriver(), null);
        defer q.deinit();
        _ = try q.joinEdge("buyer", .inner, .{});
        _ = q.ForUpdate();
        const built = try q.buildQuery(order_info.fields.len);
        defer built.deinit();
        try std.testing.expect(std.mem.indexOf(u8, built.sql, " FOR UPDATE OF ") == null);
        try std.testing.expect(std.mem.endsWith(u8, built.sql, " FOR UPDATE"));
    }
}

test "joinEdge assembly unwinds cleanly when any single allocation fails" {
    // The assembly allocates per call: the entry's alias strings and scan
    // maps, the widened projection, the scratch qualifier buffer, the target
    // scope list and the LEFT join's ON slices. Each one failing in turn must
    // unwind without stranding any of the others.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const mixin = @import("../core/mixin.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const EntityGenerator = @import("entity.zig").Entity;

    const SweepCustomer = schema("JoinSweepCustomer", .{
        .fields = &.{field.String("name")},
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const SweepOrder = schema("JoinSweepOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.Int("amount") },
        .edges = &.{edge.From("sweeper", SweepCustomer).Field("buyer_id")},
    });

    const graph = comptime buildGraph(&.{ SweepCustomer, SweepOrder });
    const infos = graph.types;
    const order_info = infos[1];
    const OrderEntity = comptime EntityGenerator(infos, order_info);
    const OrderQuery = QueryBuilder(infos, order_info, OrderEntity);

    // `remap` always declines here. List growth asks `allocator.remap` first
    // and counts nothing when it succeeds, so on a platform whose allocator
    // can grow in place (Linux `mremap`) the number of *counted* allocations
    // varies with the addresses a run happens to get — and
    // `checkAllAllocationFailures` reads a pass that induced no failure as
    // `NondeterministicMemoryUsage` (ubuntu-latest red, macOS green, before
    // this wrapper). Declining remap makes every growth an alloc+copy, which
    // is the model the sweep is built on.
    const NoRemap = struct {
        inner: std.mem.Allocator,

        fn asAllocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }

        const vtable = std.mem.Allocator.VTable{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.rawAlloc(len, alignment, ra);
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.rawResize(memory, alignment, new_len, ra);
        }

        fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            return null;
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.inner.rawFree(memory, alignment, ra);
        }
    };

    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            var no_remap = NoRemap{ .inner = a };
            const run_alloc = no_remap.asAllocator();
            var mock = JoinMockDriver{};
            var q = OrderQuery.init(run_alloc, mock.asDriver(), null);
            defer q.deinit();
            _ = try q.joinEdge("sweeper", .left, .{ .alias = "sw" });
            const built = try q.buildQuery(order_info.fields.len);
            built.deinit();
        }
    }.run, .{});
}

test "First+appendSelectAs unwinds cleanly when select_values allocation fails" {
    // `fillSelectValues` dupes alias names and string/bytes payloads into the
    // query allocator after the entity scan. A failure mid-bag must leave the
    // entity (and any partial bag) releasable via `deinitEntity`.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const selectValue = @import("entity.zig").selectValue;

    const User = Schema("CaafValUser", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });
    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    const user_info = comptime fromSchema(User);

    // Driver / DDL / seed stay on the outer allocator — only the query path
    // is swept (entity scan strings + select_values bag).
    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    {
        const seed = client_mod.makeClient(infos, allocator, driver.asDriver());
        var b = try seed.caaf_val_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "alice");
        _ = try b.setFieldValue("age", @as(i64, 30));
        var row = try b.Save();
        defer deinitEntity(infos, user_info, &row, allocator);
    }

    const NoRemap = struct {
        inner: std.mem.Allocator,
        fn asAllocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }
        const vtable = std.mem.Allocator.VTable{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.rawAlloc(len, alignment, ra);
        }
        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.rawResize(memory, alignment, new_len, ra);
        }
        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
            _ = ctx;
            _ = memory;
            _ = alignment;
            _ = new_len;
            _ = ra;
            return null;
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.inner.rawFree(memory, alignment, ra);
        }
    };

    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(a: std.mem.Allocator, drv: sql_driver.Driver) !void {
            var no_remap = NoRemap{ .inner = a };
            const swept = no_remap.asAllocator();
            const root = client_mod.makeClient(infos, swept, drv);
            var q = root.caaf_val_user.Query();
            defer q.deinit();
            _ = q.Modify(null, struct {
                fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
                    _ = try s.appendSelectAs("LENGTH(name)", "name_length");
                }
            }.modify);
            const maybe = try q.First();
            try std.testing.expect(maybe != null);
            var row = maybe.?;
            defer deinitEntity(infos, user_info, &row, swept);
            const v = try selectValue(&row, "name_length");
            try std.testing.expectEqual(@as(i64, 5), v.int);
        }
    }.run, .{driver.asDriver()});
}

test "Modify replaces SELECT and keeps soft-delete; Scan reads DTO" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const mixin = @import("../core/mixin.zig");
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Order = Schema("ModScanOrder", .{
        .fields = &.{ field.String("status"), field.Int("amount") },
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    {
        var b = try root.mod_scan_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("status", "paid");
        _ = try b.setFieldValue("amount", 10);
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }
    {
        var b = try root.mod_scan_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("status", "paid");
        _ = try b.setFieldValue("amount", 5);
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }
    {
        var b = try root.mod_scan_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("status", "open");
        _ = try b.setFieldValue("amount", 100);
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }

    const Report = struct {
        status: []const u8 = "",
        total: i64 = 0,
    };

    var q = root.mod_scan_order.Query();
    defer q.deinit();
    _ = q.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            _ = try s.setColumns(&.{
                .{ .table = null, .name = "status", .raw = false },
                sql.SelectExpr("SUM(amount)", "total"),
            });
            _ = try s.groupBy(&.{"status"});
        }
    }.modify);

    // Soft-delete must still be in the rendered SQL after Modify.
    {
        const built = try q.buildQuery(order_info.fields.len);
        defer built.deinit();
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "deleted_at") != null);
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "SUM(amount)") != null);
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "GROUP BY") != null);
    }

    var rows = try q.Scan(Report);
    defer deinitScanRows(Report, &rows);
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
    var paid_total: ?i64 = null;
    var open_total: ?i64 = null;
    for (rows.items) |r| {
        if (std.mem.eql(u8, r.status, "paid")) paid_total = r.total;
        if (std.mem.eql(u8, r.status, "open")) open_total = r.total;
    }
    try std.testing.expectEqual(@as(i64, 15), paid_total.?);
    try std.testing.expectEqual(@as(i64, 100), open_total.?);
}

test "Modify appendSelectAs fills select_values; selectValue reads alias" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const selectValue = @import("entity.zig").selectValue;

    const User = Schema("ValAliasUser", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });
    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    const user_info = comptime fromSchema(User);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    {
        var b = try root.val_alias_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "alice");
        _ = try b.setFieldValue("age", @as(i64, 30));
        var row = try b.Save();
        defer deinitEntity(infos, user_info, &row, allocator);
    }

    var q = root.val_alias_user.Query();
    defer q.deinit();
    _ = q.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            // Keep entity columns; append an aliased expression (ent AppendSelectAs).
            _ = try s.appendSelectAs("LENGTH(name)", "name_length");
        }
    }.modify);

    const maybe = try q.First();
    try std.testing.expect(maybe != null);
    var row = maybe.?;
    defer deinitEntity(infos, user_info, &row, allocator);

    try std.testing.expectEqualStrings("alice", row.name);
    const len_v = try selectValue(&row, "name_length");
    try std.testing.expectEqual(@as(i64, 5), len_v.int);
    try std.testing.expectError(error.ValueNotSelected, selectValue(&row, "missing"));
    // EntityClient.selectValue is the same lookup.
    const via_client = try root.val_alias_user.selectValue(&row, "name_length");
    try std.testing.expectEqual(@as(i64, 5), via_client.int);
}

test "selectValue returns .null for a selected SQL NULL (not ValueNotSelected)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const selectValue = @import("entity.zig").selectValue;

    const User = Schema("ValNullUser", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    const user_info = comptime fromSchema(User);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    {
        var b = try root.val_null_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "x");
        var row = try b.Save();
        defer deinitEntity(infos, user_info, &row, allocator);
    }

    var q = root.val_null_user.Query();
    defer q.deinit();
    _ = q.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            _ = try s.appendSelectAs("CAST(NULL AS INTEGER)", "nully");
        }
    }.modify);
    const maybe = try q.First();
    try std.testing.expect(maybe != null);
    var row = maybe.?;
    defer deinitEntity(infos, user_info, &row, allocator);

    const v = try selectValue(&row, "nully");
    try std.testing.expect(v == .null);
}

test "joinEdge projections stay out of select_values; appendSelectAs still lands" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const edge = @import("../core/edge.zig");
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const selectValue = @import("entity.zig").selectValue;

    const Customer = Schema("ValJoinCustomer", .{
        .fields = &.{field.String("name")},
    });
    const Order = Schema("ValJoinOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.Int("amount") },
        .edges = &.{edge.From("buyer", Customer).Field("buyer_id")},
    });
    const graph = comptime buildGraph(&.{ Customer, Order });
    const infos = graph.types;
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var cust = blk: {
        var b = try root.val_join_customer.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "acme");
        break :blk try b.Save();
    };
    defer deinitEntity(infos, comptime fromSchema(Customer), &cust, allocator);

    {
        var b = try root.val_join_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", cust.id);
        _ = try b.setFieldValue("amount", @as(i64, 10));
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }

    var q = root.val_join_order.Query();
    defer q.deinit();
    _ = try q.joinEdge("buyer", .inner, .{});
    _ = q.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            _ = try s.appendSelectAs("amount * 2", "double_amount");
        }
    }.modify);

    const maybe = try q.First();
    try std.testing.expect(maybe != null);
    var row = maybe.?;
    defer deinitEntity(infos, order_info, &row, allocator);

    // Eager join target is materialised; its `<alias>__*` columns must not
    // pollute the dynamic bag (otherwise Value would leak join internals).
    try std.testing.expect(row.edges.buyer != null);
    try std.testing.expectEqual(@as(usize, 1), row.select_values.entries.len);
    const doubled = try selectValue(&row, "double_amount");
    try std.testing.expectEqual(@as(i64, 20), doubled.int);
    try std.testing.expectError(error.ValueNotSelected, selectValue(&row, "buyer__id"));
    try std.testing.expectError(error.ValueNotSelected, selectValue(&row, "buyer__name"));
}

test "Modify cannot shrink interceptor predicates" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const EntityGenerator = @import("entity.zig").Entity;

    const Doc = Schema("ModGuardDoc", .{
        .fields = &.{ field.String("name"), field.Int("tenant_id") },
    });
    const graph = comptime buildGraph(&.{Doc});
    const infos = graph.types;
    const info = comptime fromSchema(Doc);
    const DocEntity = comptime EntityGenerator(infos, info);
    const DocQuery = QueryBuilder(infos, info, DocEntity);

    var mock = JoinMockDriver{};
    var q = DocQuery.init(allocator, mock.asDriver(), null);
    defer q.deinit();
    var chain = intercept.InterceptorChain.init(allocator);
    defer chain.deinit();
    try chain.use(.{ .intercept = struct {
        fn inject(_: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
            try view.whereEq("tenant_id", .{ .int = 7 });
        }
    }.inject });
    q.interceptors = &chain;
    try q.runInterceptors(.query);
    _ = q.Modify(null, struct {
        fn strip(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            s.predicates.clearRetainingCapacity();
        }
    }.strip);
    try std.testing.expectError(error.ModifyRemovedPredicates, q.buildQuery(info.fields.len));
}

test "Modify LeftJoin setColumns keeps root WHERE and Scan DTO" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Customer = Schema("ModJoinCustomer", .{ .fields = &.{field.String("name")} });
    const Order = Schema("ModJoinOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.Int("amount") },
        .edges = &.{edge.From("buyer", Customer).Field("buyer_id")},
    });
    const graph = comptime buildGraph(&.{ Customer, Order });
    const infos = graph.types;
    const customer_info = comptime fromSchema(Customer);
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var c = try root.mod_join_customer.Create();
    defer c.deinit();
    _ = try c.setFieldValue("name", "alice");
    var cust = try c.Save();
    defer deinitEntity(infos, customer_info, &cust, allocator);

    var c2 = try root.mod_join_customer.Create();
    defer c2.deinit();
    _ = try c2.setFieldValue("name", "bob");
    var cust2 = try c2.Save();
    defer deinitEntity(infos, customer_info, &cust2, allocator);

    {
        var b = try root.mod_join_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", cust.id);
        _ = try b.setFieldValue("amount", 3);
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }
    {
        var b = try root.mod_join_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", cust.id);
        _ = try b.setFieldValue("amount", 4);
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }
    {
        var b = try root.mod_join_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", cust2.id);
        _ = try b.setFieldValue("amount", 1);
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }

    const Row = struct {
        id: i64 = 0,
        order_count: i64 = 0,
    };

    var q = root.mod_join_customer.Query();
    defer q.deinit();
    _ = q.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            const t = sql.TableBuilder{ .name = "mod_join_order", .alias = "o" };
            _ = try s.join(.{
                .kind = .left,
                .table = t,
                .on_columns = .{
                    .left = "id",
                    .left_qualifier = "mod_join_customer",
                    .right = "buyer_id",
                    .right_qualifier = "o",
                },
            });
            _ = try s.setColumns(&.{
                .{ .table = "mod_join_customer", .name = "id", .raw = false },
                sql.SelectExpr("COUNT(o.id)", "order_count"),
            });
            _ = try s.groupBy(&.{"mod_join_customer.id"});
        }
    }.modify);

    var rows = try q.Scan(Row);
    defer deinitScanRows(Row, &rows);
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
    var alice_n: ?i64 = null;
    var bob_n: ?i64 = null;
    for (rows.items) |r| {
        if (r.id == cust.id) alice_n = r.order_count;
        if (r.id == cust2.id) bob_n = r.order_count;
    }
    try std.testing.expectEqual(@as(i64, 2), alice_n.?);
    try std.testing.expectEqual(@as(i64, 1), bob_n.?);
}

test "Modify join + scope.appendForClient excludes soft-deleted neighbours" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const mixin = @import("../core/mixin.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const scope_mod = @import("scope.zig");

    const Customer = Schema("ModScopeCustomer", .{ .fields = &.{field.String("name")} });
    const Order = Schema("ModScopeOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.Int("amount") },
        .edges = &.{edge.From("buyer", Customer).Field("buyer_id")},
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const graph = comptime buildGraph(&.{ Customer, Order });
    const infos = graph.types;
    const customer_info = comptime fromSchema(Customer);
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var cust_b = try root.mod_scope_customer.Create();
    defer cust_b.deinit();
    _ = try cust_b.setFieldValue("name", "alice");
    var cust = try cust_b.Save();
    defer deinitEntity(infos, customer_info, &cust, allocator);

    var trash_id: i64 = 0;
    {
        var b = try root.mod_scope_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", cust.id);
        _ = try b.setFieldValue("amount", 3);
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }
    {
        var b = try root.mod_scope_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", cust.id);
        _ = try b.setFieldValue("amount", 4);
        var row = try b.Save();
        trash_id = row.id;
        defer deinitEntity(infos, order_info, &row, allocator);
    }
    {
        var d = root.mod_scope_order.Delete();
        defer d.deinit();
        _ = try d.Where(sql.EQ("id", .{ .int = trash_id }));
        _ = try d.Exec();
    }

    const Row = struct {
        id: i64 = 0,
        order_count: i64 = 0,
    };

    // Without appendForClient the LEFT JOIN still sees the soft-deleted row.
    {
        var q = root.mod_scope_customer.Query();
        defer q.deinit();
        _ = q.Modify(null, struct {
            fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
                const t = sql.TableBuilder{ .name = "mod_scope_order", .alias = "o" };
                _ = try s.join(.{
                    .kind = .left,
                    .table = t,
                    .on_columns = .{
                        .left = "id",
                        .left_qualifier = "mod_scope_customer",
                        .right = "buyer_id",
                        .right_qualifier = "o",
                    },
                });
                _ = try s.setColumns(&.{
                    .{ .table = "mod_scope_customer", .name = "id", .raw = false },
                    sql.SelectExpr("COUNT(o.id)", "order_count"),
                });
                _ = try s.groupBy(&.{"mod_scope_customer.id"});
            }
        }.modify);
        var rows = try q.Scan(Row);
        defer deinitScanRows(Row, &rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqual(@as(i64, 2), rows.items[0].order_count);
    }

    // Opt-in scope on the joined table drops the soft-deleted neighbour.
    {
        const Ctx = struct { client: @TypeOf(root.mod_scope_order) };
        var ctx = Ctx{ .client = root.mod_scope_order };
        var q = root.mod_scope_customer.Query();
        defer q.deinit();
        _ = q.Modify(&ctx, struct {
            fn modify(ptr: ?*anyopaque, s: *sql.Selector) anyerror!void {
                const mod_ctx: *Ctx = @ptrCast(@alignCast(ptr.?));
                const t = sql.TableBuilder{ .name = "mod_scope_order", .alias = "o" };
                _ = try s.join(.{
                    .kind = .left,
                    .table = t,
                    .on_columns = .{
                        .left = "id",
                        .left_qualifier = "mod_scope_customer",
                        .right = "buyer_id",
                        .right_qualifier = "o",
                    },
                });
                try scope_mod.appendForClient(infos, "mod_scope_order", &mod_ctx.client, s, .{ .alias = "o" });
                _ = try s.setColumns(&.{
                    .{ .table = "mod_scope_customer", .name = "id", .raw = false },
                    sql.SelectExpr("COUNT(o.id)", "order_count"),
                });
                _ = try s.groupBy(&.{"mod_scope_customer.id"});
            }
        }.modify);
        var rows = try q.Scan(Row);
        defer deinitScanRows(Row, &rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqual(@as(i64, 1), rows.items[0].order_count);
    }
}

test "GroupBy Aggregate Scan multi-metric DTO" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Order = Schema("AggScanOrder", .{
        .fields = &.{ field.String("status"), field.Int("amount") },
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    inline for (.{ .{ "paid", 10 }, .{ "paid", 5 }, .{ "open", 7 } }) |row_spec| {
        var b = try root.agg_scan_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("status", row_spec[0]);
        _ = try b.setFieldValue("amount", row_spec[1]);
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }

    const Report = struct {
        status: []const u8 = "",
        count: i64 = 0,
        sum: i64 = 0,
    };

    var q = root.agg_scan_order.Query();
    defer q.deinit();
    _ = try q.GroupBy(&.{"status"});
    _ = try q.Aggregate(&.{
        .{ .expr = "COUNT(*)", .as = "count" },
        .{ .expr = "SUM(amount)", .as = "sum" },
    });
    try std.testing.expectError(error.AggregateRequiresScan, q.All());

    var rows = try q.Scan(Report);
    defer deinitScanRows(Report, &rows);
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
    var paid_sum: ?i64 = null;
    var paid_count: ?i64 = null;
    for (rows.items) |r| {
        if (std.mem.eql(u8, r.status, "paid")) {
            paid_sum = r.sum;
            paid_count = r.count;
        }
    }
    try std.testing.expectEqual(@as(i64, 15), paid_sum.?);
    try std.testing.expectEqual(@as(i64, 2), paid_count.?);
}

test "ScanInt after Modify COUNT and ScanOne NotSingular" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Item = Schema("ScanIntItem", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const item_info = comptime fromSchema(Item);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    inline for (.{ "a", "b" }) |name| {
        var b = try root.scan_int_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", name);
        var row = try b.Save();
        defer deinitEntity(infos, item_info, &row, allocator);
    }

    var q = root.scan_int_item.Query();
    defer q.deinit();
    _ = q.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            _ = try s.setColumns(&.{sql.SelectExpr("COUNT(*)", "n")});
        }
    }.modify);
    try std.testing.expectEqual(@as(i64, 2), try q.ScanInt());
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        // Session-shape twin: scalar needs no owner; same answer as ScanInt.
        try std.testing.expectEqual(@as(i64, 2), try q.ScanIntIn(&arena));
    }

    // Aggregate without GroupBy → one row; ScanOne of a multi-row entity query.
    var q2 = root.scan_int_item.Query();
    defer q2.deinit();
    _ = try q2.Aggregate(&.{.{ .expr = "COUNT(*)", .as = "n" }});
    const one = try q2.ScanOne(struct { n: i64 = 0 });
    try std.testing.expectEqual(@as(i64, 2), one.n);

    var q3 = root.scan_int_item.Query();
    defer q3.deinit();
    try std.testing.expectError(error.NotSingular, q3.ScanOne(struct { id: i64 = 0, name: []const u8 = "" }));

    // Multi-row entity projection → NotSingular; Limit(2) keeps the probe cheap
    // while restoring `limit_val` after execution so the builder is not polluted.
    var q4 = root.scan_int_item.Query();
    defer q4.deinit();
    var seen_limit: ?usize = null;
    _ = q4.Modify(@ptrCast(&seen_limit), struct {
        fn inspect(ctx: ?*anyopaque, s: *sql.Selector) anyerror!void {
            const out: *?usize = @ptrCast(@alignCast(ctx.?));
            out.* = s.limit_val;
        }
    }.inspect);
    try std.testing.expectError(error.NotSingular, q4.ScanInt());
    try std.testing.expectEqual(@as(?usize, 2), seen_limit);
    try std.testing.expectEqual(@as(?usize, null), q4.limit_val);
}

test "GroupBy Having Raw Scan picks max age per role" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const User = Schema("HavingRawUser", .{
        .fields = &.{ field.String("role"), field.Int("age") },
    });
    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    const user_info = comptime fromSchema(User);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    inline for (.{ .{ "admin", 30 }, .{ "admin", 40 }, .{ "user", 20 }, .{ "user", 25 } }) |spec| {
        var b = try root.having_raw_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("role", spec[0]);
        _ = try b.setFieldValue("age", spec[1]);
        var row = try b.Save();
        defer deinitEntity(infos, user_info, &row, allocator);
    }

    const Row = struct {
        role: []const u8 = "",
        age: i64 = 0,
    };

    // ent Having + GroupBy pattern: Modify sets the projection; Having uses Raw.
    var q = root.having_raw_user.Query();
    defer q.deinit();
    _ = try q.GroupBy(&.{"role"});
    _ = q.Having(sql.Raw("age = MAX(age)"));
    _ = q.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            _ = try s.setColumns(&.{
                .{ .table = null, .name = "role", .raw = false },
                .{ .table = null, .name = "age", .raw = false },
            });
        }
    }.modify);

    var rows = try q.Scan(Row);
    defer deinitScanRows(Row, &rows);
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
    var admin_age: ?i64 = null;
    var user_age: ?i64 = null;
    for (rows.items) |r| {
        if (std.mem.eql(u8, r.role, "admin")) admin_age = r.age;
        if (std.mem.eql(u8, r.role, "user")) user_age = r.age;
    }
    try std.testing.expectEqual(@as(i64, 40), admin_age.?);
    try std.testing.expectEqual(@as(i64, 25), user_age.?);
}

test "AggExpr helpers carry fn_name + column for apply-time quoting" {
    const c = AggExpr.count("n");
    try std.testing.expectEqualStrings("COUNT(*)", c.expr);
    try std.testing.expectEqualStrings("n", c.as);
    try std.testing.expect(c.column == null);
    try std.testing.expect(c.fn_name == null);
    const cd = AggExpr.countDistinct("status", "n");
    try std.testing.expectEqualStrings("COUNT_DISTINCT", cd.fn_name.?);
    try std.testing.expectEqualStrings("status", cd.column.?);
    const s = AggExpr.sum("amount", "total");
    try std.testing.expectEqualStrings("SUM", s.fn_name.?);
    try std.testing.expectEqualStrings("amount", s.column.?);
    try std.testing.expectEqualStrings("total", s.as);
    try std.testing.expectEqualStrings("AVG", AggExpr.avg("price", "a").fn_name.?);
    try std.testing.expectEqualStrings("MIN", AggExpr.min("age", "m").fn_name.?);
    try std.testing.expectEqualStrings("MAX", AggExpr.max("age", "M").fn_name.?);
}

test "AggExpr.sum apply-time quoteIdent is dialect-correct" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const EntityGenerator = @import("entity.zig").Entity;

    const Item = schema("AggQuoteItem", .{
        .fields = &.{ field.String("status"), field.Int("amount") },
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const item_info = infos[0];
    const ItemEntity = comptime EntityGenerator(infos, item_info);
    const ItemQuery = QueryBuilder(infos, item_info, ItemEntity);

    inline for (.{
        .{ .dialect = Dialect.sqlite, .needle = "SUM(\"amount\")" },
        .{ .dialect = Dialect.postgres, .needle = "SUM(\"amount\")" },
        .{ .dialect = Dialect.mysql, .needle = "SUM(`amount`)" },
    }) |spec| {
        var mock = JoinMockDriver{ .dialect_value = spec.dialect }; // Dialect consts
        var q = ItemQuery.init(allocator, mock.asDriver(), null);
        defer q.deinit();
        _ = try q.GroupBy(&.{"status"});
        _ = try q.Aggregate(&.{AggExpr.sum("amount", "total")});
        const built = try q.buildQuery(item_info.fields.len);
        defer built.deinit();
        try std.testing.expect(std.mem.indexOf(u8, built.sql, spec.needle) != null);
    }
}

test "Aggregate helper assembly unwinds cleanly when any single allocation fails" {
    // `applyAggregateProjection` allocates one rendered `SUM(`col`)` /
    // `COUNT(DISTINCT …)` string per helper into `owned_aggs`, then the
    // Selector / takeQuery path grows its own buffers. Each failure in turn
    // must free every earlier owned render (and the rest of the builder).
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const EntityGenerator = @import("entity.zig").Entity;

    const Item = schema("AggOomItem", .{
        .fields = &.{ field.String("status"), field.Int("amount"), field.Int("buyer_id") },
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const item_info = infos[0];
    const ItemEntity = comptime EntityGenerator(infos, item_info);
    const ItemQuery = QueryBuilder(infos, item_info, ItemEntity);

    const NoRemap = struct {
        inner: std.mem.Allocator,
        fn asAllocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }
        const vtable = std.mem.Allocator.VTable{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.rawAlloc(len, alignment, ra);
        }
        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.rawResize(memory, alignment, new_len, ra);
        }
        fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            return null;
        }
        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.inner.rawFree(memory, alignment, ra);
        }
    };

    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(a: std.mem.Allocator) !void {
            var no_remap = NoRemap{ .inner = a };
            const run_alloc = no_remap.asAllocator();
            var mock = JoinMockDriver{};
            var q = ItemQuery.init(run_alloc, mock.asDriver(), null);
            defer q.deinit();
            _ = try q.GroupBy(&.{"status"});
            _ = try q.Aggregate(&.{
                AggExpr.count("n"),
                AggExpr.countDistinct("buyer_id", "buyers"),
                AggExpr.sum("amount", "total"),
                AggExpr.avg("amount", "avg_amt"),
            });
            const built = try q.buildQuery(item_info.fields.len);
            built.deinit();
        }
    }.run, .{});
}

test "AggExpr.countDistinct Aggregate ScanStrict e2e" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Order = Schema("CdScanOrder", .{
        .fields = &.{ field.String("status"), field.Int("buyer_id") },
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    inline for (.{ .{ "paid", 1 }, .{ "paid", 1 }, .{ "paid", 2 }, .{ "open", 3 } }) |spec| {
        var b = try root.cd_scan_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("status", spec[0]);
        _ = try b.setFieldValue("buyer_id", spec[1]);
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }

    const Report = struct {
        status: []const u8 = "",
        buyers: i64 = 0,
    };
    var q = root.cd_scan_order.Query();
    defer q.deinit();
    _ = try q.GroupBy(&.{"status"});
    _ = try q.Aggregate(&.{AggExpr.countDistinct("buyer_id", "buyers")});
    var rows = try q.ScanStrict(Report);
    defer deinitScanRows(Report, &rows);
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
    var paid_buyers: ?i64 = null;
    for (rows.items) |r| {
        if (std.mem.eql(u8, r.status, "paid")) paid_buyers = r.buyers;
    }
    try std.testing.expectEqual(@as(i64, 2), paid_buyers.?);
}

test "Modify s.limit after ScanInt Limit(2) disables NotSingular" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Item = Schema("LimModItem", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const item_info = comptime fromSchema(Item);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    inline for (.{ "a", "b", "c" }) |name| {
        var b = try root.lim_mod_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", name);
        var row = try b.Save();
        defer deinitEntity(infos, item_info, &row, allocator);
    }

    // Without Modify: multi-row → NotSingular (Limit(2) probe).
    var q = root.lim_mod_item.Query();
    defer q.deinit();
    try std.testing.expectError(error.NotSingular, q.ScanInt());

    // Modify.limit(1) runs after Limit(2) and replaces it — singularity probe off.
    var q2 = root.lim_mod_item.Query();
    defer q2.deinit();
    _ = q2.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            _ = s.limit(1);
        }
    }.modify);
    _ = try q2.ScanInt();
}

test "ScanIn / ScanStrictIn arena page" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Order = Schema("ScanInOrder", .{
        .fields = &.{ field.String("status"), field.Int("amount") },
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    inline for (.{ .{ "paid", 10 }, .{ "paid", 5 } }) |spec| {
        var b = try root.scan_in_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("status", spec[0]);
        _ = try b.setFieldValue("amount", spec[1]);
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }

    const Report = struct {
        status: []const u8 = "",
        total: i64 = 0,
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var q = root.scan_in_order.Query();
    defer q.deinit();
    _ = try q.GroupBy(&.{"status"});
    _ = try q.Aggregate(&.{AggExpr.sum("amount", "total")});
    const rows = try q.ScanStrictIn(Report, &arena);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("paid", rows[0].status);
    try std.testing.expectEqual(@as(i64, 15), rows[0].total);
    // arena.deinit only — no deinitScanRows
}

test "ScanOneIn / ScanOneStrictIn arena only-row" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Item = Schema("ScanOneInItem", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const item_info = comptime fromSchema(Item);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    inline for (.{ "a", "b" }) |name| {
        var b = try root.scan_one_in_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", name);
        var row = try b.Save();
        defer deinitEntity(infos, item_info, &row, allocator);
    }

    const Row = struct { n: i64 = 0 };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Multi-row COUNT without limit → NotSingular (Limit(2) probe).
    {
        var q = root.scan_one_in_item.Query();
        defer q.deinit();
        _ = q.Modify(null, struct {
            fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
                _ = try s.setColumns(&.{sql.SelectExpr("COUNT(*)", "n")});
            }
        }.modify);
        // COUNT(*) is one row — ScanOneIn succeeds.
        const one = try q.ScanOneStrictIn(Row, &arena);
        try std.testing.expectEqual(@as(i64, 2), one.n);
    }

    // Two entity rows → NotSingular.
    {
        var q = root.scan_one_in_item.Query();
        defer q.deinit();
        _ = q.Modify(null, struct {
            fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
                _ = try s.setColumns(&.{sql.SelectExpr("id", "n")});
            }
        }.modify);
        try std.testing.expectError(error.NotSingular, q.ScanOneIn(Row, &arena));
    }

    // Empty → NotFound.
    {
        var q = root.scan_one_in_item.Query();
        defer q.deinit();
        _ = try q.Where(.{sql.EQ("name", .{ .string = "zzz" })});
        _ = q.Modify(null, struct {
            fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
                _ = try s.setColumns(&.{sql.SelectExpr("id", "n")});
            }
        }.modify);
        try std.testing.expectError(error.NotFound, q.ScanOneStrictIn(Row, &arena));
    }
}

test "ScanStrict MissingColumn on mistyped AggExpr alias" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Order = Schema("StrictScanOrder", .{
        .fields = &.{ field.String("status"), field.Int("amount") },
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    {
        var b = try root.strict_scan_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("status", "paid");
        _ = try b.setFieldValue("amount", 10);
        var row = try b.Save();
        defer deinitEntity(infos, order_info, &row, allocator);
    }

    const Report = struct {
        status: []const u8 = "",
        total: i64 = 0,
    };

    // Lenient Scan leaves `total` at 0 when the alias is mistyped.
    {
        var q = root.strict_scan_order.Query();
        defer q.deinit();
        _ = try q.GroupBy(&.{"status"});
        _ = try q.Aggregate(&.{AggExpr.sum("amount", "sum")});
        var rows = try q.Scan(Report);
        defer deinitScanRows(Report, &rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqual(@as(i64, 0), rows.items[0].total);
    }

    // ScanStrict refuses the same mistype.
    {
        var q = root.strict_scan_order.Query();
        defer q.deinit();
        _ = try q.GroupBy(&.{"status"});
        _ = try q.Aggregate(&.{AggExpr.sum("amount", "sum")});
        try std.testing.expectError(error.MissingColumn, q.ScanStrict(Report));
    }

    // Matching alias + ScanStrict succeeds; client.deinitScanRows frees.
    {
        var q = root.strict_scan_order.Query();
        defer q.deinit();
        _ = try q.GroupBy(&.{"status"});
        _ = try q.Aggregate(&.{AggExpr.sum("amount", "total")});
        var rows = try q.ScanStrict(Report);
        defer root.strict_scan_order.deinitScanRows(Report, &rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqual(@as(i64, 10), rows.items[0].total);
    }
}

test "Aggregate requires Scan for Exist IDs and paged" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Item = Schema("AggRefuseItem", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var q = root.agg_refuse_item.Query();
    defer q.deinit();
    _ = try q.Aggregate(&.{AggExpr.count("n")});
    try std.testing.expectError(error.AggregateRequiresScan, q.Exist());
    try std.testing.expectError(error.AggregateRequiresScan, q.IDs());
    try std.testing.expectError(error.AggregateRequiresScan, q.paged(1, 10));
    try std.testing.expectError(error.AggregateRequiresScan, q.Count());
    try std.testing.expectError(error.AggregateRequiresScan, q.CountBy("name"));
    try std.testing.expectError(error.AggregateRequiresScan, q.Sum("id"));
    try std.testing.expectError(error.AggregateRequiresScan, q.AggregateBy("COUNT(*)", "name"));
}

test "IDs re-pins PK after Modify setColumns" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Item = Schema("IdsModItem", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const item_info = comptime fromSchema(Item);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var created = try root.ids_mod_item.Create();
    defer created.deinit();
    _ = try created.setFieldValue("name", "a");
    var row = try created.Save();
    defer deinitEntity(infos, item_info, &row, allocator);

    var q = root.ids_mod_item.Query();
    defer q.deinit();
    _ = q.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            // Would make column 0 a non-id if IDs did not re-pin.
            _ = try s.setColumns(&.{sql.SelectExpr("LENGTH(name)", "n")});
        }
    }.modify);
    var ids = try q.IDs();
    defer ids.deinit();
    try std.testing.expectEqual(@as(usize, 1), ids.items.len);
    try std.testing.expectEqual(row.id, ids.items[0]);
}

test "paged refuses Modify" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Item = Schema("PagedModItem", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var q = root.paged_mod_item.Query();
    defer q.deinit();
    _ = q.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            _ = try s.where(sql.EQ("name", .{ .string = "x" }));
        }
    }.modify);
    try std.testing.expectError(error.PagedIncompatibleWithModify, q.paged(1, 10));
}

test "Count ignores Modify; ScanInt sees it" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Item = Schema("CountIgnoreModItem", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const item_info = comptime fromSchema(Item);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    inline for (.{ "a", "b", "c" }) |name| {
        var b = try root.count_ignore_mod_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", name);
        var row = try b.Save();
        defer deinitEntity(infos, item_info, &row, allocator);
    }

    var q = root.count_ignore_mod_item.Query();
    defer q.deinit();
    _ = q.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            // Would make ScanInt answer 1 if Count ran Modify — it must not.
            _ = try s.setColumns(&.{sql.SelectExpr("1", "n")});
            _ = s.limit(1);
        }
    }.modify);
    try std.testing.expectEqual(@as(i64, 3), try q.Count());

    var q2 = root.count_ignore_mod_item.Query();
    defer q2.deinit();
    _ = q2.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            _ = try s.setColumns(&.{sql.SelectExpr("COUNT(*)", "n")});
        }
    }.modify);
    try std.testing.expectEqual(@as(i64, 3), try q2.ScanInt());
}

test "CountBy and AggregateBy ignore Modify" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Item = Schema("ByIgnoreModItem", .{
        .fields = &.{ field.String("name"), field.Int("bucket") },
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const item_info = comptime fromSchema(Item);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    inline for (.{ .{ "a", 1 }, .{ "b", 1 }, .{ "c", 2 } }) |spec| {
        var b = try root.by_ignore_mod_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", spec[0]);
        _ = try b.setFieldValue("bucket", spec[1]);
        var row = try b.Save();
        defer deinitEntity(infos, item_info, &row, allocator);
    }

    const sabotage = struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            _ = try s.setColumns(&.{sql.SelectExpr("1", "n")});
            _ = s.limit(1);
        }
    }.modify;

    {
        var q = root.by_ignore_mod_item.Query();
        defer q.deinit();
        _ = q.Modify(null, sabotage);
        var groups = try q.CountBy("bucket");
        defer groups.deinit();
        try std.testing.expectEqual(@as(usize, 2), groups.items.len);
        var n1: ?i64 = null;
        var n2: ?i64 = null;
        for (groups.items) |g| {
            if (g.key == 1) n1 = g.count;
            if (g.key == 2) n2 = g.count;
        }
        try std.testing.expectEqual(@as(i64, 2), n1.?);
        try std.testing.expectEqual(@as(i64, 1), n2.?);
    }
    {
        var q = root.by_ignore_mod_item.Query();
        defer q.deinit();
        _ = q.Modify(null, sabotage);
        var metrics = try q.AggregateBy("COUNT(*)", "bucket");
        defer @TypeOf(q).freeGroupMetrics(&metrics);
        try std.testing.expectEqual(@as(usize, 2), metrics.items.len);
    }
}

test "Aggregate ScanStrict respects soft-delete" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Doc = Schema("AggSoftDoc", .{
        .fields = &.{field.String("name")},
        .mixins = &.{@import("../core/mixin.zig").SoftDeleteMixin},
        .soft_delete = true,
    });
    const graph = comptime buildGraph(&.{Doc});
    const infos = graph.types;
    const doc_info = comptime fromSchema(Doc);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var kept_id: i64 = 0;
    inline for (.{ "a", "b" }) |name| {
        var b = try root.agg_soft_doc.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", name);
        var row = try b.Save();
        defer deinitEntity(infos, doc_info, &row, allocator);
        kept_id = row.id;
    }
    {
        var d = root.agg_soft_doc.Delete();
        defer d.deinit();
        _ = try d.Where(.{sql.EQ("id", .{ .int = kept_id })});
        _ = try d.Exec();
    }

    const Report = struct { n: i64 = 0 };
    var q = root.agg_soft_doc.Query();
    defer q.deinit();
    _ = try q.Aggregate(&.{AggExpr.count("n")});
    const one = try q.ScanOneStrict(Report);
    try std.testing.expectEqual(@as(i64, 1), one.n);
}

test "GroupBy Aggregate Having Scan filters groups" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Tag = Schema("AggHavingTag", .{
        .fields = &.{field.String("value")},
    });
    const graph = comptime buildGraph(&.{Tag});
    const infos = graph.types;
    const tag_info = comptime fromSchema(Tag);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    inline for (.{ "a", "a", "b" }) |v| {
        var b = try root.agg_having_tag.Create();
        defer b.deinit();
        _ = try b.setFieldValue("value", v);
        var row = try b.Save();
        defer deinitEntity(infos, tag_info, &row, allocator);
    }

    const Report = struct {
        value: []const u8 = "",
        n: i64 = 0,
    };

    var q = root.agg_having_tag.Query();
    defer q.deinit();
    _ = try q.GroupBy(&.{"value"});
    _ = try q.Aggregate(&.{AggExpr.count("n")});
    // Expression HAVING must be Raw — GT("COUNT(*)") would quote the name.
    _ = q.Having(sql.Raw("COUNT(*) > 1"));

    var rows = try q.ScanStrict(Report);
    defer deinitScanRows(Report, &rows);
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    try std.testing.expectEqualStrings("a", rows.items[0].value);
    try std.testing.expectEqual(@as(i64, 2), rows.items[0].n);
}

test "WhereEntQL has/not_has enforces target privacy policy and tenant interceptor (including multi-hop)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");

    const PolicyHelpers = struct {
        const deny_pred = sql.Raw("1 = 0");
        fn requireMember(ctx: privacy.PrivacyContext) ?*const anyopaque {
            if (ctx.role) |r| {
                if (std.mem.eql(u8, r, "member")) return null;
            }
            return @ptrCast(&deny_pred);
        }
    };
    const project_policy = comptime privacy.Policy{ .rules = &.{privacy.Filter(PolicyHelpers.requireMember)} };

    const OrgBase = Schema("EntqlOrg", .{ .fields = &.{field.String("name")} });
    const ProjectBase = Schema("EntqlProject", .{
        .fields = &.{ field.Int("entql_org_id"), field.Int("tenant_id"), field.String("title") },
    });
    const SecretNote = Schema("EntqlSecretNote", .{
        .fields = &.{ field.Int("entql_org_id"), field.String("body") },
        .edges = &.{edge.From("org", OrgBase).Field("entql_org_id")},
        .policy = privacy.OnQuery,
    });
    const Task = Schema("EntqlTask", .{
        .fields = &.{ field.Int("entql_project_id"), field.Int("tenant_id"), field.String("label") },
        .edges = &.{edge.From("project", ProjectBase).Field("entql_project_id")},
    });
    const Project = Schema("EntqlProject", .{
        .fields = &.{ field.Int("entql_org_id"), field.Int("tenant_id"), field.String("title") },
        .edges = &.{
            edge.From("org", OrgBase).Field("entql_org_id"),
            edge.To("tasks", Task),
        },
        .policy = project_policy,
    });
    const Org = Schema("EntqlOrg", .{
        .fields = &.{field.String("name")},
        .edges = &.{
            edge.To("projects", Project),
            edge.To("notes", SecretNote),
        },
    });

    const graph = comptime buildGraph(&.{ Org, Project, Task, SecretNote });
    const infos = graph.types;
    const org_info = comptime fromSchema(Org);
    const proj_info = comptime fromSchema(Project);
    const task_info = comptime fromSchema(Task);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    var root = client_mod.makeClient(infos, allocator, driver.asDriver());
    defer client_mod.DeinitClient(infos, &root);

    // Seed Org1 (tenant 1 project + tenant 1 task) and Org2 (tenant 2 project + tenant 2 task).
    const allow_ctx = privacy.PrivacyContext{ .role = "member" };
    var org1_id: i64 = 0;
    var org2_id: i64 = 0;
    {
        var c = try root.entql_org.Create();
        defer c.deinit();
        _ = try c.setFieldValue("name", "org1");
        var r = try c.Save();
        defer deinitEntity(infos, org_info, &r, allocator);
        org1_id = r.id;
    }
    {
        var c = try root.entql_org.Create();
        defer c.deinit();
        _ = try c.setFieldValue("name", "org2");
        var r = try c.Save();
        defer deinitEntity(infos, org_info, &r, allocator);
        org2_id = r.id;
    }
    var p1_id: i64 = 0;
    var p2_id: i64 = 0;
    const proj_client = root.entql_project.withContext(allow_ctx);
    {
        var c = try proj_client.Create();
        defer c.deinit();
        _ = try c.setFieldValue("entql_org_id", org1_id);
        _ = try c.setFieldValue("tenant_id", @as(i64, 1));
        _ = try c.setFieldValue("title", "p1");
        var r = try c.Save();
        defer deinitEntity(infos, proj_info, &r, allocator);
        p1_id = r.id;
    }
    {
        var c = try proj_client.Create();
        defer c.deinit();
        _ = try c.setFieldValue("entql_org_id", org2_id);
        _ = try c.setFieldValue("tenant_id", @as(i64, 2));
        _ = try c.setFieldValue("title", "p2");
        var r = try c.Save();
        defer deinitEntity(infos, proj_info, &r, allocator);
        p2_id = r.id;
    }
    {
        var c = try root.entql_task.Create();
        defer c.deinit();
        _ = try c.setFieldValue("entql_project_id", p1_id);
        _ = try c.setFieldValue("tenant_id", @as(i64, 1));
        _ = try c.setFieldValue("label", "t1");
        var r = try c.Save();
        defer deinitEntity(infos, task_info, &r, allocator);
    }
    {
        var c = try root.entql_task.Create();
        defer c.deinit();
        _ = try c.setFieldValue("entql_project_id", p2_id);
        _ = try c.setFieldValue("tenant_id", @as(i64, 2));
        _ = try c.setFieldValue("label", "t2");
        var r = try c.Save();
        defer deinitEntity(infos, task_info, &r, allocator);
    }

    // 1. Missing PrivacyContext fails closed on target policy across All, not_has, Count, Exist.
    {
        var q = root.entql_org.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(projects)");
        try std.testing.expectError(error.PrivacyDenied, q.All());
    }
    {
        var q = root.entql_org.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("not_has(projects)");
        try std.testing.expectError(error.PrivacyDenied, q.All());
    }
    {
        var q = root.entql_org.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(projects)");
        try std.testing.expectError(error.PrivacyDenied, q.Count());
    }
    {
        var q = root.entql_org.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(projects)");
        try std.testing.expectError(error.PrivacyDenied, q.Exist());
    }
    // Explicit `.deny` policy (`OnQuery` on `SecretNote`) fails closed even with a context.
    {
        var q = root.entql_org.withContext(allow_ctx).Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(notes)");
        try std.testing.expectError(error.PrivacyDenied, q.All());
    }
    // Policy filter (`guest` role -> static `1 = 0`) hides all target rows without invalid-free.
    {
        var q = root.entql_org.withContext(.{ .role = "guest" }).Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(projects)");
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 0), rows.items.len);
    }

    // 2. Attach tenant-1 interceptor for projects & tasks.
    const TenantScope = struct {
        fn run(_: ?*anyopaque, ctx: *intercept.QueryView) anyerror!void {
            if (std.mem.eql(u8, ctx.table_name, "entql_project") or std.mem.eql(u8, ctx.table_name, "entql_task")) {
                try ctx.whereEq("tenant_id", .{ .int = 1 });
            }
        }
    };
    try client_mod.UseInterceptor(infos, &root, .{ .intercept = TenantScope.run });

    // `has(projects)` sees only tenant 1's projects -> Org1 only.
    {
        var q = root.entql_org.withContext(allow_ctx).Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(projects)");
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqualStrings("org1", rows.items[0].name);
    }
    // `not_has(projects)` treats tenant 2's project as invisible -> Org2 matches.
    {
        var q = root.entql_org.withContext(allow_ctx).Query();
        defer q.deinit();
        _ = try q.WhereEntQL("not_has(projects)");
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqualStrings("org2", rows.items[0].name);
    }
    // Caller-supplied `tenant_id = 2` cannot override interceptor's `tenant_id = 1`.
    {
        var q = root.entql_org.withContext(allow_ctx).Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(projects, tenant_id = 2)");
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 0), rows.items.len);
    }
    // Count() enforces target scoping too.
    {
        var q = root.entql_org.withContext(allow_ctx).Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(projects)");
        try std.testing.expectEqual(@as(i64, 1), try q.Count());
    }
    // 2-hop nested `has(projects, has(tasks))`: lowers inner edge against Project
    // (not Org) and scopes both Project and Task to tenant 1.
    {
        var q = root.entql_org.withContext(allow_ctx).Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(projects, has(tasks))");
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqualStrings("org1", rows.items[0].name);
    }
    // 2-hop with mismatched inner tenant returns 0 rows.
    {
        var q = root.entql_org.withContext(allow_ctx).Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(projects, has(tasks, tenant_id = 2))");
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 0), rows.items.len);
    }
}

test "Join with composite cursor pagination and >256B OrderBy terms avoids double-quoting and realloc UAF" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");

    const OwnerBase = Schema("JoinCurOwner", .{ .fields = &.{field.String("name")} });
    const Order = Schema("JoinCurOrder", .{
        .fields = &.{
            field.Int("join_cur_owner_id"),
            field.Int("score"),
            field.String("long_sortable_label_column_alpha"),
        },
        .edges = &.{edge.From("owner", OwnerBase).Field("join_cur_owner_id")},
    });
    const Owner = Schema("JoinCurOwner", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("orders", Order)},
    });

    const graph = comptime buildGraph(&.{ Owner, Order });
    const infos = graph.types;
    const owner_info = comptime fromSchema(Owner);
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var owner_id: i64 = 0;
    {
        var c = try root.join_cur_owner.Create();
        defer c.deinit();
        _ = try c.setFieldValue("name", "alice");
        var r = try c.Save();
        defer deinitEntity(infos, owner_info, &r, allocator);
        owner_id = r.id;
    }
    var o1_id: i64 = 0;
    inline for (.{ .{ 10, "a" }, .{ 10, "b" }, .{ 20, "c" } }) |item| {
        var c = try root.join_cur_order.Create();
        defer c.deinit();
        _ = try c.setFieldValue("join_cur_owner_id", owner_id);
        _ = try c.setFieldValue("score", @as(i64, item[0]));
        _ = try c.setFieldValue("long_sortable_label_column_alpha", item[1]);
        var r = try c.Save();
        defer deinitEntity(infos, order_info, &r, allocator);
        if (item[1][0] == 'a') o1_id = r.id;
    }

    // 1. Join + composite keyset cursor (`score` tie on 10, broken by `id > o1_id`).
    // Previously double/triple-quoted `"join_cur_order"."score"` and dangled stack
    // pointers from the `if (self.cursor_id)` block.
    {
        var q = root.join_cur_order.Query();
        defer q.deinit();
        _ = try q.joinEdge("owner", .inner, .{});
        _ = q.CursorKeyset("score", .{ .int = 10 }, o1_id, false);
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 2), rows.items.len);
        try std.testing.expectEqualStrings("b", rows.items[0].long_sortable_label_column_alpha);
        try std.testing.expectEqualStrings("c", rows.items[1].long_sortable_label_column_alpha);
    }

    // 2. Join + enough ORDER BY terms to exceed the old 256-byte scratch buffer:
    // each qualified string has its own allocation, so later appends never
    // reallocate and invalidate earlier slices in `selector`.
    {
        var q = root.join_cur_order.Query();
        defer q.deinit();
        _ = try q.joinEdge("owner", .inner, .{});
        var i: usize = 0;
        while (i < 10) : (i += 1) {
            _ = try q.OrderBy(&.{sql.OrderAsc("long_sortable_label_column_alpha")});
        }
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 3), rows.items.len);
        try std.testing.expectEqualStrings("a", rows.items[0].long_sortable_label_column_alpha);
        try std.testing.expectEqualStrings("b", rows.items[1].long_sortable_label_column_alpha);
        try std.testing.expectEqualStrings("c", rows.items[2].long_sortable_label_column_alpha);
    }

    // 3. Join + outer Where on shared column name `id` must qualify outer `id`
    // with the source table (no ambiguous column error).
    {
        var q = root.join_cur_order.Query();
        defer q.deinit();
        _ = try q.joinEdge("owner", .inner, .{});
        _ = try q.Where(sql.EQ("id", .{ .int = o1_id }));
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqual(o1_id, rows.items[0].id);
    }

    // 4. Page(0, per_page) clamps offset to 0 without unsigned underflow, and
    // Cursor + OrderBy emits explicit OrderBy terms BEFORE the PK tie-breaker.
    {
        var q = root.join_cur_order.Query();
        defer q.deinit();
        _ = q.Page(0, 5);
        try std.testing.expectEqual(@as(?usize, 0), q.offset_val);

        _ = q.Cursor("score", .{ .int = 0 });
        _ = try q.OrderBy(&.{sql.OrderDesc("score")});
        var plan = try q.Explain(allocator, .text);
        defer plan.deinit(allocator);
        try std.testing.expect(std.mem.indexOf(u8, plan.sql, "ORDER BY \"score\" DESC, \"id\"") != null);
    }
}

test "sibling nested WithEdge paths merge onto the same parent edge slice without leaking" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Comment = Schema("SibComment", .{
        .fields = &.{field.String("body")},
    });
    const Tag = Schema("SibTag", .{
        .fields = &.{field.String("label")},
    });
    const Post = Schema("SibPost", .{
        .fields = &.{field.String("title")},
        .edges = &.{
            edge.To("comments", Comment),
            edge.To("tags", Tag),
        },
    });
    const Author = Schema("SibAuthor", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("posts", Post)},
    });
    const g = comptime buildGraph(&.{ Author, Post, Comment, Tag });
    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());
    const a_id = blk: {
        var c = try root.sib_author.Create();
        defer c.deinit();
        _ = try c.setFieldValue("name", "alice");
        var a = try c.Save();
        defer root.sib_author.deinitRow(&a);
        break :blk a.id;
    };
    const p_id = blk: {
        var c = try root.sib_post.Create();
        defer c.deinit();
        _ = try c.setFieldValue("title", "hello");
        _ = try c.setFieldValue("sib_author_id", a_id);
        var p = try c.Save();
        defer root.sib_post.deinitRow(&p);
        break :blk p.id;
    };
    {
        var c = try root.sib_comment.Create();
        defer c.deinit();
        _ = try c.setFieldValue("body", "nice");
        _ = try c.setFieldValue("sib_post_id", p_id);
        var cm = try c.Save();
        root.sib_comment.deinitRow(&cm);
    }
    {
        var c = try root.sib_tag.Create();
        defer c.deinit();
        _ = try c.setFieldValue("label", "zig");
        _ = try c.setFieldValue("sib_post_id", p_id);
        var tg = try c.Save();
        root.sib_tag.deinitRow(&tg);
    }

    var q = root.sib_author.Query();
    defer q.deinit();
    _ = try q.WithEdge("posts.comments");
    _ = try q.WithEdge("posts.tags");
    var rows = try q.All();
    defer q.deinitRows(&rows);

    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    const posts = rows.items[0].edges.posts orelse return error.MissingPosts;
    try std.testing.expectEqual(@as(usize, 1), posts.len);
    const comments = posts[0].edges.comments orelse return error.MissingComments;
    const tags = posts[0].edges.tags orelse return error.MissingTags;
    try std.testing.expectEqual(@as(usize, 1), comments.len);
    try std.testing.expectEqualStrings("nice", comments[0].body);
    try std.testing.expectEqual(@as(usize, 1), tags.len);
    try std.testing.expectEqualStrings("zig", tags[0].label);
}

test "Track1 query: 2nd-level WithEdge duplicate 1st-level PK, Iterate+joinEdge, joinEdge(.where) StorageKey" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const index = @import("../core/index.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const S = struct {
        const Author = struct {
            pub const schema_name = "T1QAuthor";
            pub const fields: []const field.Field = &.{field.String("name").StorageKey("author_name")};
            pub const edges: []const edge.Edge = &.{edge.To("posts", Post)};
            pub const indexes: []const index.Index = &.{};
        };
        const Post = struct {
            pub const schema_name = "T1QPost";
            pub const fields: []const field.Field = &.{field.String("title").StorageKey("post_title")};
            pub const edges: []const edge.Edge = &.{
                edge.From("author", Author).Ref("posts").Unique(),
                edge.To("comments", Comment),
            };
            pub const indexes: []const index.Index = &.{};
        };
        const Comment = struct {
            pub const schema_name = "T1QComment";
            pub const fields: []const field.Field = &.{field.String("body")};
            pub const edges: []const edge.Edge = &.{
                edge.From("post", Post).Ref("comments").Unique(),
            };
            pub const indexes: []const index.Index = &.{};
        };
    };
    const g = comptime buildGraph(&.{ S.Author, S.Post, S.Comment });
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    var ac = try root.t1_q_author.Create();
    defer ac.deinit();
    _ = try ac.setFieldValue("name", "alice");
    var author = try ac.Save();
    defer root.t1_q_author.deinitRow(&author);

    var pc = try root.t1_q_post.Create();
    defer pc.deinit();
    _ = try pc.setFieldValue("title", "hello");
    _ = try pc.setFieldValue("author_id", author.id);
    var post = try pc.Save();
    defer root.t1_q_post.deinitRow(&post);

    for ([_][]const u8{ "c1", "c2" }) |body| {
        var cc = try root.t1_q_comment.Create();
        defer cc.deinit();
        _ = try cc.setFieldValue("body", body);
        _ = try cc.setFieldValue("post_id", post.id);
        var cm = try cc.Save();
        root.t1_q_comment.deinitRow(&cm);
    }

    // Bug #4: 2 Comments sharing 1 Post -> BOTH get post.edges.author
    {
        var q = root.t1_q_comment.Query();
        defer q.deinit();
        _ = try q.WithEdge("post.author");
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 2), rows.items.len);
        for (rows.items) |c| {
            const posts = c.edges.post orelse return error.MissingPost;
            try std.testing.expectEqual(@as(usize, 1), posts.len);
            const authors = posts[0].edges.author orelse return error.MissingAuthor;
            try std.testing.expectEqual(@as(usize, 1), authors.len);
            try std.testing.expectEqualStrings("alice", authors[0].name);
        }
    }

    // Bug #11 & #12: Iterate() + joinEdge(.where) using StorageKey API field name "title"
    {
        const w = [_]sql.Predicate{sql.EQ("title", .{ .string = "hello" })};
        var q = root.t1_q_comment.Query();
        defer q.deinit();
        _ = try q.joinEdge("post", .inner, .{ .where = &w });
        var it = try q.Iterate();
        defer it.deinit();
        var count: usize = 0;
        while (try it.next()) |c| {
            const posts = c.edges.post orelse return error.MissingPost;
            try std.testing.expectEqual(@as(usize, 1), posts.len);
            try std.testing.expectEqualStrings("hello", posts[0].title);
            count += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), count);
    }
}

test "Track1 fix #1: OrderByEdgeCount enforces target privacy, tenant interceptors, and WithTrashed" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const index = @import("../core/index.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;

    // 1a. Target privacy `.deny` fails closed on OrderByEdgeCount.
    {
        const PrivS = struct {
            const Owner = struct {
                pub const schema_name = "T1EdgePrivOwner";
                pub const fields: []const field.Field = &.{field.String("name")};
                pub const edges: []const edge.Edge = &.{edge.To("secrets", Secret)};
                pub const indexes: []const index.Index = &.{};
            };
            const Secret = struct {
                pub const schema_name = "T1EdgePrivSecret";
                pub const fields: []const field.Field = &.{field.String("body")};
                pub const edges: []const edge.Edge = &.{edge.From("owner", Owner).Ref("secrets").Unique()};
                pub const indexes: []const index.Index = &.{};
                pub const policy: ?privacy.Policy = privacy.AlwaysDeny;
            };
        };
        const g = comptime buildGraph(&.{ PrivS.Owner, PrivS.Secret });
        var drv = try SQLiteDriver.open(allocator, ":memory:");
        defer drv.close();
        try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
        var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

        var q = root.t1_edge_priv_owner.Query();
        defer q.deinit();
        _ = try q.OrderByEdgeCount("secrets", true);
        try std.testing.expectError(error.PrivacyDenied, q.All());

        var q2 = root.t1_edge_priv_owner.withContext(.{ .op = .query }).Query();
        defer q2.deinit();
        _ = try q2.OrderByEdgeCount("secrets", true);
        try std.testing.expectError(error.PrivacyDenied, q2.All());
    }

    // 1b. Target tenant interceptor & WithTrashed() on soft-deletable O2M + M2M targets.
    {
        const ScopeS = struct {
            const Author = struct {
                pub const schema_name = "T1EdgeScopeAuthor";
                pub const fields: []const field.Field = &.{
                    field.String("name"),
                    field.Int("tenant_id"),
                };
                pub const edges: []const edge.Edge = &.{
                    edge.To("posts", Post),
                    edge.To("tags", Tag),
                };
                pub const indexes: []const index.Index = &.{};
            };
            const Post = struct {
                pub const schema_name = "T1EdgeScopePost";
                pub const fields: []const field.Field = &.{
                    field.String("title"),
                    field.Int("tenant_id"),
                    field.Time("deleted_at").Optional().Nillable(),
                };
                pub const edges: []const edge.Edge = &.{
                    edge.From("author", Author).Ref("posts").Unique(),
                };
                pub const indexes: []const index.Index = &.{};
                pub const soft_delete: bool = true;
            };
            const Tag = struct {
                pub const schema_name = "T1EdgeScopeTag";
                pub const fields: []const field.Field = &.{
                    field.String("label"),
                    field.Int("tenant_id"),
                };
                pub const edges: []const edge.Edge = &.{
                    edge.To("authors", Author),
                };
                pub const indexes: []const index.Index = &.{};
            };
        };
        const g = comptime buildGraph(&.{ ScopeS.Author, ScopeS.Post, ScopeS.Tag });
        var drv = try SQLiteDriver.open(allocator, ":memory:");
        defer drv.close();
        try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
        var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

        // Seed 2 authors in tenant 1:
        //   alice: 1 active post (tenant 1) + 2 trashed posts (tenant 1) + 2 posts (tenant 2)
        //   bob:   2 active posts (tenant 1)
        const alice_id = id: {
            var b = try root.t1_edge_scope_author.Create();
            defer b.deinit();
            _ = try b.setFieldValue("name", "alice");
            _ = try b.setFieldValue("tenant_id", @as(i64, 1));
            var r = try b.Save();
            defer root.t1_edge_scope_author.deinitRow(&r);
            break :id r.id;
        };
        const bob_id = id: {
            var b = try root.t1_edge_scope_author.Create();
            defer b.deinit();
            _ = try b.setFieldValue("name", "bob");
            _ = try b.setFieldValue("tenant_id", @as(i64, 1));
            var r = try b.Save();
            defer root.t1_edge_scope_author.deinitRow(&r);
            break :id r.id;
        };

        // Alice posts
        for ([_]struct { title: []const u8, tid: i64, trash: bool }{
            .{ .title = "a1", .tid = 1, .trash = false },
            .{ .title = "a2_trashed", .tid = 1, .trash = true },
            .{ .title = "a3_trashed", .tid = 1, .trash = true },
            .{ .title = "a4_other", .tid = 2, .trash = false },
            .{ .title = "a5_other", .tid = 2, .trash = false },
        }) |spec| {
            var b = try root.t1_edge_scope_post.Create();
            defer b.deinit();
            _ = try b.setFieldValue("title", spec.title);
            _ = try b.setFieldValue("tenant_id", spec.tid);
            _ = try b.setFieldValue("author_id", alice_id);
            var r = try b.Save();
            const pid = r.id;
            root.t1_edge_scope_post.deinitRow(&r);
            if (spec.trash) {
                var d = root.t1_edge_scope_post.Delete();
                defer d.deinit();
                _ = try d.Where(sql.EQ("id", .{ .int = pid }));
                _ = try d.Exec();
            }
        }
        // Bob posts (2 active tenant 1)
        for ([_][]const u8{ "b1", "b2" }) |title| {
            var b = try root.t1_edge_scope_post.Create();
            defer b.deinit();
            _ = try b.setFieldValue("title", title);
            _ = try b.setFieldValue("tenant_id", @as(i64, 1));
            _ = try b.setFieldValue("author_id", bob_id);
            var r = try b.Save();
            root.t1_edge_scope_post.deinitRow(&r);
        }

        // Tenant interceptor scoping tenant_id = 1
        var tenant_val: i64 = 1;
        const TenantHook = struct {
            fn run(ctx: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
                const tid: *i64 = @ptrCast(@alignCast(ctx.?));
                try view.whereEq("tenant_id", .{ .int = tid.* });
            }
        };
        var chain = intercept.InterceptorChain.init(allocator);
        defer chain.deinit();
        try chain.use(.{ .ctx = &tenant_val, .intercept = TenantHook.run });
        const scoped_author = root.t1_edge_scope_author.withInterceptors(&chain);

        // Without WithTrashed: bob (2 active t1) > alice (1 active t1; t2 & trashed excluded).
        {
            var q = scoped_author.Query();
            defer q.deinit();
            _ = try q.OrderByEdgeCount("posts", true);
            var rows = try q.All();
            defer q.deinitRows(&rows);
            try std.testing.expectEqual(@as(usize, 2), rows.items.len);
            try std.testing.expectEqualStrings("bob", rows.items[0].name);
            try std.testing.expectEqualStrings("alice", rows.items[1].name);
        }

        // With WithTrashed: alice (3 t1 including 2 trashed; t2 still excluded) > bob (2 t1).
        {
            var q = scoped_author.Query();
            defer q.deinit();
            _ = q.WithTrashed();
            _ = try q.OrderByEdgeCount("posts", true);
            var rows = try q.All();
            defer q.deinitRows(&rows);
            try std.testing.expectEqual(@as(usize, 2), rows.items.len);
            try std.testing.expectEqualStrings("alice", rows.items[0].name);
            try std.testing.expectEqualStrings("bob", rows.items[1].name);
        }

        // M2M tags: verify Explain includes INNER JOIN + target tenant_id scope.
        {
            var q = scoped_author.Query();
            defer q.deinit();
            _ = try q.OrderBy(&.{sql.OrderAsc("name")});
            _ = try q.OrderByEdgeCount("tags", true);
            _ = try q.OrderBy(&.{sql.OrderDesc("id")});
            var exp = try q.Explain(allocator, .text);
            defer exp.deinit(allocator);
            const name_idx = std.mem.indexOf(u8, exp.sql, "\"name\"") orelse return error.MissingOrderName;
            const count_idx = std.mem.indexOf(u8, exp.sql, "INNER JOIN \"t1_edge_scope_tag\"") orelse return error.MissingM2MJoin;
            const tenant_idx = std.mem.indexOf(u8, exp.sql, "\"t1_edge_scope_tag\".\"tenant_id\" = ?") orelse return error.MissingTenantScope;
            const id_idx = std.mem.indexOf(u8, exp.sql, "\"id\" DESC") orelse return error.MissingOrderId;
            try std.testing.expect(name_idx < count_idx);
            try std.testing.expect(count_idx < tenant_idx);
            try std.testing.expect(tenant_idx < id_idx);
        }
    }
}

test "Track1 fix #2: Max and Min return String and Float accurately on SQLite" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const Item = Schema("T1MaxMinItem", .{
        .fields = &.{
            field.String("name"),
            field.Float("price"),
            field.Int("qty"),
        },
    });
    const g = comptime buildGraph(&.{Item});
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    for ([_]struct { name: []const u8, price: f64, qty: i64 }{
        .{ .name = "alice", .price = 1.50, .qty = 3 },
        .{ .name = "charlie", .price = 9.99, .qty = 7 },
        .{ .name = "bob", .price = 4.25, .qty = 5 },
    }) |row| {
        var b = try root.t1_max_min_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", row.name);
        _ = try b.setFieldValue("price", row.price);
        _ = try b.setFieldValue("qty", row.qty);
        var e = try b.Save();
        root.t1_max_min_item.deinitRow(&e);
    }

    var q = root.t1_max_min_item.Query();
    defer q.deinit();

    const max_name = try q.Max("name");
    defer if (max_name == .string) allocator.free(max_name.string);
    try std.testing.expect(max_name == .string);
    try std.testing.expectEqualStrings("charlie", max_name.string);

    const min_name = try q.Min("name");
    defer if (min_name == .string) allocator.free(min_name.string);
    try std.testing.expect(min_name == .string);
    try std.testing.expectEqualStrings("alice", min_name.string);

    const max_price = try q.Max("price");
    try std.testing.expect(max_price == .float);
    try std.testing.expectApproxEqAbs(@as(f64, 9.99), max_price.float, 1e-9);

    const min_price = try q.Min("price");
    try std.testing.expect(min_price == .float);
    try std.testing.expectApproxEqAbs(@as(f64, 1.50), min_price.float, 1e-9);

    const max_qty = try q.Max("qty");
    try std.testing.expect(max_qty == .int);
    try std.testing.expectEqual(@as(i64, 7), max_qty.int);
}

test "Track1 fix #3: Modify with multi-table JOIN qualifies pre-injected root predicates and IDs()" {
    const field = @import("../core/field.zig");
    const index = @import("../core/index.zig");
    const edge = @import("../core/edge.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const S = struct {
        const Cust = struct {
            pub const schema_name = "T1ModJoinCust";
            pub const fields: []const field.Field = &.{
                field.String("name"),
                field.Int("tenant_id"),
                field.Time("deleted_at").Optional().Nillable(),
            };
            pub const edges: []const edge.Edge = &.{};
            pub const indexes: []const index.Index = &.{};
            pub const soft_delete: bool = true;
        };
        const Ord = struct {
            pub const schema_name = "T1ModJoinOrd";
            pub const fields: []const field.Field = &.{
                field.Int("cust_id"),
                field.Int("tenant_id"),
                field.Time("deleted_at").Optional().Nillable(),
            };
            pub const edges: []const edge.Edge = &.{};
            pub const indexes: []const index.Index = &.{};
            pub const soft_delete: bool = true;
        };
    };
    const g = comptime buildGraph(&.{ S.Cust, S.Ord });
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    const c1_id = id: {
        var b = try root.t1_mod_join_cust.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "alice");
        _ = try b.setFieldValue("tenant_id", @as(i64, 1));
        var r = try b.Save();
        defer root.t1_mod_join_cust.deinitRow(&r);
        break :id r.id;
    };
    const c2_id = id: {
        var b = try root.t1_mod_join_cust.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "bob");
        _ = try b.setFieldValue("tenant_id", @as(i64, 2));
        var r = try b.Save();
        defer root.t1_mod_join_cust.deinitRow(&r);
        break :id r.id;
    };
    for ([_]struct { cid: i64, tid: i64 }{
        .{ .cid = c1_id, .tid = 1 },
        .{ .cid = c2_id, .tid = 2 },
    }) |o| {
        var b = try root.t1_mod_join_ord.Create();
        defer b.deinit();
        _ = try b.setFieldValue("cust_id", o.cid);
        _ = try b.setFieldValue("tenant_id", o.tid);
        var r = try b.Save();
        root.t1_mod_join_ord.deinitRow(&r);
    }

    var tid_val: i64 = 1;
    const TenantHook = struct {
        fn run(ctx: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
            const tid: *i64 = @ptrCast(@alignCast(ctx.?));
            try view.whereEq("tenant_id", .{ .int = tid.* });
        }
    };
    var chain = intercept.InterceptorChain.init(allocator);
    defer chain.deinit();
    try chain.use(.{ .ctx = &tid_val, .intercept = TenantHook.run });
    const scoped_cust = root.t1_mod_join_cust.withInterceptors(&chain);

    const joinOrd = struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            _ = try s.join(.{
                .kind = .inner,
                .table = .{ .name = "t1_mod_join_ord", .alias = "o" },
                .on_columns = .{
                    .left = "id",
                    .left_qualifier = "t1_mod_join_cust",
                    .right = "cust_id",
                    .right_qualifier = "o",
                },
            });
        }
    }.modify;

    // All() succeeds without ambiguous `deleted_at` or `tenant_id`.
    {
        var q = scoped_cust.Query();
        defer q.deinit();
        _ = q.Modify(null, joinOrd);
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqualStrings("alice", rows.items[0].name);
    }

    // IDs() succeeds without ambiguous `id`, `deleted_at`, or `tenant_id`.
    {
        var q = scoped_cust.Query();
        defer q.deinit();
        _ = q.Modify(null, joinOrd);
        var ids = try q.IDs();
        defer ids.deinit();
        try std.testing.expectEqual(@as(usize, 1), ids.items.len);
        try std.testing.expectEqual(c1_id, ids.items[0]);
    }
}

test "Track1 fix #4, #5, #6: Exist+GroupBy SELECT 1, Distinct/Cursor/Having Count, scalar agg strips ORDER/LIMIT/OFFSET" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const Member = Schema("T1Fix456Member", .{
        .fields = &.{
            field.String("role"),
            field.Int("amount"),
        },
    });
    const g = comptime buildGraph(&.{Member});
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    for ([_]struct { role: []const u8, amount: i64 }{
        .{ .role = "admin", .amount = 10 },
        .{ .role = "admin", .amount = 20 },
        .{ .role = "user", .amount = 30 },
        .{ .role = "user", .amount = 40 },
    }) |m| {
        var b = try root.t1_fix456_member.Create();
        defer b.deinit();
        _ = try b.setFieldValue("role", m.role);
        _ = try b.setFieldValue("amount", m.amount);
        var r = try b.Save();
        root.t1_fix456_member.deinitRow(&r);
    }

    // Fix #4: GroupBy + Having + Exist emits `SELECT 1 FROM ... GROUP BY ... HAVING ... LIMIT 1`.
    {
        var q = root.t1_fix456_member.Query();
        defer q.deinit();
        _ = try q.GroupBy(&.{"role"});
        _ = q.Having(sql.Raw("COUNT(*) > 1"));
        {
            const prev = q.limit_val;
            defer q.limit_val = prev;
            q.limit_val = 1;
            var built = try q.buildQueryImpl(1, null, true);
            defer built.deinit();
            try std.testing.expectEqualStrings(
                "SELECT 1 FROM \"t1_fix456_member\" GROUP BY \"role\" HAVING (COUNT(*) > 1) LIMIT 1",
                built.sql,
            );
        }
        try std.testing.expect(try q.Exist());

        var q_none = root.t1_fix456_member.Query();
        defer q_none.deinit();
        _ = try q_none.GroupBy(&.{"role"});
        _ = q_none.Having(sql.Raw("COUNT(*) > 99"));
        try std.testing.expect(!(try q_none.Exist()));
    }

    // Fix #5a: Distinct().Count() counts distinct projected rows via __zent_distinct.
    {
        var q = root.t1_fix456_member.Query();
        defer q.deinit();
        _ = q.Select(&.{"role"}).Distinct();
        var built = try q.buildCountQuery();
        defer built.deinit();
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "SELECT COUNT(*) FROM (SELECT DISTINCT ") != null);
        try std.testing.expect(std.mem.indexOf(u8, built.sql, ") AS __zent_distinct") != null);
        try std.testing.expectEqual(@as(i64, 2), try q.Count());
    }

    // Fix #5b: Cursor().Count() applies cursor predicate.
    {
        var q = root.t1_fix456_member.Query();
        defer q.deinit();
        _ = q.Cursor("id", .{ .int = 2 });
        try std.testing.expectEqual(@as(i64, 2), try q.Count());
    }

    // Fix #5c: Groupless Having().Count() returns 0 when HAVING filters out the aggregate row.
    {
        var q = root.t1_fix456_member.Query();
        defer q.deinit();
        _ = q.Having(sql.Raw("COUNT(*) > 99"));
        try std.testing.expectEqual(@as(i64, 0), try q.Count());
    }

    // Fix #6: buildAggregateQuery omits ORDER BY / LIMIT / OFFSET on scalar aggregates.
    {
        var q = root.t1_fix456_member.Query();
        defer q.deinit();
        _ = try q.OrderBy(&.{sql.OrderDesc("role")});
        _ = q.Offset(5).Limit(0);
        var built = try q.buildAggregateQuery("SUM(\"amount\")");
        defer built.deinit();
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "ORDER BY") == null);
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "LIMIT") == null);
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "OFFSET") == null);
        try std.testing.expectApproxEqAbs(@as(f64, 100.0), try q.Sum("amount"), 1e-9);
    }
}

test "Track1 fix #7: rewriteTargetPred maps StorageKey for like_escaped, or_in, vector_distance, in_subquery, in_select" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const index = @import("../core/index.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const S = struct {
        const Post = struct {
            pub const schema_name = "T1RwPost";
            pub const fields: []const field.Field = &.{
                field.String("title").StorageKey("post_title"),
            };
            pub const edges: []const edge.Edge = &.{edge.To("comments", Comment)};
            pub const indexes: []const index.Index = &.{};
        };
        const Comment = struct {
            pub const schema_name = "T1RwComment";
            pub const fields: []const field.Field = &.{field.String("body")};
            pub const edges: []const edge.Edge = &.{
                edge.From("post", Post).Ref("comments").Unique(),
            };
            pub const indexes: []const index.Index = &.{};
        };
    };
    const g = comptime buildGraph(&.{ S.Post, S.Comment });
    const post_info = g.types[0];

    // Direct unit check of all 5 newly mapped variants in rewriteTargetPred.
    {
        var nodes: std.ArrayListUnmanaged(*sql.Predicate) = .empty;
        defer {
            for (nodes.items) |n| allocator.destroy(n);
            nodes.deinit(allocator);
        }
        const rw_like = try rewriteTargetPred(post_info, allocator, sql.ContainsEscaped("title", "zig"), &nodes);
        try std.testing.expectEqualStrings("post_title", rw_like.like_escaped.column);

        const chunks = [_][]const sql.Value{&.{.{ .string = "a" }}};
        const rw_or_in = try rewriteTargetPred(post_info, allocator, sql.OrIn("title", &chunks), &nodes);
        try std.testing.expectEqualStrings("post_title", rw_or_in.or_in.column);

        const rw_vec = try rewriteTargetPred(post_info, allocator, .{ .vector_distance = .{
            .column = "title",
            .op = .l2,
            .value = .{ .string = "[1,0]" },
            .cmp = .lt,
            .threshold = .{ .float = 0.5 },
        } }, &nodes);
        try std.testing.expectEqualStrings("post_title", rw_vec.vector_distance.column);

        const rw_sub = try rewriteTargetPred(post_info, allocator, .{ .in_subquery = .{
            .column = "title",
            .sql = "SELECT 'a'",
        } }, &nodes);
        try std.testing.expectEqualStrings("post_title", rw_sub.in_subquery.column);

        const rw_sel = try rewriteTargetPred(post_info, allocator, .{ .in_select = .{
            .column = "title",
            .table = "other",
            .select_column = "x",
            .preds = &.{},
        } }, &nodes);
        try std.testing.expectEqualStrings("post_title", rw_sel.in_select.column);
    }

    // End-to-end SQLite check: ContainsEscaped on StorageKey field in both
    // joinEdge(.where) and has_neighbors_with (Has<Edge>With).
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    const p1_id = id: {
        var b = try root.t1_rw_post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("title", "hello_zig_100%");
        var r = try b.Save();
        defer root.t1_rw_post.deinitRow(&r);
        break :id r.id;
    };
    {
        var b = try root.t1_rw_comment.Create();
        defer b.deinit();
        _ = try b.setFieldValue("body", "c1");
        _ = try b.setFieldValue("post_id", p1_id);
        var r = try b.Save();
        root.t1_rw_comment.deinitRow(&r);
    }

    const like_pred = [_]sql.Predicate{sql.ContainsEscaped("title", "zig_100%")};
    // 1) joinEdge(.where)
    {
        var q = root.t1_rw_comment.Query();
        defer q.deinit();
        _ = try q.joinEdge("post", .inner, .{ .where = &like_pred });
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    }
    // 2) Has<Edge>With (.has_neighbors_with)
    {
        const comment_info = g.types[1];
        const post_edge = comptime findEdgeInfo(comment_info, "post");
        const step = comptime buildEdgeStep(post_edge, comment_info, post_info);
        var q = root.t1_rw_comment.Query();
        defer q.deinit();
        _ = try q.Where(sql.Predicate{ .has_neighbors_with = .{
            .step = step,
            .preds = &like_pred,
            .soft_delete = false,
            .render = graph_neighbors.appendHasNeighborsWith,
        } });
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    }
}

test "Track1 fix #8: QueryBuilder does not pollute predicates or limit_val across calls" {
    const field = @import("../core/field.zig");
    const index = @import("../core/index.zig");
    const edge = @import("../core/edge.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;

    const FilterState = struct {
        const pred = sql.EQ("tenant_id", .{ .int = 1 });
        fn rule(_: privacy.PrivacyContext) ?*const anyopaque {
            return @ptrCast(&pred);
        }
    };
    const Item = struct {
        pub const schema_name = "T1PolluteItem";
        pub const fields: []const field.Field = &.{
            field.String("name"),
            field.Int("tenant_id"),
        };
        pub const edges: []const edge.Edge = &.{};
        pub const indexes: []const index.Index = &.{};
        pub const policy: ?privacy.Policy = .{
            .rules = &.{privacy.Filter(FilterState.rule)},
        };
    };

    const g = comptime buildGraph(&.{Item});
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    const pctx = privacy.PrivacyContext{ .op = .query };
    const ctx_item = root.t1_pollute_item.withContext(pctx);

    for ([_][]const u8{ "a", "b", "c" }) |name| {
        var b = try ctx_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", name);
        _ = try b.setFieldValue("tenant_id", @as(i64, 1));
        var r = try b.Save();
        ctx_item.deinitRow(&r);
    }

    // 8a. paged() does NOT duplicate privacy filter args on All().
    {
        const LogCap = struct {
            var last_arg_count: usize = 0;
            fn onQuery(lc: LogContext) void {
                last_arg_count = if (lc.args) |a| a.len else 0;
            }
        };
        LogCap.last_arg_count = 0;
        var q = ctx_item.Query();
        defer q.deinit();
        q.logger = .{ .onQuery = LogCap.onQuery };

        var page = try q.paged(1, 2);
        defer page.deinit();
        try std.testing.expectEqual(@as(i64, 3), page.total);
        try std.testing.expectEqual(@as(usize, 2), page.items.items.len);
        // Only ONE bound arg for the single privacy filter (not duplicated!).
        try std.testing.expectEqual(@as(usize, 1), LogCap.last_arg_count);
        // Builder state is restored cleanly.
        try std.testing.expectEqual(@as(usize, 0), q.predicates.items.len);
        try std.testing.expectEqual(@as(?usize, null), q.limit_val);
        try std.testing.expectEqual(@as(?usize, null), q.offset_val);
    }

    // 8b. Exist() followed by All() returns ALL 3 rows (limit_val not stuck at 1).
    {
        var q = ctx_item.Query();
        defer q.deinit();
        try std.testing.expect(try q.Exist());
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 3), rows.items.len);
    }

    // 8c. Limit(1).ScanInt() and Limit(1).Only() do NOT return NotSingular.
    {
        var q = ctx_item.Query();
        defer q.deinit();
        _ = q.Limit(1);
        const first_id = try q.ScanInt();
        try std.testing.expect(first_id > 0);
        try std.testing.expectEqual(@as(?usize, 1), q.limit_val);

        var only_row = try q.Only();
        defer ctx_item.deinitRow(&only_row);
        try std.testing.expectEqual(first_id, only_row.id);
        try std.testing.expectEqual(@as(?usize, 1), q.limit_val);
    }
}

test "Wave2b #1: buildAggregateQuery qualifies root predicates and agg column after Modify JOIN/alias" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const Invoice = Schema("W2bAggInvoice", .{
        .fields = &.{
            field.Int("tenant_id"),
            field.Int("amount"),
            field.Time("deleted_at").Optional().Nillable(),
        },
        .soft_delete = true,
    });
    const Line = Schema("W2bAggLine", .{
        .fields = &.{
            field.Int("invoice_id"),
            field.Int("tenant_id"),
            field.Int("amount"),
            field.Time("deleted_at").Optional().Nillable(),
        },
        .soft_delete = true,
    });
    const g = comptime buildGraph(&.{ Invoice, Line });
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    const inv1 = blk: {
        var b = try root.w2b_agg_invoice.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", @as(i64, 7));
        _ = try b.setFieldValue("amount", @as(i64, 100));
        var r = try b.Save();
        defer root.w2b_agg_invoice.deinitRow(&r);
        break :blk r.id;
    };
    const inv2_deleted = blk: {
        var b = try root.w2b_agg_invoice.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", @as(i64, 7));
        _ = try b.setFieldValue("amount", @as(i64, 500));
        var r = try b.Save();
        defer root.w2b_agg_invoice.deinitRow(&r);
        break :blk r.id;
    };
    const inv3_other_tenant = blk: {
        var b = try root.w2b_agg_invoice.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", @as(i64, 9));
        _ = try b.setFieldValue("amount", @as(i64, 900));
        var r = try b.Save();
        defer root.w2b_agg_invoice.deinitRow(&r);
        break :blk r.id;
    };
    // Soft-delete inv2
    _ = try drv.asDriver().exec("UPDATE \"w2b_agg_invoice\" SET \"deleted_at\" = 1000 WHERE \"id\" = ?", &.{.{ .int = inv2_deleted }});

    for ([_]struct { inv_id: i64, tid: i64, amt: i64 }{
        .{ .inv_id = inv1, .tid = 7, .amt = 1 },
        .{ .inv_id = inv2_deleted, .tid = 7, .amt = 2 },
        .{ .inv_id = inv3_other_tenant, .tid = 9, .amt = 3 },
    }) |ln| {
        var b = try root.w2b_agg_line.Create();
        defer b.deinit();
        _ = try b.setFieldValue("invoice_id", ln.inv_id);
        _ = try b.setFieldValue("tenant_id", ln.tid);
        _ = try b.setFieldValue("amount", ln.amt);
        var r = try b.Save();
        root.w2b_agg_line.deinitRow(&r);
    }

    const TenantHook = struct {
        fn run(ctx: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
            const tid: *const i64 = @ptrCast(@alignCast(ctx.?));
            try view.whereEq("tenant_id", .{ .int = tid.* });
        }
    };
    var tid_val: i64 = 7;
    var chain = intercept.InterceptorChain.init(allocator);
    defer chain.deinit();
    try chain.use(.{ .ctx = &tid_val, .intercept = TenantHook.run });
    const scoped = root.w2b_agg_invoice.withInterceptors(&chain);

    // 1a. Modify adds JOIN to a table sharing `amount`, `tenant_id`, and `deleted_at`.
    const addJoin = struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            _ = try s.join(.{
                .kind = .inner,
                .table = .{ .name = "w2b_agg_line", .alias = "ln" },
                .on_columns = .{
                    .left = "id",
                    .left_qualifier = "w2b_agg_invoice",
                    .right = "invoice_id",
                    .right_qualifier = "ln",
                },
            });
        }
    }.modify;

    {
        var q = scoped.Query();
        defer q.deinit();
        _ = q.Modify(null, addJoin);
        try std.testing.expectEqual(@as(f64, 100.0), try q.Sum("amount"));
        try std.testing.expectEqual(@as(f64, 100.0), try q.Avg("amount"));
        try std.testing.expectEqual(@as(f64, 100.0), try q.SumOrZero("amount"));
    }

    // 1b. Modify sets root table alias AND adds JOIN.
    const aliasAndJoin = struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            s.table.?.alias = "inv";
            _ = try s.join(.{
                .kind = .inner,
                .table = .{ .name = "w2b_agg_line", .alias = "ln" },
                .on_columns = .{
                    .left = "id",
                    .left_qualifier = "inv",
                    .right = "invoice_id",
                    .right_qualifier = "ln",
                },
            });
        }
    }.modify;

    {
        var q = scoped.Query();
        defer q.deinit();
        _ = q.Modify(null, aliasAndJoin);
        try std.testing.expectEqual(@as(f64, 100.0), try q.Sum("amount"));
    }
}

test "Wave2b #2: Modify alias + JOIN rewrites SELECT, GROUP BY, ORDER BY, and OrderByEdgeCount" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const index = @import("../core/index.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const S = struct {
        const Author = struct {
            pub const schema_name = "W2bModAuthor";
            pub const fields: []const field.Field = &.{
                field.String("name"),
                field.String("role"),
            };
            pub const edges: []const edge.Edge = &.{
                edge.To("posts", Post),
            };
            pub const indexes: []const index.Index = &.{};
        };
        const Post = struct {
            pub const schema_name = "W2bModPost";
            pub const fields: []const field.Field = &.{
                field.String("title"),
                field.String("role"),
            };
            pub const edges: []const edge.Edge = &.{
                edge.From("author", Author).Ref("posts").Unique(),
            };
            pub const indexes: []const index.Index = &.{};
        };
    };

    const g = comptime buildGraph(&.{ S.Author, S.Post });
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    const a1_id = blk: {
        var b = try root.w2b_mod_author.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "alice");
        _ = try b.setFieldValue("role", "eng");
        var r = try b.Save();
        defer root.w2b_mod_author.deinitRow(&r);
        break :blk r.id;
    };
    const a2_id = blk: {
        var b = try root.w2b_mod_author.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "bob");
        _ = try b.setFieldValue("role", "eng");
        var r = try b.Save();
        defer root.w2b_mod_author.deinitRow(&r);
        break :blk r.id;
    };

    // alice has 1 post, bob has 2 posts
    for ([_]struct { aid: i64, title: []const u8 }{
        .{ .aid = a1_id, .title = "p1" },
        .{ .aid = a2_id, .title = "p2" },
        .{ .aid = a2_id, .title = "p3" },
    }) |p| {
        var b = try root.w2b_mod_post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("title", p.title);
        _ = try b.setFieldValue("role", "post_role");
        _ = try b.setFieldValue("author_id", p.aid);
        var r = try b.Save();
        root.w2b_mod_post.deinitRow(&r);
    }

    const aliasJoin = struct {
        fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
            s.table.?.alias = "u";
            _ = try s.join(.{
                .kind = .inner,
                .table = .{ .name = "w2b_mod_post", .alias = "p" },
                .on_columns = .{
                    .left = "id",
                    .left_qualifier = "u",
                    .right = "author_id",
                    .right_qualifier = "p",
                },
            });
        }
    }.modify;

    // 2a. Alias + JOIN + Distinct + OrderByEdgeCount DESC + OrderBy("id") ASC runs cleanly on SQLite.
    {
        var q = root.w2b_mod_author.Query();
        defer q.deinit();
        _ = q.Distinct();
        _ = try q.OrderByEdgeCount("posts", true);
        _ = try q.OrderBy(&.{sql.OrderAsc("id")});
        _ = q.Modify(null, aliasJoin);

        var built = try q.buildQuery(g.types[0].fields.len);
        defer built.deinit();
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "\"u\".\"id\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "\"w2b_mod_author\".\"id\"") == null);
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "= \"u\".\"id\") DESC, \"u\".\"id\"") != null);

        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 2), rows.items.len);
        try std.testing.expectEqualStrings("bob", rows.items[0].name);
        try std.testing.expectEqualStrings("alice", rows.items[1].name);
    }

    // 2b. Alias + JOIN + GroupBy("role") qualifies GROUP BY with `"u"."role"` (both tables own `role`).
    {
        var q = root.w2b_mod_author.Query();
        defer q.deinit();
        _ = try q.GroupBy(&.{"role"});
        _ = q.Modify(null, aliasJoin);

        var built = try q.buildQueryImpl(1, null, true);
        defer built.deinit();
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "GROUP BY \"u\".\"role\"") != null);
        try std.testing.expect(try q.Exist());
    }
}

test "Wave2b #3: QueryIterator owns join_edges and outlives QueryBuilder.deinit" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const index = @import("../core/index.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const S = struct {
        const Post = struct {
            pub const schema_name = "W2bIterPost";
            pub const fields: []const field.Field = &.{field.String("title")};
            pub const edges: []const edge.Edge = &.{edge.To("comments", Comment)};
            pub const indexes: []const index.Index = &.{};
        };
        const Comment = struct {
            pub const schema_name = "W2bIterComment";
            pub const fields: []const field.Field = &.{field.String("body")};
            pub const edges: []const edge.Edge = &.{edge.From("post", Post).Ref("comments").Unique()};
            pub const indexes: []const index.Index = &.{};
        };
    };

    const g = comptime buildGraph(&.{ S.Post, S.Comment });
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    const post_id = blk: {
        var b = try root.w2b_iter_post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("title", "owned-iter-post");
        var r = try b.Save();
        defer root.w2b_iter_post.deinitRow(&r);
        break :blk r.id;
    };
    for ([_][]const u8{ "c1", "c2" }) |body| {
        var b = try root.w2b_iter_comment.Create();
        defer b.deinit();
        _ = try b.setFieldValue("body", body);
        _ = try b.setFieldValue("post_id", post_id);
        var r = try b.Save();
        root.w2b_iter_comment.deinitRow(&r);
    }

    const CommentClient = @TypeOf(root.w2b_iter_comment);
    const CommentQuery = @TypeOf(root.w2b_iter_comment.Query());
    const Helper = struct {
        fn open(client: CommentClient) !CommentQuery.QueryIterator {
            var q = client.Query();
            defer q.deinit();
            const w = [_]sql.Predicate{sql.EQ("title", .{ .string = "owned-iter-post" })};
            _ = try q.joinEdge("post", .inner, .{ .where = &w });
            _ = try q.OrderBy(&.{sql.OrderAsc("id")});
            return try q.Iterate();
        }
    };

    // `q` has already been deinited inside `Helper.open` before we iterate.
    var it = try Helper.open(root.w2b_iter_comment);
    defer it.deinit();

    var count: usize = 0;
    while (try it.next()) |c| {
        const posts = c.edges.post orelse return error.MissingPost;
        try std.testing.expectEqual(@as(usize, 1), posts.len);
        try std.testing.expectEqualStrings("owned-iter-post", posts[0].title);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "Wave2b #4: AggregateBy preserves float and bool group keys via readTypedAggValue" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const Sku = Schema("W2bAggBySku", .{
        .fields = &.{
            field.Float("price"),
            field.Bool("active"),
        },
    });
    const g = comptime buildGraph(&.{Sku});
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    for ([_]struct { price: f64, active: bool }{
        .{ .price = 1.5, .active = true },
        .{ .price = 1.5, .active = true },
        .{ .price = 1.9, .active = false },
    }) |item| {
        var b = try root.w2b_agg_by_sku.Create();
        defer b.deinit();
        _ = try b.setFieldValue("price", item.price);
        _ = try b.setFieldValue("active", item.active);
        var r = try b.Save();
        root.w2b_agg_by_sku.deinitRow(&r);
    }

    // Float group keys must come back as `.float` (1.5, 1.9), not truncated `.int`.
    {
        var q = root.w2b_agg_by_sku.Query();
        defer q.deinit();
        var metrics = try q.AggregateBy("COUNT(*)", "price");
        defer @TypeOf(q).freeGroupMetrics(&metrics);

        try std.testing.expectEqual(@as(usize, 2), metrics.items.len);
        var saw_1_5 = false;
        var saw_1_9 = false;
        for (metrics.items) |m| {
            try std.testing.expect(m.key == .float);
            if (@abs(m.key.float - 1.5) < 1e-9) {
                try std.testing.expectEqual(@as(i64, 2), m.value.int);
                saw_1_5 = true;
            } else if (@abs(m.key.float - 1.9) < 1e-9) {
                try std.testing.expectEqual(@as(i64, 1), m.value.int);
                saw_1_9 = true;
            }
        }
        try std.testing.expect(saw_1_5 and saw_1_9);
    }

    // Bool group keys must come back as `.bool`, not `.int`.
    {
        var q = root.w2b_agg_by_sku.Query();
        defer q.deinit();
        var metrics = try q.AggregateBy("COUNT(*)", "active");
        defer @TypeOf(q).freeGroupMetrics(&metrics);

        try std.testing.expectEqual(@as(usize, 2), metrics.items.len);
        var saw_true = false;
        var saw_false = false;
        for (metrics.items) |m| {
            try std.testing.expect(m.key == .bool);
            if (m.key.bool) {
                try std.testing.expectEqual(@as(i64, 2), m.value.int);
                saw_true = true;
            } else {
                try std.testing.expectEqual(@as(i64, 1), m.value.int);
                saw_false = true;
            }
        }
        try std.testing.expect(saw_true and saw_false);
    }
}

test "Wave2b #5: Limit(0) is respected by First() and Exist()" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const Item = Schema("W2bLimitZeroItem", .{
        .fields = &.{field.String("name")},
    });
    const g = comptime buildGraph(&.{Item});
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    {
        var b = try root.w2b_limit_zero_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "present");
        var r = try b.Save();
        root.w2b_limit_zero_item.deinitRow(&r);
    }

    var q = root.w2b_limit_zero_item.Query();
    defer q.deinit();
    _ = q.Limit(0);
    try std.testing.expect((try q.First()) == null);
    try std.testing.expect(!(try q.Exist()));
    try std.testing.expectEqual(@as(?usize, 0), q.limit_val);
}

test "Wave2b #6: CursorKeyset supports UUID/String primary keys without dropping ties" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const Event = Schema("W2bUuidCursorEvent", .{
        .fields = &.{
            field.UUID("id"),
            field.Int("score"),
        },
    });
    const g = comptime buildGraph(&.{Event});
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    const seed = [_]struct { id: []const u8, score: i64 }{
        .{ .id = "00000000-0000-0000-0000-000000000001", .score = 10 },
        .{ .id = "00000000-0000-0000-0000-000000000002", .score = 10 },
        .{ .id = "00000000-0000-0000-0000-000000000003", .score = 10 },
        .{ .id = "00000000-0000-0000-0000-000000000004", .score = 20 },
        .{ .id = "00000000-0000-0000-0000-000000000005", .score = 20 },
    };
    for (seed) |ev| {
        var b = try root.w2b_uuid_cursor_event.Create();
        defer b.deinit();
        _ = try b.setFieldValue("id", ev.id);
        _ = try b.setFieldValue("score", ev.score);
        var r = try b.Save();
        root.w2b_uuid_cursor_event.deinitRow(&r);
    }

    var seen = std.StringHashMap(void).init(allocator);
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        seen.deinit();
    }

    var cursor_score: i64 = 0;
    var cursor_id: []u8 = try allocator.dupe(u8, "");
    defer allocator.free(cursor_id);
    var total: usize = 0;

    while (true) {
        var q = root.w2b_uuid_cursor_event.Query();
        defer q.deinit();
        _ = q.CursorKeyset("score", .{ .int = cursor_score }, cursor_id, false).Limit(2);
        var rows = try q.All();
        defer q.deinitRows(&rows);
        if (rows.items.len == 0) break;
        for (rows.items) |e| {
            try std.testing.expect(!seen.contains(e.id));
            const k = try allocator.dupe(u8, e.id);
            {
                errdefer allocator.free(k);
                try seen.put(k, {});
            }
            cursor_score = e.score;
            allocator.free(cursor_id);
            cursor_id = try allocator.dupe(u8, e.id);
            total += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, seed.len), total);
}

test "Wave2b #7a: soft_delete honors StorageKey across all query and edge paths" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const index = @import("../core/index.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const S = struct {
        const Parent = struct {
            pub const schema_name = "W2bSdParent";
            pub const fields: []const field.Field = &.{
                field.String("name"),
                field.Int("bucket"),
                field.Int("amount"),
                field.Time("deleted_at").Optional().Nillable().StorageKey("del_time"),
            };
            pub const edges: []const edge.Edge = &.{
                edge.To("children", Child),
            };
            pub const indexes: []const index.Index = &.{};
            pub const soft_delete: bool = true;
        };
        const Child = struct {
            pub const schema_name = "W2bSdChild";
            pub const fields: []const field.Field = &.{
                field.String("label"),
                field.Time("deleted_at").Optional().Nillable().StorageKey("child_del_at"),
            };
            pub const edges: []const edge.Edge = &.{
                edge.From("parent", Parent).Ref("children").Unique(),
            };
            pub const indexes: []const index.Index = &.{};
            pub const soft_delete: bool = true;
        };
    };

    const g = comptime buildGraph(&.{ S.Parent, S.Child });
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    const p1 = blk: {
        var b = try root.w2b_sd_parent.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "live");
        _ = try b.setFieldValue("bucket", @as(i64, 1));
        _ = try b.setFieldValue("amount", @as(i64, 10));
        var r = try b.Save();
        defer root.w2b_sd_parent.deinitRow(&r);
        break :blk r.id;
    };
    const p2 = blk: {
        var b = try root.w2b_sd_parent.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "trashed");
        _ = try b.setFieldValue("bucket", @as(i64, 1));
        _ = try b.setFieldValue("amount", @as(i64, 90));
        var r = try b.Save();
        defer root.w2b_sd_parent.deinitRow(&r);
        break :blk r.id;
    };
    _ = try drv.asDriver().exec("UPDATE \"w2b_sd_parent\" SET \"del_time\" = 1234 WHERE \"id\" = ?", &.{.{ .int = p2 }});

    const c_live = blk: {
        var b = try root.w2b_sd_child.Create();
        defer b.deinit();
        _ = try b.setFieldValue("label", "keep");
        _ = try b.setFieldValue("parent_id", p1);
        var r = try b.Save();
        defer root.w2b_sd_child.deinitRow(&r);
        break :blk r.id;
    };
    _ = c_live;
    const c_del = blk: {
        var b = try root.w2b_sd_child.Create();
        defer b.deinit();
        _ = try b.setFieldValue("label", "gone");
        _ = try b.setFieldValue("parent_id", p1);
        var r = try b.Save();
        defer root.w2b_sd_child.deinitRow(&r);
        break :blk r.id;
    };
    _ = try drv.asDriver().exec("UPDATE \"w2b_sd_child\" SET \"child_del_at\" = 5678 WHERE \"id\" = ?", &.{.{ .int = c_del }});

    // All + WithEdge + OrderByEdgeCount
    {
        var q = root.w2b_sd_parent.Query();
        defer q.deinit();
        _ = try q.WithEdge("children");
        _ = try q.OrderByEdgeCount("children", true);
        var built = try q.buildQuery(g.types[0].fields.len);
        defer built.deinit();
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "del_time") != null);
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "child_del_at") != null);
        try std.testing.expect(std.mem.indexOf(u8, built.sql, "deleted_at") == null);

        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqualStrings("live", rows.items[0].name);
        const kids = rows.items[0].edges.children orelse return error.MissingChildren;
        try std.testing.expectEqual(@as(usize, 1), kids.len);
        try std.testing.expectEqualStrings("keep", kids[0].label);
    }

    // Count, CountBy, AggregateBy, Sum
    {
        var q = root.w2b_sd_parent.Query();
        defer q.deinit();
        try std.testing.expectEqual(@as(i64, 1), try q.Count());
        try std.testing.expectEqual(@as(f64, 10.0), try q.Sum("amount"));

        var counts = try q.CountBy("bucket");
        defer counts.deinit();
        try std.testing.expectEqual(@as(usize, 1), counts.items.len);
        try std.testing.expectEqual(@as(i64, 1), counts.items[0].count);

        var metrics = try q.AggregateBy("SUM(\"amount\")", "bucket");
        defer @TypeOf(q).freeGroupMetrics(&metrics);
        try std.testing.expectEqual(@as(usize, 1), metrics.items.len);
        try std.testing.expectEqual(@as(i64, 10), metrics.items[0].value.int);
    }

    // joinEdge on Child -> Parent filters on Parent's `del_time` and Child's `child_del_at`
    {
        var q = root.w2b_sd_child.Query();
        defer q.deinit();
        _ = try q.joinEdge("parent", .inner, .{});
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqualStrings("keep", rows.items[0].label);
    }

    // WithTrashed returns both parents
    {
        var q = root.w2b_sd_parent.Query();
        defer q.deinit();
        _ = q.WithTrashed();
        try std.testing.expectEqual(@as(i64, 2), try q.Count());
    }
}

test "Wave2b #7b: AllIn WithEdge keeps loadEdgePath scratch off the row arena" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const index = @import("../core/index.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;
    const S = struct {
        const Owner = struct {
            pub const schema_name = "W2bArenaOwner";
            pub const fields: []const field.Field = &.{
                field.UUID("id"),
                field.String("name"),
            };
            pub const edges: []const edge.Edge = &.{edge.To("posts", Post).Field("owner_id")};
            pub const indexes: []const index.Index = &.{};
        };
        const Post = struct {
            pub const schema_name = "W2bArenaPost";
            pub const fields: []const field.Field = &.{
                field.String("owner_id"),
                field.String("title"),
            };
            pub const edges: []const edge.Edge = &.{edge.To("comments", Comment)};
            pub const indexes: []const index.Index = &.{};
        };
        const Comment = struct {
            pub const schema_name = "W2bArenaComment";
            pub const fields: []const field.Field = &.{field.String("body")};
            pub const edges: []const edge.Edge = &.{edge.From("post", Post).Ref("comments").Unique()};
            pub const indexes: []const index.Index = &.{};
        };
    };

    const g = comptime buildGraph(&.{ S.Owner, S.Post, S.Comment });
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    const owner_id = "11111111-1111-1111-1111-111111111111";
    {
        var b = try root.w2b_arena_owner.Create();
        defer b.deinit();
        _ = try b.setFieldValue("id", owner_id);
        _ = try b.setFieldValue("name", "alice");
        var r = try b.Save();
        root.w2b_arena_owner.deinitRow(&r);
    }
    const post_id = blk: {
        var b = try root.w2b_arena_post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("owner_id", owner_id);
        _ = try b.setFieldValue("title", "hello");
        var r = try b.Save();
        defer root.w2b_arena_post.deinitRow(&r);
        break :blk r.id;
    };
    {
        var b = try root.w2b_arena_comment.Create();
        defer b.deinit();
        _ = try b.setFieldValue("body", "nice");
        _ = try b.setFieldValue("post_id", post_id);
        var r = try b.Save();
        root.w2b_arena_comment.deinitRow(&r);
    }

    // Track `scratch_alloc` separately from `arena`: `loadEdgePath` must route
    // its temporary allocations through `self.allocator` (and free every byte
    // before returning), leaving only retained rows/slices in `arena`.
    const TrackingAllocator = struct {
        backing: std.mem.Allocator,
        alloc_count: usize = 0,
        live_bytes: usize = 0,

        fn asAllocator(self: *@This()) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = allocFn,
                    .resize = resizeFn,
                    .remap = remapFn,
                    .free = freeFn,
                },
            };
        }
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const res = self.backing.rawAlloc(len, alignment, ret_addr) orelse return null;
            self.alloc_count += 1;
            self.live_bytes += len;
            return res;
        }
        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.backing.rawResize(memory, alignment, new_len, ret_addr)) return false;
            self.live_bytes = self.live_bytes - memory.len + new_len;
            return true;
        }
        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const res = self.backing.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
            self.live_bytes = self.live_bytes - memory.len + new_len;
            return res;
        }
        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.live_bytes -= memory.len;
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    var scratch_tracker = TrackingAllocator{ .backing = allocator };
    var scratch_root = client_mod.makeClient(g.types, scratch_tracker.asAllocator(), drv.asDriver());

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const rows = blk: {
        var q = scratch_root.w2b_arena_owner.Query();
        defer q.deinit();
        _ = try q.WithEdge("posts.comments");
        break :blk try q.AllIn(&arena);
    };

    // Every scratch allocation used by `loadEdgePath` (ptrs, sql.Builder,
    // HashMap, temp textual UUID keys, temp lists, recursion list) went through
    // `scratch_tracker` and was freed before `q.deinit()` returned.
    try std.testing.expect(scratch_tracker.alloc_count > 0);
    try std.testing.expectEqual(@as(usize, 0), scratch_tracker.live_bytes);

    // Retained rows and two-level edges remain intact in `arena` until `arena.deinit()`.
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqualStrings("alice", rows[0].name);
    const posts = rows[0].edges.posts orelse return error.MissingPosts;
    try std.testing.expectEqual(@as(usize, 1), posts.len);
    try std.testing.expectEqualStrings("hello", posts[0].title);
    const comments = posts[0].edges.comments orelse return error.MissingComments;
    try std.testing.expectEqual(@as(usize, 1), comments.len);
    try std.testing.expectEqualStrings("nice", comments[0].body);
}

test "QueryBuilder.apply configures options from anonymous and named structs" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SoftDeleteMixin = @import("../core/mixin.zig").SoftDeleteMixin;

    const ApplyUser = Schema("ApplyUser", .{
        .fields = &.{ field.String("name"), field.Int("age") },
        .mixins = &.{SoftDeleteMixin},
        .soft_delete = true,
    });
    const graph = comptime buildGraph(&.{ApplyUser});
    const infos = graph.types;
    const info = comptime fromSchema(ApplyUser);
    const preds = comptime @import("predicate.zig").makePredicates(infos, info);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    const Seed = struct { name: []const u8, age: i64 };
    for (&[_]Seed{
        .{ .name = "alice", .age = 30 },
        .{ .name = "bob", .age = 20 },
        .{ .name = "carol", .age = 40 },
    }) |seed| {
        var b = try root.apply_user.Create();
        defer b.deinit();
        try b.setFields(.{ .name = seed.name, .age = seed.age });
        var row = try b.Save();
        deinitEntity(infos, info, &row, allocator);
    }
    {
        var d = root.apply_user.Delete();
        defer d.deinit();
        _ = try d.Where(.{preds.nameEQ(.{ .string = "bob" })});
        try std.testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    // Anonymous options struct: where + order_by + limit + offset.
    {
        var q = root.apply_user.Query();
        defer q.deinit();
        try q.apply(.{
            .where = .{preds.ageGTE(.{ .int = 20 })},
            .order_by = &.{sql.OrderDesc("age")},
            .limit = 2,
            .offset = 0,
            .with_trashed = false,
        });
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 2), rows.items.len);
        try std.testing.expectEqualStrings("carol", rows.items[0].name);
        try std.testing.expectEqualStrings("alice", rows.items[1].name);
    }

    // `with_trashed` includes the soft-deleted row; offset/limit apply after order.
    {
        var q = root.apply_user.Query();
        defer q.deinit();
        try q.apply(.{
            .where = .{preds.ageGTE(.{ .int = 20 })},
            .order_by = &.{sql.OrderDesc("age")},
            .limit = 2,
            .offset = 1,
            .with_trashed = true,
        });
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 2), rows.items.len);
        try std.testing.expectEqualStrings("alice", rows.items[0].name);
        try std.testing.expectEqualStrings("bob", rows.items[1].name);
    }

    // `where_entql` appends an EntQL predicate; `apply` can be called repeatedly.
    {
        var q = root.apply_user.Query();
        defer q.deinit();
        try q.apply(.{ .where_entql = "age >= 30" });
        try q.apply(.{ .order_by = &.{sql.OrderDesc("age")} });
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 2), rows.items.len);
        try std.testing.expectEqualStrings("carol", rows.items[0].name);
        try std.testing.expectEqualStrings("alice", rows.items[1].name);
    }

    // Named options struct with optional/nullable fields: null/empty fields are
    // skipped and do not clobber an earlier apply; stats/timeout/flags land.
    const NamedOpts = struct {
        where: ?sql.Predicate = null,
        order_by: ?[]const sql.Order = null,
        limit: ?usize = null,
        offset: ?usize = null,
        timeout_ms: ?u32 = null,
        stats: ?*sql_driver.QueryStats = null,
        distinct: bool = false,
        with_trashed: bool = false,
        for_update: bool = false,
        for_share: bool = false,
    };
    {
        var stats: sql_driver.QueryStats = .{};
        var q = root.apply_user.Query();
        defer q.deinit();
        try q.apply(.{ .limit = 2 });
        try q.apply(NamedOpts{
            .order_by = &.{sql.OrderDesc("age")},
            .timeout_ms = 250,
            .stats = &stats,
            .distinct = true,
        });
        try std.testing.expectEqual(@as(?usize, 2), q.limit_val);
        try std.testing.expectEqual(@as(?u32, 250), q.timeout_ms);
        try std.testing.expect(q.distinct);
        try std.testing.expect(!q.for_update and !q.for_share);
        try std.testing.expectEqual(@as(?*sql_driver.QueryStats, &stats), q.execution_context.stats);
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 2), rows.items.len);
        try std.testing.expectEqualStrings("carol", rows.items[0].name);
        try std.testing.expectEqualStrings("alice", rows.items[1].name);
    }
}

test "QueryBuilder.apply supports grouping, having, locks and nullable option fields" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const EntityType = @import("entity.zig").Entity;

    const ApplyOptsUser = Schema("ApplyOptsUser", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });
    const graph = comptime buildGraph(&.{ApplyOptsUser});
    const infos = graph.types;
    const info = comptime fromSchema(ApplyOptsUser);
    const Entity = comptime EntityType(infos, info);
    const Builder = QueryBuilder(infos, info, Entity);

    const Opts = struct {
        group_by: ?[]const []const u8 = null,
        having: ?sql.Predicate = null,
        for_update: bool = false,
        for_share: bool = false,
        for_update_with: ?sql.Selector.LockOpts = null,
    };

    var q = Builder.init(allocator, undefined, null);
    defer q.deinit();
    // Nullable fields left at defaults are skipped.
    try q.apply(Opts{});
    try std.testing.expectEqual(@as(usize, 0), q.group_cols.items.len);
    try std.testing.expect(q.having_pred == null);
    try std.testing.expect(!q.for_update and !q.for_share);

    try q.apply(.{
        .group_by = &.{"age"},
        .having = sql.GT("age", .{ .int = 1 }),
        .for_update = true,
        .for_share = false,
    });
    try std.testing.expectEqual(@as(usize, 1), q.group_cols.items.len);
    try std.testing.expect(q.having_pred != null);
    try std.testing.expect(q.for_update);
    try std.testing.expect(!q.for_share);

    var q2 = Builder.init(allocator, undefined, null);
    defer q2.deinit();
    try q2.apply(.{
        .for_update_with = sql.Selector.LockOpts{ .skip_locked = true, .nowait = true },
    });
    try std.testing.expect(q2.for_update);
    try std.testing.expect(q2.skip_locked);
    try std.testing.expect(q2.nowait);
}

test "QueryBuilder.apply accepts the canonical named QueryOptions bag" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const EntityType = @import("entity.zig").Entity;

    const OptsUser = Schema("CanonicalOptsUser", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });
    const graph = comptime buildGraph(&.{OptsUser});
    const infos = graph.types;
    const info = comptime fromSchema(OptsUser);
    const Entity = comptime EntityType(infos, info);
    const Builder = QueryBuilder(infos, info, Entity);

    var stats: sql_driver.QueryStats = .{};
    var q = Builder.init(allocator, undefined, null);
    defer q.deinit();
    try q.apply(QueryOptions{
        .where = &.{sql.EQ("age", .{ .int = 30 })},
        .order_by = &.{sql.OrderAsc("name")},
        .limit = 5,
        .offset = 10,
        .distinct = true,
        .with_trashed = false,
        .timeout_ms = 123,
        .stats = &stats,
    });
    try std.testing.expectEqual(@as(usize, 1), q.predicates.items.len);
    try std.testing.expectEqual(@as(usize, 1), q.order_terms.items.len);
    try std.testing.expectEqual(@as(?usize, 5), q.limit_val);
    try std.testing.expectEqual(@as(?usize, 10), q.offset_val);
    try std.testing.expect(q.distinct);
    try std.testing.expect(!q.with_trashed);
    try std.testing.expectEqual(@as(?u32, 123), q.timeout_ms);
    try std.testing.expectEqual(@as(?*sql_driver.QueryStats, &stats), q.execution_context.stats);
}
