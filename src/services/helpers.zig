//! High-level environment assemblers for zent - the production wiring layer
//! on top of the generated client: single-store, pooled (thread-safe),
//! sharded, and a test factory. Lifted from the ZigModu example
//! `_shared/zent_helpers.zig` into the framework so apps don't copy-paste.

const std = @import("std");
const codegen = @import("../codegen/client.zig");
const sql_pool = @import("../sql/pool.zig");
const sql_schema = @import("../migrate.zig");
const ddl = @import("../migrate/ddl.zig");
const sql_sqlite = @import("../sql/sqlite.zig");
const sql_driver = @import("../sql/driver.zig");
const shard_mod = @import("shard.zig");
const zent_log = @import("../base/log.zig");

comptime {
    if (!@hasDecl(sql_schema, "migrateSchemaWithOptions")) {
        @compileError("zent.helpers requires zent.sql_schema.migrateSchemaWithOptions");
    }
}

/// RAII wrapper for the standard single-store lifecycle:
/// open driver -> migrate schema -> make client -> close on deinit.
pub fn StoreEnv(comptime Driver: type, comptime Infos: anytype) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        /// Driver is heap-allocated so its address is stable: the generated
        /// Client stores `Driver.ptr` (a pointer to this instance), and
        /// StoreEnv is returned/copied by value - a stack-allocated driver
        /// would leave the client's ptr dangling after the move.
        driver_ptr: *Driver,
        client: codegen.Client(Infos),
        owns_driver: bool,

        /// Open a file-backed store with default migrate options.
        pub fn open(allocator: std.mem.Allocator, path: []const u8) !Self {
            return openWith(allocator, path, .{});
        }

        /// Open an in-memory store (single connection).
        pub fn inMemory(allocator: std.mem.Allocator) !Self {
            return open(allocator, ":memory:");
        }

        /// Open with explicit MigrateOptions.
        pub fn openWith(
            allocator: std.mem.Allocator,
            path: []const u8,
            opts: sql_schema.MigrateOptions,
        ) !Self {
            const driver_ptr = try allocator.create(Driver);
            errdefer allocator.destroy(driver_ptr);
            driver_ptr.* = try Driver.open(allocator, path);
            errdefer driver_ptr.close();

            try sql_schema.migrateSchemaWithOptions(
                allocator,
                driver_ptr.asDriver(),
                Infos,
                opts,
            );

            return .{
                .allocator = allocator,
                .driver_ptr = driver_ptr,
                .client = codegen.makeClient(Infos, allocator, driver_ptr.asDriver()),
                .owns_driver = true,
            };
        }

        pub fn deinit(self: *Self) void {
            if (self.owns_driver) {
                // Release a chain registered via `Client.UseInterceptor` on
                // `env.client`; a no-op when no interceptor was registered.
                codegen.DeinitClient(Infos, &self.client);
                self.driver_ptr.close();
                self.allocator.destroy(self.driver_ptr);
                self.owns_driver = false;
            }
            // Deliberately no `self.* = undefined` poison: the `owns_driver`
            // flag is a move-out guard that keeps a second deinit a defined
            // no-op, so the struct stays readable after release.
        }

        /// Raw driver access (ad-hoc SQL, migrations, testing).
        pub fn driver(self: *Self) sql_driver.Driver {
            return self.driver_ptr.asDriver();
        }
    };
}

/// Test environment factory: each instance is an isolated in-memory store
/// with fresh migrations. `reset()` drops all schema tables and re-migrates
/// them while retaining the same single connection.
pub fn TestEnv(comptime schemas: anytype) type {
    const Store = StoreEnv(sql_sqlite.SQLiteDriver, schemas);

    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        store: Store,

        pub const Client = codegen.Client(schemas);

        pub fn init(allocator: std.mem.Allocator) !Self {
            var store = try Store.inMemory(allocator);
            errdefer store.deinit();
            return .{ .allocator = allocator, .store = store };
        }

        /// Drop every schema view, M2M junction table, entity table, and the
        /// migration history, then re-migrate.
        pub fn reset(self: *Self) !void {
            const driver = self.store.driver_ptr.asDriver();
            const restore_fk = self.store.driver_ptr.enforce_foreign_keys;
            // SQLite enforces FK constraints on DROP TABLE (implicit DELETE);
            // disable them around the full schema teardown and restore before
            // re-migrating so table declaration order cannot fail reset().
            if (restore_fk) _ = try driver.exec("PRAGMA foreign_keys = OFF", &.{});
            defer if (restore_fk) {
                _ = driver.exec("PRAGMA foreign_keys = ON", &.{}) catch |err| {
                    zent_log.warn("TestEnv.reset: failed to re-enable PRAGMA foreign_keys ({s})", .{@errorName(err)});
                };
            };

            inline for (schemas) |info| {
                if (info.is_view) {
                    const drop_view = "DROP VIEW IF EXISTS \"" ++ info.table_name ++ "\"";
                    _ = try driver.exec(drop_view, &.{});
                }
            }
            inline for (schemas) |info| {
                if (!info.is_view) {
                    inline for (info.edges) |e| {
                        if (e.relation == .m2m and e.through == null) {
                            const jt = comptime ddl.junctionTableForEdge(e, info, schemas);
                            const drop_jt = "DROP TABLE IF EXISTS \"" ++ jt.name ++ "\"";
                            _ = try driver.exec(drop_jt, &.{});
                        }
                    }
                }
            }
            inline for (schemas) |info| {
                if (!info.is_view) {
                    const drop_sql = "DROP TABLE IF EXISTS \"" ++ info.table_name ++ "\"";
                    _ = try driver.exec(drop_sql, &.{});
                }
            }
            _ = try driver.exec("DROP TABLE IF EXISTS \"zent_schema_migrations\"", &.{});
            if (restore_fk) _ = try driver.exec("PRAGMA foreign_keys = ON", &.{});
            try sql_schema.migrateSchema(self.allocator, driver, schemas);
        }

        pub fn deinit(self: *Self) void {
            self.store.deinit();
            self.* = undefined;
        }
    };
}

/// Pooled store: a connection pool plus a root client whose driver borrows
/// and releases connections per operation (thread-safe). The connect factory
/// closes over the path via `connectCtx`, so lazy connections created after
/// open() still use the right file.
pub fn PooledEnv(comptime Driver: type, comptime Infos: anytype) type {
    const ConnectCtx = struct {
        path: []u8,
    };
    const Pool = sql_pool.ConnPool(Driver);

    return struct {
        const Self = @This();
        pub const Client = codegen.Client(Infos);

        pub const Options = struct {
            min_connections: usize = 1,
            max_connections: usize = 8,
            /// Queue briefly when the pool is saturated. The pool's own default
            /// is 0 (fail immediately); a request-serving `PooledEnv` waits up
            /// to 2s, matching `ConnPool.Options.productionRecommended`.
            max_wait_ms: u32 = 2_000,
            migrate: sql_schema.MigrateOptions = .{},
        };

        allocator: std.mem.Allocator,
        /// Pool is heap-allocated so the generated client's `Driver.ptr`
        /// stays valid when PooledEnv is returned/copied by value.
        pool: *Pool,
        client: Client,
        connect_ctx: *ConnectCtx,

        pub fn open(allocator: std.mem.Allocator, path: []const u8, opts: Options) !Self {
            const connect_ctx = try allocator.create(ConnectCtx);
            errdefer allocator.destroy(connect_ctx);
            connect_ctx.* = .{ .path = try allocator.dupe(u8, path) };
            errdefer allocator.free(connect_ctx.path);

            const pool = try allocator.create(Pool);
            errdefer allocator.destroy(pool);
            pool.* = try Pool.init(allocator, .{
                .min_connections = opts.min_connections,
                .max_connections = opts.max_connections,
                .max_wait_ms = opts.max_wait_ms,
                .connect_ctx = connect_ctx,
                .connectCtx = struct {
                    fn f(ctx: ?*anyopaque, a: std.mem.Allocator) anyerror!Driver {
                        const c: *const ConnectCtx = @ptrCast(@alignCast(ctx.?));
                        return Driver.open(a, c.path);
                    }
                }.f,
            });
            errdefer pool.deinit();

            // Migrate once on a borrowed connection; the pool is pre-warmed
            // (min_connections >= 1) so every connection sees the schema.
            {
                var conn = try pool.borrow();
                defer pool.release(conn);
                try sql_schema.migrateSchemaWithOptions(allocator, conn.asDriver(), Infos, opts.migrate);
            }

            return .{
                .allocator = allocator,
                .pool = pool,
                .client = codegen.makeClient(Infos, allocator, pool.asDriver()),
                .connect_ctx = connect_ctx,
            };
        }

        pub fn deinit(self: *Self) void {
            // Release a chain registered via `Client.UseInterceptor` on
            // `env.client`; a no-op when no interceptor was registered.
            codegen.DeinitClient(Infos, &self.client);
            self.pool.deinit();
            self.allocator.destroy(self.pool);
            self.allocator.free(self.connect_ctx.path);
            self.allocator.destroy(self.connect_ctx);
            self.* = undefined;
        }
    };
}

/// Sharded store: one driver + migrated client per shard, routed by tenant
/// through `zent.shard.ShardSet` (explicit map + hash fallback).
pub fn ShardedEnv(comptime Driver: type, comptime Infos: anytype) type {
    return struct {
        const Self = @This();
        pub const Client = codegen.Client(Infos);

        allocator: std.mem.Allocator,
        drivers: []*Driver,
        clients: []Client,
        shards: shard_mod.ShardSet(Infos),

        /// Open one shard per entry in `paths`, migrating each schema.
        pub fn open(allocator: std.mem.Allocator, paths: []const []const u8) !Self {
            if (paths.len == 0) return error.NoShards;
            const drivers = try allocator.alloc(*Driver, paths.len);
            errdefer allocator.free(drivers);
            const clients = try allocator.alloc(Client, paths.len);
            errdefer allocator.free(clients);
            var router = try shard_mod.ShardRouter.init(allocator, paths.len);
            errdefer router.deinit();

            var opened: usize = 0;
            // The per-iteration errdefers below only cover the shard that is
            // mid-open; when shard i fails, shards 0..i would stay open
            // (driver + handle leaked) without this teardown.
            errdefer {
                for (drivers[0..opened]) |dp| {
                    dp.close();
                    allocator.destroy(dp);
                }
            }

            for (paths, 0..) |p, i| {
                const dp = try allocator.create(Driver);
                errdefer allocator.destroy(dp);
                dp.* = try Driver.open(allocator, p);
                drivers[i] = dp;
                errdefer dp.close();
                try sql_schema.migrateSchema(allocator, dp.asDriver(), Infos);
                clients[i] = codegen.makeClient(Infos, allocator, dp.asDriver());
                opened += 1;
            }

            var shards = try shard_mod.ShardSet(Infos).init(allocator, router, clients);
            errdefer shards.deinit();
            // The router was empty at the hand-off and nothing was assigned
            // through the local copy since, so dropping it here releases
            // nothing; from here on `shards.router` is the canonical copy —
            // every assignment (`assignTenant` / `rebalance`) and the release
            // in `deinit` go through it. Mutating both copies would send
            // `route` into a map a growth freed.
            return .{
                .allocator = allocator,
                .drivers = drivers,
                .clients = clients,
                .shards = shards,
            };
        }

        pub fn deinit(self: *Self) void {
            // `clientForTenant` hands out pointers into `shards.clients` (a
            // copy made by ShardSet.init), so release interceptor chains
            // registered there before shards.deinit frees that slice. No-op
            // for shards that never registered an interceptor.
            for (self.shards.clients) |*c| codegen.DeinitClient(Infos, c);
            // `ShardSet` borrows the router, and `shards.router` is the copy
            // every mutation went through — release it before `shards.deinit`
            // invalidates it.
            self.shards.router.deinit();
            self.shards.deinit();
            self.allocator.free(self.clients);
            for (self.drivers) |dp| {
                dp.close();
                self.allocator.destroy(dp);
            }
            self.allocator.free(self.drivers);
            self.* = undefined;
        }

        pub fn clientForTenant(self: *Self, tenant_id: i64) *Client {
            return self.shards.clientForTenant(tenant_id);
        }

        pub fn assignTenant(self: *Self, tenant_id: i64, shard_index: usize) !void {
            try self.shards.router.assignTenant(tenant_id, shard_index);
        }

        /// Idempotent rebalance: move a tenant to another shard.
        pub fn rebalance(self: *Self, tenant_id: i64, to_shard: usize) !bool {
            return self.shards.rebalance(tenant_id, to_shard);
        }
    };
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

const testing = std.testing;

const field = @import("../core/field.zig");
const edge = @import("../core/edge.zig");
const Schema = @import("../core/schema.zig").Schema;
const buildGraph = @import("../codegen/graph.zig").buildGraph;
const deinitEntity = @import("../codegen/entity.zig").deinitEntity;

const Account = Schema("Account", .{
    .fields = &.{
        field.Int("tenant_id"),
        field.String("name"),
    },
});
const graph = buildGraph(&.{Account});
const TestInfos = graph.types;

test "StoreEnv open/deinit lifecycle" {
    const allocator = testing.allocator;
    var env = try StoreEnv(sql_sqlite.SQLiteDriver, TestInfos).open(allocator, ":memory:");
    defer env.deinit();

    var b = try env.client.account.Create();
    defer b.deinit();
    _ = try b.setFieldValue("tenant_id", @as(i64, 1));
    _ = try b.setFieldValue("name", "acme");
    var row = try b.Save();
    defer deinitEntity(TestInfos, TestInfos[0], &row, allocator);
    try testing.expect(row.id > 0);
}

test "TestEnv init + reset drops and re-migrates" {
    const allocator = testing.allocator;
    var env = try TestEnv(TestInfos).init(allocator);
    defer env.deinit();

    var b = try env.store.client.account.Create();
    defer b.deinit();
    _ = try b.setFieldValue("tenant_id", @as(i64, 1));
    _ = try b.setFieldValue("name", "seed");
    var row = try b.Save();
    defer deinitEntity(TestInfos, TestInfos[0], &row, allocator);

    try env.reset();
    var q = env.store.client.account.Query();
    defer q.deinit();
    var rows = try q.All();
    defer {
        for (rows.items) |*e| deinitEntity(TestInfos, TestInfos[0], e, allocator);
        rows.deinit();
    }
    try testing.expectEqual(@as(usize, 0), rows.items.len);
}

test "PooledEnv opens, migrates and serves queries via the pool driver" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try allocator.print(".zig-cache/tmp/{s}/pool.db", .{tmp.sub_path});
    defer allocator.free(path);

    var env = try PooledEnv(sql_sqlite.SQLiteDriver, TestInfos).open(allocator, path, .{
        .min_connections = 2,
        .max_connections = 4,
    });
    defer env.deinit();
    try testing.expectEqual(@as(u32, 2_000), env.pool.options.max_wait_ms);
    {
        const conn = try env.pool.borrow();
        defer env.pool.release(conn);
        try testing.expect(conn.cache != null);
    }

    // Write through the pooled root client (borrows a connection per op).
    var b = try env.client.account.Create();
    defer b.deinit();
    _ = try b.setFieldValue("tenant_id", @as(i64, 1));
    _ = try b.setFieldValue("name", "pooled");
    var row = try b.Save();
    defer deinitEntity(TestInfos, TestInfos[0], &row, allocator);

    var q = env.client.account.Query();
    defer q.deinit();
    var rows = try q.All();
    defer {
        for (rows.items) |*e| deinitEntity(TestInfos, TestInfos[0], e, allocator);
        rows.deinit();
    }
    try testing.expectEqual(@as(usize, 1), rows.items.len);
    try testing.expectEqualStrings("pooled", rows.items[0].name);
}

test "ShardedEnv routes tenants and rebalances idempotently" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path_a = try allocator.print(".zig-cache/tmp/{s}/shard_a.db", .{tmp.sub_path});
    defer allocator.free(path_a);
    const path_b = try allocator.print(".zig-cache/tmp/{s}/shard_b.db", .{tmp.sub_path});
    defer allocator.free(path_b);

    var env = try ShardedEnv(sql_sqlite.SQLiteDriver, TestInfos).open(allocator, &.{ path_a, path_b });
    defer env.deinit();
    try env.assignTenant(1, 0);
    try env.assignTenant(2, 1);

    inline for (.{ .{ 1, "t1-a" }, .{ 2, "t2-b" } }) |case| {
        var b = try env.clientForTenant(case[0]).account.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", @as(i64, case[0]));
        _ = try b.setFieldValue("name", case[1]);
        var row = try b.Save();
        defer deinitEntity(TestInfos, TestInfos[0], &row, allocator);
    }

    var q = env.clientForTenant(1).account.Query();
    defer q.deinit();
    _ = try q.Where(.{env.clientForTenant(1).account.predicates.tenant_idEQ(.{ .int = 1 })});
    var rows = try q.All();
    defer {
        for (rows.items) |*e| deinitEntity(TestInfos, TestInfos[0], e, allocator);
        rows.deinit();
    }
    try testing.expectEqual(@as(usize, 1), rows.items.len);
    try testing.expectEqualStrings("t1-a", rows.items[0].name);

    // Idempotent rebalance: tenant 1 -> shard 1.
    try testing.expect(try env.rebalance(1, 1));
    try testing.expect(!try env.rebalance(1, 1));
    var q2 = env.clientForTenant(1).account.Query();
    defer q2.deinit();
    _ = try q2.Where(.{env.clientForTenant(1).account.predicates.tenant_idEQ(.{ .int = 1 })});
    var rows2 = try q2.All();
    defer {
        for (rows2.items) |*e| deinitEntity(TestInfos, TestInfos[0], e, allocator);
        rows2.deinit();
    }
    try testing.expectEqual(@as(usize, 0), rows2.items.len);
}

// Test double for the ShardedEnv.open partial-failure path: `open` delegates
// to the real SQLite driver, but fails once `sharded_env_open_calls` passes
// `sharded_env_open_fail_after`, so the loop's errdefer cleanup runs without
// needing an unopenable path (the real driver's open failure logs at error
// level, which the test runner counts as a failure).
var sharded_env_open_calls: usize = 0;
var sharded_env_open_fail_after: usize = 0;

const ShardedEnvFlakyDriver = struct {
    inner: sql_sqlite.SQLiteDriver,

    pub fn open(allocator: std.mem.Allocator, path: []const u8) !ShardedEnvFlakyDriver {
        sharded_env_open_calls += 1;
        if (sharded_env_open_calls > sharded_env_open_fail_after)
            return error.ShardOpenFailed;
        return .{ .inner = try sql_sqlite.SQLiteDriver.open(allocator, path) };
    }

    pub fn close(self: *ShardedEnvFlakyDriver) void {
        self.inner.close();
    }

    pub fn asDriver(self: *ShardedEnvFlakyDriver) sql_driver.Driver {
        return self.inner.asDriver();
    }
};

test "ShardedEnv.open cleans up earlier shards when a later shard fails to open" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path_a = try allocator.print(".zig-cache/tmp/{s}/flaky_a.db", .{tmp.sub_path});
    defer allocator.free(path_a);
    const path_b = try allocator.print(".zig-cache/tmp/{s}/flaky_b.db", .{tmp.sub_path});
    defer allocator.free(path_b);

    // First shard opens for real; the second fails inside Driver.open.
    sharded_env_open_calls = 0;
    sharded_env_open_fail_after = 1;
    try testing.expectError(error.ShardOpenFailed, ShardedEnv(ShardedEnvFlakyDriver, TestInfos).open(allocator, &.{ path_a, path_b }));
    // The regression this pins: shard 0's driver (allocated with
    // `allocator.create`, sqlite handle open) leaked under the old
    // per-iteration errdefer, and std.testing.allocator fails the run at
    // scope exit. The sqlite handle itself is not allocator-tracked, so
    // close-correctness rests on the errdefer structure, not this test.
}

test "TestEnv.reset handles foreign keys, views, and M2M junction tables cleanly" {
    const allocator = testing.allocator;

    const S = struct {
        const OwnerBase = Schema("ResetOwner", .{
            .fields = &.{field.String("name")},
        });
        const TagBase = Schema("ResetTag", .{
            .fields = &.{field.String("label")},
        });
        const Owner = struct {
            pub const schema_name = OwnerBase.schema_name;
            pub const fields = OwnerBase.fields;
            pub const edges = &.{edge.To("tags", TagBase)};
            pub const indexes = OwnerBase.indexes;
        };
        const Pet = Schema("ResetPet", .{
            .fields = &.{ field.String("name"), field.Int("reset_owner_id") },
            .edges = &.{
                edge.From("owner", OwnerBase).Unique().Field("reset_owner_id"),
            },
        });
        const Tag = struct {
            pub const schema_name = TagBase.schema_name;
            pub const fields = TagBase.fields;
            pub const edges = &.{edge.To("owners", OwnerBase)};
            pub const indexes = TagBase.indexes;
        };
        const OwnerView = Schema("ResetOwnerView", .{
            .view = true,
            .view_sql = "SELECT id, name FROM reset_owner",
            .fields = &.{field.String("name")},
        });
    };
    const reset_graph = comptime buildGraph(&.{ S.Owner, S.Pet, S.Tag, S.OwnerView });
    const ResetInfos = reset_graph.types;
    comptime std.debug.assert(ResetInfos[0].edges[0].relation == .m2m and ResetInfos[0].edges[0].through == null);

    var env = try TestEnv(ResetInfos).init(allocator);
    defer env.deinit();

    // Populate parent + FK child + M2M junction row so FK checks are active on DROP.
    const owner_id = blk: {
        var b = try env.store.client.reset_owner.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "alice");
        var row = try b.Save();
        defer deinitEntity(ResetInfos, ResetInfos[0], &row, allocator);
        break :blk row.id;
    };
    {
        var b = try env.store.client.reset_pet.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "fido");
        _ = try b.setFieldValue("reset_owner_id", owner_id);
        var row = try b.Save();
        defer deinitEntity(ResetInfos, ResetInfos[1], &row, allocator);
    }
    const tag_id = blk: {
        var b = try env.store.client.reset_tag.Create();
        defer b.deinit();
        _ = try b.setFieldValue("label", "vip");
        var row = try b.Save();
        defer deinitEntity(ResetInfos, ResetInfos[2], &row, allocator);
        break :blk row.id;
    };
    _ = try env.store.driver().exec(
        "INSERT INTO \"reset_owner_reset_tag\" (\"reset_owner_id\", \"reset_tag_id\") VALUES (?, ?)",
        &.{ .{ .int = owner_id }, .{ .int = tag_id } },
    );

    // Must drop view, junction table, and FK-linked tables without ForeignKeyViolation,
    // then re-migrate and restore PRAGMA foreign_keys = ON.
    try env.reset();

    var q = env.store.client.reset_owner.Query();
    defer q.deinit();
    try testing.expectEqual(@as(i64, 0), try q.Count());

    // Foreign keys must still be enforced after reset().
    {
        var b = try env.store.client.reset_pet.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "orphan");
        _ = try b.setFieldValue("reset_owner_id", @as(i64, 9999));
        try testing.expectError(error.ForeignKeyViolation, b.Save());
    }
}
