//! Connection pool demo.
//!
//! Shows how to replace a single SQLite connection with a warmed-up,
//! health-checked pool and pass it transparently to `Client.makeClient`.
//!
//! Build and run:
//!   zig build run-pool

const std = @import("std");
const zent = @import("zent");

const SQLiteDriver = zent.sql_sqlite.SQLiteDriver;
const ConnPool = zent.sql_pool.ConnPool;
const buildGraph = zent.codegen.graph.buildGraph;
const Client = zent.codegen.client;
const migrate = zent.sql_schema;

const User = @import("schema.zig").User;

/// A pool keeps several connections open, and every `:memory:` open creates
/// its own private database — tables migrated through one connection are
/// invisible to the next, so with `min_connections = 2` this demo only ran
/// when the pool's LIFO borrow happened to hand back the migrating connection.
/// A shared-cache URI (`file:…?mode=memory&cache=shared`) cannot rescue it:
/// zent's `SQLiteDriver.open` calls `sqlite3_open` without `SQLITE_OPEN_URI`
/// (and nothing enables `SQLITE_CONFIG_URI`), so URI filenames are not
/// honored. Every connection therefore opens the same real file.
const db_path = "zentpool-demo.db";

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    const graph = comptime buildGraph(&.{User});
    const user_info = graph.types[0];
    const infos = &[_]zent.codegen.graph.TypeInfo{user_info};

    // A leftover file from an earlier run would carry its rows into this one
    // (the `Only()` below expects exactly one user), so start empty and remove
    // the file on the way out. This defer is declared before the pool's, so
    // it runs after `pool.deinit()` has closed every connection. (`std.c.unlink`
    // because the demo links libc and needs no `Io` just to remove a file.)
    _ = std.c.unlink(db_path);
    defer _ = std.c.unlink(db_path);

    // Production-shaped options (non-zero max_wait_ms) with a small demo size,
    // plus the Prometheus bridge so /metrics wiring is visible in one place.
    var bridge = zent.sql_pool_metrics.Bridge{};
    var opts = ConnPool(SQLiteDriver).Options.productionRecommended();
    opts.connect = struct {
        fn f(a: std.mem.Allocator) !SQLiteDriver {
            return SQLiteDriver.open(a, db_path);
        }
    }.f;
    opts.min_connections = 2;
    opts.max_connections = 4;
    opts.metrics = bridge.metrics(ConnPool(SQLiteDriver).Metrics);
    var pool = try ConnPool(SQLiteDriver).init(allocator, opts);
    defer pool.deinit();

    // Migrate using the pooled driver.
    try migrate.migrateSchema(allocator, pool.asDriver(), infos);
    std.debug.print("Tables created via pooled driver.\n", .{});

    // The generated client accepts the pooled driver transparently.
    var client = Client.makeClient(infos, allocator, pool.asDriver());

    var b = try client.user.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "Alice");
    _ = try b.setFieldValue("age", 30);
    var alice = try b.Save();
    defer client.user.deinitRow(&alice);
    std.debug.print("Created user: id={d}, name={s}, age={d}\n", .{ alice.id, alice.name, alice.age });

    var q = client.user.Query();
    defer q.deinit();
    var found = try q.Only();
    defer client.user.deinitRow(&found);
    std.debug.print("Queried user: id={d}, name={s}, age={d}\n", .{ found.id, found.name, found.age });

    // Timer-shaped maintenance (BEST_PRACTICES §5f): one pass over idles —
    // ping drops dead sockets, reap drops ones idle longer than the cap
    // (keeping `min_connections` — #10), ensureMin refills after a failed
    // ping/lifetime eviction left the pool under the floor.
    // `pingIdleConnections` is budgeted to `available.len` (v0.99.2 / #9); a
    // healthy pool returns immediately.
    const healthy = pool.pingIdleConnections();
    const reaped = pool.reapIdleConnections(3600);
    const warmed = try pool.ensureMinConnections();
    std.debug.print("Maintenance: healthy_idle={d} reaped={d} warmed={d}\n", .{ healthy, reaped, warmed });

    // `stats()` rather than the internal lists: it takes the mutex, and the
    // unlocked read this example used to do is a data race.
    const st = pool.stats();
    std.debug.print("Pool: total={d} in_use={d} available={d} waiters={d} exhausted={d}\n", .{
        st.total, st.in_use, st.available, st.waiters, st.exhausted_total,
    });

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try bridge.writePrometheus(&aw.writer, "demo", st);
    const sample = aw.writer.buffered();
    std.debug.print("Prometheus sample ({d} bytes):\n{s}", .{ sample.len, sample });
}
