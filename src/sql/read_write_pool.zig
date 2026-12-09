//! Explicit primary + read-replica pool set.
//!
//! Does **not** rewrite fluent CRUD: callers pick `write()` / `read()` /
//! `readYourWrites()` and hand the resulting `driver.Driver` to a client (or
//! open two clients). That keeps interceptor / privacy / transaction
//! semantics on a single connection role instead of guessing per statement.
//!
//! Write-then-read consistency: after `noteWrite()` (or any `write()` borrow
//! path the app marks), `read()` sticks to the primary for `sticky_ms`
//! wall-clock milliseconds. LSN wait is deferred — sticky-primary covers the
//! "just sent a message, list must see it" case without talking to the replica
//! lag API.
//!
//! Replica failure policy (issue #7): `Options.on_replica_error` + a per-replica
//! circuit (`circuit_failures` / `circuit_cooldown_ms`). Callers that observe a
//! dead replica call `noteReplicaFailure(i)`; successes call
//! `noteReplicaSuccess(i)`. `read()` / `readIndex()` skip open circuits.
//! `probeReplicas()` pings each replica once and updates the circuit.

const std = @import("std");
const driver = @import("driver.zig");
const pool_mod = @import("pool.zig");
const walltime = @import("walltime.zig");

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
        /// Wall-clock ms until which `read()` must use the primary.
        sticky_until_ms: std.atomic.Value(i64) = .init(0),
        /// Per-replica consecutive failure counts (length == read_pools.len).
        fail_counts: []std.atomic.Value(u32),
        /// Per-replica "unhealthy until" wall-clock ms (0 = healthy).
        unhealthy_until_ms: []std.atomic.Value(i64),
        /// How many times a replica was skipped because its circuit was open.
        replica_unhealthy_total: std.atomic.Value(u64) = .init(0),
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
        /// primary until `sticky_ms` elapses (wall clock).
        pub fn noteWrite(self: *Self) void {
            if (self.options.sticky_ms == 0) return;
            const until = walltime.nowMilli() + @as(i64, @intCast(self.options.sticky_ms));
            self.sticky_until_ms.store(until, .release);
        }

        /// Record a failure against replica `index` (trip after
        /// `circuit_failures`). Out-of-range is a no-op.
        pub fn noteReplicaFailure(self: *Self, index: usize) void {
            if (index >= self.read_pools.len) return;
            const n = self.fail_counts[index].fetchAdd(1, .monotonic) + 1;
            if (n >= self.options.circuit_failures) {
                const until = walltime.nowMilli() + @as(i64, @intCast(self.options.circuit_cooldown_ms));
                self.unhealthy_until_ms[index].store(until, .release);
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
            return walltime.nowMilli() < until;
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
            const idx = try self.readIndex();
            if (idx == null) return self.write_pool.asDriver();
            return self.read_pools[idx.?].asDriver();
        }

        /// Like `read`, but returns the replica index (`null` = primary was
        /// chosen). Useful for metrics labels and for `noteReplicaFailure`.
        pub fn readIndex(self: *Self) error{ReplicaUnavailable}!?usize {
            if (self.read_pools.len == 0) return null;
            if (self.options.sticky_ms > 0) {
                const until = self.sticky_until_ms.load(.acquire);
                if (walltime.nowMilli() < until) return null;
            }

            const n = self.read_pools.len;
            const start = self.rr.fetchAdd(1, .monotonic) % n;
            var tried: usize = 0;
            while (tried < n) : (tried += 1) {
                const i = (start + tried) % n;
                if (self.isReplicaUnhealthy(i)) {
                    _ = self.replica_unhealthy_total.fetchAdd(1, .monotonic);
                    continue;
                }
                return i;
            }

            return switch (self.options.on_replica_error) {
                .fallback_primary => null,
                .fail, .retry_other_replica => error.ReplicaUnavailable,
            };
        }

        /// True when `read()` would currently prefer the primary because of
        /// the sticky window (useful in tests / metrics).
        pub fn isSticky(self: *const Self) bool {
            if (self.options.sticky_ms == 0) return false;
            return walltime.nowMilli() < self.sticky_until_ms.load(.acquire);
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
