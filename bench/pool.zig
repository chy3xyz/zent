const std = @import("std");
const main = @import("main.zig");
const zent = @import("zent");

const Benchmark = main.Benchmark;
const Result = main.Result;
const SQLiteDriver = zent.sql_sqlite.SQLiteDriver;
const ConnPool = zent.sql_pool.ConnPool;
const driver = zent.sql_driver;
const Dialect = zent.base.dialect.Dialect;
const Value = zent.base.value.Value;

const PoolCtx = struct {
    pool: *ConnPool(SQLiteDriver),
};

fn openInMemory(allocator: std.mem.Allocator) !SQLiteDriver {
    return SQLiteDriver.open(allocator, ":memory:");
}

fn benchBorrowRelease(allocator: std.mem.Allocator, io: std.Io) !Result {
    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = openInMemory,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = true,
    });
    defer pool.deinit();

    // One-shot correctness check: a borrowed connection must be usable.
    {
        const c = try pool.borrow();
        defer pool.release(c);
        try c.ping();
    }

    var ctx = PoolCtx{ .pool = &pool };
    return main.runForCtx(io, std.time.ns_per_s, &ctx, struct {
        fn body(ptr: *anyopaque) !void {
            const c: *PoolCtx = @ptrCast(@alignCast(ptr));
            const conn = try c.pool.borrow();
            c.pool.release(conn);
        }
    }.body);
}

fn benchBorrowReleaseNoHealthCheck(allocator: std.mem.Allocator, io: std.Io) !Result {
    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = openInMemory,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
    });
    defer pool.deinit();

    // One-shot correctness check: a borrowed connection must be usable.
    {
        const c = try pool.borrow();
        defer pool.release(c);
        try c.ping();
    }

    var ctx = PoolCtx{ .pool = &pool };
    return main.runForCtx(io, std.time.ns_per_s, &ctx, struct {
        fn body(ptr: *anyopaque) !void {
            const c: *PoolCtx = @ptrCast(@alignCast(ptr));
            const conn = try c.pool.borrow();
            c.pool.release(conn);
        }
    }.body);
}

// ---------------------------------------------------------------------------
// Issue #6 acceptance: 30 concurrent borrowers / 12 slots.
//
// A stub driver keeps the measurement on the pool (queue + wake), not on
// SQLite. `:memory:` cannot be shared across connections anyway.
// ---------------------------------------------------------------------------

const concurrent_workers: usize = 30;
const concurrent_slots: usize = 12;
const concurrent_rounds: usize = 40;
const concurrent_hold_ms: i64 = 2;
const concurrent_wait_ms: u32 = 2_000;

/// Minimal pooled driver: ping succeeds, everything else is unused.
/// A non-zero-sized field keeps `PooledEntry` alignment high enough for
/// `@fieldParentPtr("conn", …)` inside `ConnPool.release` (an empty struct
/// is align-1 and trips that cast under ReleaseFast).
const StubDriver = struct {
    _pad: u64 = 0,

    pub fn asDriver(self: *StubDriver) driver.Driver {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn close(_: *StubDriver) void {}

    fn connect(_: ?*anyopaque, _: std.mem.Allocator) anyerror!StubDriver {
        return .{};
    }

    fn exec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
        return .{ .rows_affected = 0, .last_insert_id = null };
    }
    fn query(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
        return error.DriverFailed;
    }
    fn beginTx(_: *anyopaque) driver.Error!driver.Tx {
        return error.DriverFailed;
    }
    fn beginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
        return error.DriverFailed;
    }
    fn closeV(_: *anyopaque) void {}
    fn dialect(_: *anyopaque) Dialect {
        return .sqlite;
    }
    fn ping(_: *anyopaque) driver.Error!void {}
    fn inTransaction(_: *anyopaque) bool {
        return false;
    }

    const vtable = driver.Driver.VTable{
        .exec = exec,
        .query = query,
        .beginTx = beginTx,
        .close = closeV,
        .dialect = dialect,
        .ping = ping,
        .inTransaction = inTransaction,
        .beginSavepoint = beginSavepoint,
    };
};

const StubPool = ConnPool(StubDriver);

fn holdMs(ms: i64) void {
    const start = driver.monotonicNs();
    const target_ns: i64 = ms * std.time.ns_per_ms;
    while (driver.monotonicNs() - start < target_ns) {
        std.Thread.yield() catch {};
    }
}

const ConcurrentStats = struct {
    exhausted: std.atomic.Value(u64) = .init(0),
    wait_timeout: std.atomic.Value(u64) = .init(0),
    other_err: std.atomic.Value(u64) = .init(0),
    ok: std.atomic.Value(u64) = .init(0),
    wait_ms_sum: std.atomic.Value(u64) = .init(0),
    wait_ms_max: std.atomic.Value(u64) = .init(0),
    /// Fixed sample for a crude p99 (last N successful waits).
    sample_i: std.atomic.Value(usize) = .init(0),
    sample: [256]std.atomic.Value(u32) = @splat(.init(0)),

    fn onBorrow(ctx: ?*anyopaque, wait_ms: u32) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        _ = self.ok.fetchAdd(1, .monotonic);
        _ = self.wait_ms_sum.fetchAdd(wait_ms, .monotonic);
        var cur = self.wait_ms_max.load(.monotonic);
        while (wait_ms > cur) {
            if (self.wait_ms_max.cmpxchgWeak(cur, wait_ms, .monotonic, .monotonic)) |now| {
                cur = now;
            } else break;
        }
        const i = self.sample_i.fetchAdd(1, .monotonic) % self.sample.len;
        self.sample[i].store(wait_ms, .monotonic);
    }

    fn onError(ctx: ?*anyopaque, err: anyerror) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        if (err == error.PoolExhausted) {
            _ = self.exhausted.fetchAdd(1, .monotonic);
        } else if (err == error.PoolWaitTimeout) {
            _ = self.wait_timeout.fetchAdd(1, .monotonic);
        } else {
            _ = self.other_err.fetchAdd(1, .monotonic);
        }
    }

    fn p99WaitMs(self: *const @This()) u32 {
        // Explicit `usize` avoids Zig 0.17 narrowing `@min(usize, 256)` to a
        // 9-bit integer where `n * 99` overflows (256 * 99 = 25344 > 511).
        const n: usize = @min(self.sample_i.load(.monotonic), self.sample.len);
        if (n == 0) return 0;
        var tmp: [256]u32 = undefined;
        for (0..n) |i| tmp[i] = self.sample[i].load(.monotonic);
        std.mem.sort(u32, tmp[0..n], {}, std.sort.asc(u32));
        const idx = @min(n - 1, (n * 99) / 100);
        return tmp[idx];
    }
};

const Worker = struct {
    pool: *StubPool,
    rounds: usize,
    hold_ms: i64,

    fn run(self: *@This()) void {
        var i: usize = 0;
        while (i < self.rounds) : (i += 1) {
            const conn = self.pool.borrow() catch continue;
            holdMs(self.hold_ms);
            self.pool.release(conn);
        }
    }
};

/// Issue #6: 30 workers × 12 slots with `max_wait_ms=2000` must not see
/// `PoolExhausted` — they queue and complete. Fails the suite if any exhaust.
fn benchConcurrentWait30x12(allocator: std.mem.Allocator, io: std.Io) !Result {
    _ = io;
    var stats = ConcurrentStats{};

    var pool = try StubPool.init(allocator, .{
        .connect_ctx = null,
        .connectCtx = StubDriver.connect,
        .min_connections = concurrent_slots,
        .max_connections = concurrent_slots,
        .health_check_on_borrow = false,
        .max_wait_ms = concurrent_wait_ms,
        .max_retries = 0,
        .metrics = .{
            .context = &stats,
            .onBorrow = ConcurrentStats.onBorrow,
            .onError = ConcurrentStats.onError,
        },
    });
    defer pool.deinit();

    const started_ns = driver.monotonicNs();
    var workers: [concurrent_workers]Worker = undefined;
    var threads: [concurrent_workers]std.Thread = undefined;
    var spawned: usize = 0;
    errdefer for (threads[0..spawned]) |*t| t.join();
    for (&workers, &threads) |*w, *t| {
        w.* = .{
            .pool = &pool,
            .rounds = concurrent_rounds,
            .hold_ms = concurrent_hold_ms,
        };
        t.* = try std.Thread.spawn(.{}, Worker.run, .{w});
        spawned += 1;
    }
    for (threads[0..spawned]) |*t| t.join();
    const elapsed_ns_raw = @max(driver.monotonicNs() - started_ns, 1);
    const elapsed_ms = @divTrunc(elapsed_ns_raw, std.time.ns_per_ms);

    const exhausted = stats.exhausted.load(.monotonic);
    const wait_timeout = stats.wait_timeout.load(.monotonic);
    const other = stats.other_err.load(.monotonic);
    const ok = stats.ok.load(.monotonic);
    const max_wait = stats.wait_ms_max.load(.monotonic);
    const p99 = stats.p99WaitMs();
    const pool_exhausted = pool.stats().exhausted_total;

    std.debug.print(
        "  #6 wait 30x12: ok={d} exhausted={d} wait_timeout={d} other={d} pool.exhausted_total={d} max_wait_ms={d} p99_wait_ms={d} wall_ms={d}\n",
        .{ ok, exhausted, wait_timeout, other, pool_exhausted, max_wait, p99, elapsed_ms },
    );

    if (exhausted != 0 or pool_exhausted != 0) return error.PoolExhaustedUnderWait;
    if (wait_timeout != 0) return error.PoolWaitTimeoutUnderBudget;
    if (other != 0) return error.UnexpectedPoolError;
    if (ok != concurrent_workers * concurrent_rounds) return error.MissingSuccessfulBorrows;
    if (max_wait > concurrent_wait_ms) return error.WaitExceededBudget;

    return .{
        .iterations = ok,
        .elapsed_ns = @intCast(elapsed_ns_raw),
    };
}

/// Contrast: same 30×12 storm with `max_wait_ms=0` hits the fail-fast cliff
/// (some `PoolExhausted`). Documents why production wants the wait preset.
fn benchConcurrentNoblockCliff(allocator: std.mem.Allocator, io: std.Io) !Result {
    _ = io;
    var stats = ConcurrentStats{};

    var pool = try StubPool.init(allocator, .{
        .connect_ctx = null,
        .connectCtx = StubDriver.connect,
        .min_connections = concurrent_slots,
        .max_connections = concurrent_slots,
        .health_check_on_borrow = false,
        .max_wait_ms = 0,
        .max_retries = 0,
        .metrics = .{
            .context = &stats,
            .onBorrow = ConcurrentStats.onBorrow,
            .onError = ConcurrentStats.onError,
        },
    });
    defer pool.deinit();

    // Hold every slot so the storm cannot sneak through on scheduling luck.
    // Borrow without metrics noise: temporarily clear hooks for the setup.
    pool.options.metrics = .{};
    var held: [concurrent_slots]*StubDriver = undefined;
    var held_count: usize = 0;
    defer for (held[0..held_count]) |c| pool.release(c);
    for (&held) |*slot| {
        slot.* = try pool.borrow();
        held_count += 1;
    }
    pool.options.metrics = .{
        .context = &stats,
        .onBorrow = ConcurrentStats.onBorrow,
        .onError = ConcurrentStats.onError,
    };

    const started_ns = driver.monotonicNs();
    var workers: [concurrent_workers]Worker = undefined;
    var threads: [concurrent_workers]std.Thread = undefined;
    var spawned: usize = 0;
    errdefer for (threads[0..spawned]) |*t| t.join();
    for (&workers, &threads) |*w, *t| {
        // One attempt each while slots are held → expect PoolExhausted.
        w.* = .{ .pool = &pool, .rounds = 1, .hold_ms = 0 };
        t.* = try std.Thread.spawn(.{}, Worker.run, .{w});
        spawned += 1;
    }
    for (threads[0..spawned]) |*t| t.join();
    const elapsed_ns_raw = @max(driver.monotonicNs() - started_ns, 1);
    const elapsed_ms = @divTrunc(elapsed_ns_raw, std.time.ns_per_ms);

    for (held[0..held_count]) |c| pool.release(c);
    held_count = 0;

    const exhausted = stats.exhausted.load(.monotonic);
    const ok = stats.ok.load(.monotonic);
    std.debug.print(
        "  #6 noblock cliff: ok={d} exhausted={d} pool.exhausted_total={d} wall_ms={d}\n",
        .{ ok, exhausted, pool.stats().exhausted_total, elapsed_ms },
    );

    // Every worker should have failed: slots were all held.
    if (exhausted < concurrent_workers) return error.ExpectedPoolExhausted;
    if (ok != 0) return error.UnexpectedBorrowSuccess;

    return .{
        .iterations = exhausted,
        .elapsed_ns = @intCast(elapsed_ns_raw),
    };
}

pub const benchmarks: []const Benchmark = &[_]Benchmark{
    .{ .name = "pool/borrow_release", .run = benchBorrowRelease },
    .{ .name = "pool/borrow_release_no_health", .run = benchBorrowReleaseNoHealthCheck },
    .{ .name = "pool/concurrent_wait_30x12", .run = benchConcurrentWait30x12 },
    .{ .name = "pool/concurrent_noblock_cliff", .run = benchConcurrentNoblockCliff },
};
