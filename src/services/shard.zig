//! Shard routing for zent - maps a tenant_id (or a string key) to a per-shard
//! generated Client or connection pool. Pure routing (explicit map with hash
//! fallback), mirroring zmsaas/zigmodu ShardRouter without owning sqlx pools:
//! the app opens one driver / pool per shard and hands them to `ShardSet` /
//! `PoolSet`.
//!
//! Usage (i64 tenant):
//!   const Shards = zent.shard.ShardSet(infos);
//!   var router = try zent.shard.ShardRouter.init(allocator, 2);
//!   defer router.deinit();
//!   try router.assignTenant(1, 0);   // explicit
//!   try router.assignTenant(2, 1);
//!   // `router` is borrowed, not absorbed: the caller keeps it alive and
//!   // releases it itself.
//!   var shards = try Shards.init(allocator, router, &.{ client_a, client_b });
//!   defer shards.deinit();
//!   const client = shards.clientForTenant(tenant_id);  // routed *Client
//!
//! Usage (string key — conversation_id / user_id, issue #5):
//!   var keys = try zent.shard.StringShardRouter.init(allocator, 4);
//!   defer keys.deinit();
//!   try keys.assign("si_a_b", 0);
//!   const idx = keys.route("sg_42");           // stable hash fallback
//!   var pools = try zent.shard.PoolSet(Pg).init(allocator, keys.shard_count, &.{ &p0, &p1, &p2, &p3 }, .{});
//!   defer pools.deinit();
//!   const drv = try pools.driverForKey(&keys, "si_a_b");

const std = @import("std");
const codegen = @import("../codegen/client.zig");
const TypeInfo = @import("../codegen/graph.zig").TypeInfo;
const pool_mod = @import("../sql/pool.zig");
const driver = @import("../sql/driver.zig");

fn nowMonoMs() i64 {
    return @max(@as(i64, 0), @divTrunc(driver.monotonicNs(), std.time.ns_per_ms));
}

/// Tenant-to-shard routing: explicit map first, hash fallback otherwise.
pub const ShardRouter = struct {
    allocator: std.mem.Allocator,
    shard_count: usize,
    tenant_map: std.AutoHashMap(i64, usize),

    /// A router must own at least one shard: `route` computes
    /// `hash % shard_count`, so a zero count would divide by zero (panic in
    /// Debug/ReleaseSafe, UB in ReleaseFast). Rejecting it here keeps every
    /// constructed router well-formed, so `route` can stay infallible.
    pub fn init(allocator: std.mem.Allocator, shard_count: usize) !ShardRouter {
        if (shard_count == 0) return error.InvalidShardCount;
        return .{
            .allocator = allocator,
            .shard_count = shard_count,
            .tenant_map = std.AutoHashMap(i64, usize).init(allocator),
        };
    }

    pub fn deinit(self: *ShardRouter) void {
        self.tenant_map.deinit();
        self.* = undefined;
    }

    /// Pin a tenant to a shard index (must be < shard_count).
    pub fn assignTenant(self: *ShardRouter, tenant_id: i64, shard_index: usize) !void {
        if (shard_index >= self.shard_count) return error.InvalidShardIndex;
        try self.tenant_map.put(tenant_id, shard_index);
    }

    /// Route a tenant: explicit mapping wins, otherwise a stable hash.
    pub fn route(self: *const ShardRouter, tenant_id: i64) usize {
        if (self.tenant_map.get(tenant_id)) |idx| return idx;
        // `init` rejects shard_count == 0; this assert documents the
        // invariant the modulo relies on for instances forged by struct
        // literal, which would otherwise be silent UB in ReleaseFast.
        std.debug.assert(self.shard_count > 0);
        // @intCast panics (Debug/ReleaseSafe) or is UB (ReleaseFast) for
        // negative ids; @bitCast gives a deterministic two's-complement
        // modulo for any value. Negative tenant ids remain unsupported
        // semantically, but routing must not crash on them.
        const hash: u64 = @bitCast(tenant_id);
        return @intCast(hash % self.shard_count);
    }

    /// Idempotently move a tenant to `new_index` (rebalance). No-op when the
    /// tenant is already routed there — whether via an explicit mapping or
    /// the hash fallback — so re-running a rebalance plan is safe.
    pub fn moveTenant(self: *ShardRouter, tenant_id: i64, new_index: usize) !bool {
        if (new_index >= self.shard_count) return error.InvalidShardIndex;
        if (self.route(tenant_id) == new_index) return false;
        try self.tenant_map.put(tenant_id, new_index);
        return true;
    }
};

/// FNV-1a 64-bit over arbitrary bytes — stable across process restarts, good
/// enough for shard placement (not a crypto hash).
fn fnv1a64(bytes: []const u8) u64 {
    var hash: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        hash ^= b;
        hash *%= 0x100000001b3;
    }
    return hash;
}

/// String-key twin of `ShardRouter` for conversation / user ids (`si_…`,
/// `sg_…`, opaque tokens). Explicit `assign` wins; otherwise FNV-1a over the
/// key bytes. An **empty** key is refused (`error.EmptyShardKey`) — there is
/// no portable meaning for "no id", and hashing `""` would silently pile every
/// blank caller onto shard 0.
pub const StringShardRouter = struct {
    allocator: std.mem.Allocator,
    shard_count: usize,
    /// Owned keys (allocator.dupe on assign).
    key_map: std.StringHashMap(usize),

    pub fn init(allocator: std.mem.Allocator, shard_count: usize) !StringShardRouter {
        if (shard_count == 0) return error.InvalidShardCount;
        return .{
            .allocator = allocator,
            .shard_count = shard_count,
            .key_map = std.StringHashMap(usize).init(allocator),
        };
    }

    pub fn deinit(self: *StringShardRouter) void {
        var it = self.key_map.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.key_map.deinit();
        self.* = undefined;
    }

    /// Pin a key to a shard. The key bytes are copied; empty keys are refused.
    pub fn assign(self: *StringShardRouter, key: []const u8, shard_index: usize) !void {
        if (key.len == 0) return error.EmptyShardKey;
        if (shard_index >= self.shard_count) return error.InvalidShardIndex;
        // Lookup by content: updating an existing entry keeps the owned key.
        // Do NOT call `key_map.put(key, shard_index)`: `HashMap.put` overwrites
        // `key_ptr.*` with the caller's borrowed slice, leaking the previously
        // duped key and causing `deinit()` to free a non-owned slice.
        if (self.key_map.getPtr(key)) |val_ptr| {
            val_ptr.* = shard_index;
            return;
        }
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        try self.key_map.put(owned, shard_index);
    }

    /// Explicit map wins; otherwise a stable FNV-1a hash. Empty → `EmptyShardKey`.
    pub fn route(self: *const StringShardRouter, key: []const u8) !usize {
        if (key.len == 0) return error.EmptyShardKey;
        if (self.key_map.get(key)) |idx| return idx;
        std.debug.assert(self.shard_count > 0);
        return @intCast(fnv1a64(key) % self.shard_count);
    }

    /// Idempotent rebalance. Returns true when the mapping changed.
    pub fn move(self: *StringShardRouter, key: []const u8, new_index: usize) !bool {
        if (key.len == 0) return error.EmptyShardKey;
        if (new_index >= self.shard_count) return error.InvalidShardIndex;
        const cur = try self.route(key);
        if (cur == new_index) {
            // Still pin explicitly so a later shard_count change cannot move it.
            if (self.key_map.get(key) == null) try self.assign(key, new_index);
            return false;
        }
        try self.assign(key, new_index);
        return true;
    }
};

/// N borrowed `ConnPool(D)` pointers selected by a router index. Pools are
/// **not** owned — the caller creates, sizes and deinits each one (so a dead
/// shard's pool can be replaced without tearing down the set). Pair with
/// `StringShardRouter` or `ShardRouter` (cast i64 route to index).
///
/// Per-shard circuit (issue #7): consecutive `noteShardFailure` trips a shard
/// for `circuit_cooldown_ms`. There is **no** cross-shard fallback — routing
/// another key's data to a healthy peer would be wrong — so an open circuit
/// surfaces `error.ShardUnavailable` (map to 503). Replace the pool under
/// `at(i)` and call `noteShardSuccess(i)` when the shard is back.
pub fn PoolSet(comptime D: type) type {
    const Pool = pool_mod.ConnPool(D);
    return struct {
        const Self = @This();

        pub const Options = struct {
            /// Consecutive `noteShardFailure` calls before a shard trips.
            circuit_failures: u32 = 3,
            /// How long a tripped shard stays out, in ms.
            circuit_cooldown_ms: u32 = 5_000,
        };

        allocator: std.mem.Allocator,
        pools: []*Pool,
        options: Options,
        fail_counts: []std.atomic.Value(u32),
        unhealthy_until_ms: []std.atomic.Value(i64),
        /// How many times a routed request hit an open circuit.
        shard_unhealthy_total: std.atomic.Value(u64) = .init(0),

        pub fn init(allocator: std.mem.Allocator, shard_count: usize, pools: []const *Pool, options: Options) !Self {
            if (shard_count == 0) return error.InvalidShardCount;
            if (pools.len != shard_count) return error.ShardCountMismatch;
            const owned = try allocator.dupe(*Pool, pools);
            errdefer allocator.free(owned);
            const fails = try allocator.alloc(std.atomic.Value(u32), shard_count);
            errdefer allocator.free(fails);
            const until = try allocator.alloc(std.atomic.Value(i64), shard_count);
            errdefer allocator.free(until);
            for (fails, until) |*f, *u| {
                f.* = .init(0);
                u.* = .init(0);
            }
            return .{
                .allocator = allocator,
                .pools = owned,
                .options = options,
                .fail_counts = fails,
                .unhealthy_until_ms = until,
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.fail_counts);
            self.allocator.free(self.unhealthy_until_ms);
            self.allocator.free(self.pools);
            self.* = undefined;
        }

        /// Raw pool pointer — does **not** consult the circuit. Prefer
        /// `poolForKey` / `poolForTenantChecked` for request paths.
        pub fn at(self: *Self, index: usize) *Pool {
            std.debug.assert(index < self.pools.len);
            return self.pools[index];
        }

        pub fn driverAt(self: *Self, index: usize) driver.Driver {
            return self.at(index).asDriver();
        }

        pub fn noteShardFailure(self: *Self, index: usize) void {
            if (index >= self.pools.len) return;
            // Saturate at maxInt(u32) so sustained outages cannot panic on u32
            // overflow or wrap the failure counter back to 0.
            var cur = self.fail_counts[index].load(.monotonic);
            const n = while (true) {
                const next = cur +| 1;
                if (next == cur) break cur;
                if (self.fail_counts[index].cmpxchgWeak(cur, next, .monotonic, .monotonic)) |actual| {
                    cur = actual;
                } else break next;
            };
            if (n >= self.options.circuit_failures) {
                const until = nowMonoMs() +| @as(i64, @intCast(self.options.circuit_cooldown_ms));
                _ = self.unhealthy_until_ms[index].rmw(.Max, until, .release);
            }
        }

        pub fn noteShardSuccess(self: *Self, index: usize) void {
            if (index >= self.pools.len) return;
            self.fail_counts[index].store(0, .release);
            self.unhealthy_until_ms[index].store(0, .release);
        }

        pub fn isShardUnhealthy(self: *const Self, index: usize) bool {
            if (index >= self.pools.len) return true;
            const until = self.unhealthy_until_ms[index].load(.acquire);
            if (until == 0) return false;
            return nowMonoMs() < until;
        }

        /// Ping every shard; failures feed the circuit, successes clear it.
        pub fn probeShards(self: *Self) void {
            for (self.pools, 0..) |pool, i| {
                pool.asDriver().ping() catch {
                    self.noteShardFailure(i);
                    continue;
                };
                self.noteShardSuccess(i);
            }
        }

        fn requireHealthy(self: *Self, index: usize) error{ShardUnavailable}!void {
            if (!self.isShardUnhealthy(index)) return;
            _ = self.shard_unhealthy_total.fetchAdd(1, .monotonic);
            return error.ShardUnavailable;
        }

        pub fn poolForKey(self: *Self, router: *const StringShardRouter, key: []const u8) !*Pool {
            const index = try router.route(key);
            try self.requireHealthy(index);
            return self.at(index);
        }

        pub fn driverForKey(self: *Self, router: *const StringShardRouter, key: []const u8) !driver.Driver {
            return (try self.poolForKey(router, key)).asDriver();
        }

        /// Infallible route — does **not** consult the circuit (legacy shape).
        /// Prefer `poolForTenantChecked` when a dead shard must surface 503.
        pub fn poolForTenant(self: *Self, router: *const ShardRouter, tenant_id: i64) *Pool {
            return self.at(router.route(tenant_id));
        }

        pub fn poolForTenantChecked(self: *Self, router: *const ShardRouter, tenant_id: i64) error{ShardUnavailable}!*Pool {
            const index = router.route(tenant_id);
            try self.requireHealthy(index);
            return self.at(index);
        }

        pub fn driverForTenant(self: *Self, router: *const ShardRouter, tenant_id: i64) error{ShardUnavailable}!driver.Driver {
            return (try self.poolForTenantChecked(router, tenant_id)).asDriver();
        }
    };
}

/// A set of per-shard root Clients plus the router that selects among them.
pub fn ShardSet(comptime infos: []const TypeInfo) type {
    return struct {
        /// The generated root client the set routes among. Public so callers
        /// can type a client slice (`[]const Shards.RootClient`) without
        /// reaching for `codegen.Client` themselves.
        pub const RootClient = codegen.Client(infos);
        const Self = @This();

        allocator: std.mem.Allocator,
        router: ShardRouter,
        clients: []RootClient,

        /// Assemble the shard set. `router` is **borrowed**: the caller keeps
        /// it alive and releases it itself — `deinit` below frees only the
        /// client copy. (`clients` is copied; the copy is what
        /// `clientForTenant` hands out.)
        ///
        /// The by-value parameter hides one aliasing rule: a `ShardRouter`
        /// copy shares the routing map's storage only until a `put` grows it,
        /// and a growth re-points the map **inside the copy that grew** — the
        /// other copy is left holding a freed pointer. So finish mutating the
        /// router before `init` (the module example does) and afterwards
        /// route through the set; if tenants must be assigned while the set
        /// is live, go through `shards.router` — one copy receives every
        /// mutation, and that same copy is the one to `deinit`.
        pub fn init(allocator: std.mem.Allocator, router: ShardRouter, clients: []const RootClient) !Self {
            if (clients.len != router.shard_count) return error.ShardCountMismatch;
            return .{
                .allocator = allocator,
                .router = router,
                .clients = try allocator.dupe(RootClient, clients),
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.clients);
            self.* = undefined;
        }

        /// Shard index for a tenant.
        pub fn shardOf(self: *const Self, tenant_id: i64) usize {
            return self.router.route(tenant_id);
        }

        /// Routed root client for a tenant.
        pub fn clientForTenant(self: *Self, tenant_id: i64) *RootClient {
            return &self.clients[self.shardOf(tenant_id)];
        }

        /// Client by shard index. Asserts `index < shard_count`: internal
        /// callers derive the index from `route`, which is always in range.
        pub fn clientAt(self: *Self, index: usize) *RootClient {
            std.debug.assert(index < self.clients.len);
            return &self.clients[index];
        }

        /// Idempotent rebalance: move a tenant to another shard. Returns true
        /// when the routing actually changed.
        pub fn rebalance(self: *Self, tenant_id: i64, to_shard: usize) !bool {
            return self.router.moveTenant(tenant_id, to_shard);
        }
    };
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

const testing = std.testing;

test "ShardRouter explicit map + hash fallback" {
    var router = try ShardRouter.init(testing.allocator, 3);
    defer router.deinit();
    try router.assignTenant(10, 1);
    try router.assignTenant(20, 2);
    try testing.expectEqual(@as(usize, 1), router.route(10));
    try testing.expectEqual(@as(usize, 2), router.route(20));
    // Unassigned tenant falls back to a stable hash.
    try testing.expectEqual(router.route(7), router.route(7));
    try testing.expect(router.route(7) < 3);
    try testing.expectError(error.InvalidShardIndex, router.assignTenant(1, 9));
}

test "ShardRouter moveTenant is idempotent" {
    var router = try ShardRouter.init(testing.allocator, 3);
    defer router.deinit();
    try router.assignTenant(10, 1);
    // Already explicit -> no-op.
    try testing.expect(!try router.moveTenant(10, 1));
    // Real move.
    try testing.expect(try router.moveTenant(10, 2));
    try testing.expectEqual(@as(usize, 2), router.route(10));
    // Move back -> real change again.
    try testing.expect(try router.moveTenant(10, 1));
    // Hash-routed tenant (route(7) != 0): pinning to a different shard is a
    // real change; repeating the same move is a no-op.
    const hash_shard = router.route(7);
    const other = if (hash_shard == 0) @as(usize, 1) else @as(usize, 0);
    try testing.expect(try router.moveTenant(7, other));
    try testing.expect(!try router.moveTenant(7, other));
    try testing.expectError(error.InvalidShardIndex, router.moveTenant(7, 9));
}

test "ShardSet routes writes to the tenant's shard" {
    const allocator = testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("../codegen/graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("../codegen/client.zig");
    const deinitEntity = @import("../codegen/entity.zig").deinitEntity;

    const Account = Schema("Account", .{
        .fields = &.{
            field.Int("tenant_id"),
            field.String("name"),
        },
    });
    const graph = comptime buildGraph(&.{Account});
    const infos = graph.types;
    const Shards = ShardSet(infos);

    // Two shards, both migrated.
    var shard_a = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer shard_a.close();
    var shard_b = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer shard_b.close();
    try migrate.migrateSchema(allocator, shard_a.asDriver(), infos);
    try migrate.migrateSchema(allocator, shard_b.asDriver(), infos);

    const client_a = client_mod.makeClient(infos, allocator, shard_a.asDriver());
    const client_b = client_mod.makeClient(infos, allocator, shard_b.asDriver());

    var router = try ShardRouter.init(allocator, 2);
    // The router is borrowed by the shard set, not absorbed: the caller owns
    // and releases it (the old transfer shape leaked it here).
    defer router.deinit();
    try router.assignTenant(1, 0);
    try router.assignTenant(2, 1);
    const clients: []const Shards.RootClient = &.{ client_a, client_b };
    var shards = try Shards.init(allocator, router, clients);
    defer shards.deinit();

    // Write tenant 1's account to shard A, tenant 2's to shard B.
    {
        var b = try shards.clientForTenant(1).account.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", @as(i64, 1));
        _ = try b.setFieldValue("name", "acme-a");
        var row = try b.Save();
        defer deinitEntity(infos, infos[0], &row, allocator);
    }
    {
        var b = try shards.clientForTenant(2).account.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", @as(i64, 2));
        _ = try b.setFieldValue("name", "globex-b");
        var row = try b.Save();
        defer deinitEntity(infos, infos[0], &row, allocator);
    }

    // Each shard only sees its own row.
    inline for (.{ .{ 0, "acme-a" }, .{ 1, "globex-b" } }) |case| {
        var q = shards.clientAt(case[0]).account.Query();
        defer q.deinit();
        const rows = try q.All();
        defer {
            for (rows.items) |*e| deinitEntity(infos, infos[0], e, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 1), rows.items.len);
        try testing.expectEqualStrings(case[1], rows.items[0].name);
    }
}

test "ShardRouter routes negative tenant ids without crashing" {
    var router = try ShardRouter.init(testing.allocator, 4);
    defer router.deinit();
    // Negative ids must not panic/UB: route() uses @bitCast (two's-complement)
    // rather than @intCast so routing stays deterministic for any i64.
    const a = router.route(-5);
    const b = router.route(-5);
    try testing.expectEqual(a, b);
    try testing.expect(a < 4);
    try testing.expect(router.route(-1) < 4);
}

test "ShardSet.init rejects shard count mismatch" {
    const allocator = testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("../codegen/graph.zig").buildGraph;

    const Account = Schema("Account", .{
        .fields = &.{
            field.Int("tenant_id"),
        },
    });
    const infos = comptime buildGraph(&.{Account}).types;
    const Shards = ShardSet(infos);

    var router = try ShardRouter.init(allocator, 2);
    defer router.deinit();
    const empty: []const Shards.RootClient = &.{};
    try testing.expectError(error.ShardCountMismatch, Shards.init(allocator, router, empty));
}

test "ShardRouter.init rejects zero shards" {
    // Fail-closed: a 0-shard router would make `route` divide by zero
    // (panic in Debug/ReleaseSafe, UB in ReleaseFast), so construction is
    // the only place that can reject it — `route` itself stays infallible.
    try testing.expectError(error.InvalidShardCount, ShardRouter.init(testing.allocator, 0));
}

test "StringShardRouter explicit map + hash fallback + empty refuse" {
    var router = try StringShardRouter.init(testing.allocator, 4);
    defer router.deinit();
    try router.assign("si_a_b", 1);
    try testing.expectEqual(@as(usize, 1), try router.route("si_a_b"));
    const a = try router.route("sg_42");
    const b = try router.route("sg_42");
    try testing.expectEqual(a, b);
    try testing.expect(a < 4);
    try testing.expectError(error.EmptyShardKey, router.route(""));
    try testing.expectError(error.EmptyShardKey, router.assign("", 0));
    try testing.expectError(error.InvalidShardIndex, router.assign("x", 9));
}

test "StringShardRouter move is idempotent and PoolSet routes by key" {
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const Pool = pool_mod.ConnPool(SQLiteDriver);
    const allocator = testing.allocator;

    var router = try StringShardRouter.init(allocator, 2);
    defer router.deinit();
    // Same contract as i64 moveTenant: already-routed (hash or explicit) is a
    // no-op — pick the other shard so the first move is a real change.
    const hash = try router.route("si_a_b");
    const other: usize = if (hash == 0) 1 else 0;
    try testing.expect(try router.move("si_a_b", other));
    try testing.expect(!try router.move("si_a_b", other));
    try testing.expect(try router.move("si_a_b", hash));
    try testing.expectEqual(hash, try router.route("si_a_b"));

    const open = struct {
        fn f(a: std.mem.Allocator) !SQLiteDriver {
            return SQLiteDriver.open(a, ":memory:");
        }
    }.f;
    var p0 = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer p0.deinit();
    var p1 = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer p1.deinit();

    const pools_arr = [_]*Pool{ &p0, &p1 };
    var set = try PoolSet(SQLiteDriver).init(allocator, 2, &pools_arr, .{});
    defer set.deinit();
    const expected: *Pool = if (hash == 0) &p0 else &p1;
    try testing.expect((try set.poolForKey(&router, "si_a_b")) == expected);
    try testing.expectError(error.EmptyShardKey, set.driverForKey(&router, ""));

    // Per-shard circuit: trip the routed shard → ShardUnavailable; peer key
    // on the other shard still works (no cross-shard fallback).
    const bad_idx = try router.route("si_a_b");
    var set2 = try PoolSet(SQLiteDriver).init(allocator, 2, &pools_arr, .{
        .circuit_failures = 1,
        .circuit_cooldown_ms = 60_000,
    });
    defer set2.deinit();
    set2.noteShardFailure(bad_idx);
    try testing.expect(set2.isShardUnhealthy(bad_idx));
    try testing.expectError(error.ShardUnavailable, set2.poolForKey(&router, "si_a_b"));
    // Force a key onto the healthy peer via assign so the other shard is hit.
    const peer: usize = if (bad_idx == 0) 1 else 0;
    try router.assign("si_peer", peer);
    try testing.expect((try set2.poolForKey(&router, "si_peer")) == set2.at(peer));
}

test "StringShardRouter hash distribution is not collapsed onto one shard" {
    var router = try StringShardRouter.init(testing.allocator, 4);
    defer router.deinit();
    var seen: [4]bool = @splat(false);
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        var buf: [16]u8 = undefined;
        const key = try std.fmt.bufPrint(&buf, "si_{d}", .{i});
        seen[try router.route(key)] = true;
    }
    var distinct: usize = 0;
    for (seen) |s| {
        if (s) distinct += 1;
    }
    try testing.expect(distinct >= 2);
}

test "StringShardRouter.assign updating an existing key keeps owned key without leak or invalid free" {
    var router = try StringShardRouter.init(testing.allocator, 4);
    defer router.deinit();

    try router.assign("conv_1", 0);
    // Overwrite using a stack-local slice: previously `key_map.put` replaced
    // the owned heap key with the stack slice, leaking the original dupe and
    // calling `allocator.free` on stack memory in `deinit()`.
    {
        var stack_buf: [6]u8 = "conv_1".*;
        try router.assign(&stack_buf, 2);
        @memset(&stack_buf, 'X');
    }
    try testing.expectEqual(@as(usize, 2), try router.route("conv_1"));

    // Overwrite again via `move` and string literal.
    try testing.expect(try router.move("conv_1", 3));
    try testing.expectEqual(@as(usize, 3), try router.route("conv_1"));
}

test "PoolSet.noteShardFailure saturates at maxInt(u32) without overflow" {
    const allocator = testing.allocator;
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const Pool = pool_mod.ConnPool(SQLiteDriver);

    const open = struct {
        fn f(a: std.mem.Allocator) !SQLiteDriver {
            return SQLiteDriver.open(a, ":memory:");
        }
    }.f;
    var p0 = try Pool.init(allocator, .{
        .connect = open,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .health_check_on_borrow = false,
    });
    defer p0.deinit();

    const pools_arr = [_]*Pool{&p0};
    var set = try PoolSet(SQLiteDriver).init(allocator, 1, &pools_arr, .{
        .circuit_failures = 3,
        .circuit_cooldown_ms = 60_000,
    });
    defer set.deinit();

    set.fail_counts[0].store(std.math.maxInt(u32), .monotonic);
    set.noteShardFailure(0);
    try testing.expectEqual(std.math.maxInt(u32), set.fail_counts[0].load(.monotonic));
    try testing.expect(set.isShardUnhealthy(0));
    // `shard_unhealthy_total` counts routed requests hitting an open circuit,
    // not `noteShardFailure` probes.
    try testing.expectEqual(@as(u64, 0), set.shard_unhealthy_total.load(.monotonic));
}
