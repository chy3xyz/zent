const std = @import("std");
const c = @import("sqlite3_c");
const Value = @import("builder.zig").Value;
const Dialect = @import("../base/dialect.zig").Dialect;
const driver = @import("driver.zig");
const cache = @import("cache.zig");
const sql_ident = @import("ident.zig");
const zent_log = @import("../base/log.zig");

pub const SQLiteDriver = struct {
    db: *c.sqlite3,
    allocator: std.mem.Allocator,
    /// Default busy timeout used when no ExecutionContext deadline is present.
    default_busy_timeout: c_int = 5000,
    /// Current busy timeout applied on `self.db` (guarded by `self.mutex`).
    /// Tracked so nested same-thread statements restore the outer active
    /// timeout instead of clobbering it back to `default_busy_timeout`.
    active_busy_timeout: c_int = 5000,
    /// Current ExecutionContext registered with `sqlite3_progress_handler`
    /// (guarded by `self.mutex`). Restored on nested statement exit so an
    /// inner exec/query never clears an outer active Rows deadline handler.
    active_progress_ctx: ?*const driver.ExecutionContext = null,
    /// Optional prepared-statement cache. Set this field after `open()` to
    /// enable caching; null (the default) disables it.
    cache: ?cache.PreparedCache(16, *c.sqlite3_stmt) = null,
    /// Serializes all access to the connection. Servers (e.g. zigmodu) run
    /// handlers on multiple worker threads while sqlite (and the stmt cache,
    /// and the allocator) behind a single connection is not safe for
    /// concurrent use — observed as SEGV inside sqlite3_prepare_v2 when two
    /// requests race. Recursive so a tx body / eager-load recursion can issue
    /// nested statements on the same thread while holding the lock.
    mutex: RecursiveMutex = .{},
    /// When true, `getInt`/`getFloat` parse a TEXT-affinity column's value
    /// exactly instead of letting the C API coerce it — `"12.34"` answers null
    /// for `getInt` rather than `12`. **On by default** (matches PG/MySQL);
    /// opt out with `OpenOptions.strict_numeric_text = false`. See that option
    /// for the whole contract and for how it is used on a decimal column read
    /// into an integer DTO.
    strict_numeric_text: bool = true,
    /// Whether `openWithOptions` turned foreign keys on. Session reset
    /// re-applies the same choice: a borrower that opted out must not have
    /// the pragma flipped back on when the connection returns to a pool.
    enforce_foreign_keys: bool = true,
    /// True after a statement that can change session state. The pool skips
    /// `resetSession` when this is still false, so a borrow that only pinged
    /// does not pay a catalog round trip on release. `ping` does not set it.
    session_dirty: bool = false,

    /// How `open` / `openWithOptions` configure the connection they hand back.
    pub const OpenOptions = struct {
        /// Issue `PRAGMA foreign_keys = ON` on the new connection and verify the
        /// read-back (`enforceForeignKeys`).
        ///
        /// **Defaults to true, and turning it off is giving up referential
        /// integrity.** SQLite ships the pragma OFF, so the `FOREIGN KEY` clauses
        /// `migrateSchema` writes are recorded and never checked: an insert
        /// naming a parent row that does not exist lands, and deleting or
        /// dropping the referenced row leaves the children pointing at nothing.
        /// Set false only for a database that already holds dangling references
        /// and must stay writable — the reason belongs in a comment where it is
        /// set, because nothing downstream can see the difference.
        enforce_foreign_keys: bool = true,

        /// Parse a TEXT-affinity column's value exactly instead of letting
        /// SQLite's C API coerce it to a number.
        ///
        /// **Defaults to true** so SQLite matches PostgreSQL and MySQL: a TEXT
        /// value `"12.34"` answers null for `getInt` (scan → `TypeMismatch` /
        /// field default) rather than the truncated `12` `sqlite3_column_int64`
        /// would return with no error. Since `field.Decimal` is TEXT on SQLite,
        /// an i64 DTO field over a decimal column no longer silently loses the
        /// fraction. Opt out with `false` only when a consumer needs the
        /// historical coercion (and document why — nothing downstream can see
        /// the difference).
        ///
        /// What decides is the **declared type** having SQLite's TEXT affinity
        /// (`TEXT`, `CLOB`, `VARCHAR`, `CHAR`, case-insensitively — the same rule
        /// SQLite uses to choose the column's affinity) together with the value's
        /// storage class actually being text. So a column declared `INTEGER`
        /// reads identically in both modes, and so does any numeric value; a
        /// result column that is an expression (`SELECT amount + 0`) carries no
        /// declared type and keeps the coercing read.
        ///
        /// Migration path for "DECIMAL column, i64 DTO field": leave the default
        /// on and the read fails loudly — the signal to give the DTO field the
        /// text (or f64) type the column actually holds.
        strict_numeric_text: bool = true,
    };

    pub fn open(allocator: std.mem.Allocator, path: []const u8) !SQLiteDriver {
        return openWithOptions(allocator, path, .{});
    }

    /// Open a connection with explicit options; `open` is this with the defaults
    /// (foreign keys enforced).
    ///
    /// This is the only place the driver opens a handle, so it is the only place
    /// the per-connection setup can be missed: `PRAGMA foreign_keys` is
    /// **per connection**, and a handle that skipped it enforces nothing while
    /// its neighbour refuses the same statement.
    pub fn openWithOptions(allocator: std.mem.Allocator, path: []const u8, options: OpenOptions) !SQLiteDriver {
        const path_z = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(path_z);

        var db: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open(path_z.ptr, &db);
        if (rc != c.SQLITE_OK or db == null) {
            if (db) |handle| {
                const msg = c.sqlite3_errmsg(handle);
                zent_log.err("sqlite open failed: {s}", .{msg});
                _ = c.sqlite3_close(handle);
            }
            return error.SqliteOpenFailed;
        }
        const default_busy_timeout: c_int = 5000;
        _ = c.sqlite3_busy_timeout(db.?, default_busy_timeout);
        if (options.enforce_foreign_keys) {
            enforceForeignKeysOnHandle(db.?) catch |err| {
                // Fail closed: a connection whose FK switch could not be set is
                // not one this driver should hand out, because every statement
                // through it would answer a different question than the caller
                // asked (a dangling reference would be accepted).
                _ = c.sqlite3_close(db.?);
                return err;
            };
        }

        const drv = SQLiteDriver{
            .db = db.?,
            .allocator = allocator,
            .default_busy_timeout = default_busy_timeout,
            .active_busy_timeout = default_busy_timeout,
            .strict_numeric_text = options.strict_numeric_text,
            .enforce_foreign_keys = options.enforce_foreign_keys,
        };
        return drv;
    }

    /// Enable and verify `PRAGMA foreign_keys = ON` directly on a raw handle
    /// during `openWithOptions`, before `SQLiteDriver` (and its `pthread_mutex_t`)
    /// is constructed and returned by value.
    fn enforceForeignKeysOnHandle(db: *c.sqlite3) !void {
        {
            var stmt: ?*c.sqlite3_stmt = null;
            const set_sql = "PRAGMA foreign_keys = ON";
            const rc = c.sqlite3_prepare_v2(db, set_sql.ptr, @intCast(set_sql.len), @ptrCast(&stmt), null);
            if (rc != c.SQLITE_OK or stmt == null) return error.SqlitePrepareFailed;
            defer _ = c.sqlite3_finalize(stmt.?);
            const step_rc = c.sqlite3_step(stmt.?);
            if (step_rc != c.SQLITE_DONE and step_rc != c.SQLITE_ROW) return error.SqliteExecFailed;
        }
        {
            var stmt: ?*c.sqlite3_stmt = null;
            const get_sql = "PRAGMA foreign_keys";
            const rc = c.sqlite3_prepare_v2(db, get_sql.ptr, @intCast(get_sql.len), @ptrCast(&stmt), null);
            if (rc != c.SQLITE_OK or stmt == null) return error.SqlitePrepareFailed;
            defer _ = c.sqlite3_finalize(stmt.?);
            const step_rc = c.sqlite3_step(stmt.?);
            if (step_rc != c.SQLITE_ROW) return error.SqliteForeignKeysUnknown;
            if (c.sqlite3_column_int64(stmt.?, 0) == 0) return error.SqliteForeignKeysNotEnabled;
        }
    }

    /// Turn foreign-key enforcement on for this connection, and confirm it with
    /// the read-back.
    ///
    /// SQLite parses `FOREIGN KEY` clauses whether or not the switch is on — the
    /// switch decides whether they are checked — and every DDL path here writes
    /// them (`createTableSQLAlloc` emits `FOREIGN KEY (…) REFERENCES … ON DELETE
    /// CASCADE ON UPDATE CASCADE`), so with the pragma OFF the constraint is
    /// documentation. `checkSchema` cannot see the difference either: it compares
    /// the DDL shape, so `missing_foreign_key` means "not declared" and a clean
    /// result means "declared", never "enforced".
    ///
    /// The read-back is not decoration. `PRAGMA foreign_keys` is a **silent
    /// no-op inside a transaction** and reports `SQLITE_OK` either way, so the
    /// statement's own success says nothing about the switch; and the setting is
    /// per connection, so a connection that is never asked is a connection that
    /// enforces nothing.
    pub fn enforceForeignKeys(self: *SQLiteDriver) !void {
        _ = try self.exec("PRAGMA foreign_keys = ON", &.{});
        if (!try self.foreignKeysEnforced()) return error.SqliteForeignKeysNotEnabled;
    }

    /// Whether this connection enforces foreign keys right now.
    pub fn foreignKeysEnforced(self: *SQLiteDriver) !bool {
        var rows = try self.query("PRAGMA foreign_keys", &.{});
        defer rows.deinit();
        const row = rows.next() orelse {
            if (rows.nextError()) |err| return err;
            return error.SqliteForeignKeysUnknown;
        };
        return row.getBool(0) orelse false;
    }

    pub fn close(self: *SQLiteDriver) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.cache) |*cached| {
            cached.evictAll({}, finalizeStmt);
        }
        _ = c.sqlite3_close(self.db);
    }

    /// A read-only snapshot of the prepared-statement cache's counters, taken
    /// under the connection mutex (the same lock every cache operation runs
    /// behind, so a snapshot can never catch one mid-update).
    ///
    /// `null` when no cache is attached — the default, since `cache` is null
    /// until a caller opts in — and that is the honest answer rather than a
    /// zeroed snapshot: no cache means no lookups, not a cache that missed
    /// everything. See `cache.PreparedCacheSized.Stats` for what each counter
    /// means.
    pub fn cacheStats(self: *SQLiteDriver) ?cache.PreparedCache(16, *c.sqlite3_stmt).Stats {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.cache) |*cached| return cached.stats();
        return null;
    }

    /// Drop session leftovers so a pooled connection can be reused safely.
    ///
    /// Temp tables/views and attached databases belong to the previous
    /// borrower. Prepared statements on the main schema stay cached: all
    /// inspection and cleanup run directly through `sqlite3_prepare_v2` /
    /// `sqlite3_exec` under a single mutex acquisition, avoiding `SQLiteRows`
    /// heap allocations and keeping internal maintenance queries out of the
    /// user statement cache. Foreign-key enforcement and the busy timeout are
    /// restored to the values this handle was opened with.
    pub fn resetSession(self: *SQLiteDriver) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        {
            errdefer {
                if (self.enforce_foreign_keys) {
                    self.enforceForeignKeysLocked() catch |fk_err| {
                        zent_log.warn("sqlite resetSession: failed to restore foreign_keys=ON ({s})", .{@errorName(fk_err)});
                    };
                }
            }
            try self.dropTempObjectsLocked();
            try self.detachExtraDatabasesLocked();
        }
        _ = c.sqlite3_busy_timeout(self.db, self.default_busy_timeout);
        self.active_busy_timeout = self.default_busy_timeout;
        c.sqlite3_progress_handler(self.db, 0, null, null);
        self.active_progress_ctx = null;
        if (self.enforce_foreign_keys) try self.enforceForeignKeysLocked();
        self.session_dirty = false;
    }

    fn enforceForeignKeysLocked(self: *SQLiteDriver) !void {
        var errmsg: [*c]u8 = null;
        const exec_rc = c.sqlite3_exec(self.db, "PRAGMA foreign_keys = ON", null, null, &errmsg);
        if (errmsg) |msg| c.sqlite3_free(msg);
        if (exec_rc != c.SQLITE_OK) {
            logSqliteError(self.db, "enforce foreign_keys");
            return error.SqliteExecFailed;
        }
        const read_sql = "PRAGMA foreign_keys";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, read_sql.ptr, @intCast(read_sql.len), @ptrCast(&stmt), null) != c.SQLITE_OK or stmt == null) {
            logSqliteError(self.db, "read foreign_keys");
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt);
        const step_rc = c.sqlite3_step(stmt);
        if (step_rc != c.SQLITE_ROW) return error.SqliteForeignKeysUnknown;
        if (c.sqlite3_column_int64(stmt, 0) == 0) return error.SqliteForeignKeysNotEnabled;
    }

    fn dropTempObjectsLocked(self: *SQLiteDriver) !void {
        const Pair = struct { kind: []u8, name: []u8 };
        var items: std.ArrayListUnmanaged(Pair) = .empty;
        defer {
            for (items.items) |p| {
                self.allocator.free(p.kind);
                self.allocator.free(p.name);
            }
            items.deinit(self.allocator);
        }

        const q = "SELECT type, name FROM sqlite_temp_master WHERE type IN ('trigger', 'view', 'table') AND name NOT LIKE 'sqlite_%'";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, q.ptr, @intCast(q.len), @ptrCast(&stmt), null) != c.SQLITE_OK or stmt == null) {
            logSqliteError(self.db, "prepare drop temp objects");
            return error.SqlitePrepareFailed;
        }
        {
            defer _ = c.sqlite3_finalize(stmt);
            while (true) {
                const rc = c.sqlite3_step(stmt);
                if (rc == c.SQLITE_DONE) break;
                if (rc != c.SQLITE_ROW) {
                    logSqliteError(self.db, "step drop temp objects");
                    return error.SqliteStepFailed;
                }
                const kind_ptr = c.sqlite3_column_text(stmt, 0) orelse continue;
                const name_ptr = c.sqlite3_column_text(stmt, 1) orelse continue;
                const kind_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
                const name_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 1));
                const kind_copy = try self.allocator.dupe(u8, kind_ptr[0..kind_len]);
                {
                    errdefer self.allocator.free(kind_copy);
                    const name_copy = try self.allocator.dupe(u8, name_ptr[0..name_len]);
                    {
                        errdefer self.allocator.free(name_copy);
                        try items.append(self.allocator, .{ .kind = kind_copy, .name = name_copy });
                    }
                }
            }
        }

        if (items.items.len == 0) return;

        // Temporarily disable FK checks while dropping temp tables in
        // arbitrary order; resetSession re-enforces foreign_keys right after.
        {
            var errmsg: [*c]u8 = null;
            const fk_rc = c.sqlite3_exec(self.db, "PRAGMA foreign_keys = OFF", null, null, &errmsg);
            if (errmsg) |msg| c.sqlite3_free(msg);
            if (fk_rc != c.SQLITE_OK) {
                logSqliteError(self.db, "disable foreign_keys for temp cleanup");
                return error.SqliteExecFailed;
            }
        }
        errdefer {
            if (self.enforce_foreign_keys) {
                self.enforceForeignKeysLocked() catch |fk_err| {
                    zent_log.warn("sqlite dropTempObjectsLocked: failed to restore foreign_keys=ON ({s})", .{@errorName(fk_err)});
                };
            }
        }

        // Drop triggers, then views, then tables — all explicitly qualified
        // with `temp.` so we never touch main-schema objects.
        const order = [_]struct { kind: []const u8, verb: []const u8 }{
            .{ .kind = "trigger", .verb = "DROP TRIGGER IF EXISTS temp." },
            .{ .kind = "view", .verb = "DROP VIEW IF EXISTS temp." },
            .{ .kind = "table", .verb = "DROP TABLE IF EXISTS temp." },
        };
        for (order) |pass| {
            for (items.items) |p| {
                if (std.mem.eql(u8, p.kind, pass.kind)) {
                    try self.execBareQuotedLocked(pass.verb, p.name);
                }
            }
        }
    }

    fn detachExtraDatabasesLocked(self: *SQLiteDriver) !void {
        var names: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (names.items) |n| self.allocator.free(n);
            names.deinit(self.allocator);
        }

        const q = "PRAGMA database_list";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, q.ptr, @intCast(q.len), @ptrCast(&stmt), null) != c.SQLITE_OK or stmt == null) {
            logSqliteError(self.db, "prepare database_list");
            return error.SqlitePrepareFailed;
        }
        {
            defer _ = c.sqlite3_finalize(stmt);
            while (true) {
                const rc = c.sqlite3_step(stmt);
                if (rc == c.SQLITE_DONE) break;
                if (rc != c.SQLITE_ROW) {
                    logSqliteError(self.db, "step database_list");
                    return error.SqliteStepFailed;
                }
                const name_ptr = c.sqlite3_column_text(stmt, 1) orelse continue;
                const name_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 1));
                const name = name_ptr[0..name_len];
                if (std.mem.eql(u8, name, "main") or std.mem.eql(u8, name, "temp")) continue;
                const copy = try self.allocator.dupe(u8, name);
                {
                    errdefer self.allocator.free(copy);
                    try names.append(self.allocator, copy);
                }
            }
        }

        for (names.items) |name| {
            try self.execBareQuotedLocked("DETACH DATABASE ", name);
        }
    }

    /// Run `prefix` + quoted identifier through `sqlite3_exec` while the caller
    /// already holds `self.mutex`, bypassing the statement cache and DDL
    /// eviction.
    fn execBareQuotedLocked(self: *SQLiteDriver, prefix: []const u8, ident: []const u8) !void {
        var sql: std.ArrayListUnmanaged(u8) = .empty;
        defer sql.deinit(self.allocator);
        try sql.appendSlice(self.allocator, prefix);
        try sql.append(self.allocator, '"');
        for (ident) |ch| {
            if (ch == '"') try sql.append(self.allocator, '"');
            try sql.append(self.allocator, ch);
        }
        try sql.append(self.allocator, '"');
        const sql_z = try self.allocator.dupeSentinel(u8, sql.items, 0);
        defer self.allocator.free(sql_z);

        var errmsg: [*c]u8 = null;
        const rc = c.sqlite3_exec(self.db, sql_z.ptr, null, null, &errmsg);
        if (errmsg) |msg| c.sqlite3_free(msg);
        if (rc != c.SQLITE_OK) {
            logSqliteError(self.db, "session reset");
            return error.SqliteExecFailed;
        }
    }

    fn logSqliteError(db: *c.sqlite3, context: []const u8) void {
        const msg = c.sqlite3_errmsg(db);
        // `warn`, not `err`: a failed statement is the caller's to handle (a
        // constraint violation, a deadlock, an expected 4xx), and the caller already
        // receives the error. Error level would mean double-reporting into whatever
        // alerts on it — and, concretely, a test could not exercise a failure path at
        // all, because Zig's test runner treats a logged error as a test failure.
        // `connect` failures have been `warn` for the same reason.
        zent_log.warn("SQLite error ({s}): {s}", .{ context, std.mem.span(msg) });
    }

    fn toDriverError(err: anyerror) driver.Error {
        return switch (err) {
            error.SqliteOpenFailed => error.ConnectionFailed,
            error.SqlitePrepareFailed => error.PrepareFailed,
            error.SqliteExecFailed => error.ExecFailed,
            error.SqliteBindFailed => error.BindFailed,
            error.SqliteParamCountMismatch => error.ParamCountMismatch,
            error.SqliteInterrupt => error.QueryTimeout,
            error.TxNotActive => error.TxFailed,
            else => driver.asDriverError(err),
        };
    }

    fn applyDeadline(self: *SQLiteDriver, ctx: ?*const driver.ExecutionContext, saved_timeout: *c_int) void {
        saved_timeout.* = self.active_busy_timeout;
        if (ctx) |cx| {
            if (cx.remainingMs()) |ms| {
                const next_ms: c_int = @intCast(@min(ms, @as(u32, std.math.maxInt(c_int))));
                _ = c.sqlite3_busy_timeout(self.db, next_ms);
                self.active_busy_timeout = next_ms;
            }
        }
    }

    fn restoreDeadline(self: *SQLiteDriver, saved_timeout: c_int) void {
        if (self.active_busy_timeout != saved_timeout) {
            _ = c.sqlite3_busy_timeout(self.db, saved_timeout);
            self.active_busy_timeout = saved_timeout;
        }
    }

    fn pushProgressHandler(self: *SQLiteDriver, ctx: ?*const driver.ExecutionContext) ?*const driver.ExecutionContext {
        const saved = self.active_progress_ctx;
        if (ctx) |cx| {
            c.sqlite3_progress_handler(self.db, 100, progressCallback, @ptrCast(@constCast(cx)));
            self.active_progress_ctx = cx;
        }
        return saved;
    }

    fn restoreProgressHandler(self: *SQLiteDriver, saved: ?*const driver.ExecutionContext) void {
        if (self.active_progress_ctx == saved) return;
        if (saved) |prev| {
            c.sqlite3_progress_handler(self.db, 100, progressCallback, @ptrCast(@constCast(prev)));
        } else {
            c.sqlite3_progress_handler(self.db, 0, null, null);
        }
        self.active_progress_ctx = saved;
    }

    fn progressCallback(ctx: ?*anyopaque) callconv(.c) c_int {
        const ec: *const driver.ExecutionContext = @ptrCast(@alignCast(ctx.?));
        if (ec.remainingMs()) |ms| {
            if (ms == 0) return 1; // interrupt
        }
        return 0;
    }

    pub fn exec(self: *SQLiteDriver, sql: []const u8, args: []const Value) !driver.Result {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.execInner(null, sql, args);
    }

    /// Body of exec; assumes `self.mutex` is already held by this thread.
    fn execInner(self: *SQLiteDriver, ctx: ?*const driver.ExecutionContext, sql: []const u8, args: []const Value) !driver.Result {
        if (ctx) |cx| {
            if (cx.remainingMs()) |ms| {
                if (ms == 0) return error.SqliteInterrupt;
            }
        }
        self.session_dirty = true;
        var saved_busy: c_int = undefined;
        self.applyDeadline(ctx, &saved_busy);
        const saved_progress = self.pushProgressHandler(ctx);
        defer {
            if (ctx != null) {
                self.restoreProgressHandler(saved_progress);
            }
            self.restoreDeadline(saved_busy);
        }

        // DDL invalidates cached prepared statements.
        if (self.cache) |*cached| {
            if (cache.isDDL(sql)) {
                cached.evictAll({}, finalizeStmt);
            }
        }

        var owns_stmt = true;
        const stmt = if (self.cache) |*cached| blk: {
            const p = try cached.getOrPrepare(sql, self.db, prepareStmt, {}, finalizeStmt);
            owns_stmt = !p.cached;
            break :blk p.stmt;
        } else blk: {
            if (sql.len > std.math.maxInt(c_int)) return error.SqlitePrepareFailed;
            var out: ?*c.sqlite3_stmt = null;
            const rc = c.sqlite3_prepare_v2(self.db, @ptrCast(sql.ptr), @intCast(sql.len), @ptrCast(&out), null);
            if (rc != c.SQLITE_OK or out == null) {
                logSqliteError(self.db, "prepare");
                return error.SqlitePrepareFailed;
            }
            break :blk out.?;
        };
        defer {
            if (owns_stmt) {
                _ = c.sqlite3_finalize(stmt);
            } else {
                // Always reset and clear bindings on cached statements so a
                // statement that stopped at SQLITE_ROW (e.g. RETURNING/SELECT
                // through exec) or errored does not hold an open read lock on
                // tables or retain SQLITE_STATIC pointers to caller buffers.
                _ = c.sqlite3_reset(stmt);
                _ = c.sqlite3_clear_bindings(stmt);
            }
        }

        // Reset before rebinding (needed when stmt came from cache).
        _ = c.sqlite3_reset(stmt);
        _ = c.sqlite3_clear_bindings(stmt);
        try bindArgs(stmt, args, false);
        const step_rc = c.sqlite3_step(stmt);
        if (step_rc != c.SQLITE_DONE and step_rc != c.SQLITE_ROW) {
            logSqliteError(self.db, "exec");
            // Extended codes share the low byte; mask it off so
            // `sqlite3_extended_result_codes(db, 1)` still matches the primary
            // codes for INTERRUPT, BUSY/LOCKED, and CONSTRAINT.
            const primary_rc = step_rc & 0xff;
            if (primary_rc == c.SQLITE_INTERRUPT) return error.SqliteInterrupt;
            // SQLITE_BUSY/LOCKED surface only after sqlite3_busy_timeout gives
            // up, so map them to the retryable lock-timeout classification.
            if (primary_rc == c.SQLITE_BUSY or primary_rc == c.SQLITE_LOCKED) return error.LockTimeout;
            if (primary_rc == c.SQLITE_CONSTRAINT) return toDriverError(sqliteErrnoToDriver(self.db, error.ExecFailed));
            return error.SqliteExecFailed;
        }
        // A statement that stopped on SQLITE_ROW has not finished emitting rows,
        // and SQLite settles the counter only when the statement runs to
        // completion — so at this point it is still the previous DML's count.
        // (`exec` deliberately steps once, so this is not a rare shape: measured
        // with `INSERT ... VALUES (…) RETURNING id` stepped once, the row is
        // inserted and `sqlite3_changes` still says 0; the same statement
        // stepped to SQLITE_DONE says 1.)
        const counts_rows = step_rc == c.SQLITE_DONE and statementReportsRowCount(sql, stmt);
        const changes: usize = if (counts_rows) @intCast(c.sqlite3_changes(self.db)) else 0;
        const first_kw = cache.firstKeyword(sql);
        const is_insert = std.ascii.eqlIgnoreCase(first_kw, "insert") or std.ascii.eqlIgnoreCase(first_kw, "replace");
        return driver.Result{
            .rows_affected = changes,
            .last_insert_id = if (counts_rows and changes > 0 and is_insert) c.sqlite3_last_insert_rowid(self.db) else null,
            .rows_affected_known = counts_rows,
        };
    }

    /// Whether `sqlite3_changes` holds *this* statement's row count.
    ///
    /// It answers for the most recent INSERT / UPDATE / DELETE that ran on the
    /// connection to completion, and nothing else resets it — so after anything
    /// else it still holds the previous DML's count and reporting it would
    /// answer a question about a different statement. (Measured: insert 3 rows,
    /// step a `SELECT` → `sqlite3_changes` still says 3.)
    ///
    /// Three conditions have to hold, because SQLite's own signal covers only
    /// part of the cases:
    ///
    ///   * the statement must have run to completion (`SQLITE_DONE`, checked by
    ///     the caller). A statement still emitting rows has not settled the
    ///     counter yet, which is why a `RETURNING` DML through `exec` — one step
    ///     only — has no count to report.
    ///   * `sqlite3_stmt_readonly` must be 0. A read-only statement cannot be
    ///     the DML the counter is about. Measured 1 for `SELECT`, `EXPLAIN`,
    ///     `VALUES`, `WITH ... SELECT`, a reading PRAGMA, `BEGIN`/`COMMIT`/
    ///     `SAVEPOINT`/`RELEASE` and `PRAGMA foreign_keys = ON`; measured 0 for
    ///     INSERT / UPDATE / DELETE (including the `... RETURNING` forms).
    ///   * the statement must not be one of the writable statements that are
    ///     not DML — see `writesWithoutReportingChanges`.
    fn statementReportsRowCount(sql: []const u8, stmt: *c.sqlite3_stmt) bool {
        return c.sqlite3_stmt_readonly(stmt) == 0 and !writesWithoutReportingChanges(sql);
    }

    /// The statements SQLite performs without reporting a change count (DDL and
    /// maintenance). Compared case-insensitively: SQL arrives in every case.
    const not_dml_keywords = std.StaticStringMapWithEql(void, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
        .{ "create", {} },
        .{ "alter", {} },
        .{ "drop", {} },
        .{ "analyze", {} },
        .{ "vacuum", {} },
        .{ "pragma", {} },
        .{ "reindex", {} },
    });

    /// The writable statements that are *not* INSERT / UPDATE / DELETE, and so
    /// never set `sqlite3_changes`.
    ///
    /// `sqlite3_stmt_readonly` reports 0 (not read-only) for every one of these,
    /// which is why the read-only check alone is not enough: a `CREATE INDEX`
    /// that runs right after an INSERT leaves the counter at that INSERT's count,
    /// and the driver used to hand that number back as the DDL's own.
    ///
    /// Every entry was measured on SQLite 3.x, after an INSERT that changed 3
    /// rows, and left the counter at 3: `CREATE`, `ALTER`, `DROP`, `ANALYZE`,
    /// `VACUUM`, `REINDEX` (the one entry in the list that reports *read-only* —
    /// kept because the keyword, not the report, is what makes it safe to list)
    /// and a writing PRAGMA. PRAGMA covers both forms deliberately: a reading
    /// PRAGMA is already caught by the read-only check, but not every reading
    /// form reports read-only (`PRAGMA journal_mode` does not), and no PRAGMA
    /// sets the counter either way.
    ///
    /// The list is a blacklist on purpose: an unrecognised statement keeps the
    /// count it had, so the change can only ever remove a number that was never
    /// this statement's. A statement whose first token is not a keyword — a
    /// leading comment, say — is therefore unrecognised and keeps the old
    /// answer; the driver's own DDL never looks like that, and reading past
    /// comments is not worth a SQL lexer here.
    fn writesWithoutReportingChanges(sql: []const u8) bool {
        return not_dml_keywords.has(cache.firstKeyword(sql));
    }

    pub fn query(self: *SQLiteDriver, query_sql: []const u8, args: []const Value) !driver.Rows {
        self.mutex.lock();
        errdefer self.mutex.unlock();
        return self.queryInner(null, query_sql, args);
    }

    /// Body of query; assumes `self.mutex` is already held by this thread.
    /// On success the lock ownership transfers to the returned Rows, whose
    /// deinit() restores the deadline/progress handler and unlocks.
    fn queryInner(self: *SQLiteDriver, ctx: ?*const driver.ExecutionContext, query_sql: []const u8, args: []const Value) !driver.Rows {
        self.session_dirty = true;
        var saved_busy: c_int = undefined;
        self.applyDeadline(ctx, &saved_busy);
        errdefer self.restoreDeadline(saved_busy);

        var cache_slot: ?usize = null;
        const stmt = if (self.cache) |*cached| blk: {
            const t = try cached.takeOrPrepare(query_sql, self.db, prepareStmtQuery, {}, finalizeStmt);
            cache_slot = t.slot;
            break :blk t.stmt;
        } else blk: {
            if (query_sql.len > std.math.maxInt(c_int)) return error.SqlitePrepareFailed;
            var out: ?*c.sqlite3_stmt = null;
            const rc = c.sqlite3_prepare_v2(
                self.db,
                @ptrCast(query_sql.ptr),
                @intCast(query_sql.len),
                @ptrCast(&out),
                null,
            );
            if (rc != c.SQLITE_OK or out == null) {
                logSqliteError(self.db, "prepare query");
                return error.SqlitePrepareFailed;
            }
            break :blk out.?;
        };
        // Failure before the Rows iterator takes ownership: a statement held
        // on a taken slot goes back to the cache (reset first, the way
        // `SQLiteRows.deinit` returns it) instead of being finalized beneath
        // an entry that still points at it and keeps the slot reserved — that
        // burned one slot per distinct SQL that hit and failed, until the
        // connection's prepare cache stopped answering. A caller-owned handle
        // (oversized SQL or no evictable slot) is finalized.
        errdefer {
            if (self.cache) |*cached| {
                _ = c.sqlite3_reset(stmt);
                _ = c.sqlite3_clear_bindings(stmt);
                cached.releaseTaken(cache_slot, stmt, {}, finalizeStmt);
            } else {
                _ = c.sqlite3_finalize(stmt);
            }
        }

        // Reset before rebinding (needed when stmt came from cache).
        _ = c.sqlite3_reset(stmt);
        _ = c.sqlite3_clear_bindings(stmt);
        // Lazy Rows are stepped after query() returns, so text/blob arguments
        // must be copied (SQLITE_TRANSIENT) in case the caller frees or reuses
        // its argument buffers before calling rows.next().
        try bindArgs(stmt, args, true);

        const rows_ptr = try self.allocator.create(SQLiteRows);
        errdefer self.allocator.destroy(rows_ptr);
        rows_ptr.* = SQLiteRows{
            .stmt = stmt,
            .allocator = self.allocator,
            .done = false,
            .cache = if (cache_slot != null) &self.cache.? else null,
            .cache_slot = cache_slot,
            .driver = self,
            .saved_busy = saved_busy,
            .saved_progress = self.active_progress_ctx,
            .exec_ctx = if (ctx) |cx| cx.* else null,
        };
        // Register the progress handler against the heap-owned `rows_ptr.exec_ctx`
        // rather than the caller's `ctx` pointer: `SQLiteRows` steps lazily after
        // `queryCtx` returns, and callers like `ConnPool.driverQuery` pass a
        // stack-local merged context that is destroyed as soon as `queryCtx` returns.
        if (rows_ptr.exec_ctx != null) {
            _ = self.pushProgressHandler(&rows_ptr.exec_ctx.?);
        }

        return driver.Rows{
            .ptr = rows_ptr,
            .vtable = &SQLiteRows.vtable,
        };
    }

    pub fn beginTx(self: *SQLiteDriver) !driver.Tx {
        self.mutex.lock();
        errdefer self.mutex.unlock();
        self.session_dirty = true;
        const tx_ptr = try self.allocator.create(SQLiteTx);
        errdefer self.allocator.destroy(tx_ptr);
        tx_ptr.* = SQLiteTx{
            .driver = self,
            .state = .active,
        };
        _ = try self.execInner(null, "BEGIN", &.{});
        return driver.Tx{
            .inner = self.asDriver(),
            .commitFn = struct {
                fn f(ptr: *anyopaque) driver.Error!void {
                    const self_ptr: *SQLiteTx = @ptrCast(@alignCast(ptr));
                    return self_ptr.commit() catch |err| return toDriverError(err);
                }
            }.f,
            .rollbackFn = struct {
                fn f(ptr: *anyopaque) driver.Error!void {
                    const self_ptr: *SQLiteTx = @ptrCast(@alignCast(ptr));
                    return self_ptr.rollback() catch |err| return toDriverError(err);
                }
            }.f,
            .deinitFn = struct {
                fn f(ptr: *anyopaque) void {
                    const self_ptr: *SQLiteTx = @ptrCast(@alignCast(ptr));
                    self_ptr.deinit();
                }
            }.f,
            .savepointFn = struct {
                fn f(ptr: *anyopaque, name: []const u8) driver.Error!void {
                    const tx: *SQLiteTx = @ptrCast(@alignCast(ptr));
                    if (tx.state != .active) return error.TxFailed;
                    return execSavepointStmt(tx.driver, "SAVEPOINT", name) catch |err| return toDriverError(err);
                }
            }.f,
            .savepointRollbackFn = struct {
                fn f(ptr: *anyopaque, name: []const u8) driver.Error!void {
                    const tx: *SQLiteTx = @ptrCast(@alignCast(ptr));
                    if (tx.state != .active) return error.TxFailed;
                    return execSavepointStmt(tx.driver, "ROLLBACK TO", name) catch |err| return toDriverError(err);
                }
            }.f,
            .savepointReleaseFn = struct {
                fn f(ptr: *anyopaque, name: []const u8) driver.Error!void {
                    const tx: *SQLiteTx = @ptrCast(@alignCast(ptr));
                    if (tx.state != .active) return error.TxFailed;
                    return execSavepointStmt(tx.driver, "RELEASE", name) catch |err| return toDriverError(err);
                }
            }.f,
            .ptr = tx_ptr,
        };
    }

    /// Open a nested savepoint on an already-active transaction.
    pub fn beginSavepoint(self: *SQLiteDriver, name: []const u8) !driver.Tx {
        try sql_ident.validateIdent(name);
        // Allocate handle + name before emitting SAVEPOINT so an OOM cannot
        // leave an orphan savepoint open on the connection (matching beginTx).
        const sp = try self.allocator.create(SQLiteSavepoint);
        errdefer self.allocator.destroy(sp);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        try execSavepointStmt(self, "SAVEPOINT", owned_name);
        sp.* = .{
            .driver = self,
            .name = owned_name,
            .active = true,
        };
        return driver.Tx{
            .inner = self.asDriver(),
            .commitFn = struct {
                fn f(ptr: *anyopaque) driver.Error!void {
                    const s: *SQLiteSavepoint = @ptrCast(@alignCast(ptr));
                    return s.commit() catch |err| return toDriverError(err);
                }
            }.f,
            .rollbackFn = struct {
                fn f(ptr: *anyopaque) driver.Error!void {
                    const s: *SQLiteSavepoint = @ptrCast(@alignCast(ptr));
                    return s.rollback() catch |err| return toDriverError(err);
                }
            }.f,
            .deinitFn = struct {
                fn f(ptr: *anyopaque) void {
                    const s: *SQLiteSavepoint = @ptrCast(@alignCast(ptr));
                    s.deinit();
                }
            }.f,
            .ptr = sp,
        };
    }

    pub fn ping(self: *SQLiteDriver) !void {
        // Health checks must not mark the session dirty: a pool borrow that
        // only pings has nothing to reset, and the borrow/release benchmark
        // would otherwise pay a catalog round trip on every release.
        self.mutex.lock();
        defer self.mutex.unlock();
        var stmt: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(self.db, "SELECT 1", -1, @ptrCast(&stmt), null);
        if (rc != c.SQLITE_OK or stmt == null) {
            logSqliteError(self.db, "ping");
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);
        const step = c.sqlite3_step(stmt.?);
        if (step != c.SQLITE_ROW and step != c.SQLITE_DONE) {
            logSqliteError(self.db, "ping");
            return error.SqliteExecFailed;
        }
    }

    /// Returns true if a transaction is currently active on this connection.
    /// SQLite is in autocommit mode when not inside an explicit transaction.
    pub fn inTransaction(self: *SQLiteDriver) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return c.sqlite3_get_autocommit(self.db) == 0;
    }

    pub fn asDriver(self: *SQLiteDriver) driver.Driver {
        return driver.Driver{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    /// Prepare `sql` without ever binding or stepping it: SQLite resolves
    /// tables and columns in `sqlite3_prepare_v2`, so this is where a broken
    /// statement is found — and nothing is executed either way. `args` is used
    /// only for the parameter-count check (same shape as MySQL/`PQprepare`:
    /// prepare-and-discard, no bind). A previous `bindArgs(…) catch {}` that
    /// still answered `.ok` on `SqliteBindFailed` is what this deliberately
    /// does not restore — a silent bind failure made a check look green.
    ///
    /// Not logged, unlike the exec path: a statement that fails to prepare is
    /// the expected outcome of a check, not a fault (the same reason the
    /// drivers keep `QueryTimeout` and constraint violations quiet). The text
    /// is handed to the caller in `out.message`.
    pub fn prepareCheck(self: *SQLiteDriver, allocator: std.mem.Allocator, sql: []const u8, args: []const Value, out: *driver.CheckReport) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (sql.len > std.math.maxInt(c_int)) return error.SqlitePrepareFailed;
        var stmt: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(self.db, @ptrCast(sql.ptr), @intCast(sql.len), @ptrCast(&stmt), null);
        if (rc != c.SQLITE_OK or stmt == null) {
            const msg = std.mem.span(c.sqlite3_errmsg(self.db));
            out.* = .{
                .kind = .prepare_failed,
                .native_code = c.sqlite3_extended_errcode(self.db),
                .message = try allocator.dupe(u8, msg),
            };
            return;
        }
        defer _ = c.sqlite3_finalize(stmt);
        const prepared = stmt.?;

        // SQLite does not insist that every parameter is bound and ignores
        // bindings past the last one, so the count is compared here — where a
        // mismatch is still attributable to the caller. Binding itself is left
        // to `exec`/`query` (fail-loud via `bindArgs`); the check only asks
        // whether the statement prepares and takes `args.len` slots.
        const n_params: usize = @intCast(c.sqlite3_bind_parameter_count(prepared));
        if (n_params != args.len) {
            out.* = .{ .kind = .param_mismatch, .param_count = n_params };
            return;
        }
        out.* = .{ .kind = .ok, .param_count = n_params };
    }

    const vtable = driver.Driver.VTable{
        .exec = struct {
            fn f(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext, q: []const u8, a: []const Value) driver.Error!driver.Result {
                const self_ptr: *SQLiteDriver = @ptrCast(@alignCast(ptr));
                self_ptr.mutex.lock();
                defer self_ptr.mutex.unlock();
                return self_ptr.execInner(ctx, q, a) catch |err| return toDriverError(err);
            }
        }.f,
        .query = struct {
            fn f(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext, q: []const u8, a: []const Value) driver.Error!driver.Rows {
                const self_ptr: *SQLiteDriver = @ptrCast(@alignCast(ptr));
                self_ptr.mutex.lock();
                errdefer self_ptr.mutex.unlock();
                // 成功路径锁所有权随 Rows 转移（deinit 时释放）。
                return self_ptr.queryInner(ctx, q, a) catch |err| return toDriverError(err);
            }
        }.f,
        .prepareCheck = struct {
            fn f(ptr: *anyopaque, allocator: std.mem.Allocator, q: []const u8, a: []const Value, out: *driver.CheckReport) driver.Error!void {
                const self_ptr: *SQLiteDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.prepareCheck(allocator, q, a, out) catch |err| return toDriverError(err);
            }
        }.f,
        .beginTx = struct {
            fn f(ptr: *anyopaque) driver.Error!driver.Tx {
                const self_ptr: *SQLiteDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.beginTx() catch |err| return toDriverError(err);
            }
        }.f,
        .close = struct {
            fn f(ptr: *anyopaque) void {
                const self_ptr: *SQLiteDriver = @ptrCast(@alignCast(ptr));
                self_ptr.close();
            }
        }.f,
        .dialect = struct {
            fn f(_: *anyopaque) Dialect {
                return Dialect.sqlite;
            }
        }.f,
        .ping = struct {
            fn f(ptr: *anyopaque) driver.Error!void {
                const self_ptr: *SQLiteDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.ping() catch |err| return toDriverError(err);
            }
        }.f,
        .inTransaction = struct {
            fn f(ptr: *anyopaque) bool {
                const self_ptr: *SQLiteDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.inTransaction();
            }
        }.f,
        .beginSavepoint = struct {
            fn f(ptr: *anyopaque, name: []const u8) driver.Error!driver.Tx {
                const self_ptr: *SQLiteDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.beginSavepoint(name) catch |err| return toDriverError(err);
            }
        }.f,
    };
};

/// Map a sqlite3_step error to a driver.Error, classifying the extended
/// constraint codes (sqlite3_step returns the primary code; the extended
/// code — SQLITE_CONSTRAINT_UNIQUE etc — comes from extended_errcode).
fn sqliteErrnoToDriver(db: *c.sqlite3, fallback: driver.Error) driver.Error {
    return switch (c.sqlite3_extended_errcode(db)) {
        1555, 2067, 2579 => error.UniqueViolation, // SQLITE_CONSTRAINT_{PRIMARYKEY,UNIQUE,ROWID}
        1299 => error.NotNullViolation, // SQLITE_CONSTRAINT_NOTNULL
        787 => error.ForeignKeyViolation, // SQLITE_CONSTRAINT_FOREIGNKEY
        else => fallback,
    };
}

fn execSavepointStmt(d: *SQLiteDriver, stmt: []const u8, name: []const u8) !void {
    try sql_ident.validateIdent(name);
    const sql = try d.allocator.print("{s} \"{s}\"", .{ stmt, name });
    defer d.allocator.free(sql);
    _ = try d.exec(sql, &.{});
}

const SQLiteSavepoint = struct {
    driver: *SQLiteDriver,
    name: []u8,
    active: bool,

    fn commit(self: *SQLiteSavepoint) !void {
        if (!self.active) return error.TxNotActive;
        try execSavepointStmt(self.driver, "RELEASE", self.name);
        self.active = false;
    }

    fn rollback(self: *SQLiteSavepoint) !void {
        if (!self.active) return;
        try execSavepointStmt(self.driver, "ROLLBACK TO", self.name);
        try execSavepointStmt(self.driver, "RELEASE", self.name);
        self.active = false;
    }

    fn deinit(self: *SQLiteSavepoint) void {
        // Same stance as MySQL/PostgreSQL: a stuck savepoint must not be silent.
        self.rollback() catch |err| {
            zent_log.warn("sqlite savepoint deinit: rollback failed ({s})", .{@errorName(err)});
        };
        self.driver.allocator.free(self.name);
        self.driver.allocator.destroy(self);
    }
};

const SQLiteTx = struct {
    driver: *SQLiteDriver,
    state: enum { active, committed, rolled_back },

    fn commit(self: *SQLiteTx) !void {
        if (self.state != .active) return error.TxNotActive;
        _ = try self.driver.execInner(null, "COMMIT", &.{});
        self.state = .committed;
        self.driver.mutex.unlock();
    }

    fn rollback(self: *SQLiteTx) !void {
        if (self.state != .active) return;
        // Propagate like MySQL/PostgreSQL. Marking `.rolled_back` / unlocking
        // after a swallowed failure left callers thinking the transaction was
        // gone while the connection was still inside it.
        _ = try self.driver.execInner(null, "ROLLBACK", &.{});
        self.state = .rolled_back;
        self.driver.mutex.unlock();
    }

    fn deinit(self: *SQLiteTx) void {
        if (self.state == .active) {
            zent_log.warn("sqlite tx deinit without commit/rollback; rolling back", .{});
            if (self.driver.execInner(null, "ROLLBACK", &.{})) |_| {
                self.state = .rolled_back;
            } else |err| {
                zent_log.warn("sqlite tx deinit: rollback failed ({s})", .{@errorName(err)});
            }
            // Unlock either way: holding the driver mutex across destroy would
            // deadlock the next borrower. A failed ROLLBACK is the warn above
            // (MySQL keeps `in_tx` so the pool drops the conn; SQLite has no
            // equivalent flag, so the warn is the signal).
            self.driver.mutex.unlock();
        }
        self.driver.allocator.destroy(self);
    }
};

const SQLiteRows = struct {
    stmt: *c.sqlite3_stmt,
    allocator: std.mem.Allocator,
    done: bool,
    next_error: ?driver.Error = null,
    cache: ?*cache.PreparedCache(16, *c.sqlite3_stmt) = null,
    cache_slot: ?usize = null,
    /// Lock ownership transferred from queryInner; deinit restores the
    /// deadline/progress handler and releases the driver mutex.
    driver: *SQLiteDriver,
    saved_busy: c_int,
    saved_progress: ?*const driver.ExecutionContext,
    /// Heap-stable copy of the caller's `ExecutionContext` for `progressCallback`.
    exec_ctx: ?driver.ExecutionContext = null,

    const vtable = driver.Rows.VTable{
        .next = next,
        .deinit = deinit,
        .nextError = nextErrorFn,
    };

    fn nextErrorFn(ptr: *anyopaque) ?driver.Error {
        const self: *SQLiteRows = @ptrCast(@alignCast(ptr));
        return self.next_error;
    }

    fn next(ptr: *anyopaque) ?driver.Row {
        const self: *SQLiteRows = @ptrCast(@alignCast(ptr));
        if (self.done) return null;
        if (self.exec_ctx) |*cx| {
            if (cx.remainingMs()) |ms| {
                if (ms == 0) {
                    self.done = true;
                    self.next_error = error.QueryTimeout;
                    return null;
                }
            }
        }
        const rc = c.sqlite3_step(self.stmt);
        if (rc == c.SQLITE_DONE) {
            self.done = true;
            return null;
        }
        if (rc != c.SQLITE_ROW) {
            // A step error (e.g. a NOT NULL/UNIQUE constraint hit mid-INSERT
            // ... RETURNING) must be surfaced via nextError, not swallowed as
            // "no more rows" (which used to surface as error.NotFound).
            self.done = true;
            const primary_rc = rc & 0xff;
            if (primary_rc == c.SQLITE_INTERRUPT) {
                self.next_error = error.QueryTimeout;
            } else if (primary_rc == c.SQLITE_BUSY or primary_rc == c.SQLITE_LOCKED) {
                self.next_error = error.LockTimeout;
            } else if (primary_rc == c.SQLITE_CONSTRAINT) {
                // The extended code names the constraint; without a handle to
                // read it from the failure is still a failure.
                const db = c.sqlite3_db_handle(self.stmt) orelse {
                    self.next_error = error.ExecFailed;
                    return null;
                };
                self.next_error = sqliteErrnoToDriver(db, error.ExecFailed);
            } else {
                // Everything else — SQLITE_FULL, SQLITE_IOERR, SQLITE_MISMATCH,
                // SQLITE_TOOBIG, SQLITE_INTERRUPT — is a step failure too.
                // Leaving `next_error` null announced a clean end of results,
                // which is how a failed query came back as a short (or empty)
                // page for a caller that only checks `next()`.
                self.next_error = error.ExecFailed;
            }
            return null;
        }
        return driver.Row{
            .ptr = self,
            .vtable = &row_vtable,
        };
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *SQLiteRows = @ptrCast(@alignCast(ptr));
        if (self.cache_slot) |slot| {
            _ = c.sqlite3_reset(self.stmt);
            _ = c.sqlite3_clear_bindings(self.stmt);
            self.cache.?.returnStmt(slot, self.stmt, {}, struct {
                fn f(_: anytype, s: *c.sqlite3_stmt) void {
                    _ = c.sqlite3_finalize(s);
                }
            }.f);
        } else {
            _ = c.sqlite3_finalize(self.stmt);
        }
        if (self.exec_ctx != null) {
            self.driver.restoreProgressHandler(self.saved_progress);
        }
        self.driver.restoreDeadline(self.saved_busy);
        self.driver.mutex.unlock();
        const alloc = self.allocator;
        alloc.destroy(self);
    }

    const row_vtable = driver.Row.VTable{
        .columnCount = columnCount,
        .columnName = columnName,
        .getBool = getBool,
        .getInt = getInt,
        .getFloat = getFloat,
        .getText = getText,
        .getBlob = getBlob,
        .isNull = isNull,
        .columnType = columnType,
    };

    fn columnCount(ptr: *anyopaque) usize {
        const self: *SQLiteRows = @ptrCast(@alignCast(ptr));
        return @intCast(c.sqlite3_column_count(self.stmt));
    }

    fn columnName(ptr: *anyopaque, index: usize) []const u8 {
        const self: *SQLiteRows = @ptrCast(@alignCast(ptr));
        const name = c.sqlite3_column_name(self.stmt, @intCast(index));
        if (name == null) return "";
        return std.mem.span(name);
    }

    fn columnType(ptr: *anyopaque, index: usize) driver.ColumnType {
        const self: *SQLiteRows = @ptrCast(@alignCast(ptr));
        const count = c.sqlite3_column_count(self.stmt);
        if (count <= 0 or index >= @as(usize, @intCast(count))) return .unknown;
        return switch (c.sqlite3_column_type(self.stmt, @intCast(index))) {
            c.SQLITE_NULL => .null,
            c.SQLITE_INTEGER => .int,
            c.SQLITE_FLOAT => .float,
            c.SQLITE_TEXT => .text,
            c.SQLITE_BLOB => .blob,
            else => .unknown,
        };
    }

    fn getBool(ptr: *anyopaque, index: usize) ?bool {
        const self: *SQLiteRows = @ptrCast(@alignCast(ptr));
        if (c.sqlite3_column_type(self.stmt, @intCast(index)) == c.SQLITE_NULL) return null;
        return c.sqlite3_column_int64(self.stmt, @intCast(index)) != 0;
    }

    fn getInt(ptr: *anyopaque, index: usize) ?i64 {
        const self: *SQLiteRows = @ptrCast(@alignCast(ptr));
        const idx: c_int = @intCast(index);
        if (c.sqlite3_column_type(self.stmt, idx) == c.SQLITE_NULL) return null;
        if (self.driver.strict_numeric_text) {
            if (self.textForStrictParse(idx)) |text| return parseStrictInt64(text);
        }
        return c.sqlite3_column_int64(self.stmt, idx);
    }

    fn getFloat(ptr: *anyopaque, index: usize) ?f64 {
        const self: *SQLiteRows = @ptrCast(@alignCast(ptr));
        const idx: c_int = @intCast(index);
        if (c.sqlite3_column_type(self.stmt, idx) == c.SQLITE_NULL) return null;
        if (self.driver.strict_numeric_text) {
            if (self.textForStrictParse(idx)) |text| return parseStrictFloat64(text);
        }
        return c.sqlite3_column_double(self.stmt, idx);
    }

    /// The column's value as text when `strict_numeric_text` should parse it
    /// rather than let the C API convert, or null when the coercing read is the
    /// right one.
    ///
    /// Both halves are needed. The value's storage class must be text — a
    /// numeric value needs no parse and must not be turned into a string round
    /// trip — and the column's declared type must have SQLite's TEXT affinity,
    /// which is what makes the stored bytes text in the first place. A result
    /// column that is an expression carries no declared type
    /// (`sqlite3_column_decltype` answers null), so a query that computes a value
    /// keeps the historical coercion; the columns a scan reads are the table's
    /// own, and those carry it.
    fn textForStrictParse(self: *SQLiteRows, idx: c_int) ?[]const u8 {
        if (c.sqlite3_column_type(self.stmt, idx) != c.SQLITE_TEXT) return null;
        const decl = c.sqlite3_column_decltype(self.stmt, idx) orelse return null;
        if (!hasTextAffinity(std.mem.span(decl))) return null;
        const text = c.sqlite3_column_text(self.stmt, idx) orelse return null;
        const len = c.sqlite3_column_bytes(self.stmt, idx);
        return text[0..@intCast(len)];
    }

    fn getText(ptr: *anyopaque, index: usize) ?[]const u8 {
        const self: *SQLiteRows = @ptrCast(@alignCast(ptr));
        if (c.sqlite3_column_type(self.stmt, @intCast(index)) == c.SQLITE_NULL) return null;
        const text = c.sqlite3_column_text(self.stmt, @intCast(index));
        const len = c.sqlite3_column_bytes(self.stmt, @intCast(index));
        if (len == 0) return "";
        if (text == null or len < 0) return null;
        return text[0..@intCast(len)];
    }

    fn getBlob(ptr: *anyopaque, index: usize) ?[]const u8 {
        const self: *SQLiteRows = @ptrCast(@alignCast(ptr));
        if (c.sqlite3_column_type(self.stmt, @intCast(index)) == c.SQLITE_NULL) return null;
        const blob = c.sqlite3_column_blob(self.stmt, @intCast(index));
        const len = c.sqlite3_column_bytes(self.stmt, @intCast(index));
        // SQLite's C API returns a NULL pointer for a zero-length non-NULL BLOB
        // (`X''`); returning `&.{}` preserves the distinction from SQL NULL.
        if (len == 0) return "";
        if (blob == null or len < 0) return null;
        const ptr_u8: [*]const u8 = @ptrCast(blob);
        return ptr_u8[0..@intCast(len)];
    }

    fn isNull(ptr: *anyopaque, index: usize) bool {
        const self: *SQLiteRows = @ptrCast(@alignCast(ptr));
        return c.sqlite3_column_type(self.stmt, @intCast(index)) == c.SQLITE_NULL;
    }
};

fn finalizeStmt(_: void, stmt: *c.sqlite3_stmt) void {
    _ = c.sqlite3_finalize(stmt);
}

/// ASCII whitespace `parseStrictInt64` / `parseStrictFloat64` trim off both
/// ends of a text value before parsing it.
///
/// PostgreSQL's `'  12  '::bigint` and MySQL's `CAST('  12  ' AS SIGNED)`
/// both accept the spaces, so a text column that was written with padding
/// must not become a null here — the strict mode exists to stop *silent*
/// coercion, not to be stricter than the dialects it is matching.
const numeric_text_whitespace = " \t\n\r\x0b\x0c";

/// Whether a declared column type has SQLite's TEXT affinity: its type name
/// contains "CHAR", "CLOB" or "TEXT", case-insensitively (the rule in §3.1 of
/// SQLite's datatype doc). `VARCHAR(255)` qualifies through "CHAR", so a column
/// declared with the MySQL spelling is parsed here too.
///
/// A declaration SQLite itself would give NUMERIC affinity — `DECIMAL`, say —
/// does **not** qualify, and a numeric read of it keeps the coercing behaviour:
/// SQLite stores such a value as a number, so the text the strict mode would
/// parse is not there to begin with. (`field.Decimal` is declared `TEXT` on
/// SQLite for exactly that reason, and `TEXT` is the shape this switches on.)
fn hasTextAffinity(declared: []const u8) bool {
    return std.ascii.findIgnoreCase(declared, "char") != null or
        std.ascii.findIgnoreCase(declared, "clob") != null or
        std.ascii.findIgnoreCase(declared, "text") != null;
}

/// Parse a text value as an i64 only if the whole (trimmed) string is one.
///
/// Deliberately stricter than `std.fmt.parseInt`, which ignores `_` digit
/// separators (`"1_2"` answers 12) — PostgreSQL and MySQL reject that as input,
/// so accepting it here would be a coercion of exactly the kind the strict mode
/// is turning off. A leading `+`/`-` is accepted; a decimal point, an exponent,
/// embedded whitespace, a trailing sign or an empty string are not; a value
/// outside i64 answers null rather than wrapping.
///
/// Null is the same answer PostgreSQL and MySQL give for a non-integer text
/// value, and it is what the scan layer turns into `error.TypeMismatch` (strict
/// scans) or the field's default (lenient scans).
fn parseStrictInt64(text: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, text, numeric_text_whitespace);
    if (trimmed.len == 0) return null;
    if (std.mem.indexOfScalar(u8, trimmed, '_') != null) return null;
    return std.fmt.parseInt(i64, trimmed, 10) catch null;
}

/// Parse a text value as an f64 only if the whole (trimmed) string is a number
/// — `std.fmt.parseFloat` already refuses trailing bytes (`"1abc"`), so the
/// only additions here are the surrounding-whitespace trim and the same `_`
/// rejection `parseStrictInt64` makes.
///
/// What `parseFloat` accepts is what this accepts: `inf`/`infinity`/`nan`
/// spellings (PostgreSQL's `float8` input takes them too, MySQL's does not) and
/// a magnitude too large for f64, which saturates to `inf` because `parseFloat`
/// reports no overflow error. A caller that must not see a non-finite value
/// checks `std.math.isFinite`.
fn parseStrictFloat64(text: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, text, numeric_text_whitespace);
    if (trimmed.len == 0) return null;
    if (std.mem.indexOfScalar(u8, trimmed, '_') != null) return null;
    return std.fmt.parseFloat(f64, trimmed) catch null;
}

/// Same-thread recursive mutex, so a transaction (or eager-load recursion)
/// can run nested statements while holding the driver lock. Blocking wait via
/// pthread mutex (std.Io.Mutex would need an Io this layer doesn't have, and
/// std.Thread.Futex no longer exists in this Zig).
///
/// Public because the same lock has to guard anything else that fronts one
/// SQLite connection: a `Driver` wrapper that fans out to a shared handle, or
/// the prepared-statement cache when it is driven directly. Re-implementing it
/// at those sites is how two locks that must be the same become two locks.
pub const RecursiveMutex = struct {
    inner: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    owner: std.atomic.Value(std.Thread.Id) = .init(0),
    recursion: usize = 0,

    pub fn lock(self: *RecursiveMutex) void {
        const tid = std.Thread.getCurrentId();
        // Only the owner thread ever mutates `recursion`; a live holder always
        // has a unique thread id, so a same-id hit means we are the holder.
        if (self.owner.load(.acquire) == tid) {
            self.recursion += 1;
            return;
        }
        _ = std.c.pthread_mutex_lock(&self.inner);
        self.owner.store(tid, .release);
        self.recursion = 1;
    }

    pub fn unlock(self: *RecursiveMutex) void {
        self.recursion -= 1;
        if (self.recursion != 0) return;
        self.owner.store(0, .release);
        _ = std.c.pthread_mutex_unlock(&self.inner);
    }
};

fn prepareStmt(db: *c.sqlite3, sql: []const u8) !*c.sqlite3_stmt {
    if (sql.len > std.math.maxInt(c_int)) return error.SqlitePrepareFailed;
    var out: ?*c.sqlite3_stmt = null;
    const rc = c.sqlite3_prepare_v2(db, @ptrCast(sql.ptr), @intCast(sql.len), @ptrCast(&out), null);
    if (rc != c.SQLITE_OK or out == null) {
        SQLiteDriver.logSqliteError(db, "prepare");
        return error.SqlitePrepareFailed;
    }
    return out.?;
}

fn prepareStmtQuery(db: *c.sqlite3, sql: []const u8) !*c.sqlite3_stmt {
    if (sql.len > std.math.maxInt(c_int)) return error.SqlitePrepareFailed;
    var out: ?*c.sqlite3_stmt = null;
    const rc = c.sqlite3_prepare_v2(db, @ptrCast(sql.ptr), @intCast(sql.len), @ptrCast(&out), null);
    if (rc != c.SQLITE_OK or out == null) {
        SQLiteDriver.logSqliteError(db, "prepare query");
        return error.SqlitePrepareFailed;
    }
    return out.?;
}

/// Bind `args` positionally to `stmt`, refusing both halves of a mismatch
/// instead of letting SQLite paper over them.
///
/// SQLite tolerates a wrong argument count in silence, and in both directions:
/// a binding past the last parameter only returns `SQLITE_RANGE` (the surplus
/// value disappears), and a parameter left unbound reads as NULL, so the
/// statement runs and answers a different question than the caller asked —
/// "the query returned nothing" months before anyone notices. Neither the
/// return codes nor the count were looked at before, so `error.ParamCountMismatch`
/// is new behavior for every caller of this driver.
///
/// The count rule is `sqlite3_bind_parameter_count(stmt) == args.len`, the same
/// one `prepareCheck` already applies to a statement it never executes — a
/// runtime path that disagreed with the diagnostic path would be worse than
/// either. What that number counts, and where the rule is only approximately
/// right:
///  - A repeated named parameter (`:x … :x`) is **one** slot, so `args.len`
///    counts it once too. Positional binding addresses slots in order of first
///    appearance; zent's builder emits only `?`, so named parameters here are a
///    compatibility path for raw SQL, not a claim that the driver resolves
///    names.
///  - An explicit index that leaves a gap reports the **highest** slot number:
///    `… WHERE a = ?5` alone answers 5, not 1. A positional list cannot address
///    slot 5 from position 1 anyway, so rejecting a 1-element list is the right
///    answer — but the error says "count mismatch" where "you used `?NNN`" would
///    be more precise. `?NNN` is not something the builder generates.
///  - A statement with no parameters (`bind_parameter_count == 0`) therefore
///    requires `args.len == 0` and is otherwise unaffected: DDL and argument-less
///    SELECTs pass exactly as before.
// `SQLITE_TRANSIENT` is `((void(*)(void*))-1)` in C, which cannot be
// represented as an aligned Zig function pointer on architectures where
// function pointers require alignment (e.g. aarch64). Declaring the C entry
// points with `isize` for the destructor sentinel matches the C ABI register
// layout on every target without invoking UB or triggering alignment errors.
extern "c" fn sqlite3_bind_text(stmt: *c.sqlite3_stmt, idx: c_int, text: [*]const u8, len: c_int, destructor: isize) c_int;
extern "c" fn sqlite3_bind_blob(stmt: *c.sqlite3_stmt, idx: c_int, data: [*]const u8, len: c_int, destructor: isize) c_int;

const sqlite_static: isize = 0;
const sqlite_transient: isize = -1;

fn bindArgs(stmt: *c.sqlite3_stmt, args: []const Value, transient: bool) !void {
    if (args.len > std.math.maxInt(c_int)) {
        return error.SqliteBindFailed;
    }
    if (c.sqlite3_bind_parameter_count(stmt) != @as(c_int, @intCast(args.len))) {
        return error.SqliteParamCountMismatch;
    }
    const destructor: isize = if (transient) sqlite_transient else sqlite_static;
    const empty: [:0]const u8 = "";
    for (args, 0..) |arg, i| {
        const idx: c_int = @intCast(i + 1);
        const rc = switch (arg) {
            .null => c.sqlite3_bind_null(stmt, idx),
            .bool => |v| c.sqlite3_bind_int64(stmt, idx, if (v) 1 else 0),
            .int => |v| c.sqlite3_bind_int64(stmt, idx, v),
            .float => |v| c.sqlite3_bind_double(stmt, idx, v),
            .string => |v| blk: {
                if (v.len > std.math.maxInt(c_int)) return error.SqliteBindFailed;
                const ptr = if (v.len == 0) empty.ptr else v.ptr;
                break :blk sqlite3_bind_text(stmt, idx, ptr, @intCast(v.len), destructor);
            },
            .bytes => |v| blk: {
                if (v.len > std.math.maxInt(c_int)) return error.SqliteBindFailed;
                const ptr = if (v.len == 0) empty.ptr else v.ptr;
                break :blk sqlite3_bind_blob(stmt, idx, ptr, @intCast(v.len), destructor);
            },
        };
        if (rc != c.SQLITE_OK) {
            // `SQLITE_RANGE` cannot reach here (the count was just compared), so
            // what is left is a binding that genuinely failed — `SQLITE_NOMEM`,
            // or a value SQLite refuses to store.
            if (c.sqlite3_db_handle(stmt)) |db| SQLiteDriver.logSqliteError(db, "bind");
            return error.SqliteBindFailed;
        }
    }
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "SQLite driver basic operations" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Create table
    _ = try drv.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, age INTEGER)", &.{});

    // Insert
    const res = try drv.exec("INSERT INTO users (name, age) VALUES (?, ?)", &.{ .{ .string = "alice" }, .{ .int = 30 } });
    try std.testing.expectEqual(@as(usize, 1), res.rows_affected);
    try std.testing.expect(res.last_insert_id != null);

    // Query
    var rows = try drv.query("SELECT id, name, age FROM users WHERE age = ?", &.{.{ .int = 30 }});
    defer rows.deinit();

    const row = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(usize, 3), row.columnCount());
    try std.testing.expectEqualStrings("id", row.columnName(0));
    try std.testing.expectEqual(@as(i64, 1), row.getInt(0).?);
    try std.testing.expectEqualStrings("alice", row.getText(1).?);
    try std.testing.expectEqual(@as(i64, 30), row.getInt(2).?);

    // No more rows
    try std.testing.expect(rows.next() == null);
}

test "SQLite refuses a binding list the statement's parameter count does not fit" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const d = drv.asDriver();

    _ = try d.exec("CREATE TABLE t (a INTEGER, b INTEGER)", &.{});
    _ = try d.exec("INSERT INTO t (a, b) VALUES (?, ?)", &.{ .{ .int = 1 }, .{ .int = 2 } });

    // Too few: SQLite reads the missing parameter as NULL, so this used to run
    // and insert (3, NULL) rather than report anything.
    try std.testing.expectError(
        error.ParamCountMismatch,
        d.exec("INSERT INTO t (a, b) VALUES (?, ?)", &.{.{ .int = 3 }}),
    );
    // Too many: SQLITE_RANGE was discarded, so the surplus value vanished.
    try std.testing.expectError(
        error.ParamCountMismatch,
        d.exec("INSERT INTO t (a, b) VALUES (?, ?)", &.{ .{ .int = 3 }, .{ .int = 4 }, .{ .int = 5 } }),
    );
    // The query path is the one that used to answer a different question
    // quietly (no rows) instead of failing.
    try std.testing.expectError(
        error.ParamCountMismatch,
        d.query("SELECT a FROM t WHERE a = ? AND b = ?", &.{.{ .int = 1 }}),
    );
    // The direct (vtable-free) entry point refuses it as well; it reports the
    // driver's own error name, the way SqlitePrepareFailed does.
    try std.testing.expectError(
        error.SqliteParamCountMismatch,
        drv.query("SELECT a FROM t WHERE a = ? AND b = ?", &.{.{ .int = 1 }}),
    );

    // Neither rejected INSERT wrote anything.
    var rows = try d.query("SELECT COUNT(*) FROM t", &.{});
    defer rows.deinit();
    try std.testing.expectEqual(@as(i64, 1), rows.next().?.getInt(0).?);
}

test "SQLite: a failed bind returns the taken cache slot instead of stranding it" {
    // The query path checks the cached statement out for the lifetime of the
    // Rows iterator. A consumer that fails before any iterator exists (a bind
    // failure here, an allocation failure in general) used to finalize the
    // cache-owned handle and leave the slot marked taken: the entry stopped
    // answering lookups while staying invisible to eviction, so every
    // distinct SQL that hit the cache and failed burned one of the 16 slots
    // until the connection's prepare cache never hit again.
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    drv.cache = cache.PreparedCache(16, *c.sqlite3_stmt){};

    // Cache the statement through the exec path (`getOrPrepare` inserts it).
    _ = try drv.exec("SELECT ? UNION SELECT ?", &.{ .{ .int = 1 }, .{ .int = 2 } });
    try std.testing.expectEqual(@as(usize, 1), drv.cache.?.len);
    const cached_handle = drv.cache.?.stmts[0];

    // A bind failure on the cached SQL: the take already happened.
    try std.testing.expectError(
        error.SqliteParamCountMismatch,
        drv.query("SELECT ? UNION SELECT ?", &.{.{ .int = 1 }}),
    );

    // The slot is back: same length, no entry taken, handle not finalized.
    try std.testing.expectEqual(@as(usize, 1), drv.cache.?.len);
    for (drv.cache.?.taken[0..drv.cache.?.len]) |t| {
        try std.testing.expect(!t);
    }
    try std.testing.expect(drv.cache.?.stmts[0] == cached_handle);

    // The next query for the same SQL is a hit again — it takes this very
    // entry, answers from it, and gives the slot back through Rows.deinit.
    {
        var again = try drv.query("SELECT ? UNION SELECT ?", &.{ .{ .int = 3 }, .{ .int = 4 } });
        defer again.deinit();
        const row = again.next() orelse return error.NoRow;
        try std.testing.expectEqual(@as(i64, 3), row.getInt(0).?);
        try std.testing.expect(again.next() != null); // UNION pairs 3 with 4
        try std.testing.expect(again.next() == null);
    }
    // deinit returned the slot: same length, nothing taken, same handle.
    try std.testing.expectEqual(@as(usize, 1), drv.cache.?.len);
    for (drv.cache.?.taken[0..drv.cache.?.len]) |t| {
        try std.testing.expect(!t);
    }
    try std.testing.expect(drv.cache.?.stmts[0] == cached_handle);
}

test "SQLite: query() alone warms the prepare cache" {
    // The production SELECT path never calls exec(): takeOrPrepare must
    // insert on a cold miss, or every query finalizes and the next one
    // prepares again.
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    drv.cache = cache.PreparedCache(16, *c.sqlite3_stmt){};

    {
        var rows = try drv.query("SELECT 42", &.{});
        defer rows.deinit();
        try std.testing.expectEqual(@as(i64, 42), rows.next().?.getInt(0).?);
    }
    var st = drv.cacheStats().?;
    try std.testing.expectEqual(@as(usize, 1), st.misses);
    try std.testing.expectEqual(@as(usize, 1), st.prepares);
    try std.testing.expectEqual(@as(usize, 0), st.hits);
    try std.testing.expectEqual(@as(usize, 1), st.returned);
    try std.testing.expectEqual(@as(usize, 1), drv.cache.?.len);

    {
        var rows = try drv.query("SELECT 42", &.{});
        defer rows.deinit();
        try std.testing.expectEqual(@as(i64, 42), rows.next().?.getInt(0).?);
    }
    st = drv.cacheStats().?;
    try std.testing.expectEqual(@as(usize, 1), st.hits);
    try std.testing.expectEqual(@as(usize, 1), st.misses);
    try std.testing.expectEqual(@as(usize, 1), st.prepares);
    try std.testing.expectEqual(@as(usize, 2), st.returned);
}

test "SQLite: cacheStats reports the prepared-statement cache's counters" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // No cache attached — the default. `null` is the honest answer: no cache
    // means no lookups, not a cache that missed everything.
    try std.testing.expect(drv.cacheStats() == null);

    drv.cache = cache.PreparedCache(16, *c.sqlite3_stmt){};
    _ = try drv.exec("SELECT 1", &.{}); // cold miss, one prepare
    var st = drv.cacheStats().?;
    try std.testing.expectEqual(@as(usize, 0), st.hits);
    try std.testing.expectEqual(@as(usize, 1), st.misses);
    try std.testing.expectEqual(@as(usize, 1), st.prepares);

    _ = try drv.exec("SELECT 1", &.{}); // the same SQL: a hit
    st = drv.cacheStats().?;
    try std.testing.expectEqual(@as(usize, 1), st.hits);
    try std.testing.expectEqual(@as(usize, 1), st.prepares);

    // The query path checks the entry out (a hit) and `Rows.deinit` returns
    // it — the take and its return are visible from outside the driver, which
    // is the whole point of the accessor.
    {
        var rows = try drv.query("SELECT 1", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try std.testing.expectEqual(@as(i64, 1), row.getInt(0).?);
        try std.testing.expectEqual(@as(usize, 2), drv.cacheStats().?.hits);
    }
    st = drv.cacheStats().?;
    try std.testing.expectEqual(@as(usize, 2), st.hits);
    try std.testing.expectEqual(@as(usize, 1), st.returned);
    try std.testing.expectEqual(@as(usize, 0), st.stale_returns);
    // The snapshot is the cache's own numbers, not a second tally.
    try std.testing.expectEqual(drv.cache.?.stats(), st);
}

test "SQLite statements that take no parameters still run with no bindings" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const d = drv.asDriver();

    // DDL and an argument-free SELECT both report 0 parameters, and 0 bindings
    // has to stay the normal case for them.
    _ = try d.exec("CREATE TABLE t (a INTEGER)", &.{});
    _ = try d.exec("INSERT INTO t (a) VALUES (1)", &.{});
    var rows = try d.query("SELECT a FROM t", &.{});
    defer rows.deinit();
    try std.testing.expectEqual(@as(i64, 1), rows.next().?.getInt(0).?);
    try std.testing.expect(rows.next() == null);

    // A parameterless statement is a 0 == args.len comparison like any other,
    // so a binding it cannot use is refused rather than dropped.
    try std.testing.expectError(
        error.ParamCountMismatch,
        d.exec("INSERT INTO t (a) VALUES (1)", &.{.{ .int = 9 }}),
    );
    var count = try d.query("SELECT COUNT(*) FROM t", &.{});
    defer count.deinit();
    try std.testing.expectEqual(@as(i64, 1), count.next().?.getInt(0).?);
}

test "SQLite: opt-out keeps the historical TEXT→int coercion" {
    const allocator = std.testing.allocator;
    // Default is strict (null on "12.34"); this pins the opt-out that restores
    // sqlite3_column_int64's silent truncate — for consumers that still need it.
    var drv = try SQLiteDriver.openWithOptions(allocator, ":memory:", .{ .strict_numeric_text = false });
    defer drv.close();
    const d = drv.asDriver();

    _ = try d.exec("CREATE TABLE t (amount TEXT)", &.{});
    _ = try d.exec("INSERT INTO t (amount) VALUES ('12.34')", &.{});
    var rows = try d.query("SELECT amount FROM t", &.{});
    defer rows.deinit();
    try std.testing.expectEqual(@as(i64, 12), rows.next().?.getInt(0).?);
    try std.testing.expect(rows.next() == null);
}

test "SQLite: default open parses a TEXT-affinity column instead of coercing it" {
    const allocator = std.testing.allocator;

    // Default open() is strict: same answer PG/MySQL give — null on a
    // non-integer text value, which the scan layer already handles.
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const d = drv.asDriver();

    _ = try d.exec("CREATE TABLE t (amount TEXT, n INTEGER, note VARCHAR(10))", &.{});
    _ = try d.exec("INSERT INTO t (amount, n, note) VALUES ('12.34', 7, '12')", &.{});

    // A non-integer text value is not an integer: null, not the truncated 12.
    {
        var rows = try d.query("SELECT amount FROM t", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try std.testing.expect(row.getInt(0) == null);
        // It is a perfectly good float, though — the strictness is on the
        // integer parse, not on the value.
        try std.testing.expectEqual(@as(f64, 12.34), row.getFloat(0).?);
        try std.testing.expectEqualStrings("12.34", row.getText(0).?);
    }

    // A value that is an integer in full is one, and the surrounding whitespace
    // both other dialects trim is accepted (`numeric_text_whitespace`).
    _ = try d.exec("INSERT INTO t (amount, n, note) VALUES (' 12 ', 0, 'x')", &.{});
    {
        var rows = try d.query("SELECT amount FROM t WHERE n = 0", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try std.testing.expectEqual(@as(i64, 12), row.getInt(0).?);
        try std.testing.expectEqual(@as(f64, 12), row.getFloat(0).?);
    }

    // An INTEGER column is read the same way in both modes — the declaration
    // decides, and this one is not text.
    {
        var rows = try d.query("SELECT n FROM t WHERE n = 7", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try std.testing.expectEqual(@as(i64, 7), row.getInt(0).?);
    }

    // `VARCHAR(10)` has TEXT affinity too (SQLite's rule is "the type name
    // contains CHAR/CLOB/TEXT"), so a MySQL-style declaration is parsed here as
    // well — the affinity rule, not the exact spelling, decides.
    {
        var rows = try d.query("SELECT note FROM t WHERE n = 7", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try std.testing.expectEqual(@as(i64, 12), row.getInt(0).?);
    }

    // NULL is still NULL, and a text value that is not a number at all answers
    // null rather than 0.
    _ = try d.exec("INSERT INTO t (amount, n, note) VALUES ('abc', 0, 'x')", &.{});
    {
        var rows = try d.query("SELECT amount FROM t WHERE amount = 'abc'", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try std.testing.expect(row.getInt(0) == null);
        try std.testing.expect(row.getFloat(0) == null);
    }
    _ = try d.exec("INSERT INTO t (amount, n, note) VALUES (NULL, 0, 'x')", &.{});
    {
        var rows = try d.query("SELECT amount FROM t WHERE amount IS NULL", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try std.testing.expect(row.getInt(0) == null);
        try std.testing.expect(row.isNull(0));
    }

    // A result column that is an expression carries no declared type, so it
    // keeps the coercing read in both modes (`textForStrictParse`).
    {
        var rows = try d.query("SELECT amount || '' FROM t WHERE amount = '12.34'", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try std.testing.expectEqual(@as(i64, 12), row.getInt(0).?);
    }
}

test "SQLite: the strict numeric parsers consume a whole number and nothing else" {
    // Signs, the whitespace both other dialects trim, and plain digits are
    // numbers.
    try std.testing.expectEqual(@as(i64, 12), parseStrictInt64("12").?);
    try std.testing.expectEqual(@as(i64, 12), parseStrictInt64("+12").?);
    try std.testing.expectEqual(@as(i64, -12), parseStrictInt64("-12").?);
    try std.testing.expectEqual(@as(i64, 12), parseStrictInt64(" 12 ").?);
    try std.testing.expectEqual(@as(i64, 12), parseStrictInt64("\t12\n").?);
    try std.testing.expectEqual(@as(i64, 0), parseStrictInt64("0").?);

    // Anything a text value may carry that is not an integer is null, including
    // the `_` separator `std.fmt.parseInt` would have accepted as 12.
    for ([_][]const u8{ "", " ", "+", "-", "12.34", "12.0", "12abc", "1 2", "1_2", "abc", "0x10" }) |bad| {
        try std.testing.expect(parseStrictInt64(bad) == null);
    }
    // Out of range is null rather than a wrapped value.
    try std.testing.expect(parseStrictInt64("99999999999999999999999") == null);
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), parseStrictInt64("-9223372036854775808").?);

    try std.testing.expectEqual(@as(f64, 12.34), parseStrictFloat64("12.34").?);
    try std.testing.expectEqual(@as(f64, 12), parseStrictFloat64(" 12 ").?);
    try std.testing.expectEqual(@as(f64, -1500), parseStrictFloat64("-1.5e3").?);
    try std.testing.expectEqual(@as(f64, 12), parseStrictFloat64("12").?);
    for ([_][]const u8{ "", " ", ".", "1abc", "1_2.5", "1 2", "12..3" }) |bad| {
        try std.testing.expect(parseStrictFloat64(bad) == null);
    }
    // `parseFloat` accepts these spellings, so the strict parse does too; an
    // out-of-range magnitude saturates rather than failing.
    try std.testing.expect(std.math.isNan(parseStrictFloat64("nan").?));
    try std.testing.expect(std.math.isInf(parseStrictFloat64("inf").?));
    try std.testing.expect(std.math.isInf(parseStrictFloat64("1e400").?));

    // SQLite's own affinity rule decides which declared types are parsed.
    for ([_][]const u8{ "TEXT", "text", "CLOB", "CHAR(10)", "VARCHAR(255)", "nvarchar(8)" }) |decl| {
        try std.testing.expect(hasTextAffinity(decl));
    }
    for ([_][]const u8{ "INTEGER", "BIGINT", "DECIMAL(38,10)", "NUMERIC", "REAL", "DOUBLE", "BLOB", "" }) |decl| {
        try std.testing.expect(!hasTextAffinity(decl));
    }
}

test "SQLite counts a repeated name once and a gapped ?NNN by its number" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const d = drv.asDriver();

    _ = try d.exec("CREATE TABLE t (a INTEGER, b INTEGER)", &.{});
    _ = try d.exec("INSERT INTO t (a, b) VALUES (?, ?)", &.{ .{ .int = 1 }, .{ .int = 1 } });

    // `:x` twice is one slot, so one positional binding is right — and is what
    // sqlite3_bind_parameter_count reports.
    var named = try d.query("SELECT a FROM t WHERE a = :x AND b = :x", &.{.{ .int = 1 }});
    defer named.deinit();
    try std.testing.expectEqual(@as(i64, 1), named.next().?.getInt(0).?);
    try std.testing.expect(named.next() == null);

    // `?5` alone is slot 5, so a one-element list is refused: position 1 is not
    // the slot the statement reads. The comparison can only say the list does
    // not fit, not that `?NNN` was used.
    try std.testing.expectError(
        error.ParamCountMismatch,
        d.query("SELECT a FROM t WHERE a = ?5", &.{.{ .int = 1 }}),
    );
    // Five bindings do fit; slots 1-4 go unused and slot 5 carries the value.
    var gapped = try d.query("SELECT a FROM t WHERE a = ?5", &.{
        .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 }, .{ .int = 1 },
    });
    defer gapped.deinit();
    try std.testing.expectEqual(@as(i64, 1), gapped.next().?.getInt(0).?);
}

test "SQLite transaction" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (id INTEGER)", &.{});

    var tx = try drv.beginTx();
    defer tx.deinit();
    _ = try tx.exec("INSERT INTO t (id) VALUES (?)", &.{.{ .int = 42 }});
    try tx.commit();

    var rows = try drv.query("SELECT id FROM t", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 42), row.getInt(0).?);
}

test "SQLite busy/locked errors classify as retryable LockTimeout" {
    try std.testing.expectEqual(driver.Error.LockTimeout, SQLiteDriver.toDriverError(error.LockTimeout));
    try std.testing.expect(driver.isRetryable(SQLiteDriver.toDriverError(error.LockTimeout)));
    // Issue #12: a classified error must survive the vtable, not collapse.
    try std.testing.expectEqual(driver.Error.ConnectionFailed, SQLiteDriver.toDriverError(error.ConnectionFailed));
}

test "SQLite: a step failure that is not a lock or a constraint is not read as end-of-rows" {
    // SQLITE_FULL — the one step failure reachable on demand — stands in for
    // every non-lock, non-constraint step error (IOERR, MISMATCH, TOOBIG,
    // INTERRUPT). `next()` answers "no rows" for all of them either way, so a
    // dropped error is indistinguishable from a result set that ended: the
    // caller sees a short page (or `error.NotFound`) instead of a failure.
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const d = drv.asDriver();

    _ = try d.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, v BLOB)", &.{});
    // A page ceiling that cannot hold the row below, so sqlite3_step itself
    // gives up rather than a constraint or the busy handler.
    _ = try d.exec("PRAGMA max_page_count = 2", &.{});

    var rows = try d.query("INSERT INTO t (v) VALUES (randomblob(200000))", &.{});
    defer rows.deinit();
    try std.testing.expect(rows.next() == null);
    try std.testing.expectEqual(@as(?driver.Error, error.ExecFailed), rows.nextError());
}

test "SQLite uncached exec finalizes statements after success" {
    var drv = try SQLiteDriver.open(std.testing.allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (id INTEGER)", &.{});

    try std.testing.expect(c.sqlite3_next_stmt(drv.db, null) == null);
}

test "SQLite concurrent access from multiple threads is serialized" {
    // Regression: a shared connection used from several threads raced inside
    // sqlite3_prepare_v2 / the stmt cache and segfaulted. The driver mutex
    // must serialize exec / query(→Rows lifetime) / tx across threads.
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)", &.{});

    const Worker = struct {
        fn run(d: *SQLiteDriver, base: i64) void {
            var i: i64 = 0;
            while (i < 200) : (i += 1) {
                // tx path (holds the lock across nested execs)
                var tx = d.beginTx() catch return;
                _ = tx.exec("INSERT INTO t (v) VALUES (?)", &.{.{ .int = base + i }}) catch {
                    tx.deinit();
                    return;
                };
                tx.commit() catch {
                    tx.deinit();
                    return;
                };
                tx.deinit();
                // query path (lock held until rows.deinit)
                var rows = d.query("SELECT COUNT(*) FROM t WHERE v >= ?", &.{.{ .int = base }}) catch return;
                defer rows.deinit();
                _ = rows.next() orelse return;
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*th, k| {
        th.* = try std.Thread.spawn(.{}, Worker.run, .{ &drv, @as(i64, @intCast(k)) * 1000 });
    }
    for (&threads) |*th| th.join();

    var rows = try drv.query("SELECT COUNT(*) FROM t", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 4 * 200), row.getInt(0).?);
}

test "SQLite: a non-DML statement does not report the previous DML's row count" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const d = drv.asDriver();

    _ = try d.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)", &.{});
    const inserted = try d.exec("INSERT INTO t VALUES (1,'a'),(2,'b'),(3,'c')", &.{});
    try std.testing.expectEqual(@as(usize, 3), inserted.rows_affected);
    try std.testing.expect(inserted.rows_affected_known);

    // `sqlite3_changes` still answers 3 for every statement below — the count of
    // the INSERT above. None of them is that INSERT, so none may report its
    // count. The three conditions of the criterion each have a witness here:
    // a SELECT is read-only, a DDL is not read-only but is not DML either, and
    // the statement below that returns no row runs to completion.
    const selected = try d.exec("SELECT * FROM t", &.{});
    try std.testing.expectEqual(@as(usize, 0), selected.rows_affected);
    try std.testing.expect(!selected.rows_affected_known);

    // An empty result set is the shape a SELECT shares with a DML: it steps
    // straight to SQLITE_DONE, so "the statement finished" is not enough to say
    // the count is its own, and only the read-only check separates it from an
    // UPDATE that matched nothing.
    const selected_none = try d.exec("SELECT * FROM t WHERE id = 999", &.{});
    try std.testing.expectEqual(@as(usize, 0), selected_none.rows_affected);
    try std.testing.expect(!selected_none.rows_affected_known);

    // The trap `sqlite3_stmt_readonly` alone does not catch: DDL is not
    // read-only and still reports no count of its own.
    const ddl = try d.exec("CREATE INDEX idx_t_v ON t(v)", &.{});
    try std.testing.expectEqual(@as(usize, 0), ddl.rows_affected);
    try std.testing.expect(!ddl.rows_affected_known);

    // Neither a PRAGMA — `journal_mode` is a *reading* form that SQLite
    // nevertheless reports as not read-only.
    try std.testing.expect(!(try d.exec("PRAGMA user_version = 7", &.{})).rows_affected_known);
    try std.testing.expect(!(try d.exec("PRAGMA journal_mode", &.{})).rows_affected_known);

    // Nor transaction control.
    try std.testing.expect(!(try d.exec("BEGIN", &.{})).rows_affected_known);
    try std.testing.expect(!(try d.exec("COMMIT", &.{})).rows_affected_known);

    // DML keeps its count — including the zero an UPDATE that matched nothing
    // reports, which is the value the optimistic-lock check compares against.
    const updated = try d.exec("UPDATE t SET v = 'z' WHERE id = 1", &.{});
    try std.testing.expectEqual(@as(usize, 1), updated.rows_affected);
    try std.testing.expect(updated.rows_affected_known);

    const matched_none = try d.exec("UPDATE t SET v = 'z' WHERE id = 999", &.{});
    try std.testing.expectEqual(@as(usize, 0), matched_none.rows_affected);
    try std.testing.expect(matched_none.rows_affected_known);

    const deleted_none = try d.exec("DELETE FROM t WHERE id = 999", &.{});
    try std.testing.expectEqual(@as(usize, 0), deleted_none.rows_affected);
    try std.testing.expect(deleted_none.rows_affected_known);

    // `RETURNING` is a DML whose count `exec` cannot have: it stops on the first
    // returned row, and SQLite settles the counter only at completion. Measured:
    // the row really is inserted and `sqlite3_changes` still holds the previous
    // DML's value, so reporting it — as a count, with the flag set — would assert
    // a number from a different statement. The `INSERT` itself still runs.
    const returning = try d.exec("INSERT INTO t VALUES (9,'q') RETURNING id", &.{});
    try std.testing.expectEqual(@as(usize, 0), returning.rows_affected);
    try std.testing.expect(!returning.rows_affected_known);
    var count_rows = try d.query("SELECT count(*) FROM t WHERE id = 9", &.{});
    defer count_rows.deinit();
    const only = count_rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 1), only.getInt(0).?);
}

test "SQLite: the statements whose count sqlite3_changes does not report" {
    // The keyword half of the criterion, pinned on its own because it is what
    // covers the statements `sqlite3_stmt_readonly` calls writable but whose
    // count the counter never holds.
    for ([_][]const u8{
        "CREATE TABLE t (id INTEGER)",
        "create table t (id INTEGER)",
        "  \n\tCREATE INDEX i ON t(id)",
        "ALTER TABLE t ADD COLUMN v TEXT",
        "DROP TABLE t",
        "ANALYZE",
        "VACUUM",
        "REINDEX",
        "PRAGMA user_version = 7",
        "PRAGMA journal_mode",
    }) |sql| {
        try std.testing.expect(SQLiteDriver.writesWithoutReportingChanges(sql));
    }

    // The DML side must not be caught by the keyword check — a false positive
    // here would drop a count the driver really does have, and an UPDATE that
    // matched nothing is exactly the value the optimistic lock reads.
    for ([_][]const u8{
        "INSERT INTO t VALUES (1)",
        "insert into t values (1)",
        "INSERT OR REPLACE INTO t VALUES (1)",
        "REPLACE INTO t VALUES (1)",
        "UPDATE t SET v = 1",
        "DELETE FROM t WHERE id = 1",
        "INSERT INTO t VALUES (1) RETURNING id",
        "WITH x AS (SELECT 1) SELECT * FROM x",
        "SELECT 1",
    }) |sql| {
        try std.testing.expect(!SQLiteDriver.writesWithoutReportingChanges(sql));
    }
}

test "SQLite: prepareCheck prepares and counts, never binds" {
    // Pins the prepare-and-discard contract against a regression that re-
    // introduced `bindArgs` (and especially `bindArgs(…) catch {}` answering
    // `.ok` on a bind failure). MySQL/`PQprepare` likewise prepare without
    // binding; the count is what `args` is for.
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    _ = try drv.exec("CREATE TABLE chk_prep (id INTEGER PRIMARY KEY, name TEXT)", &.{});

    var ok_report: driver.CheckReport = .{};
    defer ok_report.deinit(allocator);
    try drv.prepareCheck(allocator, "SELECT name FROM chk_prep WHERE id = ?", &.{.{ .int = 1 }}, &ok_report);
    try std.testing.expectEqual(driver.CheckReport.Kind.ok, ok_report.kind);
    try std.testing.expectEqual(@as(?usize, 1), ok_report.param_count);

    var mismatch: driver.CheckReport = .{};
    defer mismatch.deinit(allocator);
    try drv.prepareCheck(allocator, "SELECT name FROM chk_prep WHERE id = ?", &.{}, &mismatch);
    try std.testing.expectEqual(driver.CheckReport.Kind.param_mismatch, mismatch.kind);
    try std.testing.expectEqual(@as(?usize, 1), mismatch.param_count);

    var failed: driver.CheckReport = .{};
    defer failed.deinit(allocator);
    try drv.prepareCheck(allocator, "SELECT name FROM chk_prep_absent", &.{}, &failed);
    try std.testing.expectEqual(driver.CheckReport.Kind.prepare_failed, failed.kind);
    try std.testing.expect(failed.message != null);
}

test "SQLite: every way of opening a connection enforces foreign keys" {
    const allocator = std.testing.allocator;

    // The pragma is per connection and SQLite ships it OFF, so a handle is only
    // constrained if the path that opened it asked. There is one such path
    // (`openWithOptions`, which `open` forwards to) and this pins both public
    // spellings, because a second entry point added later is exactly how half
    // the connections of a pool would end up unenforced.
    var by_open = try SQLiteDriver.open(allocator, ":memory:");
    defer by_open.close();
    try std.testing.expect(try by_open.foreignKeysEnforced());

    var by_options = try SQLiteDriver.openWithOptions(allocator, ":memory:", .{});
    defer by_options.close();
    try std.testing.expect(try by_options.foreignKeysEnforced());

    // The one spelling that does not, so the two above are not an accident of a
    // driver that always answers "yes".
    var opted_out = try SQLiteDriver.openWithOptions(allocator, ":memory:", .{ .enforce_foreign_keys = false });
    defer opted_out.close();
    try std.testing.expect(!try opted_out.foreignKeysEnforced());
}

test "SQLite: a dangling reference is refused, and the opt-out accepts it" {
    const allocator = std.testing.allocator;
    const ddl = [_][]const u8{
        "CREATE TABLE fk_parent (id INTEGER PRIMARY KEY)",
        "CREATE TABLE fk_child (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES fk_parent (id))",
    };

    var enforced = try SQLiteDriver.open(allocator, ":memory:");
    defer enforced.close();
    for (ddl) |stmt| _ = try enforced.exec(stmt, &.{});

    // `999` names a parent row that is not there. Before the pragma was issued
    // at open this insert landed and the row stayed invisible to every join,
    // while `checkSchema` reported the schema as clean — it compares the DDL
    // shape and cannot see the switch.
    try std.testing.expectError(
        error.ForeignKeyViolation,
        enforced.exec("INSERT INTO fk_child (id, parent_id) VALUES (1, 999)", &.{}),
    );

    // The refusal is a refusal, not a partial write.
    {
        var rows = try enforced.query("SELECT COUNT(*) FROM fk_child", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try std.testing.expectEqual(@as(i64, 0), row.getInt(0).?);
    }

    // The same statement lands once the row it names exists, so what was
    // refused above was the reference and not the statement.
    _ = try enforced.exec("INSERT INTO fk_parent (id) VALUES (999)", &.{});
    _ = try enforced.exec("INSERT INTO fk_child (id, parent_id) VALUES (1, 999)", &.{});

    // And on a connection that gave the guarantee up, the dangling row is
    // stored — the switch is what decides, not the DDL.
    var opted_out = try SQLiteDriver.openWithOptions(allocator, ":memory:", .{ .enforce_foreign_keys = false });
    defer opted_out.close();
    for (ddl) |stmt| _ = try opted_out.exec(stmt, &.{});
    _ = try opted_out.exec("INSERT INTO fk_child (id, parent_id) VALUES (1, 999)", &.{});
    var rows = try opted_out.query("SELECT COUNT(*) FROM fk_child", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 1), row.getInt(0).?);
}

test "SQLite: a referenced table cannot be dropped while its children point at it" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE fk_parent (id INTEGER PRIMARY KEY)", &.{});
    _ = try drv.exec("CREATE TABLE fk_child (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES fk_parent (id))", &.{});
    _ = try drv.exec("INSERT INTO fk_parent (id) VALUES (1)", &.{});
    _ = try drv.exec("INSERT INTO fk_child (id, parent_id) VALUES (1, 1)", &.{});

    // `DROP TABLE` performs an implicit `DELETE FROM` before dropping, so a
    // parent whose children still reference it is refused — this is the write
    // shape that turns a test's cleanup order into a failure, and the same one
    // MySQL reports as errno 3730 and PostgreSQL as "other objects depend on
    // it".
    try std.testing.expectError(error.ForeignKeyViolation, drv.exec("DROP TABLE fk_parent", &.{}));

    // The table is still there and still usable: the failed drop changed nothing.
    _ = try drv.exec("INSERT INTO fk_child (id, parent_id) VALUES (2, 1)", &.{});

    // Child first, and the parent goes.
    _ = try drv.exec("DROP TABLE fk_child", &.{});
    _ = try drv.exec("DROP TABLE fk_parent", &.{});
}

test "SQLite: savepoint rejects non-identifier names to prevent SQL injection" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE sp_guard (id INTEGER PRIMARY KEY)", &.{});
    var tx = try drv.beginTx();
    defer tx.deinit();

    // Valid identifier works.
    var sp = try drv.beginSavepoint("sp_ok_1");
    try sp.commit();
    sp.deinit();

    // Malicious / non-identifier names are rejected before any SQL runs.
    const bad_names = [_][]const u8{
        "",
        "1bad",
        "sp\"; DROP TABLE sp_guard; --",
        "sp name",
        "sp`x",
        "sp\x00x",
    };
    for (bad_names) |bad| {
        try std.testing.expectError(error.InvalidIdentifier, drv.beginSavepoint(bad));
        try std.testing.expectError(error.DriverFailed, tx.savepoint(bad));
    }

    try tx.commit();
    // Table is untouched.
    _ = try drv.exec("INSERT INTO sp_guard (id) VALUES (1)", &.{});
}

test "SQLite: Tx.savepoint / savepointRollback / savepointRelease work on active tx and reject committed tx" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE sp_tx (id INTEGER PRIMARY KEY, tag TEXT)", &.{});

    var tx = try drv.beginTx();
    defer tx.deinit();

    _ = try tx.exec("INSERT INTO sp_tx (id, tag) VALUES (1, 'outer')", &.{});
    try tx.savepoint("sp1");
    _ = try tx.exec("INSERT INTO sp_tx (id, tag) VALUES (2, 'rolled_back')", &.{});
    try tx.savepointRollback("sp1");
    _ = try tx.exec("INSERT INTO sp_tx (id, tag) VALUES (3, 'kept')", &.{});
    try tx.savepointRelease("sp1");
    try tx.commit();

    // Savepoint ops on a finished tx must fail cleanly rather than touch the driver.
    try std.testing.expectError(error.TxFailed, tx.savepoint("sp_after"));
    try std.testing.expectError(error.TxFailed, tx.savepointRollback("sp_after"));
    try std.testing.expectError(error.TxFailed, tx.savepointRelease("sp_after"));

    var rows = try drv.query("SELECT id FROM sp_tx ORDER BY id", &.{});
    defer rows.deinit();
    const r1 = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 1), r1.getInt(0).?);
    const r2 = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 3), r2.getInt(0).?);
    try std.testing.expect(rows.next() == null);
    try std.testing.expect(rows.nextError() == null);
}

test "SQLite: query copies string and blob args (SQLITE_TRANSIENT) before returning lazy Rows" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE transient_t (id INTEGER PRIMARY KEY, name TEXT, payload BLOB)", &.{});
    _ = try drv.exec(
        "INSERT INTO transient_t (id, name, payload) VALUES (1, ?, ?)",
        &.{ .{ .string = "alice" }, .{ .bytes = "\x01\x02\x03\x04" } },
    );

    var name_buf = [_]u8{ 'a', 'l', 'i', 'c', 'e' };
    var blob_buf = [_]u8{ 0x01, 0x02, 0x03, 0x04 };
    var rows = try drv.query(
        "SELECT id FROM transient_t WHERE name = ? AND payload = ?",
        &.{ .{ .string = &name_buf }, .{ .bytes = &blob_buf } },
    );
    defer rows.deinit();

    // Mutate caller buffers before stepping the lazy Rows iterator. With
    // SQLITE_STATIC SQLite would read the overwritten bytes and miss the row.
    @memset(&name_buf, 'X');
    @memset(&blob_buf, 0xFF);

    const row = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 1), row.getInt(0).?);
    try std.testing.expect(rows.next() == null);
    try std.testing.expect(rows.nextError() == null);
}

test "SQLite: cached exec resets statements that stop at SQLITE_ROW so subsequent DDL does not lock" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    drv.cache = .{};

    _ = try drv.exec("CREATE TABLE cached_exec_t (id INTEGER PRIMARY KEY)", &.{});
    _ = try drv.exec("INSERT INTO cached_exec_t (id) VALUES (1)", &.{});

    // Stepping a SELECT via exec() stops at SQLITE_ROW. Without resetting the
    // cached stmt on exit, the open read cursor blocks DROP TABLE with SQLITE_LOCKED.
    const res = try drv.exec("SELECT id FROM cached_exec_t WHERE id = ?", &.{.{ .int = 1 }});
    try std.testing.expect(!res.rows_affected_known);

    _ = try drv.exec("DROP TABLE cached_exec_t", &.{});
}

test "SQLite: commented DDL evicts prepared cache and reports unknown row count" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    drv.cache = .{};

    _ = try drv.exec("CREATE TABLE cmt_ddl_t (id INTEGER PRIMARY KEY)", &.{});
    const ins = try drv.exec("INSERT INTO cmt_ddl_t (id) VALUES (?)", &.{.{ .int = 1 }});
    try std.testing.expect(ins.rows_affected_known);
    try std.testing.expectEqual(@as(usize, 1), ins.rows_affected);
    try std.testing.expect(drv.cache.?.len > 0);

    const ddl_res = try drv.exec("-- migration header\n/* add col */\nALTER TABLE cmt_ddl_t ADD COLUMN note TEXT", &.{});
    try std.testing.expect(!ddl_res.rows_affected_known);
    try std.testing.expect(drv.cacheStats().?.invalidations > 0);
}

test "SQLite: beginSavepoint OOM leaves no orphan savepoint on the connection" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var drv = try SQLiteDriver.open(std.testing.allocator, ":memory:");
    defer drv.close();

    var tx = try drv.beginTx();
    defer tx.deinit();

    // Swap in a failing allocator just for beginSavepoint: it must fail on
    // allocation BEFORE emitting SAVEPOINT so no orphan savepoint remains.
    const saved_alloc = drv.allocator;
    drv.allocator = failing.allocator();
    const res = drv.beginSavepoint("oom_sp");
    drv.allocator = saved_alloc;

    try std.testing.expectError(error.OutOfMemory, res);
    // If SAVEPOINT oom_sp had been emitted before the OOM, RELEASE oom_sp would
    // succeed instead of failing with "no such savepoint".
    try std.testing.expectError(error.SqliteExecFailed, drv.exec("RELEASE \"oom_sp\"", &.{}));
    try tx.rollback();
}

test "SQLite: zero-length non-NULL BLOB reads as empty slice and out-of-range columnName is empty" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE empty_blob_t (id INTEGER PRIMARY KEY, b BLOB, nb BLOB)", &.{});
    _ = try drv.exec(
        "INSERT INTO empty_blob_t (id, b, nb) VALUES (1, ?, ?)",
        &.{ .{ .bytes = "" }, .null },
    );

    var rows = try drv.query("SELECT b, nb FROM empty_blob_t WHERE id = 1", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;

    // Non-NULL empty BLOB (`X''`): SQLite returns NULL pointer + len 0 from
    // sqlite3_column_blob, which must still decode as an empty non-null slice.
    try std.testing.expect(!row.isNull(0));
    const empty_blob = row.getBlob(0) orelse return error.UnexpectedNullBlob;
    try std.testing.expectEqual(@as(usize, 0), empty_blob.len);

    // Genuine SQL NULL must still return null.
    try std.testing.expect(row.isNull(1));
    try std.testing.expectEqual(@as(?[]const u8, null), row.getBlob(1));

    // Out-of-range columnName must not crash on NULL from sqlite3_column_name.
    try std.testing.expectEqualStrings("b", row.columnName(0));
    try std.testing.expectEqualStrings("", row.columnName(99));
}

test "SQLite: PRIMARY KEY violation maps to UniqueViolation and lazy query timeout returns QueryTimeout safely" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // 1. PRIMARY KEY collision (SQLITE_CONSTRAINT_PRIMARYKEY = 1555) must map
    //    to UniqueViolation, matching PostgreSQL 23505 and MySQL 1062.
    _ = try drv.exec("CREATE TABLE pk_dup_t (id TEXT PRIMARY KEY)", &.{});
    _ = try drv.exec("INSERT INTO pk_dup_t (id) VALUES (?)", &.{.{ .string = "a" }});
    try std.testing.expectError(
        error.UniqueViolation,
        drv.asDriver().exec("INSERT INTO pk_dup_t (id) VALUES (?)", &.{.{ .string = "a" }}),
    );

    // 2. Lazy queryCtx must copy ExecutionContext onto the heap-owned SQLiteRows
    //    (not dangle into a stack frame) and map SQLITE_INTERRUPT -> QueryTimeout.
    const startQueryWithTempCtx = struct {
        noinline fn call(d: *SQLiteDriver) !driver.Rows {
            // Stack-local context destroyed as soon as `call` returns; already
            // expired so `progressCallback` interrupts the recursive CTE.
            const expired = driver.ExecutionContext{ .deadline_ns = 1 };
            return d.asDriver().queryCtx(
                &expired,
                "WITH RECURSIVE cnt(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM cnt WHERE x < 100000) SELECT sum(x) FROM cnt",
                &.{},
            );
        }
    }.call;

    var rows = try startQueryWithTempCtx(&drv);
    defer rows.deinit();
    // Overwrite stack before stepping `rows.next()`.
    const clobber = struct {
        noinline fn f() usize {
            var buf: [256]u8 = @splat(0xCC);
            std.mem.doNotOptimizeAway(&buf);
            return buf[0];
        }
    }.f();
    try std.testing.expectEqual(@as(usize, 0xCC), clobber);

    try std.testing.expect(rows.next() == null);
    try std.testing.expectEqual(@as(?driver.Error, error.QueryTimeout), rows.nextError());
}

test "Pass 27 sqlite: resetSession drops temp triggers and FK-linked temp tables" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, val TEXT)", &.{});
    _ = try drv.exec("CREATE TEMP TABLE t_parent (id INTEGER PRIMARY KEY)", &.{});
    _ = try drv.exec("CREATE TEMP TABLE t_child (id INTEGER PRIMARY KEY, pid INTEGER REFERENCES t_parent(id))", &.{});
    _ = try drv.exec("INSERT INTO t_parent VALUES (1)", &.{});
    _ = try drv.exec("INSERT INTO t_child VALUES (1, 1)", &.{});
    _ = try drv.exec(
        "CREATE TEMP TRIGGER tr_items AFTER INSERT ON items BEGIN INSERT INTO t_parent VALUES (NEW.id + 100); END",
        &.{},
    );

    try drv.resetSession();

    // If the temp trigger had survived, this insert would fail with "no such table: t_parent".
    _ = try drv.exec("INSERT INTO items (id, val) VALUES (1, 'ok')", &.{});
}

test "SQLite: Row.columnType reports SQLite storage classes and .unknown out of range" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    var rows = try drv.query("SELECT NULL, 42, 3.14, 'hello', X'deadbeef'", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;

    try std.testing.expectEqual(driver.ColumnType.null, row.columnType(0));
    try std.testing.expectEqual(driver.ColumnType.int, row.columnType(1));
    try std.testing.expectEqual(driver.ColumnType.float, row.columnType(2));
    try std.testing.expectEqual(driver.ColumnType.text, row.columnType(3));
    try std.testing.expectEqual(driver.ColumnType.blob, row.columnType(4));
    try std.testing.expectEqual(driver.ColumnType.unknown, row.columnType(5));
    try std.testing.expectEqual(driver.ColumnType.unknown, row.columnType(999));
}

test "SQLite: getBool reads 64-bit integer so 1 << 32 is not truncated to false" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    var rows = try drv.query("SELECT 0, 1, 4294967296, -4294967296, NULL", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;

    try std.testing.expectEqual(@as(?bool, false), row.getBool(0));
    try std.testing.expectEqual(@as(?bool, true), row.getBool(1));
    try std.testing.expectEqual(@as(?bool, true), row.getBool(2));
    try std.testing.expectEqual(@as(?bool, true), row.getBool(3));
    try std.testing.expectEqual(@as(?bool, null), row.getBool(4));
}

test "SQLite: execInner maps extended result codes to UniqueViolation/NotNullViolation/ForeignKeyViolation" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = c.sqlite3_extended_result_codes(drv.db, 1);

    _ = try drv.exec("CREATE TABLE ext_parent (id INTEGER PRIMARY KEY, code TEXT NOT NULL UNIQUE)", &.{});
    _ = try drv.exec("CREATE TABLE ext_child (id INTEGER PRIMARY KEY, pid INTEGER REFERENCES ext_parent(id))", &.{});
    _ = try drv.exec("INSERT INTO ext_parent (id, code) VALUES (1, 'a')", &.{});

    try std.testing.expectError(
        error.UniqueViolation,
        drv.asDriver().exec("INSERT INTO ext_parent (id, code) VALUES (2, 'a')", &.{}),
    );
    try std.testing.expectError(
        error.NotNullViolation,
        drv.asDriver().exec("INSERT INTO ext_parent (id, code) VALUES (3, NULL)", &.{}),
    );
    try std.testing.expectError(
        error.ForeignKeyViolation,
        drv.asDriver().exec("INSERT INTO ext_child (id, pid) VALUES (1, 999)", &.{}),
    );
}

test "SQLite: standalone beginSavepoint rollback releases savepoint and subsequent commit fails" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE sp_standalone (id INTEGER PRIMARY KEY)", &.{});

    var sp = try drv.beginSavepoint("s1");
    defer sp.deinit();
    try std.testing.expect(drv.inTransaction());
    _ = try sp.exec("INSERT INTO sp_standalone (id) VALUES (1)", &.{});

    try sp.rollback();
    // ROLLBACK TO alone leaves the savepoint (and its implicit transaction)
    // open in SQLite; RELEASE right after must close it.
    try std.testing.expect(!drv.inTransaction());
    try std.testing.expectError(error.TxFailed, sp.commit());

    var rows = try drv.query("SELECT COUNT(*) FROM sp_standalone", &.{});
    defer rows.deinit();
    try std.testing.expectEqual(@as(i64, 0), rows.next().?.getInt(0).?);
}

test "SQLite: expired ExecutionContext fails fast with QueryTimeout before stepping" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const d = drv.asDriver();

    _ = try d.exec("CREATE TABLE exp_t (id INTEGER PRIMARY KEY)", &.{});
    const expired = driver.ExecutionContext{ .deadline_ns = 1 };

    // execCtx must reject before preparing/stepping so no row is written.
    try std.testing.expectError(
        error.QueryTimeout,
        d.execCtx(&expired, "INSERT INTO exp_t (id) VALUES (1)", &.{}),
    );
    {
        var cnt = try d.query("SELECT COUNT(*) FROM exp_t", &.{});
        defer cnt.deinit();
        try std.testing.expectEqual(@as(i64, 0), cnt.next().?.getInt(0).?);
    }

    // Even a trivial SELECT 1 (too short to hit the 100-opcode progress
    // callback) must fail in SQLiteRows.next() when already expired.
    var rows = try d.queryCtx(&expired, "SELECT 1", &.{});
    defer rows.deinit();
    try std.testing.expect(rows.next() == null);
    try std.testing.expectEqual(@as(?driver.Error, error.QueryTimeout), rows.nextError());
}

test "SQLite: nested same-thread exec/query preserves outer Rows progress handler and busy timeout" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const d = drv.asDriver();

    _ = try d.exec("CREATE TABLE nest_t (id INTEGER PRIMARY KEY)", &.{});
    _ = try d.exec("INSERT INTO nest_t VALUES (1), (2)", &.{});

    const outer_ctx = driver.ExecutionContext{
        .deadline_ns = driver.monotonicNs() + 1_500 * std.time.ns_per_ms,
    };
    {
        var outer_rows = try d.queryCtx(&outer_ctx, "SELECT id FROM nest_t ORDER BY id", &.{});
        defer outer_rows.deinit();

        const first = outer_rows.next() orelse return error.NoRow;
        try std.testing.expectEqual(@as(i64, 1), first.getInt(0).?);

        const outer_progress = drv.active_progress_ctx;
        const outer_busy = drv.active_busy_timeout;
        try std.testing.expect(outer_progress != null);
        try std.testing.expect(outer_busy > 0 and outer_busy <= 1500);

        // Nested execCtx with a different deadline must restore outer's state.
        const inner_ctx = driver.ExecutionContext{
            .deadline_ns = driver.monotonicNs() + 400 * std.time.ns_per_ms,
        };
        _ = try d.execCtx(&inner_ctx, "INSERT INTO nest_t VALUES (3)", &.{});
        try std.testing.expectEqual(outer_progress, drv.active_progress_ctx);
        try std.testing.expectEqual(outer_busy, drv.active_busy_timeout);

        // Nested queryCtx must also restore outer's state on deinit.
        {
            var inner_rows = try d.queryCtx(&inner_ctx, "SELECT 99", &.{});
            defer inner_rows.deinit();
            try std.testing.expectEqual(@as(i64, 99), inner_rows.next().?.getInt(0).?);
            try std.testing.expect(drv.active_progress_ctx != outer_progress);
        }
        try std.testing.expectEqual(outer_progress, drv.active_progress_ctx);
        try std.testing.expectEqual(outer_busy, drv.active_busy_timeout);

        // Nested exec without a deadline leaves outer's state untouched.
        _ = try d.exec("INSERT INTO nest_t VALUES (4)", &.{});
        try std.testing.expectEqual(outer_progress, drv.active_progress_ctx);
        try std.testing.expectEqual(outer_busy, drv.active_busy_timeout);

        const second = outer_rows.next() orelse return error.NoRow;
        try std.testing.expectEqual(@as(i64, 2), second.getInt(0).?);
    }

    // After outer_rows.deinit(), both handler and timeout return to defaults.
    try std.testing.expect(drv.active_progress_ctx == null);
    try std.testing.expectEqual(drv.default_busy_timeout, drv.active_busy_timeout);
}

test "SQLite: last_insert_id is returned only on row-inserting INSERT/REPLACE and empty slices bind safely" {
    const allocator = std.testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE li_t (id INTEGER PRIMARY KEY, name TEXT, raw BLOB)", &.{});

    const empty_slice: []const u8 = &.{};
    const ins = try drv.exec(
        "INSERT INTO li_t (name, raw) VALUES (?, ?)",
        &.{ .{ .string = empty_slice }, .{ .bytes = empty_slice } },
    );
    try std.testing.expectEqual(@as(usize, 1), ins.rows_affected);
    try std.testing.expectEqual(@as(?i64, 1), ins.last_insert_id);

    // INSERT OR IGNORE that writes 0 rows must not return a stale rowid.
    const ign = try drv.exec("INSERT OR IGNORE INTO li_t (id, name) VALUES (1, 'dup')", &.{});
    try std.testing.expectEqual(@as(usize, 0), ign.rows_affected);
    try std.testing.expectEqual(@as(?i64, null), ign.last_insert_id);

    // REPLACE that writes a row returns its rowid.
    const rep = try drv.exec("REPLACE INTO li_t (id, name) VALUES (1, 'replaced')", &.{});
    try std.testing.expectEqual(@as(usize, 1), rep.rows_affected);
    try std.testing.expectEqual(@as(?i64, 1), rep.last_insert_id);

    // UPDATE and DELETE must never return a stale last_insert_rowid.
    const upd = try drv.exec("UPDATE li_t SET name = 'updated' WHERE id = 1", &.{});
    try std.testing.expectEqual(@as(usize, 1), upd.rows_affected);
    try std.testing.expectEqual(@as(?i64, null), upd.last_insert_id);

    const del = try drv.exec("DELETE FROM li_t WHERE id = 1", &.{});
    try std.testing.expectEqual(@as(usize, 1), del.rows_affected);
    try std.testing.expectEqual(@as(?i64, null), del.last_insert_id);
}
