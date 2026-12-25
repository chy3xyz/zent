//! Explicit primary + read-replica pool set.
//!
//! Does **not** rewrite fluent CRUD: callers pick `write()` / `read()` /
//! `readYourWrites()` and hand the resulting `driver.Driver` to a client (or
//! open two clients). That keeps interceptor / privacy / transaction
//! semantics on a single connection role instead of guessing per statement.
//!
//! Write-then-read consistency: after `noteWrite()` (or any `write()` borrow
//! path the app marks), `read()` sticks to the primary for `sticky_ms`
//! monotonic milliseconds. When `lsn_wait_ms` is non-zero, `noteWrite` also
//! records the primary's replay position (PostgreSQL WAL LSN, MySQL GTID set)
//! and `read()` waits until the chosen replica has applied it, or the budget
//! runs out. SQLite has no replica LSN, so the wait is a no-op there.
//! Sticky-primary still covers the "just wrote, this request must see it"
//! case with no replica round trip.
//!
//! Replica failure policy (issue #7): `Options.on_replica_error` + a per-replica
//! circuit (`circuit_failures` / `circuit_cooldown_ms`). Callers that observe a
//! dead replica call `noteReplicaFailure(i)`; successes call
//! `noteReplicaSuccess(i)`. `read()` / `readIndex()` skip open circuits.
//! `probeReplicas()` pings each replica once and updates the circuit.

const std = @import("std");
const driver = @import("driver.zig");
const pool_mod = @import("pool.zig");

fn nowMonoMs() i64 {
    return @max(@as(i64, 0), @divTrunc(driver.monotonicNs(), std.time.ns_per_ms));
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// What `read()` does when every replica is in an open circuit (or there are
/// none healthy mid-selection).
pub const OnReplicaError = enum {
    /// Skip unhealthy replicas; if none remain, use the primary. Never errors.
    /// Default — prefer availability; the caller still sees primary lag, not a
    /// hard outage.
    fallback_primary,
    /// Skip unhealthy replicas; if none remain, return `error.ReplicaUnavailable`
    /// (map to 503). Never silently serves primary as a stand-in for "replica
    /// read".
    fail,
    /// Same selection as `fallback_primary` for the first pick, but when the
    /// chosen replica is later marked failed the next `read()` walks other
    /// replicas first. With all circuits open, same as `fail`.
    retry_other_replica,
};

pub fn ReadWritePool(comptime D: type) type {
    const Pool = pool_mod.ConnPool(D);
    return struct {
        const Self = @This();

        pub const Options = struct {
            /// How long after a write `read()` keeps using the primary, in ms.
            /// Zero disables sticky behaviour (every `read()` may hit a replica).
            sticky_ms: u32 = 1_000,
            /// After `noteWrite`, wait up to this many ms for the chosen replica
            /// to catch the recorded LSN / GTID before serving the read.
            /// Zero (the default) keeps the previous sticky-only behaviour.
            /// Ignored on SQLite. A wait that expires follows `on_replica_error`.
            lsn_wait_ms: u32 = 0,
            on_replica_error: OnReplicaError = .fallback_primary,
            /// Consecutive `noteReplicaFailure` calls before a replica trips.
            circuit_failures: u32 = 3,
            /// How long a tripped replica stays out, in ms.
            circuit_cooldown_ms: u32 = 5_000,
        };

        /// Borrowed — caller owns and deinits.
        write_pool: *Pool,
        /// Borrowed replica pools; empty means `read()` always uses primary.
        read_pools: []const *Pool,
        options: Options,
        /// Round-robin cursor over `read_pools` (best-effort, not locked).
        rr: std.atomic.Value(usize) = .init(0),
        /// Monotonic ms until which `read()` must use the primary (0 = unset).
        sticky_until_ms: std.atomic.Value(i64) = .init(0),
        /// Per-replica consecutive failure counts (length == read_pools.len).
        fail_counts: []std.atomic.Value(u32),
        /// Per-replica "unhealthy until" monotonic ms (0 = healthy).
        unhealthy_until_ms: []std.atomic.Value(i64),
        /// How many times a replica was skipped because its circuit was open.
        replica_unhealthy_total: std.atomic.Value(u64) = .init(0),
        /// Last write position captured by `noteWrite` (PG LSN or MySQL GTID).
        write_pos: [4096]u8 = undefined,
        write_pos_len: usize = 0,
        write_pos_lock: std.atomic.Mutex = .unlocked,
        /// Cached MySQL server flavor for GTID queries: 0 = unknown, 1 = mysql, 2 = mariadb.
        mysql_flavor: std.atomic.Value(u8) = .init(0),
        allocator: std.mem.Allocator,

        pub fn init(allocator: std.mem.Allocator, write_pool: *Pool, read_pools: []const *Pool, options: Options) !Self {
            const fails = try allocator.alloc(std.atomic.Value(u32), read_pools.len);
            errdefer allocator.free(fails);
            const until = try allocator.alloc(std.atomic.Value(i64), read_pools.len);
            errdefer allocator.free(until);
            for (fails, until) |*f, *u| {
                f.* = .init(0);
                u.* = .init(0);
            }
            return .{
                .write_pool = write_pool,
                .read_pools = read_pools,
                .options = options,
                .fail_counts = fails,
                .unhealthy_until_ms = until,
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.fail_counts);
            self.allocator.free(self.unhealthy_until_ms);
            self.* = undefined;
        }

        /// Always the primary. Call `noteWrite` after a write when the next
        /// read in this request must see it (or call this and let the caller
        /// use `readYourWrites` for that read).
        pub fn write(self: *Self) driver.Driver {
            return self.write_pool.asDriver();
        }

        /// Primary, ignoring replicas. Use for "read your writes" in the same
        /// request without relying on the sticky window. Sticky / circuit do
        /// not apply — this is the escape hatch for "I just wrote".
        pub fn readYourWrites(self: *Self) driver.Driver {
            return self.write_pool.asDriver();
        }

        /// Mark that a write happened: subsequent `read()` calls stick to the
        /// primary until `sticky_ms` elapses (monotonic clock). When
        /// `lsn_wait_ms` is non-zero, also records the primary replay position
        /// so `read()` can wait for a replica to catch up after the sticky
        /// window.
        pub fn noteWrite(self: *Self) void {
            if (self.options.sticky_ms > 0) {
                const until = nowMonoMs() +| @as(i64, @intCast(self.options.sticky_ms));
                _ = self.sticky_until_ms.rmw(.Max, until, .release);
            }
            if (self.options.lsn_wait_ms > 0) self.captureWritePosition();
        }

        fn lockWritePos(self: *Self) void {
            while (!self.write_pos_lock.tryLock()) std.atomic.spinLoopHint();
        }

        fn unlockWritePos(self: *Self) void {
            self.write_pos_lock.unlock();
        }

        fn failClosedSticky(self: *Self) void {
            if (self.options.lsn_wait_ms == 0) return;
            const until = nowMonoMs() +| @as(i64, @intCast(self.options.lsn_wait_ms));
            _ = self.sticky_until_ms.rmw(.Max, until, .release);
        }

        /// True when both `candidate` and `current` are single-UUID MySQL GTID
        /// ranges for the same server UUID (`uuid:1-N` or `uuid:N`) and
        /// `candidate`'s upper bound is `<= current`'s upper bound.
        fn isOlderSingleUuidGtid(candidate: []const u8, current: []const u8) bool {
            if (std.mem.indexOfScalar(u8, candidate, ',') != null) return false;
            if (std.mem.indexOfScalar(u8, current, ',') != null) return false;
            const c_colon = std.mem.indexOfScalar(u8, candidate, ':') orelse return false;
            const k_colon = std.mem.indexOfScalar(u8, current, ':') orelse return false;
            if (!std.mem.eql(u8, std.mem.trim(u8, candidate[0..c_colon], " \t\r\n"), std.mem.trim(u8, current[0..k_colon], " \t\r\n"))) return false;
            const c_rest = std.mem.trim(u8, candidate[c_colon + 1 ..], " \t\r\n");
            const k_rest = std.mem.trim(u8, current[k_colon + 1 ..], " \t\r\n");
            if (std.mem.indexOfScalar(u8, c_rest, ':') != null) return false;
            if (std.mem.indexOfScalar(u8, k_rest, ':') != null) return false;
            const c_end_str = if (std.mem.indexOfScalar(u8, c_rest, '-')) |d| c_rest[d + 1 ..] else c_rest;
            const k_end_str = if (std.mem.indexOfScalar(u8, k_rest, '-')) |d| k_rest[d + 1 ..] else k_rest;
            const c_end = std.fmt.parseInt(u64, c_end_str, 10) catch return false;
            const k_end = std.fmt.parseInt(u64, k_end_str, 10) catch return false;
            return c_end <= k_end;
        }

        /// True when both `candidate` and `current` are single-domain MariaDB
        /// GTID positions (`domain-server-seq`) for the same domain and server
        /// id and `candidate`'s sequence number is `<= current`'s.
        fn isOlderSingleDomainMariaDbGtid(candidate: []const u8, current: []const u8) bool {
            if (std.mem.indexOfScalar(u8, candidate, ',') != null) return false;
            if (std.mem.indexOfScalar(u8, current, ',') != null) return false;
            const c_pos = parseMariaDbGtid(candidate) orelse return false;
            const k_pos = parseMariaDbGtid(current) orelse return false;
            if (c_pos.domain != k_pos.domain or c_pos.server != k_pos.server) return false;
            return c_pos.seq <= k_pos.seq;
        }

        fn parseMariaDbGtid(s: []const u8) ?struct { domain: u64, server: u64, seq: u64 } {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            var it = std.mem.splitScalar(u8, trimmed, '-');
            const d_str = it.next() orelse return null;
            const s_str = it.next() orelse return null;
            const seq_str = it.next() orelse return null;
            if (it.next() != null) return null;
            if (d_str.len == 0 or s_str.len == 0 or seq_str.len == 0) return null;
            const domain = std.fmt.parseInt(u64, d_str, 10) catch return null;
            const server = std.fmt.parseInt(u64, s_str, 10) catch return null;
            const seq = std.fmt.parseInt(u64, seq_str, 10) catch return null;
            return .{ .domain = domain, .server = server, .seq = seq };
        }

        fn parsePgLsn(s: []const u8) ?u64 {
            const slash = std.mem.indexOfScalar(u8, s, '/') orelse return null;
            const hi_s = s[0..slash];
            const lo_s = s[slash + 1 ..];
            if (hi_s.len == 0 or lo_s.len == 0 or hi_s.len > 8 or lo_s.len > 8) return null;
            const hi = std.fmt.parseInt(u32, hi_s, 16) catch return null;
            const lo = std.fmt.parseInt(u32, lo_s, 16) catch return null;
            return (@as(u64, hi) << 32) | @as(u64, lo);
        }

        fn detectMysqlFlavor(self: *Self, drv: driver.Driver) u8 {
            const cached = self.mysql_flavor.load(.acquire);
            if (cached != 0) return cached;
            var rows = drv.query("SELECT VERSION()", &.{}) catch return 1;
            defer rows.deinit();
            const row = rows.next() orelse return 1;
            if (rows.nextError() != null) return 1;
            const version = row.getText(0) orelse return 1;
            const flavor: u8 = if (containsAsciiIgnoreCase(version, "MariaDB")) 2 else 1;
            self.mysql_flavor.store(flavor, .release);
            return flavor;
        }

        fn captureWritePosition(self: *Self) void {
            const drv = self.write_pool.asDriver();
            switch (drv.dialect().kind()) {
                .postgres => {
                    var rows = drv.query("SELECT pg_current_wal_lsn()::text", &.{}) catch {
                        self.failClosedSticky();
                        return;
                    };
                    defer rows.deinit();
                    const row = rows.next() orelse {
                        self.failClosedSticky();
                        return;
                    };
                    if (rows.nextError() != null) {
                        self.failClosedSticky();
                        return;
                    }
                    const text = row.getText(0) orelse {
                        self.failClosedSticky();
                        return;
                    };
                    const new_lsn = parsePgLsn(text) orelse {
                        self.failClosedSticky();
                        return;
                    };
                    if (text.len > self.write_pos.len) {
                        self.failClosedSticky();
                        return;
                    }
                    self.lockWritePos();
                    defer self.unlockWritePos();
                    if (self.write_pos_len > 0) {
                        if (parsePgLsn(self.write_pos[0..self.write_pos_len])) |cur_lsn| {
                            // Never regress write_pos to an older LSN under concurrency.
                            if (new_lsn <= cur_lsn) return;
                        }
                    }
                    @memcpy(self.write_pos[0..text.len], text);
                    self.write_pos_len = text.len;
                },
                .mysql => {
                    const is_mariadb = self.detectMysqlFlavor(drv) == 2;
                    const pos_sql = if (is_mariadb)
                        "SELECT @@GLOBAL.gtid_current_pos"
                    else
                        "SELECT @@GLOBAL.gtid_executed";
                    var rows = drv.query(pos_sql, &.{}) catch {
                        self.failClosedSticky();
                        return;
                    };
                    defer rows.deinit();
                    const row = rows.next() orelse {
                        self.failClosedSticky();
                        return;
                    };
                    if (rows.nextError() != null) {
                        self.failClosedSticky();
                        return;
                    }
                    const text = row.getText(0) orelse {
                        self.failClosedSticky();
                        return;
                    };
                    if (text.len == 0 or text.len > self.write_pos.len) {
                        self.failClosedSticky();
                        return;
                    }
                    self.lockWritePos();
                    defer self.unlockWritePos();
                    // Monotonicity guard for single-source MySQL GTID sets
                    // (`uuid:1-N`) and single-domain MariaDB GTID positions
                    // (`domain-server-seq`): do not let a slower concurrent
                    // writer regress `write_pos` to an earlier transaction.
                    if (self.write_pos_len > 0) {
                        const cur = self.write_pos[0..self.write_pos_len];
                        const is_older = if (is_mariadb)
                            isOlderSingleDomainMariaDbGtid(text, cur)
                        else
                            isOlderSingleUuidGtid(text, cur);
                        if (is_older) return;
                    }
                    @memcpy(self.write_pos[0..text.len], text);
                    self.write_pos_len = text.len;
                },
                .sqlite, .unknown => return,
            }
        }

        fn copyWritePos(self: *Self, buf: []u8) ?[]const u8 {
            self.lockWritePos();
            defer self.unlockWritePos();
            if (self.write_pos_len == 0 or self.write_pos_len > buf.len) return null;
            @memcpy(buf[0..self.write_pos_len], self.write_pos[0..self.write_pos_len]);
            return buf[0..self.write_pos_len];
        }

        fn sleepMs(ms: u64) void {
            var req = std.c.timespec{
                .sec = @intCast(ms / std.time.ms_per_s),
                .nsec = @intCast((ms % std.time.ms_per_s) * std.time.ns_per_ms),
            };
            _ = std.c.nanosleep(&req, null);
        }

        /// Report whether replica `index` has applied the last captured write,
        /// is still lagging, or failed the probe query.
        fn replicaCaughtUpStatus(self: *Self, index: usize) CatchUpStatus {
            if (index >= self.read_pools.len) return .failed;
            var pos_buf: [4096]u8 = undefined;
            const pos = self.copyWritePos(&pos_buf) orelse return .caught_up;
            const drv = self.read_pools[index].asDriver();
            return switch (drv.dialect().kind()) {
                .postgres => pgCaughtUp(drv, pos),
                .mysql => mysqlCaughtUp(drv, pos, self.detectMysqlFlavor(drv) == 2),
                .sqlite, .unknown => .caught_up,
            };
        }

        const CatchUpStatus = enum { caught_up, lagging, failed };

        fn pgCaughtUp(drv: driver.Driver, pos: []const u8) CatchUpStatus {
            var rows = drv.query(
                "SELECT pg_last_wal_replay_lsn() IS NOT NULL AND pg_last_wal_replay_lsn() >= $1::pg_lsn",
                &.{.{ .string = pos }},
            ) catch return .failed;
            defer rows.deinit();
            const row = rows.next() orelse return if (rows.nextError() != null) .failed else .lagging;
            if (rows.nextError() != null) return .failed;
            if (row.getBool(0)) |b| return if (b) .caught_up else .lagging;
            if (row.getText(0)) |t| return if (std.mem.eql(u8, t, "t") or std.mem.eql(u8, t, "true")) .caught_up else .lagging;
            return .lagging;
        }

        fn mysqlCaughtUp(drv: driver.Driver, pos: []const u8, is_mariadb: bool) CatchUpStatus {
            if (is_mariadb) {
                var rows = drv.query(
                    "SELECT MASTER_GTID_WAIT(?, 0)",
                    &.{.{ .string = pos }},
                ) catch return .failed;
                defer rows.deinit();
                const row = rows.next() orelse return if (rows.nextError() != null) .failed else .lagging;
                if (rows.nextError() != null) return .failed;
                if (row.getInt(0)) |n| {
                    if (n == 0) return .caught_up;
                    if (n == -1) return .lagging;
                    return .failed;
                }
                return .failed;
            }
            var rows = drv.query(
                "SELECT GTID_SUBSET(?, @@GLOBAL.gtid_executed)",
                &.{.{ .string = pos }},
            ) catch return .failed;
            defer rows.deinit();
            const row = rows.next() orelse return if (rows.nextError() != null) .failed else .lagging;
            if (rows.nextError() != null) return .failed;
            if (row.getInt(0)) |n| return if (n != 0) .caught_up else .lagging;
            if (row.getBool(0)) |b| return if (b) .caught_up else .lagging;
            return .lagging;
        }

        fn waitForReplicaUntil(self: *Self, index: usize, deadline_ns: i64) bool {
            while (true) {
                switch (self.replicaCaughtUpStatus(index)) {
                    .caught_up => {
                        if (self.fail_counts[index].load(.monotonic) != 0) {
                            self.noteReplicaSuccess(index);
                        }
                        return true;
                    },
                    .failed => {
                        self.noteReplicaFailure(index);
                        return false;
                    },
                    .lagging => {},
                }
                if (driver.monotonicNs() >= deadline_ns) return false;
                sleepMs(5);
            }
        }

        /// Record a failure against replica `index` (trip after
        /// `circuit_failures`). Out-of-range is a no-op.
        pub fn noteReplicaFailure(self: *Self, index: usize) void {
            if (index >= self.read_pools.len) return;
            // Lock-free CAS saturation at maxInt(u32): a check-then-fetchAdd
            // race near maxInt(u32) could let concurrent callers wrap back to 0.
            const n = blk: {
                var cur = self.fail_counts[index].load(.monotonic);
                while (cur < std.math.maxInt(u32)) {
                    if (self.fail_counts[index].cmpxchgWeak(cur, cur + 1, .monotonic, .monotonic)) |actual| {
                        cur = actual;
                    } else {
                        break :blk cur + 1;
                    }
                }
                break :blk cur;
            };
            if (n >= self.options.circuit_failures) {
                const until = nowMonoMs() +| @as(i64, @intCast(self.options.circuit_cooldown_ms));
                _ = self.unhealthy_until_ms[index].rmw(.Max, until, .release);
                _ = self.replica_unhealthy_total.fetchAdd(1, .monotonic);
            }
        }

        /// Clear the failure streak for replica `index` (and close its circuit
        /// if the cooldown has not been extended elsewhere).
        pub fn noteReplicaSuccess(self: *Self, index: usize) void {
            if (index >= self.read_pools.len) return;
            self.fail_counts[index].store(0, .release);
            self.unhealthy_until_ms[index].store(0, .release);
        }

        /// True when replica `index` is inside its cooldown window.
        pub fn isReplicaUnhealthy(self: *const Self, index: usize) bool {
            if (index >= self.read_pools.len) return true;
            const until = self.unhealthy_until_ms[index].load(.acquire);
            if (until == 0) return false;
            return nowMonoMs() < until;
        }

        /// Ping every replica; failures feed the circuit, successes clear it.
        pub fn probeReplicas(self: *Self) void {
            for (self.read_pools, 0..) |pool, i| {
                pool.asDriver().ping() catch {
                    self.noteReplicaFailure(i);
                    continue;
                };
                self.noteReplicaSuccess(i);
            }
        }

        /// Replica when available and outside the sticky window; otherwise
        /// primary (or `error.ReplicaUnavailable` under `.fail` /
        /// `.retry_other_replica` when no replica is healthy).
        pub fn read(self: *Self) error{ReplicaUnavailable}!driver.Driver {
            const idx = (try self.readIndex()) orelse return self.write_pool.asDriver();
            return self.read_pools[idx].asDriver();
        }

        /// Like `read`, but returns the replica index (`null` = primary was
        /// chosen). Applies the same sticky window, circuit breaker, LSN wait,
        /// and `on_replica_error` fallback policy as `read()`.
        pub fn readIndex(self: *Self) error{ReplicaUnavailable}!?usize {
            if (self.read_pools.len == 0) return null;
            const until = self.sticky_until_ms.load(.acquire);
            if (until != 0 and nowMonoMs() < until) return null;

            const n = self.read_pools.len;
            const start = self.rr.fetchAdd(1, .monotonic) % n;
            var candidate: ?usize = null;
            var tried: usize = 0;
            while (tried < n) : (tried += 1) {
                const i = (start + tried) % n;
                if (self.isReplicaUnhealthy(i)) {
                    _ = self.replica_unhealthy_total.fetchAdd(1, .monotonic);
                    continue;
                }
                candidate = i;
                break;
            }

            const idx = candidate orelse return switch (self.options.on_replica_error) {
                .fallback_primary => null,
                .fail, .retry_other_replica => error.ReplicaUnavailable,
            };

            const budget = self.options.lsn_wait_ms;
            if (budget > 0) {
                // Monotonic deadline so a backward NTP wall-clock step cannot
                // stall the polling loop, shared with `.retry_other_replica`
                // peers so remaining budget is preserved when the first choice
                // fails fast.
                const deadline_ns = driver.monotonicNs() +| (@as(i64, @intCast(budget)) * std.time.ns_per_ms);
                if (!self.waitForReplicaUntil(idx, deadline_ns)) {
                    return switch (self.options.on_replica_error) {
                        .fallback_primary => null,
                        .fail => error.ReplicaUnavailable,
                        .retry_other_replica => blk: {
                            var step: usize = 1;
                            while (step < n) : (step += 1) {
                                const peer = (idx + step) % n;
                                if (self.isReplicaUnhealthy(peer)) {
                                    _ = self.replica_unhealthy_total.fetchAdd(1, .monotonic);
                                    continue;
                                }
                                if (self.waitForReplicaUntil(peer, deadline_ns)) break :blk peer;
                            }
                            break :blk error.ReplicaUnavailable;
                        },
                    };
                }
            }

            return idx;
        }

        /// True when `read()` would currently prefer the primary because of
        /// the sticky window (useful in tests / metrics).
        pub fn isSticky(self: *const Self) bool {
            const until = self.sticky_until_ms.load(.acquire);
            return until != 0 and nowMonoMs() < until;
        }
    };
}

const testing = std.testing;

test "ReadWritePool routes write to primary and read to replica" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const Pool = pool_mod.ConnPool(SQLiteDriver);
    const allocator = testing.allocator;

    const open = struct {
        fn f(a: std.mem.Allocator) !SQLiteDriver {
            return SQLiteDriver.open(a, ":memory:");
        }
    }.f;

    var primary = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer primary.deinit();
    var replica = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer replica.deinit();

    const reads = [_]*Pool{&replica};
    var rw = try ReadWritePool(SQLiteDriver).init(allocator, &primary, &reads, .{ .sticky_ms = 0 });
    defer rw.deinit();

    try testing.expect(rw.write().ptr == primary.asDriver().ptr);
    try testing.expect(rw.readYourWrites().ptr == primary.asDriver().ptr);
    try testing.expect((try rw.read()).ptr == replica.asDriver().ptr);
}

test "ReadWritePool sticky window keeps read on primary after noteWrite" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const Pool = pool_mod.ConnPool(SQLiteDriver);
    const allocator = testing.allocator;

    const open = struct {
        fn f(a: std.mem.Allocator) !SQLiteDriver {
            return SQLiteDriver.open(a, ":memory:");
        }
    }.f;

    var primary = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer primary.deinit();
    var replica = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer replica.deinit();

    const reads = [_]*Pool{&replica};
    var rw = try ReadWritePool(SQLiteDriver).init(allocator, &primary, &reads, .{ .sticky_ms = 60_000 });
    defer rw.deinit();
    try testing.expect((try rw.read()).ptr == replica.asDriver().ptr);
    rw.noteWrite();
    try testing.expect(rw.isSticky());
    try testing.expect((try rw.read()).ptr == primary.asDriver().ptr);
}

test "ReadWritePool lsn wait is a no-op on SQLite" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const Pool = pool_mod.ConnPool(SQLiteDriver);
    const allocator = testing.allocator;

    const open = struct {
        fn f(a: std.mem.Allocator) !SQLiteDriver {
            return SQLiteDriver.open(a, ":memory:");
        }
    }.f;

    var primary = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer primary.deinit();
    var replica = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer replica.deinit();

    const reads = [_]*Pool{&replica};
    var rw = try ReadWritePool(SQLiteDriver).init(allocator, &primary, &reads, .{
        .sticky_ms = 0,
        .lsn_wait_ms = 50,
    });
    defer rw.deinit();
    rw.noteWrite();
    try testing.expect((try rw.read()).ptr == replica.asDriver().ptr);
}

test "ReadWritePool circuit: fallback_primary skips unhealthy replica" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const Pool = pool_mod.ConnPool(SQLiteDriver);
    const allocator = testing.allocator;

    const open = struct {
        fn f(a: std.mem.Allocator) !SQLiteDriver {
            return SQLiteDriver.open(a, ":memory:");
        }
    }.f;

    var primary = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer primary.deinit();
    var replica = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer replica.deinit();

    const reads = [_]*Pool{&replica};
    var rw = try ReadWritePool(SQLiteDriver).init(allocator, &primary, &reads, .{
        .sticky_ms = 0,
        .on_replica_error = .fallback_primary,
        .circuit_failures = 2,
        .circuit_cooldown_ms = 60_000,
    });
    defer rw.deinit();

    rw.noteReplicaFailure(0);
    try testing.expect(!rw.isReplicaUnhealthy(0));
    rw.noteReplicaFailure(0);
    try testing.expect(rw.isReplicaUnhealthy(0));
    // Only replica is unhealthy → fallback to primary.
    try testing.expect((try rw.read()).ptr == primary.asDriver().ptr);
    try testing.expect(rw.replica_unhealthy_total.load(.monotonic) >= 1);
}

test "ReadWritePool circuit: fail mode returns ReplicaUnavailable" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const Pool = pool_mod.ConnPool(SQLiteDriver);
    const allocator = testing.allocator;

    const open = struct {
        fn f(a: std.mem.Allocator) !SQLiteDriver {
            return SQLiteDriver.open(a, ":memory:");
        }
    }.f;

    var primary = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer primary.deinit();
    var replica = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer replica.deinit();

    const reads = [_]*Pool{&replica};
    var rw = try ReadWritePool(SQLiteDriver).init(allocator, &primary, &reads, .{
        .sticky_ms = 0,
        .on_replica_error = .fail,
        .circuit_failures = 1,
        .circuit_cooldown_ms = 60_000,
    });
    defer rw.deinit();

    rw.noteReplicaFailure(0);
    try testing.expectError(error.ReplicaUnavailable, rw.read());
    // Escape hatch still works.
    try testing.expect(rw.readYourWrites().ptr == primary.asDriver().ptr);
}

test "ReadWritePool circuit: retry_other_replica uses the healthy peer" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const Pool = pool_mod.ConnPool(SQLiteDriver);
    const allocator = testing.allocator;

    const open = struct {
        fn f(a: std.mem.Allocator) !SQLiteDriver {
            return SQLiteDriver.open(a, ":memory:");
        }
    }.f;

    var primary = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer primary.deinit();
    var r0 = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer r0.deinit();
    var r1 = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer r1.deinit();

    const reads = [_]*Pool{ &r0, &r1 };
    var rw = try ReadWritePool(SQLiteDriver).init(allocator, &primary, &reads, .{
        .sticky_ms = 0,
        .on_replica_error = .retry_other_replica,
        .circuit_failures = 1,
        .circuit_cooldown_ms = 60_000,
    });
    defer rw.deinit();

    rw.noteReplicaFailure(0);
    const idx = try rw.readIndex();
    try testing.expect(idx != null);
    try testing.expectEqual(@as(usize, 1), idx.?);
}

test "ReadWritePool noteReplicaFailure saturates at maxInt(u32) without overflow" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const Pool = pool_mod.ConnPool(SQLiteDriver);
    const allocator = testing.allocator;

    const open = struct {
        fn f(a: std.mem.Allocator) !SQLiteDriver {
            return SQLiteDriver.open(a, ":memory:");
        }
    }.f;

    var primary = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer primary.deinit();
    var r0 = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer r0.deinit();

    const reads = [_]*Pool{&r0};
    var rw = try ReadWritePool(SQLiteDriver).init(allocator, &primary, &reads, .{
        .sticky_ms = 0,
        .circuit_failures = 3,
        .circuit_cooldown_ms = 60_000,
    });
    defer rw.deinit();

    rw.fail_counts[0].store(std.math.maxInt(u32) - 1, .release);
    rw.noteReplicaFailure(0);
    rw.noteReplicaFailure(0);
    try testing.expectEqual(std.math.maxInt(u32), rw.fail_counts[0].load(.acquire));
    try testing.expect(rw.isReplicaUnhealthy(0));
}

test "ReadWritePool lsn_wait under retry_other_replica walks caught-up peer and fails when all lag" {
    const Dialect = @import("../base/dialect.zig").Dialect;
    const Value = @import("../base/value.zig").Value;

    const StubPgDriver = struct {
        const Self = @This();
        caught_up: bool = true,
        lsn: []const u8 = "0/16B3748",

        const StubRow = struct {
            text: ?[]const u8 = null,
            flag: ?bool = null,

            fn getText(ptr: *anyopaque, idx: usize) ?[]const u8 {
                if (idx != 0) return null;
                return (@as(*const StubRow, @ptrCast(@alignCast(ptr)))).text;
            }
            fn getBool(ptr: *anyopaque, idx: usize) ?bool {
                if (idx != 0) return null;
                return (@as(*const StubRow, @ptrCast(@alignCast(ptr)))).flag;
            }
            fn getInt(_: *anyopaque, _: usize) ?i64 {
                return null;
            }
            fn getFloat(_: *anyopaque, _: usize) ?f64 {
                return null;
            }
            fn getBlob(_: *anyopaque, _: usize) ?[]const u8 {
                return null;
            }
            fn isNull(_: *anyopaque, _: usize) bool {
                return false;
            }
            fn columnCount(_: *anyopaque) usize {
                return 1;
            }
            fn columnName(_: *anyopaque, _: usize) []const u8 {
                return "v";
            }
            const vtable = driver.Row.VTable{
                .getInt = getInt,
                .getFloat = getFloat,
                .getText = getText,
                .getBlob = getBlob,
                .getBool = getBool,
                .isNull = isNull,
                .columnCount = columnCount,
                .columnName = columnName,
            };
        };

        const StubRows = struct {
            row: StubRow,
            emitted: bool = false,
            fn next(ptr: *anyopaque) ?driver.Row {
                const s: *@This() = @ptrCast(@alignCast(ptr));
                if (s.emitted) return null;
                s.emitted = true;
                return .{ .ptr = &s.row, .vtable = &StubRow.vtable };
            }
            fn deinit(ptr: *anyopaque) void {
                const s: *@This() = @ptrCast(@alignCast(ptr));
                testing.allocator.destroy(s);
            }
            const vtable = driver.Rows.VTable{
                .next = next,
                .deinit = deinit,
            };
        };

        pub fn close(_: *Self) void {}
        pub fn ping(_: *Self) !void {}
        pub fn inTransaction(_: *Self) bool {
            return false;
        }
        pub fn dialect(_: *Self) Dialect {
            return Dialect.postgres;
        }
        pub fn asDriver(self: *Self) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn execFn(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            return .{ .rows_affected = 0, .last_insert_id = null };
        }
        fn queryFn(ptr: *anyopaque, _: ?*const driver.ExecutionContext, sql: []const u8, _: []const Value) driver.Error!driver.Rows {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const st = testing.allocator.create(StubRows) catch return error.OutOfMemory;
            st.* = .{
                .row = if (std.mem.indexOf(u8, sql, "pg_current_wal_lsn") != null)
                    .{ .text = self.lsn }
                else
                    .{ .flag = self.caught_up },
            };
            return .{ .ptr = st, .vtable = &StubRows.vtable };
        }
        fn beginTxFn(_: *anyopaque) driver.Error!driver.Tx {
            return error.DriverFailed;
        }
        fn beginSavepointFn(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            return error.DriverFailed;
        }
        fn closeFn(_: *anyopaque) void {}
        fn dialectFn(_: *anyopaque) Dialect {
            return Dialect.postgres;
        }
        fn pingFn(_: *anyopaque) driver.Error!void {}
        fn inTxFn(_: *anyopaque) bool {
            return false;
        }
        const vtable = driver.Driver.VTable{
            .exec = execFn,
            .query = queryFn,
            .beginTx = beginTxFn,
            .close = closeFn,
            .dialect = dialectFn,
            .ping = pingFn,
            .inTransaction = inTxFn,
            .beginSavepoint = beginSavepointFn,
        };
    };

    const Pool = pool_mod.ConnPool(StubPgDriver);
    const openCaughtUp = struct {
        fn f(_: std.mem.Allocator) !StubPgDriver {
            return .{ .caught_up = true };
        }
    }.f;
    const openLagging = struct {
        fn f(_: std.mem.Allocator) !StubPgDriver {
            return .{ .caught_up = false };
        }
    }.f;

    var primary = try Pool.init(testing.allocator, .{
        .connect = openCaughtUp,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer primary.deinit();
    var r_lag = try Pool.init(testing.allocator, .{
        .connect = openLagging,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer r_lag.deinit();
    var r_ok = try Pool.init(testing.allocator, .{
        .connect = openCaughtUp,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer r_ok.deinit();

    // Case 1: first replica lags, peer is caught up -> retry_other_replica routes to caught-up peer.
    const mixed = [_]*Pool{ &r_lag, &r_ok };
    var rw_mixed = try ReadWritePool(StubPgDriver).init(testing.allocator, &primary, &mixed, .{
        .sticky_ms = 0,
        .lsn_wait_ms = 1,
        .on_replica_error = .retry_other_replica,
    });
    defer rw_mixed.deinit();
    rw_mixed.noteWrite();
    try testing.expect((try rw_mixed.read()).ptr == r_ok.asDriver().ptr);

    // Case 2: all replicas lag -> retry_other_replica returns ReplicaUnavailable (never primary).
    const all_lag = [_]*Pool{&r_lag};
    var rw_lag = try ReadWritePool(StubPgDriver).init(testing.allocator, &primary, &all_lag, .{
        .sticky_ms = 0,
        .lsn_wait_ms = 1,
        .on_replica_error = .retry_other_replica,
    });
    defer rw_lag.deinit();
    rw_lag.noteWrite();
    try testing.expectError(error.ReplicaUnavailable, rw_lag.read());
    // readIndex() applies the same LSN wait and fallback policy as read().
    try testing.expectError(error.ReplicaUnavailable, rw_lag.readIndex());
    try testing.expectEqual(@as(?usize, 1), try rw_mixed.readIndex());
}

test "ReadWritePool retry_other_replica uses remaining lsn_wait_ms budget and caught_up clears fail_counts" {
    const Dialect = @import("../base/dialect.zig").Dialect;
    const Value = @import("../base/value.zig").Value;

    const State = struct {
        fail_probe: bool = false,
        lag_probes_remaining: usize = 0,
        probes_seen: usize = 0,
    };

    const MockPgDriver = struct {
        const Self = @This();
        state: *State,
        lsn: []const u8 = "0/16B3748",

        const MockRow = struct {
            text: ?[]const u8 = null,
            flag: ?bool = null,

            fn getText(ptr: *anyopaque, idx: usize) ?[]const u8 {
                if (idx != 0) return null;
                return (@as(*const MockRow, @ptrCast(@alignCast(ptr)))).text;
            }
            fn getBool(ptr: *anyopaque, idx: usize) ?bool {
                if (idx != 0) return null;
                return (@as(*const MockRow, @ptrCast(@alignCast(ptr)))).flag;
            }
            fn getInt(_: *anyopaque, _: usize) ?i64 {
                return null;
            }
            fn getFloat(_: *anyopaque, _: usize) ?f64 {
                return null;
            }
            fn getBlob(_: *anyopaque, _: usize) ?[]const u8 {
                return null;
            }
            fn isNull(_: *anyopaque, _: usize) bool {
                return false;
            }
            fn columnCount(_: *anyopaque) usize {
                return 1;
            }
            fn columnName(_: *anyopaque, _: usize) []const u8 {
                return "v";
            }
            const vtable = driver.Row.VTable{
                .getInt = getInt,
                .getFloat = getFloat,
                .getText = getText,
                .getBlob = getBlob,
                .getBool = getBool,
                .isNull = isNull,
                .columnCount = columnCount,
                .columnName = columnName,
            };
        };

        const MockRows = struct {
            row: MockRow,
            emitted: bool = false,
            fn next(ptr: *anyopaque) ?driver.Row {
                const s: *@This() = @ptrCast(@alignCast(ptr));
                if (s.emitted) return null;
                s.emitted = true;
                return .{ .ptr = &s.row, .vtable = &MockRow.vtable };
            }
            fn deinit(ptr: *anyopaque) void {
                const s: *@This() = @ptrCast(@alignCast(ptr));
                testing.allocator.destroy(s);
            }
            const vtable = driver.Rows.VTable{
                .next = next,
                .deinit = deinit,
            };
        };

        pub fn close(_: *Self) void {}
        pub fn ping(_: *Self) !void {}
        pub fn inTransaction(_: *Self) bool {
            return false;
        }
        pub fn dialect(_: *Self) Dialect {
            return Dialect.postgres;
        }
        pub fn asDriver(self: *Self) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn execFn(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            return .{ .rows_affected = 0, .last_insert_id = null };
        }
        fn queryFn(ptr: *anyopaque, _: ?*const driver.ExecutionContext, sql: []const u8, _: []const Value) driver.Error!driver.Rows {
            const self: *Self = @ptrCast(@alignCast(ptr));
            if (std.mem.indexOf(u8, sql, "pg_current_wal_lsn") != null) {
                const st = testing.allocator.create(MockRows) catch return error.OutOfMemory;
                st.* = .{ .row = .{ .text = self.lsn } };
                return .{ .ptr = st, .vtable = &MockRows.vtable };
            }
            self.state.probes_seen += 1;
            if (self.state.fail_probe) return error.DriverFailed;
            const caught_up = if (self.state.lag_probes_remaining > 0) blk: {
                self.state.lag_probes_remaining -= 1;
                break :blk false;
            } else true;
            const st = testing.allocator.create(MockRows) catch return error.OutOfMemory;
            st.* = .{ .row = .{ .flag = caught_up } };
            return .{ .ptr = st, .vtable = &MockRows.vtable };
        }
        fn beginTxFn(_: *anyopaque) driver.Error!driver.Tx {
            return error.DriverFailed;
        }
        fn beginSavepointFn(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            return error.DriverFailed;
        }
        fn closeFn(_: *anyopaque) void {}
        fn dialectFn(_: *anyopaque) Dialect {
            return Dialect.postgres;
        }
        fn pingFn(_: *anyopaque) driver.Error!void {}
        fn inTxFn(_: *anyopaque) bool {
            return false;
        }
        const vtable = driver.Driver.VTable{
            .exec = execFn,
            .query = queryFn,
            .beginTx = beginTxFn,
            .close = closeFn,
            .dialect = dialectFn,
            .ping = pingFn,
            .inTransaction = inTxFn,
            .beginSavepoint = beginSavepointFn,
        };
    };

    const Holder = struct {
        var primary_state: State = .{};
        var r0_state: State = .{};
        var r1_state: State = .{};
        fn openPrimary(_: std.mem.Allocator) !MockPgDriver {
            return .{ .state = &primary_state };
        }
        fn openR0(_: std.mem.Allocator) !MockPgDriver {
            return .{ .state = &r0_state };
        }
        fn openR1(_: std.mem.Allocator) !MockPgDriver {
            return .{ .state = &r1_state };
        }
    };
    Holder.primary_state = .{};
    Holder.r0_state = .{ .fail_probe = true };
    Holder.r1_state = .{ .lag_probes_remaining = 2 };

    const Pool = pool_mod.ConnPool(MockPgDriver);
    var primary = try Pool.init(testing.allocator, .{
        .connect = Holder.openPrimary,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer primary.deinit();
    var r0 = try Pool.init(testing.allocator, .{
        .connect = Holder.openR0,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer r0.deinit();
    var r1 = try Pool.init(testing.allocator, .{
        .connect = Holder.openR1,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer r1.deinit();

    // (a) r0 fails immediately; r1 lags for 2 probes then catches up within
    // the remaining lsn_wait_ms budget. r1 also starts with a prior transient
    // failure that must be cleared once caught_up.
    const reads = [_]*Pool{ &r0, &r1 };
    var rw = try ReadWritePool(MockPgDriver).init(testing.allocator, &primary, &reads, .{
        .sticky_ms = 0,
        .lsn_wait_ms = 200,
        .on_replica_error = .retry_other_replica,
        .circuit_failures = 2,
        .circuit_cooldown_ms = 60_000,
    });
    defer rw.deinit();
    rw.noteWrite();
    rw.noteReplicaFailure(1);
    try testing.expectEqual(@as(u32, 1), rw.fail_counts[1].load(.acquire));

    const picked = try rw.readIndex();
    try testing.expectEqual(@as(?usize, 1), picked);
    try testing.expectEqual(@as(usize, 3), Holder.r1_state.probes_seen);
    // Peer caught up -> prior transient failure streak cleared.
    try testing.expectEqual(@as(u32, 0), rw.fail_counts[1].load(.acquire));

    // (b) Direct first-choice caught_up also clears prior fail_counts so
    // non-consecutive transient failures do not accumulate into tripping.
    Holder.r0_state = .{ .fail_probe = false, .lag_probes_remaining = 0 };
    const single = [_]*Pool{&r0};
    var rw_single = try ReadWritePool(MockPgDriver).init(testing.allocator, &primary, &single, .{
        .sticky_ms = 0,
        .lsn_wait_ms = 50,
        .on_replica_error = .fail,
        .circuit_failures = 2,
        .circuit_cooldown_ms = 60_000,
    });
    defer rw_single.deinit();
    rw_single.noteWrite();

    rw_single.noteReplicaFailure(0);
    try testing.expectEqual(@as(u32, 1), rw_single.fail_counts[0].load(.acquire));
    try testing.expectEqual(@as(?usize, 0), try rw_single.readIndex());
    try testing.expectEqual(@as(u32, 0), rw_single.fail_counts[0].load(.acquire));

    // Another single failure must NOT trip the circuit (count is 1, not 2).
    rw_single.noteReplicaFailure(0);
    try testing.expectEqual(@as(u32, 1), rw_single.fail_counts[0].load(.acquire));
    try testing.expect(!rw_single.isReplicaUnhealthy(0));
}

test "ReadWritePool detects MySQL 8 vs MariaDB 10.11 GTID queries and outcomes" {
    const Dialect = @import("../base/dialect.zig").Dialect;
    const Value = @import("../base/value.zig").Value;

    const State = struct {
        version: []const u8,
        gtid_pos: []const u8,
        wait_result: i64 = 0,
        version_queries: usize = 0,
        last_pos_sql: []const u8 = "",
        last_wait_sql: []const u8 = "",
    };

    const MockMysqlDriver = struct {
        const Self = @This();
        state: *State,

        const MockRow = struct {
            text: ?[]const u8 = null,
            int_val: ?i64 = null,

            fn getText(ptr: *anyopaque, idx: usize) ?[]const u8 {
                if (idx != 0) return null;
                return (@as(*const MockRow, @ptrCast(@alignCast(ptr)))).text;
            }
            fn getInt(ptr: *anyopaque, idx: usize) ?i64 {
                if (idx != 0) return null;
                return (@as(*const MockRow, @ptrCast(@alignCast(ptr)))).int_val;
            }
            fn getBool(_: *anyopaque, _: usize) ?bool {
                return null;
            }
            fn getFloat(_: *anyopaque, _: usize) ?f64 {
                return null;
            }
            fn getBlob(_: *anyopaque, _: usize) ?[]const u8 {
                return null;
            }
            fn isNull(_: *anyopaque, _: usize) bool {
                return false;
            }
            fn columnCount(_: *anyopaque) usize {
                return 1;
            }
            fn columnName(_: *anyopaque, _: usize) []const u8 {
                return "v";
            }
            const vtable = driver.Row.VTable{
                .getInt = getInt,
                .getFloat = getFloat,
                .getText = getText,
                .getBlob = getBlob,
                .getBool = getBool,
                .isNull = isNull,
                .columnCount = columnCount,
                .columnName = columnName,
            };
        };

        const MockRows = struct {
            row: MockRow,
            emitted: bool = false,

            fn next(ptr: *anyopaque) ?driver.Row {
                const s: *@This() = @ptrCast(@alignCast(ptr));
                if (s.emitted) return null;
                s.emitted = true;
                return .{ .ptr = &s.row, .vtable = &MockRow.vtable };
            }
            fn deinit(ptr: *anyopaque) void {
                const s: *@This() = @ptrCast(@alignCast(ptr));
                testing.allocator.destroy(s);
            }
            const vtable = driver.Rows.VTable{
                .next = next,
                .deinit = deinit,
            };
        };

        pub fn close(_: *Self) void {}
        pub fn ping(_: *Self) !void {}
        pub fn inTransaction(_: *Self) bool {
            return false;
        }
        pub fn dialect(_: *Self) Dialect {
            return Dialect.mysql;
        }
        pub fn asDriver(self: *Self) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn execFn(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            return .{ .rows_affected = 0, .last_insert_id = null };
        }
        fn queryFn(ptr: *anyopaque, _: ?*const driver.ExecutionContext, sql: []const u8, _: []const Value) driver.Error!driver.Rows {
            const self: *Self = @ptrCast(@alignCast(ptr));
            const st = testing.allocator.create(MockRows) catch return error.OutOfMemory;
            if (std.mem.eql(u8, sql, "SELECT VERSION()")) {
                self.state.version_queries += 1;
                st.* = .{ .row = .{ .text = self.state.version } };
            } else if (std.mem.indexOf(u8, sql, "gtid_executed") != null and std.mem.indexOf(u8, sql, "GTID_SUBSET") == null) {
                self.state.last_pos_sql = sql;
                st.* = .{ .row = .{ .text = self.state.gtid_pos } };
            } else if (std.mem.indexOf(u8, sql, "gtid_current_pos") != null) {
                self.state.last_pos_sql = sql;
                st.* = .{ .row = .{ .text = self.state.gtid_pos } };
            } else {
                self.state.last_wait_sql = sql;
                st.* = .{ .row = .{ .int_val = self.state.wait_result } };
            }
            return .{ .ptr = st, .vtable = &MockRows.vtable };
        }
        fn beginTxFn(_: *anyopaque) driver.Error!driver.Tx {
            return error.DriverFailed;
        }
        fn beginSavepointFn(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            return error.DriverFailed;
        }
        fn closeFn(_: *anyopaque) void {}
        fn dialectFn(_: *anyopaque) Dialect {
            return Dialect.mysql;
        }
        fn pingFn(_: *anyopaque) driver.Error!void {}
        fn inTxFn(_: *anyopaque) bool {
            return false;
        }
        const vtable = driver.Driver.VTable{
            .exec = execFn,
            .query = queryFn,
            .beginTx = beginTxFn,
            .close = closeFn,
            .dialect = dialectFn,
            .ping = pingFn,
            .inTransaction = inTxFn,
            .beginSavepoint = beginSavepointFn,
        };
    };

    const Pool = pool_mod.ConnPool(MockMysqlDriver);
    const Holder = struct {
        var primary_state: State = undefined;
        var replica_state: State = undefined;

        fn openPrimary(_: std.mem.Allocator) !MockMysqlDriver {
            return .{ .state = &primary_state };
        }
        fn openReplica(_: std.mem.Allocator) !MockMysqlDriver {
            return .{ .state = &replica_state };
        }
    };

    // --- Case 1: MySQL 8.0.36 ---
    Holder.primary_state = .{
        .version = "8.0.36",
        .gtid_pos = "3e11fa47-71ca-11e1-9e33-c80aa9429562:1-42",
    };
    Holder.replica_state = .{
        .version = "8.0.36",
        .gtid_pos = "3e11fa47-71ca-11e1-9e33-c80aa9429562:1-42",
        .wait_result = 1, // GTID_SUBSET != 0 => caught_up
    };
    {
        var primary = try Pool.init(testing.allocator, .{
            .connect = Holder.openPrimary,
            .min_connections = 1,
            .max_connections = 1,
            .max_retries = 0,
            .health_check_on_borrow = false,
        });
        defer primary.deinit();
        var replica = try Pool.init(testing.allocator, .{
            .connect = Holder.openReplica,
            .min_connections = 1,
            .max_connections = 1,
            .max_retries = 0,
            .health_check_on_borrow = false,
        });
        defer replica.deinit();

        const replicas = [_]*Pool{&replica};
        var rw = try ReadWritePool(MockMysqlDriver).init(testing.allocator, &primary, &replicas, .{
            .sticky_ms = 0,
            .lsn_wait_ms = 1,
            .on_replica_error = .fail,
        });
        defer rw.deinit();

        rw.noteWrite();
        try testing.expectEqual(@as(usize, 1), Holder.primary_state.version_queries);
        try testing.expectEqualStrings("SELECT @@GLOBAL.gtid_executed", Holder.primary_state.last_pos_sql);
        try testing.expectEqual(@as(u8, 1), rw.mysql_flavor.load(.acquire));

        // Caught up (GTID_SUBSET == 1) -> replica is selected; cached flavor skips SELECT VERSION() on replica.
        try testing.expect((try rw.read()).ptr == replica.asDriver().ptr);
        try testing.expectEqual(@as(usize, 0), Holder.replica_state.version_queries);
        try testing.expectEqualStrings("SELECT GTID_SUBSET(?, @@GLOBAL.gtid_executed)", Holder.replica_state.last_wait_sql);

        // Lagging (GTID_SUBSET == 0) -> ReplicaUnavailable under .fail.
        Holder.replica_state.wait_result = 0;
        try testing.expectError(error.ReplicaUnavailable, rw.read());
    }

    // --- Case 2: MariaDB 10.11.6-MariaDB ---
    Holder.primary_state = .{
        .version = "10.11.6-MariaDB",
        .gtid_pos = "0-1-42",
    };
    Holder.replica_state = .{
        .version = "10.11.6-MariaDB",
        .gtid_pos = "0-1-42",
        .wait_result = 0, // MASTER_GTID_WAIT == 0 => caught_up
    };
    {
        var primary = try Pool.init(testing.allocator, .{
            .connect = Holder.openPrimary,
            .min_connections = 1,
            .max_connections = 1,
            .max_retries = 0,
            .health_check_on_borrow = false,
        });
        defer primary.deinit();
        var replica = try Pool.init(testing.allocator, .{
            .connect = Holder.openReplica,
            .min_connections = 1,
            .max_connections = 1,
            .max_retries = 0,
            .health_check_on_borrow = false,
        });
        defer replica.deinit();

        const replicas = [_]*Pool{&replica};
        var rw = try ReadWritePool(MockMysqlDriver).init(testing.allocator, &primary, &replicas, .{
            .sticky_ms = 0,
            .lsn_wait_ms = 1,
            .on_replica_error = .fail,
        });
        defer rw.deinit();

        rw.noteWrite();
        try testing.expectEqual(@as(usize, 1), Holder.primary_state.version_queries);
        try testing.expectEqualStrings("SELECT @@GLOBAL.gtid_current_pos", Holder.primary_state.last_pos_sql);
        try testing.expectEqual(@as(u8, 2), rw.mysql_flavor.load(.acquire));

        // Caught up (MASTER_GTID_WAIT == 0) -> replica is selected.
        try testing.expect((try rw.read()).ptr == replica.asDriver().ptr);
        try testing.expectEqual(@as(usize, 0), Holder.replica_state.version_queries);
        try testing.expectEqualStrings("SELECT MASTER_GTID_WAIT(?, 0)", Holder.replica_state.last_wait_sql);

        // Lagging (MASTER_GTID_WAIT == -1) -> ReplicaUnavailable under .fail.
        Holder.replica_state.wait_result = -1;
        try testing.expectError(error.ReplicaUnavailable, rw.read());

        // Monotonicity guard: an older single-domain MariaDB GTID ("0-1-42")
        // must not overwrite a newer recorded position ("0-1-43"), while a
        // newer one ("0-1-44") advances it.
        const RwType = ReadWritePool(MockMysqlDriver);
        try testing.expect(RwType.isOlderSingleDomainMariaDbGtid("0-1-42", "0-1-43"));
        try testing.expect(RwType.isOlderSingleDomainMariaDbGtid("0-1-43", "0-1-43"));
        try testing.expect(!RwType.isOlderSingleDomainMariaDbGtid("0-1-44", "0-1-43"));
        try testing.expect(!RwType.isOlderSingleDomainMariaDbGtid("0-2-10", "0-1-43"));
        try testing.expect(!RwType.isOlderSingleDomainMariaDbGtid("1-1-10", "0-1-43"));
        try testing.expect(!RwType.isOlderSingleDomainMariaDbGtid("0-1-42,1-2-5", "0-1-43"));
        try testing.expect(!RwType.isOlderSingleDomainMariaDbGtid("not-a-gtid", "0-1-43"));

        var pos_buf: [64]u8 = undefined;
        Holder.primary_state.gtid_pos = "0-1-43";
        rw.noteWrite();
        try testing.expectEqualStrings("0-1-43", rw.copyWritePos(&pos_buf).?);

        Holder.primary_state.gtid_pos = "0-1-42";
        rw.noteWrite();
        try testing.expectEqualStrings("0-1-43", rw.copyWritePos(&pos_buf).?);

        Holder.primary_state.gtid_pos = "0-1-44";
        rw.noteWrite();
        try testing.expectEqualStrings("0-1-44", rw.copyWritePos(&pos_buf).?);
    }
}
