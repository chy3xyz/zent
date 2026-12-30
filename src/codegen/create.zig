const std = @import("std");
const edgeTargetInfo = @import("graph.zig").edgeTargetInfo;
const TypeInfo = @import("graph.zig").TypeInfo;
const FieldInfo = @import("graph.zig").FieldInfo;
const EdgeInfo = @import("graph.zig").EdgeInfo;
const columnName = @import("graph.zig").columnName;
const pkColumn = @import("graph.zig").pkColumn;
const resolveThroughColumns = @import("graph.zig").resolveThroughColumns;
const sql = @import("../sql/builder.zig");
const field_value = @import("field_value.zig");
const builder_util = @import("builder_util.zig");
const field_suggest = @import("field_suggest.zig");
const sql_driver = @import("../sql/driver.zig");
const Dialect = @import("../base/dialect.zig").Dialect;
const Hook = @import("../runtime/hook.zig").Hook;
const HookContext = @import("../runtime/hook.zig").HookContext;
const HookError = @import("../runtime/hook.zig").HookError;
const Op = @import("../runtime/hook.zig").Op;
const rthook = @import("../runtime/hook.zig");
const zent_log = @import("../base/log.zig");
const privacy = @import("../privacy/policy.zig");
const Logger = @import("../sql/logger.zig").Logger;
const LogContext = @import("../sql/logger.zig").LogContext;
const nowUs = @import("../sql/logger.zig").nowUs;
const intercept = @import("../runtime/intercept.zig");

fn mapBuildError(err: anyerror) sql_driver.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.DriverFailed,
    };
}

/// A runtime field value entry.
pub const FieldValue = struct {
    name: []const u8,
    value: sql.Value,
};

fn findEdgeInfo(comptime info: TypeInfo, comptime name: []const u8) EdgeInfo {
    for (info.edges) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    @compileError("Edge not found: " ++ name ++ " on " ++ info.name);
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

/// The caller's own value for a textual (uuid) primary key, or `null` when the
/// values hold none. `setFieldValue` binds a `string` / `uuid` / `text` field as
/// `.string`, so any other shape for the key — an explicit `.null`, or a name
/// that was never set — leaves the key just as unknown as an omitted one, and
/// the caller gets `error.MissingPrimaryKey` rather than `""`. Matches both the
/// logical PK field name and its physical `StorageKey` column name.
fn textPrimaryKeyFrom(values: []const FieldValue, pk_field: []const u8, pk_col: []const u8) ?[]const u8 {
    for (values) |fv| {
        if ((std.mem.eql(u8, fv.name, pk_field) or std.mem.eql(u8, fv.name, pk_col)) and fv.value == .string) return fv.value.string;
    }
    return null;
}

/// Return the caller-supplied non-zero integer primary key from `values`, or
/// `null` when the key was omitted or zero (auto-increment). Matches both the
/// logical PK field name and its physical `StorageKey` column name.
fn intPrimaryKeyFrom(values: []const FieldValue, pk_field: []const u8, pk_col: []const u8) ?i64 {
    for (values) |fv| {
        if ((std.mem.eql(u8, fv.name, pk_field) or std.mem.eql(u8, fv.name, pk_col)) and fv.value == .int and fv.value.int != 0) return fv.value.int;
    }
    return null;
}

/// Generate a Create builder for an entity.
pub fn CreateBuilder(comptime infos: []const TypeInfo, comptime info: TypeInfo, comptime Entity: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        driver: sql_driver.Driver,
        values: std.array_list.Managed(FieldValue),
        edge_values: std.array_list.Managed(EdgeValue),
        /// The strings this builder allocated and therefore owns: a JSON
        /// document serialized for a `JSON` field, and a `field.Vector`'s
        /// `[a,b,c]` text form. Every `.string` value *not* on this list
        /// borrows from the caller, which is why the list exists at all.
        owned_strings: std.array_list.Managed([]const u8),
        hooks: []const Hook,
        privacy_ctx: ?privacy.PrivacyContext = null,
        logger: Logger = .{},
        timeout_ms: ?u32 = null,
        execution_context: sql_driver.ExecutionContext = .{},
        upsert_conflict_columns: ?[]const []const u8 = null,
        upsert_set_exprs: ?[]const UpsertSetExpr = null,
        interceptors: ?*intercept.InterceptorChain = null,

        const EdgeValue = struct {
            edge: []const u8,
            ids: []const sql.Value,
        };

        pub fn init(allocator: std.mem.Allocator, driver: sql_driver.Driver, hooks: []const Hook, privacy_ctx: ?privacy.PrivacyContext) Self {
            return .{
                .allocator = allocator,
                .driver = driver,
                .hooks = hooks,
                .privacy_ctx = privacy_ctx,
                .values = std.array_list.Managed(FieldValue).init(allocator),
                .edge_values = std.array_list.Managed(EdgeValue).init(allocator),
                .owned_strings = std.array_list.Managed([]const u8).init(allocator),
            };
        }

        pub fn deinit(self: *Self) void {
            for (self.owned_strings.items) |s| self.allocator.free(s);
            self.owned_strings.deinit();
            self.values.deinit();
            for (self.edge_values.items) |ev| {
                if (ev.ids.len > 0) self.allocator.free(ev.ids);
            }
            self.edge_values.deinit();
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

        // Set field value helper (dynamic, no compile-time checking).
        pub fn setValue(self: *Self, name: []const u8, value: sql.Value) !*Self {
            try self.values.append(.{ .name = name, .value = value });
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
            // The field's **logical** type, which is what picks the `sql.Value`
            // tag a `[]const u8` travels under (`field_value.toSqlValue`) — the
            // Zig type cannot tell a `Bytes` column from a `String` one.
            comptime var logical_type: @TypeOf(info.fields[0].field_type) = undefined;
            // A `field.Vector` value is `[]const f32` and reaches the driver as
            // its text form, so it is encoded (and dimension-checked) here:
            // `toSqlValue` has no allocator and no schema to check against.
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
                    // The owned-string list is what releases this on the way out, so
                    // the guard only covers the append: disarmed by the block once
                    // ownership has moved (a bare `errdefer` around both statements
                    // would free the string the list is holding).
                    {
                        errdefer self.allocator.free(json_str);
                        try self.owned_strings.append(json_str);
                    }
                    return try self.setValue(field_name, .{ .string = json_str });
                }
                return try self.setValue(field_name, .null);
            }

            if (comptime logical_type == .vector) {
                const text = try field_value.vectorTextAlloc(self.allocator, value, vector_dims orelse 0);
                if (text) |t| {
                    {
                        errdefer self.allocator.free(t);
                        try self.owned_strings.append(t);
                    }
                    return try self.setValue(field_name, .{ .string = t });
                }
                return try self.setValue(field_name, .null);
            }

            return try self.setValue(field_name, field_value.toSqlValue(logical_type, value));
        }

        /// Set several fields from a struct value in one call.
        ///
        /// Accepts an anonymous struct literal or a named struct whose field
        /// names are entity field names; each field goes through
        /// `setFieldValue`, so compile-time name/type checks, JSON/vector
        /// encoding and owned-string cleanup are identical. Fields apply in
        /// struct declaration order; an empty struct is a no-op. On error,
        /// fields already applied remain (discard/deinit the builder on error).
        /// Edges use the edge methods, not this helper.
        pub fn setFields(self: *Self, fields: anytype) !void {
            try builder_util.setFields(self, fields);
        }

        /// Add target IDs for an M2M edge.
        /// After Save(), junction table rows will be inserted automatically.
        /// Accepts either `[]const i64` or `[]const []const u8` matching the
        /// target entity's primary key type; string keys are duplicated into
        /// `owned_strings` so caller buffers need not outlive the builder.
        pub fn AddEdge(self: *Self, comptime edge_name: []const u8, ids: []const edgeTargetPkType(infos, info, edge_name)) !*Self {
            comptime {
                const edge = findEdgeInfo(info, edge_name);
                if (edge.relation != .m2m) {
                    @compileError("AddEdge is only supported for M2M edges: " ++ edge_name);
                }
            }
            const TargetPkT = comptime edgeTargetPkType(infos, info, edge_name);
            if (ids.len == 0) {
                try self.edge_values.append(.{ .edge = edge_name, .ids = &.{} });
                return self;
            }
            const vals = try self.allocator.alloc(sql.Value, ids.len);
            errdefer self.allocator.free(vals);
            for (ids, 0..) |id, i| {
                if (comptime TargetPkT == i64) {
                    vals[i] = pkToSqlValue(TargetPkT, id);
                } else {
                    const duped = try self.allocator.dupe(u8, id);
                    {
                        errdefer self.allocator.free(duped);
                        try self.owned_strings.append(duped);
                    }
                    vals[i] = pkToSqlValue(TargetPkT, duped);
                }
            }
            try self.edge_values.append(.{ .edge = edge_name, .ids = vals });
            return self;
        }

        /// Explicit, and it **grows**: v0.67.0 added `MissingLastInsertId`,
        /// v0.69.0 `InconsistentRowFields`, v0.69.0 `MissingPrimaryKey`. A
        /// member is only ever added for a failure a caller could act on,
        /// never renamed — but a caller that switches over this set must end
        /// with `else =>`, or a minor release will not compile. See
        /// `docs/BEST_PRACTICES.md` ("Error sets that grow").
        const SaveError = sql_driver.Error || HookError || error{ PrivacyDenied, NotFound, TypeMismatch, ColumnCountMismatch, ValidationFailed, InterceptFailed, MissingLastInsertId, MissingPrimaryKey };

        /// Run the interceptor chain (`.create`). `whereEq` fills omitted
        /// columns; already-set fields are left alone. Errors collapse to
        /// `error.InterceptFailed` so Save keeps an explicit error set.
        fn runInterceptors(self: *Self) error{InterceptFailed}!void {
            const chain = self.interceptors orelse return;
            var view = intercept.QueryView{
                .op = .create,
                .table_name = info.table_name,
                .sink = self,
                .add_eq_fn = addEqField,
            };
            chain.run(&view) catch return error.InterceptFailed;
        }

        /// QueryView sink: set `field_name = value` when the caller omitted
        /// it. Unknown fields are rejected; a duplicate name (whether spelled
        /// by logical field name or physical `StorageKey` column name) is a no-op.
        fn addEqField(sink: *anyopaque, field_name: []const u8, value: sql.Value) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(sink));
            var found = false;
            inline for (info.fields) |f| {
                if (std.mem.eql(u8, f.name, field_name) or std.mem.eql(u8, f.column_name, field_name)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                field_suggest.warnUnknownField(info, field_name, "interceptor whereEq");
                return error.UnknownField;
            }
            const target_col = columnName(info, field_name);
            for (self.values.items) |fv| {
                if (std.mem.eql(u8, fv.name, field_name) or std.mem.eql(u8, columnName(info, fv.name), target_col)) return;
            }
            try self.values.append(.{ .name = field_name, .value = value });
        }

        /// Insert the row and return it with its primary key filled in.
        ///
        /// `error.MissingLastInsertId` means the statement ran but the driver
        /// reported no id for it, so the row's key is unknown. The row is not
        /// re-read to find it (`Save` has no unique key to look it up by), and
        /// `0` would name a row that does not exist.
        ///
        /// `error.MissingPrimaryKey` is the same "the key is unknown" on the
        /// path that has no id to report in the first place: a textual (uuid)
        /// key on MySQL, which has no `RETURNING`, so the caller's own value is
        /// the only source — the library generates no key (`core/id.zig` is a
        /// helper set the caller drives) and MySQL fills no `CHAR(36)` key in.
        /// It is decided **before** the statement runs, so no row is written: an
        /// empty string names a row that does not exist, and every later call
        /// would pass it around as an id.
        pub fn Save(self: *Self) SaveError!Entity {
            return self.saveInternal(false, false, null, self.allocator);
        }

        /// `Save`, with the returned entity owned by `arena`: its string /
        /// slice fields and its JSON payload (parsed into an arena that is a
        /// child of `arena`) all come from there, so `arena.deinit()` is the
        /// release. The entity must **not** be passed to `deinitEntity` /
        /// `deinitRow` afterwards.
        ///
        /// The complement of `AllIn`: a handler that owns one arena can
        /// create and read through it without tracking anything per row.
        pub fn SaveIn(self: *Self, arena: *std.heap.ArenaAllocator) SaveError!Entity {
            return self.saveInternal(false, false, null, arena.allocator());
        }

        pub fn SaveOrUpdate(self: *Self) SaveError!Entity {
            return self.saveInternal(true, false, null, self.allocator);
        }

        /// Insert the row, silently ignoring unique-key conflicts.
        /// MySQL → INSERT IGNORE, PostgreSQL → ON CONFLICT DO NOTHING,
        /// SQLite → INSERT OR IGNORE.
        pub fn SaveIgnore(self: *Self) SaveError!Entity {
            return self.saveInternal(false, true, null, self.allocator);
        }

        /// Upsert using the given columns as the conflict target instead of
        /// the primary key. Requires a matching UNIQUE index on those columns.
        pub fn SaveOrUpdateOn(self: *Self, conflict_columns: []const []const u8) SaveError!Entity {
            self.upsert_conflict_columns = conflict_columns;
            return self.saveInternal(true, false, conflict_columns, self.allocator);
        }

        /// Upsert with a custom conflict target AND per-column SET
        /// expressions. Columns without an entry keep the default
        /// `col = EXCLUDED.col` assignment. Requires a matching UNIQUE index
        /// on `conflict_columns`.
        pub fn SaveOrUpdateOnWith(self: *Self, conflict_columns: []const []const u8, update_exprs: []const UpsertSetExpr) SaveError!Entity {
            self.upsert_conflict_columns = conflict_columns;
            self.upsert_set_exprs = update_exprs;
            return self.saveInternal(true, false, conflict_columns, self.allocator);
        }

        /// `entity_alloc` owns the *returned entity* only — its owning fields
        /// and its JSON arena. The statement itself (columns, args, SQL text,
        /// builders) stays on `self.allocator`, which is what the `defer`s in
        /// here free; handing those to an arena would just strand them until
        /// the arena dies. `Save` passes `self.allocator` (unchanged
        /// behaviour), `SaveIn` passes the caller's arena.
        fn saveInternal(self: *Self, comptime or_replace: bool, comptime ignore_conflicts: bool, conflict_columns: ?[]const []const u8, entity_alloc: std.mem.Allocator) SaveError!Entity {
            if (conflict_columns) |cc| if (cc.len == 0) return error.ValidationFailed;
            if (info.policy) |p| {
                var ctx = self.privacy_ctx orelse return error.PrivacyDenied;
                ctx.op = .create;
                const result = p.eval(ctx);
                if (result.decision == .deny) return error.PrivacyDenied;
            }
            fillAuditUser(info, self.privacy_ctx, &self.values, false);
            try self.runInterceptors();
            // Build mutated slice from field values for hook context.
            const mutated = try self.allocator.alloc(sql.Value, self.values.items.len);
            defer self.allocator.free(mutated);
            for (self.values.items, 0..) |fv, i| {
                mutated[i] = fv.value;
            }
            var hook_ctx = HookContext{
                .op = .create,
                .table_name = info.table_name,
                .mutated = mutated,
                .privacy = blk: {
                    var pc = self.privacy_ctx orelse privacy.PrivacyContext{};
                    pc.op = .create;
                    break :blk pc;
                },
            };
            try rthook.globalBefore(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .create) {
                    if (h.before) |f| try f(&hook_ctx);
                }
            }
            errdefer {
                rthook.globalAfter(&hook_ctx);
                for (self.hooks) |h| {
                    if (h.op == .create) {
                        if (h.after) |f| f(&hook_ctx) catch |err| {
                            zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                        };
                    }
                }
            }

            var columns = std.array_list.Managed([]const u8).init(self.allocator);
            defer columns.deinit();
            var args = std.array_list.Managed(sql.Value).init(self.allocator);
            defer args.deinit();

            for (self.values.items) |fv| {
                inline for (info.fields) |f| {
                    if (std.mem.eql(u8, f.name, fv.name) or std.mem.eql(u8, f.column_name, fv.name)) {
                        try validateSqlValue(f, fv.value);
                    }
                }
                try columns.append(columnName(info, fv.name));
                try args.append(fv.value);
            }

            // Insert the entity. For dialects that support RETURNING (PostgreSQL,
            // SQLite 3.35+) we use a query path to fetch the id atomically; for
            // MySQL we fall back to driver.exec and read last_insert_id.
            const dialect = self.driver.dialect();
            const dialect_kind = dialect.kind();
            const supports_returning = dialect_kind != .mysql;
            const is_postgres = dialect_kind == .postgres;
            const is_sqlite = dialect_kind == .sqlite;

            // Build the upsert suffix per dialect. For SQLite we use the
            // built-in InsertOrReplace builder. For PG we append ON CONFLICT
            // (cols) DO UPDATE SET col=excluded.col ... For MySQL we generate
            // ON DUPLICATE KEY UPDATE (the old REPLACE prefix has been removed).
            // For plain Save (or_replace=false) the suffix is empty.
            const is_mysql = dialect_kind == .mysql;
            // Conflict targets are field names on the API surface; translate
            // them to physical column names before emitting SQL.
            const mapped_conflict: ?[]const []const u8 = if (conflict_columns) |cc| blk: {
                const buf = try self.allocator.alloc([]const u8, cc.len);
                for (cc, 0..) |c, i| buf[i] = columnName(info, c);
                break :blk buf;
            } else null;
            defer if (mapped_conflict) |m| self.allocator.free(m);
            const pk_col = pkColumn(info);
            const upsert_conflict_cols: []const []const u8 = mapped_conflict orelse &[_][]const u8{pk_col};
            const pk_is_integer = comptime @FieldType(Entity, info.pk_field) == i64;
            // On SQLite, `SaveOrUpdateOn(&.{"email"})` or custom `upsert_set_exprs`
            // must use `ON CONFLICT (...) DO UPDATE SET ...` rather than destructive
            // `INSERT OR REPLACE` (which DELETEs + re-INSERTs, changing rowid and
            // firing ON DELETE CASCADE).
            const sqlite_use_replace = is_sqlite and conflict_columns == null and self.upsert_set_exprs == null;
            const upsert_suffix: []const u8 = try buildUpsertSuffix(self.allocator, info, or_replace, is_postgres, sqlite_use_replace, is_mysql, columns.items, upsert_conflict_cols, pk_col, pk_is_integer, self.upsert_set_exprs, info.table_name);
            defer if (upsert_suffix.len > 0) self.allocator.free(upsert_suffix);

            const ignore_suffix: []const u8 = if (ignore_conflicts and is_postgres) " ON CONFLICT DO NOTHING" else "";

            // std.mem.zeroes(Entity) is not allowed when an entity carries a
            // std.json.Value field (std rejects zeroing Value); zeroInit
            // handles that (Value fields default to .null).
            var entity: Entity = @import("../sql/scan.zig").zeroInit(Entity);
            // The statement has run by the time the row is filled, and the
            // caller only receives `entity` on success (`return entity` at the
            // end) — so a failure in the field-copy loop below, or in the
            // junction inserts after it, would strand every string already
            // duped into the row, plus its JSON arena, with no owner left to
            // release them. On success this guard is disarmed by the return.
            errdefer @import("entity.zig").deinitEntity(infos, info, &entity, entity_alloc);
            var row_inserted = true;
            if (supports_returning) {
                // A textual (uuid) primary key has no source but the caller's
                // own value here too — RETURNING only hands back what the
                // statement wrote. Resolved *before* the statement runs — the
                // same decision as the MySQL branch below, so the two
                // dialects cannot drift — because the two servers disagree on
                // a key that was never set: PostgreSQL rejects the INSERT
                // (NOT NULL), while SQLite's rowid-table quirk ACCEPTS the
                // NULL into a TEXT PRIMARY KEY and RETURNING then hands back
                // NULL *after* the write. Answering `TypeMismatch` there would
                // name a type error for what is actually a missing key, with
                // the keyless row already on disk.
                if (comptime @FieldType(Entity, info.pk_field) != i64) {
                    if (textPrimaryKeyFrom(self.values.items, info.pk_field, pk_col) == null) return error.MissingPrimaryKey;
                }
                // The fallible constructor, not the `Insert`/`InsertOrReplace`
                // factories: those keep `Builder.init`'s swallowed
                // preallocation for their infallible signatures, while `Save`
                // can propagate it. The mode flags are the ones the factories
                // set.
                var builder = try sql.InsertBuilder.initCapacity(self.allocator, dialect, info.table_name);
                if (or_replace and sqlite_use_replace) {
                    builder.or_replace = true;
                } else if (ignore_conflicts and is_sqlite) {
                    builder.or_ignore = true;
                }
                defer builder.deinit();
                _ = try builder.columns(columns.items);
                _ = try builder.values(args.items);
                var q = builder.takeQuery() catch |err| return mapBuildError(err);
                defer q.deinit();

                // Build the full SQL: q.sql + ignore suffix + PG/SQLite UPSERT suffix + RETURNING.
                // MySQL never reaches this branch because it does not support RETURNING.
                const ret_suffix = try self.allocator.print(" RETURNING \"{s}\"", .{pk_col});
                defer self.allocator.free(ret_suffix);

                const full_sql_len = q.sql.len + ignore_suffix.len + upsert_suffix.len + ret_suffix.len;
                const full_sql = try self.allocator.alloc(u8, full_sql_len);
                defer self.allocator.free(full_sql);
                var pos: usize = 0;
                @memcpy(full_sql[pos..][0..q.sql.len], q.sql);
                pos += q.sql.len;
                @memcpy(full_sql[pos..][0..ignore_suffix.len], ignore_suffix);
                pos += ignore_suffix.len;
                @memcpy(full_sql[pos..][0..upsert_suffix.len], upsert_suffix);
                pos += upsert_suffix.len;
                @memcpy(full_sql[pos..][0..ret_suffix.len], ret_suffix);

                self.ensureDeadline();
                const start = nowUs();
                var rows = try self.driver.queryCtx(&self.execution_context, full_sql, q.args);
                defer rows.deinit();
                var returned_row = false;
                if (rows.next()) |row| {
                    returned_row = true;
                    if (comptime @FieldType(Entity, info.pk_field) == i64) {
                        @field(entity, info.pk_field) = @intCast(row.getInt(0) orelse return error.TypeMismatch);
                    } else {
                        // Textual primary key (uuid): RETURNING gives the value
                        // back. A NULL here means a supplied value came back
                        // NULL — a genuine anomaly; the pre-check above owns
                        // the "caller never set it" case.
                        @field(entity, info.pk_field) = try entity_alloc.dupe(u8, row.getText(0) orelse return error.TypeMismatch);
                    }
                } else {
                    // Always distinguish a real driver error (e.g. NOT NULL /
                    // FK violation, dropped connection) from a genuinely empty
                    // RETURNING set — even in ignore mode, only a conflict
                    // suppresses a row; a real error must still surface.
                    if (rows.nextError()) |e| return e;
                    // For ignore mode a missing RETURNING row means the row
                    // already existed and was ignored. Return the entity with
                    // ID left at zero; callers can query the existing row.
                    if (!ignore_conflicts) {
                        return error.NotFound;
                    }
                    row_inserted = false;
                }
                const duration_us: u64 = nowUs() - start;

                if (self.logger.onExec) |log| {
                    var log_args = try self.allocator.alloc(sql.Value, args.items.len);
                    defer self.allocator.free(log_args);
                    @memcpy(log_args, args.items);
                    for (self.values.items, 0..) |fv, i| {
                        inline for (info.fields) |f| {
                            if ((std.mem.eql(u8, f.name, fv.name) or std.mem.eql(u8, f.column_name, fv.name)) and f.sensitive) {
                                log_args[i] = .{ .string = "***" };
                            }
                        }
                    }
                    log(.{
                        .sql = full_sql,
                        .args = log_args,
                        .duration_us = duration_us,
                        // RETURNING answers at most one row per inserted row,
                        // so the count is decided here: outside ignore mode a
                        // missing row already returned earlier, and inside it
                        // a missing row means nothing was written.
                        .rows_affected = if (returned_row) 1 else 0,
                        .rows_affected_known = true,
                        .table_name = info.table_name,
                    });
                }
            } else {
                // MySQL path: normal INSERT plus ON DUPLICATE KEY UPDATE suffix,
                // or INSERT IGNORE for conflict-ignore mode.
                //
                // A textual (uuid) primary key has no `RETURNING` here, so the
                // caller's own value is the only source — and a caller that
                // never wrote one leaves the key unknown. Resolved *before* the
                // statement runs, because MySQL would otherwise write whatever
                // the schema defaults to (an empty string on a lenient
                // `sql_mode`, a server error on a strict one) and the entity
                // would come back carrying `""`, which names no row while
                // looking like a key that names one — the same shape as the
                // `last_insert_id orelse 0` this path's integer branch refuses
                // for a plain insert (ignore mode's id 0 is the nothing-written
                // convention below, not a key the branch made up).
                if (comptime @FieldType(Entity, info.pk_field) != i64) {
                    if (textPrimaryKeyFrom(self.values.items, info.pk_field, pk_col) == null) return error.MissingPrimaryKey;
                }
                var builder = try sql.InsertBuilder.initCapacity(self.allocator, dialect, info.table_name);
                if (ignore_conflicts) builder.or_ignore = true;
                defer builder.deinit();
                _ = try builder.columns(columns.items);
                _ = try builder.values(args.items);
                var q = builder.takeQuery() catch |err| return mapBuildError(err);
                defer q.deinit();

                const full_sql_len = q.sql.len + upsert_suffix.len;
                const full_sql = try self.allocator.alloc(u8, full_sql_len);
                defer self.allocator.free(full_sql);
                @memcpy(full_sql[0..q.sql.len], q.sql);
                @memcpy(full_sql[q.sql.len..], upsert_suffix);

                self.ensureDeadline();
                const start = nowUs();
                const res = try self.driver.execCtx(&self.execution_context, full_sql, q.args);
                const duration_us: u64 = nowUs() - start;
                if (comptime @FieldType(Entity, info.pk_field) == i64) {
                    // `last_insert_id` is `?i64` because a driver may have no
                    // id to give, and a `0` written here is indistinguishable
                    // from a real key — the entity would look like a row that
                    // exists, with the caller's own insert hidden behind it.
                    // (The in-tree MySQL driver answers `null` exactly when
                    // the C API reports no AUTO_INCREMENT value — its 0 — and
                    // an id otherwise; a wrapper or a custom driver need not.)
                    //
                    // ODKU (`SaveOrUpdate`) keeps an id on both branches: the
                    // insert reports the new row's, the update branch the
                    // updated row's — so `null` still means "no id at all",
                    // never "the row was already there".
                    //
                    // Ignore mode keeps the RETURNING path's convention (the
                    // missing-row branch above): nothing was written, so the
                    // entity comes back with the id left at zero instead of
                    // the error, and callers can query the existing row.
                    @field(entity, info.pk_field) = @intCast(blk: {
                        if (res.last_insert_id) |id| break :blk id;
                        if (ignore_conflicts) {
                            row_inserted = false;
                            break :blk 0;
                        }
                        if (intPrimaryKeyFrom(self.values.items, info.pk_field, pk_col)) |id| break :blk id;
                        return error.MissingLastInsertId;
                    });
                } else {
                    // Textual primary key (uuid) on MySQL: no RETURNING — keep
                    // the caller-provided id from the values unless `SaveIgnore`
                    // skipped an existing row (`rows_affected == 0`), in which
                    // case leave the pk at its zero value just like SQLite/PG.
                    if (ignore_conflicts and res.rows_affected_known and res.rows_affected == 0) {
                        row_inserted = false;
                    } else if (or_replace and mapped_conflict != null and (!res.rows_affected_known or res.rows_affected != 1)) {
                        // On MySQL, `ON DUPLICATE KEY UPDATE` keeps the existing
                        // row's textual PK (`id=id`) and reports `rows_affected`
                        // as 2 (updated) or 0 (matched unchanged) rather than 1
                        // (inserted). Look up the real DB primary key by the
                        // conflict columns so both the returned entity and any
                        // subsequent `AddEdge` junction inserts use the true key.
                        var sel = try sql.Select(self.allocator, dialect, &.{.{ .table = null, .name = pk_col }});
                        defer sel.deinit();
                        _ = sel.from(sql.Table(info.table_name));
                        var all_conflict_vals = true;
                        for (conflict_columns.?, mapped_conflict.?) |cf_name, cf_col| {
                            var val: ?sql.Value = null;
                            for (self.values.items) |fv| {
                                if (std.mem.eql(u8, fv.name, cf_name) or std.mem.eql(u8, columnName(info, fv.name), cf_col)) {
                                    val = fv.value;
                                }
                            }
                            if (val) |v| {
                                if (v == .null) {
                                    // NULL != NULL in SQL unique constraints, so
                                    // a nullable conflict column cannot uniquely
                                    // identify the conflicted row; fall back to
                                    // the caller-provided PK rather than matching
                                    // an unrelated row via `IS NULL`.
                                    all_conflict_vals = false;
                                    break;
                                }
                                _ = try sel.where(sql.EQ(cf_col, v));
                            } else {
                                all_conflict_vals = false;
                                break;
                            }
                        }
                        if (all_conflict_vals) {
                            var sq = sel.takeQuery() catch |err| return mapBuildError(err);
                            defer sq.deinit();
                            self.ensureDeadline();
                            var pk_rows = try self.driver.queryCtx(&self.execution_context, sq.sql, sq.args);
                            defer pk_rows.deinit();
                            if (pk_rows.next()) |pk_row| {
                                const existing_pk = pk_row.getText(0) orelse return error.TypeMismatch;
                                @field(entity, info.pk_field) = try entity_alloc.dupe(u8, existing_pk);
                            } else {
                                if (pk_rows.nextError()) |e| return e;
                                return error.NotFound;
                            }
                            if (pk_rows.nextError()) |e| return e;
                        } else {
                            @field(entity, info.pk_field) = try entity_alloc.dupe(u8, textPrimaryKeyFrom(self.values.items, info.pk_field, pk_col) orelse return error.MissingPrimaryKey);
                        }
                    } else {
                        @field(entity, info.pk_field) = try entity_alloc.dupe(u8, textPrimaryKeyFrom(self.values.items, info.pk_field, pk_col) orelse return error.MissingPrimaryKey);
                    }
                }

                if (self.logger.onExec) |log| {
                    var log_args = try self.allocator.alloc(sql.Value, args.items.len);
                    defer self.allocator.free(log_args);
                    @memcpy(log_args, args.items);
                    for (self.values.items, 0..) |fv, i| {
                        inline for (info.fields) |f| {
                            if ((std.mem.eql(u8, f.name, fv.name) or std.mem.eql(u8, f.column_name, fv.name)) and f.sensitive) {
                                log_args[i] = .{ .string = "***" };
                            }
                        }
                    }
                    log(.{
                        .sql = full_sql,
                        .args = log_args,
                        .duration_us = duration_us,
                        // Forward the driver's own count: a MySQL upsert that
                        // updated reports 2, an INSERT IGNORE that ignored
                        // reports 0 — a hardcoded 1 claimed a row either way.
                        .rows_affected = res.rows_affected,
                        .rows_affected_known = res.rows_affected_known,
                        .table_name = info.table_name,
                    });
                }
            }

            // Fill other fields from mutation values
            for (self.values.items) |fv| {
                if (std.mem.eql(u8, fv.name, info.pk_field) or std.mem.eql(u8, fv.name, pk_col)) continue;
                try setEntityField(&entity, fv.name, fv.value, entity_alloc);
            }

            // Insert M2M junction table rows (or edge schema rows)
            // Pre-compute junction table info at comptime
            const JunctionInfo = struct {
                edge_name: []const u8,
                junction_table: []const u8,
                source_col: []const u8,
                target_col: []const u8,
            };

            comptime var junction_infos: []const JunctionInfo = &.{};
            comptime {
                for (info.edges) |edge| {
                    if (edge.relation == .m2m) {
                        const target_info = edgeTargetInfo(infos, info, edge);
                        const source_table = info.table_name;
                        const target_table = target_info.table_name;

                        const junction_table = if (edge.through_name) |tn|
                            tn
                        else if (std.mem.lessThan(u8, source_table, target_table))
                            source_table ++ "_" ++ target_table
                        else
                            target_table ++ "_" ++ source_table;

                        const cols = if (edge.through != null or edge.through_name != null)
                            resolveThroughColumns(edge, info, target_info, infos)
                        else
                            .{ .source_col = source_table ++ "_id", .target_col = target_table ++ "_id" };

                        junction_infos = junction_infos ++ &[_]JunctionInfo{.{
                            .edge_name = edge.name,
                            .junction_table = junction_table,
                            .source_col = cols.source_col,
                            .target_col = cols.target_col,
                        }};
                    }
                }
            }

            // Now use the pre-computed info at runtime. When `SaveIgnore`
            // skipped an existing row (`!row_inserted`), do not insert bogus
            // junction rows pointing at id = 0.
            if (!ignore_conflicts or row_inserted) {
                for (self.edge_values.items) |ev| {
                    inline for (junction_infos) |ji| {
                        if (std.mem.eql(u8, ev.edge, ji.edge_name)) {
                            for (ev.ids) |target_id| {
                                // Use the dialect-aware Insert builder so the
                                // generated SQL has the correct placeholders
                                // ($1, $2 for PG; ?, ? for SQLite/MySQL) and
                                // identifier quoting (` for MySQL, " otherwise).
                                var ib = try sql.InsertBuilder.initCapacity(self.allocator, self.driver.dialect(), ji.junction_table);
                                defer ib.deinit();
                                _ = try ib.columns(&.{ ji.source_col, ji.target_col });
                                const source_pk_val: sql.Value = if (comptime @FieldType(Entity, info.pk_field) == i64)
                                    .{ .int = @field(entity, info.pk_field) }
                                else
                                    .{ .string = @field(entity, info.pk_field) };
                                _ = try ib.values(&.{
                                    source_pk_val,
                                    target_id,
                                });
                                var iq = ib.takeQuery() catch |err| return mapBuildError(err);
                                defer iq.deinit();
                                self.ensureDeadline();
                                _ = try self.driver.execCtx(&self.execution_context, iq.sql, iq.args);
                            }
                        }
                    }
                }
            }

            // After hooks on success: entity is fully populated.
            hook_ctx.entity = &entity;
            rthook.globalAfter(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .create) {
                    if (h.after) |f| f(&hook_ctx) catch |err| {
                        zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                    };
                }
            }

            return entity;
        }

        fn setEntityField(entity: *Entity, name: []const u8, value: sql.Value, allocator: std.mem.Allocator) !void {
            inline for (info.fields) |f| {
                if (std.mem.eql(u8, f.name, name) or std.mem.eql(u8, f.column_name, name)) {
                    if (value == .null) {
                        if (f.optional) {
                            @field(entity, f.name) = @as(?f.zig_type, null);
                        } else {
                            return error.TypeMismatch;
                        }
                        return;
                    }
                    @field(entity, f.name) = try valueToType(f.zig_type, f.field_type, value, allocator, entity);
                    return;
                }
            }
        }

        fn valueToType(comptime T: type, comptime ft: @import("../core/field.zig").FieldType, value: sql.Value, allocator: std.mem.Allocator, entity: *Entity) error{ OutOfMemory, TypeMismatch }!T {
            if (comptime ft == .json and T != []const u8 and T != []u8) {
                const json_text = switch (value) {
                    .string => |s| s,
                    else => return error.TypeMismatch,
                };
                if (comptime T == []const f32 or T == []f32) {
                    const parsed = std.json.parseFromSlice(T, allocator, json_text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.TypeMismatch,
                    };
                    defer parsed.deinit();
                    return try allocator.dupe(f32, parsed.value);
                }
                if (comptime @hasField(Entity, "json_arena")) {
                    const arena = if (entity.json_arena) |a| a else blk: {
                        const a = try allocator.create(std.heap.ArenaAllocator);
                        a.* = std.heap.ArenaAllocator.init(allocator);
                        errdefer allocator.destroy(a);
                        entity.json_arena = a;
                        break :blk a;
                    };
                    return std.json.parseFromSliceLeaky(T, arena.allocator(), json_text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                        error.OutOfMemory => error.OutOfMemory,
                        else => error.TypeMismatch,
                    };
                }
                return error.TypeMismatch;
            }
            return switch (@typeInfo(T)) {
                .int => switch (value) {
                    .int => |v| std.math.cast(T, v) orelse return error.TypeMismatch,
                    else => return error.TypeMismatch,
                },
                .bool => switch (value) {
                    .bool => |v| v,
                    else => return error.TypeMismatch,
                },
                .float => switch (value) {
                    .float => |v| @floatCast(v),
                    .int => |v| @floatFromInt(v),
                    else => return error.TypeMismatch,
                },
                else => {
                    if (T == []const u8 or T == []u8) {
                        // A `[]const u8` field is built from whichever of the
                        // two byte-shaped tags the write carried: `field.Bytes`
                        // produces `Value.bytes` (the column's binary format)
                        // and every other string-kind field `Value.string`.
                        // Both mean the same bytes *here* — the entity field is
                        // a `[]const u8` either way — so reading only
                        // `value.string` made `Save()` on a `field.Bytes` entity
                        // an illegal union access.
                        return try allocator.dupe(u8, switch (value) {
                            .string => |s| s,
                            .bytes => |b| b,
                            else => return error.TypeMismatch,
                        });
                    }
                    if (T == []const f32 or T == []f32) {
                        // `field.Vector`: the column carries pgvector's text
                        // form, and the returned entity owns the parsed slice
                        // (`deinitEntity` frees it, like any other slice field).
                        const text = switch (value) {
                            .string => |s| s,
                            else => return error.TypeMismatch,
                        };
                        return @import("../core/field.zig").parseVectorAlloc(allocator, text, null) catch |err| switch (err) {
                            error.OutOfMemory => error.OutOfMemory,
                            error.TypeMismatch => error.TypeMismatch,
                        };
                    }
                    // Non-JSON struct fallback: validate value is text before parsing.
                    const text = switch (value) {
                        .string => |s| s,
                        else => return error.TypeMismatch,
                    };
                    if (comptime @hasField(Entity, "json_arena")) {
                        const arena = if (entity.json_arena) |a| a else blk: {
                            const a = try allocator.create(std.heap.ArenaAllocator);
                            a.* = std.heap.ArenaAllocator.init(allocator);
                            errdefer allocator.destroy(a);
                            entity.json_arena = a;
                            break :blk a;
                        };
                        return std.json.parseFromSliceLeaky(T, arena.allocator(), text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                            error.OutOfMemory => error.OutOfMemory,
                            else => error.TypeMismatch,
                        };
                    }
                    return error.TypeMismatch;
                },
            };
        }
    };
}

pub fn validateSqlValue(comptime field: FieldInfo, value: sql.Value) !void {
    if (value == .null) return; // null is valid for optional fields
    // A declared `VarChar(n)` is the column's ceiling as well as its DDL
    // width (`VARCHAR(n)` on MySQL). Enforce it on the write path so an
    // over-long string is a named error here instead of a server-side
    // failure (strict mode) or a silent truncation (permissive mode).
    if (field.max_length) |max| {
        if (field.field_type == .string) {
            switch (value) {
                .string => |s| if (s.len > max) return error.ValidationFailed,
                else => {},
            }
        }
    }
    for (field.validators) |v| {
        switch (v) {
            .positive => {
                const int_val = switch (value) {
                    .int => |i| i,
                    else => return error.ValidationFailed,
                };
                if (int_val <= 0) return error.ValidationFailed;
            },
            .range => |r| {
                const int_val = switch (value) {
                    .int => |i| i,
                    else => return error.ValidationFailed,
                };
                if (int_val < r.min or int_val > r.max) return error.ValidationFailed;
            },
            .match => |pattern| {
                const str_val = switch (value) {
                    .string => |s| s,
                    else => return error.ValidationFailed,
                };
                if (std.mem.indexOf(u8, str_val, pattern) == null) return error.ValidationFailed;
            },
            .not_empty => {
                const str_val = switch (value) {
                    .string => |s| s,
                    else => return error.ValidationFailed,
                };
                if (str_val.len == 0) return error.ValidationFailed;
            },
            .length => |l| {
                const str_val = switch (value) {
                    .string => |s| s,
                    else => return error.ValidationFailed,
                };
                if (str_val.len < l.min or str_val.len > l.max) return error.ValidationFailed;
            },
            .email => {
                const str_val = switch (value) {
                    .string => |s| s,
                    else => return error.ValidationFailed,
                };
                if (!isEmail(str_val)) return error.ValidationFailed;
            },
            .phone => {
                const str_val = switch (value) {
                    .string => |s| s,
                    else => return error.ValidationFailed,
                };
                if (!isPhone(str_val)) return error.ValidationFailed;
            },
            .custom => |pattern| {
                const str_val = switch (value) {
                    .string => |s| s,
                    else => return error.ValidationFailed,
                };
                if (!wildcardMatch(pattern, str_val)) return error.ValidationFailed;
            },
        }
    }
}

/// Simple wildcard matcher: `*` matches any sequence, `?` matches one char.
fn wildcardMatch(pattern: []const u8, s: []const u8) bool {
    var p: usize = 0;
    var i: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (i < s.len) {
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == s[i])) {
            p += 1;
            i += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            p += 1;
            mark = i;
        } else if (star) |sp| {
            p = sp + 1;
            mark += 1;
            i = mark;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

fn isEmail(s: []const u8) bool {
    if (s.len < 3 or s.len > 254) return false;
    var has_at = false;
    var at_pos: usize = 0;
    for (s, 0..) |c, i| {
        if (c == ' ' or c == '\n' or c == '\r' or c == '\t') return false;
        if (c == '@') {
            if (has_at) return false;
            has_at = true;
            at_pos = i;
        }
    }
    if (!has_at or at_pos == 0 or at_pos == s.len - 1) return false;
    // Domain must contain a dot after the @.
    return std.mem.indexOfScalarPos(u8, s, at_pos + 1, '.') != null;
}

fn isPhone(s: []const u8) bool {
    if (s.len < 7 or s.len > 15) return false;
    var start: usize = 0;
    if (s[0] == '+') start = 1;
    if (start >= s.len) return false;
    for (s[start..]) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

/// Auto-fill `created_by` / `updated_by` (AuditMixin) from the privacy
/// context's user id, unless the caller set them explicitly. Only mutable
/// integer fields are auto-filled so string/UUID or `.Immutable()` fields
/// named `created_by`/`updated_by` are never coerced to `.int`.
pub fn fillAuditUser(
    comptime info: TypeInfo,
    privacy_ctx: ?privacy.PrivacyContext,
    values: *std.array_list.Managed(FieldValue),
    is_update: bool,
) void {
    const user = if (privacy_ctx) |ctx| ctx.user_id else null;
    if (user == null) return;
    const created_by_col: ?[]const u8 = comptime blk: {
        for (info.fields) |f| {
            if (std.mem.eql(u8, f.name, "created_by") and f.field_type == .int and !f.immutable) break :blk f.column_name;
        }
        break :blk null;
    };
    const updated_by_col: ?[]const u8 = comptime blk: {
        for (info.fields) |f| {
            if (std.mem.eql(u8, f.name, "updated_by") and f.field_type == .int and !f.immutable) break :blk f.column_name;
        }
        break :blk null;
    };
    if (created_by_col == null and updated_by_col == null) return;

    const set = struct {
        fn fieldSet(vals: []const FieldValue, name: []const u8, col: []const u8) bool {
            for (vals) |fv| {
                if (std.mem.eql(u8, fv.name, name) or std.mem.eql(u8, fv.name, col)) return true;
            }
            return false;
        }
    }.fieldSet;

    if (!is_update) {
        if (comptime created_by_col) |cb_col| {
            if (!set(values.items, "created_by", cb_col)) {
                values.append(.{ .name = "created_by", .value = .{ .int = user.? } }) catch |err| {
                    // Audit columns are best-effort; the write still proceeds, but an
                    // OOM dropping created_by silently would corrupt the audit trail.
                    zent_log.warn("fillAuditUser: created_by dropped ({s})", .{@errorName(err)});
                };
            }
        }
    }
    if (comptime updated_by_col) |ub_col| {
        if (!set(values.items, "updated_by", ub_col)) {
            values.append(.{ .name = "updated_by", .value = .{ .int = user.? } }) catch |err| {
                zent_log.warn("fillAuditUser: updated_by dropped ({s})", .{@errorName(err)});
            };
        }
    }
}

/// Dialect-aware upsert suffix shared by single-row `SaveOrUpdate` and the
/// bulk `SaveOrUpdate`. The single-row SQLite path deliberately returns ""
/// (it uses INSERT OR REPLACE instead); the bulk path passes
/// `is_sqlite=false` and falls into the ON CONFLICT branch — SQLite supports
/// ON CONFLICT for multi-row INSERTs. Returns "" when `or_replace` is false.
/// Custom SET expression for one column on the upsert DO UPDATE path.
/// Tokens in `expr`: `{t:col}` → qualified target-table column,
/// `{x:col}` → the proposed row's column (`EXCLUDED."col"` on
/// PG/SQLite, `VALUES(col)` on MySQL). Anything else is emitted
/// verbatim — never interpolate user input.
/// Example increment: `.{ .column = "receive_num", .expr = "{t:receive_num} + 1" }`.
pub const UpsertSetExpr = struct { column: []const u8, expr: []const u8 };

/// Expand `{t:col}` / `{x:col}` tokens in an upsert SET expression for the
/// target dialect. Column names must be bare identifiers (letters, digits,
/// underscore) — anything else is `error.ValidationFailed`. Matches both
/// logical field names and physical `StorageKey` column names.
fn findUpsertExpr(comptime info: TypeInfo, update_exprs: ?[]const UpsertSetExpr, phys_col: []const u8) ?[]const u8 {
    const exprs = update_exprs orelse return null;
    for (exprs) |e| {
        if (std.mem.eql(u8, columnName(info, e.column), phys_col)) return e.expr;
    }
    return null;
}

fn expandUpsertExpr(allocator: std.mem.Allocator, comptime info: TypeInfo, is_mysql: bool, table_name: []const u8, expr: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();
    var rest = expr;
    while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
        try out.appendSlice(rest[0..open]);
        const close = std.mem.indexOfScalarPos(u8, rest, open, '}') orelse return error.ValidationFailed;
        const tok = rest[open + 1 .. close];
        if (tok.len < 3 or tok[1] != ':') return error.ValidationFailed;
        const col = tok[2..];
        for (col) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_') return error.ValidationFailed;
        }
        const phys_col = columnName(info, col);
        switch (tok[0]) {
            't' => {
                if (is_mysql) {
                    try out.append('`');
                    try out.appendSlice(table_name);
                    try out.appendSlice("`.`");
                    try out.appendSlice(phys_col);
                    try out.append('`');
                } else {
                    try out.append('"');
                    try out.appendSlice(table_name);
                    try out.appendSlice("\".\"");
                    try out.appendSlice(phys_col);
                    try out.append('"');
                }
            },
            'x' => {
                if (is_mysql) {
                    try out.appendSlice("VALUES(`");
                    try out.appendSlice(phys_col);
                    try out.appendSlice("`)");
                } else {
                    try out.appendSlice("EXCLUDED.\"");
                    try out.appendSlice(phys_col);
                    try out.append('"');
                }
            },
            else => return error.ValidationFailed,
        }
        rest = rest[close + 1 ..];
    }
    try out.appendSlice(rest);
    return try out.toOwnedSlice();
}

fn buildUpsertSuffix(
    allocator: std.mem.Allocator,
    comptime info: TypeInfo,
    or_replace: bool,
    is_postgres: bool,
    sqlite_use_replace: bool,
    is_mysql: bool,
    columns: []const []const u8,
    conflict_columns: []const []const u8,
    pk_field: []const u8,
    pk_is_integer: bool,
    update_exprs: ?[]const UpsertSetExpr,
    table_name: []const u8,
) ![]const u8 {
    // Plain SQLite single-row `SaveOrUpdate()` uses `INSERT OR REPLACE` and
    // needs no suffix; `SaveOrUpdateOn(...)`, `SaveOrUpdateOnWith(...)`, and
    // bulk upserts pass `sqlite_use_replace = false` and emit `ON CONFLICT`.
    if (!or_replace or sqlite_use_replace) return "";
    if (is_mysql) {
        var buf = std.array_list.Managed(u8).init(allocator);
        errdefer buf.deinit();
        try buf.appendSlice(" ON DUPLICATE KEY UPDATE ");
        // Preserve the row id through LAST_INSERT_ID so callers receive the
        // existing auto-increment value on UPDATE as well as on INSERT. This is
        // only valid when the PK is an integer column: for a varchar/string PK
        // (e.g. xdaofood_setting.key) LAST_INSERT_ID(string) coerces the value
        // to an int and fails with "Truncated incorrect INTEGER value" (errno
        // 1292). In that case fall back to VALUES(`pk`) which carries the real
        // string unchanged.
        if (pk_is_integer) {
            try buf.print("`{s}`=LAST_INSERT_ID(`{s}`)", .{ pk_field, pk_field });
        } else {
            try buf.print("`{s}`=`{s}`", .{ pk_field, pk_field });
        }
        for (columns) |col| {
            if (std.mem.eql(u8, col, pk_field)) continue;
            try buf.appendSlice(", ");
            if (findUpsertExpr(info, update_exprs, col)) |expr| {
                const expanded = try expandUpsertExpr(allocator, info, true, table_name, expr);
                defer allocator.free(expanded);
                try buf.print("`{s}`={s}", .{ col, expanded });
            } else {
                try buf.print("`{s}`=VALUES(`{s}`)", .{ col, col });
            }
        }
        return try buf.toOwnedSlice();
    }
    // PostgreSQL AND SQLite (bulk path): ON CONFLICT ("cols") DO UPDATE SET …
    // (is_postgres is unused beyond this branch — keep for signature clarity).
    _ = is_postgres;
    var buf = std.array_list.Managed(u8).init(allocator);
    errdefer buf.deinit();
    try buf.appendSlice(" ON CONFLICT (");
    for (conflict_columns, 0..) |col, i| {
        if (i > 0) try buf.appendSlice(", ");
        try buf.print("\"{s}\"", .{col});
    }
    try buf.appendSlice(") DO UPDATE SET ");
    var first = true;
    for (columns) |col| {
        if (std.mem.eql(u8, col, pk_field)) continue;
        var is_conflict_col = false;
        for (conflict_columns) |cc| {
            if (std.mem.eql(u8, col, cc)) {
                is_conflict_col = true;
                break;
            }
        }
        if (is_conflict_col) continue;
        if (!first) try buf.appendSlice(", ");
        first = false;
        if (findUpsertExpr(info, update_exprs, col)) |expr| {
            const expanded = try expandUpsertExpr(allocator, info, false, table_name, expr);
            defer allocator.free(expanded);
            try buf.print("\"{s}\"={s}", .{ col, expanded });
        } else {
            try buf.print("\"{s}\"=EXCLUDED.\"{s}\"", .{ col, col });
        }
    }
    // When every inserted column is either the PK or part of the conflict
    // target (e.g. a unique-key-only table or junction table), emit a no-op
    // self-update instead of invalid empty `DO UPDATE SET `, so `RETURNING`
    // still returns the existing row's primary key.
    if (first) {
        const fallback_col = if (conflict_columns.len > 0) conflict_columns[0] else pk_field;
        try buf.print("\"{s}\"=EXCLUDED.\"{s}\"", .{ fallback_col, fallback_col });
    }
    return try buf.toOwnedSlice();
}

/// Maximum number of bound parameters one statement may carry. SQLite's
/// SQLITE_MAX_VARIABLE_NUMBER is 999 on builds older than 3.32, which is the
/// binding constraint here; PostgreSQL and MySQL cap placeholders at 65535.
/// Callers chunk rows so a large batch degrades into several statements
/// instead of failing on the driver's limit.
fn maxBindParams(dialect: Dialect) usize {
    return switch (dialect.kind()) {
        // `Dialect.sqlite`'s name is "sqlite3"; the arm used to ask for
        // "sqlite", which matched nothing and left SQLite sized for the 65535
        // cap. `.unknown` takes the conservative cap too: a name this library
        // does not know gets the value that cannot produce a statement a server
        // refuses, at the cost of a smaller batch.
        .sqlite, .unknown => 999,
        .postgres, .mysql => 65535,
    };
}

/// Generate a Bulk Insert builder for an entity.
/// Supports INSERT ... VALUES (...), (...) RETURNING "id" for backends
/// that support RETURNING (SQLite 3.35+, PostgreSQL, MySQL 8.0.19+).
pub fn BulkInsertBuilder(comptime infos: []const TypeInfo, comptime info: TypeInfo, comptime Entity: type) type {
    _ = infos;
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        driver: sql_driver.Driver,
        rows: std.array_list.Managed(std.array_list.Managed(FieldValue)),
        /// See `CreateBuilder.owned_strings`.
        owned_strings: std.array_list.Managed([]const u8),
        hooks: []const Hook,
        privacy_ctx: ?privacy.PrivacyContext = null,
        timeout_ms: ?u32 = null,
        execution_context: sql_driver.ExecutionContext = .{},
        upsert_conflict_columns: ?[]const []const u8 = null,
        interceptors: ?*intercept.InterceptorChain = null,
        logger: Logger = .{},
        /// Explicit per-statement row budget; 0 derives it from the dialect's
        /// bound-parameter limit. Set it to bound statement size (e.g. for
        /// MySQL max_allowed_packet) or to exercise chunk boundaries.
        chunk_rows_override: usize = 0,

        pub fn init(allocator: std.mem.Allocator, driver: sql_driver.Driver, hooks: []const Hook, privacy_ctx: ?privacy.PrivacyContext) !Self {
            var self = Self{
                .allocator = allocator,
                .driver = driver,
                .hooks = hooks,
                .privacy_ctx = privacy_ctx,
                .rows = std.array_list.Managed(std.array_list.Managed(FieldValue)).init(allocator),
                .owned_strings = std.array_list.Managed([]const u8).init(allocator),
            };
            try self.rows.append(std.array_list.Managed(FieldValue).init(allocator));
            return self;
        }

        pub fn deinit(self: *Self) void {
            for (self.owned_strings.items) |s| self.allocator.free(s);
            self.owned_strings.deinit();
            for (self.rows.items) |*row| row.deinit();
            self.rows.deinit();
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

        /// Override the derived per-statement row budget (0 = derive from the
        /// dialect's bound-parameter limit). Rows are inserted in chunks of at
        /// most this many rows; every chunk reports its own ids, so the caller
        /// still receives one id per row.
        pub fn chunkRows(self: *Self, rows: usize) *Self {
            self.chunk_rows_override = rows;
            return self;
        }

        fn ensureDeadline(self: *Self) void {
            if (self.timeout_ms) |ms| {
                self.execution_context.deadline_ns = sql_driver.monotonicNs() + @as(i64, ms) * std.time.ns_per_ms;
            }
        }

        /// Start a new row in the bulk insert batch.
        pub fn Next(self: *Self) !*Self {
            try self.rows.append(std.array_list.Managed(FieldValue).init(self.allocator));
            return self;
        }

        pub fn setValue(self: *Self, name: []const u8, value: sql.Value) !*Self {
            var row = &self.rows.items[self.rows.items.len - 1];
            try row.append(.{ .name = name, .value = value });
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
            // The field's **logical** type, which is what picks the `sql.Value`
            // tag a `[]const u8` travels under (`field_value.toSqlValue`) — the
            // Zig type cannot tell a `Bytes` column from a `String` one.
            comptime var logical_type: @TypeOf(info.fields[0].field_type) = undefined;
            // A `field.Vector` value is `[]const f32` and reaches the driver as
            // its text form, so it is encoded (and dimension-checked) here:
            // `toSqlValue` has no allocator and no schema to check against.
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
                    // The owned-string list is what releases this on the way out, so
                    // the guard only covers the append: disarmed by the block once
                    // ownership has moved (a bare `errdefer` around both statements
                    // would free the string the list is holding).
                    {
                        errdefer self.allocator.free(json_str);
                        try self.owned_strings.append(json_str);
                    }
                    return try self.setValue(field_name, .{ .string = json_str });
                }
                return try self.setValue(field_name, .null);
            }

            if (comptime logical_type == .vector) {
                const text = try field_value.vectorTextAlloc(self.allocator, value, vector_dims orelse 0);
                if (text) |t| {
                    {
                        errdefer self.allocator.free(t);
                        try self.owned_strings.append(t);
                    }
                    return try self.setValue(field_name, .{ .string = t });
                }
                return try self.setValue(field_name, .null);
            }

            return try self.setValue(field_name, field_value.toSqlValue(logical_type, value));
        }

        /// Set several fields on the current batch row from a struct value.
        ///
        /// Accepts an anonymous struct literal or a named struct whose field
        /// names are entity field names. The builder starts with one row; call
        /// `Next()` between rows, exactly as for `setFieldValue`; each field
        /// delegates to `setFieldValue`, so compile-time checks and string
        /// ownership match.
        pub fn setFields(self: *Self, fields: anytype) !void {
            try builder_util.setFields(self, fields);
        }

        const SaveError = sql_driver.Error || HookError || error{ PrivacyDenied, TypeMismatch, ColumnCountMismatch, ValidationFailed, InterceptFailed, MissingLastInsertId, InconsistentRowFields };

        fn runInterceptors(self: *Self) error{InterceptFailed}!void {
            const chain = self.interceptors orelse return;
            var view = intercept.QueryView{
                .op = .create,
                .table_name = info.table_name,
                .sink = self,
                .add_eq_fn = addEqField,
            };
            chain.run(&view) catch return error.InterceptFailed;
        }

        /// Fill omitted columns on every row already in the batch.
        fn addEqField(sink: *anyopaque, field_name: []const u8, value: sql.Value) anyerror!void {
            const self: *Self = @ptrCast(@alignCast(sink));
            var found = false;
            inline for (info.fields) |f| {
                if (std.mem.eql(u8, f.name, field_name) or std.mem.eql(u8, f.column_name, field_name)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                field_suggest.warnUnknownField(info, field_name, "interceptor whereEq");
                return error.UnknownField;
            }
            const target_col = columnName(info, field_name);
            for (self.rows.items) |*row| {
                var already = false;
                for (row.items) |fv| {
                    if (std.mem.eql(u8, fv.name, field_name) or std.mem.eql(u8, columnName(info, fv.name), target_col)) {
                        already = true;
                        break;
                    }
                }
                if (!already) try row.append(.{ .name = field_name, .value = value });
            }
        }

        /// Insert every row of the batch and return one id per row, in the order
        /// the rows were added.
        ///
        /// A batch is **one** multi-row statement (per chunk), so it carries one
        /// column list — the first row's — and every row must name the same
        /// fields in the same order. A row that does not is rejected with
        /// `error.InconsistentRowFields` *before* any statement runs: the values
        /// of such a row are flattened in its own order, so a row missing a
        /// field would leave allocator-fill bytes bound as its value and an extra
        /// field would run past the flattened buffer — that buffer is sized from
        /// the column list, not from the rows, so neither mismatch is caught
        /// further down. The batch is not written and the row index is reported
        /// in a `warn`.
        pub fn Save(self: *Self) SaveError!std.array_list.Managed(i64) {
            return self.saveInternal(false, null);
        }

        /// Bulk upsert: INSERT … ON CONFLICT ("id") DO UPDATE SET … for
        /// SQLite/PostgreSQL (single-row SaveOrUpdate uses INSERT OR REPLACE
        /// on SQLite; the bulk path prefers ON CONFLICT so unspecified
        /// columns are preserved), ON DUPLICATE KEY UPDATE for MySQL. Returns
        /// one id per row — `RETURNING` where the dialect has it, and one
        /// statement per row on MySQL, whose `last_insert_id` is the id of the
        /// row it just wrote (the emitted `id=LAST_INSERT_ID(id)` is what makes
        /// an updated row answer its existing id). A driver that reports none
        /// makes the call `error.MissingLastInsertId` rather than a fabricated
        /// run of ids. Rows that disagree on their fields are rejected with
        /// `error.InconsistentRowFields`, as in `Save`.
        pub fn SaveOrUpdate(self: *Self) SaveError!std.array_list.Managed(i64) {
            return self.saveInternal(true, null);
        }

        /// Bulk upsert using the given columns as the conflict target instead
        /// of the primary key. Requires a matching UNIQUE index.
        pub fn SaveOrUpdateOn(self: *Self, conflict_columns: []const []const u8) SaveError!std.array_list.Managed(i64) {
            self.upsert_conflict_columns = conflict_columns;
            return self.saveInternal(true, conflict_columns);
        }

        /// Insert every row of the batch without returning generated IDs.
        /// Works for any primary key type (including UUID/String PKs where
        /// `Save()` is unavailable because it returns `Managed(i64)`).
        /// Returns the number of rows inserted.
        pub fn SaveExec(self: *Self) SaveError!usize {
            if (info.policy) |p| {
                var ctx = self.privacy_ctx orelse return error.PrivacyDenied;
                ctx.op = .create;
                const result = p.eval(ctx);
                if (result.decision == .deny) return error.PrivacyDenied;
            }

            while (self.rows.items.len > 0 and self.rows.items[self.rows.items.len - 1].items.len == 0) {
                var last = self.rows.pop().?;
                last.deinit();
            }

            if (self.rows.items.len == 0) return 0;

            for (self.rows.items) |*row| {
                fillAuditUser(info, self.privacy_ctx, row, false);
            }
            try self.runInterceptors();
            var hook_ctx = HookContext{
                .op = .create,
                .table_name = info.table_name,
                .privacy = blk: {
                    var pc = self.privacy_ctx orelse privacy.PrivacyContext{};
                    pc.op = .create;
                    break :blk pc;
                },
            };
            try rthook.globalBefore(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .create) {
                    if (h.before) |f| try f(&hook_ctx);
                }
            }
            errdefer {
                rthook.globalAfter(&hook_ctx);
                for (self.hooks) |h| {
                    if (h.op == .create) {
                        if (h.after) |f| f(&hook_ctx) catch |err| {
                            zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                        };
                    }
                }
            }

            const first_row = self.rows.items[0];
            for (self.rows.items[1..], 1..) |row, row_index| {
                if (row.items.len != first_row.items.len) {
                    zent_log.warn("bulk insert into '{s}': row {d} sets {d} field(s) where row 0 sets {d} — the batch was not executed", .{ info.table_name, row_index, row.items.len, first_row.items.len });
                    return error.InconsistentRowFields;
                }
                for (row.items, first_row.items, 0..) |fv, first_fv, field_index| {
                    if (!std.mem.eql(u8, fv.name, first_fv.name)) {
                        zent_log.warn("bulk insert into '{s}': row {d} sets '{s}' at position {d} where row 0 sets '{s}' — the batch was not executed", .{ info.table_name, row_index, fv.name, field_index, first_fv.name });
                        return error.InconsistentRowFields;
                    }
                }
            }

            for (self.rows.items) |row| {
                for (row.items) |fv| {
                    inline for (info.fields) |f| {
                        if (std.mem.eql(u8, f.name, fv.name) or std.mem.eql(u8, f.column_name, fv.name)) {
                            try validateSqlValue(f, fv.value);
                        }
                    }
                }
            }

            const cols_per_row = first_row.items.len;
            var columns = std.array_list.Managed([]const u8).init(self.allocator);
            defer columns.deinit();
            for (first_row.items) |fv| {
                try columns.append(columnName(info, fv.name));
            }

            const dialect = self.driver.dialect();
            const chunk_rows = if (self.chunk_rows_override > 0)
                self.chunk_rows_override
            else
                @max(@as(usize, 1), maxBindParams(dialect) / cols_per_row);

            var total_affected: usize = 0;
            var start_row: usize = 0;
            while (start_row < self.rows.items.len) {
                const end_row = @min(start_row + chunk_rows, self.rows.items.len);
                const rows_in_chunk = end_row - start_row;

                const chunk_values = try self.allocator.alloc(sql.Value, cols_per_row * rows_in_chunk);
                defer self.allocator.free(chunk_values);
                {
                    var vi: usize = 0;
                    for (self.rows.items[start_row..end_row]) |row| {
                        for (row.items) |fv| {
                            chunk_values[vi] = fv.value;
                            vi += 1;
                        }
                    }
                }

                const query = sql.MultiInsert(self.allocator, dialect, info.table_name, columns.items, rows_in_chunk, chunk_values) catch |err| return mapBuildError(err);
                defer query.deinit();

                self.ensureDeadline();
                const start = nowUs();
                const res = try self.driver.execCtx(&self.execution_context, query.sql, query.args);
                total_affected += if (res.rows_affected_known) res.rows_affected else rows_in_chunk;

                try self.logBulkExec(
                    first_row.items,
                    cols_per_row,
                    rows_in_chunk,
                    query.sql,
                    query.args,
                    nowUs() - start,
                    res.rows_affected,
                    res.rows_affected_known,
                );

                start_row = end_row;
            }

            rthook.globalAfter(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .create) {
                    if (h.after) |f| f(&hook_ctx) catch |err| {
                        zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                    };
                }
            }

            return total_affected;
        }

        fn logBulkExec(
            self: *Self,
            first_row_items: []const FieldValue,
            cols_per_row: usize,
            rows_in_chunk: usize,
            sql_text: []const u8,
            query_args: []const sql.Value,
            duration_us: u64,
            rows_affected: usize,
            rows_affected_known: bool,
        ) error{OutOfMemory}!void {
            const log = self.logger.onExec orelse return;
            const has_sensitive = comptime blk: {
                for (info.fields) |f| {
                    if (f.sensitive) break :blk true;
                }
                break :blk false;
            };
            if (has_sensitive) {
                const log_args = try self.allocator.alloc(sql.Value, query_args.len);
                defer self.allocator.free(log_args);
                @memcpy(log_args, query_args);
                for (first_row_items, 0..) |fv, ci| {
                    inline for (info.fields) |f| {
                        if ((std.mem.eql(u8, f.name, fv.name) or std.mem.eql(u8, f.column_name, fv.name)) and f.sensitive) {
                            var ri: usize = 0;
                            while (ri < rows_in_chunk) : (ri += 1) {
                                const idx = ri * cols_per_row + ci;
                                if (idx < log_args.len) log_args[idx] = .{ .string = "***" };
                            }
                        }
                    }
                }
                log(.{
                    .sql = sql_text,
                    .args = log_args,
                    .duration_us = duration_us,
                    .rows_affected = rows_affected,
                    .rows_affected_known = rows_affected_known,
                    .table_name = info.table_name,
                });
            } else {
                log(.{
                    .sql = sql_text,
                    .args = query_args,
                    .duration_us = duration_us,
                    .rows_affected = rows_affected,
                    .rows_affected_known = rows_affected_known,
                    .table_name = info.table_name,
                });
            }
        }

        fn saveInternal(self: *Self, comptime or_replace: bool, conflict_columns: ?[]const []const u8) SaveError!std.array_list.Managed(i64) {
            if (comptime @FieldType(Entity, info.pk_field) != i64) {
                @compileError("BulkInsert.Save requires an i64 primary key; use SaveExec for non-integer primary keys");
            }
            if (conflict_columns) |cc| if (cc.len == 0) return error.ValidationFailed;
            if (info.policy) |p| {
                var ctx = self.privacy_ctx orelse return error.PrivacyDenied;
                ctx.op = .create;
                const result = p.eval(ctx);
                if (result.decision == .deny) return error.PrivacyDenied;
            }

            // Strip trailing empty rows (e.g. from a trailing Next() in a loop)
            // BEFORE running interceptors and hooks: otherwise an interceptor
            // filling `tenant_id` populates the empty row, turning a valid
            // batch into `InconsistentRowFields` or making an empty batch try
            // to insert a tenant-only row.
            while (self.rows.items.len > 0 and self.rows.items[self.rows.items.len - 1].items.len == 0) {
                var last = self.rows.pop().?;
                last.deinit();
            }

            if (self.rows.items.len == 0) {
                return std.array_list.Managed(i64).init(self.allocator);
            }

            for (self.rows.items) |*row| {
                fillAuditUser(info, self.privacy_ctx, row, false);
            }
            try self.runInterceptors();
            var hook_ctx = HookContext{
                .op = .create,
                .table_name = info.table_name,
                .privacy = blk: {
                    var pc = self.privacy_ctx orelse privacy.PrivacyContext{};
                    pc.op = .create;
                    break :blk pc;
                },
            };
            try rthook.globalBefore(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .create) {
                    if (h.before) |f| try f(&hook_ctx);
                }
            }
            errdefer {
                rthook.globalAfter(&hook_ctx);
                for (self.hooks) |h| {
                    if (h.op == .create) {
                        if (h.after) |f| f(&hook_ctx) catch |err| {
                            zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                        };
                    }
                }
            }

            // Every row must name the same fields in the same positions as the
            // first one, checked before any statement runs.
            //
            // The batch is emitted as one statement with one column list — the
            // first row's — while each row's values are flattened in *that row's*
            // own order, so a row that disagrees does not fail anywhere: its
            // values are bound to the wrong columns, a row missing a field
            // leaves the tail of its flattened values at allocator-fill bytes
            // (`0xaa` under `std.testing.allocator`), and an extra field runs
            // past the flattened buffer, which is sized from the column list
            // rather than from the rows. A batch that would be written wrong is
            // not written at all.
            //
            // Compared **by position, not as a set**: rows holding the same
            // fields in a different order bind just as wrongly, so a set
            // comparison would let the very bug this rejects through. The
            // container does not reorder a caller's row to guess which reading
            // was meant — `error.NoFieldsToUpdate` (a `SET`-less UPDATE) and
            // `error.NoPredicate` are the other two errors that name the
            // caller's mistake instead of resolving it silently.
            const first_row = self.rows.items[0];
            for (self.rows.items[1..], 1..) |row, row_index| {
                if (row.items.len != first_row.items.len) {
                    zent_log.warn("bulk insert into '{s}': row {d} sets {d} field(s) where row 0 sets {d} — the batch was not executed", .{ info.table_name, row_index, row.items.len, first_row.items.len });
                    return error.InconsistentRowFields;
                }
                for (row.items, first_row.items, 0..) |fv, first_fv, field_index| {
                    if (!std.mem.eql(u8, fv.name, first_fv.name)) {
                        zent_log.warn("bulk insert into '{s}': row {d} sets '{s}' at position {d} where row 0 sets '{s}' — the batch was not executed", .{ info.table_name, row_index, fv.name, field_index, first_fv.name });
                        return error.InconsistentRowFields;
                    }
                }
            }

            // Validate all rows
            for (self.rows.items) |row| {
                for (row.items) |fv| {
                    inline for (info.fields) |f| {
                        if (std.mem.eql(u8, f.name, fv.name) or std.mem.eql(u8, f.column_name, fv.name)) {
                            try validateSqlValue(f, fv.value);
                        }
                    }
                }
            }

            var columns = std.array_list.Managed([]const u8).init(self.allocator);
            defer columns.deinit();
            for (first_row.items) |fv| {
                try columns.append(columnName(info, fv.name));
            }

            const cols_per_row = columns.items.len;

            // Build multi-row INSERT SQL.
            const dialect = self.driver.dialect();
            const dialect_kind = dialect.kind();
            const supports_returning = dialect_kind != .mysql;
            const is_postgres = dialect_kind == .postgres;
            const is_mysql = dialect_kind == .mysql;
            const mapped_conflict: ?[]const []const u8 = if (conflict_columns) |cc| blk: {
                const buf = try self.allocator.alloc([]const u8, cc.len);
                for (cc, 0..) |c, ci| buf[ci] = columnName(info, c);
                break :blk buf;
            } else null;
            defer if (mapped_conflict) |m| self.allocator.free(m);
            const pk_col = pkColumn(info);
            const upsert_conflict_cols: []const []const u8 = mapped_conflict orelse &[_][]const u8{pk_col};
            const pk_is_integer = comptime @FieldType(Entity, info.pk_field) == i64;
            const upsert_suffix: []const u8 = try buildUpsertSuffix(self.allocator, info, or_replace, is_postgres, false, is_mysql, columns.items, upsert_conflict_cols, pk_col, pk_is_integer, null, info.table_name);
            defer if (upsert_suffix.len > 0) self.allocator.free(upsert_suffix);

            var ids = std.array_list.Managed(i64).init(self.allocator);
            errdefer ids.deinit();

            // A single INSERT cannot carry more bound parameters than the
            // driver allows (SQLite's SQLITE_MAX_VARIABLE_NUMBER is 999 on
            // older builds), so the rows are inserted in chunks that stay
            // inside the budget instead of failing outright on a large batch.
            const chunk_rows = if (self.chunk_rows_override > 0)
                self.chunk_rows_override
            else
                @max(@as(usize, 1), maxBindParams(dialect) / cols_per_row);

            var start_row: usize = 0;
            while (start_row < self.rows.items.len) {
                const end_row = @min(start_row + chunk_rows, self.rows.items.len);
                const rows_in_chunk = end_row - start_row;

                const chunk_values = try self.allocator.alloc(sql.Value, cols_per_row * rows_in_chunk);
                defer self.allocator.free(chunk_values);
                {
                    var vi: usize = 0;
                    for (self.rows.items[start_row..end_row]) |row| {
                        for (row.items) |fv| {
                            chunk_values[vi] = fv.value;
                            vi += 1;
                        }
                    }
                }

                if (supports_returning) {
                    const query = sql.MultiInsert(self.allocator, dialect, info.table_name, columns.items, rows_in_chunk, chunk_values) catch |err| return mapBuildError(err);
                    defer query.deinit();

                    // SQLite / PostgreSQL: append RETURNING clause and query.
                    const ret_suffix = try self.allocator.print(" RETURNING \"{s}\"", .{pk_col});
                    defer self.allocator.free(ret_suffix);
                    const full_sql = try self.allocator.alloc(u8, query.sql.len + upsert_suffix.len + ret_suffix.len);
                    defer self.allocator.free(full_sql);
                    var pos: usize = 0;
                    @memcpy(full_sql[pos..][0..query.sql.len], query.sql);
                    pos += query.sql.len;
                    @memcpy(full_sql[pos..][0..upsert_suffix.len], upsert_suffix);
                    pos += upsert_suffix.len;
                    @memcpy(full_sql[pos..][0..ret_suffix.len], ret_suffix);

                    self.ensureDeadline();
                    const start = nowUs();
                    var rows = try self.driver.queryCtx(&self.execution_context, full_sql, query.args);
                    defer rows.deinit();
                    var chunk_ids: usize = 0;
                    while (rows.next()) |row| {
                        const id = row.getInt(0) orelse return error.TypeMismatch;
                        try ids.append(id);
                        chunk_ids += 1;
                    }
                    if (rows.nextError()) |e| return e;
                    try self.logBulkExec(
                        first_row.items,
                        cols_per_row,
                        rows_in_chunk,
                        full_sql,
                        query.args,
                        nowUs() - start,
                        chunk_ids,
                        true,
                    );
                } else {
                    // MySQL has no RETURNING, and one statement cannot answer a
                    // per-row id either: `LAST_INSERT_ID()` answers the
                    // statement's *first generated* value, while the ODKU arm
                    // that the suffix emits (`id=LAST_INSERT_ID(id)`) answers the
                    // existing id for a row it updated. Deriving `base + i` from
                    // one statement invents ids as soon as a chunk collides —
                    // measured on MySQL 9.3, a 3-row ODKU whose first row
                    // collided reported `base = 2` for true ids [1, 2, 3], so
                    // every fabricated id was wrong and the last (4) named no
                    // row at all. Send the chunk one statement at a time and
                    // keep the id the driver reports for each row: the batch then
                    // answers exactly what the single-row path answers,
                    // including the error for a driver that reports no id —
                    // which `0` cannot express.
                    for (0..rows_in_chunk) |ri| {
                        const row_values = chunk_values[ri * cols_per_row ..][0..cols_per_row];
                        const query = sql.MultiInsert(self.allocator, dialect, info.table_name, columns.items, 1, row_values) catch |err| return mapBuildError(err);
                        defer query.deinit();

                        const full_sql = try self.allocator.alloc(u8, query.sql.len + upsert_suffix.len);
                        defer self.allocator.free(full_sql);
                        @memcpy(full_sql[0..query.sql.len], query.sql);
                        @memcpy(full_sql[query.sql.len..], upsert_suffix);

                        self.ensureDeadline();
                        const start = nowUs();
                        const res = try self.driver.execCtx(&self.execution_context, full_sql, query.args);
                        try self.logBulkExec(
                            first_row.items,
                            cols_per_row,
                            1,
                            full_sql,
                            query.args,
                            nowUs() - start,
                            res.rows_affected,
                            res.rows_affected_known,
                        );
                        const row_id = res.last_insert_id orelse
                            intPrimaryKeyFrom(self.rows.items[start_row + ri].items, info.pk_field, pk_col) orelse
                            return error.MissingLastInsertId;
                        try ids.append(row_id);
                    }
                }

                start_row = end_row;
            }

            // After hooks on success.
            rthook.globalAfter(&hook_ctx);
            for (self.hooks) |h| {
                if (h.op == .create) {
                    if (h.after) |f| f(&hook_ctx) catch |err| {
                        zent_log.warn("after-hook failed on table '{s}' ({s}): {s}", .{ hook_ctx.table_name, @tagName(hook_ctx.op), @errorName(err) });
                    };
                }
            }

            return ids;
        }
    };
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "Create builder basic" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, UserEntity);

    var b = Builder.init(std.testing.allocator, undefined, &.{}, null);
    defer b.deinit();

    // Test the internal setValue method
    _ = try b.setValue("name", .{ .string = "alice" });
    try std.testing.expectEqual(@as(usize, 1), b.values.items.len);
}

test "BulkInsert builder basic" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const BulkBuilder = BulkInsertBuilder(infos, info, UserEntity);

    var b = try BulkBuilder.init(std.testing.allocator, undefined, &.{}, null);
    defer b.deinit();

    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("age", 30);
    _ = try b.Next();
    _ = try b.setFieldValue("name", "bob");
    _ = try b.setFieldValue("age", 25);

    try std.testing.expectEqual(@as(usize, 2), b.rows.items.len);
    try std.testing.expectEqualStrings("alice", b.rows.items[0].items[0].value.string);
    try std.testing.expectEqual(@as(i64, 25), b.rows.items[1].items[1].value.int);
}

test "setFieldValue: a Bytes column gets the byte tag and a Vector column its text form" {
    // The two shapes whose `sql.Value` tag is decided by the *field* rather than
    // by `@TypeOf(value)`. Pinned at the builder, because that is where the
    // field's logical type is in hand and where a regression would be invisible
    // until the server rejected (or silently mangled) the value.
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const Doc = schema("ZtDoc", .{
        .fields = &.{
            field.String("name"),
            field.Bytes("payload"),
            field.Vector("embedding", 3),
            field.Vector("maybe", 2).Optional(),
        },
    });

    const info = comptime fromSchema(Doc);
    const infos = &[_]TypeInfo{info};
    const DocEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, DocEntity);

    var b = Builder.init(std.testing.allocator, undefined, &.{}, null);
    defer b.deinit();

    // A text column keeps the text tag...
    _ = try b.setFieldValue("name", "n");
    try std.testing.expect(b.values.items[0].value == .string);

    // ...and a byte column does not, for the same Zig type. This is the write
    // half of the BYTEA defect: `.string` here would hand PostgreSQL's
    // `byteain` the value, which NUL-truncates it.
    const payload = [_]u8{ 0x00, 0xDE, 0xAD, 0xFF, 0x5C };
    _ = try b.setFieldValue("payload", &payload);
    try std.testing.expect(b.values.items[1].value == .bytes);
    try std.testing.expectEqualSlices(u8, &payload, b.values.items[1].value.bytes);

    // A vector is encoded to pgvector's text form, not passed as a slice — the
    // encoder's buffer is owned by the builder and freed by `deinit`.
    _ = try b.setFieldValue("embedding", &[_]f32{ 1, 2.5, -3 });
    try std.testing.expectEqualStrings("[1,2.5,-3]", b.values.items[2].value.string);

    // The dimension is checked here, so a wrong count never reaches the server:
    // PostgreSQL would answer `expected 3 dimensions, not 2`.
    try std.testing.expectError(error.ValidationFailed, b.setFieldValue("embedding", &[_]f32{ 1, 2 }));
    try std.testing.expectError(error.ValidationFailed, b.setFieldValue("embedding", &[_]f32{ 1, 2, 3, 4 }));
    // Nothing was appended for the rejected calls.
    try std.testing.expectEqual(@as(usize, 3), b.values.items.len);

    // A NULL vector is a NULL column — not an empty `[]`, which is a different
    // value entirely.
    _ = try b.setFieldValue("maybe", null);
    try std.testing.expect(b.values.items[3].value == .null);
    _ = try b.setFieldValue("maybe", @as(?[]const f32, &.{ 1, 2 }));
    try std.testing.expectEqualStrings("[1,2]", b.values.items[4].value.string);
    try std.testing.expectError(error.ValidationFailed, b.setFieldValue("maybe", @as(?[]const f32, &.{1})));
}

test "validateSqlValue positive" {
    const field_mod = @import("../core/field.zig");
    const f = field_mod.Int("age").Positive();
    const info = FieldInfo{
        .name = f.name,
        .column_name = f.storage_key orelse f.name,
        .field_type = f.field_type,
        .zig_type = i64,
        .sql_type = "INTEGER",
        .optional = false,
        .nillable = false,
        .unique = false,
        .immutable = false,
        .default = .none,
        .validators = f.validators,
        .enum_values = f.enum_values,
        .is_id = false,
    };

    try validateSqlValue(info, .{ .int = 5 });
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info, .{ .int = 0 }));
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info, .{ .int = -1 }));
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info, .{ .string = "x" }));
}

test "validateSqlValue range" {
    const field_mod = @import("../core/field.zig");
    const f = field_mod.Int("age").Range(0, 120);
    const info = FieldInfo{
        .name = f.name,
        .column_name = f.storage_key orelse f.name,
        .field_type = f.field_type,
        .zig_type = i64,
        .sql_type = "INTEGER",
        .optional = false,
        .nillable = false,
        .unique = false,
        .immutable = false,
        .default = .none,
        .validators = f.validators,
        .enum_values = f.enum_values,
        .is_id = false,
    };

    try validateSqlValue(info, .{ .int = 0 });
    try validateSqlValue(info, .{ .int = 120 });
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info, .{ .int = -1 }));
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info, .{ .int = 121 }));
}

test "validateSqlValue match" {
    const field_mod = @import("../core/field.zig");
    const f = field_mod.String("email").Match("@");
    const info = FieldInfo{
        .name = f.name,
        .column_name = f.storage_key orelse f.name,
        .field_type = f.field_type,
        .zig_type = []const u8,
        .sql_type = "TEXT",
        .optional = false,
        .nillable = false,
        .unique = false,
        .immutable = false,
        .default = .none,
        .validators = f.validators,
        .enum_values = f.enum_values,
        .is_id = false,
    };

    try validateSqlValue(info, .{ .string = "a@b.com" });
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info, .{ .string = "invalid" }));
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info, .{ .int = 1 }));
}

test "Create builder SaveOrUpdate compiles" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, UserEntity);

    var b = Builder.init(std.testing.allocator, undefined, &.{}, null);
    defer b.deinit();

    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("age", 30);
    // We can't actually execute SaveOrUpdate without a real driver,
    // but we verify the method exists and compiles.
    try std.testing.expectEqual(@as(usize, 2), b.values.items.len);
}

test "Create builders expose explicit driver error unions" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, UserEntity);
    const BulkBuilder = BulkInsertBuilder(infos, info, UserEntity);
    const SaveError = sql_driver.Error || HookError || error{ PrivacyDenied, NotFound, TypeMismatch, ColumnCountMismatch, ValidationFailed, InterceptFailed, MissingLastInsertId, MissingPrimaryKey };
    const BulkSaveError = sql_driver.Error || HookError || error{ PrivacyDenied, TypeMismatch, ColumnCountMismatch, ValidationFailed, InterceptFailed, MissingLastInsertId, InconsistentRowFields };

    comptime {
        const save_return = @typeInfo(@TypeOf(Builder.Save)).@"fn".return_type.?;
        const save_or_update_return = @typeInfo(@TypeOf(Builder.SaveOrUpdate)).@"fn".return_type.?;
        const bulk_save_return = @typeInfo(@TypeOf(BulkBuilder.Save)).@"fn".return_type.?;
        const bulk_save_or_update_return = @typeInfo(@TypeOf(BulkBuilder.SaveOrUpdate)).@"fn".return_type.?;
        if (@typeInfo(save_return).error_union.error_set != SaveError) @compileError("Create.Save error set is not explicit");
        if (@typeInfo(save_or_update_return).error_union.error_set != SaveError) @compileError("Create.SaveOrUpdate error set is not explicit");
        if (@typeInfo(bulk_save_return).error_union.error_set != BulkSaveError) @compileError("BulkInsert.Save error set is not explicit");
        if (@typeInfo(bulk_save_or_update_return).error_union.error_set != BulkSaveError) @compileError("BulkInsert.SaveOrUpdate error set is not explicit");
    }
}

test "validators: not_empty / length / email / phone" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const Profile = Schema("ProfileV", .{
        .fields = &.{
            field.String("username").NotEmpty().Length(3, 20),
            field.String("email").Email(),
            field.String("phone").Phone(),
        },
    });
    const info = comptime fromSchema(Profile);

    try validateSqlValue(info.fields[1], .{ .string = "abc" });
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info.fields[1], .{ .string = "" }));
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info.fields[1], .{ .string = "ab" }));
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info.fields[1], .{ .string = "abcdefghijklmnopqrstu" }));

    try validateSqlValue(info.fields[2], .{ .string = "a@b.com" });
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info.fields[2], .{ .string = "a@" }));
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info.fields[2], .{ .string = "a b@c.com" }));

    try validateSqlValue(info.fields[3], .{ .string = "+8613800138000" });
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info.fields[3], .{ .string = "123" }));
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info.fields[3], .{ .string = "12ab89012" }));
}

test "custom validator uses wildcard matching" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const Order = Schema("OrderNo", .{
        .fields = &.{
            field.String("no").Custom("ORD-*"),
            field.String("code").Custom("AB?X"),
        },
    });
    const info = comptime fromSchema(Order);

    try validateSqlValue(info.fields[1], .{ .string = "ORD-12345" });
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info.fields[1], .{ .string = "X-1" }));

    try validateSqlValue(info.fields[2], .{ .string = "AB9X" });
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info.fields[2], .{ .string = "AB99X" }));
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info.fields[2], .{ .string = "A9X" }));
}

test "validateSqlValue enforces a declared VarChar ceiling" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const Profile = Schema("ProfileVarChar", .{
        .fields = &.{
            field.String("bio").VarChar(120),
            field.String("nick"),
        },
    });
    const info = comptime fromSchema(Profile);
    try std.testing.expectEqual(@as(?usize, 120), info.fields[1].max_length);

    // At the ceiling: accepted. Over it: the named validation error — the
    // same failure a validator reports, no new error member.
    const at_limit: [120]u8 = @splat('x');
    const over_limit: [121]u8 = @splat('x');
    try validateSqlValue(info.fields[1], .{ .string = &at_limit });
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(info.fields[1], .{ .string = &over_limit }));

    // An undeclared field is not length-checked: whatever length passes.
    try validateSqlValue(info.fields[2], .{ .string = &over_limit });

    // NULL stays valid for the optional case, ceiling or not.
    try validateSqlValue(info.fields[1], .null);

    // A declared ceiling coexists with validators: both must pass.
    const Capped = Schema("Capped", .{
        .fields = &.{
            field.String("slug").VarChar(10).NotEmpty(),
        },
    });
    const capped_info = comptime fromSchema(Capped);
    try validateSqlValue(capped_info.fields[1], .{ .string = "abc" });
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(capped_info.fields[1], .{ .string = "" }));
    try std.testing.expectError(error.ValidationFailed, validateSqlValue(capped_info.fields[1], .{ .string = "0123456789A" }));
}

test "create with edges schema setFieldValue compiles" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const Comment = schema("Comment2", .{ .fields = &.{field.String("body")} });
    const Post = schema("Post2", .{
        .fields = &.{ field.Int("author_id"), field.String("title") },
        .edges = &.{edge.To("comments", Comment)},
    });
    const post_info = comptime fromSchema(Post);
    const comment_info = comptime fromSchema(Comment);
    const infos = &[_]TypeInfo{ post_info, comment_info };
    const Builder = CreateBuilder(infos, post_info, EntityGen(infos, post_info));
    var b = Builder.init(std.testing.allocator, undefined, &.{}, null);
    defer b.deinit();
    _ = try b.setFieldValue("title", "hello");
}

/// A driver whose `exec` answers the ids in `script`, one call at a time, and
/// `null` where it has none to give. `driver.Result.last_insert_id` is `?i64`
/// *because* a driver may have nothing to report — the in-tree MySQL driver
/// answers `null` exactly when the C API reports no id (its 0), so both the
/// plain-insert `MissingLastInsertId` guard and the ignore-mode zero
/// convention are reachable through it, the same way `UncountedDriver` reaches
/// the unknown-row-count one.
const IdScriptDriver = struct {
    /// One entry per `exec` call; a `null` entry is a driver with no id.
    script: []const ?i64,
    /// Answered by calls past the end of `script`.
    repeat: ?i64 = null,
    exec_calls: usize = 0,
    /// Rows the next `exec` reports as affected; defaults to the in-tree
    /// drivers' one-row INSERT answer so existing callers see no change.
    exec_rows_affected: usize = 1,
    /// Copy of the statement the last `exec` saw — copied because the builder
    /// that produced it is deinit'd before the test can look at it.
    last_sql_owned: ?[]u8 = null,

    const vtable = sql_driver.Driver.VTable{
        .exec = exec,
        .query = query,
        .beginTx = beginTx,
        .beginSavepoint = beginSavepoint,
        .close = close,
        .dialect = dialect,
        .ping = ping,
        .inTransaction = inTransaction,
    };

    fn asDriver(self: *IdScriptDriver) sql_driver.Driver {
        return sql_driver.Driver{ .ptr = self, .vtable = &vtable };
    }

    fn freeCapture(self: *IdScriptDriver) void {
        if (self.last_sql_owned) |s| std.testing.allocator.free(s);
        self.last_sql_owned = null;
    }

    fn exec(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, query_sql: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
        const self: *IdScriptDriver = @ptrCast(@alignCast(ptr));
        const id = if (self.exec_calls < self.script.len) self.script[self.exec_calls] else self.repeat;
        self.exec_calls += 1;
        self.freeCapture();
        self.last_sql_owned = std.testing.allocator.dupe(u8, query_sql) catch null;
        return .{ .rows_affected = self.exec_rows_affected, .last_insert_id = id };
    }

    fn query(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
        return error.QueryFailed;
    }

    fn beginTx(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
        return error.TxFailed;
    }

    fn beginSavepoint(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
        return error.TxFailed;
    }

    fn close(_: *anyopaque) void {}

    fn dialect(_: *anyopaque) Dialect {
        return .mysql;
    }

    fn ping(_: *anyopaque) sql_driver.Error!void {}

    fn inTransaction(_: *anyopaque) bool {
        return false;
    }
};

/// The RETURNING-path sibling of `IdScriptDriver`: `dialect` says `sqlite3`,
/// which the builders treat as a RETURNING dialect, so `Save` drives `query`
/// rather than `exec`. `query` hands back the scripted pk text one call at a
/// time — or no row at all for a `null` entry, the INSERT-or-IGNORE shape —
/// and `error.QueryFailed` past the end of the script, the way the MySQL
/// sibling's `query` always fails. `exec` never runs on this path, so it
/// fails loudly instead of answering.
const ReturningScriptDriver = struct {
    /// One entry per `query` call: the pk text RETURNING hands back, or
    /// `null` for a statement that wrote nothing and returned no row.
    script: []const ?[]const u8,
    /// Answered by calls past the end of `script`.
    repeat: ?[]const u8 = null,
    query_calls: usize = 0,
    /// Copy of the statement the last `query` saw — copied because the
    /// builder that produced it is deinit'd before the test can look at it.
    last_sql_owned: ?[]u8 = null,

    const RowState = struct {
        has_row: bool,
        text: ?[]const u8,
        used: bool = false,
    };

    const rows_vtable = sql_driver.Rows.VTable{
        .next = rowsNext,
        .deinit = rowsDeinit,
        .nextError = null,
    };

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

    const vtable = sql_driver.Driver.VTable{
        .exec = exec,
        .query = query,
        .beginTx = beginTx,
        .beginSavepoint = beginSavepoint,
        .close = close,
        .dialect = dialect,
        .ping = ping,
        .inTransaction = inTransaction,
    };

    fn asDriver(self: *ReturningScriptDriver) sql_driver.Driver {
        return sql_driver.Driver{ .ptr = self, .vtable = &vtable };
    }

    fn freeCapture(self: *ReturningScriptDriver) void {
        if (self.last_sql_owned) |s| std.testing.allocator.free(s);
        self.last_sql_owned = null;
    }

    fn exec(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
        return error.ExecFailed;
    }

    fn query(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, query_sql: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
        const self: *ReturningScriptDriver = @ptrCast(@alignCast(ptr));
        defer self.freeCapture();
        self.last_sql_owned = std.testing.allocator.dupe(u8, query_sql) catch null;
        if (self.query_calls >= self.script.len and self.repeat == null) {
            self.query_calls += 1;
            return error.QueryFailed;
        }
        const entry: ?[]const u8 = if (self.query_calls < self.script.len) self.script[self.query_calls] else self.repeat;
        self.query_calls += 1;
        const state = try std.testing.allocator.create(RowState);
        state.* = .{ .has_row = entry != null, .text = entry };
        return sql_driver.Rows{ .ptr = state, .vtable = &rows_vtable };
    }

    fn beginTx(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
        return error.TxFailed;
    }

    fn beginSavepoint(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
        return error.TxFailed;
    }

    fn close(_: *anyopaque) void {}

    fn dialect(_: *anyopaque) Dialect {
        return .sqlite;
    }

    fn ping(_: *anyopaque) sql_driver.Error!void {}

    fn inTransaction(_: *anyopaque) bool {
        return false;
    }

    fn rowsNext(ptr: *anyopaque) ?sql_driver.Row {
        const self: *RowState = @ptrCast(@alignCast(ptr));
        if (self.used) return null;
        self.used = true;
        if (!self.has_row) return null;
        return sql_driver.Row{ .ptr = @ptrCast(self), .vtable = &row_vtable };
    }

    fn rowsDeinit(ptr: *anyopaque) void {
        std.testing.allocator.destroy(@as(*RowState, @ptrCast(@alignCast(ptr))));
    }

    fn rowColumnCount(_: *anyopaque) usize {
        return 1;
    }

    fn rowColumnName(_: *anyopaque, _: usize) []const u8 {
        return "id";
    }

    fn rowGetBool(_: *anyopaque, _: usize) ?bool {
        return null;
    }

    fn rowGetInt(_: *anyopaque, _: usize) ?i64 {
        return null;
    }

    fn rowGetFloat(_: *anyopaque, _: usize) ?f64 {
        return null;
    }

    fn rowGetText(ptr: *anyopaque, _: usize) ?[]const u8 {
        const self: *RowState = @ptrCast(@alignCast(ptr));
        return self.text;
    }

    fn rowGetBlob(_: *anyopaque, _: usize) ?[]const u8 {
        return null;
    }

    fn rowIsNull(ptr: *anyopaque, _: usize) bool {
        const self: *RowState = @ptrCast(@alignCast(ptr));
        return self.text == null;
    }
};

test "create: a driver that reports no last_insert_id is an error, not a key of 0" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, UserEntity);

    var drv = IdScriptDriver{ .script = &.{null} };
    defer drv.freeCapture();
    var b = Builder.init(std.testing.allocator, drv.asDriver(), &.{}, null);
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("age", @as(i64, 30));

    // The row was written (the driver ran the statement); the id is what is
    // missing, and `0` is not a report of it.
    try std.testing.expectError(error.MissingLastInsertId, b.Save());
    try std.testing.expectEqual(@as(usize, 1), drv.exec_calls);
}

test "create: SaveIgnore with a driver that reports no id answers the entity at id 0" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;
    const deinitEntity = @import("entity.zig").deinitEntity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, UserEntity);

    // The ignored-insert shape: the statement ran, nothing was written, and
    // the MySQL C API answers 0 — which the driver now reports as no id at
    // all. The convention is the RETURNING path's missing-row answer above:
    // the entity with the id left at zero, not `MissingLastInsertId`, so the
    // two dialects stay one answer for `SaveIgnore`.
    var drv = IdScriptDriver{ .script = &.{null} };
    defer drv.freeCapture();
    var b = Builder.init(std.testing.allocator, drv.asDriver(), &.{}, null);
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("age", @as(i64, 30));

    var entity = try b.SaveIgnore();
    defer deinitEntity(infos, info, &entity, std.testing.allocator);
    try std.testing.expectEqual(@as(i64, 0), entity.id);
    try std.testing.expectEqual(@as(usize, 1), drv.exec_calls);

    // ... while the same no-id driver on a plain `Save` (and on `SaveOrUpdate`,
    // whose ODKU update branch reports the updated row's id, never 0) is
    // still the error: the guard above is what keeps a missing id from
    // looking like a key.
    var strict = IdScriptDriver{ .script = &.{null} };
    defer strict.freeCapture();
    var b2 = Builder.init(std.testing.allocator, strict.asDriver(), &.{}, null);
    defer b2.deinit();
    _ = try b2.setFieldValue("name", "bob");
    _ = try b2.setFieldValue("age", @as(i64, 25));
    try std.testing.expectError(error.MissingLastInsertId, b2.SaveOrUpdate());
}

test "create: an integer key still comes from last_insert_id, unchanged" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;
    const deinitEntity = @import("entity.zig").deinitEntity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, UserEntity);

    var drv = IdScriptDriver{ .script = &.{7} };
    defer drv.freeCapture();
    var b = Builder.init(std.testing.allocator, drv.asDriver(), &.{}, null);
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("age", @as(i64, 30));

    var entity = try b.Save();
    defer deinitEntity(infos, info, &entity, std.testing.allocator);
    try std.testing.expectEqual(@as(i64, 7), entity.id);
    try std.testing.expectEqualStrings("alice", entity.name);
}

test "bulk insert: one statement per row on MySQL, ids as reported" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const BulkBuilder = BulkInsertBuilder(infos, info, UserEntity);

    // A server handing out consecutive keys: the batch answers 7, 8, 9 — what
    // the old `base_id + i` derivation answered too, so a caller sees no
    // change here.
    var consecutive = IdScriptDriver{ .script = &.{ 7, 8, 9 } };
    defer consecutive.freeCapture();
    var b = try BulkBuilder.init(std.testing.allocator, consecutive.asDriver(), &.{}, null);
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("age", @as(i64, 30));
    _ = try b.Next();
    _ = try b.setFieldValue("name", "bob");
    _ = try b.setFieldValue("age", @as(i64, 25));
    _ = try b.Next();
    _ = try b.setFieldValue("name", "carol");
    _ = try b.setFieldValue("age", @as(i64, 40));

    const ids = try b.Save();
    defer ids.deinit();
    try std.testing.expectEqualSlices(i64, &.{ 7, 8, 9 }, ids.items);
    try std.testing.expectEqual(@as(usize, 3), consecutive.exec_calls);

    // ... and an upsert whose rows collide answers each row's own id rather
    // than a run offset by the collision (the third is not 3, and not 2 + i).
    var colliding = IdScriptDriver{ .script = &.{ 1, 5, 6 } };
    defer colliding.freeCapture();
    var u = try BulkBuilder.init(std.testing.allocator, colliding.asDriver(), &.{}, null);
    defer u.deinit();
    _ = try u.setFieldValue("name", "alice");
    _ = try u.setFieldValue("age", @as(i64, 30));
    _ = try u.Next();
    _ = try u.setFieldValue("name", "bob");
    _ = try u.setFieldValue("age", @as(i64, 25));
    _ = try u.Next();
    _ = try u.setFieldValue("name", "carol");
    _ = try u.setFieldValue("age", @as(i64, 40));

    const upsert_ids = try u.SaveOrUpdate();
    defer upsert_ids.deinit();
    try std.testing.expectEqualSlices(i64, &.{ 1, 5, 6 }, upsert_ids.items);
    try std.testing.expectEqual(@as(usize, 3), colliding.exec_calls);
    // Each statement carries one row, and still carries the ODKU suffix.
    const sql_text = colliding.last_sql_owned orelse return error.MissingCapture;
    try std.testing.expect(std.mem.indexOf(u8, sql_text, "ON DUPLICATE KEY UPDATE") != null);
    try std.testing.expect(std.mem.indexOf(u8, sql_text, "), (") == null);
}

test "bulk insert: a driver that reports no last_insert_id is an error, not a run of ids" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const BulkBuilder = BulkInsertBuilder(infos, info, UserEntity);

    var drv = IdScriptDriver{ .script = &.{null} };
    defer drv.freeCapture();
    var b = try BulkBuilder.init(std.testing.allocator, drv.asDriver(), &.{}, null);
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("age", @as(i64, 30));
    _ = try b.Next();
    _ = try b.setFieldValue("name", "bob");
    _ = try b.setFieldValue("age", @as(i64, 25));

    try std.testing.expectError(error.MissingLastInsertId, b.Save());
    // It stops at the first unanswerable row rather than writing the batch and
    // reporting ids for it afterwards.
    try std.testing.expectEqual(@as(usize, 1), drv.exec_calls);
}

test "bulk insert: a row that names different fields is rejected, and nothing is written" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const BulkBuilder = BulkInsertBuilder(infos, info, UserEntity);

    // Row 0 sets (name, age); row 1 sets `age` only. The batch is one INSERT
    // with row 0's column list, so `25` would be bound to the `name` column and
    // the allocator-fill bytes behind the flattened values to `age` — and the
    // statement it would become carries no check that tells the two apart,
    // because the buffer it reads is allocated for the column list, not sized
    // by what the rows actually set.
    var short_row = IdScriptDriver{ .script = &.{ 1, 2 } };
    defer short_row.freeCapture();
    var b = try BulkBuilder.init(std.testing.allocator, short_row.asDriver(), &.{}, null);
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("age", @as(i64, 30));
    _ = try b.Next();
    _ = try b.setFieldValue("age", @as(i64, 25));

    try std.testing.expectError(error.InconsistentRowFields, b.Save());
    // Rejected before the statement: the driver was never asked to run it, so
    // no row of the batch exists.
    try std.testing.expectEqual(@as(usize, 0), short_row.exec_calls);
    try std.testing.expectEqual(@as(?[]u8, null), short_row.last_sql_owned);

    // Row 1 sets one field more than row 0 (a name the schema does not have,
    // through the unchecked `setValue`). Flattened, its third value ran past
    // the buffer sized from row 0 — an index-out-of-bounds panic in a safe
    // build rather than a wrong write.
    var long_row = IdScriptDriver{ .script = &.{ 3, 4 } };
    defer long_row.freeCapture();
    var b2 = try BulkBuilder.init(std.testing.allocator, long_row.asDriver(), &.{}, null);
    defer b2.deinit();
    _ = try b2.setFieldValue("name", "carol");
    _ = try b2.setFieldValue("age", @as(i64, 40));
    _ = try b2.Next();
    _ = try b2.setFieldValue("name", "dave");
    _ = try b2.setFieldValue("age", @as(i64, 50));
    _ = try b2.setValue("nickname", .{ .string = "d" });

    try std.testing.expectError(error.InconsistentRowFields, b2.Save());
    try std.testing.expectEqual(@as(usize, 0), long_row.exec_calls);
}

test "bulk insert: rows holding the same fields in another order are rejected too" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const BulkBuilder = BulkInsertBuilder(infos, info, UserEntity);

    // Same *set* of names, different order. A set comparison would call this
    // batch consistent and then bind row 1's `25` to `name` and `"bob"` to
    // `age`, silently — which is why the check compares by position.
    var drv = IdScriptDriver{ .script = &.{ 1, 2 } };
    defer drv.freeCapture();
    var b = try BulkBuilder.init(std.testing.allocator, drv.asDriver(), &.{}, null);
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("age", @as(i64, 30));
    _ = try b.Next();
    _ = try b.setFieldValue("age", @as(i64, 25));
    _ = try b.setFieldValue("name", "bob");

    try std.testing.expectError(error.InconsistentRowFields, b.Save());
    try std.testing.expectEqual(@as(usize, 0), drv.exec_calls);
}

test "bulk insert: a leading empty row is a named error, not a divide by zero" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const BulkBuilder = BulkInsertBuilder(infos, info, UserEntity);

    // `Next()` before the first `setFieldValue` — a plausible reading of the
    // API ("start the first row") — leaves row 0 empty while row 1 carries the
    // fields. Only *trailing* empty rows are trimmed, so the column list came
    // from an empty row: `maxBindParams / 0` divided by zero before anything
    // compared the rows.
    var drv = IdScriptDriver{ .script = &.{1} };
    defer drv.freeCapture();
    var b = try BulkBuilder.init(std.testing.allocator, drv.asDriver(), &.{}, null);
    defer b.deinit();
    _ = try b.Next();
    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("age", @as(i64, 30));

    try std.testing.expectError(error.InconsistentRowFields, b.Save());
    try std.testing.expectEqual(@as(usize, 0), drv.exec_calls);
}

test "create: a MySQL uuid key is the caller's value, and the driver needs no id" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;
    const deinitEntity = @import("entity.zig").deinitEntity;

    const Doc = schema("MyUuidDoc", .{
        .fields = &.{ field.UUID("id"), field.String("title") },
    });

    const info = comptime fromSchema(Doc);
    const infos = &[_]TypeInfo{info};
    const DocEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, DocEntity);

    // A driver with no id to report at all: a textual key does not come from
    // `last_insert_id`, so the insert still answers the row the caller named.
    var drv = IdScriptDriver{ .script = &.{} };
    defer drv.freeCapture();
    var b = Builder.init(std.testing.allocator, drv.asDriver(), &.{}, null);
    defer b.deinit();
    _ = try b.setFieldValue("id", "01920000-0000-7000-8000-0000000000f2");
    _ = try b.setFieldValue("title", "t");

    var entity = try b.Save();
    defer deinitEntity(infos, info, &entity, std.testing.allocator);
    try std.testing.expectEqualStrings("01920000-0000-7000-8000-0000000000f2", entity.id);
    try std.testing.expectEqualStrings("t", entity.title);
    try std.testing.expectEqual(@as(usize, 1), drv.exec_calls);
}

test "create: a MySQL uuid key the caller never set is an error before the statement" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const Doc = schema("MyUuidDoc", .{
        .fields = &.{ field.UUID("id"), field.String("title") },
    });

    const info = comptime fromSchema(Doc);
    const infos = &[_]TypeInfo{info};
    const DocEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, DocEntity);

    // MySQL has no RETURNING and the library generates no key, so the entity's
    // id used to stay at the zero value — an empty string, which names no row
    // while looking like a key that names one, and which every later call would
    // pass around as an id.
    var insert_drv = IdScriptDriver{ .script = &.{ 7, 8 } };
    defer insert_drv.freeCapture();
    var b = Builder.init(std.testing.allocator, insert_drv.asDriver(), &.{}, null);
    defer b.deinit();
    _ = try b.setFieldValue("title", "t");

    try std.testing.expectError(error.MissingPrimaryKey, b.Save());
    // Decided before the statement: no key-less row is written for the caller
    // to find later.
    try std.testing.expectEqual(@as(usize, 0), insert_drv.exec_calls);

    // The upsert path resolves its conflict target the same way.
    var upsert_drv = IdScriptDriver{ .script = &.{9} };
    defer upsert_drv.freeCapture();
    var b2 = Builder.init(std.testing.allocator, upsert_drv.asDriver(), &.{}, null);
    defer b2.deinit();
    _ = try b2.setFieldValue("title", "t");

    try std.testing.expectError(error.MissingPrimaryKey, b2.SaveOrUpdate());
    try std.testing.expectEqual(@as(usize, 0), upsert_drv.exec_calls);
}

test "create: a RETURNING-dialect uuid key the caller never set is an error before the statement" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const Doc = schema("RetUuidDoc", .{
        .fields = &.{ field.UUID("id"), field.String("title") },
    });

    const info = comptime fromSchema(Doc);
    const infos = &[_]TypeInfo{info};
    const DocEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, DocEntity);

    // Same mistake as the MySQL case above, one name: without the pre-check
    // the statement runs — PostgreSQL answers NOT NULL, while SQLite accepts
    // the NULL into a TEXT PRIMARY KEY and RETURNING then hands back NULL,
    // reported as `TypeMismatch` *after* the keyless row was written.
    var insert_drv = ReturningScriptDriver{ .script = &.{} };
    defer insert_drv.freeCapture();
    var b = Builder.init(std.testing.allocator, insert_drv.asDriver(), &.{}, null);
    defer b.deinit();
    _ = try b.setFieldValue("title", "t");

    try std.testing.expectError(error.MissingPrimaryKey, b.Save());
    // Decided before the statement: nothing was sent to the driver at all.
    try std.testing.expectEqual(@as(usize, 0), insert_drv.query_calls);

    // The upsert path takes the same RETURNING branch and resolves the same way.
    var upsert_drv = ReturningScriptDriver{ .script = &.{} };
    defer upsert_drv.freeCapture();
    var b2 = Builder.init(std.testing.allocator, upsert_drv.asDriver(), &.{}, null);
    defer b2.deinit();
    _ = try b2.setFieldValue("title", "t");

    try std.testing.expectError(error.MissingPrimaryKey, b2.SaveOrUpdate());
    try std.testing.expectEqual(@as(usize, 0), upsert_drv.query_calls);
}

test "create: SaveIgnore on the RETURNING path logs the rows it actually wrote" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;
    const deinitEntity = @import("entity.zig").deinitEntity;

    // What the logger saw lives at container level: the callbacks carry no
    // user pointer (same shape as `update_delete.zig`'s Seen).
    const Seen = struct {
        var calls: usize = 0;
        var rows: usize = 999;
        var known: bool = false;

        fn onExec(ctx: LogContext) void {
            calls += 1;
            rows = ctx.rows_affected;
            known = ctx.rows_affected_known;
        }
    };

    const Doc = schema("IgnoreLogDoc", .{
        .fields = &.{ field.Int("id"), field.String("title") },
    });

    const info = comptime fromSchema(Doc);
    const infos = &[_]TypeInfo{info};
    const DocEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, DocEntity);

    // A `null` script entry is the ignored-insert shape: the statement ran,
    // the server wrote nothing, and RETURNING came back with no row.
    var drv = ReturningScriptDriver{ .script = &.{null} };
    defer drv.freeCapture();
    var b = Builder.init(std.testing.allocator, drv.asDriver(), &.{}, null);
    defer b.deinit();
    b.logger = .{ .onExec = Seen.onExec };
    _ = try b.setFieldValue("title", "t");

    var entity = try b.SaveIgnore();
    defer deinitEntity(infos, info, &entity, std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), Seen.calls);
    try std.testing.expectEqual(@as(usize, 0), Seen.rows);
    try std.testing.expect(Seen.known);
}

test "create: the MySQL exec path logs the driver's row count" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;
    const deinitEntity = @import("entity.zig").deinitEntity;

    const Seen = struct {
        var calls: usize = 0;
        var rows: usize = 999;
        var known: bool = false;

        fn onExec(ctx: LogContext) void {
            calls += 1;
            rows = ctx.rows_affected;
            known = ctx.rows_affected_known;
        }
    };

    const User = schema("ExecLogUser", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, UserEntity);

    // The upsert-updated shape: MySQL counts the UPDATE, so `affected_rows`
    // is 2 while `last_insert_id` still names the row's own key. A hardcoded
    // `1` in the log claimed a single row either way.
    var drv = IdScriptDriver{ .script = &.{7}, .exec_rows_affected = 2 };
    defer drv.freeCapture();
    var b = Builder.init(std.testing.allocator, drv.asDriver(), &.{}, null);
    defer b.deinit();
    b.logger = .{ .onExec = Seen.onExec };
    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("age", @as(i64, 30));

    var entity = try b.SaveOrUpdate();
    defer deinitEntity(infos, info, &entity, std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), Seen.calls);
    try std.testing.expectEqual(@as(usize, 2), Seen.rows);
    try std.testing.expect(Seen.known);
}

test "create: the after-hook failure warning reaches an installed log sink" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;
    const deinitEntity = @import("entity.zig").deinitEntity;
    const zent = @import("../root.zig");

    // What the sink saw lives at container level: the callback carries no user
    // pointer (same shape as the `Seen` captures above).
    const Capture = struct {
        var level: zent.runtime.log.Level = .debug;
        var count: usize = 0;
        var text: [256]u8 = undefined;
        var len: usize = 0;

        fn sink(l: zent.runtime.log.Level, message: []const u8) void {
            level = l;
            count += 1;
            len = @min(message.len, text.len);
            @memcpy(text[0..len], message[0..len]);
        }

        fn last() []const u8 {
            return text[0..len];
        }
    };

    const FailingAfter = struct {
        fn after(_: *HookContext) HookError!void {
            return error.HookFailed;
        }
    };

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const infos = &[_]TypeInfo{info};
    const UserEntity = comptime EntityGen(infos, info);
    const Builder = CreateBuilder(infos, info, UserEntity);

    zent.runtime.log.setSink(Capture.sink);
    defer zent.runtime.log.setSink(null);
    Capture.count = 0;
    Capture.len = 0;

    const hooks = [_]Hook{Hook.initAfter(.create, FailingAfter.after)};
    var drv = IdScriptDriver{ .script = &.{7} };
    defer drv.freeCapture();
    var b = Builder.init(std.testing.allocator, drv.asDriver(), &hooks, null);
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("age", @as(i64, 30));

    // The row is written and `Save` succeeds: the hook failure is surfaced,
    // not propagated. It used to go to `std.log` unconditionally, where a
    // consumer had no way to receive it.
    var entity = try b.Save();
    defer deinitEntity(infos, info, &entity, std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), Capture.count);
    try std.testing.expectEqual(zent.runtime.log.Level.warn, Capture.level);
    try std.testing.expectEqualStrings("after-hook failed on table 'user' (create): HookFailed", Capture.last());
}

test "the bulk-insert chunk cap is SQLite's 999, not the PostgreSQL/MySQL 65535" {
    // `maxBindParams` decides how many rows a bulk insert puts in one statement
    // (`chunk_rows = maxBindParams / cols_per_row`). It asked for `"sqlite"`,
    // which is not the name of `Dialect.sqlite` (`"sqlite3"`), so the SQLite arm
    // never ran and a wide batch was sized for 65535 bound parameters — past
    // SQLite's `SQLITE_MAX_VARIABLE_NUMBER` (999 on builds before 3.32), which is
    // the failure mode the function exists to prevent. The assertion is on the
    // cap rather than on a statement count because the cap is what chunks are
    // computed from.
    const DialectKind = @import("../base/dialect.zig").Dialect;
    try std.testing.expectEqual(@as(usize, 999), maxBindParams(DialectKind.sqlite));
    try std.testing.expectEqual(@as(usize, 65535), maxBindParams(DialectKind.postgres));
    try std.testing.expectEqual(@as(usize, 65535), maxBindParams(DialectKind.mysql));
    // A dialect nobody named is treated as SQLite here: the conservative cap is
    // the one that cannot produce a statement a server rejects.
    try std.testing.expectEqual(@as(usize, 999), maxBindParams(Dialect{ .name = "cockroach" }));
    // The spelling mistake itself, pinned so it cannot come back as a literal.
    try std.testing.expectEqual(@as(usize, 999), maxBindParams(Dialect{ .name = "sqlite" }));
}

test "BulkInsertBuilder masks sensitive fields in logger.onExec args" {
    const schema = @import("../core/schema.zig").Schema;
    const field = @import("../core/field.zig");
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;
    const SecretAccount = schema("SecretAccount", .{
        .fields = &.{
            field.String("username"),
            field.String("api_key").Sensitive(),
        },
    });
    const info = comptime fromSchema(SecretAccount);
    const infos = &[_]TypeInfo{info};
    const AccountEntity = comptime EntityGen(infos, info);

    var drv = try @import("../sql/sqlite.zig").SQLiteDriver.open(std.testing.allocator, ":memory:");
    defer drv.close();
    _ = try drv.exec("CREATE TABLE \"secret_account\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT, \"username\" TEXT NOT NULL, \"api_key\" TEXT NOT NULL)", &.{});

    const Seen = struct {
        var saw_secret: bool = false;
        var mask_count: usize = 0;
        var call_count: usize = 0;
        fn onExec(ctx: LogContext) void {
            call_count += 1;
            if (ctx.args) |log_args| {
                for (log_args) |a| {
                    if (a == .string) {
                        if (std.mem.indexOf(u8, a.string, "sk-live-") != null) saw_secret = true;
                        if (std.mem.eql(u8, a.string, "***")) mask_count += 1;
                    }
                }
            }
        }
    };
    Seen.saw_secret = false;
    Seen.mask_count = 0;
    Seen.call_count = 0;

    var bulk = try BulkInsertBuilder(infos, info, AccountEntity).init(std.testing.allocator, drv.asDriver(), &.{}, null);
    defer bulk.deinit();
    bulk.logger = .{ .onExec = Seen.onExec };

    _ = try bulk.setFieldValue("username", "alice");
    _ = try bulk.setFieldValue("api_key", "sk-live-secret-1");
    _ = try bulk.Next();
    _ = try bulk.setFieldValue("username", "bob");
    _ = try bulk.setFieldValue("api_key", "sk-live-secret-2");

    var ids = try bulk.Save();
    defer ids.deinit();

    try std.testing.expectEqual(@as(usize, 2), ids.items.len);
    try std.testing.expectEqual(@as(usize, 1), Seen.call_count);
    try std.testing.expect(!Seen.saw_secret);
    try std.testing.expectEqual(@as(usize, 2), Seen.mask_count);
}

test "CreateBuilder.setValue with mismatched sql.Value tag returns TypeMismatch instead of panicking" {
    const Schema = @import("../core/schema.zig").Schema;
    const field = @import("../core/field.zig");
    const fromSchema = @import("graph.zig").fromSchema;
    const EntityGen = @import("entity.zig").Entity;

    const TypedRow = Schema("TypedRow", .{ .fields = &.{
        field.Int("age"),
        field.Bool("active"),
        field.Float("score"),
    } });
    const info = comptime fromSchema(TypedRow);
    const infos = &[_]TypeInfo{info};
    const RowEntity = comptime EntityGen(infos, info);

    var drv = try @import("../sql/sqlite.zig").SQLiteDriver.open(std.testing.allocator, ":memory:");
    defer drv.close();
    _ = try drv.exec("CREATE TABLE \"typed_row\" (\"id\" INTEGER PRIMARY KEY AUTOINCREMENT, \"age\" INTEGER NOT NULL, \"active\" INTEGER NOT NULL, \"score\" REAL NOT NULL)", &.{});

    // Dynamic `setValue()` bypasses `setFieldValue`'s comptime type check; a wrong
    // `sql.Value` tag must surface as `error.TypeMismatch`, not panic on an
    // active-tag mismatch in `valueToType`.
    {
        var cb = CreateBuilder(infos, info, RowEntity).init(std.testing.allocator, drv.asDriver(), &.{}, null);
        defer cb.deinit();
        _ = try cb.setValue("age", .{ .string = "oops" });
        _ = try cb.setValue("active", .{ .bool = true });
        _ = try cb.setValue("score", .{ .float = 1.5 });
        try std.testing.expectError(error.TypeMismatch, cb.Save());
    }
    {
        var cb = CreateBuilder(infos, info, RowEntity).init(std.testing.allocator, drv.asDriver(), &.{}, null);
        defer cb.deinit();
        _ = try cb.setValue("age", .{ .int = 20 });
        _ = try cb.setValue("active", .{ .int = 1 });
        _ = try cb.setValue("score", .{ .float = 1.5 });
        try std.testing.expectError(error.TypeMismatch, cb.Save());
    }
    {
        var cb = CreateBuilder(infos, info, RowEntity).init(std.testing.allocator, drv.asDriver(), &.{}, null);
        defer cb.deinit();
        _ = try cb.setValue("age", .{ .int = 20 });
        _ = try cb.setValue("active", .{ .bool = true });
        _ = try cb.setValue("score", .{ .string = "bad" });
        try std.testing.expectError(error.TypeMismatch, cb.Save());
    }
}

test "BulkInsert with trailing Next() and empty batch works with tenant interceptor" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Row = Schema("BiTrailingRow", .{
        .fields = &.{ field.Int("tenant_id"), field.String("name") },
    });
    const info = comptime fromSchema(Row);
    const infos = &[_]TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    var chain = intercept.InterceptorChain.init(allocator);
    defer chain.deinit();
    var tid: i64 = 7;
    try chain.use(.{
        .ctx = &tid,
        .intercept = struct {
            fn f(ctx: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
                const t: *const i64 = @ptrCast(@alignCast(ctx.?));
                try view.whereEq("tenant_id", .{ .int = t.* });
            }
        }.f,
    });

    const Cli = client_mod.EntityClient(infos, info);
    const scoped = Cli.init(allocator, drv.asDriver()).withInterceptors(&chain);

    // Empty batch with interceptor must return 0 ids and insert nothing.
    {
        var bi = try scoped.BulkInsert();
        defer bi.deinit();
        var ids = try bi.Save();
        defer ids.deinit();
        try std.testing.expectEqual(@as(usize, 0), ids.items.len);
    }

    // Loop with trailing Next() + tenant interceptor must succeed (not InconsistentRowFields).
    {
        var bi = try scoped.BulkInsert();
        defer bi.deinit();
        for ([_][]const u8{ "a", "b" }) |name| {
            _ = try bi.setFieldValue("name", name);
            _ = try bi.Next();
        }
        var ids = try bi.Save();
        defer ids.deinit();
        try std.testing.expectEqual(@as(usize, 2), ids.items.len);
    }

    var q = scoped.Query();
    defer q.deinit();
    var rows = try q.All();
    defer scoped.deinitRows(&rows);
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
    try std.testing.expectEqual(@as(i64, 7), rows.items[0].tenant_id);
    try std.testing.expectEqual(@as(i64, 7), rows.items[1].tenant_id);
}

test "CreateBuilder SaveIgnore surfaces real driver errors and skips M2M junction on ignored conflict" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge_mod = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const S = struct {
        const ItemBase = Schema("SiItem", .{
            .fields = &.{ field.String("slug").Unique(), field.String("label") },
        });
        const TagBase = Schema("SiTag", .{
            .fields = &.{field.String("name")},
        });
        const Item = struct {
            pub const schema_name = ItemBase.schema_name;
            pub const fields = ItemBase.fields;
            pub const edges = &.{edge_mod.To("tags", TagBase)};
            pub const indexes = ItemBase.indexes;
        };
        const Tag = struct {
            pub const schema_name = TagBase.schema_name;
            pub const fields = TagBase.fields;
            pub const edges = &.{edge_mod.To("items", ItemBase)};
            pub const indexes = TagBase.indexes;
        };
    };
    const g = comptime buildGraph(&.{ S.Item, S.Tag });
    const infos = g.types;

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    const cli = client_mod.makeClient(infos, allocator, drv.asDriver());

    const tag_id = blk: {
        var b = try cli.si_tag.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "t1");
        var r = try b.Save();
        defer cli.si_tag.deinitRow(&r);
        break :blk r.id;
    };

    // First insert succeeds.
    {
        var b = try cli.si_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("slug", "s1");
        _ = try b.setFieldValue("label", "first");
        var r = try b.Save();
        defer cli.si_item.deinitRow(&r);
        try std.testing.expect(r.id > 0);
    }

    // Conflicting SaveIgnore with AddEdge must ignore without inserting a bogus id=0 junction row.
    {
        var b = try cli.si_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("slug", "s1");
        _ = try b.setFieldValue("label", "dup");
        _ = try b.AddEdge("tags", &.{tag_id});
        var r = try b.SaveIgnore();
        defer cli.si_item.deinitRow(&r);
        try std.testing.expectEqual(@as(i64, 0), r.id);
    }
    {
        var rows = try drv.query("SELECT COUNT(*) FROM \"si_item_si_tag\"", &.{});
        defer rows.deinit();
        const row = rows.next().?;
        try std.testing.expectEqual(@as(i64, 0), row.getInt(0).?);
    }

    // A real driver error during SaveIgnore (non-empty `rows.nextError()`) must surface, not return id=0.
    const FailingNextDriver = struct {
        const ErrRows = struct {
            fn nextFn(_: *anyopaque) ?sql_driver.Row {
                return null;
            }
            fn nextErrorFn(_: *anyopaque) ?sql_driver.Error {
                return error.QueryFailed;
            }
            fn deinitFn(_: *anyopaque) void {}
            const vtable = sql_driver.Rows.VTable{
                .next = nextFn,
                .nextError = nextErrorFn,
                .deinit = deinitFn,
            };
        };
        var dummy: u8 = 0;
        fn execFn(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
            return error.ExecFailed;
        }
        fn queryFn(_: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
            return .{ .ptr = &dummy, .vtable = &ErrRows.vtable };
        }
        fn beginTxFn(_: *anyopaque) sql_driver.Error!sql_driver.Tx {
            return error.TxFailed;
        }
        fn savepointFn(_: *anyopaque, _: []const u8) sql_driver.Error!sql_driver.Tx {
            return error.TxFailed;
        }
        fn closeFn(_: *anyopaque) void {}
        fn dialectFn(_: *anyopaque) Dialect {
            return Dialect.postgres;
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
    };
    {
        var fdrv_state: u8 = 0;
        const fcli = client_mod.makeClient(infos, allocator, .{ .ptr = &fdrv_state, .vtable = &FailingNextDriver.vtable });
        var b = try fcli.si_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("slug", "s2");
        _ = try b.setFieldValue("label", "err");
        try std.testing.expectError(error.QueryFailed, b.SaveIgnore());
    }
}

test "Optional and slice-typed field.JSON round-trip across Create, Update, BulkInsert, BulkUpdate, Query" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const sqlite_driver = @import("../sql/sqlite.zig");

    const Meta = struct {
        theme: []const u8,
        level: i64,
    };
    const Doc = Schema("OptSliceJsonDoc", .{
        .fields = &.{
            field.JSON("meta", Meta).Optional(),
            field.JSON("tags", []const []const u8),
        },
    });
    const info = comptime fromSchema(Doc);
    const infos = &[_]TypeInfo{info};

    var drv = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    const Cli = client_mod.EntityClient(infos, info);
    const cli = Cli.init(allocator, drv.asDriver());

    // 1. Create with `?Meta` non-null and slice-typed JSON array literal.
    const id1 = blk: {
        var b = try cli.Create();
        defer b.deinit();
        const opt_meta: ?Meta = .{ .theme = "dark", .level = 2 };
        _ = try b.setFieldValue("meta", opt_meta);
        _ = try b.setFieldValue("tags", &[_][]const u8{ "alpha", "beta" });
        var row = try b.Save();
        defer cli.deinitRow(&row);
        try std.testing.expectEqualStrings("dark", row.meta.?.theme);
        try std.testing.expectEqual(@as(usize, 2), row.tags.len);
        try std.testing.expectEqualStrings("beta", row.tags[1]);
        break :blk row.id;
    };

    // 2. Create with `?Meta = null` (must store SQL NULL, not `"null"`).
    const id2 = blk: {
        var b = try cli.Create();
        defer b.deinit();
        const none: ?Meta = null;
        _ = try b.setFieldValue("meta", none);
        _ = try b.setFieldValue("tags", &[_][]const u8{"solo"});
        var row = try b.Save();
        defer cli.deinitRow(&row);
        try std.testing.expect(row.meta == null);
        try std.testing.expectEqual(@as(usize, 1), row.tags.len);
        break :blk row.id;
    };

    // 3. Query back and verify scanRow + deinitRows release arena cleanly.
    {
        var q = cli.Query();
        defer q.deinit();
        _ = try q.OrderBy(&.{.{ .column = .{ .name = "id", .desc = false } }});
        var rows = try q.All();
        defer cli.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 2), rows.items.len);
        try std.testing.expectEqualStrings("dark", rows.items[0].meta.?.theme);
        try std.testing.expectEqualStrings("alpha", rows.items[0].tags[0]);
        try std.testing.expect(rows.items[1].meta == null);
        try std.testing.expectEqualStrings("solo", rows.items[1].tags[0]);
    }

    // 4. Update with bare `null` and new slice-typed JSON.
    {
        var u = cli.Update();
        defer u.deinit();
        _ = try u.Where(.{sql.EQ("id", .{ .int = id1 })});
        _ = try u.setFieldValue("meta", null);
        _ = try u.setFieldValue("tags", &[_][]const u8{"gamma"});
        try std.testing.expectEqual(@as(usize, 1), try u.Save());
    }

    // 5. BulkUpdate with `?Meta` non-null and slice-typed JSON.
    {
        var bu = cli.BulkUpdate();
        defer bu.deinit();
        _ = try bu.Row(id2);
        const m2: ?Meta = .{ .theme = "light", .level = 5 };
        _ = try bu.setFieldValue("meta", m2);
        _ = try bu.setFieldValue("tags", &[_][]const u8{ "x", "y" });
        try std.testing.expectEqual(@as(usize, 1), try bu.Save());
    }

    // 6. BulkInsert with `?Meta` and slice-typed JSON.
    {
        var bi = try cli.BulkInsert();
        defer bi.deinit();
        const m3: ?Meta = .{ .theme = "auto", .level = 9 };
        _ = try bi.setFieldValue("meta", m3);
        _ = try bi.setFieldValue("tags", &[_][]const u8{"z"});
        var ids = try bi.Save();
        defer ids.deinit();
        try std.testing.expectEqual(@as(usize, 1), ids.items.len);
    }

    // Verify all 3 rows scan cleanly.
    {
        var q = cli.Query();
        defer q.deinit();
        _ = try q.OrderBy(&.{.{ .column = .{ .name = "id", .desc = false } }});
        var rows = try q.All();
        defer cli.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 3), rows.items.len);
        try std.testing.expect(rows.items[0].meta == null);
        try std.testing.expectEqualStrings("gamma", rows.items[0].tags[0]);
        try std.testing.expectEqualStrings("light", rows.items[1].meta.?.theme);
        try std.testing.expectEqualStrings("auto", rows.items[2].meta.?.theme);
    }
}

test "CreateBuilder.Save JSON strings survive builder.deinit without dangling" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    const Settings = struct { theme: []const u8, note: []const u8 };
    const Pref = Schema("JsonLifetimePref", .{
        .fields = &.{
            field.JSON("settings", Settings),
            field.JSONValue("raw"),
        },
    });
    const graph = comptime buildGraph(&.{Pref});
    const infos = graph.types;

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    const cli = client_mod.EntityClient(infos, infos[0]).init(allocator, drv.asDriver());

    // Builder is destroyed before the returned entity is read; without
    // `.allocate = .alloc_always`, unescaped JSON strings aliased
    // `builder.owned_strings` and became dangling pointers after `b.deinit()`.
    var saved = blk: {
        var b = try cli.Create();
        defer b.deinit();
        _ = try b.setFieldValue("settings", Settings{ .theme = "dark-mode", .note = "plain-ascii" });
        var raw_obj = std.json.ObjectMap.empty;
        defer raw_obj.deinit(allocator);
        try raw_obj.put(allocator, "env", .{ .string = "production" });
        _ = try b.setFieldValue("raw", std.json.Value{ .object = raw_obj });
        break :blk try b.Save();
    };
    defer cli.deinitRow(&saved);

    // Churn the allocator to make any use-after-free surface reliably.
    const churn = try allocator.alloc(u8, 128);
    @memset(churn, 0xAA);
    allocator.free(churn);

    try std.testing.expectEqualStrings("dark-mode", saved.settings.theme);
    try std.testing.expectEqualStrings("plain-ascii", saved.settings.note);
    try std.testing.expectEqualStrings("production", saved.raw.object.get("env").?.string);
}

test "buildUpsertSuffix emits valid self-update when all columns are conflict columns" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    const Tag = Schema("UniqueOnlyTag", .{
        .fields = &.{
            field.String("name").Unique(),
        },
    });
    const graph = comptime buildGraph(&.{Tag});
    const infos = graph.types;

    const cols = [_][]const u8{"name"};
    const conflict = [_][]const u8{"name"};
    const suffix = try buildUpsertSuffix(allocator, infos[0], true, true, false, false, &cols, &conflict, "id", true, null, "tags");
    defer allocator.free(suffix);
    try std.testing.expectEqualStrings(" ON CONFLICT (\"name\") DO UPDATE SET \"name\"=EXCLUDED.\"name\"", suffix);

    // End-to-end bulk upsert on SQLite with a unique-key-only entity.

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    const cli = client_mod.EntityClient(infos, infos[0]).init(allocator, drv.asDriver());

    const first_ids = blk: {
        var bi = try cli.BulkInsert();
        defer bi.deinit();
        _ = try bi.setFieldValue("name", "zig");
        break :blk try bi.SaveOrUpdateOn(&.{"name"});
    };
    defer first_ids.deinit();

    const second_ids = blk: {
        var bi = try cli.BulkInsert();
        defer bi.deinit();
        _ = try bi.setFieldValue("name", "zig");
        break :blk try bi.SaveOrUpdateOn(&.{"name"});
    };
    defer second_ids.deinit();

    try std.testing.expectEqual(first_ids.items[0], second_ids.items[0]);
}

test "BulkInsert auto-fills AuditMixin created_by and updated_by from privacy context" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const mixin = @import("../core/mixin.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    const Audited = Schema("BulkAuditedItem", .{
        .fields = &.{field.String("name")},
        .mixins = &.{mixin.AuditMixin},
    });
    const graph = comptime buildGraph(&.{Audited});
    const infos = graph.types;

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    var cli = client_mod.EntityClient(infos, infos[0]).init(allocator, drv.asDriver());
    cli.privacy_ctx = .{ .user_id = 42 };

    var bi = try cli.BulkInsert();
    defer bi.deinit();
    _ = try bi.setFieldValue("name", "one");
    _ = try bi.Next();
    _ = try bi.setFieldValue("name", "two");
    var ids = try bi.Save();
    defer ids.deinit();
    try std.testing.expectEqual(@as(usize, 2), ids.items.len);

    var q = cli.Query();
    defer q.deinit();
    var rows = try q.All();
    defer cli.deinitRows(&rows);
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
    for (rows.items) |r| {
        try std.testing.expectEqual(@as(?i64, 42), r.created_by);
        try std.testing.expectEqual(@as(?i64, 42), r.updated_by);
    }
}

test "Pass 26 create: SQLite SaveOrUpdateOn preserves id (ON CONFLICT DO UPDATE) and UUID PK with M2M compiles" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const migrate = @import("../migrate.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const client_mod = @import("client.zig");

    // 1. SQLite SaveOrUpdateOn(&.{"email"}) must use ON CONFLICT DO UPDATE (not
    //    destructive INSERT OR REPLACE) so the original row id is preserved.
    {
        const User = Schema("P26UpsertUser", .{
            .fields = &.{
                field.String("email").Unique(),
                field.String("name"),
            },
        });
        const g = comptime buildGraph(&.{User});
        var drv = try SQLiteDriver.open(allocator, ":memory:");
        defer drv.close();
        try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

        const cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv.asDriver());

        var b1 = try cli.Create();
        defer b1.deinit();
        _ = try b1.setFieldValue("email", "a@example.com");
        _ = try b1.setFieldValue("name", "Alice");
        var e1 = try b1.SaveOrUpdateOn(&.{"email"});
        defer cli.deinitRow(&e1);

        var b2 = try cli.Create();
        defer b2.deinit();
        _ = try b2.setFieldValue("email", "a@example.com");
        _ = try b2.setFieldValue("name", "Alice Updated");
        var e2 = try b2.SaveOrUpdateOn(&.{"email"});
        defer cli.deinitRow(&e2);

        // ON CONFLICT DO UPDATE preserves the original primary key id!
        try std.testing.expectEqual(e1.id, e2.id);
        try std.testing.expectEqualStrings("Alice Updated", e2.name);
    }

    // 2. UUID/String PK entity with an M2M edge compiles and saves cleanly.
    {
        const Tag = Schema("P26Tag", .{
            .fields = &.{field.String("label")},
        });
        const Doc = Schema("P26UuidDoc", .{
            .fields = &.{
                field.UUID("id"),
                field.String("title"),
            },
            .edges = &.{edge.To("tags", Tag)},
        });
        const g = comptime buildGraph(&.{ Doc, Tag });
        var drv = try SQLiteDriver.open(allocator, ":memory:");
        defer drv.close();
        try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

        const doc_cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv.asDriver());
        var cb = try doc_cli.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("id", "uuid-001");
        _ = try cb.setFieldValue("title", "hello");
        var saved = try cb.Save();
        defer doc_cli.deinitRow(&saved);
        try std.testing.expectEqualStrings("uuid-001", saved.id);
    }
}

test "Track1 create: MySQL explicit non-zero i64 PK fallback, ODKU text PK preservation, BulkInsert.SaveExec" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;

    // Bug #7: MySQL mock driver returning last_insert_id = null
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
    var dummy: u8 = 0;
    const mysql_drv = sql_driver.Driver{ .ptr = &dummy, .vtable = &MockMysql.vtable };

    const IntItem = Schema("T1MysqlIntItem", .{
        .fields = &.{field.String("name")},
    });
    const int_info = comptime fromSchema(IntItem);
    const int_infos = comptime &[_]TypeInfo{int_info};
    const int_cli = client_mod.EntityClient(int_infos, int_info).init(allocator, mysql_drv);

    // Explicit non-zero PK succeeds
    {
        var cb = try int_cli.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("id", 42);
        _ = try cb.setFieldValue("name", "explicit");
        var saved = try cb.Save();
        defer int_cli.deinitRow(&saved);
        try std.testing.expectEqual(@as(i64, 42), saved.id);
    }
    // Omitted PK still returns MissingLastInsertId
    {
        var cb = try int_cli.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("name", "auto");
        try std.testing.expectError(error.MissingLastInsertId, cb.Save());
    }

    // Bug #10: MySQL SaveOrUpdateOn on text/UUID PK must NOT emit `id`=VALUES(`id`)
    const UuidItem = Schema("T1BulkUuidItem", .{
        .fields = &.{
            field.UUID("id"),
            field.String("name"),
        },
    });
    const g = comptime buildGraph(&.{UuidItem});
    const cols = [_][]const u8{ "id", "email", "name" };
    const conflict_cols = [_][]const u8{"email"};
    const suffix = try buildUpsertSuffix(allocator, g.types[0], true, false, false, true, &cols, &conflict_cols, "id", false, null, "users");
    defer allocator.free(suffix);
    try std.testing.expect(std.mem.indexOf(u8, suffix, "`id`=`id`") != null);
    try std.testing.expect(std.mem.indexOf(u8, suffix, "`id`=VALUES(`id`)") == null);

    // Bug #14: BulkInsert().SaveExec() on UUID PK entity
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    const uuid_cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv.asDriver());
    var bi = try uuid_cli.BulkInsert();
    defer bi.deinit();
    _ = try bi.setFieldValue("id", "u-1");
    _ = try bi.setFieldValue("name", "one");
    _ = try bi.Next();
    _ = try bi.setFieldValue("id", "u-2");
    _ = try bi.setFieldValue("name", "two");
    const count = try bi.SaveExec();
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "Track2: BulkInsert.SaveExec validates .NotEmpty/.Positive/.VarChar and masks .Sensitive in logger" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;

    const ValidatedUuid = Schema("T2BulkExecValidated", .{
        .fields = &.{
            field.UUID("id"),
            field.String("name").NotEmpty(),
            field.Int("score").Positive(),
            field.String("code").VarChar(5),
            field.String("secret").Sensitive(),
        },
    });
    const g = comptime buildGraph(&.{ValidatedUuid});
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    const LogCapture = struct {
        var calls: usize = 0;
        var saw_plaintext: bool = false;
        var masked_count: usize = 0;
        var saw_name: bool = false;

        fn onExec(ctx: LogContext) void {
            calls += 1;
            for (ctx.args orelse &.{}) |arg| {
                if (arg == .string) {
                    if (std.mem.eql(u8, arg.string, "top-secret-1") or std.mem.eql(u8, arg.string, "top-secret-2")) {
                        saw_plaintext = true;
                    }
                    if (std.mem.eql(u8, arg.string, "***")) {
                        masked_count += 1;
                    }
                    if (std.mem.eql(u8, arg.string, "alice")) {
                        saw_name = true;
                    }
                }
            }
        }
    };
    LogCapture.calls = 0;
    LogCapture.saw_plaintext = false;
    LogCapture.masked_count = 0;
    LogCapture.saw_name = false;

    var cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv.asDriver());
    cli.logger = .{ .onExec = LogCapture.onExec };

    // Valid batch succeeds and redacts every row's .Sensitive() argument.
    {
        var bi = try cli.BulkInsert();
        defer bi.deinit();
        _ = try bi.setFieldValue("id", "uuid-1");
        _ = try bi.setFieldValue("name", "alice");
        _ = try bi.setFieldValue("score", 10);
        _ = try bi.setFieldValue("code", "abc12");
        _ = try bi.setFieldValue("secret", "top-secret-1");
        _ = try bi.Next();
        _ = try bi.setFieldValue("id", "uuid-2");
        _ = try bi.setFieldValue("name", "bob");
        _ = try bi.setFieldValue("score", 20);
        _ = try bi.setFieldValue("code", "xy");
        _ = try bi.setFieldValue("secret", "top-secret-2");
        try std.testing.expectEqual(@as(usize, 2), try bi.SaveExec());
        try std.testing.expectEqual(@as(usize, 1), LogCapture.calls);
        try std.testing.expect(!LogCapture.saw_plaintext);
        try std.testing.expectEqual(@as(usize, 2), LogCapture.masked_count);
        try std.testing.expect(LogCapture.saw_name);
    }

    // .NotEmpty() rejection
    {
        var bi = try cli.BulkInsert();
        defer bi.deinit();
        _ = try bi.setFieldValue("id", "uuid-3");
        _ = try bi.setFieldValue("name", "");
        _ = try bi.setFieldValue("score", 5);
        _ = try bi.setFieldValue("code", "ok");
        _ = try bi.setFieldValue("secret", "s");
        try std.testing.expectError(error.ValidationFailed, bi.SaveExec());
    }

    // .Positive() rejection
    {
        var bi = try cli.BulkInsert();
        defer bi.deinit();
        _ = try bi.setFieldValue("id", "uuid-4");
        _ = try bi.setFieldValue("name", "carl");
        _ = try bi.setFieldValue("score", 0);
        _ = try bi.setFieldValue("code", "ok");
        _ = try bi.setFieldValue("secret", "s");
        try std.testing.expectError(error.ValidationFailed, bi.SaveExec());
    }

    // .VarChar(5) length ceiling rejection
    {
        var bi = try cli.BulkInsert();
        defer bi.deinit();
        _ = try bi.setFieldValue("id", "uuid-5");
        _ = try bi.setFieldValue("name", "dana");
        _ = try bi.setFieldValue("score", 5);
        _ = try bi.setFieldValue("code", "toolong");
        _ = try bi.setFieldValue("secret", "s");
        try std.testing.expectError(error.ValidationFailed, bi.SaveExec());
    }
}

test "Track2: Upsert empty conflict_columns, MySQL UUID conflict lookup + AddEdge, and MySQL bulk explicit PK" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
    const migrate = @import("../migrate.zig");

    const allocator = std.testing.allocator;

    // 1. Empty conflict_columns returns error.ValidationFailed on both Create and BulkInsert.
    {
        const Item = Schema("T2EmptyConflict", .{
            .fields = &.{field.String("email").Unique()},
        });
        const g = comptime buildGraph(&.{Item});
        var drv = try SQLiteDriver.open(allocator, ":memory:");
        defer drv.close();
        try migrate.migrateSchema(allocator, drv.asDriver(), g.types);
        const cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv.asDriver());

        var cb = try cli.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("email", "a@b.com");
        try std.testing.expectError(error.ValidationFailed, cb.SaveOrUpdateOn(&.{}));

        var bi = try cli.BulkInsert();
        defer bi.deinit();
        _ = try bi.setFieldValue("email", "a@b.com");
        try std.testing.expectError(error.ValidationFailed, bi.SaveOrUpdateOn(&.{}));
    }

    // 2. MySQL text/UUID PK SaveOrUpdateOn conflict looks up real DB PK for both returned entity and AddEdge.
    {
        const SingleTextRow = struct {
            text: []const u8,
            yielded: bool = false,

            fn columnCount(_: *anyopaque) usize {
                return 1;
            }
            fn colName(_: *anyopaque, _: usize) []const u8 {
                return "id";
            }
            fn getBool(_: *anyopaque, _: usize) ?bool {
                return null;
            }
            fn getInt(_: *anyopaque, _: usize) ?i64 {
                return null;
            }
            fn getFloat(_: *anyopaque, _: usize) ?f64 {
                return null;
            }
            fn getText(ptr: *anyopaque, _: usize) ?[]const u8 {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                return self.text;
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
                if (self.yielded) return null;
                self.yielded = true;
                return .{ .ptr = ptr, .vtable = &row_vtable };
            }
            fn deinit(_: *anyopaque) void {}
            const rows_vtable: sql_driver.Rows.VTable = .{
                .next = next,
                .deinit = deinit,
            };
        };

        const MockMysqlUpsert = struct {
            alloc: std.mem.Allocator,
            affected: usize = 2,
            query_calls: usize = 0,
            last_junction_pk: ?[]u8 = null,
            row_state: SingleTextRow = .{ .text = "uuid-existing-in-db" },

            fn exec(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, s: []const u8, args: []const sql.Value) sql_driver.Error!sql_driver.Result {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                if (std.mem.indexOf(u8, s, "t2_mysql_tag_t2_mysql_user") != null and args.len > 0 and args[0] == .string) {
                    if (self.last_junction_pk) |old| self.alloc.free(old);
                    self.last_junction_pk = self.alloc.dupe(u8, args[0].string) catch return error.OutOfMemory;
                }
                return .{ .rows_affected = self.affected, .rows_affected_known = true, .last_insert_id = null };
            }
            fn query(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, s: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
                const self: *@This() = @ptrCast(@alignCast(ptr));
                if (std.mem.indexOf(u8, s, "SELECT `id` FROM `t2_mysql_user` WHERE `email` = ?") == null) {
                    return error.QueryFailed;
                }
                self.query_calls += 1;
                self.row_state.yielded = false;
                return .{ .ptr = &self.row_state, .vtable = &SingleTextRow.rows_vtable };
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
                pub const schema_name = "T2MysqlTag";
                pub const fields: []const field.Field = &.{field.String("label")};
                pub const edges: []const edge.Edge = &.{edge.To("users", User)};
                pub const indexes: []const index.Index = &.{};
            };
            const User = struct {
                pub const schema_name = "T2MysqlUser";
                pub const fields: []const field.Field = &.{
                    field.UUID("id"),
                    field.String("email").Unique(),
                    field.String("name"),
                };
                pub const edges: []const edge.Edge = &.{edge.To("tags", Tag)};
                pub const indexes: []const index.Index = &.{};
            };
        };
        const g = comptime buildGraph(&.{ S.Tag, S.User });
        var mock = MockMysqlUpsert{ .alloc = allocator };
        defer if (mock.last_junction_pk) |p| allocator.free(p);
        const drv = sql_driver.Driver{ .ptr = &mock, .vtable = &MockMysqlUpsert.vtable };
        const cli = client_mod.EntityClient(g.types, g.types[1]).init(allocator, drv);

        // Conflict updated existing row (rows_affected = 2): queries back real DB PK and uses it in AddEdge.
        {
            var cb = try cli.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("id", "uuid-proposed-new");
            _ = try cb.setFieldValue("email", "alice@example.com");
            _ = try cb.setFieldValue("name", "Alice v2");
            _ = try cb.AddEdge("tags", &.{7});
            var saved = try cb.SaveOrUpdateOn(&.{"email"});
            defer cli.deinitRow(&saved);
            try std.testing.expectEqual(@as(usize, 1), mock.query_calls);
            try std.testing.expectEqualStrings("uuid-existing-in-db", saved.id);
            try std.testing.expectEqualStrings("uuid-existing-in-db", mock.last_junction_pk.?);
        }

        // Conflict matched identical row (rows_affected = 0): also queries back real DB PK.
        {
            mock.affected = 0;
            var cb = try cli.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("id", "uuid-proposed-new-2");
            _ = try cb.setFieldValue("email", "alice@example.com");
            _ = try cb.setFieldValue("name", "Alice v2");
            var saved = try cb.SaveOrUpdateOn(&.{"email"});
            defer cli.deinitRow(&saved);
            try std.testing.expectEqual(@as(usize, 2), mock.query_calls);
            try std.testing.expectEqualStrings("uuid-existing-in-db", saved.id);
        }

        // Fresh insert (rows_affected = 1): keeps caller's PK without issuing SELECT lookup.
        {
            mock.affected = 1;
            var cb = try cli.Create();
            defer cb.deinit();
            _ = try cb.setFieldValue("id", "uuid-brand-new");
            _ = try cb.setFieldValue("email", "bob@example.com");
            _ = try cb.setFieldValue("name", "Bob");
            var saved = try cb.SaveOrUpdateOn(&.{"email"});
            defer cli.deinitRow(&saved);
            try std.testing.expectEqual(@as(usize, 2), mock.query_calls);
            try std.testing.expectEqualStrings("uuid-brand-new", saved.id);
        }
    }

    // 3. MySQL BulkInsert.Save falls back to explicit non-zero integer PK when last_insert_id is null.
    {
        const MockMysqlNullId = struct {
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
        var dummy: u8 = 0;
        const mysql_drv = sql_driver.Driver{ .ptr = &dummy, .vtable = &MockMysqlNullId.vtable };
        const BulkInt = Schema("T2MysqlBulkInt", .{
            .fields = &.{field.String("name")},
        });
        const g = comptime buildGraph(&.{BulkInt});
        const cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, mysql_drv);

        // Explicit non-zero PKs succeed.
        {
            var bi = try cli.BulkInsert();
            defer bi.deinit();
            _ = try bi.setFieldValue("id", 101);
            _ = try bi.setFieldValue("name", "a");
            _ = try bi.Next();
            _ = try bi.setFieldValue("id", 102);
            _ = try bi.setFieldValue("name", "b");
            var ids = try bi.Save();
            defer ids.deinit();
            try std.testing.expectEqualSlices(i64, &.{ 101, 102 }, ids.items);
        }
        // Omitted PK still returns MissingLastInsertId.
        {
            var bi = try cli.BulkInsert();
            defer bi.deinit();
            _ = try bi.setFieldValue("name", "no-pk");
            try std.testing.expectError(error.MissingLastInsertId, bi.Save());
        }
    }
}

test "Wave2b BUG-12: SaveOrUpdateOnWith maps StorageKey in column and {t:}/{x:} expressions" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    const Counter = Schema("W2bUpsertCounter", .{
        .fields = &.{
            field.Int("user_id").Unique(),
            field.Int("receive_num").StorageKey("recv_cnt"),
        },
    });
    const g = comptime buildGraph(&.{Counter});
    const info = g.types[0];

    // Pin MySQL suffix maps both logical column and {t:}/{x:} tokens to `recv_cnt`.
    {
        const cols = [_][]const u8{ "user_id", "recv_cnt" };
        const conflict = [_][]const u8{"user_id"};
        const exprs = [_]UpsertSetExpr{.{
            .column = "receive_num",
            .expr = "{t:receive_num} + {x:receive_num}",
        }};
        const suffix = try buildUpsertSuffix(allocator, info, true, false, false, true, &cols, &conflict, "id", true, &exprs, info.table_name);
        defer allocator.free(suffix);
        try std.testing.expect(std.mem.indexOf(u8, suffix, "`recv_cnt`=`w2b_upsert_counter`.`recv_cnt` + VALUES(`recv_cnt`)") != null);
    }

    // End-to-end SQLite atomic increment via SaveOrUpdateOnWith.
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    const cli = client_mod.EntityClient(g.types, info).init(allocator, drv.asDriver());
    const exprs = [_]UpsertSetExpr{.{
        .column = "receive_num",
        .expr = "{t:receive_num} + {x:receive_num}",
    }};

    {
        var cb = try cli.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("user_id", 10);
        _ = try cb.setFieldValue("receive_num", 3);
        var e = try cb.SaveOrUpdateOnWith(&.{"user_id"}, &exprs);
        defer cli.deinitRow(&e);
    }
    {
        var cb = try cli.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("user_id", 10);
        _ = try cb.setFieldValue("receive_num", 5);
        var e = try cb.SaveOrUpdateOnWith(&.{"user_id"}, &exprs);
        defer cli.deinitRow(&e);
    }
    // Physical column name in UpsertSetExpr.column also works.
    {
        const phys_exprs = [_]UpsertSetExpr{.{
            .column = "recv_cnt",
            .expr = "{t:recv_cnt} + {x:recv_cnt}",
        }};
        var cb = try cli.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("user_id", 10);
        _ = try cb.setFieldValue("receive_num", 2);
        var e = try cb.SaveOrUpdateOnWith(&.{"user_id"}, &phys_exprs);
        defer cli.deinitRow(&e);
    }

    var q = cli.Query();
    defer q.deinit();
    var rows = try q.All();
    defer cli.deinitRows(&rows);
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    try std.testing.expectEqual(@as(i64, 10), rows.items[0].receive_num);
}

test "Wave2b BUG-2: self-ref M2M Through(Follow) Create.AddEdge, WithEdge, and Update.AddEdgeIDs" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const edge_mod = @import("../core/edge.zig");
    const index_mod = @import("../core/index.zig");
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    const S = struct {
        const PersonBase = struct {
            pub const schema_name = "W2bPerson";
            pub const fields: []const field.Field = &.{field.String("name")};
            pub const edges: []const edge_mod.Edge = &.{};
            pub const indexes: []const index_mod.Index = &.{};
        };
        const Follow = struct {
            pub const schema_name = "W2bFollow";
            pub const fields: []const field.Field = &.{
                field.Int("follower_id"),
                field.Int("following_id"),
            };
            pub const edges: []const edge_mod.Edge = &.{
                edge_mod.From("follower", PersonBase).Field("follower_id").Required(),
                edge_mod.From("following", PersonBase).Field("following_id").Ref("following").Required(),
            };
            pub const indexes: []const index_mod.Index = &.{};
        };
        const Person = struct {
            pub const schema_name = "W2bPerson";
            pub const fields = PersonBase.fields;
            pub const edges: []const edge_mod.Edge = &.{
                edge_mod.To("following", @This()).Through(Follow),
            };
            pub const indexes = PersonBase.indexes;
        };
    };

    const g = comptime buildGraph(&.{ S.Person, S.Follow });
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    const cli = client_mod.makeClient(g.types, allocator, drv.asDriver());

    const alice_id = blk: {
        var cb = try cli.w2b_person.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("name", "Alice");
        var e = try cb.Save();
        defer cli.w2b_person.deinitRow(&e);
        break :blk e.id;
    };
    const bob_id = blk: {
        var cb = try cli.w2b_person.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("name", "Bob");
        var e = try cb.Save();
        defer cli.w2b_person.deinitRow(&e);
        break :blk e.id;
    };
    const carol_id = blk: {
        var cb = try cli.w2b_person.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("name", "Carol");
        var e = try cb.Save();
        defer cli.w2b_person.deinitRow(&e);
        break :blk e.id;
    };

    // Create.AddEdge inserts into w2b_follow(follower_id, following_id).
    const dave_id = blk: {
        var cb = try cli.w2b_person.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("name", "Dave");
        _ = try cb.AddEdge("following", &.{ alice_id, bob_id });
        var e = try cb.Save();
        defer cli.w2b_person.deinitRow(&e);
        break :blk e.id;
    };

    // WithEdge("following") loads Alice & Bob.
    {
        var q = cli.w2b_person.Query();
        defer q.deinit();
        _ = try q.Where(sql.EQ("id", .{ .int = dave_id }));
        _ = try q.WithEdge("following");
        var rows = try q.All();
        defer cli.w2b_person.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 1), rows.items.len);
        const following = rows.items[0].edges.following orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(usize, 2), following.len);
    }

    // Update.AddEdgeIDs adds Carol via follower_id / following_id.
    {
        var u = cli.w2b_person.Update();
        defer u.deinit();
        _ = try u.Where(sql.EQ("id", .{ .int = dave_id }));
        _ = try u.AddEdgeIDs("following", &.{carol_id});
        _ = try u.Save();
    }

    {
        var q = cli.w2b_person.Query();
        defer q.deinit();
        _ = try q.Where(sql.EQ("id", .{ .int = dave_id }));
        _ = try q.WithEdge("following");
        var rows = try q.All();
        defer cli.w2b_person.deinitRows(&rows);
        const following = rows.items[0].edges.following orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(usize, 3), following.len);
    }
}

test "Wave2b BUG-5: MySQL UUID SaveOrUpdateOn with nullable conflict col skips IS NULL re-query" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");

    const MockMysql = struct {
        query_calls: usize = 0,
        exec_calls: usize = 0,

        fn exec(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Result {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.exec_calls += 1;
            // Report rows_affected = 2 (ODKU updated) so the re-query branch is entered.
            return .{ .rows_affected = 2, .rows_affected_known = true, .last_insert_id = null };
        }
        fn query(ptr: *anyopaque, _: ?*const sql_driver.ExecutionContext, _: []const u8, _: []const sql.Value) sql_driver.Error!sql_driver.Rows {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.query_calls += 1;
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

    const UuidAccount = Schema("W2bMysqlNullConflict", .{
        .fields = &.{
            field.UUID("id"),
            field.String("email").Optional().Unique(),
            field.String("name"),
        },
    });
    const g = comptime buildGraph(&.{UuidAccount});
    var mock = MockMysql{};
    const drv = sql_driver.Driver{ .ptr = &mock, .vtable = &MockMysql.vtable };
    const cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv);

    var cb = try cli.Create();
    defer cb.deinit();
    _ = try cb.setFieldValue("id", "uuid-caller-explicit");
    _ = try cb.setFieldValue("email", null);
    _ = try cb.setFieldValue("name", "Anon");
    var e = try cb.SaveOrUpdateOn(&.{"email"});
    defer cli.deinitRow(&e);

    try std.testing.expectEqual(@as(usize, 1), mock.exec_calls);
    try std.testing.expectEqual(@as(usize, 0), mock.query_calls);
    try std.testing.expectEqualStrings("uuid-caller-explicit", e.id);
}

test "Wave2b BUG-15: CreateBuilder.setValue physical StorageKey validates, masks, and hydrates" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    const SecretRec = Schema("W2bStorageKeySecret", .{
        .fields = &.{
            field.UUID("id").StorageKey("uid_col"),
            field.String("secret").StorageKey("sec_col").Sensitive().NotEmpty(),
            field.Int("tenant_id").StorageKey("ten_col"),
        },
    });
    const g = comptime buildGraph(&.{SecretRec});
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    const Capture = struct {
        var saw_plaintext: bool = false;
        var saw_masked: bool = false;
        fn onExec(ctx: LogContext) void {
            if (ctx.args) |log_args| {
                for (log_args) |a| {
                    if (a == .string) {
                        if (std.mem.eql(u8, a.string, "s3cr3t-val")) saw_plaintext = true;
                        if (std.mem.eql(u8, a.string, "***")) saw_masked = true;
                    }
                }
            }
        }
    };
    Capture.saw_plaintext = false;
    Capture.saw_masked = false;

    var chain = intercept.InterceptorChain.init(allocator);
    defer chain.deinit();
    try chain.use(.{
        .intercept = struct {
            fn run(_: ?*anyopaque, view: *intercept.QueryView) anyerror!void {
                try view.whereEq("tenant_id", .{ .int = 99 });
            }
        }.run,
    });

    var cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv.asDriver()).withInterceptors(&chain);
    cli.logger = .{ .onExec = Capture.onExec };

    // 1. Empty string on physical column name triggers NotEmpty validator.
    {
        var cb = try cli.Create();
        defer cb.deinit();
        _ = try cb.setValue("uid_col", .{ .string = "uuid-bad" });
        _ = try cb.setValue("sec_col", .{ .string = "" });
        _ = try cb.setValue("ten_col", .{ .int = 7 });
        try std.testing.expectError(error.ValidationFailed, cb.Save());
    }

    // 2. Valid values via physical StorageKey: masked in logger, hydrated on entity,
    //    and interceptor does not duplicate already-set ten_col.
    {
        var cb = try cli.Create();
        defer cb.deinit();
        _ = try cb.setValue("uid_col", .{ .string = "uuid-ok" });
        _ = try cb.setValue("sec_col", .{ .string = "s3cr3t-val" });
        _ = try cb.setValue("ten_col", .{ .int = 7 });
        var e = try cb.Save();
        defer cli.deinitRow(&e);

        try std.testing.expectEqualStrings("uuid-ok", e.id);
        try std.testing.expectEqualStrings("s3cr3t-val", e.secret);
        try std.testing.expectEqual(@as(i64, 7), e.tenant_id);
        try std.testing.expect(!Capture.saw_plaintext);
        try std.testing.expect(Capture.saw_masked);
    }
}

test "Wave2b BUG-8a: fillAuditUser skips non-int and immutable created_by/updated_by" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("graph.zig").buildGraph;
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;

    const StrAudit = Schema("W2bStrAudit", .{
        .fields = &.{
            field.String("title"),
            field.String("created_by").Optional(),
            field.String("updated_by").Optional(),
        },
    });
    const ImmAudit = Schema("W2bImmAudit", .{
        .fields = &.{
            field.String("title"),
            field.Int("created_by").Optional().Immutable(),
            field.Int("updated_by").Optional().Immutable(),
        },
    });
    const g = comptime buildGraph(&.{ StrAudit, ImmAudit });
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), g.types);

    const pctx = privacy.PrivacyContext{ .user_id = 42 };
    const str_cli = client_mod.EntityClient(g.types, g.types[0]).init(allocator, drv.asDriver()).withContext(pctx);
    const imm_cli = client_mod.EntityClient(g.types, g.types[1]).init(allocator, drv.asDriver()).withContext(pctx);

    {
        var cb = try str_cli.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("title", "hello");
        var e = try cb.Save();
        defer str_cli.deinitRow(&e);
        try std.testing.expectEqual(@as(?[]const u8, null), e.created_by);
        try std.testing.expectEqual(@as(?[]const u8, null), e.updated_by);
    }
    {
        var cb = try imm_cli.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("title", "world");
        var e = try cb.Save();
        defer imm_cli.deinitRow(&e);
        try std.testing.expectEqual(@as(?i64, null), e.created_by);
        try std.testing.expectEqual(@as(?i64, null), e.updated_by);

        // Updating an entity with immutable `updated_by` must not auto-inject
        // `updated_by` and trip `error.ImmutableField`.
        var u = imm_cli.Update();
        defer u.deinit();
        _ = try u.setFieldValue("title", "world2");
        _ = try u.Where(sql.EQ("id", .{ .int = e.id }));
        const n = try u.Save();
        try std.testing.expectEqual(@as(usize, 1), n);
    }
}

test "CreateBuilder.setFields sets anonymous/named structs and BulkInsert current rows" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;
    const buildGraph = @import("graph.zig").buildGraph;
    const sqlite_driver = @import("../sql/sqlite.zig");
    const client_mod = @import("client.zig");
    const migrate = @import("../migrate.zig");
    const deinitEntity = @import("entity.zig").deinitEntity;

    const SetFieldUser = Schema("SetFieldUser", .{
        .fields = &.{
            field.String("name"),
            field.Int("age"),
            field.String("nickname").Optional().Nillable(),
        },
    });
    const graph = comptime buildGraph(&.{SetFieldUser});
    const infos = graph.types;
    const info = comptime fromSchema(SetFieldUser);

    var driver = try sqlite_driver.SQLiteDriver.open(allocator, ":memory:");
    defer driver.close();
    try migrate.migrateSchema(allocator, driver.asDriver(), infos);
    const root = client_mod.makeClient(infos, allocator, driver.asDriver());

    // Anonymous struct literal, including an optional field explicitly set to null.
    {
        var b = try root.set_field_user.Create();
        defer b.deinit();
        try b.setFields(.{ .name = "alice", .age = 30, .nickname = null });
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
        try std.testing.expectEqualStrings("alice", row.name);
        try std.testing.expectEqual(@as(i64, 30), row.age);
        try std.testing.expect(row.nickname == null);
    }

    // Named struct; an empty struct is a no-op.
    const Named = struct { name: []const u8, age: i64 };
    {
        var b = try root.set_field_user.Create();
        defer b.deinit();
        try b.setFields(.{});
        try b.setFields(Named{ .name = "bob", .age = 20 });
        var row = try b.Save();
        defer deinitEntity(infos, info, &row, allocator);
        try std.testing.expectEqualStrings("bob", row.name);
        try std.testing.expectEqual(@as(i64, 20), row.age);
        // Omitted optional field stays NULL.
        try std.testing.expect(row.nickname == null);
    }

    // BulkInsertBuilder.setFields targets the current row (first row exists after
    // construction; Next() starts the next).
    {
        var b = try root.set_field_user.BulkInsert();
        defer b.deinit();
        try b.setFields(.{ .name = "carol", .age = 40, .nickname = "c" });
        _ = try b.Next();
        try b.setFields(.{ .name = "dave", .age = 50, .nickname = "d" });
        var ids = try b.Save();
        defer ids.deinit();
        try std.testing.expectEqual(@as(usize, 2), ids.items.len);
    }

    {
        var q = root.set_field_user.Query();
        defer q.deinit();
        var rows = try q.All();
        defer q.deinitRows(&rows);
        try std.testing.expectEqual(@as(usize, 4), rows.items.len);
    }
}
