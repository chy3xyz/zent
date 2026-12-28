//! Generic CRUD service for zent — the schema-as-code answer to
//! zmsaas' sqlx `CrudService`: one `CrudService(infos, info, tenant_col)`
//! gives list/get/create/update/delete over the generated EntityClient,
//! and writes publish `CrudEvent{created,updated,deleted}` to an optional
//! listener (the after-hook surface — no sqlx, no string SQL).
//!
//! Ownership follows zent's caller-owned contract: `list` returns
//! `PagedResult` (deinit once), `get` returns an entity whose strings are
//! owned (caller frees via `zent.codegen.deinitEntity`).

const std = @import("std");
const graph_mod = @import("../codegen/graph.zig");
const codegen = @import("../codegen/client.zig");
const EntityGen = @import("../codegen/entity.zig").Entity;
const QueryGen = @import("../codegen/query.zig").QueryBuilder;
const sql = @import("../sql/builder.zig");
const sql_driver = @import("../sql/driver.zig");
const walltime = @import("../sql/walltime.zig");
const Dialect = @import("../base/dialect.zig").Dialect;

pub fn CrudEvent(comptime infos: []const graph_mod.TypeInfo, comptime info: graph_mod.TypeInfo) type {
    _ = infos;
    _ = info;
    return union(enum) {
        created: i64,
        updated: i64,
        deleted: i64,
    };
}

pub fn CrudService(
    comptime infos: []const graph_mod.TypeInfo,
    comptime info: graph_mod.TypeInfo,
    comptime tenant_col: []const u8,
) type {
    const Entity = EntityGen(infos, info);
    if (@FieldType(Entity, info.pk_field) != i64) @compileError("CrudService requires an i64 primary key");
    const Client = codegen.EntityClient(infos, info);
    const PagedResult = QueryGen(infos, info, Entity).PagedResult;

    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        client: Client,
        /// Event source: called after each successful write (the zent
        /// after-hook surface). App wires it to its own bus.
        on_event: ?*const fn (CrudEvent(infos, info)) void = null,

        pub fn init(allocator: std.mem.Allocator, client: Client) Self {
            return .{ .allocator = allocator, .client = client };
        }

        pub fn setEventListener(self: *Self, listener: *const fn (CrudEvent(infos, info)) void) void {
            self.on_event = listener;
        }

        fn tenantPred(self: *Self, tenant_id: i64) sql.Predicate {
            return @field(self.client.predicates, tenant_col ++ "EQ")(.{ .int = tenant_id });
        }

        fn idPred(self: *Self, id: i64) sql.Predicate {
            return @field(self.client.predicates, info.pk_field ++ "EQ")(.{ .int = id });
        }

        /// Paged list scoped to the tenant (zent paged(): one windowed query
        /// where eligible, or Count + All otherwise). Caller `defer result.deinit()`.
        pub fn list(self: *Self, tenant_id: i64, page: usize, size: usize) !PagedResult {
            var q = self.client.Query();
            defer q.deinit();
            _ = try q.Where(.{self.tenantPred(tenant_id)});
            return q.paged(page, size);
        }

        /// Single row scoped to the tenant, **copied into `allocator`**.
        ///
        /// The returned `Entity` is not a row this client produced: its strings
        /// belong to `allocator`, so release it with that same allocator —
        /// `zent.codegen.deinitEntity(infos, info, &e, allocator)` or
        /// `client.<entity>.deinitRowWith(allocator, &e)`. Handing it to
        /// `client.<entity>.deinitRow(&e)` frees it with the *client's*
        /// allocator, and a mismatched free is UB (a request arena corrupted,
        /// or "free of invalid memory" taking the process down). That is why
        /// the name says `Owned`: every row from here carries its own allocator
        /// with it, the way `Query().All()` rows do not.
        pub fn getOwned(self: *Self, allocator: std.mem.Allocator, tenant_id: i64, id: i64) !?Entity {
            var q = self.client.Query();
            defer q.deinit();
            _ = try q.Where(.{ self.tenantPred(tenant_id), self.idPred(id) });
            var found = try q.All();
            defer {
                for (found.items) |*e| {
                    // Scan rows are allocated with the *client* allocator —
                    // freeing them with the caller's allocator (e.g. a request
                    // arena) is mismatched-free UB and corrupts arena state.
                    zent_deinit(infos, info, e, self.client.allocator);
                }
                found.deinit();
            }
            return if (found.items.len > 0) try ownedCopy(infos, info, allocator, found.items[0]) else null;
        }

        fn isAutoTimeField(comptime f: graph_mod.FieldInfo) bool {
            return f.field_type == .time and
                (std.mem.eql(u8, f.name, "created_at") or std.mem.eql(u8, f.name, "updated_at"));
        }

        fn isSoftDeleteField(comptime f: graph_mod.FieldInfo) bool {
            return info.soft_delete and std.mem.eql(u8, f.name, "deleted_at");
        }

        /// Create from a scalar-field entity; publishes CrudEvent.created.
        ///
        /// `tenant_id` is a **parameter**, like every other method on this
        /// service, and it is the value that gets written to `tenant_col`. It is
        /// deliberately not read from `entity`: the write loop used to copy every
        /// field including the tenant column, and the interceptor that scopes
        /// creates only fills a column it finds *missing* — so a caller-supplied
        /// entity with the zero value (the default of a freshly built one) won
        /// the race against the bound tenant and wrote `0`. Taking it as an
        /// argument removes the ambiguity rather than documenting it.
        pub fn create(self: *Self, entity: Entity, tenant_id: i64) !i64 {
            var b = try self.client.Create();
            defer b.deinit();
            _ = try b.setFieldValue(tenant_col, tenant_id);
            inline for (info.fields) |f| {
                // id is auto-generated; the tenant column comes from the
                // parameter above; audit fields (created_by/updated_by) are owned
                // by fillAuditUser from the privacy context; soft-delete's
                // deleted_at is managed by delete/restore.
                if (!f.is_id and
                    !std.mem.eql(u8, f.name, "created_by") and
                    !std.mem.eql(u8, f.name, "updated_by") and
                    !std.mem.eql(u8, f.name, tenant_col) and
                    !isSoftDeleteField(f))
                {
                    const val = @field(entity, f.name);
                    // Omit optional TimeMixin fields when null so the DB
                    // DEFAULT populates them instead of writing literal NULL.
                    if (comptime (isAutoTimeField(f) and f.optional)) {
                        if (val != null) {
                            _ = try b.setFieldValue(f.name, val);
                        }
                    } else {
                        _ = try b.setFieldValue(f.name, val);
                    }
                }
            }
            var row = try b.Save();
            defer zent_deinit(infos, info, &row, self.client.allocator);
            const id = @field(row, info.pk_field);
            if (self.on_event) |cb| cb(.{ .created = id });
            return id;
        }

        /// Update a tenant-scoped row (id + tenant fixed); publishes
        /// CrudEvent.updated. Returns false when the row is missing — "missing"
        /// meaning the (id, tenant) pair matches no row, not "nothing changed":
        /// an idempotent PUT that writes the fetched values back must answer
        /// true on every dialect.
        pub fn update(self: *Self, entity: Entity, tenant_id: i64) !bool {
            var b = self.client.Update();
            defer b.deinit();
            inline for (info.fields) |f| {
                // Skip immutable fields, tenant/audit columns, auto-managed
                // TimeMixin fields (preserving created_at and letting
                // UpdateBuilder refresh updated_at), and soft-delete's
                // deleted_at.
                if (!f.is_id and
                    !f.immutable and
                    !std.mem.eql(u8, f.name, tenant_col) and
                    !std.mem.eql(u8, f.name, "created_by") and
                    !std.mem.eql(u8, f.name, "updated_by") and
                    !isAutoTimeField(f) and
                    !isSoftDeleteField(f))
                {
                    _ = try b.setFieldValue(f.name, @field(entity, f.name));
                }
            }
            const id = @field(entity, info.pk_field);
            _ = try b.Where(.{ self.tenantPred(tenant_id), self.idPred(id) });
            var found = false;
            if (b.Save()) |affected| {
                found = affected > 0;
                if (!found and self.client.driver.dialect().kind() == .mysql) {
                    // MySQL reports *changed* rows (CLIENT_FOUND_ROWS is off), so an
                    // idempotent PUT answers 0 although the row exists; SQLite and
                    // PostgreSQL report *matched* rows so 0 unambiguously means no
                    // row matched and skips the extra COUNT round-trip.
                    var q = self.client.Query();
                    defer q.deinit();
                    _ = try q.Where(.{ self.tenantPred(tenant_id), self.idPred(id) });
                    found = (try q.Count()) > 0;
                }
            } else |err| switch (err) {
                error.OptimisticLockConflict => {
                    // On `field.Version` entities, 0 affected rows may mean either
                    // a stale version (true conflict) or a missing row for this
                    // tenant (404). Disambiguate with a scoped Count().
                    var q = self.client.Query();
                    defer q.deinit();
                    _ = try q.Where(.{ self.tenantPred(tenant_id), self.idPred(id) });
                    if ((try q.Count()) > 0) return error.OptimisticLockConflict;
                    found = false;
                },
                else => return err,
            }
            if (found) {
                if (self.on_event) |cb| cb(.{ .updated = id });
            }
            return found;
        }

        /// Delete a tenant-scoped row; publishes CrudEvent.deleted.
        pub fn delete(self: *Self, tenant_id: i64, id: i64) !bool {
            var b = self.client.Delete();
            defer b.deinit();
            _ = try b.Where(.{ self.tenantPred(tenant_id), self.idPred(id) });
            const affected = try b.Exec();
            if (affected > 0) {
                if (self.on_event) |cb| cb(.{ .deleted = id });
            }
            return affected > 0;
        }

        /// Batch insert (id auto-generated): one multi-row statement per chunk
        /// on SQLite/PostgreSQL, one statement per row on MySQL, which has no
        /// `RETURNING`. Caller deinits the returned id list. Emits one
        /// CrudEvent.created per row.
        ///
        /// `tenant_id` is a **parameter** and is the value written to
        /// `tenant_col`, exactly as `create` does: the entity's own tenant
        /// field is skipped rather than copied, so a freshly built entity left
        /// at the zero value does not write tenant `0`.
        pub fn insertMany(self: *Self, entities: []const Entity, tenant_id: i64) !std.array_list.Managed(i64) {
            var any_created_at = false;
            var any_updated_at = false;
            inline for (info.fields) |f| {
                if (comptime (isAutoTimeField(f) and f.optional)) {
                    for (entities) |e| {
                        if (@field(e, f.name) != null) {
                            if (comptime std.mem.eql(u8, f.name, "created_at")) {
                                any_created_at = true;
                            } else if (comptime std.mem.eql(u8, f.name, "updated_at")) {
                                any_updated_at = true;
                            }
                            break;
                        }
                    }
                }
            }
            const batch_now: i64 = if (any_created_at or any_updated_at) walltime.nowSecs() else 0;

            var b = try self.client.BulkInsert();
            defer b.deinit();
            for (entities) |e| {
                _ = try b.setFieldValue(tenant_col, tenant_id);
                inline for (info.fields) |f| {
                    if (!f.is_id and
                        !std.mem.eql(u8, f.name, "created_by") and
                        !std.mem.eql(u8, f.name, "updated_by") and
                        !std.mem.eql(u8, f.name, tenant_col) and
                        !isSoftDeleteField(f))
                    {
                        if (comptime (isAutoTimeField(f) and f.optional)) {
                            const include = if (comptime std.mem.eql(u8, f.name, "created_at"))
                                any_created_at
                            else
                                any_updated_at;
                            if (include) {
                                const val = @field(e, f.name) orelse batch_now;
                                _ = try b.setFieldValue(f.name, val);
                            }
                        } else {
                            _ = try b.setFieldValue(f.name, @field(e, f.name));
                        }
                    }
                }
                _ = try b.Next();
            }
            const ids = try b.Save();
            if (self.on_event) |cb| {
                for (ids.items) |id| cb(.{ .created = id });
            }
            return ids;
        }

        /// Tenant-safe batch upsert.
        ///
        /// - Rows with `id == 0` are inserted via `BulkInsert` without a PK so
        ///   the database auto-generates positive ids (never inserting literal
        ///   `id = 0` which collides on multi-row SQLite/PostgreSQL batches).
        /// - Rows with `id != 0` first run a tenant-scoped `UPDATE` (`WHERE
        ///   tenant_col = ? AND id = ?`, skipping immutable fields and
        ///   `tenant_col`). If no row matched under `tenant_id`, a plain
        ///   `INSERT` with that `id` and `tenant_id` runs — which succeeds for
        ///   a genuinely absent id and fails with a PK unique violation if
        ///   another tenant already owns that id (preventing cross-tenant row
        ///   hijacking).
        ///
        /// Result ids preserve `entities` order. Emits `CrudEvent.created` /
        /// `CrudEvent.updated` for each written row. Caller deinits the
        /// returned list.
        pub fn upsertMany(self: *Self, entities: []const Entity, tenant_id: i64) !std.array_list.Managed(i64) {
            var out = try std.array_list.Managed(i64).initCapacity(self.allocator, entities.len);
            errdefer out.deinit();
            out.appendNTimesAssumeCapacity(0, entities.len);

            var new_indices = std.ArrayListUnmanaged(usize).empty;
            defer new_indices.deinit(self.allocator);
            try new_indices.ensureTotalCapacity(self.allocator, entities.len);

            // 1. Batch-insert all `id == 0` rows without PK so the DB generates ids.
            var new_count: usize = 0;
            for (entities, 0..) |e, idx| {
                if (@field(e, info.pk_field) == 0) {
                    new_indices.appendAssumeCapacity(idx);
                    new_count += 1;
                }
            }
            if (new_count > 0) {
                var any_created_at = false;
                var any_updated_at = false;
                inline for (info.fields) |f| {
                    if (comptime (isAutoTimeField(f) and f.optional)) {
                        for (new_indices.items) |idx| {
                            if (@field(entities[idx], f.name) != null) {
                                if (comptime std.mem.eql(u8, f.name, "created_at")) {
                                    any_created_at = true;
                                } else if (comptime std.mem.eql(u8, f.name, "updated_at")) {
                                    any_updated_at = true;
                                }
                                break;
                            }
                        }
                    }
                }
                const batch_now: i64 = if (any_created_at or any_updated_at) walltime.nowSecs() else 0;

                var bi = try self.client.BulkInsert();
                defer bi.deinit();
                for (new_indices.items) |idx| {
                    const e = entities[idx];
                    _ = try bi.setFieldValue(tenant_col, tenant_id);
                    inline for (info.fields) |f| {
                        if (!f.is_id and
                            !std.mem.eql(u8, f.name, "created_by") and
                            !std.mem.eql(u8, f.name, "updated_by") and
                            !std.mem.eql(u8, f.name, tenant_col) and
                            !isSoftDeleteField(f))
                        {
                            if (comptime (isAutoTimeField(f) and f.optional)) {
                                const include = if (comptime std.mem.eql(u8, f.name, "created_at"))
                                    any_created_at
                                else
                                    any_updated_at;
                                if (include) {
                                    const val = @field(e, f.name) orelse batch_now;
                                    _ = try bi.setFieldValue(f.name, val);
                                }
                            } else {
                                _ = try bi.setFieldValue(f.name, @field(e, f.name));
                            }
                        }
                    }
                    _ = try bi.Next();
                }
                const inserted = try bi.Save();
                defer inserted.deinit();
                for (new_indices.items, inserted.items) |idx, new_id| {
                    out.items[idx] = new_id;
                    if (self.on_event) |cb| cb(.{ .created = new_id });
                }
            }

            // 2. For `id != 0` rows: tenant-scoped UPDATE first, else plain INSERT.
            for (entities, 0..) |e, idx| {
                const pk = @field(e, info.pk_field);
                if (pk == 0) continue;

                var ub = self.client.Update();
                defer ub.deinit();
                inline for (info.fields) |f| {
                    if (!f.is_id and
                        !f.immutable and
                        !std.mem.eql(u8, f.name, tenant_col) and
                        !std.mem.eql(u8, f.name, "created_by") and
                        !std.mem.eql(u8, f.name, "updated_by") and
                        !isAutoTimeField(f) and
                        !isSoftDeleteField(f))
                    {
                        _ = try ub.setFieldValue(f.name, @field(e, f.name));
                    }
                }
                _ = try ub.Where(.{ self.tenantPred(tenant_id), self.idPred(pk) });
                var matched = false;
                if (ub.Save()) |affected| {
                    matched = affected > 0;
                    if (!matched and self.client.driver.dialect().kind() == .mysql) {
                        var q = self.client.Query();
                        defer q.deinit();
                        _ = try q.Where(.{ self.tenantPred(tenant_id), self.idPred(pk) });
                        matched = (try q.Count()) > 0;
                    }
                } else |err| switch (err) {
                    error.OptimisticLockConflict => {
                        var q = self.client.Query();
                        defer q.deinit();
                        _ = try q.Where(.{ self.tenantPred(tenant_id), self.idPred(pk) });
                        if ((try q.Count()) > 0) return error.OptimisticLockConflict;
                        // Row does not exist for this tenant: fall through to
                        // Create() without repeating the MySQL Count() check.
                        matched = false;
                    },
                    else => return err,
                }
                if (matched) {
                    out.items[idx] = pk;
                    if (self.on_event) |cb| cb(.{ .updated = pk });
                    continue;
                }

                // Plain INSERT (not ON CONFLICT DO UPDATE): succeeds if `pk` is
                // absent, rejects with UniqueViolation if owned by another tenant.
                var cb = try self.client.Create();
                defer cb.deinit();
                _ = try cb.setFieldValue(tenant_col, tenant_id);
                inline for (info.fields) |f| {
                    if (!std.mem.eql(u8, f.name, "created_by") and
                        !std.mem.eql(u8, f.name, "updated_by") and
                        !std.mem.eql(u8, f.name, tenant_col) and
                        !isSoftDeleteField(f))
                    {
                        const val = @field(e, f.name);
                        if (comptime (isAutoTimeField(f) and f.optional)) {
                            if (val != null) {
                                _ = try cb.setFieldValue(f.name, val);
                            }
                        } else {
                            _ = try cb.setFieldValue(f.name, val);
                        }
                    }
                }
                var created = try cb.Save();
                defer zent_deinit(infos, info, &created, self.client.allocator);
                const new_id = @field(created, info.pk_field);
                out.items[idx] = new_id;
                if (self.on_event) |cb_evt| cb_evt(.{ .created = new_id });
            }

            return out;
        }
    };
}

const zent_deinit = @import("../codegen/entity.zig").deinitEntity;
/// The owned copy `getOwned` hands back now lives with the entity module's
/// other ownership helpers: `entity.ownedCopy` is the `deinitEntity`-compatible
/// counterpart of `dupeEntityTo`, and this is the CRUD path into it.
const ownedCopy = @import("../codegen/entity.zig").ownedCopy;

test "CrudService list/get/create/update/delete with events and tenant isolation" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const deinitEntity = @import("../codegen/entity.zig").deinitEntity;

    const Product = Schema("Product", .{ .fields = &.{
        field.Int("tenant_id"),
        field.String("name"),
        field.Int("price_cents"),
    } });

    const info = comptime fromSchema(Product);
    const TypeInfo = graph_mod.TypeInfo;
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    const Recorder = struct {
        var count: usize = 0;
        var created: i64 = 0;
        var updated: i64 = 0;
        var deleted: i64 = 0;
        fn on(e: CrudEvent(infos, info)) void {
            count += 1;
            switch (e) {
                .created => |id| created = id,
                .updated => |id| updated = id,
                .deleted => |id| deleted = id,
            }
        }
    };

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const Client = codegen.EntityClient(infos, info);
    const client = Client.init(allocator, driver.asDriver());
    var svc = Service.init(allocator, client);
    svc.setEventListener(&Recorder.on);

    const a_id = try svc.create(.{ .id = 0, .tenant_id = 0, .name = "a", .price_cents = 100 }, 1);
    const b_id = try svc.create(.{ .id = 0, .tenant_id = 0, .name = "b", .price_cents = 200 }, 1);
    const c_id = try svc.create(.{ .id = 0, .tenant_id = 0, .name = "c", .price_cents = 300 }, 2);
    try std.testing.expectEqual(@as(i64, 3), Recorder.created);
    try std.testing.expectEqual(@as(usize, 3), Recorder.count);

    var page1 = try svc.list(1, 1, 10);
    defer page1.deinit();
    try std.testing.expectEqual(@as(i64, 2), page1.total);
    try std.testing.expectEqual(@as(usize, 2), page1.items.items.len);

    var page2 = try svc.list(2, 1, 10);
    defer page2.deinit();
    try std.testing.expectEqual(@as(usize, 1), page2.items.items.len);

    var got = (try svc.getOwned(allocator, 1, a_id)).?;
    defer deinitEntity(infos, info, &got, allocator);
    try std.testing.expectEqualStrings("a", got.name);
    // Tenant isolation: tenant 2 must not see tenant 1's row.
    try std.testing.expect((try svc.getOwned(allocator, 2, a_id)) == null);

    var updated = got;
    updated.name = "a2";
    try std.testing.expect(try svc.update(updated, 1));
    try std.testing.expectEqual(a_id, Recorder.updated);

    try std.testing.expect(try svc.delete(2, c_id));
    try std.testing.expectEqual(c_id, Recorder.deleted);
    try std.testing.expect(!try svc.delete(2, c_id)); // already gone

    _ = b_id;
}

test "CrudService get with mismatched allocator (arena copy)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const deinitEntity = @import("../codegen/entity.zig").deinitEntity;

    const Item = Schema("Item", .{ .fields = &.{
        field.Int("tenant_id"),
        field.String("name"),
    } });
    const info = comptime fromSchema(Item);
    const TypeInfo = graph_mod.TypeInfo;
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const Client = codegen.EntityClient(infos, info);
    const client = Client.init(allocator, driver.asDriver());
    var svc = Service.init(allocator, client);
    const id = try svc.create(.{ .id = 0, .tenant_id = 0, .name = "hello-world" }, 7);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var got = (try svc.getOwned(arena.allocator(), 7, id)).?;
    defer deinitEntity(infos, info, &got, arena.allocator());
    try std.testing.expectEqualStrings("hello-world", got.name);

    // The entity above carries `tenant_id = 0`, and the row belongs to 7: the
    // parameter is what is written, not the caller's entity. Before this both
    // reads below found the row, because the write loop copied the entity's
    // tenant column and the interceptor only fills a column it finds missing.
    try std.testing.expect((try svc.getOwned(arena.allocator(), 8, id)) == null);
    try std.testing.expect((try svc.getOwned(arena.allocator(), 0, id)) == null);
}

test "CrudService getOwned keeps a JSON payload whose source arena getOwned released" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const deinitEntity = @import("../codegen/entity.zig").deinitEntity;

    const Settings = struct { theme: []const u8, retries: i64 };
    const Widget = Schema("OwnedJsonWidget", .{ .fields = &.{
        field.Int("tenant_id"),
        field.String("name"),
        field.JSON("settings", Settings),
    } });
    const info = comptime fromSchema(Widget);
    const TypeInfo = graph_mod.TypeInfo;
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const client = codegen.EntityClient(infos, info).init(allocator, driver.asDriver());
    var svc = Service.init(allocator, client);

    const id = try svc.create(.{
        .id = 0,
        .tenant_id = 0,
        .name = "widget",
        .settings = .{ .theme = "dark", .retries = 3 },
        .json_arena = null,
    }, 7);

    var got = (try svc.getOwned(allocator, 7, id)).?;
    // The scan row's JSON arena is released by getOwned before it returns, so
    // the copy's payload has to be its own. Before the fix these read the freed
    // source arena (garbage), and the `deinitEntity` below hit a double free.
    try std.testing.expectEqualStrings("dark", got.settings.theme);
    try std.testing.expectEqual(@as(i64, 3), got.settings.retries);
    // One call frees both halves: string fields with the allocator, the JSON
    // payload with the copy's own arena.
    deinitEntity(infos, info, &got, allocator);
}

test "CrudService insertMany/upsertMany batch writes" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Product = Schema("BatchProduct", .{
        .fields = &.{
            field.Int("tenant_id"),
            field.String("name"),
            field.Int("price_cents"),
        },
    });
    const info = comptime fromSchema(Product);
    const TypeInfo = graph_mod.TypeInfo;
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    const Recorder = struct {
        var created: usize = 0;
        fn on(e: CrudEvent(infos, info)) void {
            switch (e) {
                .created => created += 1,
                else => {},
            }
        }
    };

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const Client = codegen.EntityClient(infos, info);
    const client = Client.init(allocator, driver.asDriver());
    var svc = Service.init(allocator, client);
    svc.setEventListener(&Recorder.on);

    const ids = try svc.insertMany(&.{
        .{ .id = 0, .tenant_id = 1, .name = "a", .price_cents = 100 },
        .{ .id = 0, .tenant_id = 1, .name = "b", .price_cents = 200 },
        .{ .id = 0, .tenant_id = 1, .name = "c", .price_cents = 300 },
    }, 1);
    defer ids.deinit();
    try std.testing.expectEqual(@as(usize, 3), ids.items.len);
    try std.testing.expectEqual(@as(usize, 3), Recorder.created);

    var page = try svc.list(1, 1, 10);
    defer page.deinit();
    try std.testing.expectEqual(@as(i64, 3), page.total);

    // Upsert: update existing id + insert a new row (id 0 -> new).
    const ups = try svc.upsertMany(&.{
        .{ .id = ids.items[0], .tenant_id = 1, .name = "a2", .price_cents = 150 },
        .{ .id = 0, .tenant_id = 1, .name = "d", .price_cents = 400 },
    }, 1);
    defer ups.deinit();
    try std.testing.expectEqual(@as(usize, 2), ups.items.len);

    var page2 = try svc.list(1, 1, 10);
    defer page2.deinit();
    try std.testing.expectEqual(@as(i64, 4), page2.total);
}

test "CrudService insertMany/upsertMany write the tenant parameter, not the entity's zero value" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Product = Schema("BatchTenantProduct", .{ .fields = &.{
        field.Int("tenant_id"),
        field.String("name"),
        field.Int("price_cents"),
    } });
    const info = comptime fromSchema(Product);
    const TypeInfo = graph_mod.TypeInfo;
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const client = codegen.EntityClient(infos, info).init(allocator, driver.asDriver());
    var svc = Service.init(allocator, client);

    // The entities carry the zero tenant (the default of a freshly built one);
    // the parameter is what must be written, exactly as `create` already does.
    const ids = try svc.insertMany(&.{
        .{ .id = 0, .tenant_id = 0, .name = "x", .price_cents = 1 },
        .{ .id = 0, .tenant_id = 0, .name = "y", .price_cents = 2 },
    }, 7);
    defer ids.deinit();
    try std.testing.expectEqual(@as(usize, 2), ids.items.len);

    var page7 = try svc.list(7, 1, 10);
    defer page7.deinit();
    try std.testing.expectEqual(@as(i64, 2), page7.total);
    // Nothing landed in tenant 0, which is where the entity's own value put it.
    var page0 = try svc.list(0, 1, 10);
    defer page0.deinit();
    try std.testing.expectEqual(@as(i64, 0), page0.total);

    // The upsert path scopes the same way.
    const ups = try svc.upsertMany(&.{
        .{ .id = 0, .tenant_id = 0, .name = "z", .price_cents = 3 },
    }, 9);
    defer ups.deinit();
    try std.testing.expectEqual(@as(usize, 1), ups.items.len);
    var page9 = try svc.list(9, 1, 10);
    defer page9.deinit();
    try std.testing.expectEqual(@as(i64, 1), page9.total);
}

test "CrudService handles optional string fields in create/get" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const deinitEntity = @import("../codegen/entity.zig").deinitEntity;

    const Product = Schema("OptionalProduct", .{
        .fields = &.{
            field.Int("tenant_id"),
            field.String("name"),
            field.String("description").Optional(),
        },
    });
    const info = comptime fromSchema(Product);
    const TypeInfo = graph_mod.TypeInfo;
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const client = codegen.EntityClient(infos, info).init(allocator, driver.asDriver());
    var svc = Service.init(allocator, client);

    const a_id = try svc.create(.{ .id = 0, .tenant_id = 0, .name = "a", .description = null }, 1);
    const b_id = try svc.create(.{ .id = 0, .tenant_id = 0, .name = "b", .description = "desc" }, 1);

    var got_a = (try svc.getOwned(allocator, 1, a_id)).?;
    defer deinitEntity(infos, info, &got_a, allocator);
    try std.testing.expect(got_a.description == null);

    var got_b = (try svc.getOwned(allocator, 1, b_id)).?;
    defer deinitEntity(infos, info, &got_b, allocator);
    try std.testing.expectEqualStrings("desc", got_b.description.?);
}

/// A driver that answers every statement with the shape MySQL produces for an
/// idempotent write: the UPDATE reports **0 changed rows** (CLIENT_FOUND_ROWS
/// is off) while the row exists, and the existence re-check `Count()` query
/// reports a configurable row count. Lets the zero path of
/// `CrudService.update` be observed without a MySQL server.
const ChangedRowsDriver = struct {
    /// What the count query answers: 1 = row exists, 0 = row missing.
    count_value: i64 = 0,
    update_calls: usize = 0,
    count_queries: usize = 0,
    row_consumed: bool = false,

    fn execFn(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, query_sql: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
        const self: *ChangedRowsDriver = @ptrCast(@alignCast(ptr));
        if (std.mem.startsWith(u8, query_sql, "UPDATE")) self.update_calls += 1;
        return .{ .rows_affected = 0, .rows_affected_known = true, .last_insert_id = null };
    }

    fn queryFn(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
        const self: *ChangedRowsDriver = @ptrCast(@alignCast(ptr));
        self.count_queries += 1;
        self.row_consumed = false;
        return .{ .ptr = self, .vtable = &rows_vtable };
    }

    fn beginTxFn(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
        return error.TxFailed;
    }

    fn closeFn(_: *anyopaque) void {}

    fn dialectFn(_: *anyopaque) Dialect {
        return .mysql;
    }

    fn pingFn(_: *anyopaque) sql_driver.Error!void {}

    fn inTxFn(_: *anyopaque) bool {
        return false;
    }

    fn savepointFn(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
        return error.TxFailed;
    }

    const vtable = sql_driver.Driver.VTable{
        .exec = execFn,
        .query = queryFn,
        .beginTx = beginTxFn,
        .close = closeFn,
        .dialect = dialectFn,
        .ping = pingFn,
        .inTransaction = inTxFn,
        .beginSavepoint = savepointFn,
    };

    fn asDriver(self: *ChangedRowsDriver) sql_driver.Driver {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const rows_vtable = sql_driver.Rows.VTable{
        .next = rowsNext,
        .deinit = rowsDeinit,
    };

    fn rowsNext(ptr: *anyopaque) ?sql_driver.Row {
        const self: *ChangedRowsDriver = @ptrCast(@alignCast(ptr));
        if (self.row_consumed) return null;
        self.row_consumed = true;
        return .{ .ptr = self, .vtable = &row_vtable };
    }

    fn rowsDeinit(_: *anyopaque) void {}

    const row_vtable = sql_driver.Row.VTable{
        .columnCount = rowColumnCount,
        .columnName = rowColumnName,
        .getBool = rowGetBool,
        .getInt = rowGetInt,
        .getFloat = rowGetFloat,
        .getText = rowGetText,
        .getBlob = rowGetBlob,
        .isNull = rowIsNull,
    };

    fn rowColumnCount(_: *anyopaque) usize {
        return 1;
    }
    fn rowColumnName(_: *anyopaque, _: usize) []const u8 {
        return "count";
    }
    fn rowGetBool(_: *anyopaque, _: usize) ?bool {
        return null;
    }
    fn rowGetInt(ptr: *anyopaque, _: usize) ?i64 {
        const self: *ChangedRowsDriver = @ptrCast(@alignCast(ptr));
        return self.count_value;
    }
    fn rowGetFloat(_: *anyopaque, _: usize) ?f64 {
        return null;
    }
    fn rowGetText(_: *anyopaque, _: usize) ?[]const u8 {
        return null;
    }
    fn rowGetBlob(_: *anyopaque, _: usize) ?[]const u8 {
        return null;
    }
    fn rowIsNull(_: *anyopaque, _: usize) bool {
        return false;
    }
};

test "CrudService update answers true for an idempotent write (0 changed rows, row exists)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;

    const Product = Schema("ChangedRowsProduct", .{ .fields = &.{
        field.Int("tenant_id"),
        field.String("name"),
        field.Int("price_cents"),
    } });
    const info = comptime fromSchema(Product);
    const TypeInfo = graph_mod.TypeInfo;
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    const Recorder = struct {
        var updated: i64 = -1;
        fn on(e: CrudEvent(infos, info)) void {
            switch (e) {
                .updated => |id| updated = id,
                else => {},
            }
        }
    };

    var mock = ChangedRowsDriver{ .count_value = 1 };
    const client = codegen.EntityClient(infos, info).init(allocator, mock.asDriver());
    var svc = Service.init(allocator, client);
    svc.setEventListener(&Recorder.on);

    // The UPDATE reports 0 changed rows — MySQL's answer when the values are
    // written back unchanged — but the row exists. The answer must be true
    // (what SQLite/PostgreSQL already answer with their matched-rows count),
    // and the updated event must fire exactly as it does on those dialects.
    try std.testing.expect(try svc.update(.{ .id = 7, .tenant_id = 0, .name = "a", .price_cents = 100 }, 1));
    try std.testing.expectEqual(@as(i64, 7), Recorder.updated);
    try std.testing.expectEqual(@as(usize, 1), mock.update_calls);
    // The zero path cost exactly one existence query.
    try std.testing.expectEqual(@as(usize, 1), mock.count_queries);
}

test "CrudService update answers false when the row is missing (0 changed rows, no row)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;

    const Product = Schema("MissingRowProduct", .{ .fields = &.{
        field.Int("tenant_id"),
        field.String("name"),
    } });
    const info = comptime fromSchema(Product);
    const TypeInfo = graph_mod.TypeInfo;
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    const Recorder = struct {
        var fired: bool = false;
        fn on(e: CrudEvent(infos, info)) void {
            switch (e) {
                .updated => fired = true,
                else => {},
            }
        }
    };

    var mock = ChangedRowsDriver{ .count_value = 0 };
    const client = codegen.EntityClient(infos, info).init(allocator, mock.asDriver());
    var svc = Service.init(allocator, client);
    svc.setEventListener(&Recorder.on);

    // 0 changed rows and the existence re-check finds nothing: false, and no
    // updated event — the 404 answer the doc comment promises.
    try std.testing.expect(!(try svc.update(.{ .id = 42, .tenant_id = 0, .name = "a" }, 1)));
    try std.testing.expect(!Recorder.fired);
}

test "CrudService update idempotent write-back on sqlite returns true; missing row returns false" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const deinitEntity = @import("../codegen/entity.zig").deinitEntity;

    const Product = Schema("IdempotentProduct", .{ .fields = &.{
        field.Int("tenant_id"),
        field.String("name"),
        field.Int("price_cents"),
    } });
    const info = comptime fromSchema(Product);
    const TypeInfo = graph_mod.TypeInfo;
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const client = codegen.EntityClient(infos, info).init(allocator, driver.asDriver());
    var svc = Service.init(allocator, client);

    const id = try svc.create(.{ .id = 0, .tenant_id = 0, .name = "a", .price_cents = 100 }, 1);

    var got = (try svc.getOwned(allocator, 1, id)).?;
    defer deinitEntity(infos, info, &got, allocator);
    // Idempotent PUT: the fetched row written back unchanged. On MySQL the
    // UPDATE counts 0 changed rows; on SQLite it counts the matched row —
    // either way the answer is true (the MySQL-shaped case is pinned against
    // a real server in tests/integration/mysql.zig and against
    // ChangedRowsDriver above).
    try std.testing.expect(try svc.update(got, 1));

    // Missing row: false, through the same zero path with a real driver.
    var gone = got;
    gone.id = 999999;
    try std.testing.expect(!(try svc.update(gone, 1)));
}

test "an owned row is released through deinitRowWith, with its own allocator" {
    // `getOwned` copies into the caller's allocator while `All()` rows belong
    // to the client's; both are the same `Entity` type, so nothing but the call
    // site says which allocator must free. `deinitRowWith` is that choice
    // spelled out — and `std.testing.allocator` fails on any leak or invalid
    // free, so this asserts the pairing instead of describing it.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const deinitEntity = @import("../codegen/entity.zig").deinitEntity;
    const TypeInfo = @import("../codegen/graph.zig").TypeInfo;

    const OwRow = Schema("OwRow", .{ .fields = &.{
        field.Int("tenant_id"),
        field.String("name"),
    } });
    const info = comptime fromSchema(OwRow);
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const root = @import("../codegen/client.zig").makeClient(infos, allocator, driver.asDriver());
    const client = root.ow_row;
    var svc = Service.init(allocator, client);

    const id = try svc.create(.{ .id = 0, .tenant_id = 1, .name = "owned" }, 1);

    // The owned copy: freed with the allocator that produced it.
    var got = (try svc.getOwned(allocator, 1, id)).?;
    try std.testing.expectEqualStrings("owned", got.name);
    client.deinitRowWith(allocator, &got);

    // The client's own row: freed with the client's allocator, as before.
    var q = client.Query();
    defer q.deinit();
    _ = try q.Where(.{client.predicates.idEQ(.{ .int = id })});
    var rows = try q.All();
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    client.deinitRows(&rows);

    // The manual pair stays available and equivalent.
    var again = (try svc.getOwned(allocator, 1, id)).?;
    deinitEntity(infos, info, &again, allocator);
}

test "CrudService frees client rows with client.allocator when service allocator differs" {
    const gpa = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const TypeInfo = @import("../codegen/graph.zig").TypeInfo;

    const SplitRow = Schema("SplitAllocRow", .{ .fields = &.{
        field.Int("tenant_id"),
        field.String("name"),
    } });
    const info = comptime fromSchema(SplitRow);
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    var driver = try sqlite_driver.SQLiteDriver.open(gpa, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(gpa, driver.asDriver(), infos);

    // Client owns allocations via `gpa`; CrudService is constructed with a
    // separate request arena. Previously `create` and `getOwned` freed client
    // entities with `self.allocator` (the arena) instead of `client.allocator`
    // (`gpa`), leaking client allocations under `gpa`.
    var req_arena = std.heap.ArenaAllocator.init(gpa);
    defer req_arena.deinit();

    const root = @import("../codegen/client.zig").makeClient(infos, gpa, driver.asDriver());
    var svc = Service.init(req_arena.allocator(), root.split_alloc_row);

    const id = try svc.create(.{ .id = 0, .tenant_id = 7, .name = "hello" }, 7);
    const got = (try svc.getOwned(req_arena.allocator(), 7, id)).?;
    try std.testing.expectEqualStrings("hello", got.name);
}

test "CrudService.update skips immutable fields and works with custom pk_field" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const TypeInfo = @import("../codegen/graph.zig").TypeInfo;

    const CustomPkItem = Schema("CustomPkItem", .{
        .pk = "item_id",
        .fields = &.{
            field.Int("item_id"),
            field.Int("tenant_id"),
            field.String("code").Immutable(),
            field.String("name"),
        },
    });
    const info = comptime fromSchema(CustomPkItem);
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const root = @import("../codegen/client.zig").makeClient(infos, allocator, driver.asDriver());
    var svc = Service.init(allocator, root.custom_pk_item);

    const id = try svc.create(.{ .item_id = 0, .tenant_id = 5, .code = "IMM-1", .name = "v1" }, 5);
    try std.testing.expect(id > 0);

    // Update mutates `name` while skipping immutable `code` (without compile error)
    // and addressing the row by its custom primary key field `item_id`.
    const updated = try svc.update(.{ .item_id = id, .tenant_id = 5, .code = "IGNORED", .name = "v2" }, 5);
    try std.testing.expect(updated);

    var fetched = (try svc.getOwned(allocator, 5, id)).?;
    defer root.custom_pk_item.deinitRowWith(allocator, &fetched);
    try std.testing.expectEqual(id, fetched.item_id);
    try std.testing.expectEqualStrings("IMM-1", fetched.code);
    try std.testing.expectEqualStrings("v2", fetched.name);

    // Pass 26: upsertMany must preserve immutable fields, handle multiple id==0
    // new rows cleanly, and refuse cross-tenant row hijacking.
    const batch_ids = try svc.upsertMany(&.{
        .{ .item_id = 0, .tenant_id = 5, .code = "NEW-1", .name = "n1" },
        .{ .item_id = 0, .tenant_id = 5, .code = "NEW-2", .name = "n2" },
        .{ .item_id = id, .tenant_id = 5, .code = "HIJACK", .name = "v3" },
    }, 5);
    defer batch_ids.deinit();
    try std.testing.expectEqual(@as(usize, 3), batch_ids.items.len);
    try std.testing.expect(batch_ids.items[0] > 0);
    try std.testing.expect(batch_ids.items[1] > 0);
    try std.testing.expect(batch_ids.items[0] != batch_ids.items[1]);
    try std.testing.expectEqual(id, batch_ids.items[2]);

    var after_own = (try svc.getOwned(allocator, 5, id)).?;
    defer root.custom_pk_item.deinitRowWith(allocator, &after_own);
    try std.testing.expectEqualStrings("IMM-1", after_own.code);
    try std.testing.expectEqualStrings("v3", after_own.name);

    // Tenant 99 attempting to upsert tenant 5's PK must fail (not hijack!).
    try std.testing.expectError(error.UniqueViolation, svc.upsertMany(&.{
        .{ .item_id = id, .tenant_id = 99, .code = "STOLEN", .name = "pwned" },
    }, 99));
    // Verify tenant 5's row is completely untouched.
    var still_t5 = (try svc.getOwned(allocator, 5, id)).?;
    defer root.custom_pk_item.deinitRowWith(allocator, &still_t5);
    try std.testing.expectEqual(@as(i64, 5), still_t5.tenant_id);
    try std.testing.expectEqualStrings("v3", still_t5.name);
}

test "CrudService update and upsertMany handle field.Version optimistic locking" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const TypeInfo = @import("../codegen/graph.zig").TypeInfo;

    const VersionedItem = Schema("VersionedCrudItem", .{
        .fields = &.{
            field.Int("tenant_id"),
            field.String("name"),
            field.Version("version"),
        },
    });
    const info = comptime fromSchema(VersionedItem);
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    const Recorder = struct {
        var updated_count: usize = 0;
        fn on(e: CrudEvent(infos, info)) void {
            switch (e) {
                .updated => updated_count += 1,
                else => {},
            }
        }
    };
    Recorder.updated_count = 0;

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const root = @import("../codegen/client.zig").makeClient(infos, allocator, driver.asDriver());
    var svc = Service.init(allocator, root.versioned_crud_item);
    svc.setEventListener(&Recorder.on);

    // 1. update on missing row must return false (404), NOT OptimisticLockConflict.
    try std.testing.expect(!(try svc.update(.{ .id = 9999, .tenant_id = 1, .name = "ghost", .version = 0 }, 1)));
    try std.testing.expectEqual(@as(usize, 0), Recorder.updated_count);

    // Create a row and update it with the matching version.
    const id = try svc.create(.{ .id = 0, .tenant_id = 1, .name = "v0", .version = 0 }, 1);
    try std.testing.expect(try svc.update(.{ .id = id, .tenant_id = 1, .name = "v1", .version = 0 }, 1));
    try std.testing.expectEqual(@as(usize, 1), Recorder.updated_count);

    // Different tenant must also see false (404), not OptimisticLockConflict.
    try std.testing.expect(!(try svc.update(.{ .id = id, .tenant_id = 2, .name = "wrong-tenant", .version = 0 }, 2)));

    // 2. update with stale version must return error.OptimisticLockConflict.
    try std.testing.expectError(
        error.OptimisticLockConflict,
        svc.update(.{ .id = id, .tenant_id = 1, .name = "stale", .version = 0 }, 1),
    );

    // 3. upsertMany with explicit non-zero PK for a new row inserts cleanly.
    const inserted_ids = try svc.upsertMany(&.{
        .{ .id = 500, .tenant_id = 1, .name = "explicit-pk", .version = 1 },
    }, 1);
    defer inserted_ids.deinit();
    try std.testing.expectEqual(@as(usize, 1), inserted_ids.items.len);
    try std.testing.expectEqual(@as(i64, 500), inserted_ids.items[0]);

    var fetched_new = (try svc.getOwned(allocator, 1, 500)).?;
    defer root.versioned_crud_item.deinitRowWith(allocator, &fetched_new);
    try std.testing.expectEqualStrings("explicit-pk", fetched_new.name);
    try std.testing.expectEqual(@as(i64, 1), fetched_new.version);

    // 4. upsertMany with stale version on an existing row returns OptimisticLockConflict.
    try std.testing.expectError(
        error.OptimisticLockConflict,
        svc.upsertMany(&.{
            .{ .id = 500, .tenant_id = 1, .name = "stale-upsert", .version = 0 },
        }, 1),
    );

    // And upsertMany with the current version updates and bumps version.
    const updated_ids = try svc.upsertMany(&.{
        .{ .id = 500, .tenant_id = 1, .name = "fresh-upsert", .version = 1 },
    }, 1);
    defer updated_ids.deinit();
    try std.testing.expectEqual(@as(i64, 500), updated_ids.items[0]);

    var fetched_updated = (try svc.getOwned(allocator, 1, 500)).?;
    defer root.versioned_crud_item.deinitRowWith(allocator, &fetched_updated);
    try std.testing.expectEqualStrings("fresh-upsert", fetched_updated.name);
    try std.testing.expectEqual(@as(i64, 2), fetched_updated.version);
}

test "CrudService upsertMany emits created and updated events" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const TypeInfo = @import("../codegen/graph.zig").TypeInfo;

    const EvtItem = Schema("UpsertEventItem", .{
        .fields = &.{
            field.Int("tenant_id"),
            field.String("name"),
        },
    });
    const info = comptime fromSchema(EvtItem);
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    const EventLog = struct {
        var created_ids: [8]i64 = undefined;
        var created_len: usize = 0;
        var updated_ids: [8]i64 = undefined;
        var updated_len: usize = 0;

        fn reset() void {
            created_len = 0;
            updated_len = 0;
        }

        fn on(e: CrudEvent(infos, info)) void {
            switch (e) {
                .created => |id| {
                    created_ids[created_len] = id;
                    created_len += 1;
                },
                .updated => |id| {
                    updated_ids[updated_len] = id;
                    updated_len += 1;
                },
                .deleted => {},
            }
        }
    };
    EventLog.reset();

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const client = codegen.EntityClient(infos, info).init(allocator, driver.asDriver());
    var svc = Service.init(allocator, client);

    const existing_id = try svc.create(.{ .id = 0, .tenant_id = 1, .name = "orig" }, 1);
    svc.setEventListener(&EventLog.on);

    // Mix all three paths: BulkInsert (id == 0), UPDATE (existing_id), and
    // fallback Create (explicit absent id = 777).
    const ids = try svc.upsertMany(&.{
        .{ .id = existing_id, .tenant_id = 1, .name = "updated" },
        .{ .id = 0, .tenant_id = 1, .name = "auto-created" },
        .{ .id = 777, .tenant_id = 1, .name = "explicit-created" },
    }, 1);
    defer ids.deinit();

    try std.testing.expectEqual(@as(usize, 2), EventLog.created_len);
    try std.testing.expectEqual(ids.items[1], EventLog.created_ids[0]);
    try std.testing.expectEqual(@as(i64, 777), EventLog.created_ids[1]);

    try std.testing.expectEqual(@as(usize, 1), EventLog.updated_len);
    try std.testing.expectEqual(existing_id, EventLog.updated_ids[0]);
}

test "CrudService preserves TimeMixin defaults, refreshes updated_at, and ignores deleted_at" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const mixin = @import("../core/mixin.zig");
    const TypeInfo = @import("../codegen/graph.zig").TypeInfo;

    const AutoDoc = Schema("AutoFieldsDoc", .{
        .fields = &.{
            field.Int("tenant_id"),
            field.String("title"),
        },
        .mixins = &.{ mixin.TimeMixin, mixin.SoftDeleteMixin },
        .soft_delete = true,
    });
    const info = comptime fromSchema(AutoDoc);
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const root = @import("../codegen/client.zig").makeClient(infos, allocator, driver.asDriver());
    var svc = Service.init(allocator, root.auto_fields_doc);

    // 1. create with null created_at/updated_at preserves DB defaults, and
    //    non-null deleted_at is ignored so the row is not born soft-deleted.
    const id = try svc.create(.{
        .id = 0,
        .tenant_id = 1,
        .title = "hello",
        .created_at = null,
        .updated_at = null,
        .deleted_at = 123456,
    }, 1);

    var after_create = (try svc.getOwned(allocator, 1, id)).?;
    defer root.auto_fields_doc.deinitRowWith(allocator, &after_create);
    try std.testing.expect(after_create.created_at != null);
    try std.testing.expect(after_create.updated_at != null);
    try std.testing.expect(after_create.deleted_at == null);
    const orig_created_at = after_create.created_at.?;

    // Rewind updated_at in DB so we can assert auto-refresh deterministically.
    _ = try driver.asDriver().exec(
        "UPDATE \"" ++ info.table_name ++ "\" SET \"updated_at\" = 10 WHERE \"id\" = ?",
        &.{.{ .int = id }},
    );

    // 2. update must not clobber created_at, must auto-refresh updated_at,
    //    and passing a non-null deleted_at must NOT soft-delete the row.
    const ok = try svc.update(.{
        .id = id,
        .tenant_id = 1,
        .title = "hello-v2",
        .created_at = 1,
        .updated_at = 2,
        .deleted_at = 999999,
    }, 1);
    try std.testing.expect(ok);

    var after_update = (try svc.getOwned(allocator, 1, id)).?;
    defer root.auto_fields_doc.deinitRowWith(allocator, &after_update);
    try std.testing.expectEqualStrings("hello-v2", after_update.title);
    try std.testing.expectEqual(@as(?i64, orig_created_at), after_update.created_at);
    try std.testing.expect(after_update.updated_at != null);
    try std.testing.expect(after_update.updated_at.? > 10);
    try std.testing.expect(after_update.deleted_at == null);

    // 3. insertMany with null timestamps preserves DB defaults and ignores deleted_at.
    const batch_ids = try svc.insertMany(&.{
        .{ .id = 0, .tenant_id = 1, .title = "b1", .created_at = null, .updated_at = null, .deleted_at = 555 },
        .{ .id = 0, .tenant_id = 1, .title = "b2", .created_at = null, .updated_at = null, .deleted_at = 666 },
    }, 1);
    defer batch_ids.deinit();
    for (batch_ids.items) |bid| {
        var row = (try svc.getOwned(allocator, 1, bid)).?;
        defer root.auto_fields_doc.deinitRowWith(allocator, &row);
        try std.testing.expect(row.created_at != null);
        try std.testing.expect(row.updated_at != null);
        try std.testing.expect(row.deleted_at == null);
    }

    // 4. upsertMany preserves defaults on BulkInsert & fallback Create, and
    //    never clobbers created_at / soft-deletes on UPDATE.
    _ = try driver.asDriver().exec(
        "UPDATE \"" ++ info.table_name ++ "\" SET \"updated_at\" = 10 WHERE \"id\" = ?",
        &.{.{ .int = id }},
    );
    const up_ids = try svc.upsertMany(&.{
        .{ .id = id, .tenant_id = 1, .title = "hello-v3", .created_at = 7, .updated_at = 8, .deleted_at = 777 },
        .{ .id = 0, .tenant_id = 1, .title = "up-auto", .created_at = null, .updated_at = null, .deleted_at = 888 },
        .{ .id = 888, .tenant_id = 1, .title = "up-explicit", .created_at = null, .updated_at = null, .deleted_at = 999 },
    }, 1);
    defer up_ids.deinit();

    var up_existing = (try svc.getOwned(allocator, 1, id)).?;
    defer root.auto_fields_doc.deinitRowWith(allocator, &up_existing);
    try std.testing.expectEqualStrings("hello-v3", up_existing.title);
    try std.testing.expectEqual(@as(?i64, orig_created_at), up_existing.created_at);
    try std.testing.expect(up_existing.updated_at != null and up_existing.updated_at.? > 10);
    try std.testing.expect(up_existing.deleted_at == null);

    var up_auto = (try svc.getOwned(allocator, 1, up_ids.items[1])).?;
    defer root.auto_fields_doc.deinitRowWith(allocator, &up_auto);
    try std.testing.expect(up_auto.created_at != null);
    try std.testing.expect(up_auto.updated_at != null);
    try std.testing.expect(up_auto.deleted_at == null);

    var up_explicit = (try svc.getOwned(allocator, 1, 888)).?;
    defer root.auto_fields_doc.deinitRowWith(allocator, &up_explicit);
    try std.testing.expect(up_explicit.created_at != null);
    try std.testing.expect(up_explicit.updated_at != null);
    try std.testing.expect(up_explicit.deleted_at == null);
}

test "CrudService insertMany and upsertMany preserve explicit TimeMixin timestamps in mixed batches" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const mixin = @import("../core/mixin.zig");
    const TypeInfo = @import("../codegen/graph.zig").TypeInfo;

    const MixedTimeDoc = Schema("MixedTimeDoc", .{
        .fields = &.{
            field.Int("tenant_id"),
            field.String("title"),
        },
        .mixins = &.{mixin.TimeMixin},
    });
    const info = comptime fromSchema(MixedTimeDoc);
    const infos = &[_]TypeInfo{info};
    const Service = CrudService(infos, info, "tenant_id");

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const root = @import("../codegen/client.zig").makeClient(infos, allocator, driver.asDriver());
    var svc = Service.init(allocator, root.mixed_time_doc);

    // 1. insertMany mixed batch: row 1 has explicit timestamps, row 2 has null.
    const explicit_created: i64 = 1_700_000_000;
    const explicit_updated: i64 = 1_700_000_100;
    const before_insert = walltime.nowSecs();
    const mixed_ids = try svc.insertMany(&.{
        .{ .id = 0, .tenant_id = 1, .title = "explicit", .created_at = explicit_created, .updated_at = explicit_updated },
        .{ .id = 0, .tenant_id = 1, .title = "auto", .created_at = null, .updated_at = null },
    }, 1);
    defer mixed_ids.deinit();
    const after_insert = walltime.nowSecs();

    var r1 = (try svc.getOwned(allocator, 1, mixed_ids.items[0])).?;
    defer root.mixed_time_doc.deinitRowWith(allocator, &r1);
    try std.testing.expectEqual(@as(?i64, explicit_created), r1.created_at);
    try std.testing.expectEqual(@as(?i64, explicit_updated), r1.updated_at);

    var r2 = (try svc.getOwned(allocator, 1, mixed_ids.items[1])).?;
    defer root.mixed_time_doc.deinitRowWith(allocator, &r2);
    try std.testing.expect(r2.created_at != null);
    try std.testing.expect(r2.updated_at != null);
    try std.testing.expect(r2.created_at.? >= before_insert and r2.created_at.? <= after_insert);
    try std.testing.expect(r2.updated_at.? >= before_insert and r2.updated_at.? <= after_insert);

    // 2. insertMany all-null batch still delegates to DB DEFAULT.
    const null_ids = try svc.insertMany(&.{
        .{ .id = 0, .tenant_id = 1, .title = "db-default-1", .created_at = null, .updated_at = null },
        .{ .id = 0, .tenant_id = 1, .title = "db-default-2", .created_at = null, .updated_at = null },
    }, 1);
    defer null_ids.deinit();
    for (null_ids.items) |nid| {
        var row = (try svc.getOwned(allocator, 1, nid)).?;
        defer root.mixed_time_doc.deinitRowWith(allocator, &row);
        try std.testing.expect(row.created_at != null);
        try std.testing.expect(row.updated_at != null);
    }

    // 3. upsertMany mixed batch on new rows (id == 0): row 1 has explicit created_at
    //    and null updated_at; row 2 has null created_at and explicit updated_at.
    const up_created: i64 = 1_700_000_200;
    const up_updated: i64 = 1_700_000_300;
    const before_upsert = walltime.nowSecs();
    const up_ids = try svc.upsertMany(&.{
        .{ .id = 0, .tenant_id = 1, .title = "up-explicit-created", .created_at = up_created, .updated_at = null },
        .{ .id = 0, .tenant_id = 1, .title = "up-explicit-updated", .created_at = null, .updated_at = up_updated },
    }, 1);
    defer up_ids.deinit();
    const after_upsert = walltime.nowSecs();

    var up1 = (try svc.getOwned(allocator, 1, up_ids.items[0])).?;
    defer root.mixed_time_doc.deinitRowWith(allocator, &up1);
    try std.testing.expectEqual(@as(?i64, up_created), up1.created_at);
    try std.testing.expect(up1.updated_at != null);
    try std.testing.expect(up1.updated_at.? >= before_upsert and up1.updated_at.? <= after_upsert);

    var up2 = (try svc.getOwned(allocator, 1, up_ids.items[1])).?;
    defer root.mixed_time_doc.deinitRowWith(allocator, &up2);
    try std.testing.expect(up2.created_at != null);
    try std.testing.expect(up2.created_at.? >= before_upsert and up2.created_at.? <= after_upsert);
    try std.testing.expectEqual(@as(?i64, up_updated), up2.updated_at);

    // 4. upsertMany all-null batch still delegates to DB DEFAULT.
    const up_null_ids = try svc.upsertMany(&.{
        .{ .id = 0, .tenant_id = 1, .title = "up-default-1", .created_at = null, .updated_at = null },
        .{ .id = 0, .tenant_id = 1, .title = "up-default-2", .created_at = null, .updated_at = null },
    }, 1);
    defer up_null_ids.deinit();
    for (up_null_ids.items) |nid| {
        var row = (try svc.getOwned(allocator, 1, nid)).?;
        defer root.mixed_time_doc.deinitRowWith(allocator, &row);
        try std.testing.expect(row.created_at != null);
        try std.testing.expect(row.updated_at != null);
    }
}
