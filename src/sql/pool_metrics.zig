//! Prometheus / OpenMetrics bridge for `ConnPool` stats and borrow timings.
//!
//! The pool already exposes `stats()` gauges and `Options.metrics` callbacks;
//! this module accumulates the callback side (wait histogram, error counters)
//! and renders a scrape-ready text exposition. Wire it once:
//!
//! ```zig
//! var bridge = zent.sql_pool_metrics.Bridge{};
//! var opts = ConnPool(D).Options.productionRecommended();
//! opts.connect = openFn;
//! opts.metrics = bridge.metrics(ConnPool(D).Metrics);
//! var pool = try ConnPool(D).init(allocator, opts);
//! // in /metrics:
//! var aw: std.Io.Writer.Allocating = .init(allocator);
//! defer aw.deinit();
//! try bridge.writePrometheus(&aw.writer, "write", pool.stats());
//! // serve aw.writer.buffered()
//! ```
//!
//! Compatible with zmodu `PrometheusMetrics` (or any text exposition scraper):
//! copy the bytes into the registry, or serve them directly.

const std = @import("std");

/// Upper bounds (ms) for the borrow-wait histogram. `+Inf` is implicit as the
/// last cumulative bucket. Matches common RED latency buckets for pool waits.
pub const wait_bucket_ms = [_]u32{ 5, 10, 25, 50, 100, 250, 500, 1_000, 2_000, 5_000 };

/// Extra Prometheus labels for a pool scrape (issue #7). `pool` is required;
/// `role` / `replica` / `shard` distinguish primary vs replica-N vs shard-N
/// when scraping a `ReadWritePool` or `PoolSet`.
pub const Labels = struct {
    pool: []const u8,
    /// `"primary"` / `"replica"` — omit when the pool is neither.
    role: ?[]const u8 = null,
    /// Replica index when `role == "replica"`.
    replica: ?usize = null,
    /// Shard index when scraping a `PoolSet` member.
    shard: ?usize = null,

    /// Write a Prometheus label value with `\`, `"`, and `\n` escaped per
    /// the OpenMetrics / Prometheus text exposition format.
    fn writeEscaped(w: *std.Io.Writer, value: []const u8) !void {
        for (value) |ch| {
            switch (ch) {
                '\\' => try w.writeAll("\\\\"),
                '"' => try w.writeAll("\\\""),
                '\n' => try w.writeAll("\\n"),
                else => try w.writeByte(ch),
            }
        }
    }

    /// Render `pool="…",role="…",…` into `buf`. Returns the written slice.
    pub fn render(self: Labels, buf: *[192]u8) ![]const u8 {
        var fbs = std.Io.Writer.fixed(buf);
        try fbs.writeAll("pool=\"");
        try writeEscaped(&fbs, self.pool);
        try fbs.writeByte('"');
        if (self.role) |r| {
            try fbs.writeAll(",role=\"");
            try writeEscaped(&fbs, r);
            try fbs.writeByte('"');
        }
        if (self.replica) |i| try fbs.print(",replica=\"{d}\"", .{i});
        if (self.shard) |i| try fbs.print(",shard=\"{d}\"", .{i});
        return fbs.buffered();
    }
};

/// Spin lock: metrics hooks must not need a pool `Io` (callbacks run outside
/// the pool mutex, often on the caller's thread).
const Lock = struct {
    inner: std.atomic.Mutex = .unlocked,
    fn lock(self: *@This()) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }
    fn unlock(self: *@This()) void {
        self.inner.unlock();
    }
};

pub const Bridge = struct {
    mutex: Lock = .{},
    borrow_total: u64 = 0,
    release_total: u64 = 0,
    wait_total: u64 = 0,
    error_total: u64 = 0,
    exhausted_total: u64 = 0,
    wait_timeout_total: u64 = 0,
    borrow_wait_ms_sum: u64 = 0,
    /// Cumulative counts per `wait_bucket_ms` entry, then one `+Inf` slot.
    wait_buckets: [wait_bucket_ms.len + 1]u64 = @splat(0),

    /// Build the pool's `Metrics` hooks pointing at this bridge. `MetricsT` is
    /// `ConnPool(D).Metrics` — each pool instantiation has its own type alias
    /// with the same shape.
    pub fn metrics(self: *Bridge, comptime MetricsT: type) MetricsT {
        return .{
            .onBorrow = struct {
                fn f(ctx: ?*anyopaque, wait_ms: u32) void {
                    const b: *Bridge = @ptrCast(@alignCast(ctx));
                    b.recordBorrow(wait_ms);
                }
            }.f,
            .onRelease = struct {
                fn f(ctx: ?*anyopaque) void {
                    const b: *Bridge = @ptrCast(@alignCast(ctx));
                    b.recordRelease();
                }
            }.f,
            .onWait = struct {
                fn f(ctx: ?*anyopaque) void {
                    const b: *Bridge = @ptrCast(@alignCast(ctx));
                    b.recordWait();
                }
            }.f,
            .onError = struct {
                fn f(ctx: ?*anyopaque, err: anyerror) void {
                    const b: *Bridge = @ptrCast(@alignCast(ctx));
                    b.recordError(err);
                }
            }.f,
            .context = self,
        };
    }

    fn recordBorrow(self: *Bridge, wait_ms: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.borrow_total += 1;
        self.borrow_wait_ms_sum += wait_ms;
        // Cumulative histogram: every bucket with le >= wait_ms counts this
        // observation (Prometheus convention).
        inline for (wait_bucket_ms, 0..) |bound, i| {
            if (wait_ms <= bound) self.wait_buckets[i] += 1;
        }
        self.wait_buckets[wait_bucket_ms.len] += 1;
    }

    fn recordRelease(self: *Bridge) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.release_total += 1;
    }

    fn recordWait(self: *Bridge) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.wait_total += 1;
    }

    fn recordError(self: *Bridge, err: anyerror) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.error_total += 1;
        if (err == error.PoolExhausted) self.exhausted_total += 1;
        if (err == error.PoolWaitTimeout) self.wait_timeout_total += 1;
    }

    /// Render OpenMetrics / Prometheus text for one named pool. `stats` is
    /// whatever `ConnPool(D).stats()` returns (duck-typed on the field names).
    pub fn writePrometheus(self: *Bridge, w: *std.Io.Writer, pool_name: []const u8, stats: anytype) !void {
        return self.writePrometheusLabeled(w, .{ .pool = pool_name }, stats);
    }

    /// Like `writePrometheus`, with optional `role` / `replica` / `shard` labels
    /// for a `ReadWritePool` or `PoolSet` member (issue #7).
    pub fn writePrometheusLabeled(self: *Bridge, w: *std.Io.Writer, labels: Labels, stats: anytype) !void {
        self.mutex.lock();
        const snap = .{
            .borrow_total = self.borrow_total,
            .release_total = self.release_total,
            .wait_total = self.wait_total,
            .error_total = self.error_total,
            .exhausted_total = self.exhausted_total,
            .wait_timeout_total = self.wait_timeout_total,
            .borrow_wait_ms_sum = self.borrow_wait_ms_sum,
            .wait_buckets = self.wait_buckets,
        };
        self.mutex.unlock();

        var lab_buf: [192]u8 = undefined;
        const lab = try labels.render(&lab_buf);

        try w.print("# HELP zent_pool_in_use Connections currently borrowed\n", .{});
        try w.print("# TYPE zent_pool_in_use gauge\n", .{});
        try w.print("zent_pool_in_use{{{s}}} {d}\n", .{ lab, stats.in_use });

        try w.print("# HELP zent_pool_available Idle connections ready to borrow\n", .{});
        try w.print("# TYPE zent_pool_available gauge\n", .{});
        try w.print("zent_pool_available{{{s}}} {d}\n", .{ lab, stats.available });

        try w.print("# HELP zent_pool_waiters Borrowers blocked on the pool condition\n", .{});
        try w.print("# TYPE zent_pool_waiters gauge\n", .{});
        try w.print("zent_pool_waiters{{{s}}} {d}\n", .{ lab, stats.waiters });

        try w.print("# HELP zent_pool_oldest_borrow_ms Age of the oldest outstanding borrow\n", .{});
        try w.print("# TYPE zent_pool_oldest_borrow_ms gauge\n", .{});
        try w.print("zent_pool_oldest_borrow_ms{{{s}}} {d}\n", .{ lab, stats.oldest_borrow_ms });

        // Prefer the live pool counter for exhausted (survives bridge reset);
        // also emit the bridge's onError-derived counter for wait-timeout split.
        try w.print("# HELP zent_pool_exhausted_total Borrows that gave up (pool counter)\n", .{});
        try w.print("# TYPE zent_pool_exhausted_total counter\n", .{});
        try w.print("zent_pool_exhausted_total{{{s}}} {d}\n", .{ lab, stats.exhausted_total });

        try w.print("# HELP zent_pool_borrow_total Successful borrows observed by the bridge\n", .{});
        try w.print("# TYPE zent_pool_borrow_total counter\n", .{});
        try w.print("zent_pool_borrow_total{{{s}}} {d}\n", .{ lab, snap.borrow_total });

        try w.print("# HELP zent_pool_release_total Releases observed by the bridge\n", .{});
        try w.print("# TYPE zent_pool_release_total counter\n", .{});
        try w.print("zent_pool_release_total{{{s}}} {d}\n", .{ lab, snap.release_total });

        try w.print("# HELP zent_pool_wait_total Times a borrower parked (max_wait_ms > 0)\n", .{});
        try w.print("# TYPE zent_pool_wait_total counter\n", .{});
        try w.print("zent_pool_wait_total{{{s}}} {d}\n", .{ lab, snap.wait_total });

        try w.print("# HELP zent_pool_error_total Borrow failures by kind\n", .{});
        try w.print("# TYPE zent_pool_error_total counter\n", .{});
        try w.print("zent_pool_error_total{{{s},kind=\"exhausted\"}} {d}\n", .{ lab, snap.exhausted_total });
        try w.print("zent_pool_error_total{{{s},kind=\"wait_timeout\"}} {d}\n", .{ lab, snap.wait_timeout_total });
        try w.print("zent_pool_error_total{{{s},kind=\"other\"}} {d}\n", .{
            lab,
            snap.error_total -| (snap.exhausted_total + snap.wait_timeout_total),
        });

        try w.print("# HELP zent_pool_borrow_wait_ms Borrow wait latency\n", .{});
        try w.print("# TYPE zent_pool_borrow_wait_ms histogram\n", .{});
        inline for (wait_bucket_ms, 0..) |bound, i| {
            try w.print(
                "zent_pool_borrow_wait_ms_bucket{{{s},le=\"{d}\"}} {d}\n",
                .{ lab, bound, snap.wait_buckets[i] },
            );
        }
        try w.print(
            "zent_pool_borrow_wait_ms_bucket{{{s},le=\"+Inf\"}} {d}\n",
            .{ lab, snap.wait_buckets[wait_bucket_ms.len] },
        );
        try w.print(
            "zent_pool_borrow_wait_ms_sum{{{s}}} {d}\n",
            .{ lab, snap.borrow_wait_ms_sum },
        );
        try w.print(
            "zent_pool_borrow_wait_ms_count{{{s}}} {d}\n",
            .{ lab, snap.borrow_total },
        );
    }
};

const testing = std.testing;

test "Bridge records borrow wait buckets and renders prometheus text" {
    var bridge = Bridge{};
    const MetricsT = struct {
        onBorrow: ?*const fn (ctx: ?*anyopaque, wait_ms: u32) void = null,
        onRelease: ?*const fn (ctx: ?*anyopaque) void = null,
        onWait: ?*const fn (ctx: ?*anyopaque) void = null,
        onError: ?*const fn (ctx: ?*anyopaque, err: anyerror) void = null,
        onSlowQuery: ?*const fn (ctx: ?*anyopaque, sql: []const u8, elapsed_ms: u64) void = null,
        context: ?*anyopaque = null,
    };
    const m = bridge.metrics(MetricsT);
    m.onBorrow.?(m.context, 0);
    m.onBorrow.?(m.context, 30);
    m.onBorrow.?(m.context, 3_000);
    m.onRelease.?(m.context);
    m.onError.?(m.context, error.PoolExhausted);
    m.onError.?(m.context, error.PoolWaitTimeout);

    const FakeStats = struct {
        in_use: usize = 2,
        available: usize = 1,
        waiters: usize = 0,
        exhausted_total: u64 = 9,
        oldest_borrow_ms: i64 = 1500,
    };

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try bridge.writePrometheus(&aw.writer, "write", FakeStats{});
    const text = aw.writer.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_in_use{pool=\"write\"} 2") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_exhausted_total{pool=\"write\"} 9") != null);
    try testing.expect(std.mem.indexOf(u8, text, "kind=\"exhausted\"} 1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "kind=\"wait_timeout\"} 1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_borrow_wait_ms_count{pool=\"write\"} 3") != null);

    var aw2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw2.deinit();
    try bridge.writePrometheusLabeled(&aw2.writer, .{
        .pool = "app",
        .role = "replica",
        .replica = 1,
        .shard = 2,
    }, FakeStats{});
    const labeled = aw2.writer.buffered();
    try testing.expect(std.mem.indexOf(u8, labeled, "pool=\"app\",role=\"replica\",replica=\"1\",shard=\"2\"") != null);
}

test "Labels.render escapes quotes, backslashes, and newlines" {
    var buf: [192]u8 = undefined;
    const rendered = try (Labels{
        .pool = "a\"b\\c\nd",
        .role = "r\"1\nfake 1",
    }).render(&buf);
    try testing.expectEqualStrings(
        "pool=\"a\\\"b\\\\c\\nd\",role=\"r\\\"1\\nfake 1\"",
        rendered,
    );
}
