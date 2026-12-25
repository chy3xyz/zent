//! Ergonomic CRUD sugar over the typed entity accessors.
//!
//! These helpers exist so consumers can write terse, correct persistence
//! code without hand-rolling the Query/Create/Update/Delete lifecycle every
//! time. They are schema-agnostic: they derive everything from the accessor's
//! type (`client.order` / `client.user` / ...) and the `values` / `predicates`
//! structs passed in.
//!
//! Examples:
//! ```zig
//! // one row by id (returns !?Order)
//! var e = try zent.crud_helpers.first(client.order, .{ client.order.predicates.order_idEQ(.{ .int = id }) });
//! if (e) |*ent| { defer zent.codegen.deinitEntity(infos, ORDER_INFO, ent, alloc); ... }
//!
//! // insert from a field-value struct
//! var created = try zent.crud_helpers.create(client.coupon, .{ .name = n, .status = 20 });
//!
//! // partial update (rows matched)
//! const n = try zent.crud_helpers.update(client.coupon, .{ .status = 20 }, .{ preds.coupon_idEQ(...) });
//!
//! // delete / soft-delete (rows affected)
//! const m = try zent.crud_helpers.delete(client.coupon, .{ preds.coupon_idEQ(...) });
//! ```
//!
//! Memory contract: `first` returns an owned entity (free with
//! `zent.codegen.deinitEntity(infos, info, &e, alloc)`); `create` returns an
//! owned entity (free the same way); `update`/`delete` return rows affected.

const std = @import("std");
const graph_mod = @import("../codegen/graph.zig");
const client_mod = @import("../codegen/client.zig");
const sql_driver = @import("../sql/driver.zig");
const sql_builder = @import("../sql/builder.zig");
const Value = sql_builder.Value;
const deinitEntity = @import("../codegen/entity.zig").deinitEntity;
const deinitEntityList = @import("../codegen/entity.zig").deinitEntityList;
const zent_log = @import("../base/log.zig");

/// Resolve the `QueryError!?Entity` result type of an entity accessor's
/// `Query()` builder via its `First()` method signature.
fn FirstResult(comptime Accessor: type) type {
    const QB = @TypeOf(@as(Accessor, undefined).Query());
    return @TypeOf(@as(*QB, undefined).First());
}

/// Resolve the `QueryError![]Entity` result type of an entity accessor's
/// `All()` builder.
fn AllResult(comptime Accessor: type) type {
    const QB = @TypeOf(@as(Accessor, undefined).Query());
    return @TypeOf(@as(*QB, undefined).All());
}

/// One-row query on an entity accessor: adds `predicates`, runs `First()`,
/// and hands back the owned entity or `null`. The query lifecycle is handled
/// here; the caller frees the entity with `deinitEntity` and maps it (capture
/// with `|*entity|` to avoid a copy).
pub fn first(accessor: anytype, predicates: anytype) FirstResult(@TypeOf(accessor)) {
    var q = accessor.Query();
    defer q.deinit();
    _ = try q.Where(predicates);
    return try q.First();
}

/// List query on an entity accessor: adds `predicates`, runs `All()`, hands
/// back the owned row list. The query lifecycle is handled here; the caller
/// frees with `deinitRows(infos, info, rows, alloc)`.
pub fn all(accessor: anytype, predicates: anytype) AllResult(@TypeOf(accessor)) {
    var q = accessor.Query();
    defer q.deinit();
    _ = try q.Where(predicates);
    return try q.All();
}

/// Row-count query on an entity accessor: adds `predicates`, runs `Count()`.
pub fn count(accessor: anytype, predicates: anytype) CountResult(@TypeOf(accessor)) {
    var q = accessor.Query();
    defer q.deinit();
    _ = try q.Where(predicates);
    return try q.Count();
}

/// Resolve the `QueryError!i64` result type of an entity accessor's `Count()`.
fn CountResult(comptime Accessor: type) type {
    const QB = @TypeOf(@as(Accessor, undefined).Query());
    return @TypeOf(@as(*QB, undefined).Count());
}

/// Resolve the `SaveError!Entity` result type of an entity accessor's
/// `Create()` builder.
fn CreateResult(comptime Accessor: type) type {
    const CB = @typeInfo(@TypeOf(@as(Accessor, undefined).Create())).error_union.payload;
    return @TypeOf(@as(*CB, undefined).Save());
}

/// Create an entity from a struct of field values (`values`), e.g.
/// `create(client.bargain_task_help, .{ .task_id = t, .user_id = u })`.
/// Runs Create + setFieldValue for each field + Save. Returns the owned
/// entity — free it with `deinitEntity`.
pub fn create(accessor: anytype, values: anytype) CreateResult(@TypeOf(accessor)) {
    var cb = try accessor.Create();
    defer cb.deinit();
    inline for (@typeInfo(@TypeOf(values)).@"struct".field_names) |name| {
        _ = try cb.setFieldValue(name, @field(values, name));
    }
    return try cb.Save();
}

/// Update rows matching `predicates` from a struct of field values.
/// Returns the number of rows the update **matched**. Example:
/// `update(client.coupon, .{ .status = 20 }, .{ preds.coupon_idEQ(...) })`.
///
/// The count means "matched", not "changed", on every dialect: MySQL reports
/// *changed* rows (CLIENT_FOUND_ROWS is off), so an update that writes the
/// values back unchanged would read as 0 while SQLite and PostgreSQL report
/// the matched row. The zero path re-checks with a count query and reports
/// the rows the predicate actually matches — the same shape
/// `updateWithVersion` uses for its optimistic-lock zero. The common path is
/// still the single UPDATE statement.
pub fn update(accessor: anytype, values: anytype, predicates: anytype) !usize {
    var upd = accessor.Update();
    defer upd.deinit();
    inline for (@typeInfo(@TypeOf(values)).@"struct".field_names) |name| {
        _ = try upd.setFieldValue(name, @field(values, name));
    }
    _ = try upd.Where(predicates);
    const affected = try upd.Save();
    if (affected == 0 and accessor.driver.dialect().kind() == .mysql) {
        // Distinguish "predicate matched nothing" from "matched but nothing
        // changed", which only MySQL's changed-rows count cannot tell apart.
        const matched = try count(accessor, predicates);
        return @intCast(matched);
    }
    return affected;
}

/// Owned row slice returned by raw-driver query helpers. Caller frees with
/// `deinit()` — frees every `[]const u8` / `?[]const u8` field on each item
/// (comptime reflection), then the slice itself.
pub fn Rows(comptime T: type) type {
    return struct {
        const Self = @This();
        items: []T,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *Self) void {
            freeStrings(T, self.items, self.allocator);
            self.allocator.free(self.items);
        }
    };
}

fn freeStrings(comptime T: type, items: []T, allocator: std.mem.Allocator) void {
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, ft| {
        if (ft == []const u8) {
            for (items) |*it| allocator.free(@field(it, name));
        } else if (ft == ?[]const u8) {
            for (items) |*it| if (@field(it, name)) |s| allocator.free(s);
        }
    }
}

/// Free owned `[]const u8` / `?[]const u8` fields on a single DTO.
/// Drop-in replacement for `sqlx.freeScanned` in zent-only apps.
pub fn freeOwnedStrings(allocator: std.mem.Allocator, comptime T: type, val: T) void {
    const info = @typeInfo(T);
    if (info != .@"struct") return;
    inline for (info.@"struct".field_names, info.@"struct".field_types) |name, ft| {
        if (ft == []const u8) {
            allocator.free(@field(val, name));
        } else if (ft == ?[]const u8) {
            if (@field(val, name)) |s| allocator.free(s);
        }
    }
}

/// Run a raw driver query and collect the rows into an owned `Rows(T)` slice.
/// A driver step failure during the scan is **reported, not folded into the
/// result**: the call returns the driver's error instead of a short page (see
/// `sql.driver.Rows.nextError`).
/// `mapRow(allocator, row)` returns one `T` per result row and **must** return
/// an error union (`!T`) — the result is `try`-ed, so a plain `T` is a compile
/// error. (The doc used to say "MAY", which never matched the code.) Contract: every string field of the returned `T` must
/// be allocated with the passed `allocator` (dupe borrowed row text) so
/// `Rows(T).deinit()` can free it exactly once. Example:
/// ```zig
/// const r = try zent.crud_helpers.queryRows(ProductRow, driver, sql, args, alloc,
///     struct { fn f(a: std.mem.Allocator, row: sql_driver.Row) !ProductRow {
///         return .{ .id = row.getInt(0) orelse 0, .name = try a.dupe(u8, row.getText(1) orelse "") };
///     } }.f);
/// defer r.deinit();
/// ```
///
/// **This helper applies no scope.** `sql` is executed as written: no
/// soft-delete filter, no privacy policy, no interceptor. It cannot apply one
/// on your behalf either — a statement may join several tables, and only the
/// caller knows which of them the rows are about. Build the scope yourself and
/// splice it in, so a raw query cannot quietly read another tenant's rows:
///
/// ```zig
/// var scope = try zent.scope.forClient(infos, "product", &client.product, .{ .alias = "p" });
/// defer scope.deinit();
/// const stmt = try zent.scope.withClause(scope, alloc, "SELECT p.id, p.name FROM product p", false);
/// defer alloc.free(stmt);
/// const r = try zent.crud_helpers.queryRows(ProductRow, driver, stmt, scope.args, alloc, map);
/// ```
///
/// `zent.scope` also covers `driver.query` calls made directly; see
/// `BEST_PRACTICES.md` §5 for the list of raw paths and what each one needs.
pub fn queryRows(
    comptime T: type,
    driver: anytype,
    sql: []const u8,
    args: []const Value,
    allocator: std.mem.Allocator,
    comptime mapRow: anytype,
) !Rows(T) {
    var rows = try driver.query(sql, args);
    defer rows.deinit();
    var list = std.array_list.Managed(T).init(allocator);
    errdefer {
        // Free owned strings of any rows appended before the failure, then the
        // backing buffer — Managed.deinit alone would leak the duped strings.
        freeStrings(T, list.items, allocator);
        list.deinit();
    }
    while (rows.next()) |row| {
        const mapped = try mapRow(allocator, row);
        // `mapped` owns strings the list does not know about yet; if the append
        // fails it never reaches `list.items`, so the errdefer above cannot see
        // it. Release this one row with the same allocator that built it.
        errdefer freeOwnedStrings(allocator, T, mapped);
        try list.append(mapped);
    }
    // `next()` answers null for a step failure exactly as it does for the end
    // of the result set, so without this check a query that broke halfway came
    // back as a shorter (or empty) page and the caller had no way to tell. Ask
    // the driver which of the two it was, before the rows are handed over as
    // "everything the statement returned".
    if (rows.nextError()) |err| return err;
    // toOwnedSlice detaches the backing; errdefer is skipped on success, so the
    // caller owns every string + the slice via Rows(T).deinit().
    return .{ .items = try list.toOwnedSlice(), .allocator = allocator };
}

/// `queryRows` into the caller's arena. The row slice and everything
/// `mapRow` hands back belong to `arena`: `mapRow` receives
/// `arena.allocator()` as its allocator, so a `try a.dupe(u8, row.getText(n))`
/// inside it lands in the arena like every other row value.
///
/// There is nothing to free — `arena.deinit()` is the release. In particular
/// do **not** call `freeOwnedStrings` on the result, and do not hand it to a
/// `deinitXxx` written for `Rows(T)`: both would free the arena's memory a
/// second time.
///
/// Scope and error contract are those of `queryRows` — see its doc comment
/// for why a raw statement needs `zent.scope` spliced in by the caller.
/// ```zig
/// const r = try zent.crud_helpers.queryRowsIn(ProductRow, driver, stmt, args, &arena,
///     struct { fn f(a: std.mem.Allocator, row: sql_driver.Row) !ProductRow {
///         return .{ .id = row.getInt(0) orelse 0, .name = try a.dupe(u8, row.getText(1) orelse "") };
///     } }.f);
/// // r is []ProductRow owned by `arena`; nothing to free.
/// ```
pub fn queryRowsIn(
    comptime T: type,
    driver: anytype,
    sql: []const u8,
    args: []const Value,
    arena: *std.heap.ArenaAllocator,
    comptime mapRow: anytype,
) ![]T {
    const allocator = arena.allocator();
    var rows = try driver.query(sql, args);
    defer rows.deinit();
    var list = std.array_list.Managed(T).init(allocator);
    while (rows.next()) |row| {
        try list.append(try mapRow(allocator, row));
    }
    // A step failure ends the scan through `nextError`, not through a row, so
    // it has to be read from there or the caller sees a short page (see
    // `queryRows`).
    if (rows.nextError()) |err| return err;
    return try list.toOwnedSlice();
}

/// Delete (or soft-delete) rows matching `predicates`. Returns rows affected.
pub fn delete(accessor: anytype, predicates: anytype) !usize {
    var del = accessor.Delete();
    defer del.deinit();
    _ = try del.Where(predicates);
    return try del.Exec();
}

/// Check if any row matches the specified `predicates`.
/// Returns `true` if at least 1 record exists, `false` otherwise.
pub fn exists(accessor: anytype, predicates: anytype) !bool {
    return (try count(accessor, predicates)) > 0;
}

/// Finds the first matching entity. If none matches, creates and returns a new entity with `create_values`.
/// Returns owned Entity — free with `deinitEntity`.
pub fn findOrStore(accessor: anytype, create_values: anytype, predicates: anytype) !@typeInfo(CreateResult(@TypeOf(accessor))).error_union.payload {
    const existing = try first(accessor, predicates);
    if (existing) |e| {
        return e;
    }
    return try create(accessor, create_values);
}

/// Pagination result struct containing total row count, page details, and row items.
pub fn PageResult(comptime Accessor: type) type {
    const ItemsList = @typeInfo(AllResult(Accessor)).error_union.payload;
    return struct {
        const Self = @This();
        items: ItemsList,
        total: i64,
        page: usize,
        page_size: usize,
        total_pages: usize,

        pub fn deinit(self: *Self, comptime infos: []const graph_mod.TypeInfo, comptime info: graph_mod.TypeInfo, allocator: std.mem.Allocator) void {
            deinitRows(infos, info, &self.items, allocator);
        }
    };
}

/// Paginated list query on an entity accessor:
/// Queries total count and limit/offset slice of items for the requested page.
pub fn paginated(
    accessor: anytype,
    predicates: anytype,
    page: usize,
    page_size: usize,
) !PageResult(@TypeOf(accessor)) {
    const total_rows = try count(accessor, predicates);
    const safe_page = if (page == 0) 1 else page;
    const safe_size = if (page_size == 0) 10 else page_size;
    const max_sql_int: usize = @intCast(std.math.maxInt(i64));
    const clamped_size = @min(safe_size, max_sql_int);
    const offset = @min(std.math.mul(usize, safe_page - 1, safe_size) catch max_sql_int, max_sql_int);

    var q = accessor.Query();
    defer q.deinit();
    _ = try q.Where(predicates);
    _ = q.Limit(clamped_size);
    _ = q.Offset(offset);

    const items = try q.All();
    const total_u: usize = if (total_rows <= 0) 0 else @intCast(total_rows);
    const total_pages: usize = if (total_u == 0) 0 else (total_u - 1) / safe_size + 1;

    return .{
        .items = items,
        .total = total_rows,
        .page = safe_page,
        .page_size = safe_size,
        .total_pages = total_pages,
    };
}

/// Options for sorting paginated or list queries.
pub const SortOptions = struct {
    sort_col: ?[]const u8 = null,
    desc: bool = false,
};

/// Check if `field_name` is a valid field defined on entity schema `info`.
pub fn isValidField(comptime info: graph_mod.TypeInfo, field_name: []const u8) bool {
    inline for (info.fields) |f| {
        if (std.mem.eql(u8, f.name, field_name)) return true;
    }
    return false;
}

fn parseSortOptions(opts: anytype) !SortOptions {
    const T = @TypeOf(opts);
    if (T == SortOptions) return opts;
    if (T == []const u8 or T == [:0]const u8 or T == []u8 or T == [:0]u8) {
        return .{ .sort_col = opts, .desc = false };
    }
    if (@typeInfo(T) == .pointer) {
        const ptr = @typeInfo(T).pointer;
        if (ptr.size == .one and @typeInfo(ptr.child) == .array and @typeInfo(ptr.child).array.child == u8) {
            return .{ .sort_col = opts[0..], .desc = false };
        }
    }
    if (@typeInfo(T) == .null) return .{};
    if (@typeInfo(T) == .@"struct") {
        var res = SortOptions{};
        if (@hasField(T, "sort_col")) {
            // Was written `if (@typeInfo(@TypeOf(val)) == .optional) A else A`; both
            // arms were the same assignment — a bare value coerces into the optional
            // field just as an optional one does — see OPEN_ITEMS.
            res.sort_col = @field(opts, "sort_col");
        }
        if (@hasField(T, "desc")) {
            res.desc = @field(opts, "desc");
        }
        return res;
    }
    return error.InvalidSortOptions;
}

/// Paginated list query on an entity accessor with sorting options.
/// Validates `options.sort_col` against entity schema fields to prevent SQL injection.
pub fn paginatedWithOptions(
    accessor: anytype,
    predicates: anytype,
    options: anytype,
    page: usize,
    page_size: usize,
) !PageResult(@TypeOf(accessor)) {
    const opts = try parseSortOptions(options);
    const total_rows = try count(accessor, predicates);
    const safe_page = if (page == 0) 1 else page;
    const safe_size = if (page_size == 0) 10 else page_size;
    const max_sql_int: usize = @intCast(std.math.maxInt(i64));
    const clamped_size = @min(safe_size, max_sql_int);
    const offset = @min(std.math.mul(usize, safe_page - 1, safe_size) catch max_sql_int, max_sql_int);

    var q = accessor.Query();
    defer q.deinit();
    _ = try q.Where(predicates);

    if (opts.sort_col) |col| {
        if (!isValidField(@TypeOf(accessor).entity_info, col)) {
            return error.InvalidSortColumn;
        }
        if (opts.desc) {
            _ = try q.OrderBy(&.{sql_builder.OrderDesc(col)});
        } else {
            _ = try q.OrderBy(&.{sql_builder.OrderAsc(col)});
        }
    }

    _ = q.Limit(clamped_size);
    _ = q.Offset(offset);

    const items = try q.All();
    const total_u: usize = if (total_rows <= 0) 0 else @intCast(total_rows);
    const total_pages: usize = if (total_u == 0) 0 else (total_u - 1) / safe_size + 1;

    return .{
        .items = items,
        .total = total_rows,
        .page = safe_page,
        .page_size = safe_size,
        .total_pages = total_pages,
    };
}

fn LatestResult(comptime Accessor: type) type {
    const FR = FirstResult(Accessor);
    return (error{InvalidSortColumn} || @typeInfo(FR).error_union.error_set)!@typeInfo(FR).error_union.payload;
}

/// Query the single latest entity matching `predicates` ordered by `sort_col` DESC.
/// Whitelist-checks `sort_col` against entity schema fields.
/// Returns owned entity or `null` — caller frees non-null result with `deinitEntity`.
pub fn latest(
    accessor: anytype,
    predicates: anytype,
    sort_col: []const u8,
) LatestResult(@TypeOf(accessor)) {
    if (!isValidField(@TypeOf(accessor).entity_info, sort_col)) {
        return error.InvalidSortColumn;
    }
    var q = accessor.Query();
    defer q.deinit();
    _ = try q.Where(predicates);
    _ = try q.OrderBy(&.{sql_builder.OrderDesc(sort_col)});
    return try q.First();
}

fn getInfos(comptime T: type) []const graph_mod.TypeInfo {
    if (@hasDecl(T, "entity_infos")) return T.entity_infos;
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |_, FieldT| {
        if (@typeInfo(FieldT) != .@"struct") continue;
        if (@hasDecl(FieldT, "entity_infos")) {
            return FieldT.entity_infos;
        }
    }
    @compileError("Cannot resolve entity_infos from type " ++ @typeName(T));
}

fn RootClientType(comptime T: type) type {
    if (@typeInfo(T) == .pointer) {
        const Child = @typeInfo(T).pointer.child;
        return RootClientType(Child);
    }
    if (@hasField(T, "client")) {
        return @FieldType(T, "client");
    }
    if (!@hasDecl(T, "entity_info") and @hasField(T, "driver") and @hasField(T, "allocator")) {
        return T;
    }
    if (@hasDecl(T, "entity_info")) {
        return client_mod.Client(T.entity_infos);
    }
    @compileError("Cannot resolve Root Client from type " ++ @typeName(T));
}

fn getRootClient(client_or_accessor: anytype) RootClientType(@TypeOf(client_or_accessor)) {
    const T = @TypeOf(client_or_accessor);
    if (@typeInfo(T) == .pointer) {
        return getRootClient(client_or_accessor.*);
    }
    if (@hasField(T, "client")) {
        return client_or_accessor.client;
    }
    if (!@hasDecl(T, "entity_info") and @hasField(T, "driver") and @hasField(T, "allocator")) {
        return client_or_accessor;
    }
    if (@hasDecl(T, "entity_info") and @hasField(T, "driver") and @hasField(T, "allocator")) {
        const infos = comptime getInfos(T);
        var root = client_mod.makeClient(infos, client_or_accessor.allocator, client_or_accessor.driver);
        // Preserve runtime security & observability state carried by the
        // accessor (`interceptors`, `privacy_ctx`, `logger`, `hooks`): dropping
        // them here would silently bypass tenant scoping / privacy policies
        // inside `withTx(client.<entity>, ...)`. `owns_interceptors` stays
        // false because the chain is borrowed from the caller's root client.
        root.logger = client_or_accessor.logger;
        root.interceptors = client_or_accessor.interceptors;
        root.owns_interceptors = false;
        inline for (infos) |info| {
            const fname = comptime graph_mod.toSnakeCase(info.name);
            @field(root, fname).logger = client_or_accessor.logger;
            @field(root, fname).privacy_ctx = client_or_accessor.privacy_ctx;
            @field(root, fname).interceptors = client_or_accessor.interceptors;
            if (comptime std.mem.eql(u8, info.name, T.entity_info.name)) {
                @field(root, fname).hooks = client_or_accessor.hooks;
            }
        }
        return root;
    }
    @compileError("Cannot resolve Root Client from type " ++ @typeName(T));
}

fn execTxCallback(tx_fn: anytype, tx_ptr: anytype) !void {
    const F = @TypeOf(tx_fn);
    const info = @typeInfo(F);
    if (info == .@"fn" or (info == .pointer and @typeInfo(info.pointer.child) == .@"fn")) {
        return try tx_fn(tx_ptr);
    } else if (info == .@"struct" and @hasDecl(F, "exec")) {
        return try tx_fn.exec(tx_ptr);
    } else if (info == .@"struct" and @hasDecl(F, "run")) {
        return try tx_fn.run(tx_ptr);
    } else {
        @compileError("Unsupported callback type for withTx: " ++ @typeName(F));
    }
}

/// Execute a transaction callback within an automatically managed transaction lifecycle.
/// Resolves root client/driver from `client_or_accessor`.
/// Automatically commits on success and rolls back on error. `tx.deinit()` is always called.
///
/// The callback's error is the one returned. A *failing* rollback is logged
/// (`warn`) rather than folded away: it cannot replace the callback's error, but
/// it does mean the transaction may still be open on the connection, and a
/// caller that reads `withTx`'s error as "everything was rolled back" would
/// otherwise never learn that.
pub fn withTx(
    client_or_accessor: anytype,
    tx_fn: anytype,
) anyerror!void {
    const infos = comptime getInfos(RootClientType(@TypeOf(client_or_accessor)));
    const root_client = getRootClient(client_or_accessor);

    var tx = try client_mod.beginTx(infos, root_client);
    defer tx.deinit();

    execTxCallback(tx_fn, &tx) catch |err| {
        tx.rollback() catch |rb_err| {
            zent_log.warn(
                "crud_helpers.withTx: rollback failed after the callback returned '{s}' ({s}); the transaction may still be open on the connection",
                .{ @errorName(err), @errorName(rb_err) },
            );
        };
        return err;
    };
    try tx.commit();
}

/// Format `<quoted_col> + ?` for `increment` / `updateWithVersion` so SQL
/// reserved-word column names (`order`, `group`, `check`, ...) stay valid on
/// every dialect.
fn quotedAddExprAlloc(allocator: std.mem.Allocator, dialect: @import("../base/dialect.zig").Dialect, col: []const u8) ![]u8 {
    var qbuf: [256]u8 = undefined;
    if (dialect.quoteIdent(&qbuf, col)) |quoted| {
        return try allocator.print("{s} + ?", .{quoted});
    } else |err| switch (err) {
        error.NoSpaceLeft => {
            const quote: u8 = if (dialect.kind() == .mysql) '`' else '"';
            var out = std.array_list.Managed(u8).init(allocator);
            errdefer out.deinit();
            try out.append(quote);
            for (col) |ch| {
                try out.append(ch);
                if (ch == quote) try out.append(ch);
            }
            try out.append(quote);
            try out.appendSlice(" + ?");
            return out.toOwnedSlice();
        },
    }
}

/// Atomically increment (or decrement if delta < 0) a numeric field for rows matching `predicates`.
/// Returns rows affected.
/// Increment `field_name` by `delta` on rows matching `predicates`.
/// Returns the number of rows the update **matched**, with the same meaning as
/// `update`: a `delta` of `0` still matches the row it targets, and MySQL's
/// *changed*-rows count would report it as `0` — indistinguishable from "the
/// predicate matched nothing". The zero path therefore re-checks with the same
/// count query `update` uses.
pub fn increment(
    accessor: anytype,
    comptime field_name: []const u8,
    delta: i64,
    predicates: anytype,
) !usize {
    var upd = accessor.Update();
    defer upd.deinit();
    const col = comptime graph_mod.columnName(@TypeOf(accessor).entity_info, field_name);
    const expr = try quotedAddExprAlloc(accessor.allocator, accessor.driver.dialect(), col);
    defer accessor.allocator.free(expr);
    _ = try upd.setExprArgs(field_name, expr, &.{.{ .int = delta }});
    _ = try upd.Where(predicates);
    const affected = try upd.Save();
    if (affected == 0 and accessor.driver.dialect().kind() == .mysql) {
        // `SET col = col + 0` changes nothing, so MySQL counts 0 while SQLite
        // and PostgreSQL count the matched row. Report what `update` reports.
        const matched = try count(accessor, predicates);
        return @intCast(matched);
    }
    return affected;
}

fn ScopedAllResult(comptime Accessor: type) type {
    const AR = AllResult(Accessor);
    return (error{ InvalidTenantColumn, EmptyInValues } || @typeInfo(AR).error_union.error_set)!@typeInfo(AR).error_union.payload;
}

fn ScopedFirstResult(comptime Accessor: type) type {
    const FR = FirstResult(Accessor);
    return (error{ InvalidTenantColumn, EmptyInValues } || @typeInfo(FR).error_union.error_set)!@typeInfo(FR).error_union.payload;
}

/// Query all entities matching `predicates` scoped to a tenant ID on `tenant_col`.
/// Validates `tenant_col` against entity schema fields.
pub fn scopedBy(
    accessor: anytype,
    comptime tenant_col: []const u8,
    tenant_id: i64,
    predicates: anytype,
) ScopedAllResult(@TypeOf(accessor)) {
    if (!isValidField(@TypeOf(accessor).entity_info, tenant_col)) {
        return error.InvalidTenantColumn;
    }
    var q = accessor.Query();
    defer q.deinit();
    _ = try q.Where(predicates);

    const val_buf = try q.allocator.alloc(Value, 1);
    defer q.allocator.free(val_buf);
    val_buf[0] = .{ .int = tenant_id };
    _ = try q.WhereIn(tenant_col, val_buf);

    return try q.All();
}

/// Query all entities matching `predicates` scoped to `tenant_id` on default column "tenant_id".
pub fn scoped(
    accessor: anytype,
    tenant_id: i64,
    predicates: anytype,
) ScopedAllResult(@TypeOf(accessor)) {
    return scopedBy(accessor, "tenant_id", tenant_id, predicates);
}

/// Query the first entity matching `predicates` scoped to a tenant ID on `tenant_col`.
pub fn scopedFirstBy(
    accessor: anytype,
    comptime tenant_col: []const u8,
    tenant_id: i64,
    predicates: anytype,
) ScopedFirstResult(@TypeOf(accessor)) {
    if (!isValidField(@TypeOf(accessor).entity_info, tenant_col)) {
        return error.InvalidTenantColumn;
    }
    var q = accessor.Query();
    defer q.deinit();
    _ = try q.Where(predicates);

    const val_buf = try q.allocator.alloc(Value, 1);
    defer q.allocator.free(val_buf);
    val_buf[0] = .{ .int = tenant_id };
    _ = try q.WhereIn(tenant_col, val_buf);

    return try q.First();
}

/// Query the first entity matching `predicates` scoped to `tenant_id` on default column "tenant_id".
pub fn scopedFirst(
    accessor: anytype,
    tenant_id: i64,
    predicates: anytype,
) ScopedFirstResult(@TypeOf(accessor)) {
    return scopedFirstBy(accessor, "tenant_id", tenant_id, predicates);
}

/// Options for cursor-based keyset pagination.
pub const CursorOptions = struct {
    cursor_col: ?[]const u8 = null,
    after: ?i64 = null,
    before: ?i64 = null,
    desc: bool = false,
};

/// Result of a cursor-based pagination query containing row items, next_cursor, and has_more flag.
pub fn CursorResult(comptime Accessor: type) type {
    const ItemsList = @typeInfo(AllResult(Accessor)).error_union.payload;
    return struct {
        const Self = @This();
        items: ItemsList,
        next_cursor: ?i64,
        has_more: bool,

        pub fn deinit(self: *Self, comptime infos: []const graph_mod.TypeInfo, comptime info: graph_mod.TypeInfo, allocator: std.mem.Allocator) void {
            deinitRows(infos, info, &self.items, allocator);
        }
    };
}

fn CursorPageResult(comptime Accessor: type) type {
    const CR = CursorResult(Accessor);
    // `NullableCursorColumn` is separate from `InvalidCursorColumn` on purpose:
    // the column is a real, integer one, it just cannot carry a NULL cursor.
    return (error{ InvalidCursorColumn, NullableCursorColumn } || @typeInfo(AllResult(Accessor)).error_union.error_set)!CR;
}

fn parseCursorOptions(opts: anytype) !CursorOptions {
    const T = @TypeOf(opts);
    if (T == CursorOptions) return opts;
    if (@typeInfo(T) == .null) return .{};
    if (@typeInfo(T) == .@"struct") {
        var res = CursorOptions{};
        if (@hasField(T, "cursor_col")) {
            res.cursor_col = @field(opts, "cursor_col");
        }
        if (@hasField(T, "after")) {
            // Was written `if (@typeInfo(@TypeOf(val)) == .optional) A else A`; both
            // arms were the same assignment (a bare i64 coerces into `?i64`) —
            // see OPEN_ITEMS.
            res.after = @field(opts, "after");
        }
        if (@hasField(T, "before")) {
            // Same dead branch `after` carried: both arms assigned the same
            // expression — see OPEN_ITEMS.
            res.before = @field(opts, "before");
        }
        if (@hasField(T, "desc")) {
            res.desc = @field(opts, "desc");
        }
        return res;
    }
    return error.InvalidCursorOptions;
}

fn getEntityCursorVal(comptime Entity: type, entity: *const Entity, col_name: []const u8) ?i64 {
    inline for (@typeInfo(Entity).@"struct".field_names, @typeInfo(Entity).@"struct".field_types) |fname, FType| {
        if (std.mem.eql(u8, fname, col_name)) {
            const val = @field(entity, fname);
            if (@typeInfo(FType) == .int) {
                return std.math.cast(i64, val);
            } else if (@typeInfo(FType) == .optional) {
                const Child = @typeInfo(FType).optional.child;
                if (@typeInfo(Child) == .int) {
                    if (val) |v| return std.math.cast(i64, v);
                }
                return null;
            }
        }
    }
    return null;
}

/// True when `field_name` is an entity field whose Zig type is a **plain**
/// integer. An optional integer is deliberately excluded: SQL `NULL` has no
/// representable cursor value, so the last page item would fold to
/// `next_cursor = null` while `has_more` stayed true and a caller looping on
/// `has_more` would re-query with no cursor and receive the first page again.
/// `cursorPage` refuses that shape by name (`NullableCursorColumn`) rather than
/// emit a cursor that re-reads page 1.
///
/// A non-integer cursor column is excluded too: the cursor binds as `Value.int`
/// and compares with `<`/`>`, so `after=3` against a text column would filter
/// nothing and return the whole table with `has_more`/`next_cursor`
/// contradicting each other (`InvalidCursorColumn`).
fn isIntegerCursorField(comptime Entity: type, field_name: []const u8) bool {
    inline for (@typeInfo(Entity).@"struct".field_names, @typeInfo(Entity).@"struct".field_types) |fname, FType| {
        if (std.mem.eql(u8, fname, field_name)) {
            return @typeInfo(FType) == .int;
        }
    }
    return false;
}

/// True when `field_name` is an entity field of optional integer type — the one
/// rejected cursor shape a caller can act on, so `cursorPage` answers
/// `error.NullableCursorColumn` for it instead of the generic
/// `error.InvalidCursorColumn`.
fn isNullableIntegerCursorField(comptime Entity: type, field_name: []const u8) bool {
    inline for (@typeInfo(Entity).@"struct".field_names, @typeInfo(Entity).@"struct".field_types) |fname, FType| {
        if (std.mem.eql(u8, fname, field_name)) {
            if (@typeInfo(FType) != .optional) return false;
            return @typeInfo(@typeInfo(FType).optional.child) == .int;
        }
    }
    return false;
}

/// Keyset cursor-based pagination helper.
/// Performs fast cursor pagination without OFFSET overhead.
/// Whitelist-checks `options.cursor_col` against entity schema fields and
/// requires it to be a **plain** integer field — the cursor binds as an integer
/// and is read back from the last row, so anything else would fail open (see
/// `isIntegerCursorField`). A nullable integer column is refused with
/// `error.NullableCursorColumn` before any query runs, because a NULL there
/// would silently restart the caller at page 1 (see `isNullableIntegerCursorField`).
pub fn cursorPage(
    accessor: anytype,
    predicates: anytype,
    options: anytype,
    limit: usize,
) CursorPageResult(@TypeOf(accessor)) {
    const opts = try parseCursorOptions(options);
    const Entity = @TypeOf(accessor).EntityType;
    const col = opts.cursor_col orelse @TypeOf(accessor).meta.FieldID;
    // Checked before the integer/field check so a nullable column reports its
    // own name rather than collapsing into the generic one.
    if (isNullableIntegerCursorField(Entity, col)) {
        return error.NullableCursorColumn;
    }
    if (!isValidField(@TypeOf(accessor).entity_info, col) or
        !isIntegerCursorField(Entity, col))
    {
        return error.InvalidCursorColumn;
    }

    const max_cursor_limit: usize = @intCast(std.math.maxInt(i64) - 1);
    const safe_limit = @min(if (limit == 0) 10 else limit, max_cursor_limit);
    var q = accessor.Query();
    defer q.deinit();
    _ = try q.Where(predicates);

    const cursor_sql = graph_mod.columnName(@TypeOf(accessor).entity_info, col);
    if (opts.after) |after_val| {
        const p = if (opts.desc)
            sql_builder.LT(cursor_sql, .{ .int = after_val })
        else
            sql_builder.GT(cursor_sql, .{ .int = after_val });
        _ = try q.Where(.{p});
    }

    if (opts.before) |before_val| {
        const p = if (opts.desc)
            sql_builder.GT(cursor_sql, .{ .int = before_val })
        else
            sql_builder.LT(cursor_sql, .{ .int = before_val });
        _ = try q.Where(.{p});
    }

    if (opts.desc) {
        _ = try q.OrderBy(&.{sql_builder.OrderDesc(col)});
    } else {
        _ = try q.OrderBy(&.{sql_builder.OrderAsc(col)});
    }

    _ = q.Limit(safe_limit + 1);

    var items = try q.All();
    var has_more = false;
    var next_cursor: ?i64 = null;

    if (items.items.len > safe_limit) {
        has_more = true;
        const pop_idx = safe_limit;
        const last_entity = &items.items[pop_idx];
        deinitEntity(@TypeOf(accessor).entity_infos, @TypeOf(accessor).entity_info, last_entity, accessor.allocator);
        items.items.len = safe_limit;
    }

    if (items.items.len > 0) {
        next_cursor = getEntityCursorVal(Entity, &items.items[items.items.len - 1], col);
    }

    return .{
        .items = items,
        .next_cursor = next_cursor,
        .has_more = has_more,
    };
}

/// Batch create entities from a slice of struct values (`items`).
/// Returns an owned Managed list of created Entities. Caller frees with `deinitRows`.
pub fn batchCreate(
    accessor: anytype,
    allocator: std.mem.Allocator,
    items: anytype,
) !@typeInfo(AllResult(@TypeOf(accessor))).error_union.payload {
    const Entity = @typeInfo(CreateResult(@TypeOf(accessor))).error_union.payload;
    // The accessor's client allocator owns created entities' strings; the list
    // backing uses the passed allocator. Free both on any mid-loop failure.
    const client_alloc = accessor.allocator;
    const client_infos = @TypeOf(accessor).entity_infos;
    const client_info = @TypeOf(accessor).entity_info;
    var list = std.array_list.Managed(Entity).init(allocator);
    errdefer {
        for (list.items) |*e| deinitEntity(client_infos, client_info, e, client_alloc);
        list.deinit();
    }

    for (items) |item| {
        var entity = try create(accessor, item);
        // `entity`'s strings belong to the client allocator, not to `list`'s;
        // until the append succeeds it is not in `list.items`, so the errdefer
        // above cannot release it. Free it with the allocator that built it —
        // `deinitRows(..., allocator)` would take the list's allocator and is an
        // invalid free for this value.
        errdefer deinitEntity(client_infos, client_info, &entity, client_alloc);
        try list.append(entity);
    }
    return list;
}

fn PkType(comptime Accessor: type) type {
    return @FieldType(Accessor.EntityType, Accessor.meta.FieldID);
}

fn pkToValue(comptime PkT: type, id_val: PkT) Value {
    return if (PkT == i64) .{ .int = id_val } else .{ .string = id_val };
}

/// Query a single entity by its primary key.
/// Returns owned Entity or null — free non-null result with `deinitEntity`.
pub fn get(accessor: anytype, id_val: PkType(@TypeOf(accessor))) !@typeInfo(FirstResult(@TypeOf(accessor))).error_union.payload {
    const PkT = PkType(@TypeOf(accessor));
    var q = accessor.Query();
    defer q.deinit();
    const val_buf = try q.allocator.alloc(Value, 1);
    defer q.allocator.free(val_buf);
    val_buf[0] = pkToValue(PkT, id_val);
    _ = try q.WhereIn(@TypeOf(accessor).meta.FieldID, val_buf);
    return try q.First();
}

/// Query entities matching a list of primary key IDs.
/// Returns owned Managed list of entities — caller frees with `deinitRows`.
pub fn findByIds(accessor: anytype, allocator: std.mem.Allocator, ids: []const PkType(@TypeOf(accessor))) !@typeInfo(AllResult(@TypeOf(accessor))).error_union.payload {
    const PkT = PkType(@TypeOf(accessor));
    const ResultList = @typeInfo(AllResult(@TypeOf(accessor))).error_union.payload;
    if (ids.len == 0) return ResultList.init(accessor.allocator);
    const val_buf = try allocator.alloc(Value, ids.len);
    defer allocator.free(val_buf);
    for (ids, 0..) |id, i| {
        val_buf[i] = pkToValue(PkT, id);
    }
    var q = accessor.Query();
    defer q.deinit();
    _ = try q.WhereIn(@TypeOf(accessor).meta.FieldID, val_buf);
    return try q.All();
}

/// Result enum returned by `saveOrUpdate`.
pub fn SaveOrUpdateResult(comptime Accessor: type) type {
    const Entity = @typeInfo(CreateResult(Accessor)).error_union.payload;
    return union(enum) {
        created: Entity,
        updated: usize,
    };
}

/// Save or update helper:
/// Checks if records matching `predicates` exist.
/// If matched, performs `update(accessor, values, predicates)` returning `.updated = rows_affected`.
/// If no match, performs `create(accessor, values)` returning `.created = entity`.
///
/// **Known limitation — the check and the write are two statements.** `exists`
/// and `create` are separate round trips with nothing holding the key in
/// between, so two writers can both read "no match" and both insert. What
/// happens then is decided by the schema, not by this helper:
///
///   * a **unique index** over the predicate's columns turns the loser's
///     insert into `error.UniqueViolation` — no duplicate row, but a caller
///     that only meant "save this row" gets a conflict to handle;
///   * **no unique index** leaves two rows sharing the business key. Nothing
///     here can prevent it: `predicates` is an arbitrary predicate, so this
///     helper cannot name a conflict target, and the atomic upsert
///     (`CreateBuilder.SaveOrUpdateOn`) needs one.
///
/// With a unique business key, prefer the upsert
/// (`client.<entity>.Create()` → `SaveOrUpdateOn(&.{ "key", "app_id" })`),
/// which resolves the conflict inside the database. Without one, serialize
/// the writers above this helper — a transaction holding the key, or an
/// application-level lock. Re-checking after the insert would not fix it: the
/// second writer's check can still land before the first writer's commit.
pub fn saveOrUpdate(accessor: anytype, values: anytype, predicates: anytype) !SaveOrUpdateResult(@TypeOf(accessor)) {
    if (try exists(accessor, predicates)) {
        const n = try update(accessor, values, predicates);
        return .{ .updated = n };
    } else {
        const ent = try create(accessor, values);
        return .{ .created = ent };
    }
}

/// Update rows matching `predicates` with optimistic concurrency locking on `version_field`.
/// Validates `version_field` against schema metadata.
/// Increments `version_field` by 1 and enforces `version_field = expected_version` in SQL.
/// Returns rows affected, or `error.OptimisticLockConflict` if version mismatch occurs on an existing record.
pub fn updateWithVersion(
    accessor: anytype,
    values: anytype,
    predicates: anytype,
    comptime version_field: []const u8,
    expected_version: i64,
) !usize {
    if (comptime !isValidField(@TypeOf(accessor).entity_info, version_field)) {
        return error.InvalidVersionColumn;
    }
    var upd = accessor.Update();
    defer upd.deinit();

    const col = comptime graph_mod.columnName(@TypeOf(accessor).entity_info, version_field);
    inline for (@typeInfo(@TypeOf(values)).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, version_field) or std.mem.eql(u8, name, col)) continue;
        _ = try upd.setFieldValue(name, @field(values, name));
    }

    const expr = try quotedAddExprAlloc(accessor.allocator, accessor.driver.dialect(), col);
    defer accessor.allocator.free(expr);
    _ = try upd.setExprArgs(version_field, expr, &.{.{ .int = 1 }});

    _ = try upd.Where(predicates);
    _ = try upd.Where(.{sql_builder.EQ(col, .{ .int = expected_version })});

    const affected = try upd.Save();
    if (affected == 0) {
        if (try exists(accessor, predicates)) {
            return error.OptimisticLockConflict;
        }
    }
    return affected;
}

/// Batch save or update a slice of struct items (`items`) matching a business key field `match_field`.
/// For each item, checks if a matching record exists on `match_field`, updating if found or creating if new.
///
/// Per item this is `saveOrUpdate`, so it inherits that helper's
/// exists-then-create window (see its doc comment): two writers racing on one
/// `match_field` value both insert unless the field carries a unique index, in
/// which case the loser gets a `UniqueViolation` instead of a duplicate row.
/// The `created_count` / `updated_count` split is why the item-wise path is
/// kept — an upsert cannot tell an insert from an update.
pub fn batchSaveOrUpdate(
    accessor: anytype,
    items: anytype,
    comptime match_field: []const u8,
) !struct { created_count: usize, updated_count: usize } {
    if (!isValidField(@TypeOf(accessor).entity_info, match_field)) {
        return error.InvalidMatchColumn;
    }

    var created_count: usize = 0;
    var updated_count: usize = 0;

    for (items) |item| {
        const val = @field(item, match_field);
        const match_pred = sql_builder.EQ(graph_mod.columnName(@TypeOf(accessor).entity_info, match_field), switch (@typeInfo(@TypeOf(val))) {
            .int, .comptime_int => .{ .int = @intCast(val) },
            else => .{ .string = val },
        });

        var res = try saveOrUpdate(accessor, item, .{match_pred});
        switch (res) {
            .created => |*ent| {
                deinitEntity(@TypeOf(accessor).entity_infos, @TypeOf(accessor).entity_info, ent, accessor.allocator);
                created_count += 1;
            },
            .updated => |cnt| {
                updated_count += cnt;
            },
        }
    }
    return .{ .created_count = created_count, .updated_count = updated_count };
}

/// Free every row of an `All()` result plus the list itself.
///
/// Thin wrapper over `codegen.entity.deinitEntityList`, kept for the call
/// sites that already pass the graph explicitly. The shorter form is preferred
/// now that it exists: `q.deinitRows(&rows)` or
/// `client.<entity>.deinitRows(&rows)` need neither graph nor allocator
/// (`ISSUES_FROM_ZAPI.md` Z17).
///
/// Accepts the list **by value or by pointer**, because `rows: anytype` always
/// did and both shapes are in use. Passing the address leaves the caller's list
/// empty and reusable; passing the value frees the same memory and leaves the
/// caller's copy stale, exactly as the pre-Z17 inline loop did.
pub fn deinitRows(
    comptime infos: []const graph_mod.TypeInfo,
    comptime info: graph_mod.TypeInfo,
    rows: anytype,
    allocator: std.mem.Allocator,
) void {
    const RowsType = @TypeOf(rows);
    switch (@typeInfo(RowsType)) {
        // A mutable pointer: hand it straight through, so the reset reaches the
        // caller's own list and it comes back empty and reusable.
        .pointer => {
            if (comptime @typeInfo(RowsType).pointer.attrs.@"const") {
                // A `*const` cannot be reset in place, and casting the const
                // away to try would be worse than a stale list. Free through a
                // mutable copy, exactly as the by-value path below does.
                var list = rows.*;
                deinitEntityList(infos, info, allocator, &list);
            } else {
                deinitEntityList(infos, info, allocator, rows);
            }
        },
        // A value: a mutable copy. Handing `&list` to the helper resets only
        // this copy, which is the pre-Z17 behaviour.
        else => {
            var list = rows;
            deinitEntityList(infos, info, allocator, &list);
        },
    }
}

// ── Tests ────────────────────────────────────────────────────

test "crud_helpers: first/create/update/delete round-trip on sqlite" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const Product = Schema("Product", .{
        .table_name = "zigshop_product",
        .pk = "product_id",
        .fields = &.{
            field.Int("product_id"),
            field.String("name"),
            field.Int("stock"),
            field.Int("is_delete").Default(0),
        },
    });

    const info = comptime fromSchema(Product);
    const infos = &[_]graph_mod.TypeInfo{info};
    const PRODUCT_INFO = infos[0];

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);

    var client = client_mod.makeClient(infos, allocator, driver);

    // create
    var created = try create(client.product, .{ .name = "coffee", .stock = 10 });
    defer deinitEntity(infos, PRODUCT_INFO, &created, allocator);
    try std.testing.expect(created.product_id > 0);
    try std.testing.expectEqualStrings("coffee", created.name);

    // first by id
    var fetched = try first(client.product, .{client.product.predicates.product_idEQ(.{ .int = created.product_id })});
    defer if (fetched) |*e| deinitEntity(infos, PRODUCT_INFO, e, allocator);
    try std.testing.expect(fetched != null);
    try std.testing.expectEqual(created.product_id, fetched.?.product_id);
    try std.testing.expectEqual(@as(i64, 10), fetched.?.stock);

    // update
    const affected = try update(client.product, .{ .stock = 5 }, .{client.product.predicates.product_idEQ(.{ .int = created.product_id })});
    try std.testing.expectEqual(@as(usize, 1), affected);

    var after = try first(client.product, .{client.product.predicates.product_idEQ(.{ .int = created.product_id })});
    defer if (after) |*e| deinitEntity(infos, PRODUCT_INFO, e, allocator);
    try std.testing.expectEqual(@as(i64, 5), after.?.stock);

    // delete
    const deleted = try delete(client.product, .{client.product.predicates.product_idEQ(.{ .int = created.product_id })});
    try std.testing.expectEqual(@as(usize, 1), deleted);

    // deinitRows over an All() result frees items + list — by value (the
    // historical shape) and by pointer (the shape a consumer layer forwards).
    // Both must compile and free: `rows: anytype` always accepted both, and
    // narrowing it to one of them broke every pointer call site in v0.40.0.
    {
        var qv = client.product.Query();
        defer qv.deinit();
        const by_value = try qv.All();
        deinitRows(infos, PRODUCT_INFO, by_value, allocator);
    }
    {
        var q = client.product.Query();
        defer q.deinit();
        var by_ptr = try q.All();
        deinitRows(infos, PRODUCT_INFO, &by_ptr, allocator);
        // Passed by pointer, so the caller's list comes back reusable.
        try std.testing.expectEqual(@as(usize, 0), by_ptr.items.len);
        by_ptr.deinit();
    }
    {
        // A `*const` list has no reusable form to return, but it must still
        // compile and free — `anytype` accepted it before Z17 too.
        var q = client.product.Query();
        defer q.deinit();
        const const_list = try q.All();
        deinitRows(infos, PRODUCT_INFO, &const_list, allocator);
    }

    var gone = try first(client.product, .{client.product.predicates.product_idEQ(.{ .int = created.product_id })});
    defer if (gone) |*e| deinitEntity(infos, PRODUCT_INFO, e, allocator);
    try std.testing.expect(gone == null);
}

test "crud_helpers: update returns matched rows, not changed rows" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Product = Schema("MatchedProduct", .{
        .fields = &.{
            field.String("name"),
            field.Int("stock"),
        },
    });
    const info = comptime fromSchema(Product);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    var client = client_mod.makeClient(infos, allocator, driver);

    var created = try create(client.matched_product, .{ .name = "coffee", .stock = 10 });
    defer deinitEntity(infos, info, &created, allocator);
    const id_pred = client.matched_product.predicates.idEQ(.{ .int = created.id });

    // A real change: one row matched on every dialect.
    try std.testing.expectEqual(@as(usize, 1), try update(client.matched_product, .{ .stock = 5 }, .{id_pred}));

    // Idempotent write-back: SQLite/PostgreSQL count the matched row (1);
    // MySQL would count 0 changed rows and the zero path re-checks, so the
    // answer is 1 there too (pinned against a real server in
    // tests/integration/mysql.zig). The value must not silently become the
    // changed-rows count, which `update(...) == 0` callers read as "missing".
    try std.testing.expectEqual(@as(usize, 1), try update(client.matched_product, .{ .stock = 5 }, .{id_pred}));

    // Predicate matches nothing: 0 on every dialect, through the same path.
    try std.testing.expectEqual(@as(usize, 0), try update(client.matched_product, .{ .stock = 1 }, .{client.matched_product.predicates.idEQ(.{ .int = 999999 })}));
}

test "crud_helpers: increment reports matched rows for a zero delta" {
    // `SET col = col + 0` changes nothing, so MySQL counts 0 changed rows while
    // SQLite and PostgreSQL count the matched row (measured: changes() = 1,
    // ROW_COUNT() = 0, `UPDATE 1`). A caller reading 0 as "no such row" took the
    // wrong branch, so the zero path re-checks exactly as `update` does.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Counter = Schema("IncrementCounter", .{
        .fields = &.{
            field.String("name"),
            field.Int("hits"),
        },
    });
    const info = comptime fromSchema(Counter);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    var client = client_mod.makeClient(infos, allocator, driver);

    var created = try create(client.increment_counter, .{ .name = "page", .hits = 10 });
    defer deinitEntity(infos, info, &created, allocator);
    const id_pred = client.increment_counter.predicates.idEQ(.{ .int = created.id });

    // A real increment changes the value, so every dialect counts the row.
    try std.testing.expectEqual(@as(usize, 1), try increment(client.increment_counter, "hits", 5, .{id_pred}));

    // A zero delta matches the row without changing it: still 1, not the
    // changed-rows 0 that MySQL would report.
    try std.testing.expectEqual(@as(usize, 1), try increment(client.increment_counter, "hits", 0, .{id_pred}));

    // And a predicate that matches nothing is still 0.
    try std.testing.expectEqual(@as(usize, 0), try increment(
        client.increment_counter,
        "hits",
        0,
        .{client.increment_counter.predicates.idEQ(.{ .int = 999999 })},
    ));
}

test "crud_helpers: queryRows collects mapped rows into owned Rows(T)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("Item", .{
        .table_name = "zigshop_item",
        .pk = "item_id",
        .fields = &.{
            field.Int("item_id"),
            field.String("name"),
        },
    });

    const info = comptime fromSchema(Item);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    _ = try driver.exec("INSERT INTO zigshop_item (item_id, name) VALUES (1, 'a'), (2, 'b')", &.{});

    const RowT = struct { item_id: i64, name: []const u8 };
    const Mapper = struct {
        fn map(a: std.mem.Allocator, row: sql_driver.Row) !RowT {
            return .{ .item_id = row.getInt(0) orelse 0, .name = try a.dupe(u8, row.getText(1) orelse "") };
        }
    };

    var result = try queryRows(RowT, driver, "SELECT item_id, name FROM zigshop_item ORDER BY item_id", &.{}, allocator, Mapper.map);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.items.len);
    try std.testing.expectEqual(@as(i64, 1), result.items[0].item_id);
    try std.testing.expectEqualStrings("a", result.items[0].name);
    try std.testing.expectEqualStrings("b", result.items[1].name);
}

test "crud_helpers: queryRowsIn hands the slice and the mapper's strings to the caller's arena" {
    // The arena is the release: the row slice and everything `mapRow` dupes
    // belong to it, so there is no `Rows(T).deinit()` to remember. The leak
    // check is the assertion — `std.testing.allocator` backs the arena, so a
    // string the mapper allocated outside it would be reported when the test
    // ends, after `arena.deinit()` has already run.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("Item", .{
        .table_name = "zigshop_item",
        .pk = "item_id",
        .fields = &.{ field.Int("item_id"), field.String("name") },
    });
    const info = comptime fromSchema(Item);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    _ = try driver.exec("INSERT INTO zigshop_item (item_id, name) VALUES (1, 'a'), (2, 'b')", &.{});

    const RowT = struct { item_id: i64, name: []const u8 };
    const Mapper = struct {
        var seen: ?std.mem.Allocator = null;

        fn map(a: std.mem.Allocator, row: sql_driver.Row) !RowT {
            seen = a;
            return .{ .item_id = row.getInt(0) orelse 0, .name = try a.dupe(u8, row.getText(1) orelse "") };
        }
    };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const rows = try queryRowsIn(RowT, driver, "SELECT item_id, name FROM zigshop_item ORDER BY item_id", &.{}, &arena, Mapper.map);
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    try std.testing.expectEqual(@as(i64, 1), rows[0].item_id);
    try std.testing.expectEqualStrings("a", rows[0].name);
    try std.testing.expectEqualStrings("b", rows[1].name);
    // The mapper was handed the arena's allocator — that is what makes the
    // strings it duplicates arena-owned rather than merely "some allocator's".
    try std.testing.expect(std.meta.eql(arena.allocator(), Mapper.seen.?));
}

test "crud_helpers: queryRows error mid-collection leaks no strings" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("Item", .{
        .table_name = "zigshop_item",
        .pk = "item_id",
        .fields = &.{ field.Int("item_id"), field.String("name") },
    });
    const info = comptime fromSchema(Item);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    _ = try driver.exec("INSERT INTO zigshop_item (item_id, name) VALUES (1, 'a'), (2, 'b'), (3, 'c')", &.{});

    const RowT = struct { item_id: i64, name: []const u8 };
    const FailingMapper = struct {
        fn map(a: std.mem.Allocator, row: sql_driver.Row) !RowT {
            if ((row.getInt(0) orelse 0) == 2) return error.Stop;
            return .{ .item_id = row.getInt(0) orelse 0, .name = try a.dupe(u8, row.getText(1) orelse "") };
        }
    };

    // First row's string is duped, then row 2 errors -> the partial row's
    // string must be freed by the errdefer (std.testing.allocator detects leaks).
    try std.testing.expectError(error.Stop, queryRows(RowT, driver, "SELECT item_id, name FROM zigshop_item ORDER BY item_id", &.{}, allocator, FailingMapper.map));
}

test "crud_helpers: queryRows reports a step failure instead of a short page" {
    // SQLITE_FULL during `step`, induced with a page ceiling too small for the
    // row being written. `INSERT ... RETURNING` produces its rows through
    // `step` just like a SELECT, and the driver ends the scan the same way it
    // ends a complete result set — `next()` answers null — so only
    // `nextError()` distinguishes "finished" from "broke". A helper that stops
    // at `next()` hands back an empty (or short) page where the statement
    // failed, and `INSERT` is precisely the case where "no rows" reads as
    // "nothing was written".
    const allocator = std.testing.allocator;
    const sqlite_driver = @import("../sql/sqlite.zig");

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    _ = try driver.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, v BLOB)", &.{});
    _ = try driver.exec("PRAGMA max_page_count = 2", &.{});

    const RowT = struct { id: i64 };
    const Mapper = struct {
        fn map(_: std.mem.Allocator, row: sql_driver.Row) !RowT {
            return .{ .id = row.getInt(0) orelse 0 };
        }
    };
    const stmt = "INSERT INTO t (v) VALUES (randomblob(200000)) RETURNING id";

    try std.testing.expectError(error.ExecFailed, queryRows(RowT, driver, stmt, &.{}, allocator, Mapper.map));

    // Same contract on the arena variant.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try std.testing.expectError(error.ExecFailed, queryRowsIn(RowT, driver, stmt, &.{}, &arena, Mapper.map));
}

test "crud_helpers: first with no match returns null (not error)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const Tag = Schema("Tag", .{
        .table_name = "zigshop_tag",
        .pk = "tag_id",
        .fields = &.{
            field.Int("tag_id"),
            field.String("name"),
        },
    });

    const info = comptime fromSchema(Tag);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);

    var client = client_mod.makeClient(infos, allocator, driver);

    var missing = try first(client.tag, .{client.tag.predicates.tag_idEQ(.{ .int = 999 })});
    defer if (missing) |*e| deinitEntity(infos, infos[0], e, allocator);
    try std.testing.expect(missing == null);
}

test "crud_helpers: all + count over predicates" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Tag = Schema("Tag", .{
        .table_name = "zigshop_tag",
        .pk = "tag_id",
        .fields = &.{ field.Int("tag_id"), field.String("name"), field.Int("is_delete").Default(0) },
    });
    const info = comptime fromSchema(Tag);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    var client = client_mod.makeClient(infos, allocator, driver);

    var c1 = try create(client.tag, .{ .name = "a" });
    defer deinitEntity(infos, info, &c1, allocator);
    var c2 = try create(client.tag, .{ .name = "b" });
    defer deinitEntity(infos, info, &c2, allocator);
    var c3 = try create(client.tag, .{ .name = "c" });
    defer deinitEntity(infos, info, &c3, allocator);
    const total = try count(client.tag, .{client.tag.predicates.is_deleteEQ(.{ .int = 0 })});
    try std.testing.expectEqual(@as(i64, 3), total);

    const preds = client.tag.predicates;
    const rows = try all(client.tag, .{preds.is_deleteEQ(.{ .int = 0 })});
    defer deinitRows(infos, info, rows, allocator);
    try std.testing.expectEqual(@as(usize, 3), rows.items.len);
}

test "crud_helpers: batchCreate error path frees created entities (no leak)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Category = Schema("Category", .{
        .table_name = "zigshop_category",
        .pk = "category_id",
        .fields = &.{ field.Int("category_id"), field.String("name").Unique(), field.Int("status").Default(1) },
    });
    const info = comptime fromSchema(Category);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);

    // Second item repeats the first's unique name -> create fails mid-loop;
    // the first entity's owned strings must be freed by the errdefer.
    const items = [_]struct { name: []const u8, status: i64 }{
        .{ .name = "dup", .status = 1 },
        .{ .name = "dup", .status = 1 },
    };
    try std.testing.expectError(error.UniqueViolation, batchCreate(client.category, allocator, items));
}

test "crud_helpers: exists, findOrStore, paginated, and batchCreate" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Category = Schema("Category", .{
        .table_name = "zigshop_category",
        .pk = "category_id",
        .fields = &.{
            field.Int("category_id"),
            field.String("name").Unique(),
            field.Int("status").Default(1),
        },
    });
    const info = comptime fromSchema(Category);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);
    const preds = client.category.predicates;

    // 1. exists before insertion
    try std.testing.expect(!(try exists(client.category, .{preds.nameEQ(.{ .string = "electronics" })})));

    // 2. findOrStore (stores missing entity)
    var stored = try findOrStore(client.category, .{ .name = "electronics", .status = 1 }, .{preds.nameEQ(.{ .string = "electronics" })});
    defer deinitEntity(infos, info, &stored, allocator);
    try std.testing.expectEqualStrings("electronics", stored.name);

    // 3. exists after insertion
    try std.testing.expect(try exists(client.category, .{preds.nameEQ(.{ .string = "electronics" })}));

    // 4. findOrStore (finds existing entity)
    var fetched = try findOrStore(client.category, .{ .name = "electronics", .status = 99 }, .{preds.nameEQ(.{ .string = "electronics" })});
    defer deinitEntity(infos, info, &fetched, allocator);
    try std.testing.expectEqual(stored.category_id, fetched.category_id);
    try std.testing.expectEqual(@as(i64, 1), fetched.status); // original status preserved

    // 5. batchCreate
    const batch_items = &[_]struct { name: []const u8, status: i64 }{
        .{ .name = "books", .status = 1 },
        .{ .name = "clothing", .status = 1 },
        .{ .name = "sports", .status = 1 },
    };
    const created_list = try batchCreate(client.category, allocator, batch_items);
    defer deinitRows(infos, info, created_list, allocator);
    try std.testing.expectEqual(@as(usize, 3), created_list.items.len);

    // 6. paginated (total = 4, page 1, size 2)
    var p1 = try paginated(client.category, .{preds.statusEQ(.{ .int = 1 })}, 1, 2);
    defer p1.deinit(infos, info, allocator);
    try std.testing.expectEqual(@as(i64, 4), p1.total);
    try std.testing.expectEqual(@as(usize, 2), p1.items.items.len);
    try std.testing.expectEqual(@as(usize, 2), p1.total_pages);
}

test "crud_helpers: get, findByIds, and saveOrUpdate" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Account = Schema("Account", .{
        .table_name = "zigshop_account",
        .pk = "account_id",
        .fields = &.{
            field.Int("account_id"),
            field.String("username").Unique(),
            field.Int("balance"),
        },
    });
    const info = comptime fromSchema(Account);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);
    const preds = client.account.predicates;

    // 1. saveOrUpdate -> created
    var res1 = try saveOrUpdate(client.account, .{ .username = "alice", .balance = 100 }, .{preds.usernameEQ(.{ .string = "alice" })});
    switch (res1) {
        .created => |*ent| {
            defer deinitEntity(infos, info, ent, allocator);
            try std.testing.expect(ent.account_id > 0);
            try std.testing.expectEqualStrings("alice", ent.username);

            // 2. get by ID
            var got = try get(client.account, ent.account_id);
            defer if (got) |*e| deinitEntity(infos, info, e, allocator);
            try std.testing.expect(got != null);
            try std.testing.expectEqual(ent.account_id, got.?.account_id);
        },
        .updated => @panic("expected created"),
    }

    // 3. saveOrUpdate -> updated
    const res2 = try saveOrUpdate(client.account, .{ .balance = 200 }, .{preds.usernameEQ(.{ .string = "alice" })});
    switch (res2) {
        .updated => |affected| try std.testing.expectEqual(@as(usize, 1), affected),
        .created => @panic("expected updated"),
    }

    // 4. findByIds
    const batch_res = try batchCreate(client.account, allocator, &[_]struct { username: []const u8, balance: i64 }{
        .{ .username = "bob", .balance = 50 },
        .{ .username = "charlie", .balance = 75 },
    });
    defer deinitRows(infos, info, batch_res, allocator);

    const ids = &[_]i64{ batch_res.items[0].account_id, batch_res.items[1].account_id };
    const found_list = try findByIds(client.account, allocator, ids);
    defer deinitRows(infos, info, found_list, allocator);
    try std.testing.expectEqual(@as(usize, 2), found_list.items.len);
}

test "crud_helpers: paginatedWithOptions, latest, and withTx" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Article = Schema("Article", .{
        .table_name = "zigshop_article",
        .pk = "article_id",
        .fields = &.{
            field.Int("article_id"),
            field.String("title"),
            field.Int("created_at"),
        },
    });
    const info = comptime fromSchema(Article);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);

    // Seed articles with different timestamps
    var a1 = try create(client.article, .{ .title = "first", .created_at = 100 });
    deinitEntity(infos, info, &a1, allocator);
    var a2 = try create(client.article, .{ .title = "second", .created_at = 200 });
    deinitEntity(infos, info, &a2, allocator);
    var a3 = try create(client.article, .{ .title = "third", .created_at = 300 });
    deinitEntity(infos, info, &a3, allocator);

    // 1. paginatedWithOptions desc
    var p_desc = try paginatedWithOptions(client.article, .{}, .{ .sort_col = "created_at", .desc = true }, 1, 2);
    defer p_desc.deinit(infos, info, allocator);
    try std.testing.expectEqual(@as(i64, 3), p_desc.total);
    try std.testing.expectEqual(@as(usize, 2), p_desc.items.items.len);
    try std.testing.expectEqualStrings("third", p_desc.items.items[0].title);
    try std.testing.expectEqualStrings("second", p_desc.items.items[1].title);

    // 2. paginatedWithOptions invalid column error
    try std.testing.expectError(error.InvalidSortColumn, paginatedWithOptions(client.article, .{}, .{ .sort_col = "non_existent" }, 1, 2));

    // 3. latest helper
    var lat = try latest(client.article, .{}, "created_at");
    defer if (lat) |*e| deinitEntity(infos, info, e, allocator);
    try std.testing.expect(lat != null);
    try std.testing.expectEqualStrings("third", lat.?.title);

    // 4. latest invalid column error
    try std.testing.expectError(error.InvalidSortColumn, latest(client.article, .{}, "malicious_injection; DROP TABLE--"));

    // 5. withTx commit path
    try withTx(client, struct {
        fn run(tx: anytype) !void {
            var created = try create(tx.client.article, .{ .title = "tx_fourth", .created_at = 400 });
            deinitEntity(infos, info, &created, allocator);
        }
    }.run);

    var lat2 = try latest(client.article, .{}, "created_at");
    defer if (lat2) |*e| deinitEntity(infos, info, e, allocator);
    try std.testing.expect(lat2 != null);
    try std.testing.expectEqualStrings("tx_fourth", lat2.?.title);

    // 6. withTx rollback path
    const RollbackError = error{IntentionalFailure};
    const res = withTx(client, struct {
        fn run(tx: anytype) !void {
            var created = try create(tx.client.article, .{ .title = "tx_fifth_failed", .created_at = 500 });
            deinitEntity(infos, info, &created, allocator);
            return RollbackError.IntentionalFailure;
        }
    }.run);
    try std.testing.expectError(RollbackError.IntentionalFailure, res);

    var lat3 = try latest(client.article, .{}, "created_at");
    defer if (lat3) |*e| deinitEntity(infos, info, e, allocator);
    try std.testing.expect(lat3 != null);
    try std.testing.expectEqualStrings("tx_fourth", lat3.?.title); // 500 was rolled back
}

test "crud_helpers: increment and scoped tenant queries" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Inventory = Schema("Inventory", .{
        .table_name = "zigshop_inventory",
        .pk = "inventory_id",
        .fields = &.{
            field.Int("inventory_id"),
            field.Int("tenant_id"),
            field.String("item_code"),
            field.Int("stock"),
        },
    });
    const info = comptime fromSchema(Inventory);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);
    const preds = client.inventory.predicates;

    // Seed data for tenant 1 and tenant 2
    var inv1 = try create(client.inventory, .{ .tenant_id = 1, .item_code = "ITEM_A", .stock = 100 });
    deinitEntity(infos, info, &inv1, allocator);
    var inv2 = try create(client.inventory, .{ .tenant_id = 1, .item_code = "ITEM_B", .stock = 50 });
    deinitEntity(infos, info, &inv2, allocator);
    var inv3 = try create(client.inventory, .{ .tenant_id = 2, .item_code = "ITEM_C", .stock = 200 });
    deinitEntity(infos, info, &inv3, allocator);

    // 1. increment (+10 stock for ITEM_A)
    const affected1 = try increment(client.inventory, "stock", 10, .{preds.item_codeEQ(.{ .string = "ITEM_A" })});
    try std.testing.expectEqual(@as(usize, 1), affected1);

    var item_a = try first(client.inventory, .{preds.item_codeEQ(.{ .string = "ITEM_A" })});
    defer if (item_a) |*e| deinitEntity(infos, info, e, allocator);
    try std.testing.expect(item_a != null);
    try std.testing.expectEqual(@as(i64, 110), item_a.?.stock);

    // 2. decrement (-20 stock for ITEM_A)
    const affected2 = try increment(client.inventory, "stock", -20, .{preds.item_codeEQ(.{ .string = "ITEM_A" })});
    try std.testing.expectEqual(@as(usize, 1), affected2);

    var item_a2 = try first(client.inventory, .{preds.item_codeEQ(.{ .string = "ITEM_A" })});
    defer if (item_a2) |*e| deinitEntity(infos, info, e, allocator);
    try std.testing.expect(item_a2 != null);
    try std.testing.expectEqual(@as(i64, 90), item_a2.?.stock);

    // 3. scoped queries for tenant 1
    const t1_list = try scoped(client.inventory, 1, .{});
    defer deinitRows(infos, info, t1_list, allocator);
    try std.testing.expectEqual(@as(usize, 2), t1_list.items.len);

    // 4. scopedFirst for tenant 2
    var t2_first = try scopedFirst(client.inventory, 2, .{});
    defer if (t2_first) |*e| deinitEntity(infos, info, e, allocator);
    try std.testing.expect(t2_first != null);
    try std.testing.expectEqualStrings("ITEM_C", t2_first.?.item_code);

    // 5. invalid tenant column error
    try std.testing.expectError(error.InvalidTenantColumn, scopedBy(client.inventory, "non_existent_tenant_col", 1, .{}));
}

test "crud_helpers: cursorPage keyset pagination" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const FeedItem = Schema("FeedItem", .{
        .table_name = "zigshop_feed_item",
        .pk = "feed_id",
        .fields = &.{
            field.Int("feed_id"),
            field.String("content"),
        },
    });
    const info = comptime fromSchema(FeedItem);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);

    // Seed 5 feed items
    inline for (1..6) |idx| {
        var item = try create(client.feed_item, .{ .feed_id = @as(i64, @intCast(idx)), .content = "msg" });
        deinitEntity(infos, info, &item, allocator);
    }

    // Page 1: limit 2, after null -> items 1, 2, has_more = true, next_cursor = 2
    var cp1 = try cursorPage(client.feed_item, .{}, .{ .cursor_col = "feed_id" }, 2);
    defer cp1.deinit(infos, info, allocator);
    try std.testing.expectEqual(@as(usize, 2), cp1.items.items.len);
    try std.testing.expect(cp1.has_more);
    try std.testing.expectEqual(@as(?i64, 2), cp1.next_cursor);

    // Page 2: limit 2, after 2 -> items 3, 4, has_more = true, next_cursor = 4
    var cp2 = try cursorPage(client.feed_item, .{}, .{ .cursor_col = "feed_id", .after = cp1.next_cursor }, 2);
    defer cp2.deinit(infos, info, allocator);
    try std.testing.expectEqual(@as(usize, 2), cp2.items.items.len);
    try std.testing.expect(cp2.has_more);
    try std.testing.expectEqual(@as(?i64, 4), cp2.next_cursor);
    try std.testing.expectEqual(@as(i64, 3), cp2.items.items[0].feed_id);

    // Page 3: limit 2, after 4 -> item 5, has_more = false, next_cursor = 5
    var cp3 = try cursorPage(client.feed_item, .{}, .{ .cursor_col = "feed_id", .after = cp2.next_cursor }, 2);
    defer cp3.deinit(infos, info, allocator);
    try std.testing.expectEqual(@as(usize, 1), cp3.items.items.len);
    try std.testing.expect(!cp3.has_more);
    try std.testing.expectEqual(@as(?i64, 5), cp3.next_cursor);

    // Invalid cursor col error
    try std.testing.expectError(error.InvalidCursorColumn, cursorPage(client.feed_item, .{}, .{ .cursor_col = "invalid_col" }, 2));
}

test "crud_helpers: cursorPage rejects a non-integer cursor column" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    // `title` is a string column: the cursor value binds as an integer, so a
    // text cursor would filter nothing and return the whole table (measured:
    // 5 rows for `after=3`, with has_more=true beside next_cursor=null).
    // That silent truncation is now an explicit error.
    const Doc = Schema("CursorDoc", .{
        .fields = &.{
            field.String("title"),
            field.Int("seq").Optional(),
        },
    });
    const info = comptime fromSchema(Doc);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);

    inline for (1..4) |idx| {
        var item = try create(client.cursor_doc, .{ .title = "doc", .seq = @as(?i64, @intCast(idx)) });
        deinitEntity(infos, info, &item, allocator);
    }

    // The string column is a real field but not a legal cursor.
    try std.testing.expectError(error.InvalidCursorColumn, cursorPage(client.cursor_doc, .{}, .{ .cursor_col = "title" }, 2));
    // So is an unknown name (unchanged).
    try std.testing.expectError(error.InvalidCursorColumn, cursorPage(client.cursor_doc, .{}, .{ .cursor_col = "nope" }, 2));
    // A missing `after` on a non-integer column is still rejected: the column
    // choice, not the bound value, is what the comparison cannot support.
    try std.testing.expectError(error.InvalidCursorColumn, cursorPage(client.cursor_doc, .{}, .{ .cursor_col = "title", .after = null }, 2));

    // A plain integer column stays legal.
    var by_id = try cursorPage(client.cursor_doc, .{}, .{ .cursor_col = "id", .after = 1 }, 2);
    defer by_id.deinit(infos, info, allocator);
    try std.testing.expectEqual(@as(usize, 2), by_id.items.items.len);
    try std.testing.expectEqual(@as(?i64, 3), by_id.next_cursor);

    // An optional integer used to be accepted here. It is refused now: a NULL
    // cursor folds into `next_cursor = null` beside `has_more = true`, which
    // restarts a `while (has_more)` caller at page 1 (`NullableCursorColumn`).
    try std.testing.expectError(error.NullableCursorColumn, cursorPage(client.cursor_doc, .{}, .{ .cursor_col = "seq" }, 2));
}

// ── Allocation-failure fixtures for `batchCreate` / `queryRows` ──
// `checkAllAllocationFailures` runs a function that cannot capture the test's
// locals, so the schema and row type it needs live at file scope.

const OomBatchItem = struct { name: []const u8 };

const OomBatchSchema = @import("../core/schema.zig").Schema("OomBatch", .{
    .table_name = "crud_helpers_oom_batch",
    .pk = "batch_id",
    .fields = &.{
        @import("../core/field.zig").Int("batch_id"),
        @import("../core/field.zig").String("name"),
    },
});
const oom_batch_info = @import("../codegen/graph.zig").fromSchema(OomBatchSchema);
const oom_batch_infos = &[_]graph_mod.TypeInfo{oom_batch_info};

const OomRow = struct { id: i64, name: []const u8 };

fn oomMapRow(allocator: std.mem.Allocator, row: sql_driver.Row) !OomRow {
    return .{
        .id = row.getInt(0) orelse 0,
        .name = try allocator.dupe(u8, row.getText(1) orelse ""),
    };
}

test "crud_helpers: batchCreate frees the created entity when the list append fails" {
    const allocator = std.testing.allocator;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, oom_batch_infos);

    // Both the entity (via the client's allocator) and the list use the
    // injected allocator, so the sweep's byte ledger sees the dropped entity —
    // the allocator mismatch that `batchCreate` documents is what made this
    // leak invisible to a single-allocator check.
    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(failing: std.mem.Allocator, drv_iface: sql_driver.Driver) !void {
            const client = client_mod.makeClient(oom_batch_infos, failing, drv_iface);
            var list = try batchCreate(client.oom_batch, failing, &[_]OomBatchItem{
                .{ .name = "first" },
                .{ .name = "second" },
            });
            for (list.items) |*e| deinitEntity(oom_batch_infos, oom_batch_info, e, failing);
            list.deinit();
        }
    }.run, .{driver});
}

test "crud_helpers: queryRows frees the mapped row when the list append fails" {
    const allocator = std.testing.allocator;
    const sqlite_driver = @import("../sql/sqlite.zig");

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    _ = try driver.exec("CREATE TABLE crud_helpers_oom_rows (id INTEGER PRIMARY KEY, name TEXT)", &.{});
    _ = try driver.exec("INSERT INTO crud_helpers_oom_rows (id, name) VALUES (1, 'alpha')", &.{});
    _ = try driver.exec("INSERT INTO crud_helpers_oom_rows (id, name) VALUES (2, 'beta')", &.{});

    // `mapRow` and the list share the one allocator `queryRows` was given, so
    // an append failure after the row was duped must release that row.
    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn run(failing: std.mem.Allocator, drv_iface: sql_driver.Driver) !void {
            var r = try queryRows(OomRow, drv_iface, "SELECT id, name FROM crud_helpers_oom_rows ORDER BY id", &.{}, failing, oomMapRow);
            defer r.deinit();
            try std.testing.expectEqual(@as(usize, 2), r.items.len);
        }
    }.run, .{driver});
}

test "crud_helpers: cursorPage rejects a nullable integer cursor column" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    // An optional integer is a permitted schema shape, and `seq` below is
    // NULL on the middle row. Folding that NULL into `next_cursor = null`
    // while `has_more` stays true sends a `while (has_more)` caller back to
    // page 1, so entering cursor mode on `seq` must fail by name instead.
    const Doc = Schema("NullableCursorDoc", .{
        .fields = &.{
            field.String("title"),
            field.Int("seq").Optional(),
        },
    });
    const info = comptime fromSchema(Doc);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);

    inline for (0..3) |_| {
        var null_seq = try create(client.nullable_cursor_doc, .{ .title = "mid", .seq = @as(?i64, null) });
        deinitEntity(infos, info, &null_seq, allocator);
    }

    var result = cursorPage(client.nullable_cursor_doc, .{}, .{ .cursor_col = "seq" }, 2);
    if (result) |*page| {
        // Pre-fix: the call succeeds and reports the defect directly.
        std.debug.print("nullable cursor accepted: next_cursor={?} has_more={}\n", .{ page.next_cursor, page.has_more });
        page.deinit(infos, info, allocator);
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqualStrings("NullableCursorColumn", @errorName(err));
    }

    // A plain integer column is still a legal cursor.
    var by_id = try cursorPage(client.nullable_cursor_doc, .{}, .{ .cursor_col = "id" }, 2);
    defer by_id.deinit(infos, info, allocator);
    try std.testing.expectEqual(@as(usize, 2), by_id.items.items.len);
}

test "crud_helpers: updateWithVersion optimistic locking and batchSaveOrUpdate" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Document = Schema("Document", .{
        .table_name = "zigshop_document",
        .pk = "doc_id",
        .fields = &.{
            field.Int("doc_id"),
            field.String("doc_code").Unique(),
            field.String("title"),
            field.Int("version").Default(1),
        },
    });
    const info = comptime fromSchema(Document);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);
    const preds = client.document.predicates;

    // 1. Create document
    var d1 = try create(client.document, .{ .doc_code = "DOC_01", .title = "v1 title", .version = 1 });
    deinitEntity(infos, info, &d1, allocator);

    // 2. updateWithVersion success (expected version = 1)
    const affected = try updateWithVersion(client.document, .{ .title = "v2 title" }, .{preds.doc_codeEQ(.{ .string = "DOC_01" })}, "version", 1);
    try std.testing.expectEqual(@as(usize, 1), affected);

    var d_v2 = try first(client.document, .{preds.doc_codeEQ(.{ .string = "DOC_01" })});
    defer if (d_v2) |*e| deinitEntity(infos, info, e, allocator);
    try std.testing.expect(d_v2 != null);
    try std.testing.expectEqualStrings("v2 title", d_v2.?.title);
    try std.testing.expectEqual(@as(i64, 2), d_v2.?.version); // Version incremented to 2

    // 3. updateWithVersion conflict (expected version = 1, but db version is 2)
    try std.testing.expectError(error.OptimisticLockConflict, updateWithVersion(client.document, .{ .title = "stale edit" }, .{preds.doc_codeEQ(.{ .string = "DOC_01" })}, "version", 1));

    // 4. batchSaveOrUpdate by business key "doc_code"
    const batch_items = &[_]struct { doc_code: []const u8, title: []const u8 }{
        .{ .doc_code = "DOC_01", .title = "v3 title" }, // existing -> updated
        .{ .doc_code = "DOC_02", .title = "new doc" }, // new -> created
    };
    const res = try batchSaveOrUpdate(client.document, batch_items, "doc_code");
    try std.testing.expectEqual(@as(usize, 1), res.created_count);
    try std.testing.expectEqual(@as(usize, 1), res.updated_count);
}

test "nullable fields: Optional survives Default, and NULL round-trips" {
    // Two consumer reports to check: `field.Text(...).Optional()` should scan
    // NULL, and `Default(x).Optional()` should not cancel the Optional. Both
    // paths are decided by `f.optional` (the DDL's NOT NULL and the entity's
    // `?T`), which `Default` does not touch — this pins that, at the DDL level
    // *and* by round-tripping a NULL.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Nullable = Schema("NullableRow", .{
        .fields = &.{
            field.Text("body").Optional(),
            field.Int("n").Default(5).Optional(),
            field.Text("t2").Default("x").Optional(),
            field.Int("required_n").Default(7),
            // No `Optional()`: `Nillable()` must mean the same thing. It used to
            // set only `f.nillable`, leaving a non-optional Zig field on a
            // nullable column — the worst of both (see Z21).
            field.Int("nill_by_name").Nillable(),
        },
    });
    const info = comptime fromSchema(Nullable);
    const infos = &[_]graph_mod.TypeInfo{info};

    // The entity's Zig types: an Optional field is `?T`, with or without a
    // default.
    try std.testing.expectEqual(?[]const u8, @TypeOf(@as(@import("../codegen/entity.zig").Entity(infos, info), undefined).body));
    try std.testing.expectEqual(?i64, @TypeOf(@as(@import("../codegen/entity.zig").Entity(infos, info), undefined).n));
    try std.testing.expectEqual(?i64, @TypeOf(@as(@import("../codegen/entity.zig").Entity(infos, info), undefined).nill_by_name));

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    // DDL: every Optional column is nullable, the plain Int is not.
    {
        var rows = try drv.query("PRAGMA table_info(nullable_row)", &.{});
        defer rows.deinit();
        var seen: usize = 0;
        while (rows.next()) |row| {
            const name = row.getText(1) orelse continue;
            const not_null = row.getInt(3) orelse 0;
            if (std.mem.eql(u8, name, "id")) continue;
            seen += 1;
            const expect_nullable = !std.mem.eql(u8, name, "required_n");
            try std.testing.expectEqual(!expect_nullable, not_null != 0);
        }
        if (rows.nextError()) |err| return err;
        try std.testing.expectEqual(@as(usize, 5), seen);
    }

    var client = client_mod.makeClient(infos, allocator, drv.asDriver());

    // A row with every Optional column NULL.
    var created_id: i64 = 0;
    {
        var b = try client.nullable_row.Create();
        defer b.deinit();
        // A bare `null` literal, not `@as(?T, null)`: the natural spelling, and
        // the one that used to fail to compile with a message naming
        // `@TypeOf(null)` — which is what "Optional does not resolve NULL"
        // turned out to be.
        _ = try b.setFieldValue("body", null);
        _ = try b.setFieldValue("n", null);
        _ = try b.setFieldValue("t2", @as(?[]const u8, null)); // the explicit form still works
        _ = try b.setFieldValue("required_n", @as(i64, 1));
        _ = try b.setFieldValue("nill_by_name", null); // Nillable() takes a bare null too
        var e = try b.Save();
        created_id = e.id;
        client.nullable_row.deinitRow(&e);
    }
    {
        var q = client.nullable_row.Query();
        defer q.deinit();
        _ = try q.Where(.{client.nullable_row.predicates.idEQ(.{ .int = created_id })});
        var row = (try q.First()) orelse return error.NoRow;
        defer client.nullable_row.deinitRow(&row);
        // The three Optional columns came back as NULL, not as the default and
        // not as an error.
        try std.testing.expectEqual(@as(?[]const u8, null), row.body);
        try std.testing.expectEqual(@as(?i64, null), row.n);
        try std.testing.expectEqual(@as(?[]const u8, null), row.t2);
        try std.testing.expectEqual(@as(i64, 1), row.required_n);
        try std.testing.expectEqual(@as(?i64, null), row.nill_by_name);
    }
}

test "setFieldValue accepts the documented value shapes" {
    // The accepted set was undocumented and only partly exercised: no test in
    // `zig build test` ever set a float field (only an example compiled one),
    // and nothing set a JSON field through the update path. Both are pinned
    // here, together with the create/update asymmetry that turned out to be an
    // accident — update rejected `std.json.Value` while create accepted it.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Payload = struct { kind: []const u8 };
    const ShapeRow = Schema("ShapeRow", .{
        // No explicit `id`: the graph injects the autoincrement primary key,
        // and declaring one by hand would make it a plain NOT NULL column.
        .fields = &.{
            field.Bool("flag"),
            field.Int("count"),
            field.Float("price"),
            field.String("name"),
            field.Enum("status", &.{ "active", "archived" }),
            field.JSON("payload", Payload),
            field.JSONValue("raw"),
            field.Int("maybe").Optional(),
        },
    });
    const info = comptime fromSchema(ShapeRow);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    var client = client_mod.makeClient(infos, allocator, drv.asDriver());

    var created_id: i64 = 0;
    {
        var b = try client.shape_row.Create();
        defer b.deinit();
        _ = try b.setFieldValue("flag", true);
        _ = try b.setFieldValue("count", 7); // comptime_int → Int
        _ = try b.setFieldValue("price", 19.5); // comptime_float → Float
        _ = try b.setFieldValue("name", "literal"); // *const [N:0]u8
        _ = try b.setFieldValue("status", "active"); // enum tag string
        _ = try b.setFieldValue("payload", Payload{ .kind = "struct" }); // JSON struct
        _ = try b.setFieldValue("raw", std.json.Value{ .integer = 1 }); // JSONValue → std.json.Value
        _ = try b.setFieldValue("maybe", @as(?i64, null)); // NULL
        var e = try b.Save();
        created_id = e.id;
        client.shape_row.deinitRow(&e);
    }
    {
        // The rows the docs promise, read back.
        var q = client.shape_row.Query();
        defer q.deinit();
        var rows = try q.All();
        defer client.shape_row.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expect(rows.items[0].flag);
        try std.testing.expectEqual(@as(i64, 7), rows.items[0].count);
        try std.testing.expectEqual(@as(f64, 19.5), rows.items[0].price);
        try std.testing.expectEqualStrings("literal", rows.items[0].name);
        try std.testing.expectEqualStrings("active", rows.items[0].status);
        try std.testing.expectEqual(@as(?i64, null), rows.items[0].maybe);
    }

    // Update path: float, a JSON struct, and — the asymmetry that was fixed —
    // `std.json.Value`, which only the create path used to accept.
    {
        var u = client.shape_row.Update();
        defer u.deinit();
        _ = try u.setFieldValue("price", @as(f64, 20.25)); // f64 (not comptime)
        _ = try u.setFieldValue("payload", Payload{ .kind = "updated" });
        _ = try u.Where(.{client.shape_row.predicates.idEQ(.{ .int = created_id })});
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }
    // A `field.JSONValue` column takes the untyped union — this is the pair the
    // create and update builders used to disagree about (update rejected it).
    {
        var u = client.shape_row.Update();
        defer u.deinit();
        _ = try u.setFieldValue("raw", std.json.Value{ .string = "untyped" });
        _ = try u.Where(.{client.shape_row.predicates.idEQ(.{ .int = created_id })});
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var q = client.shape_row.Query();
        defer q.deinit();
        var rows = try q.All();
        defer client.shape_row.deinitRows(&rows);
        try std.testing.expectEqual(@as(f64, 20.25), rows.items[0].price);
    }

    // A slice value for a string field, and the create path's `std.json.Value`
    // (which the docs promise), so both builders agree on the JSON column.
    {
        const name_slice: []const u8 = "from-slice";
        var b = try client.shape_row.Create();
        defer b.deinit();
        _ = try b.setFieldValue("flag", false);
        _ = try b.setFieldValue("count", @as(i64, 1));
        _ = try b.setFieldValue("price", @as(f64, 1.0));
        _ = try b.setFieldValue("name", name_slice);
        _ = try b.setFieldValue("status", "archived"); // string literal → Enum
        _ = try b.setFieldValue("payload", Payload{ .kind = "created-untyped" });
        _ = try b.setFieldValue("raw", std.json.Value{ .integer = 3 });
        var e = try b.Save();
        client.shape_row.deinitRow(&e);
    }
}

test "Where accepts every documented shape, on every builder" {
    // The contract used to live in five copies of the same switch, and the
    // copies had already drifted from the compile error they were meant to
    // enforce (it listed four shapes and omitted all the pointer forms). This
    // test pins all seven shapes — including the pointer forms, which had no
    // coverage anywhere — so narrowing `Where` fails here instead of in a
    // consumer's build.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const sql_mod = @import("../sql/builder.zig");

    const ShapeItem = Schema("ShapeItem", .{
        .fields = &.{ field.Int("id"), field.Int("n") },
    });
    const info = comptime fromSchema(ShapeItem);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    var client = client_mod.makeClient(infos, allocator, drv.asDriver());
    const preds = client.shape_item.predicates;

    // Each closure gets a fresh builder and applies one shape. `expect` is the
    // number of predicates the builder must end up holding.
    const Case = struct { name: []const u8, apply: *const fn (*@TypeOf(client.shape_item.Query())) anyerror!void, expect: usize };
    _ = Case;

    // 1. a single predicate (union value)
    {
        var q = client.shape_item.Query();
        defer q.deinit();
        _ = try q.Where(preds.idEQ(.{ .int = 1 }));
        try std.testing.expectEqual(@as(usize, 1), q.predicates.items.len);
    }
    // 2. a pointer to one
    {
        var q = client.shape_item.Query();
        defer q.deinit();
        const p = preds.idEQ(.{ .int = 1 });
        _ = try q.Where(&p);
        try std.testing.expectEqual(@as(usize, 1), q.predicates.items.len);
    }
    // 3. a tuple value
    {
        var q = client.shape_item.Query();
        defer q.deinit();
        _ = try q.Where(.{ preds.idEQ(.{ .int = 1 }), preds.nEQ(.{ .int = 2 }) });
        try std.testing.expectEqual(@as(usize, 2), q.predicates.items.len);
    }
    // 4. a pointer to a tuple — the `&.{...}` literal form
    {
        var q = client.shape_item.Query();
        defer q.deinit();
        _ = try q.Where(&.{ preds.idEQ(.{ .int = 1 }), preds.nEQ(.{ .int = 2 }) });
        try std.testing.expectEqual(@as(usize, 2), q.predicates.items.len);
    }
    // 5. an array value
    {
        var q = client.shape_item.Query();
        defer q.deinit();
        const arr = [_]sql_mod.Predicate{ preds.idEQ(.{ .int = 1 }), preds.nEQ(.{ .int = 2 }) };
        _ = try q.Where(arr);
        try std.testing.expectEqual(@as(usize, 2), q.predicates.items.len);
    }
    // 6. a pointer to an array
    {
        var q = client.shape_item.Query();
        defer q.deinit();
        const arr = [_]sql_mod.Predicate{ preds.idEQ(.{ .int = 1 }), preds.nEQ(.{ .int = 2 }) };
        _ = try q.Where(&arr);
        try std.testing.expectEqual(@as(usize, 2), q.predicates.items.len);
    }
    // 7. a slice
    {
        var q = client.shape_item.Query();
        defer q.deinit();
        const slice = [_]sql_mod.Predicate{ preds.idEQ(.{ .int = 1 }), preds.nEQ(.{ .int = 2 }) };
        _ = try q.Where(slice[0..]);
        try std.testing.expectEqual(@as(usize, 2), q.predicates.items.len);
    }
    // (A pointer *to* a slice is deliberately not a shape: `for` over the
    // pointer is not indexable, so it has never compiled — see the table on
    // `sql.appendPredicates`.)

    // The same shapes must reach the mutation builders, which each delegate to
    // the same helper: a narrowing there would be invisible from a query test.
    {
        var u = client.shape_item.Update();
        defer u.deinit();
        _ = try u.Where(&.{preds.idEQ(.{ .int = 1 })});
        _ = try u.Where(preds.nEQ(.{ .int = 2 }));
        try std.testing.expectEqual(@as(usize, 2), u.predicates.items.len);
    }
    {
        var d = client.shape_item.Delete();
        defer d.deinit();
        _ = try d.Where(&.{preds.idEQ(.{ .int = 1 })});
        _ = try d.Where(preds.nEQ(.{ .int = 2 }));
        try std.testing.expectEqual(@as(usize, 2), d.predicates.items.len);
    }
    {
        var bd = try client.shape_item.BulkDelete();
        defer bd.deinit();
        _ = try bd.Where(&.{preds.idEQ(.{ .int = 1 })});
        _ = try bd.Where(preds.nEQ(.{ .int = 2 }));
        try std.testing.expectEqual(@as(usize, 2), bd.b.groups.items[0].items.len);
    }
}

test "Where and crud_helpers support dynamic []sql.Predicate slices and single predicates" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const sql_mod = @import("../sql/builder.zig");

    const TaskItem = Schema("TaskItem", .{
        .table_name = "zigshop_task_item",
        .pk = "task_id",
        .fields = &.{
            field.Int("task_id"),
            field.String("status"),
            field.Int("user_id"),
        },
    });
    const info = comptime fromSchema(TaskItem);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);
    const preds = client.task_item.predicates;

    // Seed data
    var t1 = try create(client.task_item, .{ .status = "pending", .user_id = 10 });
    deinitEntity(infos, info, &t1, allocator);
    var t2 = try create(client.task_item, .{ .status = "completed", .user_id = 10 });
    deinitEntity(infos, info, &t2, allocator);
    var t3 = try create(client.task_item, .{ .status = "pending", .user_id = 20 });
    deinitEntity(infos, info, &t3, allocator);

    // 1. Dynamic ArrayList of predicates
    var dyn_preds = std.array_list.Managed(sql_mod.Predicate).init(allocator);
    defer dyn_preds.deinit();

    // Dynamically append status = "pending"
    try dyn_preds.append(preds.statusEQ(.{ .string = "pending" }));
    // Dynamically append user_id = 10
    try dyn_preds.append(preds.user_idEQ(.{ .int = 10 }));

    // Test QueryBuilder.Where with dynamic slice []const sql.Predicate
    var q = client.task_item.Query();
    defer q.deinit();
    _ = try q.Where(dyn_preds.items);
    const rows = try q.All();
    defer deinitRows(infos, info, rows, allocator);
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);

    // Test crud_helpers.paginatedWithOptions with dynamic slice []const sql.Predicate
    var page_res = try paginatedWithOptions(client.task_item, dyn_preds.items, .{}, 1, 10);
    defer page_res.deinit(infos, info, allocator);
    try std.testing.expectEqual(@as(usize, 1), page_res.items.items.len);
    try std.testing.expectEqual(@as(i64, 1), page_res.total);

    // 2. Single predicate directly passed to Where
    const single_res = try all(client.task_item, preds.statusEQ(.{ .string = "completed" }));
    defer deinitRows(infos, info, single_res, allocator);
    try std.testing.expectEqual(@as(usize, 1), single_res.items.len);
}

test "crud_helpers: paginated/cursorPage avoid integer overflow, honor StorageKey sorting, support narrow int cursors, and deinit idempotently" {
    const Schema = @import("../core/schema.zig").Schema;
    const field = @import("../core/field.zig");
    const fromSchema = graph_mod.fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const allocator = std.testing.allocator;
    const RankedItem = Schema("RankedItem", .{
        .fields = &.{
            field.Int("rankScore").StorageKey("rank_score"),
            field.String("label"),
        },
    });
    const info = comptime fromSchema(RankedItem);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);

    var a = try create(client.ranked_item, .{ .rankScore = 10, .label = "low" });
    deinitEntity(infos, info, &a, allocator);
    var b = try create(client.ranked_item, .{ .rankScore = 30, .label = "high" });
    deinitEntity(infos, info, &b, allocator);
    var c = try create(client.ranked_item, .{ .rankScore = 20, .label = "mid" });
    deinitEntity(infos, info, &c, allocator);

    // 1. paginated / paginatedWithOptions must not overflow on extreme page/page_size.
    var p_big = try paginated(client.ranked_item, .{}, std.math.maxInt(usize), std.math.maxInt(usize));
    try std.testing.expectEqual(@as(usize, 0), p_big.items.items.len);
    try std.testing.expectEqual(@as(i64, 3), p_big.total);
    try std.testing.expectEqual(@as(usize, 1), p_big.total_pages);
    // Double deinit must be a safe no-op.
    p_big.deinit(infos, info, allocator);
    p_big.deinit(infos, info, allocator);

    // 2. paginatedWithOptions and latest must resolve StorageKey for ORDER BY.
    var p_sorted = try paginatedWithOptions(client.ranked_item, .{}, .{ .sort_col = "rankScore", .desc = true }, 1, 2);
    defer p_sorted.deinit(infos, info, allocator);
    try std.testing.expectEqual(@as(usize, 2), p_sorted.items.items.len);
    try std.testing.expectEqual(@as(i64, 30), p_sorted.items.items[0].rankScore);
    try std.testing.expectEqual(@as(i64, 20), p_sorted.items.items[1].rankScore);

    var top = (try latest(client.ranked_item, .{}, "rankScore")) orelse return error.ExpectedRow;
    defer deinitEntity(infos, info, &top, allocator);
    try std.testing.expectEqual(@as(i64, 30), top.rankScore);

    // 3. cursorPage with custom StorageKey must resolve column name for ORDER BY,
    //    not overflow when limit == maxInt(usize), and deinit idempotently.
    var cp1 = try cursorPage(client.ranked_item, .{}, .{ .cursor_col = "rankScore" }, 2);
    try std.testing.expect(cp1.has_more);
    try std.testing.expectEqual(@as(?i64, 20), cp1.next_cursor);
    try std.testing.expectEqual(@as(i64, 10), cp1.items.items[0].rankScore);
    try std.testing.expectEqual(@as(i64, 20), cp1.items.items[1].rankScore);
    // Double deinit must be a safe no-op.
    cp1.deinit(infos, info, allocator);
    cp1.deinit(infos, info, allocator);

    var cp_big = try cursorPage(client.ranked_item, .{}, .{ .cursor_col = "rankScore", .after = @as(i64, 20) }, std.math.maxInt(usize));
    defer cp_big.deinit(infos, info, allocator);
    try std.testing.expect(!cp_big.has_more);
    try std.testing.expectEqual(@as(usize, 1), cp_big.items.items.len);
    try std.testing.expectEqual(@as(?i64, 30), cp_big.next_cursor);

    // 4. getEntityCursorVal handles narrow/wide integer fields without returning null or panicking.
    const Narrow = struct { score: i16, big: u64 };
    const narrow = Narrow{ .score = -42, .big = std.math.maxInt(u64) };
    try std.testing.expectEqual(@as(?i64, -42), getEntityCursorVal(Narrow, &narrow, "score"));
    try std.testing.expectEqual(@as(?i64, null), getEntityCursorVal(Narrow, &narrow, "big"));
}

test "crud_helpers: withTx on entity accessor preserves interceptors and privacy context" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const intercept = @import("../runtime/intercept.zig");
    const privacy = @import("../privacy/policy.zig");

    const TenantDoc = Schema("TenantDoc", .{
        .fields = &.{
            field.Int("tenant_id"),
            field.String("title"),
        },
        .policy = .{
            .rules = &.{
                privacy.Filter(struct {
                    const allow_all = sql_builder.Raw("1 = 1");
                    const deny_all = sql_builder.Raw("1 = 0");
                    fn filter(ctx: privacy.PrivacyContext) ?*const anyopaque {
                        // Require privacy_ctx.user_id == 42 to see rows; if
                        // withTx dropped privacy_ctx, user_id would be null
                        // and `1 = 0` would filter out every row.
                        return if (ctx.user_id == 42) @ptrCast(&allow_all) else @ptrCast(&deny_all);
                    }
                }.filter),
            },
        },
    });
    const info = comptime fromSchema(TenantDoc);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);

    var root = client_mod.makeClient(infos, allocator, driver);
    defer client_mod.DeinitClient(infos, &root);

    // Seed rows belonging to two tenants before registering the tenant interceptor.
    {
        var d1 = try create(root.tenant_doc.withContext(.{ .user_id = 42 }), .{ .tenant_id = 1, .title = "t1-secret" });
        defer deinitEntity(infos, info, &d1, allocator);
        var d2 = try create(root.tenant_doc.withContext(.{ .user_id = 42 }), .{ .tenant_id = 2, .title = "t2-secret" });
        defer deinitEntity(infos, info, &d2, allocator);
    }

    const TenantScope = struct {
        fn run(_: ?*anyopaque, q: *intercept.QueryView) anyerror!void {
            try q.whereEq("tenant_id", .{ .int = 1 });
        }
    };
    try client_mod.UseInterceptor(infos, &root, .{ .intercept = TenantScope.run });

    const scoped_accessor = root.tenant_doc.withContext(.{ .user_id = 42 });
    const Tx = client_mod.TxClient(infos);

    const CheckTx = struct {
        seen_count: *usize,
        pub fn run(self: @This(), tx: *Tx) !void {
            // Privacy filter requires `user_id == 42` (otherwise `1 = 0`),
            // and the interceptor restricts rows to `tenant_id = 1` (otherwise 2 rows).
            var rows = try all(tx.client.tenant_doc, .{});
            defer deinitRows(infos, info, &rows, allocator);
            self.seen_count.* = rows.items.len;
            if (rows.items.len != 1 or !std.mem.eql(u8, rows.items[0].title, "t1-secret")) {
                return error.TenantLeak;
            }
        }
    };
    var seen_count: usize = 0;
    try withTx(scoped_accessor, CheckTx{ .seen_count = &seen_count });
    try std.testing.expectEqual(@as(usize, 1), seen_count);
}

test "crud_helpers: increment and updateWithVersion quote SQL reserved-word column names" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const ReservedItem = Schema("ReservedItem", .{
        .fields = &.{
            field.Int("order").Default(1),
            field.Int("check").Default(1),
        },
    });
    const info = comptime fromSchema(ReservedItem);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);

    const client = client_mod.makeClient(infos, allocator, driver);
    var created = try create(client.reserved_item, .{ .order = 10, .check = 1 });
    defer deinitEntity(infos, info, &created, allocator);
    const id_pred = client.reserved_item.predicates.idEQ(.{ .int = created.id });

    try std.testing.expectEqual(@as(usize, 1), try increment(client.reserved_item, "order", 5, .{id_pred}));
    try std.testing.expectEqual(@as(usize, 1), try updateWithVersion(client.reserved_item, .{ .order = 20 }, .{id_pred}, "check", 1));

    var fetched = (try first(client.reserved_item, .{id_pred})) orelse return error.ExpectedRow;
    defer deinitEntity(infos, info, &fetched, allocator);
    try std.testing.expectEqual(@as(i64, 20), fetched.order);
    try std.testing.expectEqual(@as(i64, 2), fetched.check);

    // Passing `version_field` inside `values` must not emit a duplicate SET,
    // and an invalid `version_field` returns `error.InvalidVersionColumn`
    // rather than failing to compile.
    try std.testing.expectEqual(@as(usize, 1), try updateWithVersion(client.reserved_item, .{ .order = 25, .check = 2 }, .{id_pred}, "check", 2));
    try std.testing.expectError(error.InvalidVersionColumn, updateWithVersion(client.reserved_item, .{ .order = 30 }, .{id_pred}, "no_such_col", 1));

    // Empty `findByIds` short-circuits to an empty list rather than `EmptyInValues`.
    var empty = try findByIds(client.reserved_item, allocator, &.{});
    defer client.reserved_item.deinitRows(&empty);
    try std.testing.expectEqual(@as(usize, 0), empty.items.len);

    // `withTx` accepts wrapper structs carrying `.client` (like StoreEnv/PooledEnv)
    // and pointers to them.
    const Wrapper = struct { client: @TypeOf(client) };
    var wrap = Wrapper{ .client = client };
    var ran = false;
    const Cb = struct {
        ran: *bool,
        pub fn exec(self: @This(), _: anytype) !void {
            self.ran.* = true;
        }
    };
    try withTx(&wrap, Cb{ .ran = &ran });
    try std.testing.expect(ran);
}

test "Pass 28 crud_helpers: parseSortOptions accepts string literals" {
    const opts = try parseSortOptions("created_at");
    try std.testing.expectEqualStrings("created_at", opts.sort_col.?);
    try std.testing.expect(!opts.desc);
}

test "crud_helpers: paginatedWithOptions, latest, and cursorPage do not double-map StorageKey chains" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    // StorageKey chain: Zig field `a` -> column `b`, Zig field `b` -> column `c`.
    // Double-mapping `a -> b -> c` sorts by `b`'s column `c` instead of `a`'s column `b`.
    const ChainRow = Schema("ChainRow", .{
        .fields = &.{
            field.Int("a").StorageKey("b"),
            field.Int("b").StorageKey("c"),
        },
    });
    const info = comptime fromSchema(ChainRow);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);

    const client = client_mod.makeClient(infos, allocator, driver);
    // Give `a` and `b` opposite orderings so sorting by `a` vs `b` is unmistakable:
    // row 1: a=10, b=300
    // row 2: a=20, b=200
    // row 3: a=30, b=100
    {
        var r1 = try create(client.chain_row, .{ .a = 10, .b = 300 });
        defer deinitEntity(infos, info, &r1, allocator);
        var r2 = try create(client.chain_row, .{ .a = 20, .b = 200 });
        defer deinitEntity(infos, info, &r2, allocator);
        var r3 = try create(client.chain_row, .{ .a = 30, .b = 100 });
        defer deinitEntity(infos, info, &r3, allocator);
    }

    // 1. `paginatedWithOptions` sorting by `"a"` ASC must yield a = [10, 20, 30].
    {
        var page = try paginatedWithOptions(client.chain_row, .{}, .{ .sort_col = "a", .desc = false }, 1, 10);
        defer deinitRows(infos, info, &page.items, allocator);
        try std.testing.expectEqual(@as(usize, 3), page.items.items.len);
        try std.testing.expectEqual(@as(i64, 10), page.items.items[0].a);
        try std.testing.expectEqual(@as(i64, 20), page.items.items[1].a);
        try std.testing.expectEqual(@as(i64, 30), page.items.items[2].a);
    }

    // 2. `latest` sorting by `"a"` DESC must return a = 30 (not a = 10 which has b = 300).
    {
        var row = (try latest(client.chain_row, .{}, "a")) orelse return error.ExpectedRow;
        defer deinitEntity(infos, info, &row, allocator);
        try std.testing.expectEqual(@as(i64, 30), row.a);
    }

    // 3. `cursorPage` on `"a"` ASC with `after = 10` must filter column `b > 10` AND
    //    order by column `b` ASC, yielding a = [20, 30] with next_cursor = 30.
    {
        var cp = try cursorPage(client.chain_row, .{}, .{ .cursor_col = "a", .after = @as(i64, 10), .desc = false }, 10);
        defer deinitRows(infos, info, &cp.items, allocator);
        try std.testing.expectEqual(@as(usize, 2), cp.items.items.len);
        try std.testing.expectEqual(@as(i64, 20), cp.items.items[0].a);
        try std.testing.expectEqual(@as(i64, 30), cp.items.items[1].a);
        try std.testing.expectEqual(@as(?i64, 30), cp.next_cursor);
    }
}

test "crud_helpers: cursorPage compiles and paginates read-only view entities" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const ViewSource = Schema("ViewSource", .{
        .fields = &.{
            field.String("label"),
        },
    });
    const ViewSummary = Schema("ViewSummary", .{
        .view = true,
        .view_sql = "SELECT id, label FROM view_source",
        .fields = &.{
            field.String("label"),
        },
    });
    const infos = &[_]graph_mod.TypeInfo{
        comptime fromSchema(ViewSource),
        comptime fromSchema(ViewSummary),
    };

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);

    inline for (.{ "first", "second", "third" }) |lbl| {
        var row = try create(client.view_source, .{ .label = lbl });
        deinitEntity(infos, infos[0], &row, allocator);
    }

    // Page 1 over the read-only view entity.
    var p1 = try cursorPage(client.view_summary, .{}, .{}, 2);
    defer p1.deinit(infos, infos[1], allocator);
    try std.testing.expectEqual(@as(usize, 2), p1.items.items.len);
    try std.testing.expect(p1.has_more);
    try std.testing.expectEqual(@as(?i64, 2), p1.next_cursor);
    try std.testing.expectEqualStrings("first", p1.items.items[0].label);
    try std.testing.expectEqualStrings("second", p1.items.items[1].label);

    // Page 2 resumes from p1.next_cursor.
    var p2 = try cursorPage(client.view_summary, .{}, .{ .after = p1.next_cursor }, 2);
    defer p2.deinit(infos, infos[1], allocator);
    try std.testing.expectEqual(@as(usize, 1), p2.items.items.len);
    try std.testing.expect(!p2.has_more);
    try std.testing.expectEqual(@as(?i64, 3), p2.next_cursor);
    try std.testing.expectEqualStrings("third", p2.items.items[0].label);
}

test "crud_helpers: cursorPage defaults cursor_col to custom pk field" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const PushEvent = Schema("PushEvent", .{
        .pk = "push_id",
        .fields = &.{
            field.Int("push_id"),
            field.String("payload"),
        },
    });
    const info = comptime fromSchema(PushEvent);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);

    inline for (1..4) |idx| {
        var row = try create(client.push_event, .{ .push_id = @as(i64, @intCast(idx * 10)), .payload = "evt" });
        deinitEntity(infos, info, &row, allocator);
    }

    // Default CursorOptions{} resolves cursor_col to `push_id` automatically.
    var p1 = try cursorPage(client.push_event, .{}, CursorOptions{}, 2);
    defer p1.deinit(infos, info, allocator);
    try std.testing.expectEqual(@as(usize, 2), p1.items.items.len);
    try std.testing.expect(p1.has_more);
    try std.testing.expectEqual(@as(?i64, 20), p1.next_cursor);
    try std.testing.expectEqual(@as(i64, 10), p1.items.items[0].push_id);
    try std.testing.expectEqual(@as(i64, 20), p1.items.items[1].push_id);

    var p2 = try cursorPage(client.push_event, .{}, CursorOptions{ .after = p1.next_cursor }, 2);
    defer p2.deinit(infos, info, allocator);
    try std.testing.expectEqual(@as(usize, 1), p2.items.items.len);
    try std.testing.expect(!p2.has_more);
    try std.testing.expectEqual(@as(?i64, 30), p2.next_cursor);
    try std.testing.expectEqual(@as(i64, 30), p2.items.items[0].push_id);
}

test "crud_helpers: get and findByIds support UUID/String primary keys" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const UuidEntity = Schema("UuidEntity", .{
        .pk = "uuid_id",
        .fields = &.{
            field.UUID("uuid_id"),
            field.String("name"),
        },
    });
    const info = comptime fromSchema(UuidEntity);
    const infos = &[_]graph_mod.TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const driver = drv.asDriver();
    try migrate.migrateSchema(allocator, driver, infos);
    const client = client_mod.makeClient(infos, allocator, driver);

    {
        var r1 = try create(client.uuid_entity, .{ .uuid_id = "550e8400-e29b-41d4-a716-446655440001", .name = "alpha" });
        defer deinitEntity(infos, info, &r1, allocator);
        var r2 = try create(client.uuid_entity, .{ .uuid_id = "550e8400-e29b-41d4-a716-446655440002", .name = "beta" });
        defer deinitEntity(infos, info, &r2, allocator);
        var r3 = try create(client.uuid_entity, .{ .uuid_id = "550e8400-e29b-41d4-a716-446655440003", .name = "gamma" });
        defer deinitEntity(infos, info, &r3, allocator);
    }

    // get by UUID PK
    var got = try get(client.uuid_entity, "550e8400-e29b-41d4-a716-446655440002");
    defer if (got) |*e| deinitEntity(infos, info, e, allocator);
    try std.testing.expect(got != null);
    try std.testing.expectEqualStrings("beta", got.?.name);

    var missing = try get(client.uuid_entity, "550e8400-e29b-41d4-a716-446655449999");
    defer if (missing) |*e| deinitEntity(infos, info, e, allocator);
    try std.testing.expect(missing == null);

    // findByIds by UUID PK slice
    const found = try findByIds(client.uuid_entity, allocator, &.{
        "550e8400-e29b-41d4-a716-446655440001",
        "550e8400-e29b-41d4-a716-446655440003",
    });
    defer deinitRows(infos, info, found, allocator);
    try std.testing.expectEqual(@as(usize, 2), found.items.len);

    // Empty slice short-circuits cleanly
    var empty = try findByIds(client.uuid_entity, allocator, &.{});
    defer client.uuid_entity.deinitRows(&empty);
    try std.testing.expectEqual(@as(usize, 0), empty.items.len);
}
