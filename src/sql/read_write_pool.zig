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
//! lag API. See issue #4.

const std = @import("std");
const driver = @import("driver.zig");
const pool_mod = @import("pool.zig");
const walltime = @import("walltime.zig");

pub fn ReadWritePool(comptime D: type) type {
    const Pool = pool_mod.ConnPool(D);
    return struct {
        const Self = @This();

        pub const Options = struct {
            /// How long after a write `read()` keeps using the primary, in ms.
            /// Zero disables sticky behaviour (every `read()` may hit a replica).
            sticky_ms: u32 = 1_000,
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

        pub fn init(write_pool: *Pool, read_pools: []const *Pool, options: Options) Self {
            return .{
                .write_pool = write_pool,
                .read_pools = read_pools,
                .options = options,
            };
        }

        /// Always the primary. Call `noteWrite` after a write when the next
        /// read in this request must see it (or call this and let the caller
        /// use `readYourWrites` for that read).
        pub fn write(self: *Self) driver.Driver {
            return self.write_pool.asDriver();
        }

        /// Primary, ignoring replicas. Use for "read your writes" in the same
        /// request without relying on the sticky window.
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

        /// Replica when available and outside the sticky window; otherwise
        /// primary. A zero-length `read_pools` always returns the primary.
        pub fn read(self: *Self) driver.Driver {
            if (self.read_pools.len == 0) return self.write_pool.asDriver();
            if (self.options.sticky_ms > 0) {
                const until = self.sticky_until_ms.load(.acquire);
                if (walltime.nowMilli() < until) return self.write_pool.asDriver();
            }
            const i = self.rr.fetchAdd(1, .monotonic) % self.read_pools.len;
            return self.read_pools[i].asDriver();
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
    var rw = ReadWritePool(SQLiteDriver).init(&primary, &reads, .{ .sticky_ms = 0 });

    try testing.expect(rw.write().ptr == primary.asDriver().ptr);
    try testing.expect(rw.readYourWrites().ptr == primary.asDriver().ptr);
    try testing.expect(rw.read().ptr == replica.asDriver().ptr);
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
    var rw = ReadWritePool(SQLiteDriver).init(&primary, &reads, .{ .sticky_ms = 60_000 });
    try testing.expect(rw.read().ptr == replica.asDriver().ptr);
    rw.noteWrite();
    try testing.expect(rw.isSticky());
    try testing.expect(rw.read().ptr == primary.asDriver().ptr);
}
