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

/// Upper bounds (ms) for the borrow-hold histogram (borrow to release).
/// `+Inf` is implicit. Starts at 1 ms because most statement-scoped borrows
/// are sub-millisecond; the long tail is where a leaked `Lease` shows up.
pub const hold_bucket_ms = [_]u32{ 1, 5, 10, 25, 50, 100, 250, 500, 1_000, 5_000 };

/// Upper bounds (ms) for the slow-query duration histogram. `+Inf` is implicit.
pub const slow_query_bucket_ms = [_]u32{ 10, 25, 50, 100, 250, 500, 1_000, 2_500, 5_000, 10_000 };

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

    /// Stream `pool="…",role="…",…` directly to `w` without a fixed buffer cap.
    pub fn writeTo(self: Labels, w: *std.Io.Writer) !void {
        try w.writeAll("pool=\"");
        try writeEscaped(w, self.pool);
        try w.writeByte('"');
        if (self.role) |r| {
            try w.writeAll(",role=\"");
            try writeEscaped(w, r);
            try w.writeByte('"');
        }
        if (self.replica) |i| try w.print(",replica=\"{d}\"", .{i});
        if (self.shard) |i| try w.print(",shard=\"{d}\"", .{i});
    }

    /// Render `pool="…",role="…",…` into `buf`. Returns the written slice.
    pub fn render(self: Labels, buf: *[192]u8) ![]const u8 {
        var fbs = std.Io.Writer.fixed(buf);
        try self.writeTo(&fbs);
        return fbs.buffered();
    }
};

/// Concrete snapshot of the `ConnPool(D).stats()` fields exported as
/// Prometheus gauges/counters. Because `ConnPool(D).Stats` is parameterized by
/// the driver type `D`, `from()` normalizes any pool's `stats()` result into
/// one uniform value for `ScrapeEntry` / `writePrometheusAll`.
pub const PoolStatsSnapshot = struct {
    in_use: usize = 0,
    available: usize = 0,
    waiters: usize = 0,
    exhausted_total: u64 = 0,
    oldest_borrow_ms: i64 = 0,
    ping_total: u64 = 0,
    last_health_check_age_ms: ?i64 = null,
    cache_hits: usize = 0,
    cache_misses: usize = 0,
    cache_taken_misses: usize = 0,
    cache_prepares: usize = 0,
    cache_evictions: usize = 0,
    cache_invalidations: usize = 0,
    cache_oversized_bypass: usize = 0,
    cache_uncached_inserts: usize = 0,

    pub fn from(stats: anytype) PoolStatsSnapshot {
        const T = @TypeOf(stats);
        return .{
            .in_use = stats.in_use,
            .available = stats.available,
            .waiters = stats.waiters,
            .exhausted_total = stats.exhausted_total,
            .oldest_borrow_ms = stats.oldest_borrow_ms,
            .ping_total = if (comptime @hasField(T, "ping_total")) stats.ping_total else 0,
            .last_health_check_age_ms = if (comptime @hasField(T, "last_health_check_age_ms")) stats.last_health_check_age_ms else null,
            .cache_hits = if (comptime @hasField(T, "cache_hits")) stats.cache_hits else 0,
            .cache_misses = if (comptime @hasField(T, "cache_misses")) stats.cache_misses else 0,
            .cache_taken_misses = if (comptime @hasField(T, "cache_taken_misses")) stats.cache_taken_misses else 0,
            .cache_prepares = if (comptime @hasField(T, "cache_prepares")) stats.cache_prepares else 0,
            .cache_evictions = if (comptime @hasField(T, "cache_evictions")) stats.cache_evictions else 0,
            .cache_invalidations = if (comptime @hasField(T, "cache_invalidations")) stats.cache_invalidations else 0,
            .cache_oversized_bypass = if (comptime @hasField(T, "cache_oversized_bypass")) stats.cache_oversized_bypass else 0,
            .cache_uncached_inserts = if (comptime @hasField(T, "cache_uncached_inserts")) stats.cache_uncached_inserts else 0,
        };
    }
};

/// One pool's bridge, label set, and live stats snapshot for multi-pool
/// OpenMetrics / Prometheus exposition via `writePrometheusAll`.
/// `bridge` must point to a runtime `var Bridge` (as required by `metrics()`).
pub const ScrapeEntry = struct {
    bridge: *const Bridge,
    labels: Labels,
    stats: PoolStatsSnapshot,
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
    /// Completed borrows observed through `Metrics.onBorrowHold`.
    hold_total: u64 = 0,
    hold_ms_sum: u64 = 0,
    /// Cumulative counts per `hold_bucket_ms` entry, then one `+Inf` slot.
    hold_buckets: [hold_bucket_ms.len + 1]u64 = @splat(0),
    slow_query_total: u64 = 0,
    slow_query_ms_sum: u64 = 0,
    /// Cumulative counts per `slow_query_bucket_ms` entry, then `+Inf`.
    slow_buckets: [slow_query_bucket_ms.len + 1]u64 = @splat(0),

    /// Build the pool's `Metrics` hooks pointing at this bridge. `MetricsT` is
    /// `ConnPool(D).Metrics` — each pool instantiation has its own type alias
    /// with the same shape.
    pub fn metrics(self: *Bridge, comptime MetricsT: type) MetricsT {
        var m: MetricsT = .{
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
        if (comptime @hasField(MetricsT, "onBorrowHold")) {
            m.onBorrowHold = struct {
                fn f(ctx: ?*anyopaque, hold_ms: u32) void {
                    const b: *Bridge = @ptrCast(@alignCast(ctx));
                    b.recordHold(hold_ms);
                }
            }.f;
        }
        if (comptime @hasField(MetricsT, "onSlowQuery")) {
            m.onSlowQuery = struct {
                fn f(ctx: ?*anyopaque, sql_text: []const u8, elapsed_ms: u64) void {
                    _ = sql_text;
                    const b: *Bridge = @ptrCast(@alignCast(ctx));
                    b.recordSlowQuery(elapsed_ms);
                }
            }.f;
        }
        return m;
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

    fn recordSlowQuery(self: *Bridge, elapsed_ms: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.slow_query_total += 1;
        self.slow_query_ms_sum += elapsed_ms;
        inline for (slow_query_bucket_ms, 0..) |bound, i| {
            if (elapsed_ms <= bound) self.slow_buckets[i] += 1;
        }
        self.slow_buckets[slow_query_bucket_ms.len] += 1;
    }

    fn recordHold(self: *Bridge, hold_ms: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.hold_total += 1;
        self.hold_ms_sum += hold_ms;
        inline for (hold_bucket_ms, 0..) |bound, i| {
            if (hold_ms <= bound) self.hold_buckets[i] += 1;
        }
        self.hold_buckets[hold_bucket_ms.len] += 1;
    }

    const Snapshot = struct {
        borrow_total: u64,
        release_total: u64,
        wait_total: u64,
        error_total: u64,
        exhausted_total: u64,
        wait_timeout_total: u64,
        borrow_wait_ms_sum: u64,
        wait_buckets: [wait_bucket_ms.len + 1]u64,
        hold_total: u64,
        hold_ms_sum: u64,
        hold_buckets: [hold_bucket_ms.len + 1]u64,
        slow_query_total: u64,
        slow_query_ms_sum: u64,
        slow_buckets: [slow_query_bucket_ms.len + 1]u64,
    };

    fn snapshot(self: *const Bridge) Snapshot {
        const mutex: *Lock = @constCast(&self.mutex);
        mutex.lock();
        defer mutex.unlock();
        return .{
            .borrow_total = self.borrow_total,
            .release_total = self.release_total,
            .wait_total = self.wait_total,
            .error_total = self.error_total,
            .exhausted_total = self.exhausted_total,
            .wait_timeout_total = self.wait_timeout_total,
            .borrow_wait_ms_sum = self.borrow_wait_ms_sum,
            .wait_buckets = self.wait_buckets,
            .hold_total = self.hold_total,
            .hold_ms_sum = self.hold_ms_sum,
            .hold_buckets = self.hold_buckets,
            .slow_query_total = self.slow_query_total,
            .slow_query_ms_sum = self.slow_query_ms_sum,
            .slow_buckets = self.slow_buckets,
        };
    }

    /// Render OpenMetrics / Prometheus text for one named pool. `stats` is
    /// whatever `ConnPool(D).stats()` returns (duck-typed on the field names).
    pub fn writePrometheus(self: *Bridge, w: *std.Io.Writer, pool_name: []const u8, stats: anytype) !void {
        return self.writePrometheusLabeled(w, .{ .pool = pool_name }, stats);
    }

    /// Like `writePrometheus`, with optional `role` / `replica` / `shard` labels
    /// for a `ReadWritePool` or `PoolSet` member (issue #7).
    pub fn writePrometheusLabeled(self: *Bridge, w: *std.Io.Writer, labels: Labels, stats: anytype) !void {
        return writePrometheusAll(w, &.{.{
            .bridge = self,
            .labels = labels,
            .stats = PoolStatsSnapshot.from(stats),
        }});
    }
};

/// Render OpenMetrics 1.0 / Prometheus 0.0.4 text exposition for multiple pools
/// in a single scrape: every metric family emits ONE `# HELP` and ONE `# TYPE`
/// header followed by all entries' samples for that family.
/// Streams labels directly to `w` with no fixed buffer length cap.
pub fn writePrometheusAll(w: *std.Io.Writer, entries: []const ScrapeEntry) !void {
    if (entries.len == 0) return;

    try w.writeAll("# HELP zent_pool_in_use Connections currently borrowed\n");
    try w.writeAll("# TYPE zent_pool_in_use gauge\n");
    for (entries) |entry| {
        try w.writeAll("zent_pool_in_use{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{entry.stats.in_use});
    }

    try w.writeAll("# HELP zent_pool_available Idle connections ready to borrow\n");
    try w.writeAll("# TYPE zent_pool_available gauge\n");
    for (entries) |entry| {
        try w.writeAll("zent_pool_available{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{entry.stats.available});
    }

    try w.writeAll("# HELP zent_pool_waiters Borrowers blocked on the pool condition\n");
    try w.writeAll("# TYPE zent_pool_waiters gauge\n");
    for (entries) |entry| {
        try w.writeAll("zent_pool_waiters{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{entry.stats.waiters});
    }

    try w.writeAll("# HELP zent_pool_oldest_borrow_ms Age of the oldest outstanding borrow\n");
    try w.writeAll("# TYPE zent_pool_oldest_borrow_ms gauge\n");
    for (entries) |entry| {
        try w.writeAll("zent_pool_oldest_borrow_ms{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{entry.stats.oldest_borrow_ms});
    }

    try w.writeAll("# HELP zent_pool_ping_total Health-check pings issued by the pool\n");
    try w.writeAll("# TYPE zent_pool_ping_total counter\n");
    for (entries) |entry| {
        try w.writeAll("zent_pool_ping_total{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{entry.stats.ping_total});
    }

    try w.writeAll("# HELP zent_pool_last_health_check_age_ms Age of the newest successful health check\n");
    try w.writeAll("# TYPE zent_pool_last_health_check_age_ms gauge\n");
    for (entries) |entry| {
        if (entry.stats.last_health_check_age_ms) |age_ms| {
            try w.writeAll("zent_pool_last_health_check_age_ms{");
            try entry.labels.writeTo(w);
            try w.print("}} {d}\n", .{age_ms});
        }
    }

    try w.writeAll("# HELP zent_pool_prepare_total Prepared statements created on cache misses\n");
    try w.writeAll("# TYPE zent_pool_prepare_total counter\n");
    for (entries) |entry| {
        try w.writeAll("zent_pool_prepare_total{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{entry.stats.cache_prepares});
    }

    try w.writeAll("# HELP zent_pool_prepare_hit_total Prepared-statement cache hits\n");
    try w.writeAll("# TYPE zent_pool_prepare_hit_total counter\n");
    for (entries) |entry| {
        try w.writeAll("zent_pool_prepare_hit_total{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{entry.stats.cache_hits});
    }

    try w.writeAll("# HELP zent_pool_prepare_miss_total Prepared-statement cache misses (cold + contended)\n");
    try w.writeAll("# TYPE zent_pool_prepare_miss_total counter\n");
    for (entries) |entry| {
        try w.writeAll("zent_pool_prepare_miss_total{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{entry.stats.cache_misses + entry.stats.cache_taken_misses});
    }

    try w.writeAll("# HELP zent_pool_prepare_oversized_total Cache misses whose SQL exceeds max_sql_len and cannot be cached\n");
    try w.writeAll("# TYPE zent_pool_prepare_oversized_total counter\n");
    for (entries) |entry| {
        try w.writeAll("zent_pool_prepare_oversized_total{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{entry.stats.cache_oversized_bypass});
    }

    try w.writeAll("# HELP zent_pool_statement_uncached_total Misses left uncached because every cache slot was checked out\n");
    try w.writeAll("# TYPE zent_pool_statement_uncached_total counter\n");
    for (entries) |entry| {
        try w.writeAll("zent_pool_statement_uncached_total{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{entry.stats.cache_uncached_inserts});
    }

    try w.writeAll("# HELP zent_pool_statement_evict_total Prepared statements evicted, by reason\n");
    try w.writeAll("# TYPE zent_pool_statement_evict_total counter\n");
    for (entries) |entry| {
        try w.writeAll("zent_pool_statement_evict_total{");
        try entry.labels.writeTo(w);
        try w.print(",reason=\"capacity\"}} {d}\n", .{entry.stats.cache_evictions});
        try w.writeAll("zent_pool_statement_evict_total{");
        try entry.labels.writeTo(w);
        try w.print(",reason=\"invalidation\"}} {d}\n", .{entry.stats.cache_invalidations});
    }

    // Prefer the live pool counter for exhausted (survives bridge reset);
    // also emit the bridge's onError-derived counter for wait-timeout split.
    try w.writeAll("# HELP zent_pool_exhausted_total Borrows that gave up (pool counter)\n");
    try w.writeAll("# TYPE zent_pool_exhausted_total counter\n");
    for (entries) |entry| {
        try w.writeAll("zent_pool_exhausted_total{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{entry.stats.exhausted_total});
    }

    try w.writeAll("# HELP zent_pool_borrow_total Successful borrows observed by the bridge\n");
    try w.writeAll("# TYPE zent_pool_borrow_total counter\n");
    for (entries) |entry| {
        const snap = entry.bridge.snapshot();
        try w.writeAll("zent_pool_borrow_total{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{snap.borrow_total});
    }

    try w.writeAll("# HELP zent_pool_release_total Releases observed by the bridge\n");
    try w.writeAll("# TYPE zent_pool_release_total counter\n");
    for (entries) |entry| {
        const snap = entry.bridge.snapshot();
        try w.writeAll("zent_pool_release_total{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{snap.release_total});
    }

    try w.writeAll("# HELP zent_pool_wait_total Times a borrower parked (max_wait_ms > 0)\n");
    try w.writeAll("# TYPE zent_pool_wait_total counter\n");
    for (entries) |entry| {
        const snap = entry.bridge.snapshot();
        try w.writeAll("zent_pool_wait_total{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{snap.wait_total});
    }

    try w.writeAll("# HELP zent_pool_error_total Borrow failures by kind\n");
    try w.writeAll("# TYPE zent_pool_error_total counter\n");
    for (entries) |entry| {
        const snap = entry.bridge.snapshot();
        try w.writeAll("zent_pool_error_total{");
        try entry.labels.writeTo(w);
        try w.print(",kind=\"exhausted\"}} {d}\n", .{snap.exhausted_total});
        try w.writeAll("zent_pool_error_total{");
        try entry.labels.writeTo(w);
        try w.print(",kind=\"wait_timeout\"}} {d}\n", .{snap.wait_timeout_total});
        try w.writeAll("zent_pool_error_total{");
        try entry.labels.writeTo(w);
        try w.print(",kind=\"other\"}} {d}\n", .{
            snap.error_total -| (snap.exhausted_total + snap.wait_timeout_total),
        });
    }

    try w.writeAll("# HELP zent_pool_borrow_wait_ms Borrow wait latency\n");
    try w.writeAll("# TYPE zent_pool_borrow_wait_ms histogram\n");
    for (entries) |entry| {
        const snap = entry.bridge.snapshot();
        inline for (wait_bucket_ms, 0..) |bound, i| {
            try w.writeAll("zent_pool_borrow_wait_ms_bucket{");
            try entry.labels.writeTo(w);
            try w.print(",le=\"{d}\"}} {d}\n", .{ bound, snap.wait_buckets[i] });
        }
        try w.writeAll("zent_pool_borrow_wait_ms_bucket{");
        try entry.labels.writeTo(w);
        try w.print(",le=\"+Inf\"}} {d}\n", .{snap.wait_buckets[wait_bucket_ms.len]});
        try w.writeAll("zent_pool_borrow_wait_ms_sum{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{snap.borrow_wait_ms_sum});
        try w.writeAll("zent_pool_borrow_wait_ms_count{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{snap.borrow_total});
    }

    try w.writeAll("# HELP zent_pool_borrow_hold_ms How long a borrowed connection was held (borrow to release)\n");
    try w.writeAll("# TYPE zent_pool_borrow_hold_ms histogram\n");
    for (entries) |entry| {
        const snap = entry.bridge.snapshot();
        inline for (hold_bucket_ms, 0..) |bound, i| {
            try w.writeAll("zent_pool_borrow_hold_ms_bucket{");
            try entry.labels.writeTo(w);
            try w.print(",le=\"{d}\"}} {d}\n", .{ bound, snap.hold_buckets[i] });
        }
        try w.writeAll("zent_pool_borrow_hold_ms_bucket{");
        try entry.labels.writeTo(w);
        try w.print(",le=\"+Inf\"}} {d}\n", .{snap.hold_buckets[hold_bucket_ms.len]});
        try w.writeAll("zent_pool_borrow_hold_ms_sum{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{snap.hold_ms_sum});
        try w.writeAll("zent_pool_borrow_hold_ms_count{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{snap.hold_total});
    }

    try w.writeAll("# HELP zent_slow_query_total Queries exceeding the slow-query threshold\n");
    try w.writeAll("# TYPE zent_slow_query_total counter\n");
    for (entries) |entry| {
        const snap = entry.bridge.snapshot();
        try w.writeAll("zent_slow_query_total{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{snap.slow_query_total});
    }

    try w.writeAll("# HELP zent_slow_query_ms Slow query duration\n");
    try w.writeAll("# TYPE zent_slow_query_ms histogram\n");
    for (entries) |entry| {
        const snap = entry.bridge.snapshot();
        inline for (slow_query_bucket_ms, 0..) |bound, i| {
            try w.writeAll("zent_slow_query_ms_bucket{");
            try entry.labels.writeTo(w);
            try w.print(",le=\"{d}\"}} {d}\n", .{ bound, snap.slow_buckets[i] });
        }
        try w.writeAll("zent_slow_query_ms_bucket{");
        try entry.labels.writeTo(w);
        try w.print(",le=\"+Inf\"}} {d}\n", .{snap.slow_buckets[slow_query_bucket_ms.len]});
        try w.writeAll("zent_slow_query_ms_sum{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{snap.slow_query_ms_sum});
        try w.writeAll("zent_slow_query_ms_count{");
        try entry.labels.writeTo(w);
        try w.print("}} {d}\n", .{snap.slow_query_total});
    }
}

const testing = std.testing;

test "Bridge records borrow wait buckets and renders prometheus text" {
    var bridge = Bridge{};
    const MetricsT = struct {
        onBorrow: ?*const fn (ctx: ?*anyopaque, wait_ms: u32) void = null,
        onRelease: ?*const fn (ctx: ?*anyopaque) void = null,
        onBorrowHold: ?*const fn (ctx: ?*anyopaque, hold_ms: u32) void = null,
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
    m.onBorrowHold.?(m.context, 0);
    m.onBorrowHold.?(m.context, 7);
    m.onBorrowHold.?(m.context, 2_500);
    m.onError.?(m.context, error.PoolExhausted);
    m.onError.?(m.context, error.PoolWaitTimeout);
    m.onSlowQuery.?(m.context, "SELECT 1", 42);

    const FakeStats = struct {
        in_use: usize = 2,
        available: usize = 1,
        waiters: usize = 0,
        exhausted_total: u64 = 9,
        oldest_borrow_ms: i64 = 1500,
        ping_total: u64 = 7,
        last_health_check_age_ms: ?i64 = 1234,
        cache_hits: usize = 10,
        cache_misses: usize = 3,
        cache_taken_misses: usize = 1,
        cache_prepares: usize = 4,
        cache_evictions: usize = 2,
        cache_invalidations: usize = 5,
        cache_oversized_bypass: usize = 2,
        cache_uncached_inserts: usize = 6,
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
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_borrow_hold_ms_bucket{pool=\"write\",le=\"1\"} 1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_borrow_hold_ms_bucket{pool=\"write\",le=\"10\"} 2") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_borrow_hold_ms_bucket{pool=\"write\",le=\"+Inf\"} 3") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_borrow_hold_ms_sum{pool=\"write\"} 2507") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_borrow_hold_ms_count{pool=\"write\"} 3") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_ping_total{pool=\"write\"} 7") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_last_health_check_age_ms{pool=\"write\"} 1234") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_prepare_total{pool=\"write\"} 4") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_prepare_hit_total{pool=\"write\"} 10") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_prepare_miss_total{pool=\"write\"} 4") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_prepare_oversized_total{pool=\"write\"} 2") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_statement_uncached_total{pool=\"write\"} 6") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_statement_evict_total{pool=\"write\",reason=\"capacity\"} 2") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_statement_evict_total{pool=\"write\",reason=\"invalidation\"} 5") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_slow_query_total{pool=\"write\"} 1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_slow_query_ms_count{pool=\"write\"} 1") != null);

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

test "writePrometheusAll emits each metric family header once and groups multi-pool samples" {
    var primary_bridge = Bridge{};
    var replica_bridge = Bridge{};
    const MetricsT = struct {
        onBorrow: ?*const fn (ctx: ?*anyopaque, wait_ms: u32) void = null,
        onRelease: ?*const fn (ctx: ?*anyopaque) void = null,
        onWait: ?*const fn (ctx: ?*anyopaque) void = null,
        onError: ?*const fn (ctx: ?*anyopaque, err: anyerror) void = null,
        onSlowQuery: ?*const fn (ctx: ?*anyopaque, sql: []const u8, elapsed_ms: u64) void = null,
        context: ?*anyopaque = null,
    };

    const pm = primary_bridge.metrics(MetricsT);
    pm.onBorrow.?(pm.context, 10);
    pm.onRelease.?(pm.context);

    const rm = replica_bridge.metrics(MetricsT);
    rm.onBorrow.?(rm.context, 250);
    rm.onWait.?(rm.context);
    rm.onError.?(rm.context, error.PoolExhausted);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try writePrometheusAll(&aw.writer, &.{
        .{
            .bridge = &primary_bridge,
            .labels = .{ .pool = "main", .role = "primary" },
            .stats = .{
                .in_use = 3,
                .available = 7,
                .waiters = 0,
                .exhausted_total = 0,
                .oldest_borrow_ms = 12,
            },
        },
        .{
            .bridge = &replica_bridge,
            .labels = .{ .pool = "main", .role = "replica", .replica = 0 },
            .stats = .{
                .in_use = 5,
                .available = 2,
                .waiters = 1,
                .exhausted_total = 4,
                .oldest_borrow_ms = 80,
            },
        },
    });

    const text = aw.writer.buffered();
    const families = [_][]const u8{
        "zent_pool_in_use",
        "zent_pool_available",
        "zent_pool_waiters",
        "zent_pool_oldest_borrow_ms",
        "zent_pool_exhausted_total",
        "zent_pool_borrow_total",
        "zent_pool_release_total",
        "zent_pool_wait_total",
        "zent_pool_error_total",
        "zent_pool_borrow_wait_ms",
        "zent_pool_borrow_hold_ms",
        "zent_pool_ping_total",
        "zent_pool_prepare_total",
        "zent_pool_prepare_hit_total",
        "zent_pool_prepare_miss_total",
        "zent_pool_prepare_oversized_total",
        "zent_pool_statement_uncached_total",
        "zent_pool_statement_evict_total",
        "zent_slow_query_total",
        "zent_slow_query_ms",
    };

    for (families) |family| {
        const help_marker = try testing.allocator.print("# HELP {s} ", .{family});
        defer testing.allocator.free(help_marker);
        const type_marker = try testing.allocator.print("# TYPE {s} ", .{family});
        defer testing.allocator.free(type_marker);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, help_marker));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, type_marker));
    }

    // Both pools' `in_use` samples must appear before the next metric family's `# HELP`.
    const primary_in_use = std.mem.indexOf(u8, text, "zent_pool_in_use{pool=\"main\",role=\"primary\"} 3\n").?;
    const replica_in_use = std.mem.indexOf(u8, text, "zent_pool_in_use{pool=\"main\",role=\"replica\",replica=\"0\"} 5\n").?;
    const next_help = std.mem.indexOf(u8, text, "# HELP zent_pool_available ").?;
    try testing.expect(primary_in_use < replica_in_use);
    try testing.expect(replica_in_use < next_help);

    // Both pools' histogram count lines appear under the single histogram family.
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_borrow_wait_ms_count{pool=\"main\",role=\"primary\"} 1\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_borrow_wait_ms_count{pool=\"main\",role=\"replica\",replica=\"0\"} 1\n") != null);
}

test "writePrometheusLabeled streams labels longer than 300 bytes without error.WriteFailed" {
    var bridge = Bridge{};
    var long_pool: [200]u8 = @splat('a');
    long_pool[10] = '"';
    long_pool[20] = '\\';
    long_pool[30] = '\n';
    const long_role: [150]u8 = @splat('r');

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();

    try bridge.writePrometheusLabeled(&aw.writer, .{
        .pool = &long_pool,
        .role = &long_role,
        .replica = 2,
        .shard = 9,
    }, PoolStatsSnapshot{ .in_use = 1, .available = 4 });

    const text = aw.writer.buffered();
    try testing.expect(text.len > 300);
    try testing.expect(std.mem.indexOf(u8, text, "zent_pool_in_use{pool=\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, ",replica=\"2\",shard=\"9\"} 1\n") != null);
}
