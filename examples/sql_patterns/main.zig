//! Runnable SQL patterns by intent — copy the one that matches your task.
//!
//!   zig build run-sql-patterns
//!
//! Each block names the intent in a comment, uses the canonical zent API, and
//! asserts the outcome. See `docs/AI_SQL_CONTRACT.md` §7 for the golden index
//! and `docs/BEST_PRACTICES.md` for the full decision tables.

const std = @import("std");
const zent = @import("zent");

const field = zent.core.field;
const Schema = zent.core.schema.Schema;
const buildGraph = zent.codegen.graph.buildGraph;
const client_mod = zent.codegen.client;
const migrate = zent.sql_schema;
const SQLiteDriver = zent.sql_sqlite.SQLiteDriver;
const ConnPool = zent.sql_pool.ConnPool;
const sql = zent.sql;
const sql_driver = zent.sql_driver;

const Doc = Schema("PatternDoc", .{
    .fields = &.{
        field.Int("tenant_id"),
        field.String("title"),
        field.Int("score"),
    },
});
const graph = buildGraph(&.{Doc});
const infos = graph.types;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    // Hold a `Lease` on one pooled connection: the recommended production
    // shape for a request. One in-memory SQLite DB lives on one connection,
    // and Lease.asDriver() is what updates `QueryStats` (driver.zig).
    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .max_wait_ms = 2000,
        .health_check_on_borrow = false,
        .statement_cache = true,
        .reset_session_on_release = false,
    });
    defer pool.deinit();
    var lease = try pool.lease();
    defer lease.release();
    const drv = lease.asDriver();
    try migrate.migrateSchema(allocator, drv, infos);

    var client = client_mod.makeClient(infos, allocator, drv);
    defer client_mod.DeinitClient(infos, &client);

    // Seed two tenants *before* registering the interceptor so both tenant ids
    // can be written; afterwards tenant_id is injected/filled from ctx.
    var seed = try client.pattern_doc.Create();
    defer seed.deinit();
    _ = try seed.setFieldValue("tenant_id", 1);
    _ = try seed.setFieldValue("title", "alpha");
    _ = try seed.setFieldValue("score", 10);
    var doc1 = try seed.Save();
    defer client.pattern_doc.deinitRow(&doc1);

    var seed2 = try client.pattern_doc.Create();
    defer seed2.deinit();
    _ = try seed2.setFieldValue("tenant_id", 2);
    _ = try seed2.setFieldValue("title", "beta");
    _ = try seed2.setFieldValue("score", 20);
    var doc2 = try seed2.Save();
    defer client.pattern_doc.deinitRow(&doc2);

    // Intent 1: automatically scope every query/update/delete to the current tenant.
    // Golden: examples/interceptor/main.zig:23
    var tenant: i64 = 1;
    try client_mod.UseInterceptor(infos, &client, .{
        .ctx = &tenant,
        .intercept = struct {
            fn f(ctx: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
                const id: *i64 = @ptrCast(@alignCast(ctx.?));
                try view.whereEq("tenant_id", .{ .int = id.* });
            }
        }.f,
    });
    var count_q = client.pattern_doc.Query();
    defer count_q.deinit();
    if (try count_q.Count() != 1) return error.PatternFailed;

    // Intent 2: declarative query options instead of a long builder chain.
    // Golden: src/codegen/query.zig (QueryBuilder.apply / QueryOptions)
    var q = client.pattern_doc.Query();
    defer q.deinit();
    try q.apply(zent.codegen.QueryOptions{
        .where = &.{sql.GT("score", .{ .int = 0 })},
        .order_by = &.{sql.OrderAsc("title")},
        .limit = 10,
    });
    var rows = try q.All();
    defer q.deinitRows(&rows);
    if (rows.items.len != 1 or !std.mem.eql(u8, rows.items[0].title, "alpha")) return error.PatternFailed;

    // Intent 3: portable raw SQL with bound args + the tenant/privacy scope chain.
    // Golden: tests/integration/postgres.zig:2739, docs/BEST_PRACTICES.md §5
    var scope = try zent.scope.forClient(infos, "PatternDoc", &client.pattern_doc, .{ .alias = "d" });
    defer scope.deinit();
    var rendered = try sql_driver_checkRender(drv.dialect(), allocator);
    defer rendered.deinit(allocator);
    const stmt = try zent.scope.withClause(scope, allocator, rendered.sql, true);
    defer allocator.free(stmt);
    var args = std.array_list.Managed(sql.Value).init(allocator);
    defer args.deinit();
    try args.appendSlice(rendered.args);
    try args.appendSlice(scope.args);
    var raw_rows = try drv.query(stmt, args.items);
    defer raw_rows.deinit();
    if (raw_rows.next() == null) return error.PatternFailed;
    if (raw_rows.next() != null) return error.PatternFailed;
    if (raw_rows.nextError()) |err| return err;

    // Intent 4: transaction with per-request QueryStats (and windowed paged total).
    // Golden: src/codegen/client.zig:717, src/codegen/query.zig:2743
    var stats: sql_driver.QueryStats = .{};
    var ctx: sql_driver.ExecutionContext = .{ .stats = &stats };
    var tx = try client_mod.beginTxCtx(infos, client, &ctx);
    defer tx.deinit();
    var create = try tx.client.pattern_doc.Create();
    defer create.deinit();
    _ = try create.setFieldValue("title", "gamma");
    _ = try create.setFieldValue("score", 30);
    var created = try create.Save();
    defer tx.client.pattern_doc.deinitRow(&created);
    try tx.commit();
    if (stats.tx_commit != 1) return error.PatternFailed;

    var pq = client.pattern_doc.Query();
    defer pq.deinit();
    var page = try pq.paged(1, 10);
    defer page.deinit();
    if (page.total != 2 or page.items.items.len != 2) return error.PatternFailed;
}

fn sql_driver_checkRender(d: zent.sql_dialect.Dialect, allocator: std.mem.Allocator) !zent.sql_statement.Rendered {
    return zent.sql_statement.render(
        d,
        allocator,
        "SELECT d.title FROM pattern_doc d WHERE d.score >= ?",
        &.{.{ .int = 10 }},
    );
}
