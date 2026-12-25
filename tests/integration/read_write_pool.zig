//! PostgreSQL primary + replica E2E for `ReadWritePool` / `PoolSet` (issue #7).
//!
//! Requires a streaming standby (compose `postgres` + `postgres-replica`):
//!
//!   docker compose up -d
//!   PG_DSN="host=127.0.0.1 port=5434 dbname=zent_test user=postgres password=postgres" \
//!   PG_REPLICA_DSN="host=127.0.0.1 port=5433 dbname=zent_test user=postgres password=postgres" \
//!   zig build test-integration
//!
//! Cases that need a dead replica set `PG_REPLICA_DOWN=1` after
//! `docker compose stop postgres-replica`. Without that env they skip.
//! Without a reachable standby every test in this file skips — CI without a
//! replica stays green.

const std = @import("std");
const zent = @import("zent");

const PostgresDriver = zent.sql_postgres.PostgresDriver;
const ConnPool = zent.sql_pool.ConnPool;
const ReadWritePool = zent.sql_read_write_pool.ReadWritePool;
const PoolSet = zent.shard.PoolSet;
const StringShardRouter = zent.shard.StringShardRouter;
const testing = std.testing;

fn sleepMs(ms: u64) void {
    var req = std.c.timespec{
        .sec = @intCast(ms / std.time.ms_per_s),
        .nsec = @intCast((ms % std.time.ms_per_s) * std.time.ns_per_ms),
    };
    _ = std.c.nanosleep(&req, null);
}

fn skipIfNoServer(e: anyerror) anyerror!void {
    switch (e) {
        error.PostgresConnectFailed, error.SkipZigTest => {
            std.log.warn("RW/PG integration skipped: {s}", .{@errorName(e)});
            return error.SkipZigTest;
        },
        else => return e,
    }
}

fn primaryDsn(allocator: std.mem.Allocator) ![]u8 {
    if (std.process.Environ.getPosix(std.testing.environ, "SKIP_PG") != null) return error.SkipZigTest;
    if (std.process.Environ.getPosix(std.testing.environ, "PG_DSN")) |dsn| {
        return try allocator.dupe(u8, dsn);
    }
    // Compose primary is published on host **5434** (see compose.yaml header).
    return try allocator.dupe(u8, "host=127.0.0.1 port=5434 dbname=zent_test user=postgres password=postgres");
}

fn replicaDsn(allocator: std.mem.Allocator) ![]u8 {
    if (std.process.Environ.getPosix(std.testing.environ, "SKIP_PG") != null) return error.SkipZigTest;
    if (std.process.Environ.getPosix(std.testing.environ, "PG_REPLICA_DSN")) |dsn| {
        return try allocator.dupe(u8, dsn);
    }
    return try allocator.dupe(u8, "host=127.0.0.1 port=5433 dbname=zent_test user=postgres password=postgres");
}

fn isInRecovery(drv: zent.sql_driver.Driver) !bool {
    var rows = try drv.query("SELECT pg_is_in_recovery()", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    if (rows.nextError()) |e| return e;
    if (row.getBool(0)) |b| return b;
    if (row.getText(0)) |t| {
        return std.mem.eql(u8, t, "t") or std.mem.eql(u8, t, "true");
    }
    return error.UnexpectedNull;
}

fn connectWithDsn(ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror!PostgresDriver {
    const dsn: *const []const u8 = @ptrCast(@alignCast(ctx orelse return error.PostgresConnectFailed));
    return PostgresDriver.connect(allocator, dsn.*);
}

fn makePool(allocator: std.mem.Allocator, dsn: *const []const u8) !ConnPool(PostgresDriver) {
    return ConnPool(PostgresDriver).init(allocator, .{
        .connect_ctx = @ptrCast(@constCast(dsn)),
        .connectCtx = connectWithDsn,
        .min_connections = 1,
        .max_connections = 2,
        .max_retries = 0,
        .health_check_on_borrow = false,
        .io = testing.io,
    }) catch |err| {
        try skipIfNoServer(err);
        unreachable;
    };
}

fn requireReplicaEnv() !void {
    const allocator = testing.allocator;
    const dsn = try replicaDsn(allocator);
    defer allocator.free(dsn);
    var probe = PostgresDriver.connect(allocator, dsn) catch return error.SkipZigTest;
    defer probe.close();
    if (!try isInRecovery(probe.asDriver())) {
        std.log.warn("RW/PG: port/DSN is not a standby (pg_is_in_recovery=false); skip", .{});
        return error.SkipZigTest;
    }
}

test "RW/PG: write primary, read replica, sticky, readYourWrites" {
    const allocator = testing.allocator;
    try requireReplicaEnv();

    const p_dsn_buf = try primaryDsn(allocator);
    defer allocator.free(p_dsn_buf);
    const r_dsn_buf = try replicaDsn(allocator);
    defer allocator.free(r_dsn_buf);
    const p_dsn: []const u8 = p_dsn_buf;
    const r_dsn: []const u8 = r_dsn_buf;

    var primary = try makePool(allocator, &p_dsn);
    defer primary.deinit();
    var replica = try makePool(allocator, &r_dsn);
    defer replica.deinit();

    const reads = [_]*ConnPool(PostgresDriver){&replica};
    var rw = try ReadWritePool(PostgresDriver).init(allocator, &primary, &reads, .{ .sticky_ms = 0 });
    defer rw.deinit();

    const write_drv = rw.write();
    try testing.expect(!(try isInRecovery(write_drv)));

    _ = try write_drv.exec("DROP TABLE IF EXISTS rw_e2e", &.{});
    defer _ = write_drv.exec("DROP TABLE IF EXISTS rw_e2e", &.{}) catch {};
    _ = try write_drv.exec(
        "CREATE TABLE rw_e2e (id BIGSERIAL PRIMARY KEY, note TEXT NOT NULL)",
        &.{},
    );
    _ = try write_drv.exec("INSERT INTO rw_e2e (note) VALUES ($1)", &.{.{ .string = "from-primary" }});

    var seen = false;
    var attempt: usize = 0;
    while (attempt < 50) : (attempt += 1) {
        const read_drv = try rw.read();
        try testing.expect(try isInRecovery(read_drv));
        var rows = read_drv.query("SELECT note FROM rw_e2e WHERE note = $1", &.{.{ .string = "from-primary" }}) catch {
            sleepMs(100);
            continue;
        };
        defer rows.deinit();
        if (rows.next() != null) {
            if (rows.nextError()) |e| return e;
            seen = true;
            break;
        }
        if (rows.nextError()) |e| return e;
        sleepMs(100);
    }
    try testing.expect(seen);

    var rw_sticky = try ReadWritePool(PostgresDriver).init(allocator, &primary, &reads, .{ .sticky_ms = 60_000 });
    defer rw_sticky.deinit();
    rw_sticky.noteWrite();
    try testing.expect(rw_sticky.isSticky());
    try testing.expect(!(try isInRecovery(try rw_sticky.read())));
    try testing.expect(!(try isInRecovery(rw_sticky.readYourWrites())));
}

test "RW/PG: lsn wait lets a replica read see the write" {
    const allocator = testing.allocator;
    try requireReplicaEnv();

    const p_dsn_buf = try primaryDsn(allocator);
    defer allocator.free(p_dsn_buf);
    const r_dsn_buf = try replicaDsn(allocator);
    defer allocator.free(r_dsn_buf);
    const p_dsn: []const u8 = p_dsn_buf;
    const r_dsn: []const u8 = r_dsn_buf;

    var primary = try makePool(allocator, &p_dsn);
    defer primary.deinit();
    var replica = try makePool(allocator, &r_dsn);
    defer replica.deinit();

    const reads = [_]*ConnPool(PostgresDriver){&replica};
    var rw = try ReadWritePool(PostgresDriver).init(allocator, &primary, &reads, .{
        .sticky_ms = 0,
        .lsn_wait_ms = 5_000,
    });
    defer rw.deinit();

    const write_drv = rw.write();
    _ = try write_drv.exec("DROP TABLE IF EXISTS rw_lsn_e2e", &.{});
    defer _ = write_drv.exec("DROP TABLE IF EXISTS rw_lsn_e2e", &.{}) catch {};
    _ = try write_drv.exec(
        "CREATE TABLE rw_lsn_e2e (id BIGSERIAL PRIMARY KEY, note TEXT NOT NULL)",
        &.{},
    );
    _ = try write_drv.exec("INSERT INTO rw_lsn_e2e (note) VALUES ($1)", &.{.{ .string = "lsn-seen" }});
    rw.noteWrite();

    const read_drv = try rw.read();
    try testing.expect(try isInRecovery(read_drv));
    var rows = try read_drv.query("SELECT note FROM rw_lsn_e2e WHERE note = $1", &.{.{ .string = "lsn-seen" }});
    defer rows.deinit();
    try testing.expect(rows.next() != null);
    if (rows.nextError()) |e| return e;
}

test "RW/PG: circuit fallback_primary and fail" {
    const allocator = testing.allocator;
    try requireReplicaEnv();

    const p_dsn_buf = try primaryDsn(allocator);
    defer allocator.free(p_dsn_buf);
    const r_dsn_buf = try replicaDsn(allocator);
    defer allocator.free(r_dsn_buf);
    const p_dsn: []const u8 = p_dsn_buf;
    const r_dsn: []const u8 = r_dsn_buf;

    var primary = try makePool(allocator, &p_dsn);
    defer primary.deinit();
    var replica = try makePool(allocator, &r_dsn);
    defer replica.deinit();

    const reads = [_]*ConnPool(PostgresDriver){&replica};

    {
        var rw = try ReadWritePool(PostgresDriver).init(allocator, &primary, &reads, .{
            .sticky_ms = 0,
            .on_replica_error = .fallback_primary,
            .circuit_failures = 1,
            .circuit_cooldown_ms = 60_000,
        });
        defer rw.deinit();
        rw.noteReplicaFailure(0);
        try testing.expect(rw.isReplicaUnhealthy(0));
        const d = try rw.read();
        try testing.expect(!(try isInRecovery(d)));
    }

    {
        var rw = try ReadWritePool(PostgresDriver).init(allocator, &primary, &reads, .{
            .sticky_ms = 0,
            .on_replica_error = .fail,
            .circuit_failures = 1,
            .circuit_cooldown_ms = 60_000,
        });
        defer rw.deinit();
        rw.noteReplicaFailure(0);
        try testing.expectError(error.ReplicaUnavailable, rw.read());
        try testing.expect(!(try isInRecovery(rw.readYourWrites())));
    }
}

test "RW/PG: probeReplicas after docker stop postgres-replica (PG_REPLICA_DOWN=1)" {
    // Opens pools against a live standby, stops the compose service, then
    // expects probeReplicas to trip and fallback_primary to serve the primary.
    // Requires docker on PATH and compose file at the repo root.
    if (std.process.Environ.getPosix(std.testing.environ, "PG_REPLICA_DOWN") == null) {
        return error.SkipZigTest;
    }
    const allocator = testing.allocator;
    try requireReplicaEnv();

    const p_dsn_buf = try primaryDsn(allocator);
    defer allocator.free(p_dsn_buf);
    const r_dsn_buf = try replicaDsn(allocator);
    defer allocator.free(r_dsn_buf);
    const p_dsn: []const u8 = p_dsn_buf;
    const r_dsn: []const u8 = r_dsn_buf;

    var primary = try makePool(allocator, &p_dsn);
    defer primary.deinit();
    var replica = try makePool(allocator, &r_dsn);
    defer replica.deinit();

    const reads = [_]*ConnPool(PostgresDriver){&replica};
    var rw = try ReadWritePool(PostgresDriver).init(allocator, &primary, &reads, .{
        .sticky_ms = 0,
        .on_replica_error = .fallback_primary,
        .circuit_failures = 1,
        .circuit_cooldown_ms = 60_000,
    });
    defer rw.deinit();

    var child = std.process.spawn(testing.io, .{
        .argv = &.{ "docker", "compose", "stop", "postgres-replica" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return error.SkipZigTest;
    const term = child.wait(testing.io) catch return error.SkipZigTest;
    switch (term) {
        .exited => |code| if (code != 0) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }
    defer {
        if (std.process.spawn(testing.io, .{
            .argv = &.{ "docker", "compose", "start", "postgres-replica" },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        })) |restart_child| {
            var rc = restart_child;
            _ = rc.wait(testing.io) catch {};
        } else |_| {}
    }
    // Let the kernel drop the sockets; a single ping may still race.
    sleepMs(500);
    rw.probeReplicas();
    try testing.expect(rw.isReplicaUnhealthy(0));
    try testing.expect(!(try isInRecovery(try rw.read())));
}

test "PoolSet/PG: tripped shard is isolated (no cross-shard fallback)" {
    const allocator = testing.allocator;
    if (std.process.Environ.getPosix(std.testing.environ, "SKIP_PG") != null) return error.SkipZigTest;

    const p_dsn_buf = try primaryDsn(allocator);
    defer allocator.free(p_dsn_buf);
    const p_dsn: []const u8 = p_dsn_buf;

    var p0 = try makePool(allocator, &p_dsn);
    defer p0.deinit();
    var p1 = try makePool(allocator, &p_dsn);
    defer p1.deinit();

    const pools_arr = [_]*ConnPool(PostgresDriver){ &p0, &p1 };
    var set = try PoolSet(PostgresDriver).init(allocator, 2, &pools_arr, .{
        .circuit_failures = 1,
        .circuit_cooldown_ms = 60_000,
    });
    defer set.deinit();

    var router = try StringShardRouter.init(allocator, 2);
    defer router.deinit();
    try router.assign("shard-a", 0);
    try router.assign("shard-b", 1);

    set.noteShardFailure(0);
    try testing.expectError(error.ShardUnavailable, set.driverForKey(&router, "shard-a"));
    _ = try set.driverForKey(&router, "shard-b");
}
