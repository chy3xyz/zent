//! `std.testing.checkAllAllocationFailures` over the assembly paths that build
//! something owned out of several allocations.
//!
//! The repository's whole ownership story is errdefer chains: a fragment, a
//! query, a plan — each assembled from a handful of `Allocator.print`/`dupe`/
//! `append` calls, each of which can fail with `OutOfMemory` while the earlier
//! ones have already succeeded. Where the chain is wrong the result is a leak,
//! a double free, or an OOM that is swallowed into a value; all three are
//! invisible in the happy path and were found by hand before (the two insert
//! log sites, the eager-load cleanup, `CrudService`'s partial-dupe teardown).
//!
//! `checkAllAllocationFailures` is the mechanical version of that hunt: it runs
//! the function once to count the allocations, then fails each one in turn and
//! asserts the run either completes or fails with `OutOfMemory` — with the
//! allocator's byte ledger balanced, so a leak at any single point fails the
//! test by name and index.

const std = @import("std");
const sql = @import("../sql/builder.zig");
const scope = @import("../codegen/scope.zig");
const graph_mod = @import("../codegen/graph.zig");
const privacy = @import("../privacy/policy.zig");
const field = @import("../core/field.zig");
const schema_mod = @import("../core/schema.zig");
const shard_mod = @import("../services/shard.zig");
const entql = @import("../entql/parser.zig");
const codegen_client = @import("../codegen/client.zig");
const migrate = @import("../migrate.zig");
const sqlite_driver = @import("../sql/sqlite.zig");
const sql_driver = @import("../sql/driver.zig");
const TypeInfo = graph_mod.TypeInfo;

/// A pass-through allocator whose `remap` always declines, so a list that
/// grows is forced through `alignedAlloc` + copy instead of the in-place
/// `remap` fast path.
///
/// `checkAllAllocationFailures` counts *allocations*, and an `ArrayList`'s
/// growth asks `allocator.remap` first (see `ensureTotalCapacityPrecise`): a
/// remap that happens to succeed counts nothing. Whether it succeeds depends
/// on the addresses a run is given, so on a platform whose allocator can grow
/// in place (`mremap` on Linux) the number of counted allocation points varies
/// run to run and the sweep reports `NondeterministicMemoryUsage` — a failure
/// that is invisible on macOS, where remap declines. Declining every remap
/// makes each growth an alloc+copy the sweep can fail deterministically.
/// `takeQuery`'s `toOwnedSlice` is a remap too, so the same wrapper pins the
/// move-out path.
///
/// The joined-build sweep in `codegen/query.zig` carries the same adapter
/// (kept as a local copy here rather than importing a test-only file from
/// another test).
const NoRemap = struct {
    inner: std.mem.Allocator,

    fn asAllocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.inner.rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        return self.inner.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(memory, alignment, ra);
    }
};

var caaf_scope_pred: sql.Predicate = undefined;

fn caafScopeFilter(ctx: privacy.PrivacyContext) ?*const anyopaque {
    const tenant = ctx.tenant_id orelse return null;
    caaf_scope_pred = sql.EQ("tenant", .{ .int = @intCast(tenant) });
    return @ptrCast(&caaf_scope_pred);
}

const CaafRow = schema_mod.Schema("CaafRow", .{
    .table_name = "caaf_row",
    .fields = &.{ field.String("tenant"), field.String("title") },
    .mixins = &.{@import("../core/mixin.zig").SoftDeleteMixin},
    .soft_delete = true,
    .policy = privacy.Policy{ .rules = &.{ privacy.Allow, privacy.Filter(caafScopeFilter) } },
});

const caaf_graph = graph_mod.buildGraph(&.{CaafRow});
const caaf_infos: []const TypeInfo = caaf_graph.types;

test "scope.forTable unwinds cleanly when any single allocation fails" {
    // Soft delete + a policy filter + an interceptor-free render: the fragment
    // allocates while collecting predicates, once for each of the builder's
    // two preallocated buffers (`sql.Builder.initCapacity` at
    // `codegen/scope.zig:120`), and once more when ownership is handed over by
    // `takeQuery`. (The sweep passes with the old, OOM-swallowing `Builder.init`
    // as well — the next write into the fallback's empty buffer re-raises the
    // failure — so what it pins is the fragment's ownership, not the swallow.)
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(child: std.mem.Allocator) !void {
            // The builder's buffers grow and shrink through `remap`; declining
            // it keeps the counted allocation points fixed (see `NoRemap`).
            var no_remap = NoRemap{ .inner = child };
            const allocator = no_remap.asAllocator();
            var frag = try scope.forTable(
                caaf_infos,
                "caaf_row",
                allocator,
                .sqlite,
                privacy.PrivacyContext{ .tenant_id = 7 },
                null,
                .{},
            );
            defer frag.deinit();
            try std.testing.expect(frag.sql.len > 0);
            try std.testing.expect(frag.args.len == 1);
        }
    }.run, .{});
}

test "scope.forTable on a numbered dialect with an alias unwinds cleanly when any single allocation fails" {
    // The same `sql.Builder.initCapacity` site (`codegen/scope.zig:120`) on the
    // other render shape a caller can ask for: a PostgreSQL fragment, every
    // predicate qualified with the alias the caller's statement uses, and
    // numbering that starts after the four arguments the head already bound —
    // `"t"."deleted_at" IS NULL AND "t"."tenant" = $5`. The placeholder buffer
    // and the qualified-identifier path allocate differently from the SQLite
    // case above, so this is a second, independent pass over the same two
    // preallocations.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(child: std.mem.Allocator) !void {
            var no_remap = NoRemap{ .inner = child };
            const allocator = no_remap.asAllocator();
            var frag = try scope.forTable(
                caaf_infos,
                "caaf_row",
                allocator,
                .postgres,
                privacy.PrivacyContext{ .tenant_id = 7 },
                null,
                .{ .alias = "t", .arg_index = 5 },
            );
            defer frag.deinit();
            try std.testing.expect(std.mem.indexOf(u8, frag.sql, "\"t\".\"deleted_at\" IS NULL") != null);
            try std.testing.expect(std.mem.indexOf(u8, frag.sql, "\"t\".\"tenant\" = $5") != null);
            try std.testing.expectEqual(@as(usize, 1), frag.args.len);
        }
    }.run, .{});
}

test "an assembled SELECT unwinds cleanly when any single allocation fails" {
    // The other half of the same story: identifiers, predicates and bound args
    // are appended into one buffer, and `takeQuery` transfers ownership of the
    // text and the argument slice together.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            const t = sql.Table("caaf_row");
            var sel = try sql.Select(allocator, .sqlite, &.{ t.c("id"), t.c("title") });
            // `deinit` is safe after `takeQuery`: that call moves the SQL
            // buffer and args out and leaves them empty.
            defer sel.deinit();
            _ = sel.from(t);
            _ = try sel.where(sql.EQ("tenant", .{ .int = 7 }));
            _ = try sel.where(sql.Like("title", .{ .string = "%a%" }));
            _ = try sel.orderBy(.{ .column = .{ .name = "title", .desc = true } });
            _ = sel.limit(10);
            var q = try sel.takeQuery();
            defer q.deinit();
            try std.testing.expect(q.sql.len > 0);
            try std.testing.expect(q.args.len == 2);
        }
    }.run, .{});
}

test "scope.withClause unwinds cleanly when any single allocation fails" {
    // The clause path copies the fragment under a caller-provided allocator,
    // which is a second owned buffer over the same fragment.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var frag = try scope.forTable(
                caaf_infos,
                "caaf_row",
                allocator,
                .sqlite,
                privacy.PrivacyContext{ .tenant_id = 7 },
                null,
                .{},
            );
            defer frag.deinit();
            const clause = try scope.withClause(frag, allocator, "SELECT * FROM caaf_row", true);
            defer allocator.free(clause);
            try std.testing.expect(std.mem.startsWith(u8, clause, "SELECT * FROM caaf_row AND ("));
        }
    }.run, .{});
}

// ------------------------------------------------------------------
// bulk delete builder
// ------------------------------------------------------------------

test "BulkDeleteBuilder.init unwinds cleanly when any single allocation fails" {
    // `init` owns three allocations: the builder's SQL buffer and its args
    // array (`initCapacity` at `sql/builder.zig:2049`), then the first
    // predicate group appended to `groups`. A failure of that last append is
    // the case the builder's own `errdefer self.b.deinit()` covers — without
    // it the two buffers the struct literal already took ownership of are
    // stranded (measured: remove the `errdefer` and this case fails at
    // `fail_index 2/6`, reporting the 256-byte SQL buffer and the 192-byte args
    // array leaked). `takeQuery` then re-walks the whole statement, including
    // the predicate render and the move-out of both buffers.
    //
    // A predicate is mandatory (Z34): a group-less or predicate-less bulk
    // delete answers `error.NoPredicate` instead of deleting every row, so the
    // case supplies one and pins that `takeQuery` succeeds.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(child: std.mem.Allocator) !void {
            var no_remap = NoRemap{ .inner = child };
            const allocator = no_remap.asAllocator();

            var d = try sql.BulkDeleteBuilder.init(allocator, .sqlite, "caaf_row");
            defer d.deinit();
            _ = try d.where(sql.EQ("tenant", .{ .int = 7 }));

            var q = try d.takeQuery();
            defer q.deinit();
            try std.testing.expect(std.mem.startsWith(u8, q.sql, "DELETE FROM \"caaf_row\" WHERE "));
            try std.testing.expectEqual(@as(usize, 1), q.args.len);
            try std.testing.expectEqual(@as(i64, 7), q.args[0].int);
        }
    }.run, .{});
}

test "BulkUpdateBuilder.initCapacity unwinds cleanly when any single allocation fails" {
    // The fallible twin of the swallowing `BulkUpdateBuilder.init`: builder
    // buffers, one row's sets list, the SET/WHERE render, and `takeQuery`
    // move-out. The generated `client.<entity>.TryBulkUpdate()` reaches this
    // path; `BulkUpdate()` keeps the swallow for callers that cannot `try`.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(child: std.mem.Allocator) !void {
            var no_remap = NoRemap{ .inner = child };
            const allocator = no_remap.asAllocator();

            var u = try sql.BulkUpdateBuilder.initCapacity(allocator, .sqlite, "caaf_row");
            defer u.deinit();
            _ = try u.row(1);
            _ = try u.set("age", .{ .int = 31 });
            _ = try u.where(sql.EQ("tenant", .{ .int = 7 }));

            var q = try u.takeQuery();
            defer q.deinit();
            try std.testing.expect(std.mem.indexOf(u8, q.sql, "UPDATE \"caaf_row\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, q.sql, "\"age\"") != null);
        }
    }.run, .{});
}

test "UpdateBuilder.initCapacity + as/join/setExpr/whereQualified unwinds on OOM" {
    // Covers the multi-table UPDATE path `Update.Modify` uses: preallocation,
    // join list growth, owned `setExpr` copy, qualified WHERE, and takeQuery
    // move-out. Codegen `Update()` itself allocates nothing at init — Save
    // already goes through `initCapacity`.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(child: std.mem.Allocator) !void {
            var no_remap = NoRemap{ .inner = child };
            const allocator = no_remap.asAllocator();

            var u = try sql.UpdateBuilder.initCapacity(allocator, .sqlite, "orders");
            defer u.deinit();
            _ = u.as("o");
            _ = try u.join(.{
                .kind = .inner,
                .table = .{ .name = "customer", .alias = "c" },
                .on_columns = .{
                    .left = "buyer_id",
                    .left_qualifier = "o",
                    .right = "id",
                    .right_qualifier = "c",
                },
            });
            _ = try u.setExpr("status", "'done'");
            _ = try u.whereQualified(sql.EQ("name", .{ .string = "alice" }), "c");
            _ = try u.where(sql.EQ("o.id", .{ .int = 1 }));

            var q = try u.takeQuery();
            defer q.deinit();
            try std.testing.expect(std.mem.indexOf(u8, q.sql, "UPDATE \"orders\" AS \"o\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, q.sql, "FROM \"customer\"") != null);
        }
    }.run, .{});
}

test "DeleteBuilder.initCapacity unwinds cleanly when any single allocation fails" {
    // Mirror of the BulkDelete sweep for the single-row Delete builder:
    // preallocation, WHERE append, render, takeQuery move-out. Codegen
    // `Delete()` allocates nothing at init; Exec uses `initCapacity`.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(child: std.mem.Allocator) !void {
            var no_remap = NoRemap{ .inner = child };
            const allocator = no_remap.asAllocator();

            var d = try sql.DeleteBuilder.initCapacity(allocator, .sqlite, "caaf_row");
            defer d.deinit();
            _ = try d.where(sql.EQ("id", .{ .int = 9 }));

            var q = try d.takeQuery();
            defer q.deinit();
            try std.testing.expect(std.mem.startsWith(u8, q.sql, "DELETE FROM \"caaf_row\" WHERE "));
            try std.testing.expectEqual(@as(usize, 1), q.args.len);
            try std.testing.expectEqual(@as(i64, 9), q.args[0].int);
        }
    }.run, .{});
}

test "InsertBuilder.initCapacity + columns/values unwinds cleanly on OOM" {
    // Single-row INSERT twin of MultiInsert: preallocation, column list,
    // one values row, render, takeQuery. CreateBuilder.Save already uses
    // `initCapacity`; this pins the sql-layer path without the codegen shell.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(child: std.mem.Allocator) !void {
            var no_remap = NoRemap{ .inner = child };
            const allocator = no_remap.asAllocator();

            var ib = try sql.InsertBuilder.initCapacity(allocator, .sqlite, "caaf_row");
            defer ib.deinit();
            _ = try ib.columns(&.{ "tenant", "title" });
            _ = try ib.values(&.{ .{ .string = "a" }, .{ .string = "one" } });

            var q = try ib.takeQuery();
            defer q.deinit();
            try std.testing.expect(std.mem.startsWith(u8, q.sql, "INSERT INTO \"caaf_row\""));
            try std.testing.expectEqual(@as(usize, 2), q.args.len);
        }
    }.run, .{});
}

test "UpdateBuilder.setExprArgs unwinds both owned copies on OOM" {
    // `setExprArgs` dupes the expression and the args slice with nested
    // errdefer; a failure on either copy (or the sets append) must free the
    // other. Distinct from the setExpr-only multi-table sweep above.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(child: std.mem.Allocator) !void {
            var no_remap = NoRemap{ .inner = child };
            const allocator = no_remap.asAllocator();

            var u = try sql.UpdateBuilder.initCapacity(allocator, .sqlite, "stock");
            defer u.deinit();
            _ = try u.setExprArgs("qty", "qty - ?", &.{.{ .int = 3 }});
            _ = try u.where(sql.EQ("id", .{ .int = 1 }));

            var q = try u.takeQuery();
            defer q.deinit();
            try std.testing.expect(std.mem.indexOf(u8, q.sql, "qty - ?") != null);
            try std.testing.expectEqual(@as(usize, 2), q.args.len);
        }
    }.run, .{});
}

// ------------------------------------------------------------------
// multi-row insert assembly
// ------------------------------------------------------------------

test "MultiInsert unwinds cleanly when any single allocation fails" {
    // The multi-row INSERT assembly (`sql/builder.zig`): the fallible
    // `InsertBuilder.initCapacity` that names the builder's two preallocated
    // buffers, the column list, one `Value` list per row, the render and the
    // `takeQuery` move-out. `defer ib.deinit()` owns everything the builder
    // collected, so the case pins that no row's list survives a failure
    // between its own append and the statement's move-out.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(child: std.mem.Allocator) !void {
            var no_remap = NoRemap{ .inner = child };
            const allocator = no_remap.asAllocator();
            var q = try sql.MultiInsert(
                allocator,
                .sqlite,
                "caaf_row",
                &.{ "tenant", "title" },
                3,
                &.{
                    .{ .string = "a" }, .{ .string = "one" },
                    .{ .string = "b" }, .{ .string = "two" },
                    .{ .string = "c" }, .{ .string = "three" },
                },
            );
            defer q.deinit();
            try std.testing.expect(std.mem.startsWith(u8, q.sql, "INSERT INTO \"caaf_row\""));
            try std.testing.expectEqual(@as(usize, 6), q.args.len);
        }
    }.run, .{});
}

// ------------------------------------------------------------------
// copy-then-append assembly (entql / TxClient)
// ------------------------------------------------------------------

test "entql.parseOrder unwinds owned column names on OOM" {
    // Each term dupes its column name before `terms.append`. Without the
    // scoped errdefer around the append, a growth OOM leaked the name the
    // list-level errdefer could not see yet.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(child: std.mem.Allocator) !void {
            var no_remap = NoRemap{ .inner = child };
            const allocator = no_remap.asAllocator();
            const orders = try entql.parseOrder(allocator, "age DESC, created_at ASC, name");
            defer {
                for (orders) |o| allocator.free(o.column.name);
                allocator.free(orders);
            }
            try std.testing.expectEqual(@as(usize, 3), orders.len);
        }
    }.run, .{});
}

const EnqueueOomItem = schema_mod.Schema("EnqueueOomItem", .{
    .fields = &.{field.String("name")},
});
const enqueue_oom_infos: []const TypeInfo = graph_mod.buildGraph(&.{EnqueueOomItem}).types;

test "TxClient.enqueueEvent unwinds the payload copy on OOM" {
    // Same copy-then-append shape as parseOrder: `dupe` then `events.append`.
    // Three enqueues walk the unmanaged list through a growth so the sweep
    // can fail the append after a successful copy.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(child: std.mem.Allocator) !void {
            var no_remap = NoRemap{ .inner = child };
            const allocator = no_remap.asAllocator();

            var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
            defer driver.close();
            try migrate.migrateSchema(allocator, driver.asDriver(), enqueue_oom_infos);
            const root = codegen_client.makeClient(enqueue_oom_infos, allocator, driver.asDriver());

            var tx = try codegen_client.beginTx(enqueue_oom_infos, root);
            defer tx.deinit();
            try tx.enqueueEvent("{\"type\":\"a\"}");
            try tx.enqueueEvent("{\"type\":\"b\"}");
            try tx.enqueueEvent("{\"type\":\"c\"}");
            // Assert through the queue itself — `takePendingEvents` swallows a
            // hand-over OOM into `&.{}` (documented), which the sweep would
            // misread as a successful empty page. `deinit` frees the copies.
            try std.testing.expectEqual(@as(usize, 3), tx.events.items.len);
        }
    }.run, .{});
}

// ------------------------------------------------------------------
// shard routing
// ------------------------------------------------------------------

const ShardAllocDoc = schema_mod.Schema("ShardAllocDoc", .{
    .table_name = "shard_alloc_doc",
    .fields = &.{ field.Int("tenant_id"), field.String("title") },
});

const shard_alloc_infos: []const TypeInfo = graph_mod.buildGraph(&.{ShardAllocDoc}).types;

test "ShardRouter.assignTenant growth unwinds cleanly when any single allocation fails" {
    // 64 tenants walk the map through several capacities, so the sweep fails
    // the initial allocation and every growth rehash in turn; a failure has
    // to leave the map consistent so `deinit` releases exactly what is still
    // allocated.
    const Grow = struct {
        fn run(child: std.mem.Allocator) !void {
            var router = try shard_mod.ShardRouter.init(child, 4);
            defer router.deinit();
            for (0..64) |i| {
                try router.assignTenant(@intCast(i), i % 4);
            }
            try std.testing.expectEqual(@as(usize, 64), router.tenant_map.count());
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Grow.run, .{});
}

test "ShardSet.init's client copy unwinds cleanly when the single allocation fails" {
    const allocator = std.testing.allocator;

    const Shards = shard_mod.ShardSet(shard_alloc_infos);

    // The clients (and the driver behind them) live outside the sweep: the
    // only allocation `init` makes is the `dupe` of the client slice. Since
    // `ShardSet` borrows the router, the set's `deinit` frees exactly that
    // copy while the router's map is released here, by its owner — under the
    // old absorbed-router contract this run double-freed the map.
    var db = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer db.close();
    const client_a = codegen_client.makeClient(shard_alloc_infos, allocator, db.asDriver());
    const client_b = codegen_client.makeClient(shard_alloc_infos, allocator, db.asDriver());
    const clients: []const Shards.RootClient = &.{ client_a, client_b };

    var router = try shard_mod.ShardRouter.init(allocator, clients.len);
    defer router.deinit();
    try router.assignTenant(1, 0);

    const InitSweep = struct {
        fn run(child: std.mem.Allocator, r: shard_mod.ShardRouter, cs: []const Shards.RootClient) !void {
            var shards = try Shards.init(child, r, cs);
            defer shards.deinit();
            try std.testing.expectEqual(cs.len, shards.clients.len);
            // The borrowed router keeps answering through the set.
            try std.testing.expectEqual(@as(usize, 0), shards.shardOf(1));
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, InitSweep.run, .{ router, clients });
}

// ------------------------------------------------------------------
// JSON []const f32 CreateBuilder.valueToType OOM + syntax-error unwind
// ------------------------------------------------------------------

const JsonVecDoc = schema_mod.Schema("CaafJsonVecDoc", .{
    .table_name = "caaf_json_vec_doc",
    .fields = &.{
        field.JSON("vec", []const f32),
    },
});
const json_vec_infos: []const TypeInfo = graph_mod.buildGraph(&.{JsonVecDoc}).types;

test "CreateBuilder.Save on field.JSON([]const f32) unwinds cleanly on OOM and malformed JSON" {
    const allocator = std.testing.allocator;

    var db = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer db.close();
    try migrate.migrateSchema(allocator, db.asDriver(), json_vec_infos);

    const expected = [_]f32{ 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5, 9.5 };

    // 1. OOM sweep over Create().setFieldValue("vec", ...).Save():
    //    `valueToType` parses via `std.json.parseFromSlice` (scoped arena)
    //    and dupes the `[]f32` onto the entity allocator so an OOM mid-parse
    //    never leaks intermediate ArrayList buffers.
    const Sweep = struct {
        fn run(child: std.mem.Allocator, drv: sql_driver.Driver) !void {
            var no_remap = NoRemap{ .inner = child };
            const a = no_remap.asAllocator();
            const cli = codegen_client.EntityClient(json_vec_infos, json_vec_infos[0]).init(a, drv);

            var cb = try cli.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("vec", &[_]f32{ 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5, 9.5 });
            var saved = try cb.Save();
            defer cli.deinitRow(&saved);

            try std.testing.expectEqualSlices(f32, &expected, saved.vec);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Sweep.run, .{db.asDriver()});

    // 2. Non-OOM malformed JSON (`[1.0, "bad"]`) must return error.TypeMismatch
    //    with 0 leaked bytes (old `parseFromSliceLeaky` leaked the parsed prefix).
    {
        const cli = codegen_client.EntityClient(json_vec_infos, json_vec_infos[0]).init(allocator, db.asDriver());
        var cb = try cli.Create();
        defer cb.deinit();
        _ = try cb.setValue("vec", .{ .string = "[1.0, \"bad\"]" });
        try std.testing.expectError(error.TypeMismatch, cb.Save());
    }
}
