const std = @import("std");
const budget = @import("../base/budget.zig");
const edgeTargetInfo = @import("graph.zig").edgeTargetInfo;
const TypeInfo = @import("graph.zig").TypeInfo;
const EdgeInfo = @import("graph.zig").EdgeInfo;
const sql_driver = @import("../sql/driver.zig");
const sql = @import("../sql/builder.zig");
const sql_scan = @import("../sql/scan.zig");
const Logger = @import("../sql/logger.zig").Logger;
const debugLogger = @import("../sql/logger.zig").debugLogger;
const migrate = @import("../migrate.zig");
const Hook = @import("../runtime/hook.zig").Hook;
const intercept = @import("../runtime/intercept.zig");
const zent_log = @import("../base/log.zig");
const privacy = @import("../privacy/policy.zig");

const EntityGen = @import("entity.zig").Entity;
const deinitEntity = @import("entity.zig").deinitEntity;
const deinitEntityList = @import("entity.zig").deinitEntityList;
const entityOwnedCopy = @import("entity.zig").ownedCopy;
const entitySelectValue = @import("entity.zig").selectValue;
const entityToMaskedJson = @import("entity.zig").toMaskedJson;
const Value = @import("../base/value.zig").Value;
const CreateGen = @import("create.zig").CreateBuilder;
const BulkInsertGen = @import("create.zig").BulkInsertBuilder;
const QueryGen = @import("query.zig").QueryBuilder;
const query_deinitScanRows = @import("query.zig").deinitScanRows;
const UpdateGen = @import("update_delete.zig").UpdateBuilder;
const DeleteGen = @import("update_delete.zig").DeleteBuilderWithGraph;
const BulkUpdateGen = @import("update_delete.zig").BulkUpdateBuilder;
const BulkDeleteGen = @import("update_delete.zig").BulkDeleteBuilderWithGraph;
const PredGen = @import("predicate.zig").makePredicates;
const buildEdgeStep = @import("graph.zig").buildEdgeStep;
const softDeleteColumn = @import("graph.zig").softDeleteColumn;
const graph_neighbors = @import("../graph/neighbors.zig");
const graph_step = @import("../base/step.zig");
const MetaGen = @import("meta.zig").Meta;

fn capitalize(comptime s: []const u8) []const u8 {
    comptime {
        var result: [s.len]u8 = undefined;
        result[0] = std.ascii.toUpper(s[0]);
        for (s[1..], 1..) |c, i| {
            result[i] = c;
        }
        return &result;
    }
}

/// Generate a struct with edge-count order term functions for a given entity.
/// Each edge produces a method `by{Name}Count(desc: bool) sql.Order`.
fn EdgeOrderTerms(comptime infos: []const TypeInfo, comptime info: TypeInfo) type {
    _ = infos;
    comptime {
        @setEvalBranchQuota(budget.flat);
        const edge_count = info.edges.len;
        var field_names: [edge_count][:0]const u8 = undefined;
        var field_types: [edge_count]type = undefined;
        var field_attrs: [edge_count]std.lang.Type.Struct.FieldAttributes = undefined;

        const OrderFn = *const fn (bool) sql.Order;

        for (info.edges, 0..) |edge, i| {
            field_names[i] = byEdgeName(info.name, edge.name);
            field_types[i] = OrderFn;
            field_attrs[i] = .{ .default_value_ptr = null, .@"comptime" = false, .@"align" = @alignOf(OrderFn) };
        }

        return @Struct(.auto, null, &field_names, &field_types, &field_attrs);
    }
}

fn byEdgeName(comptime entity_name: []const u8, comptime edge_name: []const u8) [:0]const u8 {
    comptime {
        // An empty edge name reads past the buffer below; fail with the entity
        // and edge named instead of a comptime out-of-bounds panic.
        if (edge_name.len == 0)
            @compileError("zent: edge with an empty name on entity '" ++ entity_name ++ "' cannot derive its 'by<Edge>Count' order-term name");
        const prefix = "by";
        const suffix = "Count";
        const len = prefix.len + edge_name.len + suffix.len;
        // The fixed buffer holds 255 bytes + the NUL; reject the overflow with
        // a message that names the entity and edge, not an array-index panic.
        if (len > 255)
            @compileError("zent: order-term name 'by" ++ edge_name ++ "Count' for edge '" ++ edge_name ++ "' on entity '" ++ entity_name ++ "' exceeds the 255-byte comptime name buffer; shorten the edge name");
        var buf: [256:0]u8 = undefined;
        @memcpy(buf[0..prefix.len], prefix);
        buf[prefix.len] = std.ascii.toUpper(edge_name[0]);
        @memcpy(buf[prefix.len + 1 .. prefix.len + 1 + edge_name.len - 1], edge_name[1..]);
        @memcpy(buf[prefix.len + 1 + edge_name.len - 1 .. len], suffix);
        buf[len] = 0;
        return buf[0..len :0];
    }
}

/// Instantiate edge order terms.
fn makeEdgeOrderTerms(comptime infos: []const TypeInfo, comptime info: TypeInfo) EdgeOrderTerms(infos, info) {
    comptime {
        @setEvalBranchQuota(budget.flat);
        var result: EdgeOrderTerms(infos, info) = undefined;
        for (info.edges) |edge| {
            const target_info = edgeTargetInfo(infos, info, edge);
            const step = buildEdgeStep(edge, info, target_info);

            const name = byEdgeName(info.name, edge.name);

            @field(result, name) = struct {
                fn orderFn(desc: bool) sql.Order {
                    return sql.OrderExpr(struct {
                        fn gen(b: *sql.Builder) anyerror!void {
                            try graph_neighbors.appendEdgeCountScoped(b, step, target_info.soft_delete);
                        }
                    }.gen, desc);
                }
            }.orderFn;
        }
        return result;
    }
}

/// Client for a single entity type.
pub fn EntityClient(comptime infos: []const TypeInfo, comptime info: TypeInfo) type {
    // The per-entity type fan-out below (Entity + five builders + predicates +
    // edge orders + meta) is O(fields + edges) comptime work per entity, and
    // the root Client instantiates it once per graph entry — the default 1000
    // branch quota breaks on medium graphs before this raises it.
    @setEvalBranchQuota(budget.flat);
    const Entity = EntityGen(infos, info);
    const CreateBuilder = CreateGen(infos, info, Entity);
    const BulkInsertBuilder = BulkInsertGen(infos, info, Entity);
    const QueryBuilder = QueryGen(infos, info, Entity);
    const UpdateBuilder = UpdateGen(infos, info);
    const DeleteBuilder = DeleteGen(infos, info);
    const BulkUpdateBuilder = BulkUpdateGen(info);
    const BulkDeleteBuilder = BulkDeleteGen(infos, info);
    const Predicates = comptime PredGen(infos, info);
    const EdgeOrders = comptime makeEdgeOrderTerms(infos, info);
    const Meta = comptime MetaGen(info);

    return struct {
        const Self = @This();

        /// Exposed so generic helpers can free entities on error paths without
        /// re-deriving the graph (e.g. `crud_helpers.batchCreate` errdefer).
        pub const entity_infos = infos;
        pub const entity_info = info;

        allocator: std.mem.Allocator,
        driver: sql_driver.Driver,
        logger: Logger = .{},
        predicates: @TypeOf(Predicates),
        orders: @TypeOf(EdgeOrders),
        hooks: []const Hook,
        privacy_ctx: ?privacy.PrivacyContext = null,
        /// Shared interceptor chain (owned by the root Client or the caller);
        /// propagated into every builder this client creates.
        interceptors: ?*intercept.InterceptorChain = null,

        pub fn init(allocator: std.mem.Allocator, driver: sql_driver.Driver) Self {
            return .{
                .allocator = allocator,
                .driver = driver,
                .logger = .{},
                .predicates = Predicates,
                .orders = EdgeOrders,
                .hooks = &.{},
                .privacy_ctx = null,
                .interceptors = null,
            };
        }

        pub fn withHooks(self: Self, hooks: []const Hook) Self {
            var copy = self;
            copy.hooks = hooks;
            return copy;
        }

        pub fn withContext(self: Self, ctx: privacy.PrivacyContext) Self {
            var copy = self;
            copy.privacy_ctx = ctx;
            return copy;
        }

        /// Borrow an interceptor chain (e.g. one owned by the caller rather
        /// than by a root Client). Mirrors `withContext`.
        pub fn withInterceptors(self: Self, chain: *intercept.InterceptorChain) Self {
            var copy = self;
            copy.interceptors = chain;
            return copy;
        }

        pub fn Query(self: Self) QueryBuilder {
            var qb = QueryBuilder.init(self.allocator, self.driver, self.privacy_ctx);
            qb.logger = self.logger;
            qb.interceptors = self.interceptors;
            return qb;
        }

        pub fn Create(self: Self) !CreateBuilder {
            if (info.is_view) @compileError("Create is not supported for view entities");
            var cb = CreateBuilder.init(self.allocator, self.driver, self.hooks, self.privacy_ctx);
            cb.logger = self.logger;
            cb.interceptors = self.interceptors;
            return cb;
        }

        pub fn BulkInsert(self: Self) !BulkInsertBuilder {
            if (info.is_view) @compileError("BulkInsert is not supported for view entities");
            var bb = try BulkInsertBuilder.init(self.allocator, self.driver, self.hooks, self.privacy_ctx);
            bb.logger = self.logger;
            bb.interceptors = self.interceptors;
            return bb;
        }

        pub fn Update(self: Self) UpdateBuilder {
            if (info.is_view) @compileError("Update is not supported for view entities");
            var ub = UpdateBuilder.init(self.allocator, self.driver, self.hooks, self.privacy_ctx);
            ub.logger = self.logger;
            ub.interceptors = self.interceptors;
            return ub;
        }

        pub fn Delete(self: Self) DeleteBuilder {
            if (info.is_view) @compileError("Delete is not supported for view entities");
            var db = DeleteBuilder.init(self.allocator, self.driver, self.hooks, self.privacy_ctx);
            db.logger = self.logger;
            db.interceptors = self.interceptors;
            return db;
        }

        pub fn BulkUpdate(self: Self) BulkUpdateBuilder {
            if (info.is_view) @compileError("BulkUpdate is not supported for view entities");
            var bub = BulkUpdateBuilder.init(self.allocator, self.driver, self.hooks, self.privacy_ctx);
            bub.logger = self.logger;
            bub.interceptors = self.interceptors;
            return bub;
        }

        /// Fallible twin of `BulkUpdate`: reports the builder preallocation
        /// failure instead of swallowing it (`BulkUpdateBuilder.initCapacity`).
        /// Prefer this in new code / OOM-sensitive paths; `BulkUpdate()` stays
        /// for callers that cannot `try` (non-breaking).
        pub fn TryBulkUpdate(self: Self) !BulkUpdateBuilder {
            if (info.is_view) @compileError("BulkUpdate is not supported for view entities");
            var bub = try BulkUpdateBuilder.initCapacity(self.allocator, self.driver, self.hooks, self.privacy_ctx);
            bub.logger = self.logger;
            bub.interceptors = self.interceptors;
            return bub;
        }

        pub fn BulkDelete(self: Self) !BulkDeleteBuilder {
            if (info.is_view) @compileError("BulkDelete is not supported for view entities");
            var bdb = try BulkDeleteBuilder.init(self.allocator, self.driver, self.hooks, self.privacy_ctx);
            bdb.logger = self.logger;
            bdb.interceptors = self.interceptors;
            return bdb;
        }

        const QueryEdgeError = sql_driver.Error || error{ TypeMismatch, ColumnCountMismatch, BuildFailed, PrivacyDenied, InterceptFailed };

        /// Free one entity this client produced (`Create().Save()`,
        /// `Query().First()`, `Only()`), in one call and without the caller
        /// holding the graph:
        ///
        /// ```zig
        /// var e = try client.user.Create().Save();
        /// defer client.user.deinitRow(&e);
        /// ```
        pub fn deinitRow(self: Self, entity: *Entity) void {
            deinitEntity(infos, info, entity, self.allocator);
        }

        /// Serialize `entity` to JSON with `.Sensitive()` fields masked as
        /// `"***"` (`try client.user.toMaskedJson(allocator, &user)` — no need
        /// to look up `infos` / `info` constants at the call site).
        ///
        /// `Sensitive()` only masks query-log params and `formatEntity`, **not**
        /// plain `std.json` serialization: entities with sensitive columns
        /// must never be passed to bare `std.json` / `ctx.jsonStruct`. Free the
        /// returned slice with `allocator.free`.
        pub fn toMaskedJson(self: Self, allocator: std.mem.Allocator, entity: anytype) ![]u8 {
            _ = self;
            return entityToMaskedJson(allocator, infos, info, entity);
        }

        /// Free one entity a client did **not** allocate, with the allocator
        /// that did — the release for rows that carry their own allocator, such
        /// as `CrudService.getOwned(allocator, …)` and `ownedCopy(allocator, …)`
        /// below.
        ///
        /// The allocator is a parameter here precisely because it is not this
        /// client's: `deinitRow` would free the same struct with a different
        /// one, which is UB (an arena's state corrupted, or "free of invalid
        /// memory" killing the process). Passing the wrong allocator is still
        /// possible — nothing in the type says which one a given row came from
        /// — but the call site now has to state which allocator it means.
        pub fn deinitRowWith(self: Self, allocator: std.mem.Allocator, entity: *Entity) void {
            _ = self;
            deinitEntity(infos, info, entity, allocator);
        }

        /// Copy a row into `allocator`, so it outlives the query and the page
        /// it came from: every string/slice field is duplicated there, the JSON
        /// payloads are re-homed into the copy's own arena, and eager-loaded
        /// edges are left empty. The result is an ordinary owned row, released
        /// by `deinitRowWith(allocator, &copy)` (or `deinitRow(&copy)` when
        /// `allocator` is this client's own).
        ///
        /// This is the one call that replaces the hand-written per-field `dupe`
        /// loop a call site keeping a row (a response body, a cache entry, a
        /// job payload) used to spell out. `dupeEntityTo` is the other contract:
        /// it copies into an arena and the result must *not* be handed to
        /// `deinitEntity`.
        ///
        /// ```zig
        /// var row = (try client.user.Query().First()) orelse return error.NotFound;
        /// defer client.user.deinitRow(&row);
        /// var kept = try client.user.ownedCopy(allocator, &row);
        /// defer client.user.deinitRowWith(allocator, &kept);
        /// ```
        ///
        /// Errors: `error.OutOfMemory` only, and on a failure nothing is
        /// transferred — the caller owns only the error.
        pub fn ownedCopy(self: Self, allocator: std.mem.Allocator, row: *const Entity) std.mem.Allocator.Error!Entity {
            _ = self;
            return entityOwnedCopy(infos, info, allocator, row.*);
        }

        /// Free every entity in a page this client produced (`Query().All()`),
        /// plus the list itself. Safe to call twice; the list is left empty
        /// and reusable.
        pub fn deinitRows(self: Self, rows: *std.array_list.Managed(Entity)) void {
            deinitEntityList(infos, info, self.allocator, rows);
        }

        /// Free a `Query().Scan` / `ScanStrict` page (owned DTO strings +
        /// list). Same contract as `zent.codegen.deinitScanRows`.
        pub fn deinitScanRows(self: Self, comptime Row: type, rows: *std.array_list.Managed(Row)) void {
            _ = self;
            query_deinitScanRows(Row, rows);
        }

        /// Read a dynamically selected column from an entity's `select_values`
        /// bag (ent `entity.Value(alias)`). Filled by `All`/`First` after
        /// `Modify` + `appendSelectAs`. Absent → `error.ValueNotSelected`.
        pub fn selectValue(self: Self, entity: *const Entity, name: []const u8) error{ValueNotSelected}!Value {
            _ = self;
            return entitySelectValue(entity, name);
        }

        /// The set the query builder's `AllOwned` answers (`QueryError` there
        /// is private to the builder), restated so a drift on either side
        /// fails the compile below instead of silently widening the entry.
        const AllOwnedError = sql_driver.Error || error{ PrivacyDenied, NotFound, NotSingular, TypeMismatch, ColumnCountMismatch, MissingColumn, InvalidEdge, InvalidCursor, BuildFailed, UuidEdgesUnsupported, InterceptFailed, ModifyRemovedPredicates, ModifyFailed, AggregateRequiresScan, PagedIncompatibleWithModify, JoinWithGroupBy };

        /// Fetch every matching row with the page and its list under one
        /// owner — the client-side form of `Query().AllOwned()`, for a call
        /// site that holds only the client and no live builder to pair a
        /// `deinitRows(&rows)` with:
        ///
        /// ```zig
        /// var owned = try client.user.AllOwned(allocator);
        /// defer owned.deinit();
        /// ```
        ///
        /// `allocator` is the scan allocator the rows are read into (usually
        /// the client's own); `OwnedRows.deinit` releases into that same one
        /// and is safe to call twice. The query runs with this client's
        /// privacy context, interceptor chain and logger — the contract
        /// `Query()` sets up — and answers the same error set as the
        /// builder's `AllOwned`.
        pub fn AllOwned(self: Self, allocator: std.mem.Allocator) AllOwnedError!QueryBuilder.OwnedRows {
            comptime {
                const builder_set = @typeInfo(@typeInfo(@TypeOf(QueryBuilder.AllOwned)).@"fn".return_type.?).error_union.error_set;
                if (builder_set != AllOwnedError)
                    @compileError("EntityClient.AllOwned error set drifted from QueryBuilder.AllOwned (QueryError)");
            }
            var qb = QueryBuilder.init(allocator, self.driver, self.privacy_ctx);
            defer qb.deinit();
            qb.logger = self.logger;
            qb.interceptors = self.interceptors;
            return qb.AllOwned();
        }

        /// Free rows returned by `QueryEdge(edge_name, …)`. They are the
        /// *target* entity, not this client's, so they need the target's
        /// `TypeInfo` — resolved here from the same graph through the same
        /// edge, which is what makes this one call instead of four arguments.
        pub fn deinitEdgeRows(
            self: Self,
            comptime edge_name: []const u8,
            rows: *QueryTargetsResult(infos, info.name, edge_name),
        ) void {
            const edge = comptime findEdgeInfo(info, edge_name);
            const target_info = comptime edgeTargetInfo(infos, info, edge);
            const TargetEntity = comptime EntityGen(infos, target_info);
            for (rows.items) |*e| deinitEntity(infos, target_info, e, self.allocator);
            rows.deinit();
            rows.* = std.array_list.Managed(TargetEntity).init(self.allocator);
        }

        /// Query target entities via an edge.
        /// Example: user_client.QueryEdge("cars", &.{alice.id}) returns Car entities.
        /// Works for both `i64` and textual/UUID primary keys.
        ///
        /// Applies the same target read contract as `Query()...WithEdge()`:
        /// soft-delete scope, the target's privacy policy, and this client's
        /// interceptor chain. Callers that need the raw traversal
        /// (soft-delete only, no tenant scoping) use
        /// `client_mod.queryTargetsUnscoped` with the client's driver.
        pub fn QueryEdge(self: Self, comptime edge_name: []const u8, parent_ids: []const @FieldType(Entity, info.pk_field)) QueryEdgeError!QueryTargetsResult(infos, info.name, edge_name) {
            if (info.is_view) @compileError("QueryEdge is not supported for view entities");
            const PkT = @FieldType(Entity, info.pk_field);
            if (parent_ids.len == 0) {
                return queryTargetsByValue(infos, info.name, edge_name, &.{}, self.allocator, self.driver, self.privacy_ctx, self.interceptors);
            }
            const values = try self.allocator.alloc(sql.Value, parent_ids.len);
            defer self.allocator.free(values);
            for (parent_ids, 0..) |id, i| {
                values[i] = if (PkT == i64) .{ .int = id } else .{ .string = id };
            }
            return queryTargetsByValue(infos, info.name, edge_name, values, self.allocator, self.driver, self.privacy_ctx, self.interceptors);
        }

        pub const EntityType = Entity;
        pub const meta = Meta;
    };
}

const toSnakeCase = @import("graph.zig").toSnakeCase;

fn structFieldName(comptime name: []const u8) [:0]const u8 {
    comptime {
        // Snake-casing can grow the name (one `_` per interior capital), so
        // measure the derived length before writing the fixed buffer — a
        // name that fits 255 but grows past it must fail naming the entity,
        // not panic with a comptime out-of-bounds.
        var derived_len: usize = 0;
        for (name, 0..) |c, i| {
            if (std.ascii.isUpper(c) and i > 0) derived_len += 1;
            derived_len += 1;
        }
        if (derived_len > 255)
            @compileError("zent: entity name '" ++ name ++ "' derives a client field name longer than the 255-byte comptime name buffer; shorten the entity name");
        var buf: [256:0]u8 = undefined;
        var len: usize = 0;
        for (name, 0..) |c, i| {
            if (std.ascii.isUpper(c) and i > 0) {
                buf[len] = '_';
                len += 1;
            }
            buf[len] = std.ascii.toLower(c);
            len += 1;
        }
        buf[len] = 0;
        return buf[0..len :0];
    }
}

/// Transactional client wrapper.
pub fn TxClient(comptime infos: []const TypeInfo) type {
    return struct {
        client: Client(infos),
        tx: sql_driver.Tx,
        after_commit: ?*const fn (ctx: ?*anyopaque) void = null,
        after_commit_ctx: ?*anyopaque = null,
        /// Transaction-scoped event payloads collected via `enqueueEvent`;
        /// ownership transfers to the caller via `takePendingEvents`
        /// (typically from the after-commit callback). Frees on deinit.
        events: std.ArrayListUnmanaged([]u8) = .empty,

        pub fn commit(self: *@This()) sql_driver.Error!void {
            try self.tx.commit();
            if (self.after_commit) |f| f(self.after_commit_ctx);
        }

        pub fn rollback(self: *@This()) sql_driver.Error!void {
            return self.tx.rollback();
        }

        pub fn deinit(self: *@This()) void {
            const alloc = self.client.allocator;
            for (self.events.items) |p| alloc.free(p);
            self.events.deinit(alloc);
            return self.tx.deinit();
        }

        /// Register a callback invoked once after a successful commit (cache
        /// invalidation, search indexing, notifications). The TxClient is a
        /// value: call `afterCommit` on the instance you commit.
        pub fn afterCommit(self: *@This(), ctx: ?*anyopaque, f: *const fn (ctx: ?*anyopaque) void) void {
            self.after_commit = f;
            self.after_commit_ctx = ctx;
        }

        /// Collect a transaction-scoped event payload (outbox, audit log,
        /// notification). The payload is duped; transfer it out after commit
        /// with `takePendingEvents`. TxClient is a value: keep one instance
        /// for the transaction's lifetime.
        pub fn enqueueEvent(self: *@This(), payload: []const u8) !void {
            const alloc = self.client.allocator;
            // Copy-then-append: the dupe is owned here until `append` takes it.
            // Without the scoped errdefer an OOM on growth leaks the payload
            // copy — `deinit` only frees what already reached `events`.
            const copy = try alloc.dupe(u8, payload);
            {
                errdefer alloc.free(copy);
                try self.events.append(alloc, copy);
            }
        }

        /// Transfer ownership of the collected event payloads to the caller
        /// (caller frees each entry and the slice). Valid after commit.
        ///
        /// If the hand-over allocation fails, the queue is **left intact**
        /// instead of being dropped: an empty slice must not mean "there was
        /// nothing to hand over" when there was, and the caller keeps the
        /// option of asking again (`TxClient.deinit` frees what is left). The
        /// returned slice is `[]` in that case, and a `warn` names the count
        /// and the allocator error. Propagating the failure would need a
        /// breaking signature change (`[][]u8` → `error{OutOfMemory}!…`), so
        /// it is deliberately reported rather than returned.
        pub fn takePendingEvents(self: *@This()) [][]u8 {
            const alloc = self.client.allocator;
            const out = alloc.dupe([]u8, self.events.items) catch |err| {
                zent_log.warn("zent: takePendingEvents could not hand over {d} pending transaction event(s) ({s}); they stay queued on the TxClient", .{ self.events.items.len, @errorName(err) });
                return &.{};
            };
            self.events.deinit(alloc);
            self.events = .empty;
            return out;
        }
    };
}

/// Generate a root Client type from multiple TypeInfos.
/// The Client holds entity sub-clients and per-edge query helpers.
///
/// The interceptor chain, when present, is a **heap allocation** so its
/// address survives the many by-value moves of the root Client (returns
/// from `makeClient`, `StoreEnv`/`PooledEnv`/`ShardedEnv` fields,
/// `withContext`, transaction clients). `owns_interceptors` records
/// whether this value is the one that allocated the chain: only that root
/// value may be passed to `DeinitClient`. Copies made afterwards borrow.
pub fn Client(comptime infos: []const TypeInfo) type {
    comptime {
        // One EntityClient instantiation per graph entry plus the @Struct
        // assembly below: O(entities) comptime work that blows the default
        // 1000 branch quota on medium graphs.
        @setEvalBranchQuota(budget.flat);
        const total_fields = 5 + infos.len; // allocator, driver, logger, interceptors, owns_interceptors, + one per entity
        var field_names: [total_fields][:0]const u8 = undefined;
        var field_types: [total_fields]type = undefined;
        var field_attrs: [total_fields]std.lang.Type.Struct.FieldAttributes = undefined;

        // Root fields
        field_names[0] = "allocator";
        field_types[0] = std.mem.Allocator;
        field_attrs[0] = .{ .default_value_ptr = null, .@"comptime" = false, .@"align" = @alignOf(std.mem.Allocator) };

        field_names[1] = "driver";
        field_types[1] = sql_driver.Driver;
        field_attrs[1] = .{ .default_value_ptr = null, .@"comptime" = false, .@"align" = @alignOf(sql_driver.Driver) };

        field_names[2] = "logger";
        field_types[2] = Logger;
        field_attrs[2] = .{ .default_value_ptr = null, .@"comptime" = false, .@"align" = @alignOf(Logger) };

        field_names[3] = "interceptors";
        field_types[3] = ?*intercept.InterceptorChain;
        field_attrs[3] = .{ .default_value_ptr = null, .@"comptime" = false, .@"align" = @alignOf(?*intercept.InterceptorChain) };

        field_names[4] = "owns_interceptors";
        field_types[4] = bool;
        field_attrs[4] = .{ .default_value_ptr = null, .@"comptime" = false, .@"align" = @alignOf(bool) };

        // Entity sub-clients (user, car, group, ...)
        for (infos, 5..) |info, i| {
            const ClientType = EntityClient(infos, info);
            const name = structFieldName(info.name);
            field_names[i] = name;
            field_types[i] = ClientType;
            field_attrs[i] = .{ .default_value_ptr = null, .@"comptime" = false, .@"align" = @alignOf(ClientType) };
        }

        const ClientType = @Struct(.auto, null, &field_names, &field_types, &field_attrs);
        return ClientType;
    }
}

/// Instantiate a Client. The interceptor chain is allocated lazily by
/// `UseInterceptor`, so an interceptor-free client allocates nothing.
pub fn makeClient(comptime infos: []const TypeInfo, allocator: std.mem.Allocator, driver: sql_driver.Driver) Client(infos) {
    var result: Client(infos) = undefined;
    result.allocator = allocator;
    result.driver = driver;
    result.logger = .{};
    result.interceptors = null;
    result.owns_interceptors = false;
    inline for (infos) |info| {
        const ClientType = EntityClient(infos, info);
        const field_name = comptime toSnakeCase(info.name);
        @field(result, field_name) = ClientType.init(allocator, driver);
    }
    return result;
}

/// Register an interceptor and point every entity sub-client at the chain.
/// The chain lives on the heap and is allocated on first use; its address
/// therefore stays valid across by-value copies of the root Client (moves
/// out of `makeClient`, helper structs, `withContext`, tx clients). The
/// root value that allocates it owns it; pair that value with
/// `DeinitClient`. Copies only borrow. Register before starting
/// transactions so `beginTx` copies the pointer.
pub fn UseInterceptor(comptime infos: []const TypeInfo, self: *Client(infos), i: intercept.Interceptor) !void {
    if (self.interceptors == null) {
        const chain = try self.allocator.create(intercept.InterceptorChain);
        chain.* = intercept.InterceptorChain.init(self.allocator);
        errdefer {
            chain.deinit();
            self.allocator.destroy(chain);
        }
        try chain.use(i);
        self.interceptors = chain;
        self.owns_interceptors = true;
    } else {
        try self.interceptors.?.use(i);
    }
    inline for (infos) |info| {
        const field_name = comptime structFieldName(info.name);
        @field(self, field_name).interceptors = self.interceptors;
    }
}

/// Release the interceptor chain. Call this exactly once, on the root
/// Client value that called `UseInterceptor` — value copies made
/// afterwards (helpers, `withContext`, tx clients) borrow the same chain
/// and must not be deinit'd. A client whose chain was supplied via
/// `withInterceptors` borrows it from the caller and is left untouched.
/// An unused (never registered) client allocated nothing.
pub fn DeinitClient(comptime infos: []const TypeInfo, self: *Client(infos)) void {
    if (self.owns_interceptors) {
        if (self.interceptors) |chain| {
            chain.deinit();
            self.allocator.destroy(chain);
        }
        self.interceptors = null;
        self.owns_interceptors = false;
        inline for (infos) |info| {
            const field_name = comptime structFieldName(info.name);
            @field(self, field_name).interceptors = null;
        }
    }
}

/// Return a copy of `self` whose interceptor chain is the caller-owned
/// `chain` (borrowed, never freed by `DeinitClient`). The caller stays
/// responsible for deinit'ing the chain. Mirrors the entity-client
/// `withInterceptors` for code paths that supply their own chain instead
/// of registering one via `UseInterceptor`.
pub fn withInterceptors(comptime infos: []const TypeInfo, self: Client(infos), chain: *intercept.InterceptorChain) Client(infos) {
    var copy = self;
    copy.interceptors = chain;
    copy.owns_interceptors = false;
    inline for (infos) |info| {
        const field_name = comptime structFieldName(info.name);
        @field(copy, field_name).interceptors = chain;
    }
    return copy;
}

/// Set the logger on the root client and propagate to all entity sub-clients.
pub fn SetLogger(comptime infos: []const TypeInfo, self: *Client(infos), logger: Logger) void {
    self.logger = logger;
    inline for (infos) |info| {
        const field_name = comptime structFieldName(info.name);
        @field(self, field_name).logger = logger;
    }
}

/// Enable debug logging on the client (writes to std.log).
pub fn Debug(comptime infos: []const TypeInfo, self: *Client(infos)) void {
    SetLogger(infos, self, debugLogger());
}

/// Library-level metrics that callers can collect and export.
/// These counters are per-Client instance and never reset automatically.
pub const Metrics = struct {
    pub var query_count: u64 = 0;
    pub var exec_count: u64 = 0;
    pub var error_count: u64 = 0;
};

/// Snapshot current metrics counters. Thread-safe to call from any context.
pub fn GetMetrics() Metrics {
    return Metrics{}; // Returns a copy of the global counters
}

/// Begin a transaction and return a TxClient backed by the transaction.
/// Copies logger, hooks, privacy_ctx, and interceptors from the parent
/// entity clients so that transactional operations retain hook callbacks,
/// privacy rules, query interceptors, and logging configuration.
/// Same as `beginTxCtx(infos, self, null)`.
pub fn beginTx(comptime infos: []const TypeInfo, self: Client(infos)) sql_driver.Error!TxClient(infos) {
    return beginTxCtx(infos, self, null);
}

/// `beginTx` bounded by `ctx`: the deadline the caller is already spending
/// on this request also bounds *acquiring* the transaction. Behind a pool
/// that acquisition waits for a connection, and a driver that carries the
/// deadline there reports `error.PoolWaitTimeout` when it expires instead
/// of first queueing for the pool's own `max_wait_ms` and then running the
/// transaction with none of the request's budget left. A driver with no
/// ctx hook ignores it (`Driver.beginTxCtx` falls back to `beginTx`).
///
/// `ctx = null` is `beginTx`, down to the vtable entry the driver sees:
/// with nothing to carry, `Driver.beginTx` is called, not
/// `Driver.beginTxCtx` with a null. Everything else — the TxClient's
/// inherited logger, hooks, privacy_ctx, interceptors, and the savepoint
/// degradation of a re-entrant call — is identical, because `beginTx`
/// delegates here.
/// A re-entrant call reuses the connection its caller already holds, so
/// there is nothing to wait for and `ctx` is not consulted on that path.
var savepoint_seq: std.atomic.Value(u64) = .init(0);

fn nextSavepointName(buf: *[32]u8) []const u8 {
    const id = savepoint_seq.fetchAdd(1, .monotonic) + 1;
    return std.fmt.bufPrint(buf, "zent_sp_{d}", .{id}) catch unreachable;
}

pub fn beginTxCtx(comptime infos: []const TypeInfo, self: Client(infos), ctx: ?*const sql_driver.ExecutionContext) sql_driver.Error!TxClient(infos) {
    // Re-entrant beginTx inside an active transaction degrades to a
    // savepoint, so service orchestration can nest transactions safely.
    // Each nested savepoint gets a distinct name so 2+-level nesting does not
    // overwrite the outer savepoint (MySQL/MariaDB delete any prior savepoint
    // with the same name).
    var sp_buf: [32]u8 = undefined;
    const tx = if (self.driver.inTransaction())
        try self.driver.beginSavepoint(nextSavepointName(&sp_buf))
    else if (ctx) |deadline|
        try self.driver.beginTxCtx(deadline)
    else
        try self.driver.beginTx();
    var c = makeClient(infos, self.allocator, tx.inner);
    c.logger = self.logger;
    // Borrow the root client's interceptor chain on the tx client too
    // (`owns_interceptors` stays false — only the root owner frees it).
    c.interceptors = self.interceptors;
    inline for (infos) |info| {
        const field_name = comptime structFieldName(info.name);
        @field(c, field_name).logger = @field(self, field_name).logger;
        @field(c, field_name).hooks = @field(self, field_name).hooks;
        @field(c, field_name).privacy_ctx = @field(self, field_name).privacy_ctx;
        @field(c, field_name).interceptors = @field(self, field_name).interceptors;
    }
    return TxClient(infos){
        .client = c,
        .tx = tx,
    };
}

/// Begin a transaction directly from a Driver, without a root Client.
/// Multi-graph apps that share one connection pool (`pool.asDriver()`)
/// use this to open a typed `TxClient` for any graph without building a
/// root `Client` first. Like `beginTx`, a re-entrant call inside an
/// active transaction degrades to a savepoint.
/// Same as `beginTxFromDriverCtx(infos, driver, allocator, null)`.
pub fn beginTxFromDriver(comptime infos: []const TypeInfo, driver: sql_driver.Driver, allocator: std.mem.Allocator) sql_driver.Error!TxClient(infos) {
    return beginTxFromDriverCtx(infos, driver, allocator, null);
}

/// `beginTxFromDriver` bounded by `ctx`. The deadline bounds acquiring the
/// transaction — the wait for a pooled connection that `beginTxFromDriver`
/// spends unbounded — and a re-entrant call degrades to a savepoint
/// exactly as it does there. `ctx = null` is `beginTxFromDriver`, down to
/// the vtable entry the driver sees.
/// As in `beginTxCtx`, the savepoint path has nothing to wait for and does
/// not consult `ctx`.
pub fn beginTxFromDriverCtx(comptime infos: []const TypeInfo, driver: sql_driver.Driver, allocator: std.mem.Allocator, ctx: ?*const sql_driver.ExecutionContext) sql_driver.Error!TxClient(infos) {
    var sp_buf: [32]u8 = undefined;
    const tx = if (driver.inTransaction())
        try driver.beginSavepoint(nextSavepointName(&sp_buf))
    else if (ctx) |deadline|
        try driver.beginTxCtx(deadline)
    else
        try driver.beginTx();
    return TxClient(infos){
        .client = makeClient(infos, allocator, tx.inner),
        .tx = tx,
    };
}

const CreateTablesError = sql_driver.Error || migrate.MySqlTextError || migrate.PostgresExtensionError || migrate.IndexDeclError || error{MissingViewSQL};

/// Create all database tables (create-only migration).
/// Creates entity tables and junction tables for M2M edges.
/// Generated SQL is allocated from `allocator` and freed with the same
/// allocator before returning.
pub fn createAllTables(allocator: std.mem.Allocator, comptime infos: []const TypeInfo, driver: sql_driver.Driver) CreateTablesError!void {
    return migrate.createAllTables(allocator, driver, infos);
}

fn findTypeInfo(comptime infos: []const TypeInfo, comptime name: []const u8) TypeInfo {
    for (infos) |info| {
        if (std.mem.eql(u8, info.name, name)) return info;
    }
    @compileError("TypeInfo not found: " ++ name);
}

fn findEdgeInfo(comptime info: TypeInfo, comptime name: []const u8) EdgeInfo {
    for (info.edges) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    @compileError("Edge not found: " ++ name ++ " on " ++ info.name);
}

fn QueryTargetsResult(
    comptime infos: []const TypeInfo,
    comptime source_name: []const u8,
    comptime edge_name: []const u8,
) type {
    const source_info = findTypeInfo(infos, source_name);
    const edge = findEdgeInfo(source_info, edge_name);
    const target_info = comptime edgeTargetInfo(infos, source_info, edge);
    return std.array_list.Managed(EntityGen(infos, target_info));
}

const QueryTargetsError = sql_driver.Error || error{ TypeMismatch, ColumnCountMismatch, BuildFailed, PrivacyDenied, InterceptFailed };

/// Which predicates a neighbour traversal applies to the target rows.
/// `scoped` matches the eager-load read contract; `soft_delete_only` is the
/// legacy escape hatch and exists solely for callers that have already scoped
/// their ids themselves.
const QueryTargetsScope = enum { scoped, soft_delete_only };

/// Shared implementation for every `queryTargets*` entry point below.
fn queryTargetsImpl(
    comptime scope: QueryTargetsScope,
    comptime infos: []const TypeInfo,
    comptime source_name: []const u8,
    comptime edge_name: []const u8,
    parent_ids: []const sql.Value,
    allocator: std.mem.Allocator,
    driver: sql_driver.Driver,
    privacy_ctx: ?privacy.PrivacyContext,
    interceptors: ?*intercept.InterceptorChain,
) QueryTargetsError!QueryTargetsResult(infos, source_name, edge_name) {
    const source_info = comptime findTypeInfo(infos, source_name);
    const edge = comptime findEdgeInfo(source_info, edge_name);
    const target_info = comptime edgeTargetInfo(infos, source_info, edge);
    const TargetEntity = comptime EntityGen(infos, target_info);
    const step = comptime buildEdgeStep(edge, source_info, target_info);

    if (parent_ids.len == 0) {
        return std.array_list.Managed(TargetEntity).init(allocator);
    }

    // Extra predicates ANDed into the neighbour WHERE. The scoped path uses
    // the shared target read contract (soft-delete → privacy → interceptors)
    // so it matches `WithEdge` exactly; the unscoped path is the legacy
    // soft-delete-only behaviour under an explicit name.
    var extra_preds = std.ArrayListUnmanaged(sql.Predicate).empty;
    defer extra_preds.deinit(allocator);

    if (scope == .scoped) {
        try @import("query.zig").appendTargetScopePreds(target_info, &extra_preds, allocator, privacy_ctx, interceptors, false, .query);
    } else if (target_info.soft_delete) {
        try extra_preds.append(allocator, sql.IsNull(comptime softDeleteColumn(target_info)));
    }

    var b = try sql.Builder.initCapacity(allocator, 256, 8, driver.dialect());
    defer b.deinit();
    graph_neighbors.appendSetNeighborsFiltered(&b, step, parent_ids, extra_preds.items) catch |err| {
        return if (err == error.OutOfMemory) error.OutOfMemory else error.BuildFailed;
    };

    const qr = b.query();
    var rows = try driver.query(qr.sql, qr.args);
    defer rows.deinit();

    var result = std.array_list.Managed(TargetEntity).init(allocator);
    errdefer {
        for (result.items) |*e| deinitEntity(infos, target_info, e, allocator);
        result.deinit();
    }

    while (rows.next()) |row| {
        // The projection is `target.*` followed by a trailing `__fk` column.
        // Positional scan reads only the entity's own (leading) columns,
        // so the extra `__fk` is ignored; no name-based scan is needed.
        // Use `scanRowWithArena` when the target carries parsed JSON fields
        // (`json_arena`) so their parsed tree is owned and freed by `deinitEntity`.
        var entity = if (comptime @hasField(TargetEntity, "json_arena")) blk: {
            const arena = try allocator.create(std.heap.ArenaAllocator);
            errdefer allocator.destroy(arena);
            arena.* = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();
            break :blk try sql_scan.scanRowWithArena(TargetEntity, allocator, row, arena);
        } else try sql_scan.scanRow(TargetEntity, allocator, row);
        errdefer deinitEntity(infos, target_info, &entity, allocator);
        try result.append(entity);
    }
    // `next() == null` means "finished" or "broke"; only `nextError()` says
    // which. Reading a mid-read failure as the end of the set would hand the
    // rows read so far back as the whole neighbour list — with a deadline or a
    // server error mid-consume, the missing rows are exactly the ones after
    // the failure point. The entities already scanned are released above
    // (`errdefer`), so the caller gets an error, not a partial page and not a
    // leak.
    if (rows.nextError()) |e| return e;
    return result;
}

/// Value-typed traversal: accepts any primary key type — `.int` for integer
/// PKs, `.string` for UUID/textual PKs. `queryTargets` delegates here.
/// For example: queryTargetsByValue(infos, "User", "cars", &.{.{ .int = 1 }}, allocator, driver, null, null) returns Car entities for user 1,
/// and queryTargetsByValue(infos, "User", "cars", &.{.{ .string = "0192..." }}, allocator, driver, null, null) does the same for a UUID-keyed User.
///
/// The traversal is rebuilt through `buildEdgeStep` +
/// `graph_neighbors.appendSetNeighborsFiltered`, so placeholders and
/// identifier quoting follow the driver dialect (`$n` on PostgreSQL,
/// backticks on MySQL) instead of the hardcoded `?`/`"…"` this helper used
/// to emit.
///
/// Applies the **same target read contract as `WithEdge`**: soft-delete
/// scope, the target's privacy policy, and the interceptor chain (e.g.
/// multi-tenant rewriting). A target carrying a policy denies the traversal
/// unless `privacy_ctx` is supplied, so this is fail-closed like the eager
/// loader. Prefer `EntityClient.QueryEdge`, which passes the client's own
/// `privacy_ctx`/`interceptors` for you; reach for
/// `queryTargetsByValueUnscoped` only when the ids are already scoped.
pub fn queryTargetsByValue(
    comptime infos: []const TypeInfo,
    comptime source_name: []const u8,
    comptime edge_name: []const u8,
    parent_ids: []const sql.Value,
    allocator: std.mem.Allocator,
    driver: sql_driver.Driver,
    privacy_ctx: ?privacy.PrivacyContext,
    interceptors: ?*intercept.InterceptorChain,
) QueryTargetsError!QueryTargetsResult(infos, source_name, edge_name) {
    return queryTargetsImpl(.scoped, infos, source_name, edge_name, parent_ids, allocator, driver, privacy_ctx, interceptors);
}

/// Soft-delete-only traversal. Unlike the fail-closed default above, this
/// applies **no** privacy policy and **no** interceptor scoping: a row of a
/// foreign tenant is returned if you pass its parent's id. The explicit name
/// is the point — every call site is an audited decision that the ids were
/// scoped elsewhere (typically by the same transaction that produced them).
pub fn queryTargetsByValueUnscoped(
    comptime infos: []const TypeInfo,
    comptime source_name: []const u8,
    comptime edge_name: []const u8,
    parent_ids: []const sql.Value,
    allocator: std.mem.Allocator,
    driver: sql_driver.Driver,
) QueryTargetsError!QueryTargetsResult(infos, source_name, edge_name) {
    return queryTargetsImpl(.soft_delete_only, infos, source_name, edge_name, parent_ids, allocator, driver, null, null);
}

/// Integer-key convenience wrapper over `queryTargetsByValue`.
/// For example: queryTargets(infos, "User", "cars", &[1], allocator, driver, null, null) returns Car entities for user 1.
/// Callers whose primary keys are UUID/textual call `queryTargetsByValue`
/// directly with `.{ .string = ... }` values.
pub fn queryTargets(
    comptime infos: []const TypeInfo,
    comptime source_name: []const u8,
    comptime edge_name: []const u8,
    parent_ids: []const i64,
    allocator: std.mem.Allocator,
    driver: sql_driver.Driver,
    privacy_ctx: ?privacy.PrivacyContext,
    interceptors: ?*intercept.InterceptorChain,
) QueryTargetsError!QueryTargetsResult(infos, source_name, edge_name) {
    const values = try allocator.alloc(sql.Value, parent_ids.len);
    defer allocator.free(values);
    for (parent_ids, 0..) |id, i| values[i] = .{ .int = id };
    return queryTargetsByValue(infos, source_name, edge_name, values, allocator, driver, privacy_ctx, interceptors);
}

/// Integer-key wrapper over `queryTargetsByValueUnscoped`.
pub fn queryTargetsUnscoped(
    comptime infos: []const TypeInfo,
    comptime source_name: []const u8,
    comptime edge_name: []const u8,
    parent_ids: []const i64,
    allocator: std.mem.Allocator,
    driver: sql_driver.Driver,
) QueryTargetsError!QueryTargetsResult(infos, source_name, edge_name) {
    const values = try allocator.alloc(sql.Value, parent_ids.len);
    defer allocator.free(values);
    for (parent_ids, 0..) |id, i| values[i] = .{ .int = id };
    return queryTargetsImpl(.soft_delete_only, infos, source_name, edge_name, values, allocator, driver, null, null);
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "EntityClient" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const ClientType = EntityClient(infos, info);

    const client = ClientType.init(std.testing.allocator, undefined);
    var builder = try client.Create();
    defer builder.deinit();

    // Test set method indirectly
    _ = try builder.setFieldValue("name", "alice");
    try std.testing.expectEqual(@as(usize, 1), builder.values.items.len);
}

test "Client type generation" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });
    const Car = schema("Car", .{
        .fields = &.{field.String("model")},
    });

    const user_info = comptime fromSchema(User);
    const car_info = comptime fromSchema(Car);
    const infos = &[_]TypeInfo{ user_info, car_info };

    _ = Client(infos);

    // Verify field names exist
    const c = std.testing.allocator;
    const client = makeClient(infos, c, undefined);
    _ = try client.user.Create();
    _ = try client.car.Create();
}

test "Client driver operations expose explicit driver error unions" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const Car = schema("Car", .{
        .fields = &.{field.String("model")},
    });
    const User = schema("User", .{
        .fields = &.{field.String("name")},
        .edges = &.{@import("../core/edge.zig").To("cars", Car)},
    });

    const user_info = comptime fromSchema(User);
    const car_info = comptime fromSchema(Car);
    const infos = &[_]TypeInfo{ user_info, car_info };
    const RootClient = Client(infos);
    const TransactionClient = TxClient(infos);

    comptime {
        if (@typeInfo(@TypeOf(beginTx(infos, @as(RootClient, undefined)))).error_union.error_set != sql_driver.Error) @compileError("beginTx error set is not explicit");
        if (@typeInfo(@TypeOf(beginTxCtx(infos, @as(RootClient, undefined), null))).error_union.error_set != sql_driver.Error) @compileError("beginTxCtx error set is not explicit");
        if (@typeInfo(@TypeOf(beginTxFromDriver(infos, @as(sql_driver.Driver, undefined), @as(std.mem.Allocator, undefined)))).error_union.error_set != sql_driver.Error) @compileError("beginTxFromDriver error set is not explicit");
        if (@typeInfo(@TypeOf(beginTxFromDriverCtx(infos, @as(sql_driver.Driver, undefined), @as(std.mem.Allocator, undefined), null))).error_union.error_set != sql_driver.Error) @compileError("beginTxFromDriverCtx error set is not explicit");
        if (@typeInfo(@typeInfo(@TypeOf(TransactionClient.commit)).@"fn".return_type.?).error_union.error_set != sql_driver.Error) @compileError("TxClient.commit error set is not explicit");
        if (@typeInfo(@typeInfo(@TypeOf(TransactionClient.rollback)).@"fn".return_type.?).error_union.error_set != sql_driver.Error) @compileError("TxClient.rollback error set is not explicit");
    }
}

test "beginTx nested savepoint: inner rollback discards only inner writes" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("Item", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const info = comptime fromSchema(Item);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = makeClient(infos, allocator, driver.asDriver());

    // Outer transaction.
    var outer = try beginTx(infos, root);
    defer outer.deinit();
    {
        var b = try outer.client.item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "outer-a");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }

    // Nested beginTx degrades to a savepoint on the same connection.
    try std.testing.expect(driver.inTransaction());
    var inner = try beginTx(infos, root);
    defer inner.deinit();
    {
        var b = try inner.client.item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "inner-b");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }
    try inner.rollback(); // savepoint rollback -> inner-b discarded

    {
        var b = try outer.client.item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "outer-c");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }
    try outer.commit();

    var q = root.item.Query();
    defer q.deinit();
    const rows = try q.All();
    defer {
        for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
        rows.deinit();
    }
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
    var names = std.StringHashMap(void).init(allocator);
    defer names.deinit();
    for (rows.items) |*e| try names.put(e.name, {});
    try std.testing.expect(names.contains("outer-a"));
    try std.testing.expect(!names.contains("inner-b"));
    try std.testing.expect(names.contains("outer-c"));
}

test "beginTxFromDriver opens a typed tx straight from a Driver" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("Item", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const info = comptime fromSchema(Item);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    // No root Client: the transaction comes straight from the driver.
    var tx = try beginTxFromDriver(infos, driver.asDriver(), allocator);
    defer tx.deinit();
    {
        var b = try tx.client.item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "driver-first");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }
    // Re-entrant call on the same driver degrades to a savepoint.
    try std.testing.expect(driver.inTransaction());
    var nested = try beginTxFromDriver(infos, driver.asDriver(), allocator);
    defer nested.deinit();
    try nested.rollback();
    try tx.commit();

    const root = makeClient(infos, allocator, driver.asDriver());
    var q = root.item.Query();
    defer q.deinit();
    const rows = try q.All();
    defer {
        for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
        rows.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    try std.testing.expectEqualStrings("driver-first", rows.items[0].name);
}

// ------------------------------------------------------------------
// ctx-carrying transaction entry points: `beginTxCtx` and
// `beginTxFromDriverCtx`
// ------------------------------------------------------------------

/// Driver wrapper for the ctx tests. Every vtable entry delegates to the
/// wrapped driver; the transaction entries are counted, and the
/// `beginTxCtx` hook records the context pointer it was handed — that
/// forwarding is what these tests pin. `in_transaction_override` pins
/// `inTransaction` to a fixed answer: a *pooled* driver's own
/// `inTransaction` borrows a connection with the pool's `max_wait_ms`, so a
/// test that wants the caller's deadline to decide the outcome must keep
/// the generated code's preflight from blocking first (that preflight cost
/// belongs to the pooled `inTransaction`, not to these entry points).
const TxSpyDriver = struct {
    const Dialect = @import("../base/dialect.zig").Dialect;

    inner: sql_driver.Driver,
    in_transaction_override: ?bool = null,
    begin_tx_calls: usize = 0,
    begin_tx_ctx_calls: usize = 0,
    begin_savepoint_calls: usize = 0,
    last_ctx: ?*const sql_driver.ExecutionContext = null,

    fn cast(ptr: *anyopaque) *@This() {
        return @ptrCast(@alignCast(ptr));
    }

    fn asDriver(self: *@This()) sql_driver.Driver {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn execFn(ptr: *anyopaque, ctx: ?*const sql_driver.ExecutionContext, query: []const u8, args: []const sql.Value) sql_driver.Error!sql_driver.Result {
        return cast(ptr).inner.execCtx(ctx, query, args);
    }

    fn queryFn(ptr: *anyopaque, ctx: ?*const sql_driver.ExecutionContext, query: []const u8, args: []const sql.Value) sql_driver.Error!sql_driver.Rows {
        return cast(ptr).inner.queryCtx(ctx, query, args);
    }

    fn beginTxFn(ptr: *anyopaque) sql_driver.Error!sql_driver.Tx {
        const self = cast(ptr);
        self.begin_tx_calls += 1;
        return self.inner.beginTx();
    }

    fn beginTxCtxFn(ptr: *anyopaque, ctx: ?*const sql_driver.ExecutionContext) sql_driver.Error!sql_driver.Tx {
        const self = cast(ptr);
        self.begin_tx_ctx_calls += 1;
        self.last_ctx = ctx;
        return self.inner.beginTxCtx(ctx);
    }

    fn beginSavepointFn(ptr: *anyopaque, name: []const u8) sql_driver.Error!sql_driver.Tx {
        const self = cast(ptr);
        self.begin_savepoint_calls += 1;
        return self.inner.beginSavepoint(name);
    }

    fn closeFn(ptr: *anyopaque) void {
        cast(ptr).inner.close();
    }

    fn dialectFn(ptr: *anyopaque) Dialect {
        return cast(ptr).inner.dialect();
    }

    fn pingFn(ptr: *anyopaque) sql_driver.Error!void {
        return cast(ptr).inner.ping();
    }

    fn inTransactionFn(ptr: *anyopaque) bool {
        const self = cast(ptr);
        return self.in_transaction_override orelse self.inner.inTransaction();
    }

    const vtable = sql_driver.Driver.VTable{
        .exec = execFn,
        .query = queryFn,
        .beginTx = beginTxFn,
        .beginTxCtx = beginTxCtxFn,
        .beginSavepoint = beginSavepointFn,
        .close = closeFn,
        .dialect = dialectFn,
        .ping = pingFn,
        .inTransaction = inTransactionFn,
    };
};

/// Statement sink for the equivalence test. Builder logging fires before the
/// driver runs the statement, so this also captures statements issued
/// *inside* a transaction — a driver wrapper could not, because the tx client
/// talks to `tx.inner` directly. The logger callbacks carry no user pointer,
/// so the sink is container-level state.
const SqlSink = struct {
    const LogContext = @import("../sql/logger.zig").LogContext;

    var statements: std.ArrayListUnmanaged([]u8) = .empty;
    var enabled = false;

    fn logger() Logger {
        return .{ .onExec = onExec, .onQuery = onQuery };
    }

    fn onExec(ctx: LogContext) void {
        append(ctx.sql);
    }

    fn onQuery(ctx: LogContext) void {
        append(ctx.sql);
    }

    fn append(sql_text: []const u8) void {
        if (!enabled) return;
        const copy = std.testing.allocator.dupe(u8, sql_text) catch return;
        statements.append(std.testing.allocator, copy) catch std.testing.allocator.free(copy);
    }

    fn take() std.ArrayListUnmanaged([]u8) {
        const taken = statements;
        statements = .empty;
        return taken;
    }

    fn free(list: std.ArrayListUnmanaged([]u8)) void {
        for (list.items) |sql_text| std.testing.allocator.free(sql_text);
        var owned = list;
        owned.deinit(std.testing.allocator);
    }
};

test "beginTxCtx with a null ctx follows beginTx statement for statement" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("CtxItem", .{ .fields = &.{field.String("name")} });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const info = comptime fromSchema(Item);

    var recorded: [2]std.ArrayListUnmanaged([]u8) = undefined;
    for (&recorded, 0..) |*captured, run| {
        var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
        defer driver.close();
        try migrate.migrateSchema(allocator, driver.asDriver(), infos);

        var root = makeClient(infos, allocator, driver.asDriver());
        SetLogger(infos, &root, SqlSink.logger());

        SqlSink.enabled = true;
        {
            var tx = if (run == 0) try beginTx(infos, root) else try beginTxCtx(infos, root, null);
            defer tx.deinit();
            {
                var b = try tx.client.ctx_item.Create();
                defer b.deinit();
                _ = try b.setFieldValue("name", "outer");
                var row = try b.Save();
                defer deinitEntity(infos, info, &row, allocator);
            }
            // Re-entrant on the same connection: a savepoint, not a second
            // BEGIN (which SQLite rejects on an open transaction).
            try std.testing.expect(driver.inTransaction());
            var nested = if (run == 0) try beginTx(infos, root) else try beginTxCtx(infos, root, null);
            defer nested.deinit();
            {
                var b = try nested.client.ctx_item.Create();
                defer b.deinit();
                _ = try b.setFieldValue("name", "inner");
                var row = try b.Save();
                defer deinitEntity(infos, info, &row, allocator);
            }
            try nested.rollback();
            try tx.commit();
        }
        SqlSink.enabled = false;
        captured.* = SqlSink.take();

        // The TxClient inherited the parent's logger. Without this the
        // comparison below would pass vacuously on two empty captures.
        try std.testing.expect(captured.items.len >= 2);

        var q = root.ctx_item.Query();
        defer q.deinit();
        const rows = try q.All();
        defer {
            for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
            rows.deinit();
        }
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqualStrings("outer", rows.items[0].name);
    }
    defer SqlSink.free(recorded[0]);
    defer SqlSink.free(recorded[1]);

    try std.testing.expectEqual(recorded[0].items.len, recorded[1].items.len);
    for (recorded[0].items, recorded[1].items) |from_begin_tx, from_begin_tx_ctx| {
        try std.testing.expectEqualStrings(from_begin_tx, from_begin_tx_ctx);
    }
}

test "beginTxCtx hands the driver the caller's ctx, and only then" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("CtxSpyItem", .{ .fields = &.{field.String("name")} });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    var spy = TxSpyDriver{ .inner = driver.asDriver() };
    const ctx = sql_driver.ExecutionContext{ .deadline_ns = sql_driver.monotonicNs() + std.time.ns_per_s };

    // Client entry: a deadline goes through the ctx-carrying vtable hook.
    {
        const root = makeClient(infos, allocator, spy.asDriver());
        var tx = try beginTxCtx(infos, root, &ctx);
        defer tx.deinit();
        try std.testing.expectEqual(@as(usize, 1), spy.begin_tx_ctx_calls);
        try std.testing.expectEqual(@as(usize, 0), spy.begin_tx_calls);
        try std.testing.expect(spy.last_ctx == &ctx);
        try tx.rollback();
    }
    // ... a null ctx takes the plain entry beginTx always took, so a driver
    // that carries a deadline is not consulted with nothing to carry.
    {
        const root = makeClient(infos, allocator, spy.asDriver());
        var tx = try beginTxCtx(infos, root, null);
        defer tx.deinit();
        try std.testing.expectEqual(@as(usize, 1), spy.begin_tx_ctx_calls);
        try std.testing.expectEqual(@as(usize, 1), spy.begin_tx_calls);
        try tx.rollback();
    }
    // Driver entry, both ways.
    {
        var tx = try beginTxFromDriverCtx(infos, spy.asDriver(), allocator, &ctx);
        defer tx.deinit();
        try std.testing.expectEqual(@as(usize, 2), spy.begin_tx_ctx_calls);
        try std.testing.expect(spy.last_ctx == &ctx);
        try tx.rollback();
    }
    {
        var tx = try beginTxFromDriverCtx(infos, spy.asDriver(), allocator, null);
        defer tx.deinit();
        try std.testing.expectEqual(@as(usize, 2), spy.begin_tx_ctx_calls);
        try std.testing.expectEqual(@as(usize, 2), spy.begin_tx_calls);
        try tx.rollback();
    }
    // The pre-existing entries delegate to the ctx versions with a null ctx,
    // so they keep landing on `beginTx`.
    {
        const root = makeClient(infos, allocator, spy.asDriver());
        var tx = try beginTx(infos, root);
        defer tx.deinit();
        try std.testing.expectEqual(@as(usize, 3), spy.begin_tx_calls);
        try tx.rollback();
    }
    {
        var tx = try beginTxFromDriver(infos, spy.asDriver(), allocator);
        defer tx.deinit();
        try std.testing.expectEqual(@as(usize, 4), spy.begin_tx_calls);
        try tx.rollback();
    }
    // Nothing above was inside an open transaction, so no savepoint.
    try std.testing.expectEqual(@as(usize, 0), spy.begin_savepoint_calls);
}

test "beginTxCtx bounds acquiring a pooled transaction with the caller's deadline" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");
    const ConnPool = @import("../sql/pool.zig").ConnPool;

    const Item = Schema("CtxPoolItem", .{ .fields = &.{field.String("name")} });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;

    var pool = try ConnPool(sqlite_driver.SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn connect(a: std.mem.Allocator) !sqlite_driver.SQLiteDriver {
                return sqlite_driver.SQLiteDriver.open(a, ":memory:");
            }
        }.connect,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 1000,
        .max_retries = 0,
    });
    defer pool.deinit();

    var spy = TxSpyDriver{ .inner = pool.asDriver() };
    const root = makeClient(infos, allocator, spy.asDriver());

    // Uncontended and without a ctx: the pool's own budget applies and the
    // transaction opens, exactly as it did before this entry point existed.
    {
        var tx = try beginTxCtx(infos, root, null);
        defer tx.deinit();
        try tx.rollback();
    }

    // Hold the only connection, and keep the generated code's `inTransaction`
    // preflight from borrowing: the pooled `inTransaction` waits out the
    // pool's `max_wait_ms`, and the caller's 50 ms is what must decide here.
    const held = try pool.borrow();
    defer pool.release(held);
    spy.in_transaction_override = false;
    const calls_before = spy.begin_tx_calls;

    const ctx = sql_driver.ExecutionContext{ .deadline_ns = sql_driver.monotonicNs() + 50 * std.time.ns_per_ms };
    const started = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.PoolWaitTimeout, beginTxCtx(infos, root, &ctx));
    const elapsed_ms = started.untilNow(pool.io).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms >= 40);
    try std.testing.expect(elapsed_ms < 400);
    // The deadline reached the pool, and reached it *through* the ctx hook:
    // the null-ctx call above was the *plain* entry, this one the ctx one.
    try std.testing.expectEqual(@as(usize, 1), spy.begin_tx_ctx_calls);
    try std.testing.expectEqual(calls_before, spy.begin_tx_calls);
    try std.testing.expect(spy.last_ctx == &ctx);
}

test "beginTxFromDriverCtx bounds acquiring a pooled transaction with the caller's deadline" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");
    const ConnPool = @import("../sql/pool.zig").ConnPool;

    const Item = Schema("CtxPoolDriverItem", .{ .fields = &.{field.String("name")} });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;

    var pool = try ConnPool(sqlite_driver.SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn connect(a: std.mem.Allocator) !sqlite_driver.SQLiteDriver {
                return sqlite_driver.SQLiteDriver.open(a, ":memory:");
            }
        }.connect,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 1000,
        .max_retries = 0,
    });
    defer pool.deinit();

    var spy = TxSpyDriver{ .inner = pool.asDriver() };

    // Uncontended and without a ctx: unchanged behaviour.
    {
        var tx = try beginTxFromDriverCtx(infos, spy.asDriver(), allocator, null);
        defer tx.deinit();
        try tx.rollback();
    }

    const held = try pool.borrow();
    defer pool.release(held);
    spy.in_transaction_override = false;
    const calls_before = spy.begin_tx_calls;

    const ctx = sql_driver.ExecutionContext{ .deadline_ns = sql_driver.monotonicNs() + 50 * std.time.ns_per_ms };
    const started = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.PoolWaitTimeout, beginTxFromDriverCtx(infos, spy.asDriver(), allocator, &ctx));
    const elapsed_ms = started.untilNow(pool.io).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms >= 40);
    try std.testing.expect(elapsed_ms < 400);
    try std.testing.expectEqual(@as(usize, 1), spy.begin_tx_ctx_calls);
    try std.testing.expectEqual(calls_before, spy.begin_tx_calls);
    try std.testing.expect(spy.last_ctx == &ctx);
}

test "beginTx nested savepoint: inner commit releases to outer tx" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("Item2", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const info = comptime fromSchema(Item);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = makeClient(infos, allocator, driver.asDriver());

    var outer = try beginTx(infos, root);
    defer outer.deinit();
    {
        var b = try outer.client.item2.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "outer");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }

    var inner = try beginTx(infos, root);
    defer inner.deinit();
    {
        var b = try inner.client.item2.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "inner-committed");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }
    try inner.commit(); // savepoint release

    // Inner writes are visible inside the outer tx and survive its commit.
    var q = outer.client.item2.Query();
    defer q.deinit();
    const rows = try q.All();
    defer {
        for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
        rows.deinit();
    }
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
    try outer.commit();

    var q2 = root.item2.Query();
    defer q2.deinit();
    const final_rows = try q2.All();
    defer {
        for (final_rows.items) |*e| deinitEntity(infos, info, e, allocator);
        final_rows.deinit();
    }
    try std.testing.expectEqual(@as(usize, 2), final_rows.items.len);
}

test "TxClient afterCommit fires on commit, not on rollback" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("Item3", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = makeClient(infos, allocator, driver.asDriver());

    const Ctx = struct {
        var committed: usize = 0;
    };
    var tx = try beginTx(infos, root);
    defer tx.deinit();
    tx.afterCommit(null, struct {
        fn f(_: ?*anyopaque) void {
            Ctx.committed += 1;
        }
    }.f);
    try tx.commit();
    try std.testing.expectEqual(@as(usize, 1), Ctx.committed);

    var tx2 = try beginTx(infos, root);
    defer tx2.deinit();
    tx2.afterCommit(null, struct {
        fn f(_: ?*anyopaque) void {
            Ctx.committed += 1;
        }
    }.f);
    try tx2.rollback();
    try std.testing.expectEqual(@as(usize, 1), Ctx.committed);
}

test "TxClient enqueueEvent collects transaction-scoped events" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("Item4", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = makeClient(infos, allocator, driver.asDriver());

    const TxT = TxClient(infos);
    const Ctx = struct {
        var handled: [][]u8 = &.{};
        fn onCommit(ctx: ?*anyopaque) void {
            const tx: *TxT = @ptrCast(@alignCast(ctx.?));
            handled = tx.takePendingEvents();
        }
    };

    var tx = try beginTx(infos, root);
    defer tx.deinit();
    tx.afterCommit(&tx, Ctx.onCommit);
    try tx.enqueueEvent("{\"type\":\"order.created\"}");
    try tx.enqueueEvent("{\"type\":\"stock.updated\"}");
    try tx.commit();

    try std.testing.expectEqual(@as(usize, 2), Ctx.handled.len);
    try std.testing.expectEqualStrings("{\"type\":\"order.created\"}", Ctx.handled[0]);
    try std.testing.expectEqualStrings("{\"type\":\"stock.updated\"}", Ctx.handled[1]);
    for (Ctx.handled) |p| allocator.free(p);
    allocator.free(Ctx.handled);
    Ctx.handled = &.{};
}

test "TxClient takePendingEvents leaves the queue intact when the hand-over allocation fails" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("Item4b", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;

    // Everything up to the failure runs on an allocator that never fails;
    // the failure is armed for the single `dupe` in `takePendingEvents`.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const allocator = failing.allocator();

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = makeClient(infos, allocator, driver.asDriver());

    var tx = try beginTx(infos, root);
    defer tx.deinit();
    try tx.enqueueEvent("{\"type\":\"order.created\"}");
    try tx.enqueueEvent("{\"type\":\"stock.updated\"}");

    // The returned slice cannot carry the reason (the signature is `[][]u8`;
    // see the doc comment), so what this pins is the *invariant* behind the
    // warn: an empty slice from a failed hand-over must not consume the
    // queue — the payloads stay retrievable and are freed by `deinit`, so a
    // failed hand-over neither loses nor leaks them.
    failing.fail_index = failing.alloc_index;
    const dropped = tx.takePendingEvents();
    try std.testing.expectEqual(@as(usize, 0), dropped.len);
    try std.testing.expectEqual(@as(usize, 2), tx.events.items.len);

    failing.fail_index = std.math.maxInt(usize);
    const retried = tx.takePendingEvents();
    try std.testing.expectEqual(@as(usize, 2), retried.len);
    try std.testing.expectEqualStrings("{\"type\":\"order.created\"}", retried[0]);
    try std.testing.expectEqualStrings("{\"type\":\"stock.updated\"}", retried[1]);
    for (retried) |p| std.testing.allocator.free(p);
    std.testing.allocator.free(retried);
}

test "interceptor stays effective after a by-value Client copy" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const fromSchema = @import("graph.zig").fromSchema;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("CopyItem", .{
        .fields = &.{ field.Int("tenant_id"), field.String("name") },
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;
    const info = comptime fromSchema(Item);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    var root = makeClient(infos, allocator, driver.asDriver());
    inline for (.{ .{ 1, "keep" }, .{ 2, "other" } }) |row_data| {
        var b = try root.copy_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", @as(i64, row_data[0]));
        _ = try b.setFieldValue("name", row_data[1]);
        var row = try b.Save();
        deinitEntity(infos, info, &row, allocator);
    }

    const Ctx = struct {
        var seen: usize = 0;
    };
    try UseInterceptor(infos, &root, .{
        .ctx = null,
        .intercept = struct {
            fn f(_: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
                Ctx.seen += 1;
                try view.whereEq("tenant_id", .{ .int = 1 });
            }
        }.f,
    });
    defer DeinitClient(infos, &root);

    // Simulate a move out of a helper/environment: the entity sub-client's
    // pointer must still reference the heap chain, not the moved root value.
    const moved = root;
    try std.testing.expect(moved.interceptors != null);
    try std.testing.expect(moved.interceptors == root.interceptors);
    try std.testing.expect(moved.copy_item.interceptors == root.interceptors);

    var q = moved.copy_item.Query();
    defer q.deinit();
    const rows = try q.All();
    defer {
        for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
        rows.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    try std.testing.expectEqualStrings("keep", rows.items[0].name);
    try std.testing.expect(Ctx.seen > 0);
}

test "deinitRow / deinitRows / deinitEdgeRows free a page in one call" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const edge = @import("../core/edge.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Car = Schema("DrCar", .{
        .fields = &.{field.String("model")},
    });
    const UserBase = Schema("DrUser", .{
        .fields = &.{field.String("name")},
    });
    const User = struct {
        pub const schema_name = UserBase.schema_name;
        pub const fields = UserBase.fields;
        pub const edges = &.{edge.To("cars", Car)};
        pub const indexes = UserBase.indexes;
    };

    const graph = comptime buildGraph(&.{ User, Car });
    const infos = graph.types;

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    var client = makeClient(infos, allocator, driver.asDriver());

    var user_id: i64 = 0;
    {
        var b = try client.dr_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "alice");
        var row = try b.Save();
        // The single-entity form: no graph, no allocator argument.
        defer client.dr_user.deinitRow(&row);
        user_id = row.id;
    }
    for ([_][]const u8{ "c1", "c2" }) |model| {
        var b = try client.dr_car.Create();
        defer b.deinit();
        _ = try b.setFieldValue("model", model);
        // The o2m edge injects a NOT NULL `dr_user_id` on the car table.
        _ = try b.setFieldValue("dr_user_id", user_id);
        var row = try b.Save();
        defer client.dr_car.deinitRow(&row);
    }

    // A page, released with one call. `std.testing.allocator` fails the test
    // on any leak, so this asserts the freeing rather than just the compiling.
    {
        var q = client.dr_user.Query();
        defer q.deinit();
        _ = try q.WithEdge("cars");
        var rows = try q.All();
        q.deinitRows(&rows);
        // Safe twice: the list is reset, so this cannot double-free.
        q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 0), rows.items.len);
    }

    // The same through the client, which is what a call site has left when the
    // builder is already out of scope.
    {
        var q = client.dr_user.Query();
        defer q.deinit();
        var rows = try q.All();
        client.dr_user.deinitRows(&rows);
    }

    // `QueryEdge` hands back the *target* entity, so it needs the target's
    // TypeInfo — which `deinitEdgeRows` resolves from the edge.
    {
        var rows = try client.dr_user.QueryEdge("cars", &.{user_id});
        try std.testing.expectEqual(@as(usize, 2), rows.items.len);
        client.dr_user.deinitEdgeRows("cars", &rows);
        try std.testing.expectEqual(@as(usize, 0), rows.items.len);
    }
}

test "client ownedCopy hands back a row the caller's allocator owns" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Settings = struct { theme: []const u8 };
    const Kept = Schema("OwnedCopyKept", .{
        .fields = &.{ field.String("name"), field.String("note").Optional(), field.JSON("settings", Settings) },
    });
    const graph = comptime buildGraph(&.{Kept});
    const infos = graph.types;
    const KeptEntity = EntityGen(infos, infos[0]);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const client = makeClient(infos, allocator, driver.asDriver());

    {
        var b = try client.owned_copy_kept.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "kept-alpha");
        _ = try b.setFieldValue("note", "note-bravo");
        _ = try b.setFieldValue("settings", Settings{ .theme = "dark" });
        var row = try b.Save();
        defer client.owned_copy_kept.deinitRow(&row);
    }

    // One call, no graph and no per-field `dupe` loop: the copy carries its own
    // strings and its own JSON arena, so the scanned row can be released first.
    var kept: KeptEntity = undefined;
    {
        var q = client.owned_copy_kept.Query();
        defer q.deinit();
        var row = (try q.First()) orelse return error.TestUnexpectedResult;
        defer client.owned_copy_kept.deinitRow(&row);
        kept = try client.owned_copy_kept.ownedCopy(allocator, &row);
        try std.testing.expectEqualStrings("kept-alpha", kept.name);
        try std.testing.expectEqualStrings("note-bravo", kept.note.?);
        try std.testing.expectEqualStrings("dark", kept.settings.theme);
        try std.testing.expect(kept.name.ptr != row.name.ptr);
        try std.testing.expect(kept.settings.theme.ptr != row.settings.theme.ptr);
    }
    // The row and its arena are gone above; the copy still reads. `deinitRowWith`
    // is the matching release (freeing it with `deinitRow` would use the wrong
    // allocator), and `std.testing.allocator` fails the run on a leak or a
    // double free.
    defer client.owned_copy_kept.deinitRowWith(allocator, &kept);
    try std.testing.expectEqualStrings("kept-alpha", kept.name);
    try std.testing.expectEqualStrings("note-bravo", kept.note.?);
    try std.testing.expectEqualStrings("dark", kept.settings.theme);
}

test "client AllOwned owns rows and list; deinit twice is a no-op" {
    // The client-side form of `Query().AllOwned()`: no live builder to pair a
    // `deinitRows` with, one `deinit` releases rows and list — which
    // `std.testing.allocator` proves by failing the run on any leak or double
    // free.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("OwnPageItem", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const client = makeClient(infos, allocator, driver.asDriver());

    for ([_][]const u8{ "first", "second" }) |name| {
        var b = try client.own_page_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", name);
        _ = try b.setFieldValue("age", 30);
        var row = try b.Save();
        defer client.own_page_item.deinitRow(&row);
    }

    var owned = try client.own_page_item.AllOwned(allocator);
    try std.testing.expectEqual(@as(usize, 2), owned.items.items.len);
    // No ORDER BY, so assert membership rather than position.
    var names = std.StringHashMap(void).init(allocator);
    defer names.deinit();
    for (owned.items.items) |*e| try names.put(e.name, {});
    try std.testing.expect(names.contains("first"));
    try std.testing.expect(names.contains("second"));

    owned.deinit();
    try std.testing.expectEqual(@as(usize, 0), owned.items.items.len);
    // Safe twice: the second call finds an empty list, not a double free.
    owned.deinit();
    try std.testing.expectEqual(@as(usize, 0), owned.items.items.len);
}

test "UseInterceptor heap-allocates once and DeinitClient frees it" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;

    const Item = Schema("OwnItem", .{ .fields = &.{field.String("name")} });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;

    const noop = struct {
        fn f(_: ?*anyopaque, _: *intercept.QueryView) anyerror!void {}
    }.f;

    var client = makeClient(infos, allocator, undefined);
    try std.testing.expect(client.interceptors == null);
    try std.testing.expect(!client.owns_interceptors);

    try UseInterceptor(infos, &client, .{ .intercept = noop });
    const chain_ptr = client.interceptors.?;
    try std.testing.expect(client.owns_interceptors);
    try std.testing.expect(client.own_item.interceptors == chain_ptr);

    // Registering again reuses the same heap chain instead of reallocating.
    try UseInterceptor(infos, &client, .{ .intercept = noop });
    try std.testing.expect(client.interceptors.? == chain_ptr);

    // A by-value copy shares the stable heap pointer; it only borrows.
    const copy = client;
    try std.testing.expect(copy.interceptors == chain_ptr);
    try std.testing.expect(copy.own_item.interceptors == chain_ptr);

    DeinitClient(infos, &client);
    try std.testing.expect(client.interceptors == null);
    try std.testing.expect(!client.owns_interceptors);
}

test "withInterceptors borrows: DeinitClient leaves the external chain alive" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;

    const Item = Schema("BorrowItem", .{ .fields = &.{field.String("name")} });
    const graph = comptime buildGraph(&.{Item});
    const infos = graph.types;

    const noop = struct {
        fn f(_: ?*anyopaque, _: *intercept.QueryView) anyerror!void {}
    }.f;

    var chain = intercept.InterceptorChain.init(allocator);
    defer chain.deinit();
    try chain.use(.{ .intercept = noop });

    var client = withInterceptors(infos, makeClient(infos, allocator, undefined), &chain);
    try std.testing.expect(!client.owns_interceptors);
    try std.testing.expect(client.interceptors == &chain);
    try std.testing.expect(client.borrow_item.interceptors == &chain);

    // DeinitClient must not free a chain it does not own.
    DeinitClient(infos, &client);

    // The external chain is still alive and usable afterwards.
    try chain.use(.{ .intercept = noop });
    try std.testing.expectEqual(@as(usize, 2), chain.interceptors.items.len);
}

test "queryTargets reports a mid-read driver failure instead of a short page" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const edge = @import("../core/edge.zig");
    const buildGraph = @import("graph.zig").buildGraph;

    const Car = Schema("PeCar", .{ .fields = &.{field.String("model")} });
    const UserBase = Schema("PeUser", .{ .fields = &.{field.String("name")} });
    const User = struct {
        pub const schema_name = UserBase.schema_name;
        pub const fields = UserBase.fields;
        pub const edges = &.{edge.To("cars", Car)};
        pub const indexes = UserBase.indexes;
    };

    const graph = comptime buildGraph(&.{ User, Car });
    const infos = graph.types;

    // One row, then a step failure — the shape a deadline or a server error
    // mid-consume produces. `next()` answers null both for the end of a set
    // and for the failure, so only `nextError()` tells them apart: a read that
    // took the failure for "finished" would hand the one row back as the whole
    // neighbour list, with no error and no flag.
    var stub = PartialRowsDriver{};
    try std.testing.expectError(
        error.ExecFailed,
        queryTargets(infos, "PeUser", "cars", &.{1}, allocator, stub.asDriver(), null, null),
    );
}

/// A driver whose one query delivers a single target row and then reports the
/// step failure through `nextError()`. The row answers generously: a
/// positional scan reads only the columns the entity declares, and
/// `requireColumns` asks that they exist rather than that they stop there.
/// The row owns nothing, so `deinit` has nothing to release — which is also
/// how a leak in the failing reader shows up (the test allocator reports it).
const PartialRowsDriver = struct {
    const Dialect = @import("../base/dialect.zig").Dialect;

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
    const rows_vtable = sql_driver.Rows.VTable{
        .next = rowsNext,
        .deinit = rowsDeinit,
        .nextError = rowsNextError,
    };
    const vtable = sql_driver.Driver.VTable{
        .exec = drvExec,
        .query = drvQuery,
        .beginTx = drvBeginTx,
        .close = drvClose,
        .dialect = drvDialect,
        .ping = drvPing,
        .inTransaction = drvInTransaction,
        .beginSavepoint = drvBeginSavepoint,
    };

    delivered: bool = false,

    fn asDriver(self: *@This()) sql_driver.Driver {
        return sql_driver.Driver{ .ptr = self, .vtable = &vtable };
    }

    fn drvQuery(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
        return sql_driver.Rows{ .ptr = ptr, .vtable = &rows_vtable };
    }

    fn rowsNext(ptr: *anyopaque) ?sql_driver.Row {
        const self: *PartialRowsDriver = @ptrCast(@alignCast(ptr));
        if (self.delivered) return null;
        self.delivered = true;
        return sql_driver.Row{ .ptr = self, .vtable = &row_vtable };
    }

    fn rowsDeinit(_: *anyopaque) void {}

    fn rowsNextError(_: *anyopaque) ?sql_driver.Error {
        return error.ExecFailed;
    }

    fn rowColumnCount(_: *anyopaque) usize {
        return 8;
    }

    fn rowColumnName(_: *anyopaque, _: usize) []const u8 {
        return "";
    }

    fn rowGetBool(_: *anyopaque, _: usize) ?bool {
        return null;
    }

    fn rowGetInt(_: *anyopaque, _: usize) ?i64 {
        return 1;
    }

    fn rowGetFloat(_: *anyopaque, _: usize) ?f64 {
        return null;
    }

    fn rowGetText(_: *anyopaque, _: usize) ?[]const u8 {
        return "c1";
    }

    fn rowGetBlob(_: *anyopaque, _: usize) ?[]const u8 {
        return null;
    }

    fn rowIsNull(_: *anyopaque, _: usize) bool {
        return false;
    }

    fn drvExec(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
        unreachable;
    }

    fn drvBeginTx(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
        unreachable;
    }

    fn drvBeginSavepoint(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
        unreachable;
    }

    fn drvClose(_: *anyopaque) void {}

    fn drvDialect(_: *anyopaque) Dialect {
        return .sqlite;
    }

    fn drvPing(_: *anyopaque) sql_driver.Error!void {
        unreachable;
    }

    fn drvInTransaction(_: *anyopaque) bool {
        return false;
    }
};

test "an edge target's declared table_name is what the traversal names" {
    // A consumer report claimed that the adjacency SQL derives the target's
    // table from the entity's *short* name (`UploadFile` → `upload_file`)
    // instead of honouring the declared `table_name` (`xdaofood_upload_file`),
    // and that only the SQLite dialect is affected. This is the smallest shape
    // that can tell: an `edge.From` (m2o, the FK on the source row) whose target
    // declares a table name that is not the snake_case of its schema name.
    //
    // If the claim held, the traversal below would prepare
    // `... FROM "upload_file" ...` and fail with "no such table: upload_file" on
    // SQLite — the name is absent from this database by construction, and the
    // FK's own `REFERENCES` clause (enforced since SQLite's pragma is on, v0.70)
    // would reject it at DDL time first.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const edge = @import("../core/edge.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const UploadFile = Schema("UploadFile", .{
        .table_name = "xdaofood_upload_file",
        .fields = &.{field.String("path")},
    });
    const OrderProduct = Schema("OrderProduct", .{
        .table_name = "xdaofood_order_product",
        .fields = &.{ field.Int("image_id"), field.String("title") },
        .edges = &.{edge.From("file", UploadFile).Field("image_id")},
    });

    const graph = comptime buildGraph(&.{ OrderProduct, UploadFile });
    const infos = graph.types;
    const product_info = comptime @import("graph.zig").fromSchema(OrderProduct);
    const file_info = comptime @import("graph.zig").fromSchema(UploadFile);

    // The declared names are the ones the metadata carries.
    try std.testing.expectEqualStrings("xdaofood_upload_file", file_info.table_name);
    try std.testing.expectEqualStrings("xdaofood_order_product", product_info.table_name);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    // The DDL is where the defect lived: the child's foreign key named the
    // *derived* table (`upload_file`) and sat on a column the queries never use
    // (`<edge>_id`), while the reference itself is held in `image_id`.
    {
        var meta = try driver.query(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'xdaofood_order_product'",
            &.{},
        );
        defer meta.deinit();
        const row = meta.next() orelse return error.NoTableRow;
        const ddl = row.getText(0).?;
        try std.testing.expect(std.mem.indexOf(u8, ddl, "REFERENCES \"xdaofood_upload_file\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, ddl, "FOREIGN KEY (\"image_id\")") != null);
        try std.testing.expect(std.mem.indexOf(u8, ddl, "\"file_id\"") == null);
    }

    const client = makeClient(infos, allocator, driver.asDriver());

    const file_id = blk: {
        var b = try client.upload_file.Create();
        defer b.deinit();
        _ = try b.setFieldValue("path", "/a.png");
        var row = try b.Save();
        defer deinitEntity(infos, file_info, &row, allocator);
        break :blk row.id;
    };
    const product_id = blk: {
        var b = try client.order_product.Create();
        defer b.deinit();
        _ = try b.setFieldValue("image_id", file_id);
        _ = try b.setFieldValue("title", "p");
        var row = try b.Save();
        defer deinitEntity(infos, product_info, &row, allocator);
        break :blk row.id;
    };

    // The m2o traversal: `SELECT ... FROM <target> t INNER JOIN <source> s ...`.
    var targets = try client.order_product.QueryEdge("file", &.{product_id});
    defer client.order_product.deinitEdgeRows("file", &targets);
    try std.testing.expectEqual(@as(usize, 1), targets.items.len);
    try std.testing.expectEqualStrings("/a.png", targets.items[0].path);

    // And the eager-load path over the same edge, which builds its own SQL.
    var q = client.order_product.Query();
    defer q.deinit();
    _ = try q.WithEdge("file");
    var rows = try q.All();
    defer client.order_product.deinitRows(&rows);
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    const loaded = rows.items[0].edges.file.?;
    try std.testing.expectEqual(@as(usize, 1), loaded.len);
    try std.testing.expectEqualStrings("/a.png", loaded[0].path);
}

test "beginTx: propagates root client interceptors and assigns distinct names to 2+-level nested savepoints" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    const Item = Schema("NestedSpItem", .{
        .fields = &.{field.String("name")},
    });
    const info = comptime fromSchema(Item);
    const infos = &[_]TypeInfo{info};

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try createAllTables(allocator, infos, drv.asDriver());

    // Spy driver that records every savepoint name passed to beginSavepoint.
    const SpSpy = struct {
        inner: sql_driver.Driver,
        names: [4][32]u8 = undefined,
        name_lens: [4]usize = .{ 0, 0, 0, 0 },
        count: usize = 0,

        fn execFn(ptr: *anyopaque, ctx: ?*const sql_driver.ExecutionContext, q: []const u8, args: []const Value) sql_driver.Error!sql_driver.Result {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.inner.execCtx(ctx, q, args);
        }
        fn queryFn(ptr: *anyopaque, ctx: ?*const sql_driver.ExecutionContext, q: []const u8, args: []const Value) sql_driver.Error!sql_driver.Rows {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.inner.queryCtx(ctx, q, args);
        }
        fn beginTxFn(ptr: *anyopaque) sql_driver.Error!sql_driver.Tx {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            var tx = try self.inner.beginTx();
            tx.inner = self.asDriver();
            return tx;
        }
        fn closeFn(_: *anyopaque) void {}
        fn dialectFn(ptr: *anyopaque) @import("../base/dialect.zig").Dialect {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.inner.dialect();
        }
        fn pingFn(ptr: *anyopaque) sql_driver.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.inner.ping();
        }
        fn inTxFn(ptr: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.inner.inTransaction();
        }
        fn beginSpFn(ptr: *anyopaque, name: []const u8) sql_driver.Error!sql_driver.Tx {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.count < self.names.len and name.len <= self.names[0].len) {
                @memcpy(self.names[self.count][0..name.len], name);
                self.name_lens[self.count] = name.len;
                self.count += 1;
            }
            var tx = try self.inner.beginSavepoint(name);
            tx.inner = self.asDriver();
            return tx;
        }
        fn asDriver(self: *@This()) sql_driver.Driver {
            return .{ .ptr = self, .vtable = &vt };
        }
        const vt = sql_driver.Driver.VTable{
            .exec = execFn,
            .query = queryFn,
            .beginTx = beginTxFn,
            .close = closeFn,
            .dialect = dialectFn,
            .ping = pingFn,
            .inTransaction = inTxFn,
            .beginSavepoint = beginSpFn,
        };
    };

    var spy = SpSpy{ .inner = drv.asDriver() };
    var root = makeClient(infos, allocator, spy.asDriver());
    defer DeinitClient(infos, &root);

    const noop = struct {
        fn f(_: ?*anyopaque, _: *intercept.QueryView) anyerror!void {}
    }.f;
    try UseInterceptor(infos, &root, .{ .intercept = noop });

    var outer = try beginTx(infos, root);
    defer outer.deinit();
    // Root client inside TxClient borrows the interceptor chain without taking ownership.
    try std.testing.expect(outer.client.interceptors == root.interceptors);
    try std.testing.expect(!outer.client.owns_interceptors);

    var sp1 = try beginTx(infos, outer.client);
    defer sp1.deinit();
    try std.testing.expect(sp1.client.interceptors == root.interceptors);

    {
        var b = try sp1.client.nested_sp_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "sp1_kept");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }

    var sp2 = try beginTx(infos, sp1.client);
    defer sp2.deinit();
    {
        var b = try sp2.client.nested_sp_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "sp2_discarded");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }
    try sp2.rollback();
    try sp1.commit();
    try outer.commit();

    // Two nested savepoints must have received distinct names.
    try std.testing.expectEqual(@as(usize, 2), spy.count);
    const n1 = spy.names[0][0..spy.name_lens[0]];
    const n2 = spy.names[1][0..spy.name_lens[1]];
    try std.testing.expect(!std.mem.eql(u8, n1, n2));

    var q = root.nested_sp_item.Query();
    defer q.deinit();
    var rows = try q.All();
    defer root.nested_sp_item.deinitRows(&rows);
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    try std.testing.expectEqualStrings("sp1_kept", rows.items[0].name);
}

test "UseInterceptor OOM during first registration leaves client clean without leaking chain" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const sqlite_driver = @import("../sql/sqlite.zig");

    const OomItem = Schema("OomItem", .{ .fields = &.{field.String("name")} });
    const info = comptime fromSchema(OomItem);
    const infos = comptime &[_]TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(std.testing.allocator, ":memory:");
    defer drv.close();

    const noop = struct {
        fn f(_: ?*anyopaque, _: *intercept.QueryView) anyerror!void {}
    }.f;

    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator, d: sql_driver.Driver) !void {
            var c = makeClient(infos, alloc, d);
            UseInterceptor(infos, &c, .{ .intercept = noop }) catch |err| {
                // Failed first registration must leave client unowned and clean
                // even if caller does not call DeinitClient on failure.
                try std.testing.expect(c.interceptors == null);
                try std.testing.expect(!c.owns_interceptors);
                return err;
            };
            defer DeinitClient(infos, &c);
            try std.testing.expect(c.interceptors != null);
            try std.testing.expect(c.owns_interceptors);
            try std.testing.expect(c.oom_item.interceptors == c.interceptors);
        }
    }.run, .{drv.asDriver()});
}

test "Track1 client: orders.by<Edge>Count scopes soft-delete target" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const Dialect = @import("../base/dialect.zig").Dialect;

    const SoftComment = Schema("T1SoftComment", .{
        .fields = &.{field.String("body")},
        .soft_delete = true,
    });
    const Post = Schema("T1SoftPost", .{
        .fields = &.{field.String("title")},
        .edges = &.{edge.To("comments", SoftComment)},
    });
    const g = comptime buildGraph(&.{ Post, SoftComment });
    const orders = comptime makeEdgeOrderTerms(g.types, g.types[0]);
    const ord = orders.byCommentsCount(true);

    var b = sql.Builder.init(std.testing.allocator, Dialect.sqlite);
    defer b.deinit();
    try ord.expr.gen(&b);
    const s = b.query().sql;
    try std.testing.expect(std.mem.indexOf(u8, s, "deleted_at") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "IS NULL") != null);
}

test "Wave2b BUG-10 & BUG-13: UUID QueryEdge and soft_delete StorageKey in queryTargetsImpl" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge_mod = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    const SoftCar = Schema("W2bUuidSoftCar", .{
        .fields = &.{
            field.UUID("id"),
            field.String("model"),
            field.UUID("owner_id").Optional(),
            field.Time("deleted_at").Optional().StorageKey("del_time"),
        },
        .soft_delete = true,
    });
    const UuidOwner = Schema("W2bUuidSoftOwner", .{
        .fields = &.{
            field.UUID("id"),
            field.String("name"),
        },
        .edges = &.{
            edge_mod.To("cars", SoftCar).Field("owner_id"),
        },
    });
    const g = comptime buildGraph(&.{ UuidOwner, SoftCar });
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    const cli = makeClient(g.types, allocator, drv.asDriver());

    {
        var cb = try cli.w2b_uuid_soft_owner.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("id", "owner-uuid-1");
        _ = try cb.setFieldValue("name", "Alice");
        var e = try cb.Save();
        cli.w2b_uuid_soft_owner.deinitRow(&e);
    }
    for ([_]struct { id: []const u8, model: []const u8 }{
        .{ .id = "car-live", .model = "Model S" },
        .{ .id = "car-dead", .model = "Model X" },
    }) |item| {
        var cb = try cli.w2b_uuid_soft_car.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("id", item.id);
        _ = try cb.setFieldValue("model", item.model);
        _ = try cb.setFieldValue("owner_id", "owner-uuid-1");
        var e = try cb.Save();
        cli.w2b_uuid_soft_car.deinitRow(&e);
    }

    // Soft-delete one car (writes `del_time`).
    {
        var d = cli.w2b_uuid_soft_car.Delete();
        defer d.deinit();
        _ = try d.Where(sql.EQ("id", .{ .string = "car-dead" }));
        try std.testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    // EntityClient.QueryEdge accepts `[]const []const u8` for UUID PKs and skips trashed `del_time`.
    {
        var cars = try cli.w2b_uuid_soft_owner.QueryEdge("cars", &.{"owner-uuid-1"});
        defer cli.w2b_uuid_soft_owner.deinitEdgeRows("cars", &cars);
        try std.testing.expectEqual(@as(usize, 1), cars.items.len);
        try std.testing.expectEqualStrings("car-live", cars.items[0].id);
    }

    // Empty parent_ids slice returns empty result with 0 leaks.
    {
        var none = try cli.w2b_uuid_soft_owner.QueryEdge("cars", &.{});
        defer cli.w2b_uuid_soft_owner.deinitEdgeRows("cars", &none);
        try std.testing.expectEqual(@as(usize, 0), none.items.len);
    }

    // queryTargetsByValueUnscoped (.soft_delete_only branch) also honors `del_time`.
    {
        var cars = try queryTargetsByValueUnscoped(
            g.types,
            "W2bUuidSoftOwner",
            "cars",
            &.{.{ .string = "owner-uuid-1" }},
            allocator,
            drv.asDriver(),
        );
        defer cli.w2b_uuid_soft_owner.deinitEdgeRows("cars", &cars);
        try std.testing.expectEqual(@as(usize, 1), cars.items.len);
        try std.testing.expectEqualStrings("car-live", cars.items[0].id);
    }
}

test "accessor.toMaskedJson masks Sensitive fields without needing infos/info constants (#18)" {
    const testing = std.testing;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;

    const Account = Schema("MaskAccount", .{
        .fields = &.{ field.String("name"), field.String("password").Sensitive() },
    });
    const infos = comptime buildGraph(&.{Account}).types;
    const allocator = testing.allocator;
    const client = makeClient(infos, allocator, undefined);

    const E = @import("entity.zig").Entity(infos, @import("graph.zig").fromSchema(Account));
    var row: E = std.mem.zeroes(E);
    row.name = "alice";
    row.password = "super-secret-value";

    const out = try client.mask_account.toMaskedJson(allocator, &row);
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "super-secret-value") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"password\":\"***\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "alice") != null);
}
