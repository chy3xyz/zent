const std = @import("std");
const edgeTargetInfo = @import("graph.zig").edgeTargetInfo;
const TypeInfo = @import("graph.zig").TypeInfo;
const FieldInfo = @import("graph.zig").FieldInfo;
const EdgeInfo = @import("graph.zig").EdgeInfo;
const buildEdgeStep = @import("graph.zig").buildEdgeStep;
const columnName = @import("graph.zig").columnName;
const pkColumn = @import("graph.zig").pkColumn;
const softDeleteColumn = @import("graph.zig").softDeleteColumn;
const graph_step = @import("../base/step.zig");
const sql = @import("../sql/builder.zig");
const field_value = @import("field_value.zig");
const builder_util = @import("builder_util.zig");
const sql_driver = @import("../sql/driver.zig");
const Dialect = @import("../base/dialect.zig").Dialect;
const Hook = @import("../runtime/hook.zig").Hook;
const HookContext = @import("../runtime/hook.zig").HookContext;
const HookError = @import("../runtime/hook.zig").HookError;
const Op = @import("../runtime/hook.zig").Op;
const rthook = @import("../runtime/hook.zig");
const intercept = @import("../runtime/intercept.zig");
const zent_log = @import("../base/log.zig");
const privacy = @import("../privacy/policy.zig");
const Logger = @import("../sql/logger.zig").Logger;
const LogContext = @import("../sql/logger.zig").LogContext;
const nowUs = @import("../sql/logger.zig").nowUs;
const dialect_expr = @import("../sql/dialect_expr.zig");
const walltime = @import("../sql/walltime.zig");
const appendTargetScopePreds = @import("query.zig").appendTargetScopePreds;
const HasScopeBuf = @import("query.zig").HasScopeBuf;
const scopeHasNeighborsPred = @import("query.zig").scopeHasNeighborsPred;

fn mapBuildError(err: anyerror) sql_driver.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.DriverFailed,
    };
}

const FieldValue = @import("create.zig").FieldValue;
const FieldExpr = struct {
    name: []const u8,
    expr: []const u8,
    args: []const sql.Value,
};

const validateSqlValue = @import("create.zig").validateSqlValue;
const fillAuditUser = @import("create.zig").fillAuditUser;

/// Callback for codegen `UpdateBuilder.Modify` (ent `Update.Modify`). Mutate
/// the assembled `*sql.UpdateBuilder` after SET / WHERE (privacy,
/// interceptors, `updated_at` / version) are applied. Do not shrink `wheres`.
pub const UpdateModifyFn = *const fn (?*anyopaque, *sql.UpdateBuilder) anyerror!void;

fn isSensitiveField(comptime info: TypeInfo, name: []const u8) bool {
    inline for (info.fields) |f| {
        if ((std.mem.eql(u8, f.name, name) or std.mem.eql(u8, f.column_name, name)) and f.sensitive) {
            return true;
        }
    }
    return false;
}

/// Count bound parameters emitted inside `UPDATE ... JOIN ... ON ...` before
/// the `SET` clause on MySQL. PostgreSQL and SQLite render joins in `FROM` and
/// fold `ON` into `WHERE` (after `SET`), so their `SET` args always start at 0.
fn countJoinArgs(allocator: std.mem.Allocator, dialect: Dialect, joins: []const sql.Join) !usize {
    if (dialect.kind() != .mysql or joins.len == 0) return 0;
    var tmp = try sql.Builder.initCapacity(allocator, 64, 4, dialect);
    defer tmp.deinit();
    for (joins) |j| {
        try j.appendTo(&tmp);
    }
    return tmp.args.items.len;
}

/// Copy `args` and mask values that came from `sensitive` fields (matched by
/// logical field name or physical column name against `values` and
/// `expr_values`), so exec/query logs never leak secrets. `arg_offset` skips
/// any bound parameters emitted before `SET` (MySQL multi-table `JOIN … ON`).
fn maskSensitiveArgs(
    allocator: std.mem.Allocator,
    comptime info: TypeInfo,
    values: []const FieldValue,
    expr_values: []const FieldExpr,
    args: []const sql.Value,
    skip_field: ?[]const u8,
    arg_offset: usize,
) ![]sql.Value {
    const out = try allocator.dupe(sql.Value, args);
    errdefer allocator.free(out);
    var arg_idx: usize = arg_offset;
    for (values) |fv| {
        if (arg_idx >= out.len) break;
        if (skip_field) |sf| {
            if (std.mem.eql(u8, fv.name, sf) or std.mem.eql(u8, columnName(info, fv.name), columnName(info, sf))) continue;
        }
        if (isSensitiveField(info, fv.name)) {
            out[arg_idx] = .{ .string = "***" };
        }
        arg_idx += 1;
    }
    for (expr_values) |fe| {
        const sensitive = isSensitiveField(info, fe.name);
        for (fe.args) |_| {
            if (arg_idx >= out.len) break;
            if (sensitive) out[arg_idx] = .{ .string = "***" };
            arg_idx += 1;
        }
    }
    return out;
}

/// Copy `args` from a `sql.BulkUpdateBuilder` statement and mask values that
/// belong to `.Sensitive()` fields (mirroring `BulkUpdateBuilder.writeStatement`
/// column order: for each distinct column in first-appearance order, each row
/// setting that column binds `r.id` then `s.value`).
fn maskBulkUpdateArgs(
    allocator: std.mem.Allocator,
    comptime info: TypeInfo,
    rows: []const sql.BulkUpdateRow,
    args: []const sql.Value,
) ![]sql.Value {
    const out = try allocator.dupe(sql.Value, args);
    errdefer allocator.free(out);

    var columns = std.array_list.Managed([]const u8).init(allocator);
    defer columns.deinit();
    for (rows) |r| {
        for (r.sets.items) |s| {
            var found = false;
            for (columns.items) |c| {
                if (std.mem.eql(u8, c, s.column)) {
                    found = true;
                    break;
                }
            }
            if (!found) try columns.append(s.column);
        }
    }

    var arg_idx: usize = 0;
    for (columns.items) |col| {
        var col_sensitive = false;
        inline for (info.fields) |f| {
            if (f.sensitive and std.mem.eql(u8, f.column_name, col)) {
                col_sensitive = true;
            }
        }
        for (rows) |r| {
            for (r.sets.items) |s| {
                if (std.mem.eql(u8, s.column, col)) {
                    // Each `WHEN ? THEN ?` pair binds `r.id` then `s.value`.
                    if (col_sensitive and arg_idx + 1 < out.len) {
                        out[arg_idx + 1] = .{ .string = "***" };
                    }
                    arg_idx += 2;
                    break;
                }
            }
        }
    }
    return out;
}

fn findTypeInfo(comptime infos: []const TypeInfo, comptime name: []const u8) TypeInfo {
    for (infos) |ti| {
        if (std.mem.eql(u8, ti.name, name)) return ti;
    }
    @compileError("TypeInfo not found: " ++ name);
}

fn findEdgeInfo(comptime info: TypeInfo, comptime name: []const u8) EdgeInfo {
    for (info.edges) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    @compileError("Edge not found: " ++ name ++ " on " ++ info.name);
}

fn findField(comptime info: TypeInfo, comptime name: []const u8) ?FieldInfo {
    for (info.fields) |f| {
        if (std.mem.eql(u8, f.name, name) or std.mem.eql(u8, f.column_name, name)) return f;
    }
    return null;
}

fn pkZigType(comptime ti: TypeInfo) type {
    for (ti.fields) |f| {
        if (std.mem.eql(u8, f.name, ti.pk_field)) {
            return if (f.optional) ?f.zig_type else f.zig_type;
        }
    }
    @compileError("Primary key field not found: " ++ ti.pk_field ++ " on " ++ ti.name);
}

fn edgeTargetPkType(comptime infos: []const TypeInfo, comptime source_info: TypeInfo, comptime edge_name: []const u8) type {
    const edge = findEdgeInfo(source_info, edge_name);
    const target_info = edgeTargetInfo(infos, source_info, edge);
    return pkZigType(target_info);
}

fn pkToSqlValue(comptime PkT: type, v: PkT) sql.Value {
    return if (PkT == i64) .{ .int = v } else .{ .string = v };
}

/// A deferred edge write registered on an Update builder. `ids` is owned by
/// the builder (allocated in `UpdateBuilder` and freed in `deinit`; any string
/// payloads live in `owned_strings`).
const EdgeAction = struct {
    op: EdgeOp,
    edge_name: []const u8,
    ids: []const sql.Value,
};

const EdgeOp = enum {
    /// M2M: insert junction rows.
    add_ids,
    /// M2M: delete the given junction rows.
    remove_ids,
    /// O2M/O2O: point the given target rows at the matched source.
    set_ids,
    /// M2M: delete all junction rows of the matched sources.
    /// O2M/O2O: NULL the FK of target rows pointing at the matched sources.
    clear,
};

/// Build the idempotent junction insert for one target id:
///   INSERT OR IGNORE / INSERT IGNORE / INSERT
///   INTO <junction> (<source_col>, <target_col>)
///   SELECT <source_pk>, <target_id> FROM <source_table> WHERE <preds>
///
/// The source ids come from the WHERE subquery, so the statement never
/// pre-SELECTs ids or builds an IN list (no read-then-write race, no
/// parameter-count ceiling). PostgreSQL has no ignore prefix, so the
/// `ON CONFLICT DO NOTHING` clause is appended there.
fn buildM2MAddQuery(
    allocator: std.mem.Allocator,
    dialect: Dialect,
    step: graph_step.Step,
    source_table: []const u8,
    target_id: sql.Value,
    preds: []const sql.Predicate,
) !sql.OwnedQuery {
    var ib = try sql.InsertBuilder.initCapacity(allocator, dialect, step.edge_table);
    defer ib.deinit();
    ib.or_ignore = true;
    _ = try ib.columns(&.{ step.sourcePK(), step.targetPK() });
    var items = [_]sql.SelectItem{
        .{ .column = step.from_column },
        .{ .value = target_id },
    };
    _ = try ib.fromSelect(source_table, &items, preds);
    var q = try ib.takeQuery();
    errdefer q.deinit();
    if (dialect.kind() == .postgres) {
        const full = try allocator.print("{s} ON CONFLICT DO NOTHING", .{q.sql});
        allocator.free(q.sql);
        q.sql = full;
    }
    return q;
}

/// DELETE the given target ids from the junction for every matched source.
fn buildM2MRemoveQuery(
    allocator: std.mem.Allocator,
    dialect: Dialect,
    step: graph_step.Step,
    source_table: []const u8,
    ids: []const sql.Value,
    preds: []const sql.Predicate,
) !sql.OwnedQuery {
    var db = try sql.DeleteBuilder.initCapacity(allocator, dialect, step.edge_table);
    defer db.deinit();
    _ = try db.where(sql.In(step.targetPK(), ids));
    _ = try db.where(sql.InSelect(step.sourcePK(), source_table, step.from_column, preds));
    return db.takeQuery();
}

/// DELETE every junction row whose source is matched by the update predicate.
fn buildM2MClearQuery(
    allocator: std.mem.Allocator,
    dialect: Dialect,
    step: graph_step.Step,
    source_table: []const u8,
    preds: []const sql.Predicate,
) !sql.OwnedQuery {
    var db = try sql.DeleteBuilder.initCapacity(allocator, dialect, step.edge_table);
    defer db.deinit();
    _ = try db.where(sql.InSelect(step.sourcePK(), source_table, step.from_column, preds));
    return db.takeQuery();
}

/// NULL the FK of every target row pointing at a matched source, constrained
/// by `target_preds` (soft-delete + target privacy policy + target interceptors
/// from `appendTargetScopePreds`).
fn buildTargetDetachQuery(
    allocator: std.mem.Allocator,
    dialect: Dialect,
    step: graph_step.Step,
    source_table: []const u8,
    target_preds: []const sql.Predicate,
    preds: []const sql.Predicate,
) !sql.OwnedQuery {
    var ub = try sql.UpdateBuilder.initCapacity(allocator, dialect, step.to_table);
    defer ub.deinit();
    _ = try ub.set(step.edge_columns[0], .null);
    _ = try ub.where(sql.InSelect(step.edge_columns[0], source_table, step.from_column, preds));
    for (target_preds) |tp| _ = try ub.where(tp);
    return ub.takeQuery();
}

/// Point the given target ids at the matched source:
///   UPDATE <target> SET <fk> = (SELECT <source_pk> FROM <source> WHERE <preds>)
///   WHERE <target_pk> IN (<ids>) AND <target_preds>
///
/// The scalar subquery must resolve to exactly one source row; O2M/O2O `Set`
/// is therefore scoped to a single source (ent parity with UpdateOne).
/// `target_preds` enforces the target table's soft-delete, privacy policy, and
/// query interceptors so a tenant cannot hijack another tenant's child rows.
fn buildTargetAttachQuery(
    allocator: std.mem.Allocator,
    dialect: Dialect,
    step: graph_step.Step,
    source_table: []const u8,
    target_preds: []const sql.Predicate,
    ids: []const sql.Value,
    preds: []const sql.Predicate,
) !sql.OwnedQuery {
    var ub = try sql.UpdateBuilder.initCapacity(allocator, dialect, step.to_table);
    defer ub.deinit();
    _ = try ub.setSubquery(step.edge_columns[0], source_table, step.from_column, preds);
    _ = try ub.where(sql.In(step.to_column, ids));
    for (target_preds) |tp| _ = try ub.where(tp);
    return ub.takeQuery();
}

/// Same as `buildTargetDetachQuery` but binds the already-snapshotted
/// `matched_pks` directly, avoiding `FROM <source>` subqueries (which MySQL
/// rejects with ERROR 1093 on self-referencing O2M/O2O edges).
fn buildTargetDetachQueryByPKs(
    allocator: std.mem.Allocator,
    dialect: Dialect,
    step: graph_step.Step,
    target_preds: []const sql.Predicate,
    matched_pks: []const sql.Value,
) !sql.OwnedQuery {
    var ub = try sql.UpdateBuilder.initCapacity(allocator, dialect, step.to_table);
    defer ub.deinit();
    _ = try ub.set(step.edge_columns[0], .null);
    _ = try ub.where(sql.In(step.edge_columns[0], matched_pks));
    for (target_preds) |tp| _ = try ub.where(tp);
    return ub.takeQuery();
}

/// Same as `buildTargetAttachQuery` but binds the single matched source PK
/// directly, avoiding `FROM <source>` subqueries (MySQL ERROR 1093 on
/// self-referencing edges) and rejecting multi-row attaches with `NotSingular`.
fn buildTargetAttachQueryByPKs(
    allocator: std.mem.Allocator,
    dialect: Dialect,
    step: graph_step.Step,
    target_preds: []const sql.Predicate,
    ids: []const sql.Value,
    matched_pks: []const sql.Value,
) !sql.OwnedQuery {
    if (matched_pks.len != 1) return error.NotSingular;
    var ub = try sql.UpdateBuilder.initCapacity(allocator, dialect, step.to_table);
    defer ub.deinit();
    _ = try ub.set(step.edge_columns[0], matched_pks[0]);
    _ = try ub.where(sql.In(step.to_column, ids));
    for (target_preds) |tp| _ = try ub.where(tp);
    return ub.takeQuery();
}

/// The contract the three *singleton* entry points share — `SaveOne` /
/// `ExecOne` / `ForceExecOne` — is "the statement moved exactly one row".
///
/// `NotFound` and `NotSingular` are both claims about a count, so a driver
/// that never obtained one has to be told apart from one that counted zero:
/// `rows_affected == 0` is a placeholder in the first case and "nothing
/// matched" in the second, and reporting the placeholder as `NotFound` tells
/// the caller a row is missing when the driver never said so. `Save`/`Exec`
/// keep the placeholder — their `usize` return has no room to say otherwise —
/// which is exactly why the flag has to be read here, before the number.
fn requireExactlyOne(res: sql_driver.Result) error{ RowsAffectedUnknown, NotFound, NotSingular }!void {
    if (!res.rows_affected_known) return error.RowsAffectedUnknown;
    if (res.rows_affected == 0) return error.NotFound;
    if (res.rows_affected > 1) return error.NotSingular;
}

/// Generate an Update builder for an entity.
///
/// Edge writes (`AddEdgeIDs` / `RemoveEdgeIDs` / `SetEdgeIDs` / `ClearEdge`)
/// are deferred and executed by `Save` in registration order, after the main
/// UPDATE. They are scoped by the *same* source predicate set the UPDATE uses
/// (caller `Where` + privacy filters + interceptor predicates), expressed as
/// an `IN (SELECT …)` subquery so no ids are read out first. On a
/// pool/transaction client they run on the same connection/transaction, but
/// atomicity across the main UPDATE plus the edge statements requires the
/// caller to wrap the work in `beginTx`.
pub fn UpdateBuilder(comptime infos: []const TypeInfo, comptime info: TypeInfo) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        driver: sql_driver.Driver,
        values: std.array_list.Managed(FieldValue),
        expr_values: std.array_list.Managed(FieldExpr),
        predicates: std.array_list.Managed(sql.Predicate),
        /// The strings this builder allocated and therefore owns: a JSON
        /// document serialized for a `JSON` field, and a `field.Vector`'s
        /// `[a,b,c]` text form. A `.string` value *not* on this list borrows
        /// from the caller.
        owned_strings: std.array_list.Managed([]const u8),
        edge_actions: std.array_list.Managed(EdgeAction),
        hooks: []const Hook,
        privacy_ctx: ?privacy.PrivacyContext = null,
        /// Shared interceptor chain borrowed from the entity client.
        interceptors: ?*intercept.InterceptorChain = null,
        modify_ctx: ?*anyopaque = null,
        modify_fn: ?UpdateModifyFn = null,
        logger: Logger = .{},
        timeout_ms: ?u32 = null,
        execution_context: sql_driver.ExecutionContext = .{},

        pub fn init(allocator: std.mem.Allocator, driver: sql_driver.Driver, hooks: []const Hook, privacy_ctx: ?privacy.PrivacyContext) Self {
            return .{
                .allocator = allocator,
                .driver = driver,
                .hooks = hooks,
                .privacy_ctx = privacy_ctx,
                .values = std.array_list.Managed(FieldValue).init(allocator),
                .expr_values = std.array_list.Managed(FieldExpr).init(allocator),
                .predicates = std.array_list.Managed(sql.Predicate).init(allocator),
                .owned_strings = std.array_list.Managed([]const u8).init(allocator),
                .edge_actions = std.array_list.Managed(EdgeAction).init(allocator),
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.owned_strings.items) |s| self.allocator.free(s);
            self.owned_strings.deinit();
            self.values.deinit();
            for (self.expr_values.items) |fe| {
                self.allocator.free(fe.expr);
                self.allocator.free(fe.args);
            }
            self.expr_values.deinit();
            self.predicates.deinit();
            for (self.edge_actions.items) |ea| {
                if (ea.ids.len > 0) self.allocator.free(ea.ids);
            }
            self.edge_actions.deinit();
        }

        /// Set a column to an expression with bound parameters, e.g. atomic
        /// stock decrement: `setExprArgs("stock", "stock - ?", &.{ .{ .int = n } })`.
        pub fn setExprArgs(self: *Self, comptime field_name: []const u8, expr: []const u8, args: []const sql.Value) !*Self {
            comptime {
                var found = false;
                for (info.fields) |f| {
                    if (std.mem.eql(u8, f.name, field_name)) {
                        if (f.immutable) @compileError("Field is immutable: " ++ field_name);
                        found = true;
                        break;
                    }
                }
                if (!found) @compileError("Unknown field: " ++ field_name);
            }
            const expr_copy = try self.allocator.dupe(u8, expr);
            errdefer self.allocator.free(expr_copy);
            const args_copy = try self.allocator.dupe(sql.Value, args);
            errdefer self.allocator.free(args_copy);
            try self.expr_values.append(.{
                .name = field_name,
                .expr = expr_copy,
                .args = args_copy,
            });
            return self;
        }

        /// Set a column to a parameter-free SQL expression (`UPPER(name)`,
        /// `version + 1`). Prefer `setExprArgs` when the expression needs
        /// bound values.
        pub fn setExpr(self: *Self, comptime field_name: []const u8, expr: []const u8) !*Self {
            return self.setExprArgs(field_name, expr, &.{});
        }

        /// ent `Update.Modify`: mutate the assembled `*sql.UpdateBuilder`
        /// (extra `setExpr` / `setSubquery`, extra WHERE, multi-table
        /// `as`/`join`). Runs after privacy / interceptor / audit columns are
        /// applied. Shrinking `wheres` → `error.ModifyRemovedPredicates`.
        /// Multi-table UPDATEs use `b.as(…)` + `b.join(…)` (MySQL JOIN /
        /// PostgreSQL·SQLite FROM); exotic shapes still go through
        /// `driver.exec`.
        pub fn Modify(self: *Self, ctx: ?*anyopaque, modify_fn: UpdateModifyFn) *Self {
            self.modify_ctx = ctx;
            self.modify_fn = modify_fn;
            return self;
        }

        fn applyModify(self: *Self, builder: *sql.UpdateBuilder) error{ OutOfMemory, ModifyRemovedPredicates, ModifyFailed }!void {
            const f = self.modify_fn orelse return;
            const where_len = builder.wheres.items.len;
            const qual_len = builder.qualified_wheres.items.len;
            f(self.modify_ctx, builder) catch |err| {
                return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.ModifyFailed,
                };
            };
            if (builder.wheres.items.len < where_len or builder.qualified_wheres.items.len < qual_len)
                return error.ModifyRemovedPredicates;
        }

        /// Set a per-query timeout in milliseconds. The deadline is computed
        /// immediately before execution and passed to the driver.
        pub fn withTimeout(self: *Self, ms: u32) *Self {
            self.timeout_ms = ms;
            return self;
        }

        /// Attach per-request statement accounting (`sql_driver.QueryStats`)
        /// to this builder's execution context. Statements executed by a pooled
        /// driver (including a `Lease` / pooled transaction) update the counters
        /// in place; read them once the request finishes.
        pub fn withStats(self: *Self, stats: *sql_driver.QueryStats) *Self {
            self.execution_context.stats = stats;
            return self;
        }

        fn ensureDeadline(self: *Self) void {
            if (self.timeout_ms) |ms| {
                self.execution_context.deadline_ns = sql_driver.monotonicNs() + @as(i64, ms) * std.time.ns_per_ms;
            }
        }

        /// Set a field value dynamically (no compile-time checking).
        pub fn set(self: *Self, field_name: []const u8, value: sql.Value) !*Self {
            try self.values.append(.{ .name = field_name, .value = value });
            return self;
        }

        /// Set a field value with compile-time name and type checking.
        ///
        /// The accepted shapes are decided by `codegen.field_value` and pinned
        /// in both directions by its tests: `Int` ← `i64`/`comptime_int`,
        /// `Float` ← `f64`/`comptime_float`, `Bool` ← `bool`, string-ish fields
        /// ← `[]const u8` or a string literal, `JSON` ← the field's own Zig
        /// type (or `std.json.Value` for `field.JSONValue`), `Optional(T)` ← a
        /// bare value for `T`, an `?T`, or a bare `null` literal. A wrong pair is a `@compileError`
        /// naming the field and both types.
        pub fn setFieldValue(self: *Self, comptime field_name: []const u8, value: anytype) !*Self {
            comptime var needs_json = false;
            // See `CreateBuilder.setFieldValue`: the field's *logical* type
            // picks the `sql.Value` tag, and a `field.Vector` value is encoded
            // (with its dimension check) rather than passed through.
            comptime var logical_type: @TypeOf(info.fields[0].field_type) = undefined;
            comptime var vector_dims: ?usize = null;
            comptime {
                var found = false;
                for (info.fields) |f| {
                    if (std.mem.eql(u8, f.name, field_name)) {
                        const Expected = if (f.optional) ?f.zig_type else f.zig_type;
                        const Actual = @TypeOf(value);
                        if (!field_value.accepts(Expected, Actual)) {
                            @compileError("Type mismatch for field '" ++ field_name ++ "': expected " ++ @typeName(Expected) ++ ", got " ++ @typeName(Actual));
                        }
                        if (f.field_type == .json and f.zig_type != []const u8 and f.zig_type != []u8) {
                            needs_json = true;
                        }
                        if (f.immutable) @compileError("Field is immutable: " ++ field_name);
                        logical_type = f.field_type;
                        vector_dims = f.vector_dims;
                        found = true;
                        break;
                    }
                }
                if (!found) @compileError("Unknown field: " ++ field_name);
            }

            if (comptime needs_json) {
                const json_opt = try field_value.jsonTextAlloc(self.allocator, value);
                if (json_opt) |json_str| {
                    // See `CreateBuilder.setFieldValue`: the guard covers the append
                    // only, and the block disarms it once ownership moved.
                    {
                        errdefer self.allocator.free(json_str);
                        try self.owned_strings.append(json_str);
                    }
                    return try self.set(field_name, .{ .string = json_str });
                }
                return try self.set(field_name, .null);
            }

            if (comptime logical_type == .vector) {
                const text = try field_value.vectorTextAlloc(self.allocator, value, vector_dims orelse 0);
                if (text) |t| {
                    {
                        errdefer self.allocator.free(t);
                        try self.owned_strings.append(t);
                    }
                    return try self.set(field_name, .{ .string = t });
                }
                return try self.set(field_name, .null);
            }

            return try self.set(field_name, field_value.toSqlValue(logical_type, value));
        }

        /// Set several column fields from a struct value in one call.
        ///
        /// Accepts an anonymous struct literal or a named struct whose field
        /// names are entity field names; each field goes through
        /// `setFieldValue`, so compile-time name/type checks, immutable-field
        /// rejection, JSON/vector encoding and owned-string cleanup match.
        /// Fields apply in struct declaration order; an empty struct is a no-op.
        /// On error, fields already applied remain (discard/deinit the builder
        /// on error). Expressions use `setExpr`/`setExprArgs`/`Modify`; edges
        /// use the edge methods.
        pub fn setFields(self: *Self, fields: anytype) !void {
            try builder_util.setFields(self, fields);
        }

        /// Add predicates for WHERE clause.
        /// Add predicates to the WHERE clause.
        ///
        /// Accepts a single `sql.Predicate`, a tuple/array/slice of them, or a
        /// pointer to any of those (`&.{ … }` is the common literal form). The
        /// full shape table lives on `sql.appendPredicates`, which is the one
        /// implementation all builders delegate to.
        pub fn Where(self: *Self, predicates: anytype) !*Self {
            try sql.appendPredicates(&self.predicates, predicates, "UpdateBuilder.Where");
            return self;
        }

        // ------------------------------------------------------------------
        // Edge writes
        // ------------------------------------------------------------------
        //
        // These methods register deferred statements that `Save` runs after
        // the main UPDATE, scoped to the source rows the UPDATE matched. The
        // per-edge methods are generated at comptime from `info.edges`.
        //
        // A `from` edge (the FK lives on *this* row) has no method here: set
        // the FK column directly with `setFieldValue` — an UPDATE on the row
        // already expresses detach/attach for it.

        fn dupeEdgeIds(self: *Self, comptime PkT: type, ids: []const PkT) ![]const sql.Value {
            if (ids.len == 0) return &.{};
            const vals = try self.allocator.alloc(sql.Value, ids.len);
            errdefer self.allocator.free(vals);
            for (ids, 0..) |id, i| {
                if (comptime PkT == i64) {
                    vals[i] = pkToSqlValue(PkT, id);
                } else {
                    const duped = try self.allocator.dupe(u8, id);
                    {
                        errdefer self.allocator.free(duped);
                        try self.owned_strings.append(duped);
                    }
                    vals[i] = pkToSqlValue(PkT, duped);
                }
            }
            return vals;
        }

        /// M2M: add junction rows linking every matched source to each target
        /// id. Idempotent — a repeat add is a no-op (INSERT OR IGNORE /
        /// INSERT IGNORE / ON CONFLICT DO NOTHING). Empty `ids` is a no-op.
        pub fn AddEdgeIDs(self: *Self, comptime edge_name: []const u8, ids: []const edgeTargetPkType(infos, info, edge_name)) !*Self {
            comptime {
                const edge = findEdgeInfo(info, edge_name);
                if (edge.immutable) @compileError("Edge is immutable: " ++ edge_name);
                if (edge.relation != .m2m) {
                    @compileError("AddEdgeIDs requires an M2M edge (junction/through table): " ++ edge_name ++ " on " ++ info.name ++ ". A m2o/o2o edge is a single column on one of the two rows — use SetEdgeIDs (or ClearEdge) instead.");
                }
            }
            const TargetPkT = comptime edgeTargetPkType(infos, info, edge_name);
            const vals = try self.dupeEdgeIds(TargetPkT, ids);
            {
                errdefer if (vals.len > 0) self.allocator.free(vals);
                try self.edge_actions.append(.{ .op = .add_ids, .edge_name = edge_name, .ids = vals });
            }
            return self;
        }

        /// M2M: delete junction rows linking every matched source to the
        /// given target ids. Empty `ids` is a no-op.
        pub fn RemoveEdgeIDs(self: *Self, comptime edge_name: []const u8, ids: []const edgeTargetPkType(infos, info, edge_name)) !*Self {
            comptime {
                const edge = findEdgeInfo(info, edge_name);
                if (edge.immutable) @compileError("Edge is immutable: " ++ edge_name);
                if (edge.relation != .m2m) {
                    @compileError("RemoveEdgeIDs requires an M2M edge (junction/through table): " ++ edge_name ++ " on " ++ info.name ++ ". A m2o/o2o edge is a single column on one of the two rows — use SetEdgeIDs (or ClearEdge) instead.");
                }
            }
            const TargetPkT = comptime edgeTargetPkType(infos, info, edge_name);
            const vals = try self.dupeEdgeIds(TargetPkT, ids);
            {
                errdefer if (vals.len > 0) self.allocator.free(vals);
                try self.edge_actions.append(.{ .op = .remove_ids, .edge_name = edge_name, .ids = vals });
            }
            return self;
        }

        /// O2M/O2O (FK in the target table): point the given target ids at the
        /// matched source, detaching them from their previous owner first.
        /// Replace semantics: an empty `ids` clears the association, like
        /// `ClearEdge`.
        ///
        /// The update predicate must match exactly one source row — the attach
        /// statement resolves the source id with a scalar subquery, so a
        /// multi-row source set is rejected by PostgreSQL/MySQL rather than
        /// silently picking one (ent UpdateOne parity for bulk Update).
        /// M2O/O2O `From` edge (FK on **this** row): the association is a column
        /// of the row being updated, so the write joins the UPDATE's own `SET`
        /// clause — one statement, one predicate, one transaction, and the
        /// interceptor/privacy scope applies to it like any other field.
        /// At most one id is meaningful; an empty `ids` writes NULL and needs a
        /// nullable FK (`error.EdgeNotDetachable` otherwise — `ClearEdge`
        /// rejects it at compile time instead).
        ///
        /// More than one id is `error.TooManyEdgeTargets`, **from this call**
        /// rather than from `Save` — a `From` edge points at a single row, so
        /// the argument itself is wrong.
        pub fn SetEdgeIDs(self: *Self, comptime edge_name: []const u8, ids: []const edgeTargetPkType(infos, info, edge_name)) !*Self {
            const edge = comptime findEdgeInfo(info, edge_name);
            const TargetPkT = comptime edgeTargetPkType(infos, info, edge_name);
            comptime {
                if (edge.immutable) @compileError("Edge is immutable: " ++ edge_name);
                if (edge.kind == .to and (edge.relation == .o2m or edge.relation == .o2o)) {
                    checkDetachableFK(edge);
                } else if (!(edge.kind == .from and (edge.relation == .m2o or edge.relation == .o2o))) {
                    @compileError("SetEdgeIDs requires an edge that owns a foreign key — a To o2m/o2o edge (FK in the target) or a From m2o/o2o edge (FK on this row): " ++ edge_name ++ " on " ++ info.name);
                }
            }
            if (comptime edge.kind == .from) {
                if (ids.len > 1) return error.TooManyEdgeTargets;
                const fk_field = comptime selfOwningFKField(edge);
                if (ids.len == 0) {
                    if (comptime !selfOwningFKIsNullable(edge)) return error.EdgeNotDetachable;
                    _ = try self.set(fk_field, .null);
                } else {
                    if (comptime TargetPkT == i64) {
                        _ = try self.set(fk_field, pkToSqlValue(TargetPkT, ids[0]));
                    } else {
                        const duped = try self.allocator.dupe(u8, ids[0]);
                        {
                            errdefer self.allocator.free(duped);
                            try self.owned_strings.append(duped);
                        }
                        _ = try self.set(fk_field, pkToSqlValue(TargetPkT, duped));
                    }
                }
                return self;
            }
            const vals = try self.dupeEdgeIds(TargetPkT, ids);
            {
                errdefer if (vals.len > 0) self.allocator.free(vals);
                try self.edge_actions.append(.{ .op = .set_ids, .edge_name = edge_name, .ids = vals });
            }
            return self;
        }

        /// M2M: delete every junction row of the matched sources.
        /// O2M/O2O: NULL the FK of target rows pointing at the matched sources.
        ///
        /// With no `Where` predicate this affects every source row, matching
        /// ent's bulk `Clear` semantics.
        pub fn ClearEdge(self: *Self, comptime edge_name: []const u8) !*Self {
            comptime {
                const edge = findEdgeInfo(info, edge_name);
                if (edge.immutable) @compileError("Edge is immutable: " ++ edge_name);
                const writable = edge.relation == .m2m or
                    (edge.kind == .to and (edge.relation == .o2m or edge.relation == .o2o)) or
                    (edge.kind == .from and (edge.relation == .m2o or edge.relation == .o2o));
                if (!writable) {
                    @compileError("ClearEdge supports M2M, To o2m/o2o and From m2o/o2o edges: " ++ edge_name ++ " on " ++ info.name);
                }
                if (edge.relation != .m2m) checkDetachableFK(edge);
            }
            if (comptime findEdgeInfo(info, edge_name).kind == .from) {
                // FK on this row: NULL it in the UPDATE's own SET clause.
                _ = try self.set(selfOwningFKField(findEdgeInfo(info, edge_name)), .null);
                return self;
            }
            try self.edge_actions.append(.{ .op = .clear, .edge_name = edge_name, .ids = &.{} });
            return self;
        }

        /// Compile-time guard: detaching needs a nullable FK column — on the
        /// target for a `To` edge, on this row for a `From` edge.
        fn checkDetachableFK(comptime edge: EdgeInfo) void {
            const target_info = comptime edgeTargetInfo(infos, info, edge);
            const step = comptime buildEdgeStep(edge, info, target_info);
            const fk_col = step.edge_columns[0];
            const owner_info = if (edge.kind == .from) info else target_info;
            const field_opt: ?FieldInfo = comptime blk: {
                for (owner_info.fields) |f| {
                    if (std.mem.eql(u8, f.column_name, fk_col)) break :blk f;
                }
                break :blk findField(owner_info, fk_col);
            };
            if (field_opt) |f| {
                if (!f.optional and !f.nillable) {
                    @compileError("Edge FK column '" ++ fk_col ++ "' on " ++ owner_info.name ++ " is NOT NULL; detaching requires a nullable FK");
                }
            }
        }

        /// The logical FK field name on **this** entity for a `From` edge.
        /// `step.edge_columns[0]` carries the physical `StorageKey` column
        /// name, so resolving back to `f.name` (matching `column_name` first)
        /// prevents double `columnName` mapping when `self.set` writes it.
        fn selfOwningFKField(comptime edge: EdgeInfo) []const u8 {
            return comptime blk: {
                const target_info = edgeTargetInfo(infos, info, edge);
                const step = buildEdgeStep(edge, info, target_info);
                for (info.fields) |f| {
                    if (std.mem.eql(u8, f.column_name, step.edge_columns[0])) break :blk f.name;
                }
                if (findField(info, step.edge_columns[0])) |f| break :blk f.name;
                break :blk step.edge_columns[0];
            };
        }

        /// Whether the FK column a `From` edge writes can hold NULL.
        fn selfOwningFKIsNullable(comptime edge: EdgeInfo) bool {
            const f = comptime findField(info, selfOwningFKField(edge)) orelse return false;
            return f.optional or f.nillable;
        }

        /// Run every registered edge write, in registration order, scoped to
        /// `source_preds` (the PKs snapshotted before the main UPDATE ran so
        /// mutating a WHERE column or optimistic locking / Modify cannot drop
        /// matched rows). Soft-deleted targets are excluded from O2M/O2O FK
        /// writes; M2M junction rows are skipped for trashed targets by the
        /// read paths, not by the write.
        fn execEdgeActions(self: *Self, source_preds: []const sql.Predicate, matched_pks: []const sql.Value) SaveError!void {
            if (self.edge_actions.items.len == 0) return;
            const dialect = self.driver.dialect();
            inline for (info.edges) |edge| {
                if (comptime edge.relation == .m2m) {
                    const target_info = comptime edgeTargetInfo(infos, info, edge);
                    const step = comptime buildEdgeStep(edge, info, target_info);
                    for (self.edge_actions.items) |action| {
                        if (!std.mem.eql(u8, action.edge_name, edge.name)) continue;
                        switch (action.op) {
                            .add_ids => for (action.ids) |target_id| {
                                var q = buildM2MAddQuery(self.allocator, dialect, step, info.table_name, target_id, source_preds) catch |err| return mapBuildError(err);
                                defer q.deinit();
                                self.ensureDeadline();
                                _ = try self.driver.execCtx(&self.execution_context, q.sql, q.args);
                            },
                            .remove_ids => {
                                if (action.ids.len == 0) continue;
                                var q = buildM2MRemoveQuery(self.allocator, dialect, step, info.table_name, action.ids, source_preds) catch |err| return mapBuildError(err);
                                defer q.deinit();
                                self.ensureDeadline();
                                _ = try self.driver.execCtx(&self.execution_context, q.sql, q.args);
                            },
                            .clear => {
                                var q = buildM2MClearQuery(self.allocator, dialect, step, info.table_name, source_preds) catch |err| return mapBuildError(err);
                                defer q.deinit();
                                self.ensureDeadline();
                                _ = try self.driver.execCtx(&self.execution_context, q.sql, q.args);
                            },
                            .set_ids => unreachable,
                        }
                    }
                } else if (comptime edge.kind == .to and (edge.relation == .o2m or edge.relation == .o2o)) {
                    const target_info = comptime edgeTargetInfo(infos, info, edge);
                    const step = comptime buildEdgeStep(edge, info, target_info);
                    var target_preds = std.ArrayListUnmanaged(sql.Predicate).empty;
                    defer target_preds.deinit(self.allocator);
                    var target_scoped = false;
                    for (self.edge_actions.items) |action| {
                        if (!std.mem.eql(u8, action.edge_name, edge.name)) continue;
                        if (!target_scoped) {
                            try appendTargetScopePreds(
                                target_info,
                                &target_preds,
                                self.allocator,
                                self.privacy_ctx,
                                self.interceptors,
                                false,
                                .update,
                            );
                            target_scoped = true;
                        }
                        switch (action.op) {
                            .set_ids => {
                                {
                                    var dq = buildTargetDetachQueryByPKs(self.allocator, dialect, step, target_preds.items, matched_pks) catch |err| return mapBuildError(err);
                                    defer dq.deinit();
                                    self.ensureDeadline();
                                    _ = try self.driver.execCtx(&self.execution_context, dq.sql, dq.args);
                                }
                                if (action.ids.len == 0) continue;
                                var aq = buildTargetAttachQueryByPKs(self.allocator, dialect, step, target_preds.items, action.ids, matched_pks) catch |err| switch (err) {
                                    error.NotSingular => return error.ValidationFailed,
                                    else => return mapBuildError(err),
                                };
                                defer aq.deinit();
                                self.ensureDeadline();
                                _ = try self.driver.execCtx(&self.execution_context, aq.sql, aq.args);
                            },
                            .clear => {
                                var q = buildTargetDetachQueryByPKs(self.allocator, dialect, step, target_preds.items, matched_pks) catch |err| return mapBuildError(err);
                                defer q.deinit();
                                self.ensureDeadline();
                                _ = try self.driver.execCtx(&self.execution_context, q.sql, q.args);
                            },
                            .add_ids, .remove_ids => unreachable,
                        }
                    }
                }
            }
        }

        /// Snapshot the primary keys matched by `builder`'s final WHERE/JOIN
        /// clauses before executing the main UPDATE so `execEdgeActions` acts
        /// on the exact updated rows even when a WHERE column is mutated or
        /// optimistic locking / `Modify` narrows the match set.
        fn fetchMatchedPKs(self: *Self, builder: *const sql.UpdateBuilder) SaveError!std.ArrayListUnmanaged(sql.Value) {
            const pk_col = comptime pkColumn(info);
            const pk_field_info = comptime findField(info, info.pk_field).?;
            const is_int_pk = comptime pk_field_info.zig_type == i64;
            const src_qual: ?[]const u8 = if (builder.joins.items.len > 0) (builder.alias orelse info.table_name) else null;

            var sel = try sql.Select(self.allocator, self.driver.dialect(), &.{.{
                .table = src_qual,
                .name = pk_col,
            }});
            defer sel.deinit();
            if (builder.joins.items.len > 0) {
                _ = sel.setDistinct(true);
            }

            var tbl = sql.Table(info.table_name);
            tbl.alias = builder.alias;
            _ = sel.from(tbl);
            for (builder.joins.items) |j| _ = try sel.join(j);
            for (builder.wheres.items) |p| _ = try sel.where(p);
            for (builder.qualified_wheres.items) |qp| _ = try sel.whereQualified(qp.pred, qp.qualifier);

            var sq = sel.takeQuery() catch |err| return mapBuildError(err);
            defer sq.deinit();

            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, sq.sql, sq.args);
            defer rows.deinit();

            var pks: std.ArrayListUnmanaged(sql.Value) = .empty;
            errdefer {
                for (pks.items) |v| {
                    if (v == .string) self.allocator.free(v.string);
                }
                pks.deinit(self.allocator);
            }
            while (rows.next()) |row| {
                const v: sql.Value = if (comptime is_int_pk)
                    .{ .int = row.getInt(0) orelse return error.DriverFailed }
                else blk: {
                    const s = row.getText(0) orelse return error.DriverFailed;
                    const duped = try self.allocator.dupe(u8, s);
                    break :blk .{ .string = duped };
                };
                {
                    errdefer if (v == .string) self.allocator.free(v.string);
                    try pks.append(self.allocator, v);
                }
            }
            if (rows.nextError()) |err| return err;
            return pks;
        }

        /// Count rows matching `builder`'s final WHERE/JOIN scope. Used on
        /// MySQL when `SaveOne` sees `rows_affected == 0` (MySQL reports
        /// *changed* rather than *matched* rows, so idempotent updates return 0
        /// even when the row exists). Uses `COUNT(DISTINCT root.pk)` when
        /// JOINs are present so a 1:N join does not inflate the root-row count.
        fn fetchMatchedCount(self: *Self, builder: *const sql.UpdateBuilder) SaveError!usize {
            const dialect = self.driver.dialect();
            const count_expr_owned: ?[]u8 = if (builder.joins.items.len > 0) blk: {
                const root_qual = builder.alias orelse info.table_name;
                var qroot_buf: [128]u8 = undefined;
                var qpk_buf: [128]u8 = undefined;
                const qroot = dialect.quoteIdent(&qroot_buf, root_qual) catch |err| return mapBuildError(err);
                const qpk = dialect.quoteIdent(&qpk_buf, comptime pkColumn(info)) catch |err| return mapBuildError(err);
                break :blk try self.allocator.print("COUNT(DISTINCT {s}.{s})", .{ qroot, qpk });
            } else null;
            defer if (count_expr_owned) |e| self.allocator.free(e);

            var sel = try sql.Select(self.allocator, dialect, &.{sql.SelectExpr(count_expr_owned orelse "COUNT(*)", null)});
            defer sel.deinit();

            var tbl = sql.Table(info.table_name);
            tbl.alias = builder.alias;
            _ = sel.from(tbl);
            for (builder.joins.items) |j| _ = try sel.join(j);
            for (builder.wheres.items) |p| _ = try sel.where(p);
            for (builder.qualified_wheres.items) |qp| _ = try sel.whereQualified(qp.pred, qp.qualifier);

            var sq = sel.takeQuery() catch |err| return mapBuildError(err);
            defer sq.deinit();

            self.ensureDeadline();
            var rows = try self.driver.queryCtx(&self.execution_context, sq.sql, sq.args);
            defer rows.deinit();

            var count: usize = 0;
            if (rows.next()) |row| {
                const n = row.getInt(0) orelse return error.DriverFailed;
                if (n < 0) return error.DriverFailed;
                count = @intCast(n);
            }
            if (rows.nextError()) |err| return err;
            return count;
        }

        /// Run the interceptor chain (`.update`). Interceptor errors
        /// collapse to `error.InterceptFailed` to keep explicit error sets.
        fn runInterceptors(self: *Self, op: Op) error{InterceptFailed}!void {
            const chain = self.interceptors orelse return;
            var view = intercept.QueryView{
                .op = op,
                .table_name = info.table_name,
                .sink = self,
                .add_eq_fn = addEqPredicate,
            };
            chain.run(&view) catch return error.InterceptFailed;
        }

        /// QueryView sink: append `field_name = value` after validating the
        /// field against the entity schema (unknown fields are rejected).
        fn addEqPredicate(sink: *anyopaque, field_name: []const u8, value: sql.Value) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(sink));
            var found = false;
            inline for (info.fields) |f| {
                if (std.mem.eql(u8, f.name, field_name)) {
                    found = true;
                    break;
                }
            }
            if (!found) return error.UnknownField;
            try sql.appendEqUnlessPresent(&self.predicates, columnName(info, field_name), value);
        }

        const SaveError = sql_driver.Error || HookError || error{ PrivacyDenied, ImmutableField, ValidationFailed, InterceptFailed, NoFieldsToUpdate, ModifyRemovedPredicates, ModifyFailed };
        const SaveOneError = SaveError || error{ NotFound, NotSingular, RowsAffectedUnknown };

        /// Execute the UPDATE and return rows affected.
        ///
        /// `usize` has no room for "the driver obtained no count", so a write
        /// the driver could not count reads as `0` here — the placeholder
        /// `driver.Result` says such a driver answers. A caller that needs the
        /// two told apart uses `SaveOne`, which refuses an unknown count rather
        /// than reading it as `NotFound`.
        pub fn Save(self: *Self) SaveError!usize {
            return (try self.execUpdate(false)).rows_affected;
        }

        /// The UPDATE itself. `Save` reports only the count, but the singleton
        /// path also needs the "did the driver obtain one?" flag beside it, and
        /// `usize` folds that away. When `resolve_mysql_zero` is true (called
        /// by `SaveOne`), a MySQL `rows_affected == 0` on a non-version-locked
        /// statement checks the actual matched count (reusing `matched_pks` for
        /// edge-only updates, or running `COUNT(*)` under the same scope) so
        /// idempotent and edge-only `SaveOne` calls do not falsely report
        /// `error.NotFound`.
        fn execUpdate(self: *Self, comptime resolve_mysql_zero: bool) SaveError!sql_driver.Result {
            if (info.policy) |p| {
                var ctx = self.privacy_ctx orelse return error.PrivacyDenied;
                ctx.op = .update;
                const result = p.eval(ctx);
                if (result.decision == .deny) return error.PrivacyDenied;
                const filters = result.getFilters();
                for (filters) |opaque_ptr| {
                    const pred: *const sql.Predicate = @ptrCast(@alignCast(opaque_ptr));
                    try self.predicates.append(pred.*);
                }
            }
            try self.runInterceptors(.update);
            // Build mutated slice from field values for hook context.
            const mutated = try self.allocator.alloc(sql.Value, self.values.items.len);
            defer self.allocator.free(mutated);
            for (self.values.items, 0..) |fv, i| {
                mutated[i] = fv.value;
            }
            var hook_ctx = HookContext{
                .op = .update,
                .table_name = info.table_name,
                .mutated = mutated,
                .privacy = blk: {
                    var pc = self.privacy_ctx orelse privacy.PrivacyContext{};
                    pc.op = .update;
                    break :blk pc;
                },
            };
            try rthook.globalBefore(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .update) {
                    if (h.before) |f| try f(&hook_ctx);
                }
            }
            var after_hooks_fired = false;
            errdefer {
                if (!after_hooks_fired) {
                    rthook.globalAfter(&hook_ctx);
                    for (self.hooks) |h| {
                        if (h.op == .update) {
                            if (h.after) |f| f(&hook_ctx) catch |err| {
                                zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                            };
                        }
                    }
                }
            }

            for (self.values.items) |fv| {
                inline for (info.fields) |f| {
                    if (std.mem.eql(u8, f.name, fv.name) or std.mem.eql(u8, f.column_name, fv.name)) {
                        try validateSqlValue(f, fv.value);
                        if (f.immutable) return error.ImmutableField;
                    }
                }
            }
            fillAuditUser(info, self.privacy_ctx, &self.values, true);

            const version_field: ?FieldInfo = comptime blk: {
                for (info.fields) |f| {
                    if (f.is_version) break :blk f;
                }
                break :blk null;
            };

            // If the entity has a version field and the caller supplied its
            // current value, use it for optimistic locking.
            var version_old_value: ?sql.Value = null;
            if (version_field) |vf| {
                for (self.values.items) |fv| {
                    if (std.mem.eql(u8, fv.name, vf.name) or std.mem.eql(u8, fv.name, vf.column_name)) {
                        version_old_value = fv.value;
                        break;
                    }
                }
            }
            const version_locked = version_field != null and version_old_value != null;

            var builder = try sql.UpdateBuilder.initCapacity(self.allocator, self.driver.dialect(), info.table_name);
            defer builder.deinit();

            if (comptime info.soft_delete) {
                _ = try builder.where(sql.IsNull(comptime softDeleteColumn(info)));
            }

            var version_set_idx: ?usize = null;
            if (version_field) |vf| {
                if (version_locked) {
                    var qbuf: [128]u8 = undefined;
                    const qcol = self.driver.dialect().quoteIdent(&qbuf, vf.column_name) catch |err| return mapBuildError(err);
                    const expr = try self.allocator.print("{s} + 1", .{qcol});
                    defer self.allocator.free(expr);
                    version_set_idx = builder.sets.items.len;
                    _ = try builder.setExpr(vf.column_name, expr);
                }

                for (self.values.items) |fv| {
                    if (version_locked and (std.mem.eql(u8, fv.name, vf.name) or std.mem.eql(u8, fv.name, vf.column_name))) continue;
                    _ = try builder.set(columnName(info, fv.name), fv.value);
                }

                if (version_old_value) |v| {
                    _ = try builder.where(sql.EQ(vf.column_name, v));
                }
            } else {
                for (self.values.items) |fv| {
                    _ = try builder.set(columnName(info, fv.name), fv.value);
                }
            }

            // Auto-maintain updated_at (TimeMixin convention) unless the
            // caller set it explicitly (via `setFieldValue` or `setExpr*`).
            // Uses the field's physical `column_name` so `StorageKey` works.
            const updated_at_col: ?[]const u8 = comptime blk: {
                for (info.fields) |f| {
                    if (std.mem.eql(u8, f.name, "updated_at") and f.field_type == .time) break :blk f.column_name;
                }
                break :blk null;
            };
            if (comptime updated_at_col) |ua_col| {
                var explicit_updated_at = false;
                for (self.values.items) |fv| {
                    if (std.mem.eql(u8, fv.name, "updated_at") or std.mem.eql(u8, fv.name, ua_col)) {
                        explicit_updated_at = true;
                        break;
                    }
                }
                if (!explicit_updated_at) {
                    for (self.expr_values.items) |fe| {
                        if (std.mem.eql(u8, fe.name, "updated_at") or std.mem.eql(u8, fe.name, ua_col)) {
                            explicit_updated_at = true;
                            break;
                        }
                    }
                }
                if (!explicit_updated_at) {
                    _ = try builder.setExpr(ua_col, dialect_expr.nowSecs(self.driver.dialect()));
                }
            }

            for (self.expr_values.items) |fe| {
                _ = try builder.setExprArgs(columnName(info, fe.name), fe.expr, fe.args);
            }

            var has_scope: HasScopeBuf = .{};
            defer has_scope.deinit(self.allocator);
            for (self.predicates.items) |pred| {
                const scoped = try scopeHasNeighborsPred(infos, self.allocator, pred, &has_scope, self.privacy_ctx, self.interceptors);
                _ = try builder.where(scoped);
            }

            // After SET/WHERE assembly so Modify can append expressions (ent
            // `Update.Modify`) while the predicate-length guard still sees the
            // privacy/interceptor wheres. Empty-SET handling runs *after*
            // Modify so a callback-only `setExpr` is not rejected as
            // `NoFieldsToUpdate`.
            //
            // Record `pre_len` and `pre_sets_len` before Modify: if Modify
            // turns the statement into a multi-table JOIN, bare pre-injected
            // root predicates (`deleted_at`, `tenant_id`, `version`, caller
            // `Where`) — and on MySQL, bare pre-injected `SET` targets and the
            // optimistic-lock `version + 1` RHS — would be ambiguous with
            // joined tables unless qualified with the root alias / table name.
            var qual_set_cols: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (qual_set_cols.items) |s| self.allocator.free(s);
                qual_set_cols.deinit(self.allocator);
            }
            const pre_len = builder.wheres.items.len;
            const pre_sets_len = builder.sets.items.len;
            try self.applyModify(&builder);
            if (builder.joins.items.len > 0) {
                const root_qual = builder.alias orelse info.table_name;
                if (pre_len > 0) {
                    try builder.qualified_wheres.ensureUnusedCapacity(pre_len);
                    for (builder.wheres.items[0..pre_len]) |p| {
                        builder.qualified_wheres.appendAssumeCapacity(.{
                            .pred = p,
                            .qualifier = root_qual,
                        });
                    }
                    const rem = builder.wheres.items.len - pre_len;
                    if (rem > 0) {
                        std.mem.copyForwards(sql.Predicate, builder.wheres.items[0..rem], builder.wheres.items[pre_len..]);
                    }
                    builder.wheres.items.len = rem;
                }
                if (self.driver.dialect().kind() == .mysql) {
                    const set_limit = @min(pre_sets_len, builder.sets.items.len);
                    for (builder.sets.items[0..set_limit], 0..) |*s, idx| {
                        if (std.mem.indexOfScalar(u8, s.column, '.') == null) {
                            const qname = try self.allocator.print("{s}.{s}", .{ root_qual, s.column });
                            {
                                errdefer self.allocator.free(qname);
                                try qual_set_cols.append(self.allocator, qname);
                            }
                            s.column = qname;
                        }
                        if (version_set_idx != null and idx == version_set_idx.?) {
                            if (version_field) |vf| {
                                var qroot_buf: [128]u8 = undefined;
                                var qcol_buf: [128]u8 = undefined;
                                const qroot = self.driver.dialect().quoteIdent(&qroot_buf, root_qual) catch |err| return mapBuildError(err);
                                const qcol = self.driver.dialect().quoteIdent(&qcol_buf, vf.column_name) catch |err| return mapBuildError(err);
                                const new_expr = try self.allocator.print("{s}.{s} + 1", .{ qroot, qcol });
                                switch (s.set_value) {
                                    .expr => |old_expr| {
                                        self.allocator.free(old_expr);
                                        s.set_value = .{ .expr = new_expr };
                                    },
                                    else => self.allocator.free(new_expr),
                                }
                            }
                        }
                    }
                }
            }

            // A SET-less UPDATE is invalid SQL (`UPDATE t WHERE …`), and it used
            // to be exactly what an edge-only update produced — a prepare error
            // that said nothing about the cause. Decide here instead:
            //
            //   * nothing to set and nothing to do → a named error rather than
            //     a syntax error from the driver;
            //   * nothing to set but edge actions registered → the association
            //     change is the intent, so touch the matched rows with a
            //     primary-key self-assignment. That keeps one statement, keeps
            //     the before/after hooks meaningful, and keeps `rows_affected`
            //     meaning "rows the predicate matched" the way the rest of this
            //     file assumes (MySQL still reports *changed* rows, which is the
            //     documented caveat for every no-op update).
            //
            // The check sits after `fillAuditUser`, the `updated_at`/version
            // maintenance, and `Modify`, so an entity that contributes a column
            // there is not mistaken for empty.
            if (builder.sets.items.len == 0) {
                if (self.edge_actions.items.len == 0) return error.NoFieldsToUpdate;
                const pk = comptime pkColumn(info);
                var qbuf: [128]u8 = undefined;
                const qpk = self.driver.dialect().quoteIdent(&qbuf, pk) catch |err| return mapBuildError(err);
                if (self.driver.dialect().kind() == .mysql and builder.joins.items.len > 0) {
                    const root_qual = builder.alias orelse info.table_name;
                    const qname = try self.allocator.print("{s}.{s}", .{ root_qual, pk });
                    {
                        errdefer self.allocator.free(qname);
                        try qual_set_cols.append(self.allocator, qname);
                    }
                    var qroot_buf: [128]u8 = undefined;
                    const qroot = self.driver.dialect().quoteIdent(&qroot_buf, root_qual) catch |err| return mapBuildError(err);
                    const rhs = try self.allocator.print("{s}.{s}", .{ qroot, qpk });
                    defer self.allocator.free(rhs);
                    _ = try builder.setExpr(qname, rhs);
                } else {
                    _ = try builder.setExpr(pk, qpk);
                }
            }

            var matched_pks: std.ArrayListUnmanaged(sql.Value) = .empty;
            defer {
                for (matched_pks.items) |v| {
                    if (v == .string) self.allocator.free(v.string);
                }
                matched_pks.deinit(self.allocator);
            }
            if (self.edge_actions.items.len > 0) {
                matched_pks = try self.fetchMatchedPKs(&builder);
                if (matched_pks.items.len > 1) {
                    for (self.edge_actions.items) |action| {
                        if (action.op == .set_ids and action.ids.len > 0) {
                            return error.ValidationFailed;
                        }
                    }
                }
            }

            const q = builder.query() catch |err| return mapBuildError(err);
            self.ensureDeadline();
            const start = nowUs();
            const res = try self.driver.execCtx(&self.execution_context, q.sql, q.args);
            const duration_us: u64 = nowUs() - start;

            // Optimistic-lock conflict: no row was updated, so after-hooks must
            // not run. Mark them fired so the errdefer above is skipped.
            //
            // `rows_affected_known` first: "the driver counted zero rows" and
            // "the versioned row is gone" are different questions, and a driver
            // that never obtained a count answers the second one with 0 — which
            // would report a write that did happen as a lost update. An UPDATE
            // whose count the driver did obtain sets the flag on all three
            // dialects, so the versioned path is unchanged.
            if (version_locked and res.rows_affected_known and res.rows_affected == 0) {
                after_hooks_fired = true;
                return error.OptimisticLockConflict;
            }

            // Edge maintenance runs after the main UPDATE (matching
            // CreateBuilder.AddEdge, which inserts junction rows before its
            // after-hooks) and targets the exact PKs snapshotted before the
            // UPDATE ran.
            if (self.edge_actions.items.len > 0 and matched_pks.items.len > 0) {
                const pk_preds = [_]sql.Predicate{sql.In(comptime pkColumn(info), matched_pks.items)};
                try self.execEdgeActions(&pk_preds, matched_pks.items);
            }

            // After hooks on success.
            rthook.globalAfter(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .update) {
                    if (h.after) |f| f(&hook_ctx) catch |err| {
                        zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                    };
                }
            }
            after_hooks_fired = true;

            if (self.logger.onExec) |log| {
                const arg_offset = countJoinArgs(self.allocator, self.driver.dialect(), builder.joins.items) catch |err| return mapBuildError(err);
                const log_args = try maskSensitiveArgs(
                    self.allocator,
                    info,
                    self.values.items,
                    self.expr_values.items,
                    q.args,
                    if (version_locked and version_field != null) version_field.?.name else null,
                    arg_offset,
                );
                defer self.allocator.free(log_args);
                log(.{
                    .sql = q.sql,
                    .args = log_args,
                    .duration_us = duration_us,
                    // The driver's own count plus its "did I obtain one?"
                    // flag: a statement whose count was never obtained has a
                    // placeholder in the number, and a log line printing it as
                    // `0` claims the UPDATE matched nothing.
                    .rows_affected = res.rows_affected,
                    .rows_affected_known = res.rows_affected_known,
                    .table_name = info.table_name,
                });
            }

            var out_res = res;
            if (comptime resolve_mysql_zero) {
                if (self.driver.dialect().kind() == .mysql and res.rows_affected_known and res.rows_affected == 0 and !version_locked) {
                    out_res.rows_affected = if (self.edge_actions.items.len > 0)
                        matched_pks.items.len
                    else
                        try self.fetchMatchedCount(&builder);
                }
            }

            return out_res;
        }

        /// Execute the UPDATE and expect exactly one row to be affected.
        pub fn SaveOne(self: *Self) SaveOneError!void {
            try requireExactlyOne(try self.execUpdate(true));
        }
    };
}

/// Generate a Delete builder for an entity (single-entity graph fallback).
pub fn DeleteBuilder(comptime info: TypeInfo) type {
    return DeleteBuilderWithGraph(&.{info}, info);
}

/// Generate a graph-aware Delete builder for an entity so `.has_neighbors_with`
/// WHERE predicates enforce target-table privacy policies and interceptors.
pub fn DeleteBuilderWithGraph(comptime infos: []const TypeInfo, comptime info: TypeInfo) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        driver: sql_driver.Driver,
        predicates: std.array_list.Managed(sql.Predicate),
        version_value: ?sql.Value,
        hooks: []const Hook,
        privacy_ctx: ?privacy.PrivacyContext = null,
        /// Shared interceptor chain borrowed from the entity client.
        interceptors: ?*intercept.InterceptorChain = null,
        logger: Logger = .{},
        timeout_ms: ?u32 = null,
        execution_context: sql_driver.ExecutionContext = .{},

        pub fn init(allocator: std.mem.Allocator, driver: sql_driver.Driver, hooks: []const Hook, privacy_ctx: ?privacy.PrivacyContext) Self {
            return .{
                .allocator = allocator,
                .driver = driver,
                .hooks = hooks,
                .privacy_ctx = privacy_ctx,
                .predicates = std.array_list.Managed(sql.Predicate).init(allocator),
                .version_value = null,
            };
        }

        pub fn deinit(self: *Self) void {
            if (self.version_value) |v| {
                switch (v) {
                    .string => |s| self.allocator.free(s),
                    .bytes => |b| self.allocator.free(b),
                    else => {},
                }
            }
            self.predicates.deinit();
        }

        /// Set a per-query timeout in milliseconds. The deadline is computed
        /// immediately before execution and passed to the driver.
        pub fn withTimeout(self: *Self, ms: u32) *Self {
            self.timeout_ms = ms;
            return self;
        }

        /// Attach per-request statement accounting (`sql_driver.QueryStats`)
        /// to this builder's execution context. Statements executed by a pooled
        /// driver (including a `Lease` / pooled transaction) update the counters
        /// in place; read them once the request finishes.
        pub fn withStats(self: *Self, stats: *sql_driver.QueryStats) *Self {
            self.execution_context.stats = stats;
            return self;
        }

        fn ensureDeadline(self: *Self) void {
            if (self.timeout_ms) |ms| {
                self.execution_context.deadline_ns = sql_driver.monotonicNs() + @as(i64, ms) * std.time.ns_per_ms;
            }
        }

        /// Set the expected optimistic-lock version for the row to delete.
        /// Compile error if the entity has no `is_version` field.
        pub fn setVersion(self: *Self, value: i64) *Self {
            comptime {
                var has_version = false;
                for (info.fields) |f| {
                    if (f.is_version) {
                        has_version = true;
                        break;
                    }
                }
                if (!has_version) @compileError("Entity has no version field for optimistic locking");
            }
            self.version_value = .{ .int = value };
            return self;
        }

        /// Add predicates to the WHERE clause.
        ///
        /// Accepts a single `sql.Predicate`, a tuple/array/slice of them, or a
        /// pointer to any of those (`&.{ … }` is the common literal form). The
        /// full shape table lives on `sql.appendPredicates`, which is the one
        /// implementation all builders delegate to.
        pub fn Where(self: *Self, predicates: anytype) !*Self {
            try sql.appendPredicates(&self.predicates, predicates, "DeleteBuilder.Where");
            return self;
        }

        /// Run the interceptor chain (`.delete`). Interceptor errors
        /// collapse to `error.InterceptFailed` to keep explicit error sets.
        fn runInterceptors(self: *Self, op: Op) error{InterceptFailed}!void {
            const chain = self.interceptors orelse return;
            var view = intercept.QueryView{
                .op = op,
                .table_name = info.table_name,
                .sink = self,
                .add_eq_fn = addEqPredicate,
            };
            chain.run(&view) catch return error.InterceptFailed;
        }

        /// QueryView sink: append `field_name = value` after validating the
        /// field against the entity schema (unknown fields are rejected).
        fn addEqPredicate(sink: *anyopaque, field_name: []const u8, value: sql.Value) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(sink));
            var found = false;
            inline for (info.fields) |f| {
                if (std.mem.eql(u8, f.name, field_name)) {
                    found = true;
                    break;
                }
            }
            if (!found) return error.UnknownField;
            try sql.appendEqUnlessPresent(&self.predicates, columnName(info, field_name), value);
        }

        const ExecError = sql_driver.Error || HookError || error{ PrivacyDenied, InterceptFailed };
        const ExecOneError = ExecError || error{ NotFound, NotSingular, RowsAffectedUnknown };

        /// Execute the DELETE and return rows affected.
        /// If the entity has soft_delete enabled, this updates deleted_at instead.
        ///
        /// `usize` has no room for "the driver obtained no count", so a write
        /// the driver could not count reads as `0` here — the placeholder
        /// `driver.Result` says such a driver answers. A caller that needs the
        /// two told apart uses `ExecOne`, which refuses an unknown count rather
        /// than reading it as `NotFound`.
        pub fn Exec(self: *Self) ExecError!usize {
            return (try self.execDelete()).rows_affected;
        }

        /// Force a hard DELETE even if soft_delete is enabled. The count reads
        /// the same way `Exec`'s does: an uncounted statement answers the
        /// placeholder, and `ForceExecOne` is where that is refused.
        pub fn ForceExec(self: *Self) ExecError!usize {
            return (try self.execHardDelete()).rows_affected;
        }

        /// Execute the DELETE and expect exactly one row to be affected.
        pub fn ExecOne(self: *Self) ExecOneError!void {
            try requireExactlyOne(try self.execDelete());
        }

        /// Force a hard DELETE and expect exactly one row to be affected.
        pub fn ForceExecOne(self: *Self) ExecOneError!void {
            try requireExactlyOne(try self.execHardDelete());
        }

        /// The soft/hard dispatch `Exec` and `ExecOne` share. It returns the
        /// driver's `Result` rather than its count so the singleton path can
        /// still read `rows_affected_known`.
        fn execDelete(self: *Self) ExecError!sql_driver.Result {
            if (info.soft_delete) {
                return self.execSoftDelete();
            }
            return self.execHardDelete();
        }

        /// Restore a soft-deleted row (clears `deleted_at`). Compile error
        /// unless the entity has soft_delete enabled. Returns true when a
        /// row was restored.
        ///
        /// A row that is **live** is not restored, so it answers false — the
        /// statement is scoped to `deleted_at IS NOT NULL` for the same reason
        /// `execSoftDelete` is scoped to `IS NULL`. Without it the UPDATE
        /// *matched* the live row, so SQLite and PostgreSQL counted it and
        /// answered true while MySQL's *changed*-rows count answered false: one
        /// call, two meanings, and neither of them the documented one. The
        /// already-trashed row and the missing id answer the same as before on
        /// every dialect.
        pub fn Restore(self: *Self, id: i64) !bool {
            comptime {
                if (!info.soft_delete) @compileError("Restore requires soft_delete on the entity");
                const pk_field_info = findField(info, info.pk_field).?;
                if (pk_field_info.zig_type != i64) {
                    @compileError("Restore requires an i64 primary key");
                }
            }
            // The policy's row filters scope the restore exactly as they scope
            // the delete it undoes: a filter that pins a tenant means a row
            // outside that tenant matches nothing and answers false, rather
            // than being resurrected by a caller that merely named its id. The
            // decision still fails closed first.
            const saved_pred_len = self.predicates.items.len;
            defer self.predicates.shrinkRetainingCapacity(saved_pred_len);
            if (info.policy) |p| {
                var ctx = self.privacy_ctx orelse return error.PrivacyDenied;
                ctx.op = .update;
                const result = p.eval(ctx);
                if (result.decision == .deny) return error.PrivacyDenied;
                const filters = result.getFilters();
                for (filters) |opaque_ptr| {
                    const pred: *const sql.Predicate = @ptrCast(@alignCast(opaque_ptr));
                    try self.predicates.append(pred.*);
                }
            }
            // Interceptor predicates (tenant rewriting, audit columns) reach a
            // restore the same way they reach every other write — this was the
            // one write path that never ran the chain.
            try self.runInterceptors(.update);

            var hook_ctx = HookContext{
                .op = .update,
                .table_name = info.table_name,
                .privacy = blk: {
                    var pc = self.privacy_ctx orelse privacy.PrivacyContext{};
                    pc.op = .update;
                    break :blk pc;
                },
            };
            try rthook.globalBefore(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .update) {
                    if (h.before) |f| try f(&hook_ctx);
                }
            }
            var after_hooks_fired = false;
            errdefer {
                if (!after_hooks_fired) {
                    rthook.globalAfter(&hook_ctx);
                    for (self.hooks) |h| {
                        if (h.op == .update) {
                            if (h.after) |f| f(&hook_ctx) catch |err| {
                                zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                            };
                        }
                    }
                }
            }

            const version_field: ?FieldInfo = comptime blk: {
                for (info.fields) |f| {
                    if (f.is_version) break :blk f;
                }
                break :blk null;
            };
            const version_locked = version_field != null and self.version_value != null;

            var builder = try sql.UpdateBuilder.initCapacity(self.allocator, self.driver.dialect(), info.table_name);
            defer builder.deinit();
            const sd_col = comptime softDeleteColumn(info);
            _ = try builder.set(sd_col, .null);

            if (version_field) |vf| {
                if (version_locked) {
                    var qbuf: [128]u8 = undefined;
                    const qcol = self.driver.dialect().quoteIdent(&qbuf, vf.column_name) catch |err| return mapBuildError(err);
                    const expr = try self.allocator.print("{s} + 1", .{qcol});
                    defer self.allocator.free(expr);
                    _ = try builder.setExpr(vf.column_name, expr);
                }
                if (self.version_value) |v| {
                    _ = try builder.where(sql.EQ(vf.column_name, v));
                }
            }

            _ = try builder.where(sql.EQ(pkColumn(info), .{ .int = id }));
            _ = try builder.where(sql.IsNotNull(sd_col));
            // The builder's own predicates, plus whatever the two passes above
            // appended — the same set `execHardDelete` renders, including
            // scoping any `.has_neighbors_with` subquery against target privacy
            // and interceptors.
            var has_scope: HasScopeBuf = .{};
            defer has_scope.deinit(self.allocator);
            for (self.predicates.items) |pred| {
                const scoped = try scopeHasNeighborsPred(
                    infos,
                    self.allocator,
                    pred,
                    &has_scope,
                    self.privacy_ctx,
                    self.interceptors,
                );
                _ = try builder.where(scoped);
            }
            const q = builder.query() catch |err| return mapBuildError(err);
            self.ensureDeadline();
            const start = nowUs();
            const res = try self.driver.execCtx(&self.execution_context, q.sql, q.args);
            const duration_us: u64 = nowUs() - start;

            if (version_locked and res.rows_affected_known and res.rows_affected == 0) {
                after_hooks_fired = true;
                return error.OptimisticLockConflict;
            }

            rthook.globalAfter(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .update) {
                    if (h.after) |f| f(&hook_ctx) catch |err| {
                        zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                    };
                }
            }
            after_hooks_fired = true;

            if (self.logger.onExec) |log| {
                log(.{
                    .sql = q.sql,
                    .args = q.args,
                    .duration_us = duration_us,
                    .rows_affected = res.rows_affected,
                    .rows_affected_known = res.rows_affected_known,
                    .table_name = info.table_name,
                });
            }

            // "a row was restored" is a claim about a count the driver has to
            // have; with no count in hand the honest answer is the same false
            // the caller gets when nothing matched.
            return res.rows_affected_known and res.rows_affected > 0;
        }

        fn execSoftDelete(self: *Self) ExecError!sql_driver.Result {
            if (info.policy) |p| {
                var ctx = self.privacy_ctx orelse return error.PrivacyDenied;
                ctx.op = .delete;
                const result = p.eval(ctx);
                if (result.decision == .deny) return error.PrivacyDenied;
                const filters = result.getFilters();
                for (filters) |opaque_ptr| {
                    const pred: *const sql.Predicate = @ptrCast(@alignCast(opaque_ptr));
                    try self.predicates.append(pred.*);
                }
            }
            try self.runInterceptors(.delete);
            var hook_ctx = HookContext{
                .op = .delete,
                .table_name = info.table_name,
                .privacy = blk: {
                    var pc = self.privacy_ctx orelse privacy.PrivacyContext{};
                    pc.op = .delete;
                    break :blk pc;
                },
            };
            try rthook.globalBefore(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .delete) {
                    if (h.before) |f| try f(&hook_ctx);
                }
            }
            var after_hooks_fired = false;
            errdefer {
                if (!after_hooks_fired) {
                    rthook.globalAfter(&hook_ctx);
                    for (self.hooks) |h| {
                        if (h.op == .delete) {
                            if (h.after) |f| f(&hook_ctx) catch |err| {
                                zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                            };
                        }
                    }
                }
            }

            const version_field: ?FieldInfo = comptime blk: {
                for (info.fields) |f| {
                    if (f.is_version) break :blk f;
                }
                break :blk null;
            };
            const version_locked = version_field != null and self.version_value != null;

            // Get current timestamp (seconds since epoch), from the library's
            // one wall-clock reader — this path had its own libc `time()`.
            const now: i64 = walltime.nowSecs();
            var builder = try sql.UpdateBuilder.initCapacity(self.allocator, self.driver.dialect(), info.table_name);
            defer builder.deinit();
            const sd_col = comptime softDeleteColumn(info);
            _ = try builder.set(sd_col, .{ .int = now });

            if (version_field) |vf| {
                if (version_locked) {
                    var qbuf: [128]u8 = undefined;
                    const qcol = self.driver.dialect().quoteIdent(&qbuf, vf.column_name) catch |err| return mapBuildError(err);
                    const expr = try self.allocator.print("{s} + 1", .{qcol});
                    defer self.allocator.free(expr);
                    _ = try builder.setExpr(vf.column_name, expr);
                }

                if (self.version_value) |v| {
                    _ = try builder.where(sql.EQ(vf.column_name, v));
                }
            }

            var has_scope: HasScopeBuf = .{};
            defer has_scope.deinit(self.allocator);
            for (self.predicates.items) |pred| {
                const scoped = try scopeHasNeighborsPred(infos, self.allocator, pred, &has_scope, self.privacy_ctx, self.interceptors);
                _ = try builder.where(scoped);
            }
            // A row that is already trashed is not deleted a second time: the
            // statement answers "how many live rows this call moved to the
            // trash", which is what a DELETE's count means. Without it, a
            // repeat call rewrote `deleted_at` — losing the timestamp of when
            // the row was actually trashed — and counted the row again, so the
            // same call answered 1 where the hard path answers 0 (the row is
            // gone). The edge-write helpers above (`buildTargetDetachQuery`,
            // `buildTargetAttachQuery`) have always applied the same `IS NULL`
            // to "a trashed target row is not a live one".
            _ = try builder.where(sql.IsNull(sd_col));

            const q = builder.query() catch |err| return mapBuildError(err);
            self.ensureDeadline();
            const start = nowUs();
            const res = try self.driver.execCtx(&self.execution_context, q.sql, q.args);
            const duration_us: u64 = nowUs() - start;

            if (version_locked and res.rows_affected_known and res.rows_affected == 0) {
                after_hooks_fired = true;
                return error.OptimisticLockConflict;
            }

            // After hooks on success.
            rthook.globalAfter(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .delete) {
                    if (h.after) |f| f(&hook_ctx) catch |err| {
                        zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                    };
                }
            }
            after_hooks_fired = true;

            if (self.logger.onExec) |log| {
                log(.{
                    .sql = q.sql,
                    .args = q.args,
                    .duration_us = duration_us,
                    .rows_affected = res.rows_affected,
                    .rows_affected_known = res.rows_affected_known,
                    .table_name = info.table_name,
                });
            }

            return res;
        }

        fn execHardDelete(self: *Self) ExecError!sql_driver.Result {
            if (info.policy) |p| {
                var ctx = self.privacy_ctx orelse return error.PrivacyDenied;
                ctx.op = .delete;
                const result = p.eval(ctx);
                if (result.decision == .deny) return error.PrivacyDenied;
                const filters = result.getFilters();
                for (filters) |opaque_ptr| {
                    const pred: *const sql.Predicate = @ptrCast(@alignCast(opaque_ptr));
                    try self.predicates.append(pred.*);
                }
            }
            try self.runInterceptors(.delete);
            var hook_ctx = HookContext{
                .op = .delete,
                .table_name = info.table_name,
                .privacy = blk: {
                    var pc = self.privacy_ctx orelse privacy.PrivacyContext{};
                    pc.op = .delete;
                    break :blk pc;
                },
            };
            try rthook.globalBefore(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .delete) {
                    if (h.before) |f| try f(&hook_ctx);
                }
            }
            var after_hooks_fired = false;
            errdefer {
                if (!after_hooks_fired) {
                    rthook.globalAfter(&hook_ctx);
                    for (self.hooks) |h| {
                        if (h.op == .delete) {
                            if (h.after) |f| f(&hook_ctx) catch |err| {
                                zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                            };
                        }
                    }
                }
            }

            const version_field: ?FieldInfo = comptime blk: {
                for (info.fields) |f| {
                    if (f.is_version) break :blk f;
                }
                break :blk null;
            };
            const version_locked = version_field != null and self.version_value != null;

            var builder = try sql.DeleteBuilder.initCapacity(self.allocator, self.driver.dialect(), info.table_name);
            defer builder.deinit();

            if (version_field) |vf| {
                if (self.version_value) |v| {
                    _ = try builder.where(sql.EQ(vf.column_name, v));
                }
            }

            var has_scope: HasScopeBuf = .{};
            defer has_scope.deinit(self.allocator);
            for (self.predicates.items) |pred| {
                const scoped = try scopeHasNeighborsPred(infos, self.allocator, pred, &has_scope, self.privacy_ctx, self.interceptors);
                _ = try builder.where(scoped);
            }

            const q = builder.query() catch |err| return mapBuildError(err);
            self.ensureDeadline();
            const start = nowUs();
            const res = try self.driver.execCtx(&self.execution_context, q.sql, q.args);
            const duration_us: u64 = nowUs() - start;

            if (version_locked and res.rows_affected_known and res.rows_affected == 0) {
                after_hooks_fired = true;
                return error.OptimisticLockConflict;
            }

            // After hooks on success.
            rthook.globalAfter(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .delete) {
                    if (h.after) |f| f(&hook_ctx) catch |err| {
                        zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                    };
                }
            }
            after_hooks_fired = true;

            if (self.logger.onExec) |log| {
                log(.{
                    .sql = q.sql,
                    .args = q.args,
                    .duration_us = duration_us,
                    .rows_affected = res.rows_affected,
                    .rows_affected_known = res.rows_affected_known,
                    .table_name = info.table_name,
                });
            }

            return res;
        }
    };
}

/// Generate a Bulk Update builder for an entity.
/// Updates multiple rows in a single statement using CASE WHEN.
pub fn BulkUpdateBuilder(comptime info: TypeInfo) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        driver: sql_driver.Driver,
        b: sql.BulkUpdateBuilder,
        /// See `UpdateBuilder.owned_strings`.
        owned_strings: std.array_list.Managed([]const u8),
        hooks: []const Hook,
        privacy_ctx: ?privacy.PrivacyContext = null,
        /// Shared interceptor chain borrowed from the entity client.
        interceptors: ?*intercept.InterceptorChain = null,
        timeout_ms: ?u32 = null,
        execution_context: sql_driver.ExecutionContext = .{},
        logger: Logger = .{},

        pub fn init(allocator: std.mem.Allocator, driver: sql_driver.Driver, hooks: []const Hook, privacy_ctx: ?privacy.PrivacyContext) Self {
            // The swallowing constructor, not its fallible twin: this signature
            // cannot fail — `client.<entity>.BulkUpdate()` calls it without
            // `try`. Prefer `initCapacity` / `client.<entity>.TryBulkUpdate()`
            // when the failure must reach the caller (or a sweep).
            var b = sql.BulkUpdateBuilder.init(allocator, driver.dialect(), info.table_name);
            b.id_column = pkColumn(info);
            return .{
                .allocator = allocator,
                .driver = driver,
                .hooks = hooks,
                .privacy_ctx = privacy_ctx,
                .b = b,
                .owned_strings = std.array_list.Managed([]const u8).init(allocator),
            };
        }

        /// Fallible twin of `init`: reports the builder preallocation failure
        /// instead of swallowing it. `client.<entity>.TryBulkUpdate()` is the
        /// generated entry; keep `BulkUpdate()` for callers that cannot `try`.
        pub fn initCapacity(allocator: std.mem.Allocator, driver: sql_driver.Driver, hooks: []const Hook, privacy_ctx: ?privacy.PrivacyContext) !Self {
            var b = try sql.BulkUpdateBuilder.initCapacity(allocator, driver.dialect(), info.table_name);
            b.id_column = pkColumn(info);
            return .{
                .allocator = allocator,
                .driver = driver,
                .hooks = hooks,
                .privacy_ctx = privacy_ctx,
                .b = b,
                .owned_strings = std.array_list.Managed([]const u8).init(allocator),
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.owned_strings.items) |s| self.allocator.free(s);
            self.owned_strings.deinit();
            self.b.deinit();
        }

        /// Set a per-query timeout in milliseconds. The deadline is computed
        /// immediately before execution and passed to the driver.
        pub fn withTimeout(self: *Self, ms: u32) *Self {
            self.timeout_ms = ms;
            return self;
        }

        /// Attach per-request statement accounting (`sql_driver.QueryStats`)
        /// to this builder's execution context. Statements executed by a pooled
        /// driver (including a `Lease` / pooled transaction) update the counters
        /// in place; read them once the request finishes.
        pub fn withStats(self: *Self, stats: *sql_driver.QueryStats) *Self {
            self.execution_context.stats = stats;
            return self;
        }

        fn ensureDeadline(self: *Self) void {
            if (self.timeout_ms) |ms| {
                self.execution_context.deadline_ns = sql_driver.monotonicNs() + @as(i64, ms) * std.time.ns_per_ms;
            }
        }

        /// Start a new row with the given id.
        pub fn Row(self: *Self, id: i64) !*Self {
            comptime {
                const pk_field_info = findField(info, info.pk_field).?;
                if (pk_field_info.zig_type != i64) {
                    @compileError("BulkUpdate.Row requires an i64 primary key");
                }
            }
            _ = try self.b.row(id);
            return self;
        }

        /// Set a field value dynamically (no compile-time checking).
        pub fn set(self: *Self, field_name: []const u8, value: sql.Value) !*Self {
            _ = try self.b.set(columnName(info, field_name), value);
            return self;
        }

        /// Set a field value with compile-time name and type checking.
        ///
        /// The accepted shapes are decided by `codegen.field_value` and pinned
        /// in both directions by its tests: `Int` ← `i64`/`comptime_int`,
        /// `Float` ← `f64`/`comptime_float`, `Bool` ← `bool`, string-ish fields
        /// ← `[]const u8` or a string literal, `JSON` ← the field's own Zig
        /// type (or `std.json.Value` for `field.JSONValue`), `Optional(T)` ← a
        /// bare value for `T`, an `?T`, or a bare `null` literal. A wrong pair is a `@compileError`
        /// naming the field and both types.
        pub fn setFieldValue(self: *Self, comptime field_name: []const u8, value: anytype) !*Self {
            comptime var needs_json = false;
            // See `CreateBuilder.setFieldValue`: the field's *logical* type
            // picks the `sql.Value` tag, and a `field.Vector` value is encoded
            // (with its dimension check) rather than passed through.
            comptime var logical_type: @TypeOf(info.fields[0].field_type) = undefined;
            comptime var vector_dims: ?usize = null;
            comptime {
                var found = false;
                for (info.fields) |f| {
                    if (std.mem.eql(u8, f.name, field_name)) {
                        const Expected = if (f.optional) ?f.zig_type else f.zig_type;
                        const Actual = @TypeOf(value);
                        if (!field_value.accepts(Expected, Actual)) {
                            @compileError("Type mismatch for field '" ++ field_name ++ "': expected " ++ @typeName(Expected) ++ ", got " ++ @typeName(Actual));
                        }
                        if (f.field_type == .json and f.zig_type != []const u8 and f.zig_type != []u8) {
                            needs_json = true;
                        }
                        if (f.immutable) @compileError("Field is immutable: " ++ field_name);
                        logical_type = f.field_type;
                        vector_dims = f.vector_dims;
                        found = true;
                        break;
                    }
                }
                if (!found) @compileError("Unknown field: " ++ field_name);
            }

            if (comptime needs_json) {
                const json_opt = try field_value.jsonTextAlloc(self.allocator, value);
                if (json_opt) |json_str| {
                    // See `CreateBuilder.setFieldValue`: the guard covers the append
                    // only, and the block disarms it once ownership moved.
                    {
                        errdefer self.allocator.free(json_str);
                        try self.owned_strings.append(json_str);
                    }
                    return try self.set(field_name, .{ .string = json_str });
                }
                return try self.set(field_name, .null);
            }

            if (comptime logical_type == .vector) {
                const text = try field_value.vectorTextAlloc(self.allocator, value, vector_dims orelse 0);
                if (text) |t| {
                    {
                        errdefer self.allocator.free(t);
                        try self.owned_strings.append(t);
                    }
                    return try self.set(field_name, .{ .string = t });
                }
                return try self.set(field_name, .null);
            }

            return try self.set(field_name, field_value.toSqlValue(logical_type, value));
        }

        /// Set several column fields from a struct value in one call.
        ///
        /// Accepts an anonymous struct literal or a named struct whose field
        /// names are entity field names; each field delegates to
        /// `setFieldValue`, so immutable-field rejection, type checks and
        /// owned-string cleanup match. Fields apply in struct declaration order.
        pub fn setFields(self: *Self, fields: anytype) !void {
            try builder_util.setFields(self, fields);
        }

        /// Run the interceptor chain (`.update`). Interceptor errors
        /// collapse to `error.InterceptFailed` to keep explicit error sets.
        fn runInterceptors(self: *Self, op: Op) error{InterceptFailed}!void {
            const chain = self.interceptors orelse return;
            var view = intercept.QueryView{
                .op = op,
                .table_name = info.table_name,
                .sink = self,
                .add_eq_fn = addEqPredicate,
            };
            chain.run(&view) catch return error.InterceptFailed;
        }

        /// QueryView sink: add a global `field_name = value` predicate after
        /// validating the field against the entity schema. Uses the (column,
        /// value) dedupe so a caller predicate that already pins the tenant
        /// column does not emit a second placeholder — while a *different*
        /// value is still appended, so this can never suppress the
        /// interceptor's own value.
        fn addEqPredicate(sink: *anyopaque, field_name: []const u8, value: sql.Value) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(sink));
            var found = false;
            inline for (info.fields) |f| {
                if (std.mem.eql(u8, f.name, field_name)) {
                    found = true;
                    break;
                }
            }
            if (!found) return error.UnknownField;
            try sql.appendEqUnlessPresent(&self.b.predicates, columnName(info, field_name), value);
        }

        const SaveError = sql_driver.Error || HookError || error{ PrivacyDenied, ImmutableField, ValidationFailed, InterceptFailed, NoFieldsToUpdate };

        /// Execute the bulk UPDATE and return rows affected.
        pub fn Save(self: *Self) SaveError!usize {
            if (info.policy) |p| {
                var ctx = self.privacy_ctx orelse return error.PrivacyDenied;
                ctx.op = .update;
                const result = p.eval(ctx);
                if (result.decision == .deny) return error.PrivacyDenied;
                const filters = result.getFilters();
                for (filters) |opaque_ptr| {
                    const pred: *const sql.Predicate = @ptrCast(@alignCast(opaque_ptr));
                    try self.b.where(pred.*);
                }
            }
            try self.runInterceptors(.update);
            if (self.b.rows.items.len == 0) return 0;
            if (comptime info.soft_delete) {
                _ = try self.b.where(sql.IsNull(comptime softDeleteColumn(info)));
            }

            var hook_ctx = HookContext{
                .op = .update,
                .table_name = info.table_name,
                .privacy = blk: {
                    var pc = self.privacy_ctx orelse privacy.PrivacyContext{};
                    pc.op = .update;
                    break :blk pc;
                },
            };
            try rthook.globalBefore(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .update) {
                    if (h.before) |f| try f(&hook_ctx);
                }
            }
            var after_hooks_fired = false;
            errdefer {
                if (!after_hooks_fired) {
                    rthook.globalAfter(&hook_ctx);
                    for (self.hooks) |h| {
                        if (h.op == .update) {
                            if (h.after) |f| f(&hook_ctx) catch |err| {
                                zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                            };
                        }
                    }
                }
            }

            // Auto-maintain `updated_by` (AuditMixin) and `updated_at`
            // (TimeMixin) on rows that have caller-specified updates, unless
            // the caller set those columns explicitly on that row.
            const updated_by_col: ?[]const u8 = comptime blk: {
                for (info.fields) |f| {
                    if (std.mem.eql(u8, f.name, "updated_by") and f.field_type == .int and !f.immutable) break :blk f.column_name;
                }
                break :blk null;
            };
            const updated_at_col: ?[]const u8 = comptime blk: {
                for (info.fields) |f| {
                    if (std.mem.eql(u8, f.name, "updated_at") and f.field_type == .time) break :blk f.column_name;
                }
                break :blk null;
            };
            const audit_user: ?i64 = if (self.privacy_ctx) |ctx| ctx.user_id else null;
            const now_ts: i64 = if (comptime updated_at_col != null) walltime.nowSecs() else 0;
            for (self.b.rows.items) |*r| {
                if (r.sets.items.len == 0) continue;
                if (comptime updated_by_col) |ub_col| {
                    if (audit_user) |uid| {
                        var has_ub = false;
                        for (r.sets.items) |s| {
                            if (std.mem.eql(u8, s.column, ub_col)) {
                                has_ub = true;
                                break;
                            }
                        }
                        if (!has_ub) {
                            try r.sets.append(.{ .column = ub_col, .value = .{ .int = uid } });
                        }
                    }
                }
                if (comptime updated_at_col) |ua_col| {
                    var has_ua = false;
                    for (r.sets.items) |s| {
                        if (std.mem.eql(u8, s.column, ua_col)) {
                            has_ua = true;
                            break;
                        }
                    }
                    if (!has_ua) {
                        try r.sets.append(.{ .column = ua_col, .value = .{ .int = now_ts } });
                    }
                }
            }

            for (self.b.rows.items) |r| {
                for (r.sets.items) |s| {
                    inline for (info.fields) |f| {
                        if (std.mem.eql(u8, f.column_name, s.column)) {
                            try validateSqlValue(f, s.value);
                            if (f.immutable) return error.ImmutableField;
                        }
                    }
                }
            }

            const q = self.b.query() catch |err| return switch (err) {
                error.NoFieldsToUpdate => error.NoFieldsToUpdate,
                else => mapBuildError(err),
            };
            self.ensureDeadline();
            const start = nowUs();
            const res = try self.driver.execCtx(&self.execution_context, q.sql, q.args);
            const duration_us: u64 = nowUs() - start;

            // After hooks on success.
            rthook.globalAfter(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .update) {
                    if (h.after) |f| f(&hook_ctx) catch |err| {
                        zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                    };
                }
            }
            after_hooks_fired = true;

            if (self.logger.onExec) |log| {
                const has_sensitive = comptime blk: {
                    for (info.fields) |f| {
                        if (f.sensitive) break :blk true;
                    }
                    break :blk false;
                };
                if (has_sensitive) {
                    const log_args = try maskBulkUpdateArgs(self.allocator, info, self.b.rows.items, q.args);
                    defer self.allocator.free(log_args);
                    log(.{
                        .sql = q.sql,
                        .args = log_args,
                        .duration_us = duration_us,
                        .rows_affected = res.rows_affected,
                        .rows_affected_known = res.rows_affected_known,
                        .table_name = info.table_name,
                    });
                } else {
                    log(.{
                        .sql = q.sql,
                        .args = q.args,
                        .duration_us = duration_us,
                        .rows_affected = res.rows_affected,
                        .rows_affected_known = res.rows_affected_known,
                        .table_name = info.table_name,
                    });
                }
            }

            return res.rows_affected;
        }
    };
}

/// Generate a Bulk Delete builder for an entity (single-entity graph fallback).
pub fn BulkDeleteBuilder(comptime info: TypeInfo) type {
    return BulkDeleteBuilderWithGraph(&.{info}, info);
}

/// Generate a graph-aware Bulk Delete builder for an entity so
/// `.has_neighbors_with` WHERE predicates enforce target-table privacy
/// policies and interceptors.
pub fn BulkDeleteBuilderWithGraph(comptime infos: []const TypeInfo, comptime info: TypeInfo) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        driver: sql_driver.Driver,
        b: sql.BulkDeleteBuilder,
        hooks: []const Hook,
        privacy_ctx: ?privacy.PrivacyContext = null,
        /// Shared interceptor chain borrowed from the entity client.
        interceptors: ?*intercept.InterceptorChain = null,
        timeout_ms: ?u32 = null,
        execution_context: sql_driver.ExecutionContext = .{},
        logger: Logger = .{},

        pub fn init(allocator: std.mem.Allocator, driver: sql_driver.Driver, hooks: []const Hook, privacy_ctx: ?privacy.PrivacyContext) !Self {
            return .{
                .allocator = allocator,
                .driver = driver,
                .hooks = hooks,
                .privacy_ctx = privacy_ctx,
                .b = try sql.BulkDeleteBuilder.init(allocator, driver.dialect(), info.table_name),
            };
        }

        pub fn deinit(self: *Self) void {
            self.b.deinit();
        }

        /// Set a per-query timeout in milliseconds. The deadline is computed
        /// immediately before execution and passed to the driver.
        pub fn withTimeout(self: *Self, ms: u32) *Self {
            self.timeout_ms = ms;
            return self;
        }

        /// Attach per-request statement accounting (`sql_driver.QueryStats`)
        /// to this builder's execution context. Statements executed by a pooled
        /// driver (including a `Lease` / pooled transaction) update the counters
        /// in place; read them once the request finishes.
        pub fn withStats(self: *Self, stats: *sql_driver.QueryStats) *Self {
            self.execution_context.stats = stats;
            return self;
        }

        fn ensureDeadline(self: *Self) void {
            if (self.timeout_ms) |ms| {
                self.execution_context.deadline_ns = sql_driver.monotonicNs() + @as(i64, ms) * std.time.ns_per_ms;
            }
        }

        /// Start a new predicate group for the next row to delete.
        pub fn Next(self: *Self) !*Self {
            _ = try self.b.next();
            return self;
        }

        /// Add predicates for the current row's WHERE clause.
        /// Groups are ORed together in the final DELETE.
        ///
        /// Accepts the same shapes as the other builders (see
        /// `sql.appendPredicates`); each predicate lands in the current group,
        /// because the groups are ORed.
        pub fn Where(self: *Self, predicates: anytype) !*Self {
            const group = &self.b.groups.items[self.b.groups.items.len - 1];
            try sql.appendPredicates(group, predicates, "BulkDeleteBuilder.Where");
            return self;
        }

        /// Run the interceptor chain (`.delete`). Interceptor errors
        /// collapse to `error.InterceptFailed` to keep explicit error sets.
        fn runInterceptors(self: *Self, op: Op) error{InterceptFailed}!void {
            const chain = self.interceptors orelse return;
            var view = intercept.QueryView{
                .op = op,
                .table_name = info.table_name,
                .sink = self,
                .add_eq_fn = addEqPredicate,
            };
            chain.run(&view) catch return error.InterceptFailed;
        }

        /// Inject a policy or interceptor predicate into `self.b.groups`.
        ///
        /// If at least one group already holds caller predicates, empty groups
        /// (e.g. from a leading `Next(); Where(...)` or trailing `Next()` in a
        /// loop) MUST stay empty: populating an empty group with `tenant_id = ?`
        /// would OR `(tenant_id = ?)` with the caller's conditions and wipe
        /// every row in the tenant. When *all* groups are empty (a scoped bulk
        /// delete with no caller `Where`), inject only into group 0 so the
        /// resulting statement scopes once instead of duplicating OR branches.
        fn anyGroupNonEmpty(self: *const Self) bool {
            for (self.b.groups.items) |g| {
                if (g.items.len > 0) return true;
            }
            return false;
        }

        fn appendScopePred(self: *Self, pred: sql.Predicate) !void {
            if (self.b.groups.items.len == 0) return;
            if (self.anyGroupNonEmpty()) {
                for (self.b.groups.items) |*group| {
                    if (group.items.len == 0) continue;
                    try group.append(pred);
                }
            } else {
                try self.b.groups.items[0].append(pred);
            }
        }

        /// QueryView sink: add `field_name = value` to every active WHERE group
        /// (groups are ORed, so the filter must AND into each one), after
        /// validating the field against the entity schema. Deduped per group
        /// on the (column, value) pair, for the same reason as the bulk
        /// update sink above — and with the same guarantee that a differing
        /// value is still appended into every active group.
        fn addEqPredicate(sink: *anyopaque, field_name: []const u8, value: sql.Value) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(sink));
            var found = false;
            inline for (info.fields) |f| {
                if (std.mem.eql(u8, f.name, field_name)) {
                    found = true;
                    break;
                }
            }
            if (!found) return error.UnknownField;
            if (self.b.groups.items.len == 0) return;
            const column = columnName(info, field_name);
            if (self.anyGroupNonEmpty()) {
                for (self.b.groups.items) |*group| {
                    if (group.items.len == 0) continue;
                    try sql.appendEqUnlessPresent(group, column, value);
                }
            } else {
                try sql.appendEqUnlessPresent(&self.b.groups.items[0], column, value);
            }
        }

        // `NoPredicate` is the builder's own refusal, not a driver failure:
        // naming it keeps the bulk-delete contract visible in the signature
        // instead of letting `mapBuildError` fold it into `DriverFailed`.
        const ExecError = sql_driver.Error || HookError || error{ PrivacyDenied, InterceptFailed, NoPredicate };

        /// Execute the bulk DELETE and return rows affected.
        ///
        /// Fails with `error.NoPredicate` when the call constrains no rows at
        /// all (no `Where`, and nothing injected by a policy or interceptor):
        /// `DELETE FROM <table>` with no `WHERE` deletes every row on a
        /// hard-deleting entity, and the identical call on a soft-deleting one
        /// used to delete none — so the shape is refused by name rather than
        /// resolved in either direction. A caller who does mean every row says
        /// so explicitly, with a predicate that states it (`sql.Raw("1 = 1")`)
        /// or with raw SQL.
        pub fn Exec(self: *Self) ExecError!usize {
            if (info.soft_delete) {
                return self.execSoftDelete();
            }
            return self.execHardDelete();
        }

        /// Bulk soft delete: UPDATE deleted_at for every WHERE group (ORed),
        /// so soft_delete entities get the same batch semantics as hard
        /// delete. No hooks fire (management operation).
        fn execSoftDelete(self: *Self) ExecError!usize {
            if (info.policy) |p| {
                var ctx = self.privacy_ctx orelse return error.PrivacyDenied;
                ctx.op = .delete;
                const result = p.eval(ctx);
                if (result.decision == .deny) return error.PrivacyDenied;
                // The policy's row filters are part of the delete, not only its
                // allow/deny verdict. The hard path and the single-row
                // `DeleteBuilder.execSoftDelete` both append them; this path
                // checked the decision and dropped the filters, so a
                // soft-deleting entity whose policy scopes rows by a filter
                // could soft-delete rows outside that scope.
                const filters = result.getFilters();
                for (filters) |opaque_ptr| {
                    const pred: *const sql.Predicate = @ptrCast(@alignCast(opaque_ptr));
                    try self.appendScopePred(pred.*);
                }
            }
            try self.runInterceptors(.delete);
            // Asked after the policy and the interceptor chain, not before: an
            // injected `tenant_id = ?` is a predicate like any other, and a
            // scoped bulk delete with no caller `Where` is a legitimate call
            // (it means "every row this tenant may delete").
            try self.b.requirePredicate();

            // Each WHERE group becomes its own UPDATE (OR semantics across
            // groups); avoids pointer-based And/Or trees that would dangle.
            var total: usize = 0;
            for (self.b.groups.items) |g| {
                if (g.items.len == 0) continue;
                var builder = try sql.UpdateBuilder.initCapacity(self.allocator, self.driver.dialect(), info.table_name);
                defer builder.deinit();
                const sd_col = comptime softDeleteColumn(info);
                _ = try builder.setExpr(sd_col, dialect_expr.nowSecs(self.driver.dialect()));
                var has_scope: HasScopeBuf = .{};
                defer has_scope.deinit(self.allocator);
                for (g.items) |p| {
                    const scoped = try scopeHasNeighborsPred(infos, self.allocator, p, &has_scope, self.privacy_ctx, self.interceptors);
                    _ = try builder.where(scoped);
                }
                // Only live rows. The count is "rows this call moved to the
                // trash" — the same statement the hard path's DELETE makes —
                // so a row an earlier call (or another group) already trashed
                // must neither be rewritten to a fresh `deleted_at` nor
                // counted again. It also keeps a row matched by two ORed
                // groups from being counted twice. Added to the statement, not
                // into `g`, so `requirePredicate` above still refuses a call
                // that constrains nothing.
                _ = try builder.where(sql.IsNull(sd_col));
                const q = builder.query() catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.ExecFailed,
                };
                self.ensureDeadline();
                const start = nowUs();
                const res = try self.driver.execCtx(&self.execution_context, q.sql, q.args);
                if (self.logger.onExec) |log| {
                    log(.{
                        .sql = q.sql,
                        .args = q.args,
                        .duration_us = nowUs() - start,
                        .rows_affected = res.rows_affected,
                        .rows_affected_known = res.rows_affected_known,
                        .table_name = info.table_name,
                    });
                }
                total += res.rows_affected;
            }
            return total;
        }

        fn execHardDelete(self: *Self) ExecError!usize {
            if (info.policy) |p| {
                var ctx = self.privacy_ctx orelse return error.PrivacyDenied;
                ctx.op = .delete;
                const result = p.eval(ctx);
                if (result.decision == .deny) return error.PrivacyDenied;
                const filters = result.getFilters();
                for (filters) |opaque_ptr| {
                    const pred: *const sql.Predicate = @ptrCast(@alignCast(opaque_ptr));
                    try self.appendScopePred(pred.*);
                }
            }
            try self.runInterceptors(.delete);
            var hook_ctx = HookContext{
                .op = .delete,
                .table_name = info.table_name,
                .privacy = blk: {
                    var pc = self.privacy_ctx orelse privacy.PrivacyContext{};
                    pc.op = .delete;
                    break :blk pc;
                },
            };
            try rthook.globalBefore(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .delete) {
                    if (h.before) |f| try f(&hook_ctx);
                }
            }
            errdefer {
                rthook.globalAfter(&hook_ctx);
                for (self.hooks) |h| {
                    if (h.op == .delete) {
                        if (h.after) |f| f(&hook_ctx) catch |err| {
                            zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                        };
                    }
                }
            }

            // The builder owns the "no predicate" decision — the same rule the
            // soft-delete path asks, so both paths answer alike. Reached after
            // the policy and the interceptor chain (both can contribute
            // predicates), which is where the statement has always been built.
            try self.b.requirePredicate();
            var scoped_b = try sql.BulkDeleteBuilder.init(self.allocator, self.driver.dialect(), info.table_name);
            defer scoped_b.deinit();
            var has_scope: HasScopeBuf = .{};
            defer has_scope.deinit(self.allocator);
            for (self.b.groups.items, 0..) |g, gi| {
                if (gi > 0) _ = try scoped_b.next();
                for (g.items) |p| {
                    const scoped = try scopeHasNeighborsPred(infos, self.allocator, p, &has_scope, self.privacy_ctx, self.interceptors);
                    _ = try scoped_b.where(scoped);
                }
            }
            const q = scoped_b.query() catch |err| return switch (err) {
                error.NoPredicate => error.NoPredicate,
                else => mapBuildError(err),
            };
            self.ensureDeadline();
            const start = nowUs();
            const res = try self.driver.execCtx(&self.execution_context, q.sql, q.args);
            const duration_us: u64 = nowUs() - start;

            // After hooks on success.
            rthook.globalAfter(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .delete) {
                    if (h.after) |f| f(&hook_ctx) catch |err| {
                        zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                    };
                }
            }

            if (self.logger.onExec) |log| {
                log(.{
                    .sql = q.sql,
                    .args = q.args,
                    .duration_us = duration_us,
                    .rows_affected = res.rows_affected,
                    .rows_affected_known = res.rows_affected_known,
                    .table_name = info.table_name,
                });
            }

            return res.rows_affected;
        }
    };
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "Update builder basic" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const Upd = UpdateBuilder(&.{info}, info);

    var u = Upd.init(std.testing.allocator, undefined, &.{}, null);
    defer u.deinit();

    const bob: []const u8 = "bob";
    _ = try u.setFieldValue("name", bob);
    try std.testing.expectEqual(@as(usize, 1), u.values.items.len);

    _ = try u.Where(.{sql.EQ("id", .{ .int = 1 })});
    try std.testing.expectEqual(@as(usize, 1), u.predicates.items.len);
}

test "Delete builder basic" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const Del = DeleteBuilder(info);

    var d = Del.init(std.testing.allocator, undefined, &.{}, null);
    defer d.deinit();

    _ = try d.Where(.{sql.EQ("id", .{ .int = 1 })});
    try std.testing.expectEqual(@as(usize, 1), d.predicates.items.len);
}

test "Update builder SaveOne and Delete builder ExecOne compile" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const Upd = UpdateBuilder(&.{info}, info);
    const Del = DeleteBuilder(info);

    var u = Upd.init(std.testing.allocator, undefined, &.{}, null);
    defer u.deinit();
    const bob: []const u8 = "bob";
    _ = try u.setFieldValue("name", bob);
    _ = try u.Where(.{sql.EQ("id", .{ .int = 1 })});

    var d = Del.init(std.testing.allocator, undefined, &.{}, null);
    defer d.deinit();
    _ = try d.Where(.{sql.EQ("id", .{ .int = 1 })});

    // Compilation check only; actual execution requires a real driver.
    try std.testing.expectEqual(@as(usize, 1), u.values.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.predicates.items.len);
}

test "BulkUpdate builder basic" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const BulkUpd = BulkUpdateBuilder(info);

    var driver = try @import("../sql/sqlite.zig").SQLiteDriver.open(std.testing.allocator, ":memory:");
    defer driver.close();
    var u = BulkUpd.init(std.testing.allocator, driver.asDriver(), &.{}, null);
    defer u.deinit();

    _ = try u.Row(1);
    const alice: []const u8 = "alice";
    const bob: []const u8 = "bob";
    _ = try u.setFieldValue("name", alice);
    _ = try u.setFieldValue("age", 31);
    _ = try u.Row(2);
    _ = try u.setFieldValue("name", bob);

    try std.testing.expectEqual(@as(usize, 2), u.b.rows.items.len);
    try std.testing.expectEqual(@as(i64, 1), u.b.rows.items[0].id);
    try std.testing.expectEqual(@as(i64, 2), u.b.rows.items[1].id);
    try std.testing.expectEqual(@as(usize, 2), u.b.rows.items[0].sets.items.len);
    try std.testing.expectEqual(@as(usize, 1), u.b.rows.items[1].sets.items.len);
}

test "BulkUpdateBuilder.initCapacity is the fallible twin of init" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const User = schema("BuCapUser", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });
    const info = comptime fromSchema(User);
    const BulkUpd = BulkUpdateBuilder(info);

    var driver = try @import("../sql/sqlite.zig").SQLiteDriver.open(std.testing.allocator, ":memory:");
    defer driver.close();
    var u = try BulkUpd.initCapacity(std.testing.allocator, driver.asDriver(), &.{}, null);
    defer u.deinit();
    _ = try u.Row(9);
    _ = try u.setFieldValue("age", @as(i64, 40));
    try std.testing.expectEqual(@as(usize, 1), u.b.rows.items.len);
    try std.testing.expectEqual(@as(i64, 9), u.b.rows.items[0].id);
}

test "BulkDelete builder basic" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const BulkDel = BulkDeleteBuilder(info);

    var driver = try @import("../sql/sqlite.zig").SQLiteDriver.open(std.testing.allocator, ":memory:");
    defer driver.close();
    var d = try BulkDel.init(std.testing.allocator, driver.asDriver(), &.{}, null);
    defer d.deinit();

    _ = try d.Where(.{sql.EQ("id", .{ .int = 1 })});
    _ = try d.Next();
    _ = try d.Where(.{sql.EQ("id", .{ .int = 2 })});

    try std.testing.expectEqual(@as(usize, 2), d.b.groups.items.len);
    try std.testing.expectEqual(@as(usize, 1), d.b.groups.items[0].items.len);
    try std.testing.expectEqual(@as(usize, 1), d.b.groups.items[1].items.len);
}

test "bulk interceptor sinks dedupe the tenant EQ without suppressing a differing value" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const Doc = schema("BulkScopeDoc", .{
        .fields = &.{ field.String("title"), field.Int("tenant_id") },
    });
    const info = comptime fromSchema(Doc);

    var driver = try @import("../sql/sqlite.zig").SQLiteDriver.open(std.testing.allocator, ":memory:");
    defer driver.close();

    // Bulk UPDATE: the interceptor's EQ collapses into a caller predicate that
    // already pins the same (column, value) pair.
    {
        var chain = intercept.InterceptorChain.init(std.testing.allocator);
        defer chain.deinit();
        try chain.use(.{ .intercept = struct {
            fn f(_: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
                try view.whereEq("tenant_id", .{ .int = 1 });
            }
        }.f });

        var u = BulkUpdateBuilder(info).init(std.testing.allocator, driver.asDriver(), &.{}, null);
        defer u.deinit();
        u.interceptors = &chain;
        _ = try u.Row(1);
        _ = try u.setFieldValue("title", "x");
        _ = try u.b.where(sql.EQ("tenant_id", .{ .int = 1 }));
        try u.runInterceptors(.update);
        try std.testing.expectEqual(@as(usize, 1), u.b.predicates.items.len);

        // A *differing* value must still be appended: skipping the injected
        // predicate here would let a caller-supplied tenant column suppress
        // the interceptor's scope.
        var other = BulkUpdateBuilder(info).init(std.testing.allocator, driver.asDriver(), &.{}, null);
        defer other.deinit();
        other.interceptors = &chain;
        _ = try other.Row(1);
        _ = try other.setFieldValue("title", "x");
        _ = try other.b.where(sql.EQ("tenant_id", .{ .int = 2 }));
        try other.runInterceptors(.update);
        try std.testing.expectEqual(@as(usize, 2), other.b.predicates.items.len);
    }

    // Bulk DELETE: every ORed group gets the deduped EQ (or the value), since
    // the injected scope has to hold in each branch.
    {
        var chain = intercept.InterceptorChain.init(std.testing.allocator);
        defer chain.deinit();
        try chain.use(.{ .intercept = struct {
            fn f(_: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
                try view.whereEq("tenant_id", .{ .int = 1 });
            }
        }.f });

        var d = try BulkDeleteBuilder(info).init(std.testing.allocator, driver.asDriver(), &.{}, null);
        defer d.deinit();
        d.interceptors = &chain;
        _ = try d.Where(.{sql.EQ("tenant_id", .{ .int = 1 })});
        _ = try d.Next();
        _ = try d.Where(.{sql.EQ("title", .{ .string = "gone" })});
        try d.runInterceptors(.delete);
        try std.testing.expectEqual(@as(usize, 1), d.b.groups.items[0].items.len);
        // Second group had no tenant predicate, so the injected one is added.
        try std.testing.expectEqual(@as(usize, 2), d.b.groups.items[1].items.len);
    }
}

test "Update and delete execution methods expose explicit driver error unions" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const Upd = UpdateBuilder(&.{info}, info);
    const Del = DeleteBuilder(info);
    const BulkUpd = BulkUpdateBuilder(info);
    const BulkDel = BulkDeleteBuilder(info);
    const UpdateSaveError = sql_driver.Error || HookError || error{ PrivacyDenied, ImmutableField, ValidationFailed, InterceptFailed, NoFieldsToUpdate, ModifyRemovedPredicates, ModifyFailed };
    // The singleton sets carry `RowsAffectedUnknown` beside `NotFound`: a driver
    // that obtained no count cannot be read as "the row is gone".
    const SaveOneError = UpdateSaveError || error{ NotFound, NotSingular, RowsAffectedUnknown };
    const BulkSaveError = sql_driver.Error || HookError || error{ PrivacyDenied, ImmutableField, ValidationFailed, InterceptFailed, NoFieldsToUpdate };
    const ExecError = sql_driver.Error || HookError || error{ PrivacyDenied, InterceptFailed };
    const ExecOneError = ExecError || error{ NotFound, NotSingular, RowsAffectedUnknown };
    // Bulk delete refuses a call that constrains nothing, before any statement
    // is handed to the driver; `Delete.Exec` keeps its set, so this inequality
    // is asserted rather than papered over by widening the shared name.
    const BulkDeleteExecError = ExecError || error{NoPredicate};

    comptime {
        if (@typeInfo(@typeInfo(@TypeOf(Upd.Save)).@"fn".return_type.?).error_union.error_set != UpdateSaveError) @compileError("Update.Save error set is not explicit");
        if (@typeInfo(@typeInfo(@TypeOf(Upd.SaveOne)).@"fn".return_type.?).error_union.error_set != SaveOneError) @compileError("Update.SaveOne error set is not explicit");
        if (@typeInfo(@typeInfo(@TypeOf(Del.Exec)).@"fn".return_type.?).error_union.error_set != ExecError) @compileError("Delete.Exec error set is not explicit");
        if (@typeInfo(@typeInfo(@TypeOf(Del.ForceExec)).@"fn".return_type.?).error_union.error_set != ExecError) @compileError("Delete.ForceExec error set is not explicit");
        if (@typeInfo(@typeInfo(@TypeOf(Del.ExecOne)).@"fn".return_type.?).error_union.error_set != ExecOneError) @compileError("Delete.ExecOne error set is not explicit");
        if (@typeInfo(@typeInfo(@TypeOf(Del.ForceExecOne)).@"fn".return_type.?).error_union.error_set != ExecOneError) @compileError("Delete.ForceExecOne error set is not explicit");
        if (@typeInfo(@typeInfo(@TypeOf(BulkUpd.Save)).@"fn".return_type.?).error_union.error_set != BulkSaveError) @compileError("BulkUpdate.Save error set is not explicit");
        if (@typeInfo(@typeInfo(@TypeOf(BulkDel.Exec)).@"fn".return_type.?).error_union.error_set != BulkDeleteExecError) @compileError("BulkDelete.Exec error set is not explicit");
    }
}

test "setExprArgs atomic stock decrement prevents oversell" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;

    const Sku = Schema("Sku", .{
        .fields = &.{
            field.Int("stock"),
            field.Version("version"),
        },
    });
    const info = comptime fromSchema(Sku);
    const infos = &[_]TypeInfo{info};

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const EntityClient = client_mod.EntityClient(infos, info);
    const client = EntityClient.init(allocator, driver.asDriver());

    // Seed stock = 10.
    {
        var b = try client.Create();
        defer b.deinit();
        _ = try b.setFieldValue("stock", @as(i64, 10));
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }

    const preds = client.predicates;

    // Atomic decrement: SET stock = stock - ? WHERE id = ? AND stock >= ?.
    {
        var u = client.Update();
        defer u.deinit();
        _ = try u.setExprArgs("stock", "stock - ?", &.{.{ .int = 3 }});
        _ = try u.Where(.{ preds.idEQ(.{ .int = 1 }), preds.stockGTE(.{ .int = 3 }) });
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }

    // Second decrement of 5 succeeds (7 >= 5).
    {
        var u = client.Update();
        defer u.deinit();
        _ = try u.setExprArgs("stock", "stock - ?", &.{.{ .int = 5 }});
        _ = try u.Where(.{ preds.idEQ(.{ .int = 1 }), preds.stockGTE(.{ .int = 5 }) });
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }

    // Oversell attempt: stock 2 < 3 -> 0 rows affected, stock unchanged.
    {
        var u = client.Update();
        defer u.deinit();
        _ = try u.setExprArgs("stock", "stock - ?", &.{.{ .int = 3 }});
        _ = try u.Where(.{ preds.idEQ(.{ .int = 1 }), preds.stockGTE(.{ .int = 3 }) });
        try std.testing.expectEqual(@as(usize, 0), try u.Save());
    }

    var q = client.Query();
    defer q.deinit();
    _ = try q.Where(.{preds.idEQ(.{ .int = 1 })});
    var found = try q.All();
    defer {
        for (found.items) |*e| deinitEntity(infos, info, e, allocator);
        found.deinit();
    }
    try std.testing.expectEqual(@as(i64, 2), found.items[0].stock);
}

test "setExprArgs with clamping expression (GREATEST-style floor at zero)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;

    const Sku = Schema("SkuClamp", .{
        .fields = &.{field.Int("stock")},
    });
    const info = comptime fromSchema(Sku);
    const infos = &[_]TypeInfo{info};

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const EntityClient = client_mod.EntityClient(infos, info);
    const client = EntityClient.init(allocator, driver.asDriver());

    {
        var b = try client.Create();
        defer b.deinit();
        _ = try b.setFieldValue("stock", @as(i64, 4));
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
    }

    const preds = client.predicates;

    // SQLite spells GREATEST as the multi-arg max() scalar; MySQL/PG use
    // GREATEST(num - ?, 0) — the fluent shape is identical across dialects.
    {
        var u = client.Update();
        defer u.deinit();
        _ = try u.setExprArgs("stock", "MAX(stock - ?, 0)", &.{.{ .int = 10 }});
        _ = try u.Where(.{preds.idEQ(.{ .int = 1 })});
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }

    var q = client.Query();
    defer q.deinit();
    var found = try q.All();
    defer {
        for (found.items) |*e| deinitEntity(infos, info, e, allocator);
        found.deinit();
    }
    // Decrement of 10 against stock 4 clamps at 0 instead of going negative.
    try std.testing.expectEqual(@as(i64, 0), found.items[0].stock);
}

test "maskSensitiveArgs masks sensitive field values in logs" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const User = Schema("User9", .{
        .fields = &.{
            field.String("name"),
            field.String("api_key").Sensitive(),
        },
    });
    const info = comptime fromSchema(User);
    const values = [_]FieldValue{
        .{ .name = "api_key", .value = .{ .string = "sk-secret" } },
        .{ .name = "name", .value = .{ .string = "alice" } },
    };
    const expr_values = [_]FieldExpr{
        .{ .name = "api_key", .expr = "COALESCE(?, 'none')", .args = &.{.{ .string = "sk-expr-secret" }} },
    };
    const args = [_]sql.Value{
        .{ .string = "sk-secret" },
        .{ .string = "alice" },
        .{ .string = "sk-expr-secret" },
        .{ .int = 7 },
    };
    const masked = try maskSensitiveArgs(allocator, info, &values, &expr_values, &args, null, 0);
    defer allocator.free(masked);
    try std.testing.expectEqualStrings("***", masked[0].string);
    try std.testing.expectEqualStrings("alice", masked[1].string);
    try std.testing.expectEqualStrings("***", masked[2].string);
    try std.testing.expectEqual(@as(i64, 7), masked[3].int);
}

test "AuditMixin auto-fills created_by/updated_by from privacy context" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;
    const AuditMixin = @import("../core/mixin.zig").AuditMixin;

    const Note = Schema("NoteAudit", .{
        .fields = &.{field.String("body")},
        .mixins = &.{AuditMixin},
    });
    const info = comptime fromSchema(Note);
    const infos = &[_]TypeInfo{info};

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const base = client_mod.EntityClient(infos, info).init(allocator, driver.asDriver());
    const preds = base.predicates;

    const note_id = id: {
        const client = base.withContext(.{ .user_id = 7 });
        var b = try client.Create();
        defer b.deinit();
        _ = try b.setFieldValue("body", "hello");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
        try std.testing.expectEqual(@as(?i64, 7), row.created_by);
        try std.testing.expectEqual(@as(?i64, 7), row.updated_by);
        break :id row.id;
    };

    const client9 = base.withContext(.{ .user_id = 9 });
    {
        var u = client9.Update();
        defer u.deinit();
        _ = try u.setFieldValue("body", "hello2");
        _ = try u.Where(.{preds.idEQ(.{ .int = note_id })});
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }

    var q = base.Query();
    defer q.deinit();
    _ = try q.Where(.{preds.idEQ(.{ .int = note_id })});
    var rows = try q.All();
    defer {
        for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
        rows.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    try std.testing.expectEqual(@as(?i64, 7), rows.items[0].created_by);
    try std.testing.expectEqual(@as(?i64, 9), rows.items[0].updated_by);
}

test "soft-delete restore brings the row back" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;

    const Post = Schema("PostSoft", .{
        .fields = &.{field.String("title")},
        .mixins = &.{@import("../core/mixin.zig").SoftDeleteMixin},
        .soft_delete = true,
    });
    const info = comptime fromSchema(Post);
    const infos = &[_]TypeInfo{info};

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const client = client_mod.EntityClient(infos, info).init(allocator, driver.asDriver());
    const preds = client.predicates;

    const post_id = id: {
        var b = try client.Create();
        defer b.deinit();
        _ = try b.setFieldValue("title", "hello");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
        break :id row.id;
    };

    // Soft delete.
    {
        var d = client.Delete();
        defer d.deinit();
        _ = try d.Where(.{preds.idEQ(.{ .int = post_id })});
        try std.testing.expectEqual(@as(usize, 1), try d.Exec());
    }
    // Hidden from normal queries.
    {
        var q = client.Query();
        defer q.deinit();
        var rows = try q.All();
        defer {
            for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
            rows.deinit();
        }
        try std.testing.expectEqual(@as(usize, 0), rows.items.len);
    }
    // Visible with WithTrashed.
    {
        var q = client.Query();
        defer q.deinit();
        _ = q.WithTrashed();
        var rows = try q.All();
        defer {
            for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
            rows.deinit();
        }
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    }
    // Restore brings it back.
    {
        var d = client.Delete();
        defer d.deinit();
        try std.testing.expect(try d.Restore(post_id));
    }
    {
        var q = client.Query();
        defer q.deinit();
        var rows = try q.All();
        defer {
            for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
            rows.deinit();
        }
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqualStrings("hello", rows.items[0].title);
    }
}

test "BulkDelete soft_delete performs bulk soft delete" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;

    const Post = Schema("PostSoftBulk", .{
        .fields = &.{field.String("title")},
        .mixins = &.{@import("../core/mixin.zig").SoftDeleteMixin},
        .soft_delete = true,
    });
    const info = comptime fromSchema(Post);
    const infos = &[_]TypeInfo{info};

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const client = client_mod.EntityClient(infos, info).init(allocator, driver.asDriver());
    const preds = client.predicates;

    var ids: [3]i64 = undefined;
    for (&ids) |*out| {
        var b = try client.Create();
        defer b.deinit();
        _ = try b.setFieldValue("title", "t");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
        out.* = row.id;
    }

    var d = try BulkDeleteBuilder(info).init(allocator, driver.asDriver(), &.{}, null);
    defer d.deinit();
    for (ids) |id| {
        _ = try d.Next();
        _ = try d.Where(.{preds.idEQ(.{ .int = id })});
    }
    try std.testing.expectEqual(@as(usize, 3), try d.Exec());

    // All rows hidden from normal queries, visible with trashed.
    {
        var q = client.Query();
        defer q.deinit();
        var rows = try q.All();
        defer {
            for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
            rows.deinit();
        }
        try std.testing.expectEqual(@as(usize, 0), rows.items.len);
    }
    {
        var q = client.Query();
        defer q.deinit();
        _ = q.WithTrashed();
        var rows = try q.All();
        defer {
            for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
            rows.deinit();
        }
        try std.testing.expectEqual(@as(usize, 3), rows.items.len);
    }
}

test "BulkDelete with no predicate is the same named error on soft- and hard-deleting entities" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;
    const SoftDeleteMixin = @import("../core/mixin.zig").SoftDeleteMixin;

    // Two schemas that differ in exactly one thing — `soft_delete` — because the
    // whole point is that the predicate-less call no longer does.
    const HardRow = Schema("BulkNoPredHard", .{ .fields = &.{field.String("title")} });
    const SoftRow = Schema("BulkNoPredSoft", .{
        .fields = &.{field.String("title")},
        .mixins = &.{SoftDeleteMixin},
        .soft_delete = true,
    });

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();

    inline for (.{ HardRow, SoftRow }) |S| {
        const info = comptime fromSchema(S);
        const infos = &[_]TypeInfo{info};
        try migrate.migrateSchema(allocator, driver.asDriver(), infos);
        const client = client_mod.EntityClient(infos, info).init(allocator, driver.asDriver());

        for (0..3) |_| {
            var b = try client.Create();
            defer b.deinit();
            _ = try b.setFieldValue("title", "t");
            var row = try b.Save();
            defer deinitEntity(infos, info, &row, allocator);
        }

        // No `Where` at all: used to be "delete every row" on the hard-deleting
        // entity and a silent 0 on the soft-deleting one.
        {
            var d = try client.BulkDelete();
            defer d.deinit();
            try std.testing.expectError(error.NoPredicate, d.Exec());
        }
        // A group that was opened and never filled constrains just as little.
        {
            var d = try client.BulkDelete();
            defer d.deinit();
            _ = try d.Next();
            try std.testing.expectError(error.NoPredicate, d.Exec());
        }

        // Nothing was touched in either sense: the same three rows are visible
        // without asking for trashed ones.
        var q = client.Query();
        defer q.deinit();
        var rows = try q.All();
        defer {
            for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
            rows.deinit();
        }
        try std.testing.expectEqual(@as(usize, 3), rows.items.len);
    }
}

test "BulkDelete with predicates keeps its semantics on soft- and hard-deleting entities" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;
    const SoftDeleteMixin = @import("../core/mixin.zig").SoftDeleteMixin;

    const HardRow = Schema("BulkPredHard", .{ .fields = &.{ field.String("title"), field.Int("n") } });
    const SoftRow = Schema("BulkPredSoft", .{
        .fields = &.{ field.String("title"), field.Int("n") },
        .mixins = &.{SoftDeleteMixin},
        .soft_delete = true,
    });

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();

    inline for (.{ HardRow, SoftRow }) |S| {
        const info = comptime fromSchema(S);
        const infos = &[_]TypeInfo{info};
        try migrate.migrateSchema(allocator, driver.asDriver(), infos);
        const client = client_mod.EntityClient(infos, info).init(allocator, driver.asDriver());
        const preds = client.predicates;

        const seed = [_]struct { title: []const u8, n: i64 }{
            .{ .title = "a", .n = 1 },
            .{ .title = "b", .n = 2 },
            .{ .title = "b", .n = 3 },
            .{ .title = "c", .n = 4 },
        };
        for (seed) |row_data| {
            var b = try client.Create();
            defer b.deinit();
            _ = try b.setFieldValue("title", row_data.title);
            _ = try b.setFieldValue("n", row_data.n);
            var row = try b.Save();
            defer deinitEntity(infos, info, &row, allocator);
        }

        // Two predicates in one group are ANDed: only the row matching both goes.
        {
            var d = try client.BulkDelete();
            defer d.deinit();
            _ = try d.Where(.{ preds.titleEQ(.{ .string = "b" }), preds.nGTE(.{ .int = 3 }) });
            try std.testing.expectEqual(@as(usize, 1), try d.Exec());
        }
        {
            var q = client.Query();
            defer q.deinit();
            var rows = try q.All();
            defer {
                for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
                rows.deinit();
            }
            try std.testing.expectEqual(@as(usize, 3), rows.items.len);
        }

        // Groups are ORed: one row per group goes (the two predicates are
        // deliberately disjoint from each other *and* from the row above, so the
        // two paths' row counts are exactly comparable — see the note below).
        {
            var d = try client.BulkDelete();
            defer d.deinit();
            _ = try d.Where(.{preds.titleEQ(.{ .string = "a" })});
            _ = try d.Next();
            _ = try d.Where(.{preds.nGTE(.{ .int = 4 })});
            try std.testing.expectEqual(@as(usize, 2), try d.Exec());
        }

        // Hidden from a normal query on both kinds of entity, but a soft-deleting
        // entity still has all four rows when trashed ones are asked for — the
        // statement was `UPDATE … SET deleted_at`, not a `DELETE`. A hard-deleting
        // entity has only the untouched row left, which is the difference between
        // the two paths (and only that) that this test exists to keep.
        {
            var q = client.Query();
            defer q.deinit();
            var rows = try q.All();
            defer {
                for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
                rows.deinit();
            }
            try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        }
        {
            var q = client.Query();
            defer q.deinit();
            _ = q.WithTrashed();
            var rows = try q.All();
            defer {
                for (rows.items) |*e| deinitEntity(infos, info, e, allocator);
                rows.deinit();
            }
            const expected: usize = if (info.soft_delete) 4 else 1;
            try std.testing.expectEqual(expected, rows.items.len);
        }
    }
}

test "updated_at auto-maintained by UpdateBuilder (TimeMixin)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;
    const TimeMixin = @import("../core/mixin.zig").TimeMixin;

    const Note = Schema("Note", .{
        .fields = &.{
            field.String("body"),
        },
        .mixins = &.{TimeMixin},
    });
    const info = comptime fromSchema(Note);
    const infos = &[_]TypeInfo{info};

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const EntityClient = client_mod.EntityClient(infos, info);
    const client = EntityClient.init(allocator, driver.asDriver());
    const preds = client.predicates;

    // Create without timestamps: DB default fills created_at/updated_at.
    const note_id = id: {
        var b = try client.Create();
        defer b.deinit();
        _ = try b.setFieldValue("body", "hello");
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
        break :id row.id;
    };
    var q1 = client.Query();
    defer q1.deinit();
    var after_create = (try q1.First()) orelse return error.NoRow;
    defer deinitEntity(infos, info, &after_create, allocator);
    try std.testing.expect(after_create.created_at != null);
    const created_ms = after_create.created_at.?;

    // Update without touching updated_at: auto-refresh.
    {
        var u = client.Update();
        defer u.deinit();
        _ = try u.setFieldValue("body", "hello2");
        _ = try u.Where(.{preds.idEQ(.{ .int = note_id })});
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }
    var q2 = client.Query();
    defer q2.deinit();
    var after_update = (try q2.First()) orelse return error.NoRow;
    defer deinitEntity(infos, info, &after_update, allocator);
    try std.testing.expect(after_update.updated_at != null);
    try std.testing.expect(after_update.updated_at.? >= created_ms);

    // Explicit updated_at wins over the auto-maintenance.
    {
        var u = client.Update();
        defer u.deinit();
        _ = try u.setFieldValue("body", "hello3");
        _ = try u.setFieldValue("updated_at", @as(i64, 42));
        _ = try u.Where(.{preds.idEQ(.{ .int = note_id })});
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }
    var q3 = client.Query();
    defer q3.deinit();
    var after_explicit = (try q3.First()) orelse return error.NoRow;
    defer deinitEntity(infos, info, &after_explicit, allocator);
    try std.testing.expectEqual(@as(?i64, 42), after_explicit.updated_at);
}

// ------------------------------------------------------------------
// Edge write tests
// ------------------------------------------------------------------

const m2m_test_step = graph_step.Step{
    .from_table = "user",
    .from_column = "id",
    .to_table = "group",
    .to_column = "id",
    .edge_rel = .m2m,
    .edge_table = "user_group",
    .edge_columns = &[_][]const u8{ "group_id", "user_id" },
    .inverse = false,
};

const o2m_test_step = graph_step.Step{
    .from_table = "user",
    .from_column = "id",
    .to_table = "car",
    .to_column = "id",
    .edge_rel = .o2m,
    .edge_table = "car",
    .edge_columns = &[_][]const u8{"owner_id"},
    .inverse = false,
};

test "edge write SQL shape: M2M add is idempotent per dialect" {
    const allocator = std.testing.allocator;
    const preds = [_]sql.Predicate{sql.EQ("id", .{ .int = 1 })};

    {
        var q = try buildM2MAddQuery(allocator, Dialect.sqlite, m2m_test_step, "user", .{ .int = 9 }, &preds);
        defer q.deinit();
        try std.testing.expectEqualStrings(
            "INSERT OR IGNORE INTO \"user_group\" (\"user_id\", \"group_id\") SELECT \"id\", ? FROM \"user\" WHERE \"id\" = ?",
            q.sql,
        );
        try std.testing.expectEqual(@as(usize, 2), q.args.len);
        try std.testing.expectEqual(@as(i64, 9), q.args[0].int);
        try std.testing.expectEqual(@as(i64, 1), q.args[1].int);
    }
    {
        var q = try buildM2MAddQuery(allocator, Dialect.postgres, m2m_test_step, "user", .{ .int = 9 }, &preds);
        defer q.deinit();
        try std.testing.expectEqualStrings(
            "INSERT INTO \"user_group\" (\"user_id\", \"group_id\") SELECT \"id\", $1 FROM \"user\" WHERE \"id\" = $2 ON CONFLICT DO NOTHING",
            q.sql,
        );
    }
    {
        var q = try buildM2MAddQuery(allocator, Dialect.mysql, m2m_test_step, "user", .{ .int = 9 }, &preds);
        defer q.deinit();
        try std.testing.expectEqualStrings(
            "INSERT IGNORE INTO `user_group` (`user_id`, `group_id`) SELECT `id`, ? FROM `user` WHERE `id` = ?",
            q.sql,
        );
    }
}

test "edge write SQL shape: M2M remove and clear scope by source subquery" {
    const allocator = std.testing.allocator;
    const preds = [_]sql.Predicate{sql.EQ("id", .{ .int = 1 })};

    {
        var q = try buildM2MRemoveQuery(allocator, Dialect.sqlite, m2m_test_step, "user", &.{ .{ .int = 2 }, .{ .int = 3 } }, &preds);
        defer q.deinit();
        try std.testing.expectEqualStrings(
            "DELETE FROM \"user_group\" WHERE \"group_id\" IN (?, ?) AND \"user_id\" IN (SELECT \"id\" FROM \"user\" WHERE \"id\" = ?)",
            q.sql,
        );
        try std.testing.expectEqual(@as(usize, 3), q.args.len);
    }
    {
        var q = try buildM2MClearQuery(allocator, Dialect.postgres, m2m_test_step, "user", &preds);
        defer q.deinit();
        try std.testing.expectEqualStrings(
            "DELETE FROM \"user_group\" WHERE \"user_id\" IN (SELECT \"id\" FROM \"user\" WHERE \"id\" = $1)",
            q.sql,
        );
    }
}

test "edge write SQL shape: O2M detach and attach" {
    const allocator = std.testing.allocator;
    const preds = [_]sql.Predicate{sql.EQ("id", .{ .int = 1 })};
    const soft_preds = [_]sql.Predicate{sql.IsNull("deleted_at")};
    const tenant_preds = [_]sql.Predicate{sql.EQ("tenant_id", .{ .int = 7 })};

    {
        var q = try buildTargetDetachQuery(allocator, Dialect.sqlite, o2m_test_step, "user", &.{}, &preds);
        defer q.deinit();
        try std.testing.expectEqualStrings(
            "UPDATE \"car\" SET \"owner_id\" = ? WHERE \"owner_id\" IN (SELECT \"id\" FROM \"user\" WHERE \"id\" = ?)",
            q.sql,
        );
    }
    {
        var q = try buildTargetDetachQuery(allocator, Dialect.sqlite, o2m_test_step, "user", &soft_preds, &preds);
        defer q.deinit();
        try std.testing.expectEqualStrings(
            "UPDATE \"car\" SET \"owner_id\" = ? WHERE \"owner_id\" IN (SELECT \"id\" FROM \"user\" WHERE \"id\" = ?) AND \"deleted_at\" IS NULL",
            q.sql,
        );
    }
    {
        var q = try buildTargetAttachQuery(allocator, Dialect.postgres, o2m_test_step, "user", &.{}, &.{ .{ .int = 5 }, .{ .int = 6 } }, &preds);
        defer q.deinit();
        try std.testing.expectEqualStrings(
            "UPDATE \"car\" SET \"owner_id\" = (SELECT \"id\" FROM \"user\" WHERE \"id\" = $1) WHERE \"id\" IN ($2, $3)",
            q.sql,
        );
    }
    {
        var q = try buildTargetAttachQuery(allocator, Dialect.postgres, o2m_test_step, "user", &tenant_preds, &.{ .{ .int = 5 }, .{ .int = 6 } }, &preds);
        defer q.deinit();
        try std.testing.expectEqualStrings(
            "UPDATE \"car\" SET \"owner_id\" = (SELECT \"id\" FROM \"user\" WHERE \"id\" = $1) WHERE \"id\" IN ($2, $3) AND \"tenant_id\" = $4",
            q.sql,
        );
    }
}

test "UpdateBuilder registers edge writes and reuses source predicates" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const edge_mod = @import("../core/edge.zig");
    const buildGraph = @import("graph.zig").buildGraph;

    const CarBase = schema("EwCar", .{
        .fields = &.{ field.String("model"), field.Int("owner_id").Optional() },
    });
    const GroupBase = schema("EwGroup", .{
        .fields = &.{field.String("name")},
    });
    const UserBase = schema("EwUser", .{
        .fields = &.{field.String("name")},
    });
    const Car = struct {
        pub const schema_name = CarBase.schema_name;
        pub const fields = CarBase.fields;
        pub const edges = &.{edge_mod.From("owner", UserBase).Ref("cars")};
        pub const indexes = CarBase.indexes;
    };
    const Group = struct {
        pub const schema_name = GroupBase.schema_name;
        pub const fields = GroupBase.fields;
        pub const edges = &.{edge_mod.To("users", UserBase)};
        pub const indexes = GroupBase.indexes;
    };
    const User = struct {
        pub const schema_name = UserBase.schema_name;
        pub const fields = UserBase.fields;
        pub const edges = &.{ edge_mod.To("cars", CarBase), edge_mod.To("groups", GroupBase) };
        pub const indexes = UserBase.indexes;
    };

    const graph = comptime buildGraph(&.{ User, Car, Group });
    const infos = graph.types;
    const user_info = comptime findTypeInfo(infos, "EwUser");
    const Upd = UpdateBuilder(infos, user_info);

    var u = Upd.init(std.testing.allocator, undefined, &.{}, null);
    defer u.deinit();

    _ = try u.AddEdgeIDs("groups", &.{1});
    _ = try u.RemoveEdgeIDs("groups", &.{2});
    _ = try u.ClearEdge("groups");
    _ = try u.SetEdgeIDs("cars", &.{3});
    _ = try u.ClearEdge("cars");
    try std.testing.expectEqual(@as(usize, 5), u.edge_actions.items.len);
    try std.testing.expectEqual(EdgeOp.add_ids, u.edge_actions.items[0].op);
    try std.testing.expectEqual(EdgeOp.set_ids, u.edge_actions.items[3].op);
}

// ------------------------------------------------------------------
// The decision points that read `Result.rows_affected`
// ------------------------------------------------------------------

/// A driver whose `exec` answers `0` rows **without having counted any** — the
/// shape SQLite produces for a non-DML, MySQL for an unconsumed result set and
/// PostgreSQL for a command that publishes no tag. Nothing in-tree reaches a
/// versioned UPDATE this way on a real server, so the guard that keeps such a
/// result from being read as a lost update is only observable through a driver
/// that says "no count" on purpose.
const UncountedDriver = struct {
    /// The first bytes of the statement `exec` was handed. Copied rather than
    /// kept as a slice: `QueryResult.sql` borrows from the builder, which the
    /// caller has already deinit'd by the time a test looks at it.
    sql_prefix: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    exec_calls: usize = 0,
    /// Whether `exec` claims to have obtained a count. The default is the case
    /// this driver exists for: a statement whose count the driver could not
    /// read, which `driver.Result` says must answer `0` but which a driver may
    /// answer with a placeholder.
    known: bool = false,
    /// The count `exec` reports when `known`.
    rows: usize = 0,
    /// What the driver puts in `rows_affected` while saying it has no count.
    /// A conforming driver only ever answers 0 here; a non-zero placeholder is
    /// the single case in which reading the count alone and reading the flag
    /// disagree.
    rows_while_unknown: usize = 0,

    fn execFn(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, query_sql: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
        const self: *UncountedDriver = @ptrCast(@alignCast(ptr));
        self.exec_calls += 1;
        @memcpy(self.sql_prefix[0..@min(query_sql.len, self.sql_prefix.len)], query_sql[0..@min(query_sql.len, self.sql_prefix.len)]);
        return .{
            .rows_affected = if (self.known) self.rows else self.rows_while_unknown,
            .rows_affected_known = self.known,
            .last_insert_id = null,
        };
    }

    fn queryFn(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
        return error.QueryFailed;
    }

    fn beginTxFn(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
        return error.TxFailed;
    }

    fn savepointFn(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
        return error.TxFailed;
    }

    fn closeFn(_: *anyopaque) void {}

    fn dialectFn(_: *anyopaque) Dialect {
        return .sqlite;
    }

    fn pingFn(_: *anyopaque) sql_driver.Error!void {}

    fn inTxFn(_: *anyopaque) bool {
        return false;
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

    fn asDriver(self: *UncountedDriver) sql_driver.Driver {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

test "a versioned UPDATE the driver could not count is not reported as a lost update" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const Doc = Schema("UncountedDoc", .{
        .fields = &.{
            field.Int("id"),
            field.String("title"),
            field.Version("version"),
        },
    });
    const info = comptime fromSchema(Doc);
    const Upd = UpdateBuilder(&.{info}, info);
    const Del = DeleteBuilder(info);

    var mock = UncountedDriver{};

    // A version lock turns the zero into `error.OptimisticLockConflict`. The
    // zero here is not "the versioned row is gone" — the driver never counted —
    // so the write must stand, and `Save` reports the placeholder it was given.
    {
        var u = Upd.init(std.testing.allocator, mock.asDriver(), &.{}, null);
        defer u.deinit();
        _ = try u.setFieldValue("title", "edited");
        _ = try u.setFieldValue("version", @as(i64, 3));
        try std.testing.expectEqual(@as(usize, 0), try u.Save());
        try std.testing.expectEqual(@as(usize, 1), mock.exec_calls);
        try std.testing.expect(std.mem.eql(u8, mock.sql_prefix[0..6], "UPDATE"));
    }
    {
        var d = Del.init(std.testing.allocator, mock.asDriver(), &.{}, null);
        defer d.deinit();
        _ = d.setVersion(3);
        try std.testing.expectEqual(@as(usize, 0), try d.Exec());
        try std.testing.expectEqual(@as(usize, 2), mock.exec_calls);
        try std.testing.expect(std.mem.eql(u8, mock.sql_prefix[0..6], "DELETE"));
    }

    // The same statement with a count the driver *did* obtain keeps its meaning:
    // this is the direction the versioned path must not lose.
    {
        var counted = UncountedDriver{ .known = true, .rows = 0 };
        var u = Upd.init(std.testing.allocator, counted.asDriver(), &.{}, null);
        defer u.deinit();
        _ = try u.setFieldValue("title", "edited");
        _ = try u.setFieldValue("version", @as(i64, 3));
        try std.testing.expectError(error.OptimisticLockConflict, u.Save());
    }

    // `Restore` answers "a row was restored" from the same count, and with no
    // count in hand that claim cannot be made. A conforming driver puts 0 in
    // `rows_affected` while it says it has no count, and 0 already answers
    // false; the placeholder below is deliberately non-zero, which is the only
    // shape in which reading the flag and reading the number disagree.
    {
        const Post = Schema("UncountedPost", .{
            .fields = &.{
                field.Int("id"),
                field.String("title"),
            },
            .mixins = &.{@import("../core/mixin.zig").SoftDeleteMixin},
            .soft_delete = true,
        });
        const post_info = comptime fromSchema(Post);
        const PostDel = DeleteBuilder(post_info);

        var d = PostDel.init(std.testing.allocator, mock.asDriver(), &.{}, null);
        defer d.deinit();
        try std.testing.expect(!try d.Restore(1));

        var placeholder = UncountedDriver{ .rows_while_unknown = 7 };
        var d2 = PostDel.init(std.testing.allocator, placeholder.asDriver(), &.{}, null);
        defer d2.deinit();
        try std.testing.expect(!try d2.Restore(1));

        // The same placeholder does not turn a versioned UPDATE into a lost
        // update either: the flag decides, not the number beside it.
        var u = Upd.init(std.testing.allocator, placeholder.asDriver(), &.{}, null);
        defer u.deinit();
        _ = try u.setFieldValue("title", "edited");
        _ = try u.setFieldValue("version", @as(i64, 3));
        try std.testing.expectEqual(@as(usize, 7), try u.Save());
    }
}

test "a write the driver could not count reaches the log without a row count" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    // What the logger saw lives at container level: the callbacks carry no
    // user pointer (same shape as `client.zig`'s SqlSink).
    const Seen = struct {
        var calls: usize = 0;
        var known: bool = true;

        fn onExec(ctx: LogContext) void {
            calls += 1;
            known = ctx.rows_affected_known;
        }

        fn reset() void {
            calls = 0;
            known = true;
        }
    };

    const Doc = Schema("UncountedLogDoc", .{
        .fields = &.{
            field.Int("id"),
            field.String("title"),
            field.Version("version"),
        },
    });
    const doc_info = comptime fromSchema(Doc);
    const Upd = UpdateBuilder(&.{doc_info}, doc_info);
    const Del = DeleteBuilder(doc_info);

    const Post = Schema("UncountedLogPost", .{
        .fields = &.{
            field.Int("id"),
            field.String("title"),
        },
        .mixins = &.{@import("../core/mixin.zig").SoftDeleteMixin},
        .soft_delete = true,
    });
    const post_info = comptime fromSchema(Post);
    const PostDel = DeleteBuilder(post_info);

    // The three `onExec` sinks carry `Result.rows_affected_known` through: a
    // statement whose count the driver never obtained has a placeholder in the
    // number, and a log line printing it as `0` claims the write matched
    // nothing.
    {
        Seen.reset();
        var mock = UncountedDriver{};
        var u = Upd.init(std.testing.allocator, mock.asDriver(), &.{}, null);
        defer u.deinit();
        u.logger = .{ .onExec = Seen.onExec };
        _ = try u.setFieldValue("title", "edited");
        _ = try u.setFieldValue("version", @as(i64, 3));
        _ = try u.Save();

        try std.testing.expectEqual(@as(usize, 1), Seen.calls);
        try std.testing.expect(!Seen.known);
    }
    {
        Seen.reset();
        var mock = UncountedDriver{};
        var d = PostDel.init(std.testing.allocator, mock.asDriver(), &.{}, null);
        defer d.deinit();
        d.logger = .{ .onExec = Seen.onExec };
        _ = try d.Exec();

        try std.testing.expectEqual(@as(usize, 1), Seen.calls);
        try std.testing.expect(!Seen.known);
    }
    {
        Seen.reset();
        var mock = UncountedDriver{};
        var d = Del.init(std.testing.allocator, mock.asDriver(), &.{}, null);
        defer d.deinit();
        d.logger = .{ .onExec = Seen.onExec };
        _ = try d.Exec();

        try std.testing.expectEqual(@as(usize, 1), Seen.calls);
        try std.testing.expect(!Seen.known);
    }
}

test "the singleton write paths refuse a count the driver never obtained" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const Doc = Schema("OneDoc", .{
        .fields = &.{
            field.Int("id"),
            field.String("title"),
        },
    });
    const doc_info = comptime fromSchema(Doc);
    const Upd = UpdateBuilder(&.{doc_info}, doc_info);
    const Del = DeleteBuilder(doc_info);

    const Post = Schema("OnePost", .{
        .fields = &.{
            field.Int("id"),
            field.String("title"),
        },
        .mixins = &.{@import("../core/mixin.zig").SoftDeleteMixin},
        .soft_delete = true,
    });
    const post_info = comptime fromSchema(Post);
    const PostDel = DeleteBuilder(post_info);

    // Each singleton asks "did exactly one row move?", and a driver that never
    // obtained a count cannot answer it: the `0` it leaves in `rows_affected`
    // is a placeholder, and reading it as `NotFound` tells the caller a row is
    // gone when the driver never said so. All three are covered, and on both
    // delete paths because `ForceExecOne` skips the soft-delete branch.
    {
        var mock = UncountedDriver{};
        var u = Upd.init(std.testing.allocator, mock.asDriver(), &.{}, null);
        defer u.deinit();
        _ = try u.setFieldValue("title", "edited");
        try std.testing.expectError(error.RowsAffectedUnknown, u.SaveOne());
    }
    {
        var mock = UncountedDriver{};
        var d = Del.init(std.testing.allocator, mock.asDriver(), &.{}, null);
        defer d.deinit();
        try std.testing.expectError(error.RowsAffectedUnknown, d.ExecOne());
    }
    {
        var mock = UncountedDriver{};
        var d = PostDel.init(std.testing.allocator, mock.asDriver(), &.{}, null);
        defer d.deinit();
        try std.testing.expectError(error.RowsAffectedUnknown, d.ExecOne());
    }
    {
        var mock = UncountedDriver{};
        var d = PostDel.init(std.testing.allocator, mock.asDriver(), &.{}, null);
        defer d.deinit();
        try std.testing.expectError(error.RowsAffectedUnknown, d.ForceExecOne());
    }

    // A non-zero placeholder beside "I did not count" is still not a count, so
    // `NotSingular` is wrong here too: the flag decides, not the number.
    {
        var placeholder = UncountedDriver{ .rows_while_unknown = 7 };
        var u = Upd.init(std.testing.allocator, placeholder.asDriver(), &.{}, null);
        defer u.deinit();
        _ = try u.setFieldValue("title", "edited");
        try std.testing.expectError(error.RowsAffectedUnknown, u.SaveOne());

        var d = Del.init(std.testing.allocator, placeholder.asDriver(), &.{}, null);
        defer d.deinit();
        try std.testing.expectError(error.RowsAffectedUnknown, d.ExecOne());
    }

    // The controls: a count the driver *did* obtain keeps every meaning it
    // had. Zero is "nothing matched" and stays `NotFound`.
    {
        var zeroed = UncountedDriver{ .known = true, .rows = 0 };
        var u = Upd.init(std.testing.allocator, zeroed.asDriver(), &.{}, null);
        defer u.deinit();
        _ = try u.setFieldValue("title", "edited");
        try std.testing.expectError(error.NotFound, u.SaveOne());

        var d = Del.init(std.testing.allocator, zeroed.asDriver(), &.{}, null);
        defer d.deinit();
        try std.testing.expectError(error.NotFound, d.ExecOne());

        var pd = PostDel.init(std.testing.allocator, zeroed.asDriver(), &.{}, null);
        defer pd.deinit();
        try std.testing.expectError(error.NotFound, pd.ExecOne());

        var pf = PostDel.init(std.testing.allocator, zeroed.asDriver(), &.{}, null);
        defer pf.deinit();
        try std.testing.expectError(error.NotFound, pf.ForceExecOne());
    }

    // One is exactly one.
    {
        var one = UncountedDriver{ .known = true, .rows = 1 };
        var u = Upd.init(std.testing.allocator, one.asDriver(), &.{}, null);
        defer u.deinit();
        _ = try u.setFieldValue("title", "edited");
        try u.SaveOne();

        var d = Del.init(std.testing.allocator, one.asDriver(), &.{}, null);
        defer d.deinit();
        try d.ExecOne();

        var pd = PostDel.init(std.testing.allocator, one.asDriver(), &.{}, null);
        defer pd.deinit();
        try pd.ExecOne();

        var pf = PostDel.init(std.testing.allocator, one.asDriver(), &.{}, null);
        defer pf.deinit();
        try pf.ForceExecOne();
    }
}

/// File scope so the opaque pointer `privacy.Filter` hands back stays valid for
/// the duration of the eval (the same contract `codegen/scope.zig` documents).
var bulk_soft_delete_scope_pred: sql.Predicate = undefined;

fn bulkSoftDeleteOwnerFilter(ctx: privacy.PrivacyContext) ?*const anyopaque {
    const owner = ctx.user_id orelse return null;
    bulk_soft_delete_scope_pred = sql.EQ("owner_id", .{ .int = @intCast(owner) });
    return @ptrCast(&bulk_soft_delete_scope_pred);
}

test "BulkDelete on a soft-deleting entity applies the policy's row filters" {
    // The bulk *hard* delete appended `result.getFilters()`; the bulk soft path
    // checked only `decision == .deny` and dropped them, so a soft-deleting
    // entity whose policy scopes rows could soft-delete rows outside that scope.
    // The single-row `DeleteBuilder.execSoftDelete` always appended them, which
    // is what makes the omission look like an oversight rather than a choice.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const SoftDeleteMixin = @import("../core/mixin.zig").SoftDeleteMixin;
    const ScopedSoftRow = schema("ScopedSoftRow", .{
        .table_name = "scoped_soft_row",
        .fields = &.{ field.Int("owner_id"), field.String("title") },
        .mixins = &.{SoftDeleteMixin},
        .soft_delete = true,
        .policy = privacy.Policy{ .rules = &.{ privacy.Allow, privacy.Filter(bulkSoftDeleteOwnerFilter) } },
    });
    const info = comptime fromSchema(ScopedSoftRow);
    const infos = &[_]TypeInfo{info};
    const deinitEntity = @import("entity.zig").deinitEntity;

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const Client = client_mod.EntityClient(infos, info);
    const base = Client.init(allocator, driver.asDriver());

    // No user_id: the filter rule answers null, i.e. "not applicable", so the
    // seed writes carry no scope.
    const seed_client = base.withContext(privacy.PrivacyContext{ .user_id = null });
    for ([_]i64{ 1, 1, 2 }) |owner| {
        var b = try seed_client.Create();
        defer b.deinit();
        _ = try b.setFieldValue("owner_id", owner);
        _ = try b.setFieldValue("title", "row");
        var row = try b.Save();
        deinitEntity(infos, info, &row, allocator);
    }

    // The caller's predicate matches all three rows; the policy says user 1.
    // Only two may be soft-deleted — three means the filter was dropped.
    const scoped = base.withContext(privacy.PrivacyContext{ .user_id = 1 });
    {
        var d = try scoped.BulkDelete();
        defer d.deinit();
        _ = try d.Where(.{sql.Raw("1 = 1")});
        try std.testing.expectEqual(@as(usize, 2), try d.Exec());
    }

    // Raw SQL, so the count is not itself filtered by the row scopes above.
    var rows = try driver.query("SELECT owner_id FROM scoped_soft_row WHERE deleted_at IS NULL", &.{});
    defer rows.deinit();
    const live = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 2), live.getInt(0).?);
    try std.testing.expect(rows.next() == null);

    // And the same context now sees nothing: its row scope is soft-deleted.
    {
        var q = scoped.Query();
        defer q.deinit();
        var all = try q.All();
        defer {
            for (all.items) |*e| deinitEntity(infos, info, e, allocator);
            all.deinit();
        }
        try std.testing.expectEqual(@as(usize, 0), all.items.len);
    }
}

var restore_scope_pred: sql.Predicate = undefined;

fn restoreOwnerFilter(ctx: privacy.PrivacyContext) ?*const anyopaque {
    const owner = ctx.user_id orelse return null;
    restore_scope_pred = sql.EQ("owner_id", .{ .int = @intCast(owner) });
    return @ptrCast(&restore_scope_pred);
}

test "Restore applies the policy's row filters and the interceptor chain" {
    // `Restore` checked `decision == .deny` and then dropped
    // `result.getFilters()`, and never ran the interceptor chain at all. Every
    // sibling write path appends them (`execSoftDelete`, `execHardDelete`, both
    // bulk paths, `Save`) — the bulk soft-delete test above exists because the
    // same omission had already been fixed there once. Without the filters a
    // scoped caller resurrects any row it names, including one outside its
    // scope; without the interceptors a multi-tenant rewrite does not reach the
    // statement either.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;

    const SoftDeleteMixin = @import("../core/mixin.zig").SoftDeleteMixin;
    const ScopedRow = schema("RestoreScopedRow", .{
        .table_name = "restore_scoped_row",
        .fields = &.{ field.Int("owner_id"), field.String("title") },
        .mixins = &.{SoftDeleteMixin},
        .soft_delete = true,
        .policy = privacy.Policy{ .rules = &.{ privacy.Allow, privacy.Filter(restoreOwnerFilter) } },
    });
    const info = comptime fromSchema(ScopedRow);
    const infos = &[_]TypeInfo{info};

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const Client = client_mod.EntityClient(infos, info);
    const base = Client.init(allocator, driver.asDriver());
    // No user_id: the filter rule answers null, i.e. "not applicable", so the
    // seeding and the trashing below carry no scope of their own.
    const unscoped = base.withContext(privacy.PrivacyContext{ .user_id = null });

    // One row per owner, both trashed before any scoped call.
    var ids: [2]i64 = undefined;
    for ([_]i64{ 1, 2 }, 0..) |owner, i| {
        var b = try unscoped.Create();
        defer b.deinit();
        _ = try b.setFieldValue("owner_id", owner);
        _ = try b.setFieldValue("title", "row");
        var row = try b.Save();
        ids[i] = row.id;
        deinitEntity(infos, info, &row, allocator);
    }
    for (ids) |id| {
        var d = unscoped.Delete();
        defer d.deinit();
        _ = try d.Where(.{sql.EQ("id", .{ .int = id })});
        try std.testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    // The policy says owner 1. Restoring owner 2's trashed row is a row outside
    // the caller's scope: it must answer false and leave the row trashed.
    const scoped = base.withContext(privacy.PrivacyContext{ .user_id = 1 });
    {
        var d = scoped.Delete();
        defer d.deinit();
        try std.testing.expect(!try d.Restore(ids[1]));
    }
    try std.testing.expectEqual(@as(i64, 0), try countLive(&driver, ids[1]));

    // The caller's own row still restores.
    {
        var d = scoped.Delete();
        defer d.deinit();
        try std.testing.expect(try d.Restore(ids[0]));
    }
    try std.testing.expectEqual(@as(i64, 1), try countLive(&driver, ids[0]));

    // Now the interceptor half: the same trashed row, reached through a client
    // whose chain pins `owner_id = 1`. Re-trash owner 1's row first so the
    // chain has one row it may restore and one it may not.
    {
        var d = unscoped.Delete();
        defer d.deinit();
        _ = try d.Where(.{sql.EQ("id", .{ .int = ids[0] })});
        try std.testing.expectEqual(@as(usize, 1), try d.Exec());
    }
    var chain = @import("../runtime/intercept.zig").InterceptorChain.init(allocator);
    defer chain.deinit();
    try chain.use(.{ .intercept = struct {
        fn f(_: ?*anyopaque, view: *@import("../runtime/intercept.zig").QueryView) anyerror!void {
            try view.whereEq("owner_id", .{ .int = 1 });
        }
    }.f });
    const tenant = unscoped.withInterceptors(&chain);
    {
        var d = tenant.Delete();
        defer d.deinit();
        try std.testing.expect(!try d.Restore(ids[1]));
    }
    try std.testing.expectEqual(@as(i64, 0), try countLive(&driver, ids[1]));
    {
        var d = tenant.Delete();
        defer d.deinit();
        try std.testing.expect(try d.Restore(ids[0]));
    }
    try std.testing.expectEqual(@as(i64, 1), try countLive(&driver, ids[0]));
}

/// 1 when the row is live (not trashed), 0 when it is still trashed. Raw SQL,
/// so the read is not itself filtered by the scopes under test.
fn countLive(driver: *@import("../sql/sqlite.zig").SQLiteDriver, id: i64) !i64 {
    var rows = try driver.query("SELECT COUNT(*) FROM restore_scoped_row WHERE id = ? AND deleted_at IS NULL", &.{.{ .int = id }});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    return row.getInt(0) orelse error.NoInt;
}

test "a second soft delete neither rewrites deleted_at nor counts the row" {
    // What both soft-delete paths used to do: `UPDATE … SET deleted_at = <now>
    // WHERE <preds>` also matched a row that was *already* trashed, so a repeat
    // call pushed the timestamp forward — the row lost the moment it was really
    // trashed — and counted it again, where the hard-deleting twin answers 0 for
    // that call (there is no row left to delete). Each path is one statement, so
    // both are pinned here.
    //
    // The already-trashed row's timestamp is written by hand rather than by a
    // first `Exec`: `deleted_at` holds epoch *seconds*, so two soft deletes in
    // the same second write the same value and "unchanged" would hold even while
    // the timestamp was being rewritten. The sentinel is what makes that
    // assertion able to fail.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;

    const trashed_at: i64 = 1000;

    const SoftRow = Schema("SoftRepeatRow", .{
        .table_name = "soft_repeat_row",
        .fields = &.{field.String("title")},
        .mixins = &.{@import("../core/mixin.zig").SoftDeleteMixin},
        .soft_delete = true,
    });
    const info = comptime fromSchema(SoftRow);
    const infos = &[_]TypeInfo{info};

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);

    const client = client_mod.EntityClient(infos, info).init(allocator, driver.asDriver());
    const preds = client.predicates;

    const Path = enum { single, bulk };

    inline for (.{ Path.single, Path.bulk }) |path| {
        var live_id: i64 = undefined;
        var trashed_id: i64 = undefined;
        for ([_]*i64{ &live_id, &trashed_id }) |out| {
            var b = try client.Create();
            defer b.deinit();
            _ = try b.setFieldValue("title", "row");
            var row = try b.Save();
            defer deinitEntity(infos, info, &row, allocator);
            out.* = row.id;
        }
        _ = try driver.exec("UPDATE soft_repeat_row SET deleted_at = ? WHERE id = ?", &.{
            .{ .int = trashed_at },
            .{ .int = trashed_id },
        });

        // The trashed row alone: nothing left to delete, so nothing counted and
        // nothing written.
        const repeat = switch (path) {
            .single => blk: {
                var d = client.Delete();
                defer d.deinit();
                _ = try d.Where(.{preds.idEQ(.{ .int = trashed_id })});
                break :blk try d.Exec();
            },
            .bulk => blk: {
                var d = try client.BulkDelete();
                defer d.deinit();
                _ = try d.Where(.{preds.idEQ(.{ .int = trashed_id })});
                break :blk try d.Exec();
            },
        };
        try std.testing.expectEqual(@as(usize, 0), repeat);

        // Read back with raw SQL: the row still carries the timestamp it was
        // given, not a fresh one.
        {
            var rows = try driver.query("SELECT deleted_at FROM soft_repeat_row WHERE id = ?", &.{
                .{ .int = trashed_id },
            });
            defer rows.deinit();
            const row = rows.next() orelse return error.NoRow;
            try std.testing.expectEqual(@as(?i64, trashed_at), row.getInt(0));
        }

        // A live row is still trashed by the same call, counted once and given a
        // timestamp: the change narrows *which* rows the statement matches, not
        // what it does to them.
        const first = switch (path) {
            .single => blk: {
                var d = client.Delete();
                defer d.deinit();
                _ = try d.Where(.{preds.idEQ(.{ .int = live_id })});
                break :blk try d.Exec();
            },
            .bulk => blk: {
                var d = try client.BulkDelete();
                defer d.deinit();
                _ = try d.Where(.{preds.idEQ(.{ .int = live_id })});
                break :blk try d.Exec();
            },
        };
        try std.testing.expectEqual(@as(usize, 1), first);
        {
            var rows = try driver.query("SELECT deleted_at FROM soft_repeat_row WHERE id = ?", &.{
                .{ .int = live_id },
            });
            defer rows.deinit();
            const row = rows.next() orelse return error.NoRow;
            try std.testing.expect(row.getInt(0) != null);
            try std.testing.expect(row.getInt(0).? > trashed_at);
        }
    }
}

test "a soft delete counts only the rows it trashes, like the hard path" {
    // `Exec` answers "rows this call deleted", so a row that is already trashed
    // must not be counted again: on a fixture where the hard-deleting entity
    // answers 3, the soft-deleting one used to answer 4 — the "soft 3, hard 2"
    // shape seen while verifying Z34 — and a second identical batch answered the
    // whole row count again instead of 0.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;

    // Two schemas that differ in exactly one thing — `soft_delete` — so the
    // numbers below are the two paths' answers about the same fixture.
    const HardRow = Schema("CountHardRow", .{
        .table_name = "count_hard_row",
        .fields = &.{field.String("title")},
    });
    const SoftRow = Schema("CountSoftRow", .{
        .table_name = "count_soft_row",
        .fields = &.{field.String("title")},
        .mixins = &.{@import("../core/mixin.zig").SoftDeleteMixin},
        .soft_delete = true,
    });

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();

    inline for (.{ HardRow, SoftRow }) |S| {
        const info = comptime fromSchema(S);
        const infos = &[_]TypeInfo{info};
        try migrate.migrateSchema(allocator, driver.asDriver(), infos);
        const client = client_mod.EntityClient(infos, info).init(allocator, driver.asDriver());
        const preds = client.predicates;

        var ids: [4]i64 = undefined;
        for (&ids) |*out| {
            var b = try client.Create();
            defer b.deinit();
            _ = try b.setFieldValue("title", "row");
            var row = try b.Save();
            defer deinitEntity(infos, info, &row, allocator);
            out.* = row.id;
        }

        // One row goes first, so the batch below holds a row that is already
        // gone: physically on the hard entity, trashed-but-present on the soft
        // one. The single-row path counts it once either way.
        {
            var d = client.Delete();
            defer d.deinit();
            _ = try d.Where(.{preds.idEQ(.{ .int = ids[0] })});
            try std.testing.expectEqual(@as(usize, 1), try d.Exec());
        }

        // The batch matches all four rows; only the three live ones go.
        {
            var d = try client.BulkDelete();
            defer d.deinit();
            _ = try d.Where(.{sql.Raw("1 = 1")});
            try std.testing.expectEqual(@as(usize, 3), try d.Exec());
        }

        // A second identical batch has nothing left to delete on either entity —
        // the soft one still *holds* four rows, all of them trashed.
        {
            var d = try client.BulkDelete();
            defer d.deinit();
            _ = try d.Where(.{sql.Raw("1 = 1")});
            try std.testing.expectEqual(@as(usize, 0), try d.Exec());
        }
    }
}

// ------------------------------------------------------------------
// The epoch expression the soft-delete statement is built from
// ------------------------------------------------------------------

/// A driver that copies the last statement `exec` saw and answers one affected
/// row. `QueryResult.sql` borrows from the builder, which is deinit'd by the
/// time a test can look at it, so the statement has to be captured here — and
/// the statement text is the thing under test, which is why `UncountedDriver`'s
/// eight-byte prefix is not enough.
const SqlCaptureDriver = struct {
    last_sql_owned: ?[]u8 = null,

    const vtable = sql_driver.Driver.VTable{
        .exec = captureExecFn,
        .query = captureQueryFn,
        .beginTx = captureBegcaptureInTxFn,
        .close = captureCloseFn,
        .dialect = captureDialectFn,
        .ping = capturePingFn,
        .inTransaction = captureInTxFn,
        .beginSavepoint = captureSavepointFn,
    };

    fn asDriver(self: *SqlCaptureDriver) sql_driver.Driver {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn deinit(self: *SqlCaptureDriver) void {
        if (self.last_sql_owned) |s| std.testing.allocator.free(s);
        self.last_sql_owned = null;
    }

    fn captureExecFn(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, query_sql: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
        const self: *SqlCaptureDriver = @ptrCast(@alignCast(ptr));
        self.deinit();
        self.last_sql_owned = std.testing.allocator.dupe(u8, query_sql) catch null;
        return .{ .rows_affected = 1, .last_insert_id = null };
    }

    fn captureQueryFn(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
        return error.QueryFailed;
    }

    fn captureBegcaptureInTxFn(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
        return error.TxFailed;
    }

    fn captureSavepointFn(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
        return error.TxFailed;
    }

    fn captureCloseFn(_: *anyopaque) void {}

    fn captureDialectFn(_: *anyopaque) Dialect {
        return Dialect.sqlite;
    }

    fn capturePingFn(_: *anyopaque) sql_driver.Error!void {}

    fn captureInTxFn(_: *anyopaque) bool {
        return false;
    }
};

test "the soft-delete statement carries sql_dialect_expr.nowSecs, the shared implementation" {
    // This module used to keep a private `epochExpr` (PostgreSQL `EXTRACT(EPOCH
    // FROM now())::bigint`, MySQL `UNIX_TIMESTAMP()`, SQLite `(unixepoch())`)
    // that a consumer writing the same audit stamp in raw SQL had to re-derive
    // — and SQLite is the one whose spelling is not guessable, because it is
    // the only one carrying parentheses. The path now calls
    // `zent.sql_dialect_expr.nowSecs`, and this pins the *rendered statement*
    // to that function's output: a private copy reappearing, or the helper's
    // SQLite spelling changing, fails here instead of shipping two answers.
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const client_mod = @import("client.zig");
    const SoftDeleteMixin = @import("../core/mixin.zig").SoftDeleteMixin;

    const Row = Schema("EpochExprRow", .{
        .table_name = "epoch_expr_row",
        .fields = &.{field.String("title")},
        .mixins = &.{SoftDeleteMixin},
        .soft_delete = true,
    });
    const info = comptime fromSchema(Row);
    const infos = &[_]TypeInfo{info};

    var capture = SqlCaptureDriver{};
    defer capture.deinit();

    const Client = client_mod.EntityClient(infos, info);
    const client = Client.init(allocator, capture.asDriver());

    var d = try client.BulkDelete();
    defer d.deinit();
    _ = try d.Where(.{sql.Raw("1 = 1")});
    try std.testing.expectEqual(@as(usize, 1), try d.Exec());

    const text = capture.last_sql_owned orelse return error.MissingCapture;
    var expected_buf: [192]u8 = undefined;
    const expected = try std.fmt.bufPrint(
        &expected_buf,
        "UPDATE \"epoch_expr_row\" SET \"deleted_at\" = {s} WHERE (1 = 1) AND \"deleted_at\" IS NULL",
        .{dialect_expr.nowSecs(Dialect.sqlite)},
    );
    try std.testing.expectEqualStrings(expected, text);
    // And that spelling is the one the helper documents — written out here, so
    // this test and the helper's own cannot pass on two different strings.
    try std.testing.expect(std.mem.indexOf(u8, text, "= (unixepoch()) WHERE") != null);
}

test "Update.Modify setExpr UPPER and refuses shrinking wheres" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const deinitEntity = @import("entity.zig").deinitEntity;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const User = Schema("UpdModUser", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    const user_info = comptime fromSchema(User);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var c = try root.upd_mod_user.Create();
    defer c.deinit();
    _ = try c.setFieldValue("name", "alice");
    var created = try c.Save();
    defer deinitEntity(infos, user_info, &created, allocator);

    var u = root.upd_mod_user.Update();
    defer u.deinit();
    _ = try u.Where(.{sql.EQ("id", .{ .int = created.id })});
    _ = u.Modify(null, struct {
        fn modify(_: ?*anyopaque, b: *sql.UpdateBuilder) anyerror!void {
            _ = try b.setExpr("name", "UPPER(name)");
        }
    }.modify);
    try std.testing.expectEqual(@as(usize, 1), try u.Save());

    var q = root.upd_mod_user.Query();
    defer q.deinit();
    _ = try q.Where(.{sql.EQ("id", .{ .int = created.id })});
    var row = try q.Only();
    defer deinitEntity(infos, user_info, &row, allocator);
    try std.testing.expectEqualStrings("ALICE", row.name);

    var u_strip = root.upd_mod_user.Update();
    defer u_strip.deinit();
    _ = try u_strip.Where(.{sql.EQ("id", .{ .int = created.id })});
    _ = u_strip.Modify(null, struct {
        fn strip(_: ?*anyopaque, b: *sql.UpdateBuilder) anyerror!void {
            b.wheres.clearRetainingCapacity();
        }
    }.strip);
    try std.testing.expectError(error.ModifyRemovedPredicates, u_strip.Save());
}

test "Update.Modify join UPDATE…FROM sets status from neighbour" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const deinitEntity = @import("entity.zig").deinitEntity;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Customer = Schema("UpdJoinCustomer", .{ .fields = &.{field.String("name")} });
    const Order = Schema("UpdJoinOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.String("status") },
        .edges = &.{edge.From("buyer", Customer).Field("buyer_id")},
    });
    const graph = comptime buildGraph(&.{ Customer, Order });
    const infos = graph.types;
    const customer_info = comptime fromSchema(Customer);
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var alice_b = try root.upd_join_customer.Create();
    defer alice_b.deinit();
    _ = try alice_b.setFieldValue("name", "alice");
    var alice = try alice_b.Save();
    defer deinitEntity(infos, customer_info, &alice, allocator);

    var bob_b = try root.upd_join_customer.Create();
    defer bob_b.deinit();
    _ = try bob_b.setFieldValue("name", "bob");
    var bob = try bob_b.Save();
    defer deinitEntity(infos, customer_info, &bob, allocator);

    var alice_oid: i64 = 0;
    var bob_oid: i64 = 0;
    {
        var b = try root.upd_join_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", alice.id);
        _ = try b.setFieldValue("status", "open");
        var row = try b.Save();
        alice_oid = row.id;
        defer deinitEntity(infos, order_info, &row, allocator);
    }
    {
        var b = try root.upd_join_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", bob.id);
        _ = try b.setFieldValue("status", "open");
        var row = try b.Save();
        bob_oid = row.id;
        defer deinitEntity(infos, order_info, &row, allocator);
    }

    // Mark alice's orders done via UPDATE…FROM neighbour filter (SQLite).
    var u = root.upd_join_order.Update();
    defer u.deinit();
    _ = u.Modify(null, struct {
        fn modify(_: ?*anyopaque, b: *sql.UpdateBuilder) anyerror!void {
            _ = b.as("o");
            _ = try b.join(.{
                .kind = .inner,
                .table = .{ .name = "upd_join_customer", .alias = "c" },
                .on_columns = .{
                    .left = "buyer_id",
                    .left_qualifier = "o",
                    .right = "id",
                    .right_qualifier = "c",
                },
            });
            _ = try b.set("o.status", .{ .string = "done" });
            _ = try b.where(sql.EQ("c.name", .{ .string = "alice" }));
        }
    }.modify);
    try std.testing.expectEqual(@as(usize, 1), try u.Save());

    {
        var q = root.upd_join_order.Query();
        defer q.deinit();
        _ = try q.Where(.{sql.EQ("id", .{ .int = alice_oid })});
        var row = try q.Only();
        defer deinitEntity(infos, order_info, &row, allocator);
        try std.testing.expectEqualStrings("done", row.status);
    }
    {
        var q = root.upd_join_order.Query();
        defer q.deinit();
        _ = try q.Where(.{sql.EQ("id", .{ .int = bob_oid })});
        var row = try q.Only();
        defer deinitEntity(infos, order_info, &row, allocator);
        try std.testing.expectEqualStrings("open", row.status);
    }
}

test "Update.Modify join + scope.appendUpdateForClient skips soft-deleted neighbour" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const mixin = @import("../core/mixin.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const deinitEntity = @import("entity.zig").deinitEntity;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const scope_mod = @import("scope.zig");

    const Customer = Schema("UpdScopeCustomer", .{
        .fields = &.{field.String("name")},
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const Order = Schema("UpdScopeOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.String("status") },
        .edges = &.{edge.From("buyer", Customer).Field("buyer_id")},
    });
    const graph = comptime buildGraph(&.{ Customer, Order });
    const infos = graph.types;
    const customer_info = comptime fromSchema(Customer);
    const order_info = comptime fromSchema(Order);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var cust_b = try root.upd_scope_customer.Create();
    defer cust_b.deinit();
    _ = try cust_b.setFieldValue("name", "alice");
    var cust = try cust_b.Save();
    defer deinitEntity(infos, customer_info, &cust, allocator);

    var oid: i64 = 0;
    {
        var b = try root.upd_scope_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", cust.id);
        _ = try b.setFieldValue("status", "open");
        var row = try b.Save();
        oid = row.id;
        defer deinitEntity(infos, order_info, &row, allocator);
    }
    {
        var d = root.upd_scope_customer.Delete();
        defer d.deinit();
        _ = try d.Where(sql.EQ("id", .{ .int = cust.id }));
        _ = try d.Exec();
    }

    // Without neighbour scope the soft-deleted customer still joins.
    {
        var u = root.upd_scope_order.Update();
        defer u.deinit();
        _ = u.Modify(null, struct {
            fn modify(_: ?*anyopaque, b: *sql.UpdateBuilder) anyerror!void {
                _ = b.as("o");
                _ = try b.join(.{
                    .kind = .inner,
                    .table = .{ .name = "upd_scope_customer", .alias = "c" },
                    .on_columns = .{
                        .left = "buyer_id",
                        .left_qualifier = "o",
                        .right = "id",
                        .right_qualifier = "c",
                    },
                });
                _ = try b.set("o.status", .{ .string = "leaked" });
            }
        }.modify);
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var q = root.upd_scope_order.Query();
        defer q.deinit();
        _ = try q.Where(.{sql.EQ("id", .{ .int = oid })});
        var row = try q.Only();
        defer deinitEntity(infos, order_info, &row, allocator);
        try std.testing.expectEqualStrings("leaked", row.status);
        // Reset for the scoped half.
        var u = root.upd_scope_order.Update();
        defer u.deinit();
        _ = try u.setFieldValue("status", "open");
        _ = try u.Where(.{sql.EQ("id", .{ .int = oid })});
        _ = try u.Save();
    }

    // Opt-in scope on the joined customer drops the soft-deleted row.
    {
        const Ctx = struct { client: @TypeOf(root.upd_scope_customer) };
        var ctx = Ctx{ .client = root.upd_scope_customer };
        var u = root.upd_scope_order.Update();
        defer u.deinit();
        _ = u.Modify(&ctx, struct {
            fn modify(ptr: ?*anyopaque, b: *sql.UpdateBuilder) anyerror!void {
                const mod_ctx: *Ctx = @ptrCast(@alignCast(ptr.?));
                _ = b.as("o");
                _ = try b.join(.{
                    .kind = .inner,
                    .table = .{ .name = "upd_scope_customer", .alias = "c" },
                    .on_columns = .{
                        .left = "buyer_id",
                        .left_qualifier = "o",
                        .right = "id",
                        .right_qualifier = "c",
                    },
                });
                try scope_mod.appendUpdateForClient(infos, "upd_scope_customer", &mod_ctx.client, b, .{
                    .alias = "c",
                    .op = .update,
                });
                _ = try b.set("o.status", .{ .string = "done" });
            }
        }.modify);
        try std.testing.expectEqual(@as(usize, 0), try u.Save());
    }
    {
        var q = root.upd_scope_order.Query();
        defer q.deinit();
        _ = try q.Where(.{sql.EQ("id", .{ .int = oid })});
        var row = try q.Only();
        defer deinitEntity(infos, order_info, &row, allocator);
        try std.testing.expectEqualStrings("open", row.status);
    }
}

test "BulkUpdateBuilder redacts .Sensitive() fields in logger.onExec" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");

    const Cred = Schema("BulkSensCred", .{
        .fields = &.{
            field.String("label"),
            field.String("token").Sensitive(),
        },
    });
    const graph = comptime buildGraph(&.{Cred});
    const infos = graph.types;

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var id1: i64 = 0;
    var id2: i64 = 0;
    {
        var c1 = try root.bulk_sens_cred.Create();
        defer c1.deinit();
        _ = try c1.setFieldValue("label", "a");
        _ = try c1.setFieldValue("token", "old-1");
        var r1 = try c1.Save();
        defer root.bulk_sens_cred.deinitRow(&r1);
        id1 = r1.id;

        var c2 = try root.bulk_sens_cred.Create();
        defer c2.deinit();
        _ = try c2.setFieldValue("label", "b");
        _ = try c2.setFieldValue("token", "old-2");
        var r2 = try c2.Save();
        defer root.bulk_sens_cred.deinitRow(&r2);
        id2 = r2.id;
    }

    const Capture = struct {
        var calls: usize = 0;
        var saw_raw_secret: bool = false;
        var masked_count: usize = 0;
        var saw_plain_label: bool = false;

        fn onExec(ctx: LogContext) void {
            calls += 1;
            if (ctx.args) |args| {
                for (args) |arg| {
                    if (arg == .string) {
                        if (std.mem.eql(u8, arg.string, "super-secret-1") or std.mem.eql(u8, arg.string, "super-secret-2")) {
                            saw_raw_secret = true;
                        }
                        if (std.mem.eql(u8, arg.string, "***")) {
                            masked_count += 1;
                        }
                        if (std.mem.eql(u8, arg.string, "new-a")) {
                            saw_plain_label = true;
                        }
                    }
                }
            }
        }
    };
    Capture.calls = 0;
    Capture.saw_raw_secret = false;
    Capture.masked_count = 0;
    Capture.saw_plain_label = false;

    var bu = root.bulk_sens_cred.BulkUpdate();
    defer bu.deinit();
    bu.logger = .{ .onExec = Capture.onExec };
    _ = try bu.Row(id1);
    _ = try bu.setFieldValue("label", "new-a");
    _ = try bu.setFieldValue("token", "super-secret-1");
    _ = try bu.Row(id2);
    _ = try bu.setFieldValue("label", "new-b");
    _ = try bu.setFieldValue("token", "super-secret-2");
    try std.testing.expectEqual(@as(usize, 2), try bu.Save());

    try std.testing.expectEqual(@as(usize, 1), Capture.calls);
    try std.testing.expect(!Capture.saw_raw_secret);
    try std.testing.expectEqual(@as(usize, 2), Capture.masked_count);
    try std.testing.expect(Capture.saw_plain_label);

    // Real DB values were written intact (redaction is log-only).
    {
        var q = root.bulk_sens_cred.Query();
        defer q.deinit();
        _ = try q.Where(.{sql.EQ("id", .{ .int = id1 })});
        var r = try q.Only();
        defer root.bulk_sens_cred.deinitRow(&r);
        try std.testing.expectEqualStrings("super-secret-1", r.token);
    }
}

test "O2M SetEdgeIDs enforces target tenant interceptor and target update privacy policy" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge_mod = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const S = struct {
        const OwnerBase = Schema("ScopeEwOwner", .{
            .fields = &.{ field.Int("tenant_id"), field.String("name") },
        });
        const CarBase = Schema("ScopeEwCar", .{
            .fields = &.{
                field.Int("tenant_id"),
                field.String("model"),
                field.Int("owner_id").Optional(),
            },
        });
        const Owner = struct {
            pub const schema_name = OwnerBase.schema_name;
            pub const fields = OwnerBase.fields;
            pub const edges = &.{edge_mod.To("cars", CarBase).Field("owner_id")};
            pub const indexes = OwnerBase.indexes;
        };
        const Car = struct {
            pub const schema_name = CarBase.schema_name;
            pub const fields = CarBase.fields;
            pub const edges = &.{edge_mod.From("owner", OwnerBase).Ref("cars").Unique().Field("owner_id")};
            pub const indexes = CarBase.indexes;
        };
    };
    const g = comptime buildGraph(&.{ S.Owner, S.Car });
    const infos = g.types;

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    const base = client_mod.makeClient(infos, allocator, drv.asDriver());

    // Seed tenant 1 owner + car and tenant 2 owner + car.
    const owner1 = blk: {
        var b = try base.scope_ew_owner.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", @as(i64, 1));
        _ = try b.setFieldValue("name", "alice");
        var r = try b.Save();
        defer base.scope_ew_owner.deinitRow(&r);
        break :blk r.id;
    };
    const owner2 = blk: {
        var b = try base.scope_ew_owner.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", @as(i64, 2));
        _ = try b.setFieldValue("name", "bob");
        var r = try b.Save();
        defer base.scope_ew_owner.deinitRow(&r);
        break :blk r.id;
    };
    const car2 = blk: {
        var b = try base.scope_ew_car.Create();
        defer b.deinit();
        _ = try b.setFieldValue("tenant_id", @as(i64, 2));
        _ = try b.setFieldValue("model", "bob-car");
        _ = try b.setFieldValue("owner_id", owner2);
        var r = try b.Save();
        defer base.scope_ew_car.deinitRow(&r);
        break :blk r.id;
    };

    // Tenant 1 client with tenant interceptor tries to hijack tenant 2's car via SetEdgeIDs.
    var tenant1_id: i64 = 1;
    var t1_client = client_mod.makeClient(infos, allocator, drv.asDriver());
    defer client_mod.DeinitClient(infos, &t1_client);
    try client_mod.UseInterceptor(infos, &t1_client, .{
        .ctx = &tenant1_id,
        .intercept = struct {
            fn f(ctx: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
                const tid: *const i64 = @ptrCast(@alignCast(ctx.?));
                try view.whereEq("tenant_id", .{ .int = tid.* });
            }
        }.f,
    });

    {
        var u = t1_client.scope_ew_owner.Update();
        defer u.deinit();
        _ = try u.Where(.{sql.EQ("id", .{ .int = owner1 })});
        _ = try u.SetEdgeIDs("cars", &.{car2});
        _ = try u.Save();
    }

    // Tenant 2's car MUST still belong to tenant 2's owner (not hijacked by tenant 1).
    {
        var q = base.scope_ew_car.Query();
        defer q.deinit();
        _ = try q.Where(.{sql.EQ("id", .{ .int = car2 })});
        var car = try q.Only();
        defer base.scope_ew_car.deinitRow(&car);
        try std.testing.expectEqual(@as(?i64, owner2), car.owner_id);
    }

    // Target privacy policy denying `.update` must refuse SetEdgeIDs with PrivacyDenied.
    const DenyS = struct {
        const DenyOwnerBase = Schema("DenyEwOwner", .{
            .fields = &.{field.String("name")},
        });
        const DenyCarBase = Schema("DenyEwCar", .{
            .fields = &.{ field.String("model"), field.Int("owner_id").Optional() },
            .policy = privacy.Policy{ .rules = &.{privacy.Rule{ .on_op = .{ .op = .update, .decision = .deny } }} },
        });
        const DenyOwner = struct {
            pub const schema_name = DenyOwnerBase.schema_name;
            pub const fields = DenyOwnerBase.fields;
            pub const edges = &.{edge_mod.To("cars", DenyCarBase).Field("owner_id")};
            pub const indexes = DenyOwnerBase.indexes;
        };
        const DenyCar = struct {
            pub const schema_name = DenyCarBase.schema_name;
            pub const fields = DenyCarBase.fields;
            pub const edges = &.{edge_mod.From("owner", DenyOwnerBase).Ref("cars").Unique().Field("owner_id")};
            pub const indexes = DenyCarBase.indexes;
            pub const policy = DenyCarBase.policy;
        };
    };
    const dg = comptime buildGraph(&.{ DenyS.DenyOwner, DenyS.DenyCar });
    const dinfos = dg.types;
    var drv2 = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv2.close();
    try migrate.migrateSchema(allocator, drv2.asDriver(), dinfos);
    const dbase = client_mod.makeClient(dinfos, allocator, drv2.asDriver());
    const dctx = privacy.PrivacyContext{ .user_id = 1 };
    const downer = dbase.deny_ew_owner.withContext(dctx);
    const dcar = dbase.deny_ew_car.withContext(dctx);
    const do_id = blk: {
        var b = try downer.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "o");
        var r = try b.Save();
        defer downer.deinitRow(&r);
        break :blk r.id;
    };
    const dc_id = blk: {
        var b = try dcar.Create();
        defer b.deinit();
        _ = try b.setFieldValue("model", "m");
        var r = try b.Save();
        defer dcar.deinitRow(&r);
        break :blk r.id;
    };
    {
        var u = downer.Update();
        defer u.deinit();
        _ = try u.Where(.{sql.EQ("id", .{ .int = do_id })});
        _ = try u.SetEdgeIDs("cars", &.{dc_id});
        try std.testing.expectError(error.PrivacyDenied, u.Save());
    }
}

test "BulkDelete with leading or trailing empty Next() group does not wipe tenant" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const SoftDeleteMixin = @import("../core/mixin.zig").SoftDeleteMixin;
    const fromSchema = @import("graph.zig").fromSchema;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const HardRow = Schema("BdEmptyGrpHard", .{
        .fields = &.{ field.Int("tenant_id"), field.String("name") },
    });
    const SoftRow = Schema("BdEmptyGrpSoft", .{
        .fields = &.{ field.Int("tenant_id"), field.String("name") },
        .mixins = &.{SoftDeleteMixin},
        .soft_delete = true,
    });

    inline for (.{ HardRow, SoftRow }) |RowSchema| {
        const info = comptime fromSchema(RowSchema);
        const infos = &[_]TypeInfo{info};

        var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
        defer drv.close();
        try migrate.migrateSchema(allocator, drv.asDriver(), infos);

        const EntityCli = client_mod.EntityClient(infos, info);
        const base = EntityCli.init(allocator, drv.asDriver());

        var chain = intercept.InterceptorChain.init(allocator);
        defer chain.deinit();
        var tid: i64 = 1;
        try chain.use(.{
            .ctx = &tid,
            .intercept = struct {
                fn f(ctx: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
                    const t: *const i64 = @ptrCast(@alignCast(ctx.?));
                    try view.whereEq("tenant_id", .{ .int = t.* });
                }
            }.f,
        });
        const scoped = base.withInterceptors(&chain);

        var ids: [3]i64 = undefined;
        for (&ids) |*out| {
            var cb = try scoped.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("name", "row");
            var r = try cb.Save();
            defer scoped.deinitRow(&r);
            out.* = r.id;
        }

        // Leading Next() + trailing Next() leave empty groups in BulkDelete.
        // Previously the tenant interceptor injected `tenant_id = 1` into those
        // empty groups, ORing `(tenant_id = 1)` and wiping every row of tenant 1.
        {
            var d = try scoped.BulkDelete();
            defer d.deinit();
            _ = try d.Next();
            _ = try d.Where(.{sql.EQ("id", .{ .int = ids[0] })});
            _ = try d.Next();
            try std.testing.expectEqual(@as(usize, 1), try d.Exec());
        }

        var q = scoped.Query();
        defer q.deinit();
        try std.testing.expectEqual(@as(i64, 2), try q.Count());
    }
}

test "BulkUpdate Row with no sets returns error.NoFieldsToUpdate and 0-row batch does not orphan hooks" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Item = Schema("BuNoSetsItem", .{
        .fields = &.{field.String("name")},
    });
    const info = comptime fromSchema(Item);
    const infos = &[_]TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    const HookCount = struct {
        var before_n: usize = 0;
        var after_n: usize = 0;
        fn before(_: *HookContext) HookError!void {
            before_n += 1;
        }
        fn after(_: *HookContext) HookError!void {
            after_n += 1;
        }
    };
    HookCount.before_n = 0;
    HookCount.after_n = 0;

    const hooks = [_]Hook{.{ .op = .update, .before = HookCount.before, .after = HookCount.after }};
    const EntityCli = client_mod.EntityClient(infos, info);
    var cli = EntityCli.init(allocator, drv.asDriver());
    cli.hooks = &hooks;

    // 0-row batch must not fire an orphaned before-hook.
    {
        var bu = cli.BulkUpdate();
        defer bu.deinit();
        try std.testing.expectEqual(@as(usize, 0), try bu.Save());
        try std.testing.expectEqual(@as(usize, 0), HookCount.before_n);
        try std.testing.expectEqual(@as(usize, 0), HookCount.after_n);
    }

    // Row with no `.set(...)` must return `error.NoFieldsToUpdate` (not DriverFailed).
    {
        var bu = cli.BulkUpdate();
        defer bu.deinit();
        _ = try bu.Row(1);
        try std.testing.expectError(error.NoFieldsToUpdate, bu.Save());
        try std.testing.expectEqual(HookCount.before_n, HookCount.after_n);
    }
}

test "UpdateBuilder edge actions still apply when main UPDATE mutates a WHERE column" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const TagBase = Schema("UpdMutTag", .{
        .fields = &.{field.String("name")},
    });
    const Article = Schema("UpdMutArticle", .{
        .fields = &.{field.String("status")},
        .edges = &.{edge.To("tags", TagBase)},
    });
    const Tag = Schema("UpdMutTag", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("articles", Article)},
    });
    const g = comptime buildGraph(&.{ Article, Tag });

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());
    const tag_id = blk: {
        var c = try root.upd_mut_tag.Create();
        defer c.deinit();
        _ = try c.setFieldValue("name", "release");
        var t = try c.Save();
        defer root.upd_mut_tag.deinitRow(&t);
        break :blk t.id;
    };
    const art_id = blk: {
        var c = try root.upd_mut_article.Create();
        defer c.deinit();
        _ = try c.setFieldValue("status", "draft");
        var a = try c.Save();
        defer root.upd_mut_article.deinitRow(&a);
        break :blk a.id;
    };

    // Mutate `status` (the WHERE column) AND attach a tag in the same Update:
    // previously `execEdgeActions` re-ran `WHERE status = 'draft'` AFTER the
    // UPDATE had already changed it to `'published'`, silently dropping the edge.
    {
        var u = root.upd_mut_article.Update();
        defer u.deinit();
        _ = try u.Where(sql.EQ("status", .{ .string = "draft" }));
        _ = try u.setFieldValue("status", "published");
        _ = try u.AddEdgeIDs("tags", &.{tag_id});
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }

    var q = root.upd_mut_article.Query();
    defer q.deinit();
    _ = try q.Where(sql.EQ("id", .{ .int = art_id }));
    _ = try q.WithEdge("tags");
    var got = try q.Only();
    defer root.upd_mut_article.deinitRow(&got);
    try std.testing.expectEqualStrings("published", got.status);
    const tags = got.edges.tags orelse return error.MissingTagEdge;
    try std.testing.expectEqual(@as(usize, 1), tags.len);
    try std.testing.expectEqual(tag_id, tags[0].id);
}

test "Track1 update_delete: SetEdgeIDs multi-parent guard, Immutable FK, PG quoteIdent on version & no-op" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const index = @import("../core/index.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;

    // Bug #5: SetEdgeIDs (O2M) with >1 matched parents returns ValidationFailed without mutating
    const S = struct {
        const Child = struct {
            pub const schema_name = "T1GuardChild";
            pub const fields: []const field.Field = &.{field.String("name")};
            pub const edges: []const edge.Edge = &.{
                edge.From("parent", Parent).Ref("children").Unique(),
            };
            pub const indexes: []const index.Index = &.{};
        };
        const Parent = struct {
            pub const schema_name = "T1GuardParent";
            pub const fields: []const field.Field = &.{field.String("status")};
            pub const edges: []const edge.Edge = &.{edge.To("children", Child)};
            pub const indexes: []const index.Index = &.{};
        };
        const ImmChild = struct {
            pub const schema_name = "T1ImmChild";
            pub const fields: []const field.Field = &.{field.String("name")};
            pub const edges: []const edge.Edge = &.{
                edge.From("owner", ImmOwner).Ref("items").Unique().Immutable(),
            };
            pub const indexes: []const index.Index = &.{};
        };
        const ImmOwner = struct {
            pub const schema_name = "T1ImmOwner";
            pub const fields: []const field.Field = &.{field.String("name")};
            pub const edges: []const edge.Edge = &.{edge.To("items", ImmChild)};
            pub const indexes: []const index.Index = &.{};
        };
    };
    const g = comptime buildGraph(&.{ S.Parent, S.Child, S.ImmOwner, S.ImmChild });
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    var root = client_mod.makeClient(g.types, allocator, drv.asDriver());

    var p1c = try root.t1_guard_parent.Create();
    defer p1c.deinit();
    _ = try p1c.setFieldValue("status", "orig");
    var p1 = try p1c.Save();
    defer root.t1_guard_parent.deinitRow(&p1);

    var p2c = try root.t1_guard_parent.Create();
    defer p2c.deinit();
    _ = try p2c.setFieldValue("status", "orig");
    var p2 = try p2c.Save();
    defer root.t1_guard_parent.deinitRow(&p2);

    var cc = try root.t1_guard_child.Create();
    defer cc.deinit();
    _ = try cc.setFieldValue("name", "c1");
    _ = try cc.setFieldValue("parent_id", p1.id);
    var ch = try cc.Save();
    defer root.t1_guard_child.deinitRow(&ch);

    {
        var u = root.t1_guard_parent.Update();
        defer u.deinit();
        _ = try u.Where(sql.EQ("status", .{ .string = "orig" }));
        _ = try u.setFieldValue("status", "mutated");
        _ = try u.SetEdgeIDs("children", &.{ch.id});
        try std.testing.expectError(error.ValidationFailed, u.Save());
    }
    // Verify neither parent status nor child parent_id was modified
    {
        var q = root.t1_guard_parent.Query();
        defer q.deinit();
        _ = try q.Where(sql.EQ("id", .{ .int = p1.id }));
        var got = try q.Only();
        defer root.t1_guard_parent.deinitRow(&got);
        try std.testing.expectEqualStrings("orig", got.status);
    }
    {
        var q = root.t1_guard_child.Query();
        defer q.deinit();
        _ = try q.Where(sql.EQ("id", .{ .int = ch.id }));
        var got = try q.Only();
        defer root.t1_guard_child.deinitRow(&got);
        try std.testing.expectEqual(@as(?i64, p1.id), got.parent_id);
    }

    // Bug #13: Immutable edge FK blocks UpdateBuilder.Save() with error.ImmutableField
    {
        var u = root.t1_imm_child.Update();
        defer u.deinit();
        _ = try u.set("owner_id", .{ .int = 1 });
        try std.testing.expectError(error.ImmutableField, u.Save());
    }

    // Bug #15: Optimistic-lock version increment quotes RHS column on PostgreSQL
    const PgCapture = struct {
        last_sql: ?[]u8 = null,
        alloc: std.mem.Allocator,

        fn exec(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, s: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.last_sql) |old| self.alloc.free(old);
            self.last_sql = self.alloc.dupe(u8, s) catch return error.OutOfMemory;
            return .{ .rows_affected = 1, .rows_affected_known = true, .last_insert_id = null };
        }
        fn query(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
            return error.DriverFailed;
        }
        fn beginTx(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
            return error.DriverFailed;
        }
        fn dialect(_: *anyopaque) Dialect {
            return Dialect.postgres;
        }
        fn close(_: *anyopaque) void {}
        fn ping(_: *anyopaque) sql_driver.Error!void {}
        fn inTransaction(_: *anyopaque) bool {
            return false;
        }
        fn beginSavepoint(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
            return error.DriverFailed;
        }
        const vtable: sql_driver.Driver.VTable = .{
            .exec = exec,
            .query = query,
            .beginTx = beginTx,
            .dialect = dialect,
            .close = close,
            .ping = ping,
            .inTransaction = inTransaction,
            .beginSavepoint = beginSavepoint,
        };
    };
    var cap = PgCapture{ .alloc = allocator };
    defer if (cap.last_sql) |s| allocator.free(s);
    const pg_drv = sql_driver.Driver{ .ptr = &cap, .vtable = &PgCapture.vtable };

    const VerDoc = Schema("T1PgVerDoc", .{
        .fields = &.{
            field.String("title"),
            field.Version("version").StorageKey("Version"),
        },
    });
    const vg = comptime buildGraph(&.{VerDoc});
    const vcli = client_mod.EntityClient(vg.types, vg.types[0]).init(allocator, pg_drv);
    {
        var u = vcli.Update();
        defer u.deinit();
        _ = try u.Where(sql.EQ("id", .{ .int = 1 }));
        _ = try u.setFieldValue("title", "new");
        _ = try u.setFieldValue("version", 1);
        _ = try u.Save();
        const emitted = cap.last_sql orelse return error.TestExpectedEqual;
        try std.testing.expect(std.mem.indexOf(u8, emitted, "\"Version\" = \"Version\" + 1") != null);
    }
}

test "Track2: MySQL SaveOne resolves rows_affected=0 for edge-only and idempotent updates" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");

    const IntRows = struct {
        values: []const i64,
        idx: usize = 0,

        fn columnCount(_: *anyopaque) usize {
            return 1;
        }
        fn colName(_: *anyopaque, _: usize) []const u8 {
            return "c";
        }
        fn getBool(_: *anyopaque, _: usize) ?bool {
            return null;
        }
        fn getInt(ptr: *anyopaque, _: usize) ?i64 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.values[self.idx - 1];
        }
        fn getFloat(_: *anyopaque, _: usize) ?f64 {
            return null;
        }
        fn getText(_: *anyopaque, _: usize) ?[]const u8 {
            return null;
        }
        fn getBlob(_: *anyopaque, _: usize) ?[]const u8 {
            return null;
        }
        fn isNull(_: *anyopaque, _: usize) bool {
            return false;
        }
        const row_vtable: sql_driver.Row.VTable = .{
            .columnCount = columnCount,
            .columnName = colName,
            .getBool = getBool,
            .getInt = getInt,
            .getFloat = getFloat,
            .getText = getText,
            .getBlob = getBlob,
            .isNull = isNull,
        };
        fn next(ptr: *anyopaque) ?sql_driver.Row {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (self.idx >= self.values.len) return null;
            self.idx += 1;
            return .{ .ptr = ptr, .vtable = &row_vtable };
        }
        fn deinit(_: *anyopaque) void {}
        const rows_vtable: sql_driver.Rows.VTable = .{
            .next = next,
            .deinit = deinit,
        };
    };

    const MockMysqlZero = struct {
        pk_values: []const i64 = &.{1},
        count_val: [1]i64 = .{1},
        count_queries: usize = 0,
        row_state: IntRows = .{ .values = &.{} },

        fn exec(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
            return .{ .rows_affected = 0, .rows_affected_known = true, .last_insert_id = null };
        }
        fn query(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, s: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (std.mem.indexOf(u8, s, "COUNT(*)") != null) {
                self.count_queries += 1;
                self.row_state = .{ .values = &self.count_val, .idx = 0 };
            } else {
                self.row_state = .{ .values = self.pk_values, .idx = 0 };
            }
            return .{ .ptr = &self.row_state, .vtable = &IntRows.rows_vtable };
        }
        fn beginTx(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
            return error.DriverFailed;
        }
        fn dialect(_: *anyopaque) Dialect {
            return Dialect.mysql;
        }
        fn close(_: *anyopaque) void {}
        fn ping(_: *anyopaque) sql_driver.Error!void {}
        fn inTransaction(_: *anyopaque) bool {
            return false;
        }
        fn beginSavepoint(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
            return error.DriverFailed;
        }
        const vtable: sql_driver.Driver.VTable = .{
            .exec = exec,
            .query = query,
            .beginTx = beginTx,
            .dialect = dialect,
            .close = close,
            .ping = ping,
            .inTransaction = inTransaction,
            .beginSavepoint = beginSavepoint,
        };
    };

    const S = struct {
        const index = @import("../core/index.zig");
        const Tag = struct {
            pub const schema_name = "T2MysqlSaveOneTag";
            pub const fields: []const field.Field = &.{field.String("label")};
            pub const edges: []const edge.Edge = &.{edge.To("posts", Post)};
            pub const indexes: []const index.Index = &.{};
        };
        const Post = struct {
            pub const schema_name = "T2MysqlSaveOnePost";
            pub const fields: []const field.Field = &.{field.String("title")};
            pub const edges: []const edge.Edge = &.{edge.To("tags", Tag)};
            pub const indexes: []const index.Index = &.{};
        };
    };
    const g = comptime buildGraph(&.{ S.Tag, S.Post });

    var mock = MockMysqlZero{};
    const drv = sql_driver.Driver{ .ptr = &mock, .vtable = &MockMysqlZero.vtable };
    const cli = client_mod.EntityClient(g.types, g.types[1]).init(allocator, drv);

    // Edge-only SaveOne reuses matched_pks (no extra COUNT(*) query): 1 -> ok, 0 -> NotFound, 2 -> NotSingular.
    {
        mock.pk_values = &.{1};
        var u = cli.Update();
        defer u.deinit();
        _ = try u.Where(sql.EQ("id", .{ .int = 1 }));
        _ = try u.AddEdgeIDs("tags", &.{10});
        try u.SaveOne();
        try std.testing.expectEqual(@as(usize, 0), mock.count_queries);
    }
    {
        mock.pk_values = &.{};
        var u = cli.Update();
        defer u.deinit();
        _ = try u.Where(sql.EQ("id", .{ .int = 999 }));
        _ = try u.AddEdgeIDs("tags", &.{10});
        try std.testing.expectError(error.NotFound, u.SaveOne());
        try std.testing.expectEqual(@as(usize, 0), mock.count_queries);
    }
    {
        mock.pk_values = &.{ 1, 2 };
        var u = cli.Update();
        defer u.deinit();
        _ = try u.AddEdgeIDs("tags", &.{10});
        try std.testing.expectError(error.NotSingular, u.SaveOne());
        try std.testing.expectEqual(@as(usize, 0), mock.count_queries);
    }

    // Idempotent SaveOne (no edge actions) falls back to COUNT(*): 1 -> ok, 0 -> NotFound, 2 -> NotSingular.
    {
        mock.count_val = .{1};
        var u = cli.Update();
        defer u.deinit();
        _ = try u.Where(sql.EQ("id", .{ .int = 1 }));
        _ = try u.setFieldValue("title", "same");
        try u.SaveOne();
        try std.testing.expectEqual(@as(usize, 1), mock.count_queries);
    }
    {
        mock.count_val = .{0};
        var u = cli.Update();
        defer u.deinit();
        _ = try u.Where(sql.EQ("id", .{ .int = 999 }));
        _ = try u.setFieldValue("title", "same");
        try std.testing.expectError(error.NotFound, u.SaveOne());
        try std.testing.expectEqual(@as(usize, 2), mock.count_queries);
    }
    {
        mock.count_val = .{2};
        var u = cli.Update();
        defer u.deinit();
        _ = try u.setFieldValue("title", "same");
        try std.testing.expectError(error.NotSingular, u.SaveOne());
        try std.testing.expectEqual(@as(usize, 3), mock.count_queries);
    }
}

test "Track2: Update.Modify JOIN qualifies pre-injected root predicates (soft_delete + tenant)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const mixin = @import("../core/mixin.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    // Both tables carry `deleted_at` AND `tenant_id` so unqualified root
    // predicates fail SQLite with `ambiguous column name`.
    const Customer = Schema("T2QualCustomer", .{
        .fields = &.{ field.Int("tenant_id"), field.String("name") },
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const Order = Schema("T2QualOrder", .{
        .fields = &.{ field.Int("tenant_id"), field.Int("buyer_id"), field.String("status") },
        .edges = &.{edge.From("buyer", Customer).Field("buyer_id")},
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const g = comptime buildGraph(&.{ Customer, Order });

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    var chain = intercept.InterceptorChain.init(allocator);
    defer chain.deinit();
    var tenant_id: i64 = 7;
    try chain.use(.{
        .ctx = @ptrCast(&tenant_id),
        .intercept = struct {
            fn f(ctx: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
                const tid: *const i64 = @ptrCast(@alignCast(ctx.?));
                try view.whereEq("tenant_id", .{ .int = tid.* });
            }
        }.f,
    });

    const LogCapture = struct {
        var last_sql: ?[]u8 = null;
        var alloc: std.mem.Allocator = undefined;
        fn onExec(ctx: LogContext) void {
            if (last_sql) |old| alloc.free(old);
            last_sql = alloc.dupe(u8, ctx.sql) catch null;
        }
    };
    LogCapture.last_sql = null;
    LogCapture.alloc = allocator;
    defer if (LogCapture.last_sql) |s| allocator.free(s);

    const root = client_mod.makeClient(g.types, allocator, drv.asDriver());
    var cust_cli = root.t2_qual_customer;
    cust_cli.interceptors = &chain;
    var order_cli = root.t2_qual_order;
    order_cli.interceptors = &chain;
    order_cli.logger = .{ .onExec = LogCapture.onExec };

    var cb = try cust_cli.Create();
    defer cb.deinit();
    _ = try cb.setFieldValue("name", "alice");
    var cust = try cb.Save();
    defer cust_cli.deinitRow(&cust);

    var ob = try order_cli.Create();
    defer ob.deinit();
    _ = try ob.setFieldValue("buyer_id", cust.id);
    _ = try ob.setFieldValue("status", "open");
    var ord = try ob.Save();
    defer order_cli.deinitRow(&ord);

    var u = order_cli.Update();
    defer u.deinit();
    _ = u.Modify(null, struct {
        fn modify(_: ?*anyopaque, b: *sql.UpdateBuilder) anyerror!void {
            _ = b.as("o");
            _ = try b.join(.{
                .kind = .inner,
                .table = .{ .name = "t2_qual_customer", .alias = "c" },
                .on_columns = .{
                    .left = "buyer_id",
                    .left_qualifier = "o",
                    .right = "id",
                    .right_qualifier = "c",
                },
            });
            _ = try b.set("o.status", .{ .string = "closed" });
            _ = try b.where(sql.EQ("c.name", .{ .string = "alice" }));
        }
    }.modify);
    try std.testing.expectEqual(@as(usize, 1), try u.Save());

    const emitted = LogCapture.last_sql orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.indexOf(u8, emitted, "\"o\".\"deleted_at\" IS NULL") != null);
    try std.testing.expect(std.mem.indexOf(u8, emitted, "\"o\".\"tenant_id\" = ?") != null);
}

test "Track2: DeleteBuilder.Restore runs update hooks, logs, and enforces optimistic locking" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const mixin = @import("../core/mixin.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const Doc = Schema("T2RestoreDoc", .{
        .fields = &.{
            field.String("title"),
            field.Version("version"),
        },
        .mixins = &.{mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const g = comptime buildGraph(&.{Doc});
    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    const Tracker = struct {
        var before_update: usize = 0;
        var after_update: usize = 0;
        var log_calls: usize = 0;
        fn before(_: *HookContext) HookError!void {
            before_update += 1;
        }
        fn after(_: *HookContext) HookError!void {
            after_update += 1;
        }
        fn onExec(_: LogContext) void {
            log_calls += 1;
        }
    };
    Tracker.before_update = 0;
    Tracker.after_update = 0;
    Tracker.log_calls = 0;

    const hooks = [_]Hook{.{ .op = .update, .before = Tracker.before, .after = Tracker.after }};
    var cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv.asDriver());
    cli.hooks = &hooks;
    cli.logger = .{ .onExec = Tracker.onExec };

    var cb = try cli.Create();
    defer cb.deinit();
    _ = try cb.setFieldValue("title", "hello");
    _ = try cb.setFieldValue("version", 1);
    var doc = try cb.Save();
    defer cli.deinitRow(&doc);

    // Soft delete with version 1 -> bumps version to 2.
    {
        var d = cli.Delete();
        defer d.deinit();
        _ = d.setVersion(1);
        _ = try d.Where(sql.EQ("id", .{ .int = doc.id }));
        try std.testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    // Stale version on Restore fails with OptimisticLockConflict and does not run after-hook.
    {
        var d = cli.Delete();
        defer d.deinit();
        _ = d.setVersion(1);
        try std.testing.expectError(error.OptimisticLockConflict, d.Restore(doc.id));
        try std.testing.expectEqual(@as(usize, 1), Tracker.before_update);
        try std.testing.expectEqual(@as(usize, 0), Tracker.after_update);
    }

    // Matching version (2) restores the row, bumps version to 3, fires hooks, and logs.
    {
        const logs_before = Tracker.log_calls;
        var d = cli.Delete();
        defer d.deinit();
        _ = d.setVersion(2);
        try std.testing.expect(try d.Restore(doc.id));
        try std.testing.expectEqual(@as(usize, 2), Tracker.before_update);
        try std.testing.expectEqual(@as(usize, 1), Tracker.after_update);
        try std.testing.expectEqual(logs_before + 1, Tracker.log_calls);
    }

    var q = cli.Query();
    defer q.deinit();
    _ = try q.Where(sql.EQ("id", .{ .int = doc.id }));
    var restored = try q.Only();
    defer cli.deinitRow(&restored);
    try std.testing.expectEqual(@as(i64, 3), restored.version);
    try std.testing.expectEqual(@as(?i64, null), restored.deleted_at);
}

test "Track2: BulkUpdateBuilder.Save auto-fills updated_by and updated_at unless explicitly set" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const mixin = @import("../core/mixin.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");

    const AuditRow = Schema("T2BulkAuditRow", .{
        .fields = &.{field.String("name")},
        .mixins = &.{ mixin.AuditMixin, mixin.TimeMixin },
    });
    const g = comptime buildGraph(&.{AuditRow});
    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    const cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv.asDriver());
    const scoped = cli.withContext(.{ .user_id = 77 });

    var id1: i64 = 0;
    var id2: i64 = 0;
    {
        var c1 = try cli.Create();
        defer c1.deinit();
        _ = try c1.setFieldValue("name", "one");
        var e1 = try c1.Save();
        id1 = e1.id;
        defer cli.deinitRow(&e1);

        var c2 = try cli.Create();
        defer c2.deinit();
        _ = try c2.setFieldValue("name", "two");
        var e2 = try c2.Save();
        id2 = e2.id;
        defer cli.deinitRow(&e2);
    }

    // Row 1 omits updated_by/updated_at (auto-filled); Row 2 sets them explicitly (preserved).
    {
        var bu = scoped.BulkUpdate();
        defer bu.deinit();
        _ = try (try bu.Row(id1)).setFieldValue("name", "one-edited");
        _ = try (try (try (try bu.Row(id2)).setFieldValue("name", "two-edited")).setFieldValue("updated_by", 99)).setFieldValue("updated_at", 123456);
        try std.testing.expectEqual(@as(usize, 2), try bu.Save());
    }

    {
        var q = cli.Query();
        defer q.deinit();
        _ = try q.Where(sql.EQ("id", .{ .int = id1 }));
        var e1 = try q.Only();
        defer cli.deinitRow(&e1);
        try std.testing.expectEqual(@as(?i64, 77), e1.updated_by);
        try std.testing.expect(e1.updated_at != null and e1.updated_at.? > 0);
    }
    {
        var q = cli.Query();
        defer q.deinit();
        _ = try q.Where(sql.EQ("id", .{ .int = id2 }));
        var e2 = try q.Only();
        defer cli.deinitRow(&e2);
        try std.testing.expectEqual(@as(?i64, 99), e2.updated_by);
        try std.testing.expectEqual(@as(?i64, 123456), e2.updated_at);
    }
}

test "Track2: MySQL multi-table Update.Modify offsets maskSensitiveArgs past JOIN ON params" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");

    const MockMysql = struct {
        fn exec(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
            return .{ .rows_affected = 1, .rows_affected_known = true, .last_insert_id = null };
        }
        fn query(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
            return error.DriverFailed;
        }
        fn beginTx(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
            return error.DriverFailed;
        }
        fn dialect(_: *anyopaque) Dialect {
            return Dialect.mysql;
        }
        fn close(_: *anyopaque) void {}
        fn ping(_: *anyopaque) sql_driver.Error!void {}
        fn inTransaction(_: *anyopaque) bool {
            return false;
        }
        fn beginSavepoint(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
            return error.DriverFailed;
        }
        const vtable: sql_driver.Driver.VTable = .{
            .exec = exec,
            .query = query,
            .beginTx = beginTx,
            .dialect = dialect,
            .close = close,
            .ping = ping,
            .inTransaction = inTransaction,
            .beginSavepoint = beginSavepoint,
        };
    };

    const Cred = Schema("T2MysqlJoinMaskCred", .{
        .fields = &.{
            field.String("api_key").Sensitive(),
            field.String("label"),
            field.Int("owner_id"),
        },
    });
    const g = comptime buildGraph(&.{Cred});

    const Capture = struct {
        var join_arg_ok: bool = false;
        var secret_masked: bool = false;
        var label_intact: bool = false;
        var where_arg_ok: bool = false;
        var saw_plaintext: bool = false;

        fn onExec(ctx: LogContext) void {
            const args = ctx.args orelse return;
            // Expected MySQL arg layout:
            // [0] JOIN ON c.region = "us-east"
            // [1] SET api_key = "***" (masked)
            // [2] SET label = "prod"
            // [3] WHERE o.id = 42
            for (args) |a| {
                if (a == .string and std.mem.eql(u8, a.string, "sk-live-secret")) {
                    saw_plaintext = true;
                }
            }
            if (args.len == 4) {
                join_arg_ok = args[0] == .string and std.mem.eql(u8, args[0].string, "us-east");
                secret_masked = args[1] == .string and std.mem.eql(u8, args[1].string, "***");
                label_intact = args[2] == .string and std.mem.eql(u8, args[2].string, "prod");
                where_arg_ok = args[3] == .int and args[3].int == 42;
            }
        }
    };
    Capture.join_arg_ok = false;
    Capture.secret_masked = false;
    Capture.label_intact = false;
    Capture.where_arg_ok = false;
    Capture.saw_plaintext = false;

    var dummy: u8 = 0;
    const drv = sql_driver.Driver{ .ptr = &dummy, .vtable = &MockMysql.vtable };
    var cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv);
    cli.logger = .{ .onExec = Capture.onExec };

    var u = cli.Update();
    defer u.deinit();
    _ = try u.setFieldValue("api_key", "sk-live-secret");
    _ = try u.setFieldValue("label", "prod");
    _ = try u.Where(sql.EQ("id", .{ .int = 42 }));
    _ = u.Modify(null, struct {
        fn modify(_: ?*anyopaque, b: *sql.UpdateBuilder) anyerror!void {
            _ = b.as("o");
            _ = try b.join(.{
                .kind = .inner,
                .table = .{ .name = "owners", .alias = "c" },
                .on_columns = .{
                    .left = "owner_id",
                    .left_qualifier = "o",
                    .right = "id",
                    .right_qualifier = "c",
                },
                .on = sql.EQ("c.region", .{ .string = "us-east" }),
            });
        }
    }.modify);
    _ = try u.Save();

    try std.testing.expect(!Capture.saw_plaintext);
    try std.testing.expect(Capture.join_arg_ok);
    try std.testing.expect(Capture.secret_masked);
    try std.testing.expect(Capture.label_intact);
    try std.testing.expect(Capture.where_arg_ok);
}

test "Wave2b BUG-10: UUID-PK AddEdge, AddEdgeIDs, RemoveEdgeIDs, SetEdgeIDs with buffer mutation" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge_mod = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    const Tag = Schema("W2bUuidTag", .{
        .fields = &.{
            field.UUID("id"),
            field.String("name"),
        },
    });
    const CarBase = Schema("W2bUuidCar", .{
        .fields = &.{
            field.UUID("id"),
            field.String("model"),
            field.UUID("owner_id").Optional(),
        },
    });
    const UserBase = Schema("W2bUuidUser", .{
        .fields = &.{
            field.UUID("id"),
            field.String("name"),
        },
    });
    const User = struct {
        pub const schema_name = UserBase.schema_name;
        pub const fields = UserBase.fields;
        pub const edges = &.{
            edge_mod.To("tags", Tag),
            edge_mod.To("cars", CarBase).Field("owner_id"),
        };
        pub const indexes = UserBase.indexes;
    };
    const Car = struct {
        pub const schema_name = CarBase.schema_name;
        pub const fields = CarBase.fields;
        pub const edges = &.{
            edge_mod.From("owner", UserBase).Ref("cars").Unique().Field("owner_id"),
        };
        pub const indexes = CarBase.indexes;
    };
    const TagWithUsers = struct {
        pub const schema_name = Tag.schema_name;
        pub const fields = Tag.fields;
        pub const edges = &.{
            edge_mod.To("users", UserBase),
        };
        pub const indexes = Tag.indexes;
    };

    const g = comptime buildGraph(&.{ User, Car, TagWithUsers });
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    const cli = client_mod.makeClient(g.types, allocator, drv.asDriver());

    // Seed two UUID tags and a UUID car.
    for ([_][]const u8{ "tag-uuid-1", "tag-uuid-2" }) |tid| {
        var cb = try cli.w2b_uuid_tag.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("id", tid);
        _ = try cb.setFieldValue("name", tid);
        var e = try cb.Save();
        cli.w2b_uuid_tag.deinitRow(&e);
    }
    {
        var cb = try cli.w2b_uuid_car.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("id", "car-uuid-1");
        _ = try cb.setFieldValue("model", "Civic");
        var e = try cb.Save();
        cli.w2b_uuid_car.deinitRow(&e);
    }

    // Create.AddEdge with a mutable stack buffer overwritten before Save().
    {
        var tmp_buf = "tag-uuid-1".*;
        var cb = try cli.w2b_uuid_user.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("id", "usr-uuid-1");
        _ = try cb.setFieldValue("name", "Alice");
        _ = try cb.AddEdge("tags", &.{tmp_buf[0..]});
        @memset(&tmp_buf, 'X');
        var e = try cb.Save();
        cli.w2b_uuid_user.deinitRow(&e);
    }
    {
        var cb = try cli.w2b_uuid_user.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("id", "usr-uuid-2");
        _ = try cb.setFieldValue("name", "Bob");
        var e = try cb.Save();
        cli.w2b_uuid_user.deinitRow(&e);
    }

    // Update.AddEdgeIDs + SetEdgeIDs (To O2M) with mutable buffer overwritten before Save().
    {
        var tag2_buf = "tag-uuid-2".*;
        var car1_buf = "car-uuid-1".*;
        var u = cli.w2b_uuid_user.Update();
        defer u.deinit();
        _ = try u.Where(sql.EQ("id", .{ .string = "usr-uuid-1" }));
        _ = try u.AddEdgeIDs("tags", &.{tag2_buf[0..]});
        _ = try u.SetEdgeIDs("cars", &.{car1_buf[0..]});
        @memset(&tag2_buf, 'Y');
        @memset(&car1_buf, 'Z');
        _ = try u.Save();
    }

    {
        var tags = try cli.w2b_uuid_user.QueryEdge("tags", &.{"usr-uuid-1"});
        defer cli.w2b_uuid_user.deinitEdgeRows("tags", &tags);
        try std.testing.expectEqual(@as(usize, 2), tags.items.len);

        var cars = try cli.w2b_uuid_user.QueryEdge("cars", &.{"usr-uuid-1"});
        defer cli.w2b_uuid_user.deinitEdgeRows("cars", &cars);
        try std.testing.expectEqual(@as(usize, 1), cars.items.len);
        try std.testing.expectEqualStrings("car-uuid-1", cars.items[0].id);
    }

    // RemoveEdgeIDs (M2M) and SetEdgeIDs (From M2O).
    {
        var u = cli.w2b_uuid_user.Update();
        defer u.deinit();
        _ = try u.Where(sql.EQ("id", .{ .string = "usr-uuid-1" }));
        _ = try u.RemoveEdgeIDs("tags", &.{"tag-uuid-1"});
        _ = try u.Save();
    }
    {
        var owner_buf = "usr-uuid-2".*;
        var u = cli.w2b_uuid_car.Update();
        defer u.deinit();
        _ = try u.Where(sql.EQ("id", .{ .string = "car-uuid-1" }));
        _ = try u.SetEdgeIDs("owner", &.{owner_buf[0..]});
        @memset(&owner_buf, 'W');
        _ = try u.Save();
    }

    {
        var tags = try cli.w2b_uuid_user.QueryEdge("tags", &.{"usr-uuid-1"});
        defer cli.w2b_uuid_user.deinitEdgeRows("tags", &tags);
        try std.testing.expectEqual(@as(usize, 1), tags.items.len);
        try std.testing.expectEqualStrings("tag-uuid-2", tags.items[0].id);

        var bob_cars = try cli.w2b_uuid_user.QueryEdge("cars", &.{"usr-uuid-2"});
        defer cli.w2b_uuid_user.deinitEdgeRows("cars", &bob_cars);
        try std.testing.expectEqual(@as(usize, 1), bob_cars.items.len);
        try std.testing.expectEqualStrings("car-uuid-1", bob_cars.items[0].id);
    }
}

test "Wave2b BUG-7: MySQL Update.Modify JOIN qualifies SET/version and deduplicates 1:N JOIN" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge_mod = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    // Part A: MySQL Update.Modify JOIN qualifies SET columns and version RHS,
    // and SaveOne with rows_affected=0 uses COUNT(DISTINCT `o`.`id`).
    {
        const Order = Schema("W2bMyJoinOrder", .{
            .fields = &.{
                field.String("status"),
                field.Version("version"),
            },
        });
        const g = comptime buildGraph(&.{Order});

        const OneRow = struct {
            returned: bool = false,
            fn next(ptr: *anyopaque) ?sql_driver.Row {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                if (self.returned) return null;
                self.returned = true;
                return .{
                    .ptr = ptr,
                    .vtable = &.{
                        .columnCount = struct {
                            fn f(_: *anyopaque) usize {
                                return 1;
                            }
                        }.f,
                        .columnName = struct {
                            fn f(_: *anyopaque, _: usize) []const u8 {
                                return "cnt";
                            }
                        }.f,
                        .getBool = struct {
                            fn f(_: *anyopaque, _: usize) ?bool {
                                return null;
                            }
                        }.f,
                        .getInt = struct {
                            fn f(_: *anyopaque, _: usize) ?i64 {
                                return 1;
                            }
                        }.f,
                        .getFloat = struct {
                            fn f(_: *anyopaque, _: usize) ?f64 {
                                return null;
                            }
                        }.f,
                        .getText = struct {
                            fn f(_: *anyopaque, _: usize) ?[]const u8 {
                                return null;
                            }
                        }.f,
                        .getBlob = struct {
                            fn f(_: *anyopaque, _: usize) ?[]const u8 {
                                return null;
                            }
                        }.f,
                        .isNull = struct {
                            fn f(_: *anyopaque, _: usize) bool {
                                return false;
                            }
                        }.f,
                    },
                };
            }
            fn deinit(_: *anyopaque) void {}
            fn nextError(_: *anyopaque) ?sql_driver.Error {
                return null;
            }
            const vtable: sql_driver.Rows.VTable = .{
                .next = next,
                .deinit = deinit,
                .nextError = nextError,
            };
        };

        const CaptureMysql = struct {
            exec_sql: [512]u8 = undefined,
            exec_len: usize = 0,
            query_sql: [512]u8 = undefined,
            query_len: usize = 0,
            return_zero_affected: bool = false,
            one_row: OneRow = .{},

            fn exec(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, sql_str: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                self.exec_len = @min(sql_str.len, self.exec_sql.len);
                @memcpy(self.exec_sql[0..self.exec_len], sql_str[0..self.exec_len]);
                return .{
                    .rows_affected = if (self.return_zero_affected) 0 else 1,
                    .rows_affected_known = true,
                    .last_insert_id = null,
                };
            }
            fn query(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, sql_str: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                self.query_len = @min(sql_str.len, self.query_sql.len);
                @memcpy(self.query_sql[0..self.query_len], sql_str[0..self.query_len]);
                self.one_row.returned = false;
                return .{ .ptr = &self.one_row, .vtable = &OneRow.vtable };
            }
            fn beginTx(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
                return error.DriverFailed;
            }
            fn dialect(_: *anyopaque) Dialect {
                return Dialect.mysql;
            }
            fn close(_: *anyopaque) void {}
            fn ping(_: *anyopaque) sql_driver.Error!void {}
            fn inTransaction(_: *anyopaque) bool {
                return false;
            }
            fn beginSavepoint(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
                return error.DriverFailed;
            }
            const vtable: sql_driver.Driver.VTable = .{
                .exec = exec,
                .query = query,
                .beginTx = beginTx,
                .dialect = dialect,
                .close = close,
                .ping = ping,
                .inTransaction = inTransaction,
                .beginSavepoint = beginSavepoint,
            };
        };

        var cap = CaptureMysql{};
        const drv = sql_driver.Driver{ .ptr = &cap, .vtable = &CaptureMysql.vtable };
        const cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv);

        // 1. Versioned UPDATE + JOIN qualifies both `o`.`status` and `o`.`version` = `o`.`version` + 1.
        {
            var u = cli.Update();
            defer u.deinit();
            _ = try u.setFieldValue("status", "paid");
            _ = try u.setFieldValue("version", 1);
            _ = try u.Where(sql.EQ("id", .{ .int = 5 }));
            _ = u.Modify(null, struct {
                fn m(_: ?*anyopaque, b: *sql.UpdateBuilder) anyerror!void {
                    _ = b.as("o");
                    _ = try b.join(.{
                        .kind = .inner,
                        .table = .{ .name = "line_items", .alias = "li" },
                        .on_columns = .{
                            .left = "id",
                            .left_qualifier = "o",
                            .right = "order_id",
                            .right_qualifier = "li",
                        },
                    });
                }
            }.m);
            _ = try u.Save();
            const emitted = cap.exec_sql[0..cap.exec_len];
            try std.testing.expect(std.mem.indexOf(u8, emitted, "`o`.`status` = ?") != null);
            try std.testing.expect(std.mem.indexOf(u8, emitted, "`o`.`version` = `o`.`version` + 1") != null);
        }

        // 2. Non-versioned idempotent SaveOne (rows_affected = 0) emits COUNT(DISTINCT `o`.`id`).
        {
            cap.return_zero_affected = true;
            var u = cli.Update();
            defer u.deinit();
            _ = try u.setFieldValue("status", "paid");
            _ = try u.Where(sql.EQ("id", .{ .int = 5 }));
            _ = u.Modify(null, struct {
                fn m(_: ?*anyopaque, b: *sql.UpdateBuilder) anyerror!void {
                    _ = b.as("o");
                    _ = try b.join(.{
                        .kind = .inner,
                        .table = .{ .name = "line_items", .alias = "li" },
                        .on_columns = .{
                            .left = "id",
                            .left_qualifier = "o",
                            .right = "order_id",
                            .right_qualifier = "li",
                        },
                    });
                }
            }.m);
            try u.SaveOne();
            const count_sql = cap.query_sql[0..cap.query_len];
            try std.testing.expect(std.mem.indexOf(u8, count_sql, "COUNT(DISTINCT `o`.`id`)") != null);
        }
    }

    // Part B: Real SQLite 1:N JOIN deduplicates fetchMatchedPKs (DISTINCT) and
    // fetchMatchedCount (COUNT(DISTINCT)) so SetEdgeIDs on 1 root with 2 joined items succeeds.
    {
        const LineItem = Schema("W2bLineItem", .{
            .fields = &.{
                field.Int("order_id"),
                field.String("sku"),
            },
        });
        const Note = Schema("W2bOrderNote", .{
            .fields = &.{
                field.String("body"),
                field.Int("order_id").Optional(),
            },
        });
        const Order = Schema("W2bOrder", .{
            .fields = &.{field.String("status")},
            .edges = &.{
                edge_mod.To("notes", Note).Field("order_id"),
            },
        });
        const g = comptime buildGraph(&.{ Order, LineItem, Note });
        var drv = try SQLiteDriver.open(allocator, ":memory:");
        defer drv.close();
        try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
        const cli = client_mod.makeClient(g.types, allocator, drv.asDriver());

        const order_id = blk: {
            var cb = try cli.w2b_order.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("status", "open");
            var e = try cb.Save();
            defer cli.w2b_order.deinitRow(&e);
            break :blk e.id;
        };
        for ([_][]const u8{ "sku-1", "sku-2" }) |sku| {
            var cb = try cli.w2b_line_item.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("order_id", order_id);
            _ = try cb.setFieldValue("sku", sku);
            var e = try cb.Save();
            cli.w2b_line_item.deinitRow(&e);
        }
        const note_id = blk: {
            var cb = try cli.w2b_order_note.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("body", "rush");
            var e = try cb.Save();
            defer cli.w2b_order_note.deinitRow(&e);
            break :blk e.id;
        };

        // 1:N join matches 2 line_items for 1 order; without SELECT DISTINCT in
        // fetchMatchedPKs, SetEdgeIDs would see 2 duplicate PKs and fail with ValidationFailed.
        var u = cli.w2b_order.Update();
        defer u.deinit();
        _ = try u.setFieldValue("status", "shipped");
        _ = try u.Where(sql.EQ("id", .{ .int = order_id }));
        _ = try u.SetEdgeIDs("notes", &.{note_id});
        _ = u.Modify(null, struct {
            fn m(_: ?*anyopaque, b: *sql.UpdateBuilder) anyerror!void {
                _ = b.as("o");
                _ = try b.join(.{
                    .kind = .inner,
                    .table = .{ .name = "w2b_line_item", .alias = "li" },
                    .on_columns = .{
                        .left = "id",
                        .left_qualifier = "o",
                        .right = "order_id",
                        .right_qualifier = "li",
                    },
                });
            }
        }.m);
        _ = try u.Save();

        var notes = try cli.w2b_order.QueryEdge("notes", &.{order_id});
        defer cli.w2b_order.deinitEdgeRows("notes", &notes);
        try std.testing.expectEqual(@as(usize, 1), notes.items.len);
        try std.testing.expectEqual(note_id, notes.items[0].id);
    }
}

test "Wave2b BUG-8: BulkUpdate updated_by guard, Restore predicate restore, and selfOwningFKField StorageKey" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge_mod = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    // 1. BulkUpdate skips auto-filling non-int or immutable updated_by.
    {
        const StrUb = Schema("W2bBulkStrUb", .{
            .fields = &.{
                field.String("name"),
                field.String("updated_by").Optional(),
            },
        });
        const ImmUb = Schema("W2bBulkImmUb", .{
            .fields = &.{
                field.String("name"),
                field.Int("updated_by").Optional().Immutable(),
            },
        });
        const g = comptime buildGraph(&.{ StrUb, ImmUb });
        var drv = try SQLiteDriver.open(allocator, ":memory:");
        defer drv.close();
        try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

        const pctx = privacy.PrivacyContext{ .user_id = 77 };
        const str_cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv.asDriver()).withContext(pctx);
        const imm_cli = client_mod.EntityClient(g.types, g.types[1]).init(allocator, drv.asDriver()).withContext(pctx);

        const sid = blk: {
            var cb = try str_cli.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("name", "a");
            var e = try cb.Save();
            defer str_cli.deinitRow(&e);
            break :blk e.id;
        };
        const iid = blk: {
            var cb = try imm_cli.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("name", "b");
            var e = try cb.Save();
            defer imm_cli.deinitRow(&e);
            break :blk e.id;
        };

        {
            var bu = try str_cli.TryBulkUpdate();
            defer bu.deinit();
            _ = try bu.Row(sid);
            _ = try bu.setFieldValue("name", "a2");
            try std.testing.expectEqual(@as(usize, 1), try bu.Save());
        }
        {
            var bu = try imm_cli.TryBulkUpdate();
            defer bu.deinit();
            _ = try bu.Row(iid);
            _ = try bu.setFieldValue("name", "b2");
            try std.testing.expectEqual(@as(usize, 1), try bu.Save());
        }
    }

    // 2. DeleteBuilder.Restore restores self.predicates length after injecting policy/interceptor preds.
    {
        const SoftItem = Schema("W2bRestorePredItem", .{
            .fields = &.{
                field.Int("tenant_id"),
                field.String("name"),
                field.Time("deleted_at").Optional(),
            },
            .soft_delete = true,
        });
        const g = comptime buildGraph(&.{SoftItem});
        var drv = try SQLiteDriver.open(allocator, ":memory:");
        defer drv.close();
        try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

        var chain = intercept.InterceptorChain.init(allocator);
        defer chain.deinit();
        try chain.use(.{
            .intercept = struct {
                fn run(_: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
                    try view.whereEq("tenant_id", .{ .int = 1 });
                }
            }.run,
        });

        const cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv.asDriver()).withInterceptors(&chain);
        const id1 = blk: {
            var cb = try cli.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("name", "r1");
            var e = try cb.Save();
            defer cli.deinitRow(&e);
            break :blk e.id;
        };
        const id2 = blk: {
            var cb = try cli.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("name", "r2");
            var e = try cb.Save();
            defer cli.deinitRow(&e);
            break :blk e.id;
        };

        {
            var d = cli.Delete();
            defer d.deinit();
            _ = try d.Where(sql.In("id", &.{ .{ .int = id1 }, .{ .int = id2 } }));
            try std.testing.expectEqual(@as(usize, 2), try d.Exec());
        }

        // Reuse the same DeleteBuilder for two Restore calls; predicates must not accumulate.
        var rd = cli.Delete();
        defer rd.deinit();
        try std.testing.expectEqual(@as(usize, 0), rd.predicates.items.len);
        try std.testing.expect(try rd.Restore(id1));
        try std.testing.expectEqual(@as(usize, 0), rd.predicates.items.len);
        try std.testing.expect(try rd.Restore(id2));
        try std.testing.expectEqual(@as(usize, 0), rd.predicates.items.len);
    }

    // 3. selfOwningFKField returns logical f.name to avoid double StorageKey mapping.
    {
        const Owner = Schema("W2bFkOwner", .{
            .fields = &.{field.String("name")},
        });
        const Vehicle = Schema("W2bFkVehicle", .{
            .fields = &.{
                field.String("model"),
                // Deliberate collision: logical field `user_fk` maps to `other_col`,
                // while `owner_id` has StorageKey("user_fk"). Double-mapping would
                // wrongly write `other_col` instead of `user_fk`.
                field.Int("user_fk").Optional().StorageKey("other_col"),
                field.Int("owner_id").Optional().StorageKey("user_fk"),
            },
            .edges = &.{
                edge_mod.From("owner", Owner).Field("owner_id").Unique(),
            },
        });
        const g = comptime buildGraph(&.{ Owner, Vehicle });
        var drv = try SQLiteDriver.open(allocator, ":memory:");
        defer drv.close();
        try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
        const cli = client_mod.makeClient(g.types, allocator, drv.asDriver());

        const owner_id = blk: {
            var cb = try cli.w2b_fk_owner.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("name", "Alice");
            var e = try cb.Save();
            defer cli.w2b_fk_owner.deinitRow(&e);
            break :blk e.id;
        };
        const car_id = blk: {
            var cb = try cli.w2b_fk_vehicle.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("model", "Accord");
            var e = try cb.Save();
            defer cli.w2b_fk_vehicle.deinitRow(&e);
            break :blk e.id;
        };

        {
            var u = cli.w2b_fk_vehicle.Update();
            defer u.deinit();
            _ = try u.Where(sql.EQ("id", .{ .int = car_id }));
            _ = try u.SetEdgeIDs("owner", &.{owner_id});
            try std.testing.expectEqual(@as(usize, 1), try u.Save());
        }

        var q = cli.w2b_fk_vehicle.Query();
        defer q.deinit();
        _ = try q.Where(sql.EQ("id", .{ .int = car_id }));
        var rows = try q.All();
        defer cli.w2b_fk_vehicle.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        try std.testing.expectEqual(@as(?i64, owner_id), rows.items[0].owner_id);
        try std.testing.expectEqual(@as(?i64, null), rows.items[0].user_fk);
    }
}

test "Wave2b BUG-13: soft_delete StorageKey across Update, Delete, Restore, BulkUpdate, BulkDelete" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    const SoftDoc = Schema("W2bSoftKeyDoc", .{
        .fields = &.{
            field.String("title"),
            field.Time("deleted_at").Optional().StorageKey("del_time"),
        },
        .soft_delete = true,
    });
    const g = comptime buildGraph(&.{SoftDoc});
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    const cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv.asDriver());

    const id1 = blk: {
        var cb = try cli.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("title", "doc1");
        var e = try cb.Save();
        defer cli.deinitRow(&e);
        break :blk e.id;
    };
    const id2 = blk: {
        var cb = try cli.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("title", "doc2");
        var e = try cb.Save();
        defer cli.deinitRow(&e);
        break :blk e.id;
    };

    // Soft Delete sets `del_time` and skips already-trashed rows.
    {
        var d = cli.Delete();
        defer d.deinit();
        _ = try d.Where(sql.EQ("id", .{ .int = id1 }));
        try std.testing.expectEqual(@as(usize, 1), try d.Exec());
    }
    {
        var d = cli.Delete();
        defer d.deinit();
        _ = try d.Where(sql.EQ("id", .{ .int = id1 }));
        try std.testing.expectEqual(@as(usize, 0), try d.Exec());
    }

    // Update and BulkUpdate ignore the soft-deleted row via `del_time IS NULL`.
    {
        var u = cli.Update();
        defer u.deinit();
        _ = try u.setFieldValue("title", "should-not-apply");
        _ = try u.Where(sql.EQ("id", .{ .int = id1 }));
        try std.testing.expectEqual(@as(usize, 0), try u.Save());
    }
    {
        var bu = try cli.TryBulkUpdate();
        defer bu.deinit();
        _ = try bu.Row(id1);
        _ = try bu.setFieldValue("title", "bulk-skip");
        _ = try bu.Row(id2);
        _ = try bu.setFieldValue("title", "doc2-updated");
        try std.testing.expectEqual(@as(usize, 1), try bu.Save());
    }

    // Restore clears `del_time` on trashed row and returns false on live row.
    {
        var d = cli.Delete();
        defer d.deinit();
        try std.testing.expect(try d.Restore(id1));
        try std.testing.expect(!(try d.Restore(id1)));
    }

    // BulkDelete soft-deletes both live rows into `del_time`.
    {
        var bd = try cli.BulkDelete();
        defer bd.deinit();
        _ = try bd.Where(sql.EQ("id", .{ .int = id1 }));
        _ = try bd.Next();
        _ = try bd.Where(sql.EQ("id", .{ .int = id2 }));
        try std.testing.expectEqual(@as(usize, 2), try bd.Exec());
    }

    // Confirm directly in SQLite that `del_time` is populated on both rows.
    {
        var rows = try drv.asDriver().query("SELECT COUNT(*) FROM w2b_soft_key_doc WHERE del_time IS NOT NULL", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(i64, 2), row.getInt(0).?);
    }
}

test "UpdateBuilder.setFields sets anonymous/named structs and BulkUpdate columns" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;

    const SetFieldItem = Schema("SetFieldItem", .{
        .fields = &.{
            field.String("name"),
            field.Int("status"),
            field.Int("stock"),
        },
    });
    const graph = comptime buildGraph(&.{SetFieldItem});
    const infos = graph.types;
    const info = comptime fromSchema(SetFieldItem);
    const preds = comptime @import("predicate.zig").makePredicates(infos, info);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    var item_id: i64 = 0;
    {
        var b = try root.set_field_item.Create();
        defer b.deinit();
        try b.setFields(.{ .name = "item", .status = 10, .stock = 5 });
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
        item_id = row.id;
    }

    // Anonymous struct literal.
    {
        var u = root.set_field_item.Update();
        defer u.deinit();
        try u.setFields(.{ .status = 20, .stock = 7 });
        _ = try u.Where(.{preds.idEQ(.{ .int = item_id })});
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var q = root.set_field_item.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.idEQ(.{ .int = item_id })});
        var row = try q.Only();
        defer root.set_field_item.deinitRow(&row);
        try std.testing.expectEqual(@as(i64, 20), row.status);
        try std.testing.expectEqual(@as(i64, 7), row.stock);
    }

    // Named struct + empty struct no-op.
    const Named = struct { status: i64, stock: i64 };
    {
        var u = root.set_field_item.Update();
        defer u.deinit();
        try u.setFields(.{});
        try u.setFields(Named{ .status = 30, .stock = 9 });
        _ = try u.Where(.{preds.idEQ(.{ .int = item_id })});
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }
    // BulkUpdateBuilder.setFields sets columns for the current Row().
    {
        var bu = root.set_field_item.BulkUpdate();
        defer bu.deinit();
        const row_b = try bu.Row(item_id);
        try row_b.setFields(.{ .status = 40, .stock = 11 });
        try std.testing.expectEqual(@as(usize, 1), try bu.Save());
    }
    {
        var q = root.set_field_item.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.idEQ(.{ .int = item_id })});
        var row = try q.Only();
        defer root.set_field_item.deinitRow(&row);
        try std.testing.expectEqual(@as(i64, 40), row.status);
        try std.testing.expectEqual(@as(i64, 11), row.stock);
    }
}
