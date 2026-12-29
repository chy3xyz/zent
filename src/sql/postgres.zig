const std = @import("std");
const c = @import("pg_c");
const Value = @import("builder.zig").Value;
const Dialect = @import("../base/dialect.zig").Dialect;
const driver = @import("driver.zig");
const cache_mod = @import("cache.zig");
const sql_ident = @import("ident.zig");
const zent_log = @import("../base/log.zig");

const PreparedCache = cache_mod.PreparedCache;

const PG_ERRBUF_SIZE = 256;

/// Copy a failed result's SQLSTATE (e.g. `"42P01"`) into `allocator`, or null
/// when the result carries none.
fn dupeSqlstate(allocator: std.mem.Allocator, result: *c.PGresult) !?[]u8 {
    const field = c.PQresultErrorField(result, c.PG_DIAG_SQLSTATE) orelse return null;
    const sqlstate = std.mem.span(field);
    if (sqlstate.len == 0) return null;
    return try allocator.dupe(u8, sqlstate);
}

fn toDriverError(err: anyerror) driver.Error {
    return switch (err) {
        error.PostgresConnectFailed => error.ConnectionFailed,
        error.PostgresExecFailed => error.ExecFailed,
        error.PostgresQueryFailed => error.QueryFailed,
        error.PostgresPingFailed => error.PingFailed,
        else => driver.asDriverError(err),
    };
}

/// What libpq's command tag said about the rows a command affected: the count,
/// and whether it reported one at all.
///
/// An empty tag is **not** "zero rows". `PQcmdTuples` is `""` for every command
/// that reports no such count — DDL, `BEGIN`/`COMMIT`, `SET`, `VACUUM`,
/// `ANALYZE`, `DO`, `TRUNCATE` all come back as `PGRES_COMMAND_OK` with an empty
/// tag, and `TRUNCATE` is the pointed example: it removes every row and still
/// reports nothing. Reporting 0 for those is indistinguishable from a statement
/// that really matched no rows, which is what `UpdateBuilder.Save` (version
/// lock) and `SaveOne` read as `OptimisticLockConflict` / `error.NotFound`.
///
/// `known` is false only for the empty tag; a decimal tag — including `"0"`,
/// which a `SELECT`, an `UPDATE` or a `DELETE` really does report — is a count
/// the driver obtained.
const ReportedRows = struct {
    rows: usize,
    known: bool,
};

fn reportedRowsFromCommandTag(tag: []const u8) error{DriverFailed}!ReportedRows {
    if (tag.len == 0) return .{ .rows = 0, .known = false };
    const rows = std.fmt.parseInt(usize, tag, 10) catch {
        zent_log.warn("postgres: PQcmdTuples reported a row count of '{s}', which is not a number", .{tag});
        return error.DriverFailed;
    };
    return .{ .rows = rows, .known = true };
}

/// Keyword/value arrays for `PQconnectdbParams`, each terminated by a null
/// entry, plus the NUL-terminated copies they point at.
///
/// `connectDb` cannot interpolate its arguments into a conninfo string: libpq's
/// conninfo grammar is whitespace-separated `key=value`, so a value containing
/// a space, a quote or a backslash must be quoted/escaped. A password with a
/// space is silently truncated (and the tail read as a stray keyword), and
/// because libpq honours the **last** occurrence of a keyword, a value shaped
/// like `x sslmode=disable` can even override an earlier one. One array entry
/// per keyword hands libpq each argument as exactly one intact value.
const ConnectParams = struct {
    keywords: [8][*c]const u8,
    values: [8][*c]const u8,
    /// The NUL-terminated values `values` points at, in array order (host,
    /// port, dbname, user, password); freed by `deinit`.
    owned: [5][:0]u8,
    allocator: std.mem.Allocator,

    fn deinit(self: *const ConnectParams) void {
        for (self.owned) |o| self.allocator.free(o);
    }
};

/// Build the keyword/value arrays `connectDb` passes to `PQconnectdbParams`.
/// Kept separate from the connect call so the encoding of each argument can be
/// asserted without a live server. On error nothing is leaked: each value that
/// was already allocated is released before the error is returned.
fn buildConnectParams(allocator: std.mem.Allocator, host: []const u8, port: u16, dbname: []const u8, user: []const u8, password: []const u8) std.mem.Allocator.Error!ConnectParams {
    var self: ConnectParams = .{
        .keywords = .{ "host", "port", "dbname", "user", "password", "sslmode", "connect_timeout", null },
        // sslmode=prefer and connect_timeout=10 are the defaults the previous
        // conninfo string carried; keep them intact.
        .values = .{ null, null, null, null, null, "prefer", "10", null },
        .owned = undefined,
        .allocator = allocator,
    };
    var n: usize = 0;
    errdefer for (self.owned[0..n]) |o| allocator.free(o);
    self.owned[n] = try allocator.dupeSentinel(u8, host, 0);
    n += 1;
    self.owned[n] = try allocator.printSentinel("{d}", .{port}, 0);
    n += 1;
    self.owned[n] = try allocator.dupeSentinel(u8, dbname, 0);
    n += 1;
    self.owned[n] = try allocator.dupeSentinel(u8, user, 0);
    n += 1;
    self.owned[n] = try allocator.dupeSentinel(u8, password, 0);
    n += 1;
    for (self.owned, 0..) |o, i| self.values[i] = o;
    return self;
}

pub const PostgresDriver = struct {
    conn: *c.PGconn,
    allocator: std.mem.Allocator,
    /// Optional prepared-statement cache. When set, exec() reuses named
    /// prepared statements via PQprepare / PQexecPrepared.
    cache: ?PreparedCache(16, *PgStmt) = null,
    /// SSL/TLS mode for connections.
    ssl_mode: SslMode = .prefer,
    /// Set once libpq reports the connection is gone, so the pool can discard it
    /// instead of handing it to the next borrower.
    ///
    /// `ConnPool` already evicts a released connection whose type has a `dead`
    /// field (it is how the MySQL driver works); PostgreSQL had no such field, so
    /// a connection that failed with `ConnectionFailed` — a server restart, a
    /// `pg_terminate_backend`, an idle-timeout kill — went straight back into the
    /// pool and kept failing for whoever borrowed it next.
    ///
    /// Marked from `PQstatus`, i.e. lazily: libpq learns the connection is gone
    /// when an I/O attempt fails, so the *failing* call marks it (via `noteError`)
    /// and the next borrower fails fast instead of talking to a corpse. At most
    /// one request pays for a break.
    dead: bool = false,

    /// Statement timeout currently known to be set on this connection.
    /// `.default` means the server DEFAULT (no timeout); `.unknown` forces a
    /// `SET statement_timeout` round trip after `ROLLBACK` / `ROLLBACK TO
    /// SAVEPOINT` (since PostgreSQL's `SET` is transactional).
    current_statement_timeout: StatementTimeoutState = .default,
    /// True after a statement that can change session state. The pool skips
    /// `resetSession` when this is still false. `ping` uses `PQexec` directly
    /// and does not set it.
    session_dirty: bool = false,
    /// Keep cached named prepared statements across `resetSession` instead of
    /// evicting them. Defaults to `false`: named statements bind relation OIDs
    /// against the `search_path`/temp objects in effect at `PQprepare` time, so
    /// a later borrower must not inherit a statement bound to a previous
    /// borrower's schema. Set by `ConnPool.Options.preserve_prepared_on_reset`
    /// for applications that never change `search_path`/role or use TEMP
    /// objects on pooled connections; `resetSession` still drops temp objects,
    /// resets GUCs/timeouts, unlocks advisory locks and restores encoding.
    preserve_prepared_on_reset: bool = false,
    /// Wire format requested for query result columns (`resultFormat` passed to
    /// `PQexecParams` / `PQexecPrepared`). Defaults to `.text` for broadest
    /// server compatibility (including partial PG-wire servers); set `.binary`
    /// (`resultFormat = 1`) for zero-copy `bytea` and direct big-endian binary
    /// decoding of booleans, integers, floats, UUIDs, timestamps, and numerics.
    result_format: ResultFormat = .text,

    pub const ResultFormat = enum { text, binary };

    pub fn setResultFormat(self: *PostgresDriver, fmt: ResultFormat) void {
        self.result_format = fmt;
        if (fmt != .text) self.session_dirty = true;
    }

    const StatementTimeoutState = union(enum) {
        unknown,
        default,
        ms: u32,
    };

    pub const SslMode = enum { disable, require, prefer, verify_full };

    /// A prepared statement this driver owns: the server-side name
    /// `PQexecPrepared` takes it by, and the `PGresult` `PQprepare` returned
    /// for it.
    ///
    /// The name travels with the handle because the cache's release hook is
    /// handed the handle alone — no SQL, no name — and releasing an entry has
    /// to `DEALLOCATE` the statement that name identifies. Without that, the
    /// statement outlives its cache slot: the next `PQprepare` under the same
    /// (content-hash) name fails with SQLSTATE 42P05, and after a DDL the kept
    /// plan cannot be executed either when a `SELECT *`-shaped statement's
    /// result type changed (0A000 `cached plan must not change result type`).
    pub const PgStmt = struct {
        /// `p_` plus the SQL's hex content hash, NUL-terminated: `bufPrint`
        /// writes only the name, and the zeroed byte after it is the `\x00`.
        name_buf: [20]u8,
        name_len: u8,
        /// As returned by `PQprepare` (status `PGRES_COMMAND_OK`); released
        /// with `PQclear`.
        prep: *c.PGresult,
        /// Set when SQLSTATE `0A000` (`cached plan must not change result type`)
        /// occurs inside an aborted transaction (`PQTRANS_INERROR`) where
        /// `DEALLOCATE` cannot run yet. Cleared by evicting (`DEALLOCATE` +
        /// re-prepare) on the next non-aborted call.
        stale: bool = false,

        /// The NUL-terminated name `PQprepare` / `PQexecPrepared` want.
        pub fn name(self: *const PgStmt) [*:0]const u8 {
            return @ptrCast(self.name_buf[0..self.name_len :0].ptr);
        }
    };

    /// Fail fast on a connection that is already known to be gone: every
    /// operation would fail anyway, and the caller (the pool) is about to
    /// discard it.
    fn ensureAlive(self: *PostgresDriver) driver.Error!void {
        if (self.dead or c.PQstatus(self.conn) != c.CONNECTION_OK) {
            self.dead = true;
            return error.ConnectionFailed;
        }
    }

    /// Route an error through the connection's health: a `ConnectionFailed` means
    /// the socket is unusable, so the pool must not see this connection again.
    fn noteError(self: *PostgresDriver, err: driver.Error) driver.Error {
        if (err == error.ConnectionFailed or c.PQstatus(self.conn) != c.CONNECTION_OK) self.dead = true;
        return err;
    }

    /// libpq returned no `PGresult`: the socket is gone, or the client OOM'd.
    /// A bad `PQstatus` is a lost connection (issue #12 — this used to be
    /// `DriverFailed`, which `classify` reads as `.bug` / 500). A healthy
    /// socket stays `DriverFailed` so an OOM is not reported as capacity.
    fn errorFromNullResult(self: *PostgresDriver) driver.Error {
        if (c.PQstatus(self.conn) != c.CONNECTION_OK) return self.noteError(error.ConnectionFailed);
        return self.noteError(error.DriverFailed);
    }

    pub fn connect(allocator: std.mem.Allocator, conninfo: []const u8) !PostgresDriver {
        // libpq expects a null-terminated string
        const conninfo_z = try allocator.dupeSentinel(u8, conninfo, 0);
        defer allocator.free(conninfo_z);

        const conn = c.PQconnectdb(conninfo_z.ptr) orelse return error.PostgresConnectFailed;
        return adoptConnection(allocator, conn);
    }

    /// Take ownership of a connection libpq has just opened: reject it (and
    /// free it) when libpq reports a failed connection, otherwise set the
    /// client encoding and wrap it in a driver. Shared by `connect` (conninfo
    /// string) and `connectDb` (keyword/value arrays) so both entry points
    /// converge on the same error handling.
    fn adoptConnection(allocator: std.mem.Allocator, conn: *c.PGconn) !PostgresDriver {
        if (c.PQstatus(conn) != c.CONNECTION_OK) {
            defer c.PQfinish(conn);
            const msg = c.PQerrorMessage(conn);
            // warn (not err): a refused connection is an expected, recoverable
            // outcome (server not running / integration-test skip path), and
            // the test framework fails on err-level logs even in skipped tests.
            zent_log.warn("postgres connect failed: {s}", .{std.mem.span(msg)});
            return error.PostgresConnectFailed;
        }
        // Set client encoding to UTF8 for consistent text handling.
        {
            const set_res = c.PQexec(conn, "SET client_encoding = 'UTF8'");
            defer c.PQclear(set_res);
        }
        return PostgresDriver{ .conn = conn, .allocator = allocator };
    }

    pub fn connectDb(allocator: std.mem.Allocator, host: []const u8, port: u16, dbname: []const u8, user: []const u8, password: []const u8) !PostgresDriver {
        var params = try buildConnectParams(allocator, host, port, dbname, user, password);
        defer params.deinit();
        const conn = c.PQconnectdbParams(&params.keywords, &params.values, 0) orelse return error.PostgresConnectFailed;
        return adoptConnection(allocator, conn);
    }

    pub fn close(self: *PostgresDriver) void {
        if (self.cache) |*cch| {
            // PQfinish ends the session and drops its prepared statements
            // server-side; only the local handles need releasing here.
            cch.evictAll(self, releaseStmtLocal);
        }
        c.PQfinish(self.conn);
    }

    /// Drop session leftovers so a pooled connection can be reused safely.
    ///
    /// Named prepared statements bind relation OIDs against the `search_path`
    /// and temp tables in effect when `PQprepare` ran, and `RESET ALL` does not
    /// re-resolve them. Evicting `self.cache` here prevents a subsequent
    /// borrower from hitting a plan bound to a previous borrower's `search_path`
    /// (cross-tenant read/write) or a dropped `TEMP TABLE` (SQLSTATE `0A000`).
    ///
    /// Eviction runs in the **same single round trip** as the session cleanup:
    /// `DEALLOCATE ALL` clears the server-side statements, then the local cache
    /// handles are dropped without one `DEALLOCATE` per entry. Applications
    /// that never change `search_path`/role or use TEMP objects on pooled
    /// connections can set `preserve_prepared_on_reset` to skip eviction (the
    /// cleanup still runs, so cached statements bound to a changed search_path
    /// or a dropped temp table are the caller's contract to avoid).
    pub fn resetSession(self: *PostgresDriver) !void {
        try self.ensureAlive();
        // Execute all cleanup in one simple-query round trip. Drop temp
        // objects and reset GUCs (search_path, role, statement_timeout) BEFORE
        // unlocking advisory locks, and schema-qualify `pg_catalog.` so a
        // previous borrower cannot shadow `pg_advisory_unlock_all()` via
        // pg_temp. `DISCARD ALL` cannot join this multi-statement query
        // (PostgreSQL refuses it inside a transaction block), so the eviction
        // path prepends `DEALLOCATE ALL` instead.
        if (self.preserve_prepared_on_reset) {
            try self.execSimple(
                "DISCARD TEMP; RESET ALL; SELECT pg_catalog.pg_advisory_unlock_all(); SET client_encoding TO 'UTF8'",
            );
        } else {
            try self.execSimple(
                "DEALLOCATE ALL; DISCARD TEMP; RESET ALL; SELECT pg_catalog.pg_advisory_unlock_all(); SET client_encoding TO 'UTF8'",
            );
            if (self.cache) |*cch| {
                // Server-side statements are already gone; release only the
                // local PGresult/handles. Doing this after a successful cleanup
                // keeps the local cache consistent if the cleanup query fails.
                cch.evictAll(self, releaseStmtLocal);
            }
        }
        self.current_statement_timeout = .default;
        self.result_format = .text;
        self.session_dirty = false;
    }

    fn execSimple(self: *PostgresDriver, sql: [:0]const u8) !void {
        const result = c.PQexec(self.conn, sql.ptr);
        defer c.PQclear(result);
        if (result == null) {
            logPgError(self.conn, "session reset");
            return self.errorFromNullResult();
        }
        const status = c.PQresultStatus(result);
        if (status != c.PGRES_COMMAND_OK and status != c.PGRES_TUPLES_OK) {
            logPgError(self.conn, "session reset");
            if (c.PQstatus(self.conn) != c.CONNECTION_OK) {
                self.dead = true;
                return error.ConnectionFailed;
            }
            return error.PostgresExecFailed;
        }
    }

    /// A read-only snapshot of the prepared-statement cache's counters.
    ///
    /// `null` when no cache is attached (the default: `cache` is null until a
    /// caller opts in) — no cache means no lookups, not a cache that missed
    /// everything. See `cache_mod.PreparedCacheSized.Stats` for what each
    /// counter means, including `evictions`/`invalidations`, which for
    /// PostgreSQL count entries whose server-side statement was deallocated.
    ///
    /// The driver has no lock of its own (one connection, one user), so this
    /// is a plain read; a caller driving one connection from several threads
    /// needs its own synchronization, exactly as it does for `exec`/`query`.
    pub fn cacheStats(self: *PostgresDriver) ?PreparedCache(16, *PgStmt).Stats {
        if (self.cache) |*cch| return cch.stats();
        return null;
    }

    fn logPgError(conn: *c.PGconn, context: []const u8) void {
        const msg = c.PQerrorMessage(conn);
        // `warn`, not `err`: a failed statement is the caller's to handle (a
        // constraint violation, a deadlock, an expected 4xx), and the caller already
        // receives the error. Error level would mean double-reporting into whatever
        // alerts on it — and, concretely, a test could not exercise a failure path at
        // all, because Zig's test runner treats a logged error as a test failure.
        // `connect` failures have been `warn` for the same reason.
        zent_log.warn("postgres error ({s}): {s}", .{ context, std.mem.span(msg) });
    }

    /// Extract diagnostic detail from a PGresult for richer error logging.
    fn logPgResultError(conn: *c.PGconn, result: ?*c.PGresult, context: []const u8) void {
        const table = if (result) |r| c.PQresultErrorField(r, c.PG_DIAG_TABLE_NAME) else null;
        const column = if (result) |r| c.PQresultErrorField(r, c.PG_DIAG_COLUMN_NAME) else null;
        const detail = if (result) |r| c.PQresultErrorField(r, c.PG_DIAG_MESSAGE_DETAIL) else null;
        if (table != null or column != null) {
            if (detail) |d| {
                zent_log.warn("postgres ({s}) table={s} col={s}: {s}", .{
                    context,
                    if (table) |t| std.mem.span(t) else "?",
                    if (column) |col| std.mem.span(col) else "?",
                    std.mem.span(d),
                });
                return;
            }
        }
        logPgError(conn, context);
    }

    /// Apply the statement timeout requested by `ctx`, sending a `SET` only
    /// when the connection's current value differs from `desired`.
    ///
    /// This removes the per-statement round-trip tax the old implementation
    /// paid: a statement with no deadline previously issued both a leading
    /// `SET ... = DEFAULT`-or-timeout and an unconditional trailing
    /// `SET statement_timeout = DEFAULT`. Now a statement with no deadline
    /// costs zero extra round trips, and a statement with a deadline only pays
    /// when the deadline differs from the last value applied.
    ///
    /// Leaving a non-default value on a pooled connection is safe: the next
    /// statement either sets its own deadline or restores DEFAULT here,
    /// because `current_statement_timeout_ms` travels with the connection.
    fn applyStatementTimeout(self: *PostgresDriver, ctx: ?*const driver.ExecutionContext) driver.Error!void {
        const desired: ?u32 = if (ctx) |exec_ctx| exec_ctx.remainingMs() else null;
        if (desired) |ms| {
            // An already-expired deadline must fail before touching the wire.
            if (ms == 0) return error.QueryTimeout;
        }
        const desired_state: StatementTimeoutState = if (desired) |ms| .{ .ms = ms } else .default;
        if (std.meta.eql(self.current_statement_timeout, desired_state)) return;
        try self.ensureAlive();

        // Stack buffer: the longest form is `SET statement_timeout = '<u32>ms'`
        // (well under 64 bytes). Avoid two heap allocations on every timeout
        // change for a statement that never leaves the wire as a prepared one.
        var sql_buf: [64]u8 = undefined;
        const sql: [:0]const u8 = if (desired) |ms| blk: {
            const written = std.fmt.bufPrint(&sql_buf, "SET statement_timeout = '{d}ms'", .{ms}) catch
                return error.DriverFailed;
            sql_buf[written.len] = 0;
            break :blk sql_buf[0..written.len :0];
        } else "SET statement_timeout = DEFAULT";

        const res = c.PQexecParams(self.conn, sql.ptr, 0, null, null, null, null, 0);
        if (res == null) return self.errorFromNullResult();
        defer c.PQclear(res);
        const status = c.PQresultStatus(res);
        if (status != c.PGRES_COMMAND_OK) return self.noteError(sqlstateToError(self.conn, res.?));
        self.current_statement_timeout = desired_state;
    }

    /// NUL-terminated view of a SQL string for libpq. SQL shorter than
    /// `stack_cap` (the common case) is copied onto the caller's stack with
    /// zero heap allocation; longer statements fall back to `allocator`.
    /// Must be initialized in-place so `ptr` stays anchored to `stack_buf`.
    const SqlZ = struct {
        const stack_cap = 2048;
        stack_buf: [stack_cap]u8 = undefined,
        heap_buf: ?[:0]u8 = null,
        ptr: [*:0]const u8 = "",

        fn init(self: *SqlZ, allocator: std.mem.Allocator, sql: []const u8) !void {
            if (sql.len < stack_cap) {
                @memcpy(self.stack_buf[0..sql.len], sql);
                self.stack_buf[sql.len] = 0;
                self.ptr = @ptrCast(&self.stack_buf);
            } else {
                const z = try allocator.dupeSentinel(u8, sql, 0);
                self.heap_buf = z;
                self.ptr = z.ptr;
            }
        }

        fn deinit(self: *SqlZ, allocator: std.mem.Allocator) void {
            if (self.heap_buf) |z| allocator.free(z);
        }
    };

    /// Stack-backed libpq parameter arrays (mirroring `mysql.zig`'s
    /// `StmtParams`). Queries with `args.len <= stack_cap` whose text/numeric
    /// values fit in `text_stack_cap` perform zero heap allocations; `.bytes`
    /// parameters use libpq binary format (`format = 1`) and borrow the
    /// caller's slice directly without copying.
    ///
    /// Must be initialized in-place (`var p: PgBoundParams = .{}; try p.init(…);`)
    /// so internal pointers into the stack buffers remain valid.
    const PgBoundParams = struct {
        const stack_cap = 16;
        const text_stack_cap = 512;

        values_s: [stack_cap]?[*:0]const u8 = undefined,
        lengths_s: [stack_cap]c_int = undefined,
        formats_s: [stack_cap]c_int = undefined,
        owned_s: [stack_cap]?usize = undefined,
        text_s: [text_stack_cap]u8 = undefined,
        text_used: usize = 0,

        values: []?[*:0]const u8 = &.{},
        lengths: []c_int = &.{},
        formats: []c_int = &.{},
        owned_lens: []?usize = &.{},
        heap_arrays: bool = false,

        fn init(self: *PgBoundParams, allocator: std.mem.Allocator, args: []const Value) !void {
            if (args.len == 0) return;
            if (args.len > std.math.maxInt(c_int)) return error.BindFailed;

            if (args.len <= stack_cap) {
                self.values = self.values_s[0..args.len];
                self.lengths = self.lengths_s[0..args.len];
                self.formats = self.formats_s[0..args.len];
                self.owned_lens = self.owned_s[0..args.len];
                @memset(self.values, null);
                @memset(self.owned_lens, null);
            } else {
                // Size and clear `values` + `owned_lens` before any other
                // allocation can fail so `deinit()` never reads undefined
                // memory or mismatched slice lengths.
                const vals = try allocator.alloc(?[*:0]const u8, args.len);
                errdefer allocator.free(vals);
                const lens = try allocator.alloc(c_int, args.len);
                errdefer allocator.free(lens);
                const fmts = try allocator.alloc(c_int, args.len);
                errdefer allocator.free(fmts);
                const owned = try allocator.alloc(?usize, args.len);
                @memset(vals, null);
                @memset(owned, null);
                self.values = vals;
                self.lengths = lens;
                self.formats = fmts;
                self.owned_lens = owned;
                self.heap_arrays = true;
            }

            for (args, 0..) |arg, i| {
                switch (arg) {
                    .null => {
                        self.values[i] = null;
                        self.lengths[i] = 0;
                        self.formats[i] = 0;
                    },
                    .bool => |v| {
                        const s: [:0]const u8 = if (v) "t" else "f";
                        self.values[i] = s.ptr;
                        self.lengths[i] = 1;
                        self.formats[i] = 0;
                    },
                    .int => |v| {
                        var tmp: [32]u8 = undefined;
                        const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch unreachable;
                        try self.putText(allocator, i, s);
                    },
                    .float => |v| {
                        var tmp: [64]u8 = undefined;
                        if (std.fmt.bufPrint(&tmp, "{d}", .{v})) |s| {
                            try self.putText(allocator, i, s);
                        } else |_| {
                            const s = try allocator.printSentinel("{d}", .{v}, 0);
                            if (s.len > std.math.maxInt(c_int)) {
                                allocator.free(s);
                                return error.BindFailed;
                            }
                            self.values[i] = s.ptr;
                            self.lengths[i] = @intCast(s.len);
                            self.formats[i] = 0;
                            self.owned_lens[i] = s.len + 1;
                        }
                    },
                    .string => |v| {
                        try self.putText(allocator, i, v);
                    },
                    .bytes => |v| {
                        // Binary format (`format = 1`): libpq reads exactly
                        // `lengths[i]` bytes and does not require a trailing
                        // NUL. Empty slices still pass a non-null pointer so
                        // libpq treats them as `''::bytea`, not SQL NULL.
                        if (v.len > std.math.maxInt(c_int)) return error.BindFailed;
                        const empty: [:0]const u8 = "";
                        self.values[i] = if (v.len == 0) empty.ptr else @ptrCast(v.ptr);
                        self.lengths[i] = @intCast(v.len);
                        self.formats[i] = 1;
                    },
                }
            }
        }

        fn putText(self: *PgBoundParams, allocator: std.mem.Allocator, i: usize, s: []const u8) !void {
            if (s.len > std.math.maxInt(c_int)) return error.BindFailed;
            // Text format (`format = 0`): libpq treats `paramValues[i]` as a
            // NUL-terminated C string and ignores `paramLengths[i]`, so an
            // embedded NUL would silently truncate the parameter value.
            if (std.mem.indexOfScalar(u8, s, 0) != null) return error.BindFailed;
            const need = s.len + 1;
            if (need <= text_stack_cap - self.text_used) {
                const start = self.text_used;
                @memcpy(self.text_s[start .. start + s.len], s);
                self.text_s[start + s.len] = 0;
                self.text_used += need;
                self.values[i] = @ptrCast(&self.text_s[start]);
                self.lengths[i] = @intCast(s.len);
                self.formats[i] = 0;
                return;
            }
            const z = try allocator.dupeSentinel(u8, s, 0);
            self.values[i] = z.ptr;
            self.lengths[i] = @intCast(s.len);
            self.formats[i] = 0;
            self.owned_lens[i] = z.len + 1;
        }

        fn deinit(self: *PgBoundParams, allocator: std.mem.Allocator) void {
            for (self.values, 0..) |pv, i| {
                if (pv) |_| {
                    if (self.owned_lens[i]) |len| {
                        const base: [*]u8 = @ptrCast(@constCast(pv));
                        allocator.free(base[0..len]);
                    }
                }
            }
            if (self.heap_arrays) {
                allocator.free(self.values);
                allocator.free(self.lengths);
                allocator.free(self.formats);
                allocator.free(self.owned_lens);
                self.heap_arrays = false;
            }
            self.values = &.{};
            self.lengths = &.{};
            self.formats = &.{};
            self.owned_lens = &.{};
        }

        inline fn valuesPtr(self: *const PgBoundParams) ?[*]const ?[*:0]const u8 {
            return if (self.values.len == 0) null else self.values.ptr;
        }

        inline fn lengthsPtr(self: *const PgBoundParams) ?[*]const c_int {
            return if (self.lengths.len == 0) null else self.lengths.ptr;
        }

        inline fn formatsPtr(self: *const PgBoundParams) ?[*]const c_int {
            return if (self.formats.len == 0) null else self.formats.ptr;
        }
    };

    /// Map a failed `PGresult` to `driver.Error` for precise diagnostics.
    ///
    /// When libpq synthesises a `PGRES_FATAL_ERROR` for a dropped socket
    /// (unexpected EOF, TCP RST, SSL error) it attaches no `PG_DIAG_SQLSTATE`
    /// field, while `PQstatus(conn)` is already `CONNECTION_BAD`. Checking
    /// `PQstatus` on the missing-SQLSTATE branch turns that into
    /// `ConnectionFailed` (matching `errorFromNullResult`), instead of
    /// collapsing a dead socket to `DriverFailed` / `.bug` / 500.
    fn sqlstateToError(conn: *c.PGconn, result: *c.PGresult) driver.Error {
        const field = c.PQresultErrorField(result, c.PG_DIAG_SQLSTATE);
        const sqlstate: ?[]const u8 = if (field) |f| std.mem.span(f) else null;
        return classifyPgResultError(sqlstate, c.PQstatus(conn) == c.CONNECTION_OK);
    }

    /// Classify a failed `PGresult`'s optional SQLSTATE alongside whether the
    /// connection is still healthy (`PQstatus(conn) == CONNECTION_OK`).
    ///
    /// Separated from `sqlstateToError` so both branches — a server SQLSTATE
    /// and a libpq-synthesised `PGRES_FATAL_ERROR` with no SQLSTATE on a dead
    /// socket — can be pinned by unit tests without a live server.
    ///
    /// When `conn_ok` is false the server or proxy has already terminated the
    /// session (`PQstatus(conn) == CONNECTION_BAD`). Generic statement/driver/
    /// protocol errors (e.g. a server `FATAL` carrying `XX000`, `58000`, or a
    /// proxy disconnect carrying `08P01`) therefore promote to
    /// `ConnectionFailed` instead of answering `.bug`/`.statement` (500).
    fn classifyPgResultError(sqlstate: ?[]const u8, conn_ok: bool) driver.Error {
        const code = sqlstate orelse return if (!conn_ok) error.ConnectionFailed else error.DriverFailed;
        if (code.len == 0) return if (!conn_ok) error.ConnectionFailed else error.DriverFailed;
        const err = sqlstateCodeToError(code);
        if (!conn_ok) {
            return switch (err) {
                error.DriverFailed, error.ExecFailed, error.QueryFailed, error.ProtocolError => error.ConnectionFailed,
                else => err,
            };
        }
        return err;
    }

    /// The classification above, on the code alone, so it can be pinned by a
    /// test: a `PGresult` is what the call sites have, and one is not
    /// constructible without a server.
    fn sqlstateCodeToError(sqlstate: []const u8) driver.Error {
        if (sqlstate.len < 2) return error.DriverFailed;
        if (sqlstate.len >= 5) {
            if (std.mem.eql(u8, sqlstate[0..5], "57014")) return error.QueryTimeout;
            // Retryable transaction-abort conditions (see driver.isRetryable):
            // 40P01 deadlock_detected, 40001 serialization_failure,
            // 55P03 lock_not_available.
            if (std.mem.eql(u8, sqlstate[0..5], "40P01")) return error.DeadlockDetected;
            if (std.mem.eql(u8, sqlstate[0..5], "40001")) return error.SerializationFailure;
            if (std.mem.eql(u8, sqlstate[0..5], "55P03")) return error.LockTimeout;
            // 08P01 protocol_violation is a Bind / wire mistake, not a lost
            // socket. Mapping the whole class `08` to ConnectionFailed marked
            // a healthy connection dead (dialect_matrix) and, once #12
            // stopped collapsing ConnectionFailed, would have answered 503
            // for a wrong-length argument list.
            if (std.mem.eql(u8, sqlstate[0..5], "08P01")) return error.ProtocolError;
            // Admin / crash shutdown, idle-session timeout and "cannot connect
            // now": the session is gone, same as a class-08 connection failure
            // (issue #12).
            if (std.mem.eql(u8, sqlstate[0..5], "57P01")) return error.ConnectionFailed;
            if (std.mem.eql(u8, sqlstate[0..5], "57P02")) return error.ConnectionFailed;
            if (std.mem.eql(u8, sqlstate[0..5], "57P03")) return error.ConnectionFailed;
            if (std.mem.eql(u8, sqlstate[0..5], "57P04")) return error.ConnectionFailed;
            if (std.mem.eql(u8, sqlstate[0..5], "57P05")) return error.ConnectionFailed;
        }
        return switch (sqlstate[0]) {
            '0' => if (sqlstate[1] == '8') error.ConnectionFailed else error.DriverFailed,
            '2' => switch (sqlstate[1]) {
                // Integrity constraint violation: classify the common codes.
                //
                // The class is the first **two** characters (`23`), so the
                // specific condition sits at offset 3 — offset 2 is `5` for the
                // whole `235xx` family. Reading it there made `23502`
                // (not_null) and `23503` (foreign_key) answer
                // `UniqueViolation`, the third code to arrive in that family.
                // Measured through `dialect_matrix`'s foreign-key case: a
                // dangling reference came back as `UniqueViolation` on
                // PostgreSQL while SQLite and MySQL answered
                // `ForeignKeyViolation`.
                '3' => if (sqlstate.len >= 5) switch (sqlstate[3]) {
                    '0' => switch (sqlstate[4]) {
                        '5' => error.UniqueViolation, // 23505 unique_violation
                        '2' => error.NotNullViolation, // 23502 not_null_violation
                        '3' => error.ForeignKeyViolation, // 23503 foreign_key_violation
                        else => error.ExecFailed,
                    },
                    else => error.ExecFailed,
                } else error.ExecFailed,
                '2', '8' => error.ExecFailed,
                '5', 'D' => error.TxFailed,
                else => error.DriverFailed,
            },
            '3' => if (sqlstate[1] == 'D') error.ExecFailed else error.DriverFailed,
            '4' => switch (sqlstate[1]) {
                '0' => error.TxFailed,
                '2' => error.ExecFailed,
                else => error.DriverFailed,
            },
            '5' => switch (sqlstate[1]) {
                '3' => error.ConnectionFailed,
                '7', '8' => error.ExecFailed,
                else => error.DriverFailed,
            },
            else => error.DriverFailed,
        };
    }

    const PreparedInvalidation = enum {
        none,
        /// SQLSTATE `26000` (`invalid_sql_statement_name`): server no longer
        /// has this prepared statement, so drop the local handle without
        /// issuing `DEALLOCATE`.
        drop_local,
        /// SQLSTATE `0A000` (`cached plan must not change result type`):
        /// server still holds the prepared statement; `DEALLOCATE` when not in
        /// an aborted transaction, otherwise mark stale for eviction on the
        /// next non-aborted call.
        deallocate_or_mark_stale,
    };

    fn preparedInvalidationForSqlstate(sqlstate: ?[]const u8) PreparedInvalidation {
        const code = sqlstate orelse return .none;
        if (code.len < 5) return .none;
        if (std.mem.eql(u8, code[0..5], "26000")) return .drop_local;
        if (std.mem.eql(u8, code[0..5], "0A000")) return .deallocate_or_mark_stale;
        return .none;
    }

    fn evictCachedStmt(
        self: *PostgresDriver,
        cch: *PreparedCache(16, *PgStmt),
        target: *PgStmt,
        deallocate_server: bool,
    ) void {
        if (deallocate_server) {
            _ = evictCacheEntry(PreparedCache(16, *PgStmt), cch, target, self, releaseStmt);
        } else {
            _ = evictCacheEntry(PreparedCache(16, *PgStmt), cch, target, self, releaseStmtLocal);
        }
    }

    fn invalidatePreparedOnError(
        self: *PostgresDriver,
        cch: *PreparedCache(16, *PgStmt),
        prepared: PreparedCache(16, *PgStmt).Prepared,
        result: *c.PGresult,
        uncached_dealloc: *bool,
        uncached_local_free: *bool,
    ) void {
        const field = c.PQresultErrorField(result, c.PG_DIAG_SQLSTATE);
        const sqlstate: ?[]const u8 = if (field) |f| std.mem.span(f) else null;
        switch (preparedInvalidationForSqlstate(sqlstate)) {
            .none => {},
            .drop_local => {
                if (prepared.cached) {
                    self.evictCachedStmt(cch, prepared.stmt, false);
                } else {
                    uncached_dealloc.* = false;
                    uncached_local_free.* = true;
                }
            },
            .deallocate_or_mark_stale => {
                const in_aborted_tx = c.PQtransactionStatus(self.conn) == c.PQTRANS_INERROR;
                if (prepared.cached) {
                    if (!in_aborted_tx) {
                        self.evictCachedStmt(cch, prepared.stmt, true);
                    } else {
                        prepared.stmt.stale = true;
                    }
                } else if (in_aborted_tx) {
                    uncached_dealloc.* = false;
                    uncached_local_free.* = true;
                }
            },
        }
    }

    pub fn exec(self: *PostgresDriver, sql: []const u8, args: []const Value) driver.Error!driver.Result {
        try self.ensureAlive();
        if (args.len > std.math.maxInt(c_int)) return error.BindFailed;
        const n_params: c_int = @intCast(args.len);
        self.session_dirty = true;
        var sql_z: SqlZ = .{};
        try sql_z.init(self.allocator, sql);
        defer sql_z.deinit(self.allocator);

        var params: PgBoundParams = .{};
        defer params.deinit(self.allocator);
        try params.init(self.allocator, args);

        // DDL invalidates every cached prepared statement. Skip eviction when
        // the connection is already in an aborted transaction (`PQTRANS_INERROR`):
        // `DEALLOCATE` fails with 25P02 there, so dropping local handles would
        // leave the server-side names behind and cause 42P05 after ROLLBACK.
        if (self.cache) |*cch| {
            if (cache_mod.isDDL(sql) and c.PQtransactionStatus(self.conn) != c.PQTRANS_INERROR) {
                cch.evictAll(self, releaseStmt);
            }
        }

        // Use named prepared statements when cache is enabled, we have args,
        // and the SQL fits in the cache's inline key (`<= 2048`). Oversized
        // SQL would never be cached and its `defer DEALLOCATE` fails with
        // 25P02 if execution aborts a transaction, leaving the content-hash
        // name permanently orphaned on the server (42P05); `PQexecParams`
        // handles it in a single round-trip with an unnamed statement.
        if (self.cache != null and args.len > 0 and sql.len <= 2048) {
            const cch = &self.cache.?;

            const pctx = PgPrepareCtx{
                .conn = self.conn,
                .allocator = self.allocator,
                .sql = sql_z.ptr,
                // Pass 0 so PostgreSQL infers parameter count/types from SQL
                // instead of locking a wrong caller `args.len` into the plan.
                .nParams = 0,
                .hash = std.hash.Wyhash.hash(0, sql),
            };

            var prepared = cch.getOrPrepare(sql, pctx, preparePgStmt, self, releaseStmt) catch |err| return self.noteError(driver.asDriverError(err));
            if (prepared.cached and prepared.stmt.stale and c.PQtransactionStatus(self.conn) != c.PQTRANS_INERROR) {
                self.evictCachedStmt(cch, prepared.stmt, true);
                prepared = cch.getOrPrepare(sql, pctx, preparePgStmt, self, releaseStmt) catch |err| return self.noteError(driver.asDriverError(err));
            }

            // The cache keeps the handle only when it had room for it. A
            // statement it could not keep is ours to release after the call —
            // otherwise the server-side statement outlives it, and the next
            // `PQprepare` under that name is the 42P05 failure.
            var uncached_dealloc = !prepared.cached;
            var uncached_local_free = false;
            defer {
                if (uncached_dealloc) {
                    releaseStmt(self, prepared.stmt);
                } else if (uncached_local_free) {
                    releaseStmtLocal(self, prepared.stmt);
                }
            }

            const res = c.PQexecPrepared(
                self.conn,
                prepared.stmt.name(),
                n_params,
                params.valuesPtr(),
                params.lengthsPtr(),
                params.formatsPtr(),
                0, // text results
            );
            if (res == null) {
                // Same contract as `setStatementTimeout` / `prepareCheck`: a
                // NULL result means libpq could not talk to the server (or
                // OOM'd). `errorFromNullResult` reports ConnectionFailed when
                // `PQstatus` is already bad (issue #12).
                logPgError(self.conn, "exec-prepared");
                return self.errorFromNullResult();
            }
            defer c.PQclear(res);

            const status = c.PQresultStatus(res);
            if (status != c.PGRES_COMMAND_OK and status != c.PGRES_TUPLES_OK) {
                const err = self.noteError(sqlstateToError(self.conn, res.?));
                logPgResultError(self.conn, res, "exec-prepared");
                self.invalidatePreparedOnError(cch, prepared, res.?, &uncached_dealloc, &uncached_local_free);
                return err;
            }

            const affected = c.PQcmdTuples(res);
            const reported = try reportedRowsFromCommandTag(if (affected) |a| std.mem.span(a) else "");

            var last_insert_id: ?i64 = null;
            if (c.PQntuples(res) > 0) {
                const oid_value = c.PQgetvalue(res, 0, 0);
                if (oid_value) |val| {
                    last_insert_id = std.fmt.parseInt(i64, std.mem.span(val), 10) catch null;
                }
            }

            return driver.Result{
                .rows_affected = reported.rows,
                .rows_affected_known = reported.known,
                .last_insert_id = last_insert_id,
            };
        }

        // Fallback: PQexecParams (no cache, or no args).
        const res = c.PQexecParams(
            self.conn,
            sql_z.ptr,
            n_params,
            null, // let libpq infer param types from text
            params.valuesPtr(),
            params.lengthsPtr(),
            params.formatsPtr(),
            0, // text results
        );
        if (res == null) {
            logPgError(self.conn, "exec");
            return self.errorFromNullResult();
        }
        defer c.PQclear(res);

        const status = c.PQresultStatus(res);
        if (status != c.PGRES_COMMAND_OK and status != c.PGRES_TUPLES_OK) {
            logPgResultError(self.conn, res, "exec");
            return self.noteError(sqlstateToError(self.conn, res.?));
        }

        const affected = c.PQcmdTuples(res);
        const reported = try reportedRowsFromCommandTag(if (affected) |a| std.mem.span(a) else "");

        // Get last insert id from RETURNING clause if present, or use oid
        var last_insert_id: ?i64 = null;
        if (c.PQntuples(res) > 0) {
            const oid_value = c.PQgetvalue(res, 0, 0);
            if (oid_value) |val| {
                last_insert_id = std.fmt.parseInt(i64, std.mem.span(val), 10) catch null;
            }
        }

        return driver.Result{
            .rows_affected = reported.rows,
            .rows_affected_known = reported.known,
            .last_insert_id = last_insert_id,
        };
    }

    pub fn query(self: *PostgresDriver, query_sql: []const u8, args: []const Value) !driver.Rows {
        try self.ensureAlive();
        if (args.len > std.math.maxInt(c_int)) return error.BindFailed;
        const n_params: c_int = @intCast(args.len);
        self.session_dirty = true;
        var sql_z: SqlZ = .{};
        try sql_z.init(self.allocator, query_sql);
        defer sql_z.deinit(self.allocator);

        var params: PgBoundParams = .{};
        defer params.deinit(self.allocator);
        try params.init(self.allocator, args);

        // Named prepared statements when the cache is on and there is something
        // to bind — the same mechanism `exec` uses. Unlike the SQLite/MySQL
        // query paths nothing is checked out here: the iterator holds the
        // `PGresult`, not the statement, and `PQexecPrepared` has finished
        // executing the statement by the time it returns, so a cached handle
        // simply stays put and one the cache could not keep is released when
        // this scope ends.
        // Same 2048-byte cacheability gate as `exec`: oversized SQL goes
        // straight through `PQexecParams` so an aborted transaction cannot
        // leave an un-DEALLOCATEd content-hash statement on the server (42P05).
        if (self.cache != null and args.len > 0 and query_sql.len <= 2048) {
            const cch = &self.cache.?;

            const pctx = PgPrepareCtx{
                .conn = self.conn,
                .allocator = self.allocator,
                .sql = sql_z.ptr,
                // Pass 0 so PostgreSQL infers parameter count/types from SQL
                // instead of locking a wrong caller `args.len` into the plan.
                .nParams = 0,
                .hash = std.hash.Wyhash.hash(0, query_sql),
            };

            var prepared = cch.getOrPrepare(query_sql, pctx, preparePgStmt, self, releaseStmt) catch |err| return self.noteError(driver.asDriverError(err));
            if (prepared.cached and prepared.stmt.stale and c.PQtransactionStatus(self.conn) != c.PQTRANS_INERROR) {
                self.evictCachedStmt(cch, prepared.stmt, true);
                prepared = cch.getOrPrepare(query_sql, pctx, preparePgStmt, self, releaseStmt) catch |err| return self.noteError(driver.asDriverError(err));
            }

            // The cache keeps the handle only when it had room for it. A
            // statement it could not keep is ours to release after the call —
            // otherwise the server-side statement outlives it, and the next
            // `PQprepare` under that name is the 42P05 failure.
            var uncached_dealloc = !prepared.cached;
            var uncached_local_free = false;
            defer {
                if (uncached_dealloc) {
                    releaseStmt(self, prepared.stmt);
                } else if (uncached_local_free) {
                    releaseStmtLocal(self, prepared.stmt);
                }
            }

            const res = c.PQexecPrepared(
                self.conn,
                prepared.stmt.name(),
                n_params,
                params.valuesPtr(),
                params.lengthsPtr(),
                params.formatsPtr(),
                if (self.result_format == .binary) 1 else 0,
            );
            if (res == null) {
                logPgError(self.conn, "query-prepared");
                return self.errorFromNullResult();
            }
            errdefer c.PQclear(res);

            const status = c.PQresultStatus(res);
            if (status != c.PGRES_TUPLES_OK) {
                const err = self.noteError(sqlstateToError(self.conn, res.?));
                // Same quiet list as the PQexecParams path below: timeouts and
                // constraint violations are intended outcomes (e.g. upsert
                // probing for UniqueViolation), not faults.
                if (err != error.QueryTimeout and err != error.UniqueViolation and
                    err != error.NotNullViolation and err != error.ForeignKeyViolation)
                {
                    logPgResultError(self.conn, res, "query-prepared");
                }
                self.invalidatePreparedOnError(cch, prepared, res.?, &uncached_dealloc, &uncached_local_free);
                return err;
            }

            const rows_ptr = try self.allocator.create(PostgresRows);
            errdefer self.allocator.destroy(rows_ptr);
            rows_ptr.* = PostgresRows{
                .result = res.?,
                .allocator = self.allocator,
                .row_index = 0,
                .num_rows = @intCast(c.PQntuples(res)),
                .num_fields = @intCast(c.PQnfields(res)),
                .bytea_bufs = .empty,
                .bytea_retired = .empty,
            };
            // result ownership transferred to PostgresRows
            _ = &res;

            return driver.Rows{
                .ptr = rows_ptr,
                .vtable = &PostgresRows.vtable,
            };
        }

        // Fallback: PQexecParams (no cache, or no args).
        const res = c.PQexecParams(
            self.conn,
            sql_z.ptr,
            n_params,
            null,
            params.valuesPtr(),
            params.lengthsPtr(),
            params.formatsPtr(),
            if (self.result_format == .binary) 1 else 0,
        );
        if (res == null) {
            logPgError(self.conn, "query");
            return self.errorFromNullResult();
        }
        errdefer c.PQclear(res);

        const status = c.PQresultStatus(res);
        if (status != c.PGRES_TUPLES_OK) {
            const err = self.noteError(sqlstateToError(self.conn, res.?));
            // A statement timeout is the intended outcome of withTimeout,
            // not a fault — don't log it as an error.
            // Timeouts and constraint violations are intended outcomes
            // (e.g. upsert probing for UniqueViolation) — don't log them
            // as errors.
            if (err != error.QueryTimeout and err != error.UniqueViolation and
                err != error.NotNullViolation and err != error.ForeignKeyViolation)
            {
                logPgResultError(self.conn, res, "query");
            }
            return err;
        }

        const rows_ptr = try self.allocator.create(PostgresRows);
        errdefer self.allocator.destroy(rows_ptr);
        rows_ptr.* = PostgresRows{
            .result = res.?,
            .allocator = self.allocator,
            .row_index = 0,
            .num_rows = @intCast(c.PQntuples(res)),
            .num_fields = @intCast(c.PQnfields(res)),
            .bytea_bufs = .empty,
            .bytea_retired = .empty,
        };
        // result ownership transferred to PostgresRows
        _ = &res;

        return driver.Rows{
            .ptr = rows_ptr,
            .vtable = &PostgresRows.vtable,
        };
    }

    /// Active `COPY <table> (<cols>) FROM STDIN` bulk-ingestion stream.
    ///
    /// Stream rows via `writeRow` (chunked in 64 KiB network writes so arbitrarily
    /// large batches stay bounded in memory), then call `finish()` to complete
    /// ingestion and receive the server's inserted row count. Always pair with
    /// `defer copy.deinit()` so an early return or error aborts the server-side
    /// COPY state cleanly without wedging the connection.
    pub const CopyIn = struct {
        driver: *PostgresDriver,
        col_count: usize,
        buf: std.ArrayListUnmanaged(u8) = .empty,
        active: bool = true,

        const flush_threshold: usize = 64 * 1024;

        /// Encode one row in PostgreSQL COPY text format and flush when the
        /// staging buffer reaches 64 KiB.
        pub fn writeRow(self: *CopyIn, values: []const Value) driver.Error!void {
            if (!self.active) return error.ProtocolError;
            if (values.len != self.col_count) return error.ParamCountMismatch;
            const prev_len = self.buf.items.len;
            appendCopyTextRow(&self.buf, self.driver.allocator, values) catch |err| {
                self.buf.items.len = prev_len;
                return self.driver.noteError(driver.asDriverError(err));
            };
            if (self.buf.items.len >= flush_threshold) {
                try self.flush();
            }
        }

        /// Flush buffered COPY data to libpq.
        pub fn flush(self: *CopyIn) driver.Error!void {
            if (!self.active or self.buf.items.len == 0) return;
            var offset: usize = 0;
            while (offset < self.buf.items.len) {
                const remaining = self.buf.items.len - offset;
                const chunk_len: usize = @min(remaining, @as(usize, std.math.maxInt(c_int)));
                const rc = c.PQputCopyData(
                    self.driver.conn,
                    @ptrCast(self.buf.items.ptr + offset),
                    @intCast(chunk_len),
                );
                if (rc != 1) {
                    logPgError(self.driver.conn, "copy-put-data");
                    if (c.PQstatus(self.driver.conn) != c.CONNECTION_OK) {
                        self.abort();
                        return self.driver.noteError(error.ConnectionFailed);
                    }
                    self.active = false;
                    const end_rc = c.PQputCopyEnd(self.driver.conn, "aborted by client");
                    var err: driver.Error = error.ExecFailed;
                    if (c.PQgetResult(self.driver.conn)) |res| {
                        const st = c.PQresultStatus(res);
                        if (st == c.PGRES_COPY_IN or st == c.PGRES_COPY_OUT or st == c.PGRES_COPY_BOTH) {
                            c.PQclear(res);
                            self.driver.dead = true;
                        } else {
                            defer c.PQclear(res);
                            if (st != c.PGRES_COMMAND_OK) {
                                err = sqlstateToError(self.driver.conn, res);
                            }
                            if (!drainCopyResults(self.driver.conn)) {
                                self.driver.dead = true;
                            }
                        }
                    } else if (c.PQstatus(self.driver.conn) != c.CONNECTION_OK) {
                        err = error.ConnectionFailed;
                    }
                    if (end_rc != 1 or c.PQstatus(self.driver.conn) != c.CONNECTION_OK) {
                        self.driver.dead = true;
                        if (c.PQstatus(self.driver.conn) != c.CONNECTION_OK) err = error.ConnectionFailed;
                    }
                    return self.driver.noteError(err);
                }
                offset += chunk_len;
            }
            self.buf.clearRetainingCapacity();
        }

        /// Flush remaining bytes, signal end-of-copy (`PQputCopyEnd`), and
        /// return the number of rows ingested by PostgreSQL.
        pub fn finish(self: *CopyIn) driver.Error!usize {
            if (!self.active) return error.ProtocolError;
            try self.flush();
            self.active = false;
            const end_rc = c.PQputCopyEnd(self.driver.conn, null);
            if (end_rc != 1) {
                logPgError(self.driver.conn, "copy-put-end");
                const drained = drainCopyResults(self.driver.conn);
                const bad_conn = c.PQstatus(self.driver.conn) != c.CONNECTION_OK;
                if (bad_conn or !drained) self.driver.dead = true;
                const err: driver.Error = if (bad_conn)
                    error.ConnectionFailed
                else
                    error.ExecFailed;
                return self.driver.noteError(err);
            }
            const res = c.PQgetResult(self.driver.conn);
            if (res == null) {
                logPgError(self.driver.conn, "copy-result");
                return self.driver.errorFromNullResult();
            }
            defer c.PQclear(res);
            // Drain any trailing NULL-terminated results so the connection is idle.
            if (!drainCopyResults(self.driver.conn)) {
                self.driver.dead = true;
            }

            const status = c.PQresultStatus(res);
            if (status != c.PGRES_COMMAND_OK) {
                const err = self.driver.noteError(sqlstateToError(self.driver.conn, res.?));
                if (err != error.QueryTimeout and err != error.UniqueViolation and
                    err != error.NotNullViolation and err != error.ForeignKeyViolation)
                {
                    logPgResultError(self.driver.conn, res, "copy-finish");
                }
                return err;
            }

            const tuples_ptr = c.PQcmdTuples(res);
            const tag: []const u8 = if (tuples_ptr != null) std.mem.span(tuples_ptr) else "";
            const reported = reportedRowsFromCommandTag(tag) catch return self.driver.noteError(error.DriverFailed);
            return reported.rows;
        }

        /// Abort an in-progress COPY stream so the connection leaves
        /// `PGRES_COPY_IN` and can execute further statements.
        pub fn abort(self: *CopyIn) void {
            if (!self.active) return;
            self.active = false;
            const end_rc = c.PQputCopyEnd(self.driver.conn, "aborted by client");
            const drained = drainCopyResults(self.driver.conn);
            if (end_rc != 1 or !drained or c.PQstatus(self.driver.conn) != c.CONNECTION_OK) {
                self.driver.dead = true;
            }
        }

        /// Release staging buffer and abort if `finish()` was not called.
        pub fn deinit(self: *CopyIn) void {
            if (self.active) self.abort();
            self.buf.deinit(self.driver.allocator);
            self.buf = .empty;
        }
    };

    /// Begin a streaming `COPY "table" ("col1", ...) FROM STDIN` session.
    ///
    /// Table names may be 1- or 2-segment identifiers (`table` or `schema.table`)
    /// validated via `validateCopyTableIdent`; column names must be single
    /// identifiers validated via `sql_ident.validateIdent`. All segments are
    /// double-quoted; callers must not pass unvalidated SQL expressions.
    pub fn beginCopyIn(
        self: *PostgresDriver,
        table: []const u8,
        columns: []const []const u8,
    ) driver.Error!CopyIn {
        try self.ensureAlive();
        if (columns.len == 0) return error.QueryFailed;
        validateCopyTableIdent(table) catch return error.QueryFailed;
        for (columns) |col| {
            // Column names in `COPY t (col, ...)` must be unqualified single identifiers.
            if (std.mem.indexOfScalar(u8, col, '.') != null) return error.QueryFailed;
            sql_ident.validateIdent(col) catch return error.QueryFailed;
        }

        if (c.PQtransactionStatus(self.conn) != c.PQTRANS_INERROR) {
            try self.applyStatementTimeout(null);
        }

        var stmt_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer stmt_buf.deinit(self.allocator);
        try buildCopyStatement(&stmt_buf, self.allocator, table, columns);
        try stmt_buf.append(self.allocator, 0);

        self.session_dirty = true;
        const res = c.PQexec(self.conn, @ptrCast(stmt_buf.items.ptr));
        if (res == null) {
            logPgError(self.conn, "copy-begin");
            return self.errorFromNullResult();
        }
        defer c.PQclear(res);

        if (c.PQresultStatus(res) != c.PGRES_COPY_IN) {
            const err = self.noteError(sqlstateToError(self.conn, res.?));
            logPgResultError(self.conn, res, "copy-begin");
            return err;
        }

        return CopyIn{
            .driver = self,
            .col_count = columns.len,
        };
    }

    /// Bulk-ingest `rows` into `table` using PostgreSQL's `COPY ... FROM STDIN`
    /// protocol and return the inserted row count.
    pub fn copyFrom(
        self: *PostgresDriver,
        table: []const u8,
        columns: []const []const u8,
        rows: []const []const Value,
    ) driver.Error!usize {
        var copy = try self.beginCopyIn(table, columns);
        defer copy.deinit();
        for (rows) |row| {
            try copy.writeRow(row);
        }
        return try copy.finish();
    }

    pub fn ping(self: *PostgresDriver) !void {
        // Health probes must mark a broken socket dead, or the pool recycles
        // the corpse and a readiness endpoint that only calls `ping()` stays
        // unhealthy forever (every borrow gets the same entry). See #3.
        try self.ensureAlive();
        const result = c.PQexec(self.conn, "SELECT 1");
        defer c.PQclear(result);
        if (result == null or c.PQresultStatus(result) != c.PGRES_TUPLES_OK) {
            logPgError(self.conn, "ping");
            // Same dead rule as `noteError`, without changing the ping-local
            // error name (`toDriverError` maps `PostgresPingFailed` →
            // `PingFailed`; returning `PingFailed` here would fall through
            // to `DriverFailed`).
            if (c.PQstatus(self.conn) != c.CONNECTION_OK) self.dead = true;
            return error.PostgresPingFailed;
        }
    }

    /// Parse and plan `sql` on the server with `args` parameters, then discard
    /// the unnamed prepared statement: `PQprepare` sends Parse + Describe and
    /// stops there, so nothing in `sql` runs.
    ///
    /// `PQprepare` treats `nParams == 0` as "infer", not as "no parameters", so
    /// the parameter count is read back with `PQdescribePrepared` instead of
    /// being taken from `args.len`. That also catches the opposite case —
    /// PostgreSQL accepts a Parse that declares more parameters than the
    /// statement uses, so without the Describe an over-supplied `args` would go
    /// unnoticed here (`PQexecParams` accepts it too, but MySQL's driver and
    /// SQLite's parameter list do not, and one answer across the three is worth
    /// more than matching PostgreSQL's laxity).
    ///
    /// Not logged, unlike the exec path: a statement that fails to prepare is
    /// the expected outcome of a check.
    pub fn prepareCheck(self: *PostgresDriver, allocator: std.mem.Allocator, sql: []const u8, args: []const Value, out: *driver.CheckReport) driver.Error!void {
        try self.ensureAlive();
        if (args.len > std.math.maxInt(c_int)) return error.BindFailed;
        const n_params_in: c_int = @intCast(args.len);
        const sql_z = try self.allocator.dupeSentinel(u8, sql, 0);
        defer self.allocator.free(sql_z);

        const res = c.PQprepare(self.conn, "", sql_z.ptr, n_params_in, null) orelse {
            return self.errorFromNullResult();
        };
        defer c.PQclear(res);

        if (c.PQresultStatus(res) != c.PGRES_COMMAND_OK) {
            if (c.PQstatus(self.conn) != c.CONNECTION_OK) return self.noteError(error.ConnectionFailed);
            const sqlstate = try dupeSqlstate(allocator, res);
            errdefer if (sqlstate) |s| allocator.free(s);
            const message = try allocator.dupe(u8, std.mem.span(c.PQresultErrorMessage(res)));
            out.* = .{
                .kind = .prepare_failed,
                .sqlstate = sqlstate,
                .message = message,
            };
            return;
        }

        // A statement that prepared is a statement that prepares; a Describe
        // that fails is not evidence against it, so the count is left unknown
        // rather than turned into a verdict.
        const described = c.PQdescribePrepared(self.conn, "") orelse {
            out.* = .{ .kind = .ok };
            return;
        };
        defer c.PQclear(described);
        if (c.PQresultStatus(described) != c.PGRES_COMMAND_OK) {
            out.* = .{ .kind = .ok };
            return;
        }

        const n_params: usize = @intCast(c.PQnparams(described));
        out.* = if (n_params == args.len)
            .{ .kind = .ok, .param_count = n_params }
        else
            .{ .kind = .param_mismatch, .param_count = n_params };
    }

    /// Returns true if the connection currently has an active transaction.
    pub fn inTransaction(self: *PostgresDriver) bool {
        const status = c.PQtransactionStatus(self.conn);
        return status != c.PQTRANS_IDLE and status != c.PQTRANS_UNKNOWN;
    }

    pub fn beginTx(self: *PostgresDriver) !driver.Tx {
        try self.ensureAlive();
        self.session_dirty = true;

        const tx_ptr = try self.allocator.create(PostgresTx);
        errdefer self.allocator.destroy(tx_ptr);
        tx_ptr.* = PostgresTx{
            .driver = self,
            .state = .active,
        };

        _ = try self.exec("BEGIN", &.{});

        return driver.Tx{
            .inner = self.asDriver(),
            .commitFn = PostgresTx.commit,
            .rollbackFn = PostgresTx.rollback,
            .deinitFn = PostgresTx.deinit,
            .savepointFn = struct {
                fn f(ptr: *anyopaque, name: []const u8) driver.Error!void {
                    const tx: *PostgresTx = @ptrCast(@alignCast(ptr));
                    if (tx.state != .active) return error.TxFailed;
                    return execSavepointStmt(tx.driver, "SAVEPOINT", name) catch |err| return toDriverError(err);
                }
            }.f,
            .savepointRollbackFn = struct {
                fn f(ptr: *anyopaque, name: []const u8) driver.Error!void {
                    const tx: *PostgresTx = @ptrCast(@alignCast(ptr));
                    if (tx.state != .active) return error.TxFailed;
                    execSavepointStmt(tx.driver, "ROLLBACK TO", name) catch |err| return toDriverError(err);
                    tx.driver.current_statement_timeout = .unknown;
                }
            }.f,
            .savepointReleaseFn = struct {
                fn f(ptr: *anyopaque, name: []const u8) driver.Error!void {
                    const tx: *PostgresTx = @ptrCast(@alignCast(ptr));
                    if (tx.state != .active) return error.TxFailed;
                    return execSavepointStmt(tx.driver, "RELEASE", name) catch |err| return toDriverError(err);
                }
            }.f,
            .ptr = tx_ptr,
        };
    }

    /// Open a nested savepoint on an already-active transaction.
    pub fn beginSavepoint(self: *PostgresDriver, name: []const u8) !driver.Tx {
        try sql_ident.validateIdent(name);
        // Allocate handle + name before emitting SAVEPOINT so an OOM cannot
        // leave an orphan savepoint open on the connection (matching beginTx).
        const sp = try self.allocator.create(PostgresSavepoint);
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
                    const s: *PostgresSavepoint = @ptrCast(@alignCast(ptr));
                    return s.commit() catch |err| return toDriverError(err);
                }
            }.f,
            .rollbackFn = struct {
                fn f(ptr: *anyopaque) driver.Error!void {
                    const s: *PostgresSavepoint = @ptrCast(@alignCast(ptr));
                    return s.rollback() catch |err| return toDriverError(err);
                }
            }.f,
            .deinitFn = struct {
                fn f(ptr: *anyopaque) void {
                    const s: *PostgresSavepoint = @ptrCast(@alignCast(ptr));
                    s.deinit();
                }
            }.f,
            .ptr = sp,
        };
    }

    pub fn asDriver(self: *PostgresDriver) driver.Driver {
        return driver.Driver{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable = driver.Driver.VTable{
        .exec = struct {
            fn f(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext, q: []const u8, a: []const Value) driver.Error!driver.Result {
                const self_ptr: *PostgresDriver = @ptrCast(@alignCast(ptr));
                // Do not send `SET statement_timeout` when the transaction is
                // aborted (`PQTRANS_INERROR`): PostgreSQL rejects SET with
                // 25P02, which would block `ROLLBACK` / `ROLLBACK TO SAVEPOINT`.
                // Also skip for `ROLLBACK`, which reverts transactional SETs
                // anyway — but DO run it for a non-aborted `COMMIT` so a prior
                // short SELECT timeout does not kill a slow COMMIT.
                const tx_status = c.PQtransactionStatus(self_ptr.conn);
                const kw = cache_mod.firstKeyword(q);
                const is_rollback = std.ascii.eqlIgnoreCase(kw, "ROLLBACK");
                const is_rollback_or_commit = is_rollback or std.ascii.eqlIgnoreCase(kw, "COMMIT");
                if (tx_status != c.PQTRANS_INERROR and !is_rollback) {
                    try self_ptr.applyStatementTimeout(ctx);
                }
                const res = self_ptr.exec(q, a) catch |err| {
                    if (tx_status == c.PQTRANS_INERROR or is_rollback_or_commit) {
                        self_ptr.current_statement_timeout = .unknown;
                    }
                    return toDriverError(err);
                };
                if (tx_status == c.PQTRANS_INERROR or is_rollback_or_commit) {
                    // ROLLBACK (or COMMIT on an aborted tx) reverts transactional
                    // SET statement_timeout; force the next query to re-sync.
                    self_ptr.current_statement_timeout = .unknown;
                }
                return res;
            }
        }.f,
        .query = struct {
            fn f(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext, q: []const u8, a: []const Value) driver.Error!driver.Rows {
                const self_ptr: *PostgresDriver = @ptrCast(@alignCast(ptr));
                // See note in .exec above.
                try self_ptr.applyStatementTimeout(ctx);
                return self_ptr.query(q, a) catch |err| return toDriverError(err);
            }
        }.f,
        .prepareCheck = struct {
            fn f(ptr: *anyopaque, allocator: std.mem.Allocator, q: []const u8, a: []const Value, out: *driver.CheckReport) driver.Error!void {
                const self_ptr: *PostgresDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.prepareCheck(allocator, q, a, out);
            }
        }.f,
        .beginTx = struct {
            fn f(ptr: *anyopaque) driver.Error!driver.Tx {
                const self_ptr: *PostgresDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.beginTx() catch |err| return toDriverError(err);
            }
        }.f,
        .close = struct {
            fn f(ptr: *anyopaque) void {
                const self_ptr: *PostgresDriver = @ptrCast(@alignCast(ptr));
                self_ptr.close();
            }
        }.f,
        .dialect = struct {
            fn f(_: *anyopaque) Dialect {
                return Dialect.postgres;
            }
        }.f,
        .ping = struct {
            fn f(ptr: *anyopaque) driver.Error!void {
                const self_ptr: *PostgresDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.ping() catch |err| return toDriverError(err);
            }
        }.f,
        .inTransaction = struct {
            fn f(ptr: *anyopaque) bool {
                const self_ptr: *PostgresDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.inTransaction();
            }
        }.f,
        .beginSavepoint = struct {
            fn f(ptr: *anyopaque, name: []const u8) driver.Error!driver.Tx {
                const self_ptr: *PostgresDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.beginSavepoint(name) catch |err| return toDriverError(err);
            }
        }.f,
    };
};

/// Everything `PQprepare` needs, captured once per call site (`exec` and
/// `query` both run through the statement cache's `prepareFn`, which takes a
/// single context value).
const PgPrepareCtx = struct {
    conn: *c.PGconn,
    allocator: std.mem.Allocator,
    sql: [*:0]const u8,
    nParams: c_int,
    /// Content hash of the SQL: the name is `p_<hash>`, so the same SQL
    /// prepared again after a `DEALLOCATE` reuses its name.
    hash: u64,
};

/// `prepareFn` for the statement cache shared by `exec` and `query`:
/// `PQprepare` the SQL under its content-hash name. The SQL text rides in the
/// context (the cache keys on it), so the cache's second argument is ignored.
fn preparePgStmt(ctx: PgPrepareCtx, s: []const u8) !*PostgresDriver.PgStmt {
    _ = s;
    const stmt = try ctx.allocator.create(PostgresDriver.PgStmt);
    errdefer ctx.allocator.destroy(stmt);
    stmt.name_buf = std.mem.zeroes([20]u8);
    const name_str = std.fmt.bufPrint(&stmt.name_buf, "p_{x}", .{ctx.hash}) catch {
        zent_log.err("postgres: bufPrint for prepared name failed", .{});
        return error.DriverFailed;
    };
    stmt.name_len = @intCast(name_str.len);
    const res = c.PQprepare(ctx.conn, stmt.name(), ctx.sql, ctx.nParams, null) orelse {
        PostgresDriver.logPgError(ctx.conn, "PQprepare");
        if (c.PQstatus(ctx.conn) != c.CONNECTION_OK) return error.ConnectionFailed;
        return error.DriverFailed;
    };
    if (c.PQresultStatus(res) != c.PGRES_COMMAND_OK) {
        PostgresDriver.logPgError(ctx.conn, "PQprepare");
        const err = PostgresDriver.sqlstateToError(ctx.conn, res);
        c.PQclear(res);
        return err;
    }
    stmt.prep = res;
    stmt.stale = false;
    return stmt;
}

/// Remove a single non-taken cache entry matching `target` while preserving
/// `PreparedCache`'s LRU order permutation, invoking `deinitFn` and counting
/// the invalidation.
fn evictCacheEntry(
    comptime CacheType: type,
    cch: *CacheType,
    target: anytype,
    deinitCtx: anytype,
    deinitFn: anytype,
) bool {
    var found_idx: ?usize = null;
    for (0..cch.len) |i| {
        if (!cch.taken[i] and cch.stmts[i] == target) {
            found_idx = i;
            break;
        }
    }
    const idx = found_idx orelse return false;
    const last = cch.len - 1;
    deinitFn(deinitCtx, cch.stmts[idx]);
    _ = cch.counts.invalidations.fetchAdd(1, .monotonic);

    if (idx != last) {
        cch.sql_hashes[idx] = cch.sql_hashes[last];
        cch.sql_lens[idx] = cch.sql_lens[last];
        cch.taken[idx] = cch.taken[last];
        cch.stmts[idx] = cch.stmts[last];
        @memcpy(cch.sql_bufs[idx][0..cch.sql_lens[last]], cch.sql_bufs[last][0..cch.sql_lens[last]]);
    }

    var write_i: usize = 0;
    for (0..cch.len) |read_i| {
        const slot = cch.order[read_i];
        if (slot == idx) continue;
        cch.order[write_i] = if (slot == last) idx else slot;
        write_i += 1;
    }
    cch.len = last;
    return true;
}

/// Release a cached statement: drop the server-side prepared statement, then
/// the `PGresult` and the handle that carries the name.
///
/// `DEALLOCATE` (not `PQclosePrepared`, which needs libpq 17) is what makes the
/// content-hash name reusable — see `PgStmt`. A failure is expected on teardown
/// and after a lost connection, so it is a warning: the local resources are
/// released either way, and one of them leaking would be worse than a noisy
/// log.
fn releaseStmt(ctx: *PostgresDriver, s: *PostgresDriver.PgStmt) void {
    // Zeroed (there is no `bufPrintZ` in this std) so the byte after the
    // command is the NUL `PQexec` reads to: the command is at most 31 bytes.
    var cmd_buf: [40]u8 = std.mem.zeroes([40]u8);
    if (std.fmt.bufPrint(&cmd_buf, "DEALLOCATE \"{s}\"", .{s.name()})) |cmd| {
        const res = c.PQexec(ctx.conn, cmd.ptr);
        if (res) |r| {
            if (c.PQresultStatus(r) != c.PGRES_COMMAND_OK) PostgresDriver.logPgError(ctx.conn, "DEALLOCATE");
            c.PQclear(r);
        } else PostgresDriver.logPgError(ctx.conn, "DEALLOCATE");
    } else |_| {}
    releaseStmtLocal(ctx, s);
}

/// Release only the client-side `PGresult` and `PgStmt` handle without issuing
/// `DEALLOCATE` (used on SQLSTATE `26000` where the statement is already absent
/// on the server, or inside an aborted transaction).
fn releaseStmtLocal(ctx: *PostgresDriver, s: *PostgresDriver.PgStmt) void {
    c.PQclear(s.prep);
    ctx.allocator.destroy(s);
}

fn execSavepointStmt(d: *PostgresDriver, stmt: []const u8, name: []const u8) !void {
    try sql_ident.validateIdent(name);
    const sql = try d.allocator.print("{s} \"{s}\"", .{ stmt, name });
    defer d.allocator.free(sql);
    _ = try d.exec(sql, &.{});
}

const PostgresSavepoint = struct {
    driver: *PostgresDriver,
    name: []u8,
    active: bool,

    fn commit(self: *PostgresSavepoint) !void {
        if (!self.active) return error.TxFailed;
        try execSavepointStmt(self.driver, "RELEASE SAVEPOINT", self.name);
        self.active = false;
    }

    fn rollback(self: *PostgresSavepoint) !void {
        if (!self.active) return;
        try execSavepointStmt(self.driver, "ROLLBACK TO SAVEPOINT", self.name);
        self.driver.current_statement_timeout = .unknown;
        try execSavepointStmt(self.driver, "RELEASE SAVEPOINT", self.name);
        self.active = false;
    }

    fn deinit(self: *PostgresSavepoint) void {
        self.rollback() catch |err| {
            zent_log.warn("postgres savepoint deinit: rollback failed ({s})", .{@errorName(err)});
        };
        self.driver.allocator.free(self.name);
        self.driver.allocator.destroy(self);
    }
};

const PostgresTx = struct {
    driver: *PostgresDriver,
    state: enum { active, committed, rolled_back },

    fn commit(ptr: *anyopaque) driver.Error!void {
        const self: *PostgresTx = @ptrCast(@alignCast(ptr));
        if (self.state != .active) return error.TxFailed;
        const was_aborted = c.PQtransactionStatus(self.driver.conn) == c.PQTRANS_INERROR;
        if (!was_aborted) {
            self.driver.applyStatementTimeout(null) catch |err| {
                self.driver.current_statement_timeout = .unknown;
                return toDriverError(err);
            };
        }
        _ = self.driver.exec(if (was_aborted) "ROLLBACK" else "COMMIT", &.{}) catch |err| {
            self.driver.current_statement_timeout = .unknown;
            if (c.PQtransactionStatus(self.driver.conn) == c.PQTRANS_IDLE) {
                self.state = .rolled_back;
            }
            return toDriverError(err);
        };
        if (was_aborted) {
            // An aborted PostgreSQL transaction cannot commit: `COMMIT` on
            // `PQTRANS_INERROR` silently rolls back on the server, so issue
            // `ROLLBACK`, reset timeout tracking, and report `TxFailed`.
            self.driver.current_statement_timeout = .unknown;
            self.state = .rolled_back;
            return error.TxFailed;
        }
        self.state = .committed;
    }

    fn rollback(ptr: *anyopaque) driver.Error!void {
        const self: *PostgresTx = @ptrCast(@alignCast(ptr));
        if (self.state != .active) return;
        _ = self.driver.exec("ROLLBACK", &.{}) catch |err| return toDriverError(err);
        self.driver.current_statement_timeout = .unknown;
        self.state = .rolled_back;
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *PostgresTx = @ptrCast(@alignCast(ptr));
        if (self.state == .active) {
            // Same stance as SQLite/MySQL: a leaked transaction must be loud
            // even when the undo itself succeeds.
            zent_log.warn("postgres tx deinit without commit/rollback; rolling back", .{});
            _ = self.driver.exec("ROLLBACK", &.{}) catch |err| {
                zent_log.warn("postgres tx deinit: rollback failed ({s})", .{@errorName(err)});
            };
            self.driver.current_statement_timeout = .unknown;
        }
        self.driver.allocator.destroy(self);
    }
};

/// `bytea`'s OID in `pg_type` (PostgreSQL's `catalog/pg_type_d.h` spells it
/// `BYTEAOID`). libpq's public headers carry no catalog OIDs, so the number is
/// written here, at its single comparison, rather than pulled from a header the
/// build cannot promise.
const BYTEA_OID: c.Oid = 17;

/// The raw-byte length of a `bytea` in PostgreSQL's **hex** text form — `\x`
/// followed by two hex digits per byte — or null when `text` is not that form.
///
/// The escape form can never be mistaken for it: there a backslash is always
/// doubled (`\\`) and `x` is an ordinary character, so `\x` at the start
/// identifies the hex form unambiguously. A `\x` that is not followed by hex is
/// therefore not a `bytea` output at all (the server never produces one) and
/// answers null, which leaves the text undecoded rather than fabricating bytes.
fn byteaHexLen(text: []const u8) ?usize {
    if (text.len < 2 or text[0] != '\\' or text[1] != 'x') return null;
    const digits = text.len - 2;
    if (digits % 2 != 0) return null;
    for (text[2..]) |ch| {
        if (!std.ascii.isHex(ch)) return null;
    }
    return digits / 2;
}

/// The raw-byte length of a `bytea` in PostgreSQL's **escape** text form: every
/// character stands for itself, except `\nnn` (three octal digits) and `\\`,
/// which are one byte each.
fn byteaEscapeLen(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        if (text[i] != '\\') {
            i += 1;
        } else if (i + 4 <= text.len and isOctal3(text[i + 1 .. i + 4])) {
            i += 4;
        } else if (i + 1 < text.len) {
            i += 2; // `\\`: the only other escape the output routine emits
        } else {
            i += 1; // a trailing backslash, which output never produces
        }
    }
    return n;
}

fn isOctal3(triple: []const u8) bool {
    for (triple) |ch| {
        if (ch < '0' or ch > '7') return false;
    }
    return true;
}

fn hexVal(ch: u8) u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        // Unreachable: `byteaHexLen` rejected any text holding another digit.
        else => 0,
    };
}

/// Decode `text` into `out` — whose length must be exactly what `byteaHexLen`
/// or `byteaEscapeLen` answered for the same text — and return the filled part.
fn byteaDecodeInto(out: []u8, text: []const u8, hex: bool) []u8 {
    var n: usize = 0;
    if (hex) {
        var i: usize = 2;
        while (i + 1 < text.len) : (i += 2) {
            out[n] = (hexVal(text[i]) << 4) | hexVal(text[i + 1]);
            n += 1;
        }
        return out[0..n];
    }
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        if (text[i] != '\\') {
            out[n] = text[i];
            i += 1;
        } else if (i + 4 <= text.len and isOctal3(text[i + 1 .. i + 4])) {
            out[n] = (text[i + 1] - '0') * 64 + (text[i + 2] - '0') * 8 + (text[i + 3] - '0');
            i += 4;
        } else if (i + 1 < text.len) {
            out[n] = '\\';
            i += 2;
        } else {
            out[n] = '\\';
            i += 1;
        }
    }
    return out[0..n];
}

const PostgresRows = struct {
    result: *c.PGresult,
    allocator: std.mem.Allocator,
    row_index: c_int,
    num_rows: c_int,
    num_fields: c_int,
    /// Decode buffers for `bytea` columns, indexed by column, and the buffers a
    /// growth retired. Both are released by `deinit`.
    ///
    /// A `bytea` is the one type whose *text* form is not its value: the server
    /// sends `\xdeadbeef` for four bytes (see `byteaHexLen`), so reading it
    /// needs a decode and the decoded bytes need an owner. libpq's value buffer
    /// is not ours to write into, so the owner is here.
    ///
    /// One buffer **per column**, not one shared scratch: reading column 2 must
    /// not overwrite what column 1 of the same row just handed back — a caller
    /// may hold both, and `explainScanFailure` does. Growth allocates a *new*
    /// buffer and retires the old one instead of `realloc`ing it, so a slice
    /// already handed to a caller never moves: what a later read of the same
    /// column changes is its bytes, not its address. The retired buffers are
    /// freed wholesale at `deinit`, which bounds the waste at one geometric
    /// series per column over the life of the result set.
    bytea_bufs: std.ArrayListUnmanaged([]u8) = .empty,
    bytea_retired: std.ArrayListUnmanaged([]u8) = .empty,

    const vtable = driver.Rows.VTable{
        .next = next,
        .deinit = deinit,
        .nextError = null,
    };

    fn next(ptr: *anyopaque) ?driver.Row {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        if (self.row_index >= self.num_rows) return null;
        const row = driver.Row{
            .ptr = self,
            .vtable = &row_vtable,
        };
        self.row_index += 1;
        return row;
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        c.PQclear(self.result);
        const alloc = self.allocator;
        for (self.bytea_bufs.items) |buf| alloc.free(buf);
        for (self.bytea_retired.items) |buf| alloc.free(buf);
        self.bytea_bufs.deinit(alloc);
        self.bytea_retired.deinit(alloc);
        alloc.destroy(self);
    }

    const row_vtable = driver.Row.VTable{
        .columnCount = columnCount,
        .columnName = columnName,
        .getInt = getInt,
        .getFloat = getFloat,
        .getText = getText,
        .getBlob = getBlob,
        .getBool = getBool,
        .isNull = isNull,
        .columnType = columnType,
    };

    inline fn currentRow(self: *PostgresRows) c_int {
        return self.row_index - 1;
    }

    /// The column's text value, or null when the cell is NULL (or libpq has
    /// no value for it). getInt/getFloat/getText/getBool parse from this one
    /// copy; getBlob slices by `PQgetlength` instead of by the span, so its
    /// length source stays its own. A `bytea` reaches either one as its text
    /// form and is decoded on top of it (`decodedBytea`).
    fn textOf(self: *PostgresRows, index: usize) ?[]const u8 {
        if (self.num_fields <= 0 or index >= @as(usize, @intCast(self.num_fields))) return null;
        const row = self.currentRow();
        if (row < 0 or row >= self.num_rows) return null;
        const col: c_int = @intCast(index);
        if (c.PQgetisnull(self.result, row, col) != 0) return null;
        const val = c.PQgetvalue(self.result, row, col);
        if (val == null) return null;
        // O(1) length from libpq's result metadata instead of scanning for NUL.
        const length = c.PQgetlength(self.result, row, col);
        if (length < 0) return null;
        return val[0..@intCast(length)];
    }

    fn columnCount(ptr: *anyopaque) usize {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        return @intCast(self.num_fields);
    }

    fn columnName(ptr: *anyopaque, index: usize) []const u8 {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        if (self.num_fields <= 0 or index >= @as(usize, @intCast(self.num_fields))) return "";
        const name = c.PQfname(self.result, @intCast(index));
        if (name == null) return "";
        return std.mem.span(name);
    }

    fn columnType(ptr: *anyopaque, index: usize) driver.ColumnType {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        if (self.num_fields <= 0 or index >= @as(usize, @intCast(self.num_fields))) return .unknown;
        const row = self.currentRow();
        if (row < 0 or row >= self.num_rows) return .unknown;
        const col: c_int = @intCast(index);
        if (c.PQgetisnull(self.result, row, col) != 0) return .null;
        return pgOidColumnType(c.PQftype(self.result, col));
    }

    inline fn isBinaryColumn(self: *PostgresRows, index: usize) bool {
        return c.PQfformat(self.result, @intCast(index)) == 1;
    }

    fn getInt(ptr: *anyopaque, index: usize) ?i64 {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        const raw = self.textOf(index) orelse return null;
        if (self.isBinaryColumn(index)) {
            return decodeBinaryInt(c.PQftype(self.result, @intCast(index)), raw);
        }
        return std.fmt.parseInt(i64, raw, 10) catch null;
    }

    fn getFloat(ptr: *anyopaque, index: usize) ?f64 {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        const raw = self.textOf(index) orelse return null;
        if (self.isBinaryColumn(index)) {
            return decodeBinaryFloatWithAlloc(c.PQftype(self.result, @intCast(index)), raw, self.allocator);
        }
        return std.fmt.parseFloat(f64, raw) catch null;
    }

    /// The column's value as text.
    ///
    /// In text wire format, a `bytea` column is decoded to its raw bytes here
    /// as well, so that `getText` and `getBlob` mean the same thing for it. In
    /// binary wire format (`resultFormat = 1`), text/json/bytea columns return
    /// zero-copy views into `PGresult`, `jsonb` strips the 1-byte version header,
    /// and scalar/temporal/UUID/numeric values format into the per-column
    /// scratch buffer.
    fn getText(ptr: *anyopaque, index: usize) ?[]const u8 {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        const raw = self.textOf(index) orelse return null;
        if (self.isBinaryColumn(index)) {
            return self.decodeBinaryText(index, c.PQftype(self.result, @intCast(index)), raw);
        }
        if (!self.isByteaColumn(index)) return raw;
        return self.decodedBytea(index, raw);
    }

    /// The column's bytes: zero-copy raw wire bytes in binary format, or a
    /// decoded `bytea` / raw text slice in text format.
    fn getBlob(ptr: *anyopaque, index: usize) ?[]const u8 {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        const raw = self.textOf(index) orelse return null;
        if (self.isBinaryColumn(index)) return raw;
        if (!self.isByteaColumn(index)) return raw;
        return self.decodedBytea(index, raw);
    }

    fn decodeBinaryText(self: *PostgresRows, index: usize, oid: c.Oid, raw: []const u8) ?[]const u8 {
        switch (oid) {
            18, 19, 25, 114, 142, 1042, 1043, BYTEA_OID => return raw,
            3802 => return decodeBinaryJsonb(raw), // JSONBOID: 1-byte version (1) + UTF-8 JSON
            16 => { // BOOLOID
                if (raw.len != 1) return null;
                return if (raw[0] != 0) "true" else "false";
            },
            20, 21, 23, 26 => {
                const v = decodeBinaryInt(oid, raw) orelse return null;
                var tmp: [32]u8 = undefined;
                const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch return null;
                return self.copyToScratch(index, s);
            },
            700 => { // FLOAT4OID
                if (raw.len != 4) return null;
                const v: f32 = @bitCast(std.mem.readInt(u32, raw[0..4], .big));
                var tmp: [64]u8 = undefined;
                const s = formatPgFloatF32(v, &tmp);
                return self.copyToScratch(index, s);
            },
            701 => { // FLOAT8OID
                const v = decodeBinaryFloat(oid, raw) orelse return null;
                var tmp: [64]u8 = undefined;
                const s = formatPgFloat(v, &tmp);
                return self.copyToScratch(index, s);
            },
            2950 => { // UUIDOID
                var tmp: [36]u8 = undefined;
                const s = formatBinaryUuid(raw, &tmp) orelse return null;
                return self.copyToScratch(index, s);
            },
            1082 => { // DATEOID
                var tmp: [24]u8 = undefined;
                const s = formatBinaryDate(raw, &tmp) orelse return null;
                return self.copyToScratch(index, s);
            },
            1083 => { // TIMEOID
                var tmp: [24]u8 = undefined;
                const s = formatBinaryTime(raw, &tmp) orelse return null;
                return self.copyToScratch(index, s);
            },
            1266 => { // TIMETZOID: 8-byte us + 4-byte tz offset seconds west of UTC
                var tmp: [36]u8 = undefined;
                const s = formatBinaryTimeTz(raw, &tmp) orelse return null;
                return self.copyToScratch(index, s);
            },
            1114, 1184 => { // TIMESTAMP / TIMESTAMPTZ
                var tmp: [48]u8 = undefined;
                const s = formatBinaryTimestamp(raw, oid == 1184, &tmp) orelse return null;
                return self.copyToScratch(index, s);
            },
            1186 => { // INTERVALOID
                var tmp: [96]u8 = undefined;
                const s = formatBinaryInterval(raw, &tmp) orelse return null;
                return self.copyToScratch(index, s);
            },
            650, 869 => { // CIDROID, INETOID
                var tmp: [64]u8 = undefined;
                const s = formatBinaryInet(raw, oid == 650, &tmp) orelse return null;
                return self.copyToScratch(index, s);
            },
            1700 => { // NUMERICOID
                var out: std.ArrayListUnmanaged(u8) = .empty;
                defer out.deinit(self.allocator);
                appendBinaryNumeric(&out, self.allocator, raw) catch return null;
                return self.copyToScratch(index, out.items);
            },
            else => return raw,
        }
    }

    fn copyToScratch(self: *PostgresRows, index: usize, src: []const u8) ?[]const u8 {
        const buf = self.byteaScratch(index, src.len) catch |err| {
            zent_log.warn("postgres: cannot allocate {d}-byte binary decode scratch: {s}", .{ src.len, @errorName(err) });
            return null;
        };
        @memcpy(buf[0..src.len], src);
        return buf[0..src.len];
    }

    /// Whether column `index` arrived as `bytea` — the one case where the text
    /// value has to be decoded before it is the value.
    ///
    /// `PQftype` is the only place the type can come from: a text result carries
    /// no per-value type, and the driver does not parse the caller's SQL.
    fn isByteaColumn(self: *PostgresRows, index: usize) bool {
        return c.PQftype(self.result, @intCast(index)) == BYTEA_OID;
    }

    /// Column `index` decoded from its `bytea` text form, in that column's
    /// buffer (`bytea_bufs` documents the reuse and lifetime contract).
    ///
    /// Null when the buffer cannot be grown. `Row.getText`/`Row.getBlob` answer
    /// `?[]const u8` with no error channel, so an allocation failure is logged
    /// and answered as no value; handing back the still-encoded text instead
    /// would be a silently wrong *value*, which is the shape of the bug this
    /// decoding exists to fix.
    fn decodedBytea(self: *PostgresRows, index: usize, text: []const u8) ?[]const u8 {
        const hex_len = byteaHexLen(text);
        const need = hex_len orelse byteaEscapeLen(text);
        const buf = self.byteaScratch(index, need) catch |err| {
            zent_log.warn("postgres: cannot decode a {d}-byte bytea column: {s}", .{ need, @errorName(err) });
            return null;
        };
        return byteaDecodeInto(buf[0..need], text, hex_len != null);
    }

    /// A buffer of at least `need` bytes for column `index`, reused across rows.
    fn byteaScratch(self: *PostgresRows, index: usize, need: usize) error{OutOfMemory}![]u8 {
        while (self.bytea_bufs.items.len <= index) {
            try self.bytea_bufs.append(self.allocator, &.{});
        }
        const current = self.bytea_bufs.items[index];
        if (current.len >= need) return current;
        // A new allocation rather than `realloc`: a slice already handed to a
        // caller must not move under it. The old buffer is retired to be freed
        // by `deinit`.
        const cap = @max(need, current.len *| 2);
        const grown = try self.allocator.alloc(u8, cap);
        errdefer self.allocator.free(grown);
        if (current.len > 0) {
            try self.bytea_retired.append(self.allocator, current);
        }
        self.bytea_bufs.items[index] = grown;
        return grown;
    }

    fn getBool(ptr: *anyopaque, index: usize) ?bool {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        const raw = self.textOf(index) orelse return null;
        if (self.isBinaryColumn(index)) {
            return decodeBinaryBool(c.PQftype(self.result, @intCast(index)), raw);
        }
        // An empty text answers false, as the raw `val[0]` read of the NUL
        // terminator did; the length guard keeps the slice access in bounds.
        return raw.len != 0 and raw[0] == 't';
    }

    fn isNull(ptr: *anyopaque, index: usize) bool {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        if (self.num_fields <= 0 or index >= @as(usize, @intCast(self.num_fields))) return true;
        const row = self.currentRow();
        if (row < 0 or row >= self.num_rows) return true;
        return c.PQgetisnull(self.result, row, @intCast(index)) != 0;
    }
};

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "Postgres placeholder style" {
    var buf: [16]u8 = undefined;
    const ph = try Dialect.postgres.placeholder(&buf, 1);
    try std.testing.expectEqualStrings("$1", ph);
}

test "Postgres quote ident" {
    var buf: [64]u8 = undefined;
    const q = try Dialect.postgres.quoteIdent(&buf, "my_table");
    try std.testing.expectEqualStrings("\"my_table\"", q);
}

test "PostgresDriver cache field is optional" {
    // Verifies the cache field defaults to null and can be set.
    // `.{}`-style init with explicit placeholders: reading `cache` from an
    // `undefined` struct is UB and flaky across std/compiler versions.
    var drv: PostgresDriver = .{ .conn = undefined, .allocator = undefined };
    try std.testing.expect(drv.cache == null);

    drv.cache = PreparedCache(16, *PostgresDriver.PgStmt){};
    try std.testing.expect(drv.cache != null);
}

test "PostgresDriver cacheStats is null without a cache and reads the counters with one" {
    // No server needed: the accessor only reads the cache field, and the
    // counters are driven here by the cache's own entry points. The cache
    // never dereferences a handle, so a stack dummy stands in for a prepared
    // statement (the same shape the tests below use).
    var drv: PostgresDriver = .{ .conn = undefined, .allocator = undefined };
    try std.testing.expect(drv.cacheStats() == null);

    drv.cache = PreparedCache(16, *PostgresDriver.PgStmt){};
    var dummy_stmt = PostgresDriver.PgStmt{
        .name_buf = std.mem.zeroes([20]u8),
        .name_len = 0,
        .prep = @ptrFromInt(0x1),
    };
    const dummy: *PostgresDriver.PgStmt = &dummy_stmt;
    _ = try drv.cache.?.getOrPrepare("SELECT 1", dummy, struct {
        fn f(ctx: *PostgresDriver.PgStmt, _: []const u8) !*PostgresDriver.PgStmt {
            return ctx;
        }
    }.f, dummy, struct {
        fn f(_: *PostgresDriver.PgStmt, _: *PostgresDriver.PgStmt) void {}
    }.f);

    const st = drv.cacheStats().?;
    try std.testing.expectEqual(@as(usize, 1), st.misses);
    try std.testing.expectEqual(@as(usize, 1), st.prepares);
    try std.testing.expectEqual(@as(usize, 0), st.hits);
    try std.testing.expectEqual(@as(usize, 1), drv.cache.?.len);
}

test "PostgresDriver cache DDL eviction" {
    // DDL SQL should be detected and trigger cache eviction.
    var cch: PreparedCache(4, *PostgresDriver.PgStmt) = .{};
    try std.testing.expectEqual(@as(usize, 0), cch.len);

    // Manually insert an entry (simulate a prepared statement).
    // We use getOrPrepare with a no-op prepare that returns the dummy handle.
    var dummy_stmt = PostgresDriver.PgStmt{
        .name_buf = std.mem.zeroes([20]u8),
        .name_len = 0,
        .prep = @ptrFromInt(0x1),
    };
    const dummy: *PostgresDriver.PgStmt = &dummy_stmt;
    _ = cch.getOrPrepare(
        "SELECT 1",
        dummy,
        struct {
            fn f(ctx: *PostgresDriver.PgStmt, sql: []const u8) !*PostgresDriver.PgStmt {
                _ = sql;
                return ctx;
            }
        }.f,
        dummy,
        struct {
            fn f(ctx: *PostgresDriver.PgStmt, h: *PostgresDriver.PgStmt) void {
                _ = ctx;
                _ = h;
            }
        }.f,
    ) catch unreachable;
    try std.testing.expectEqual(@as(usize, 1), cch.len);

    // Simulate DDL: evict all.
    try std.testing.expect(cache_mod.isDDL("CREATE TABLE foo (id INT)"));
    try std.testing.expect(cache_mod.isDDL("ALTER TABLE foo ADD x INT"));
    try std.testing.expect(cache_mod.isDDL("DROP TABLE foo"));
    try std.testing.expect(!cache_mod.isDDL("INSERT INTO foo VALUES (1)"));

    cch.evictAll(dummy, struct {
        fn f(ctx: *PostgresDriver.PgStmt, h: *PostgresDriver.PgStmt) void {
            _ = ctx;
            _ = h;
        }
    }.f);
    try std.testing.expectEqual(@as(usize, 0), cch.len);
}

test "PostgresDriver cache getOrPrepare hit" {
    var cch: PreparedCache(4, *PostgresDriver.PgStmt) = .{};
    var prepare_count: usize = 0;

    // The cache stores the handle, it never dereferences it, so a stack dummy
    // stands in for a prepared statement here.
    var dummy_stmt = PostgresDriver.PgStmt{
        .name_buf = std.mem.zeroes([20]u8),
        .name_len = 0,
        .prep = @ptrFromInt(0x1),
    };
    const Ctx = struct {
        count: *usize,
        stmt: *PostgresDriver.PgStmt,
    };
    var ctx = Ctx{ .count = &prepare_count, .stmt = &dummy_stmt };

    const h1 = try cch.getOrPrepare("SELECT 1", &ctx, struct {
        fn f(ctx_: *Ctx, sql: []const u8) !*PostgresDriver.PgStmt {
            _ = sql;
            ctx_.count.* += 1;
            return ctx_.stmt;
        }
    }.f, &ctx, struct {
        fn f(ctx_: *Ctx, h: *PostgresDriver.PgStmt) void {
            _ = ctx_;
            _ = h;
        }
    }.f);
    try std.testing.expectEqual(@as(usize, 1), prepare_count);

    const h2 = try cch.getOrPrepare("SELECT 1", &ctx, struct {
        fn f(ctx_: *Ctx, sql: []const u8) !*PostgresDriver.PgStmt {
            _ = sql;
            ctx_.count.* += 1;
            return ctx_.stmt;
        }
    }.f, &ctx, struct {
        fn f(ctx_: *Ctx, h: *PostgresDriver.PgStmt) void {
            _ = ctx_;
            _ = h;
        }
    }.f);
    // Same SQL should hit cache, no new prepare.
    try std.testing.expectEqual(h1, h2);
    try std.testing.expectEqual(@as(usize, 1), prepare_count);
}

test "Postgres query-path shape: getOrPrepare hits share one entry and nothing is taken" {
    // `query()` reuses `exec`'s cache through the same `getOrPrepare`, and —
    // unlike the SQLite/MySQL query paths — never checks a statement out,
    // because the iterator holds the `PGresult`, not the statement. Pinned
    // here at the level a no-server test can reach: two back-to-back calls
    // share one cached handle, prepare once, and leave no entry marked taken
    // (a stray take would hide the entry from lookups and eviction).
    var cch: PreparedCache(4, *PostgresDriver.PgStmt) = .{};
    var prepare_count: usize = 0;

    var dummy_stmt = PostgresDriver.PgStmt{
        .name_buf = std.mem.zeroes([20]u8),
        .name_len = 0,
        .prep = @ptrFromInt(0x1),
    };
    const Ctx = struct {
        count: *usize,
        stmt: *PostgresDriver.PgStmt,
    };
    var ctx = Ctx{ .count = &prepare_count, .stmt = &dummy_stmt };

    const p1 = try cch.getOrPrepare("SELECT $1", &ctx, struct {
        fn f(ctx_: *Ctx, sql: []const u8) !*PostgresDriver.PgStmt {
            _ = sql;
            ctx_.count.* += 1;
            return ctx_.stmt;
        }
    }.f, &ctx, struct {
        fn f(ctx_: *Ctx, h: *PostgresDriver.PgStmt) void {
            _ = ctx_;
            _ = h;
        }
    }.f);
    const p2 = try cch.getOrPrepare("SELECT $1", &ctx, struct {
        fn f(ctx_: *Ctx, sql: []const u8) !*PostgresDriver.PgStmt {
            _ = sql;
            ctx_.count.* += 1;
            return ctx_.stmt;
        }
    }.f, &ctx, struct {
        fn f(ctx_: *Ctx, h: *PostgresDriver.PgStmt) void {
            _ = ctx_;
            _ = h;
        }
    }.f);
    try std.testing.expect(p1.cached and p2.cached);
    try std.testing.expectEqual(p1.stmt, p2.stmt);
    try std.testing.expectEqual(@as(usize, 1), prepare_count);
    try std.testing.expectEqual(@as(usize, 1), cch.len);
    for (cch.taken[0..cch.len]) |t| try std.testing.expect(!t);
}

test "PostgresDriver cache different SQL different entries" {
    var cch: PreparedCache(4, *PostgresDriver.PgStmt) = .{};
    var prepare_count: usize = 0;

    var dummy_stmt = PostgresDriver.PgStmt{
        .name_buf = std.mem.zeroes([20]u8),
        .name_len = 0,
        .prep = @ptrFromInt(0x1),
    };
    const Ctx = struct {
        count: *usize,
        stmt: *PostgresDriver.PgStmt,
    };
    var ctx = Ctx{ .count = &prepare_count, .stmt = &dummy_stmt };

    _ = try cch.getOrPrepare("SELECT 1", &ctx, struct {
        fn f(ctx_: *Ctx, sql: []const u8) !*PostgresDriver.PgStmt {
            _ = sql;
            ctx_.count.* += 1;
            return ctx_.stmt;
        }
    }.f, &ctx, struct {
        fn f(ctx_: *Ctx, h: *PostgresDriver.PgStmt) void {
            _ = ctx_;
            _ = h;
        }
    }.f);
    _ = try cch.getOrPrepare("SELECT 2", &ctx, struct {
        fn f(ctx_: *Ctx, sql: []const u8) !*PostgresDriver.PgStmt {
            _ = sql;
            ctx_.count.* += 1;
            return ctx_.stmt;
        }
    }.f, &ctx, struct {
        fn f(ctx_: *Ctx, h: *PostgresDriver.PgStmt) void {
            _ = ctx_;
            _ = h;
        }
    }.f);
    try std.testing.expectEqual(@as(usize, 2), prepare_count);
    try std.testing.expectEqual(@as(usize, 2), cch.len);
}

test "Postgres: a failed bind leaves the parameter lists a consistent pair" {
    // `bindParams` sizes four lists, and `freeParams` walks two of them as a
    // pair — `paramValues` supplies the pointer, `owned_lens` the length to
    // free it with. A resize that fails part way through therefore must not
    // leave `paramValues` longer than `owned_lens`: the `defer` in
    // `exec` / `query` then indexes past the end of `owned_lens` (ReleaseSafe:
    // panic; ReleaseFast: out-of-bounds read).
    const long_str: [600]u8 = @splat('x');
    const args = [_]Value{
        .{ .string = "a" },
        .{ .int = 7 },
        .{ .bytes = "xyz" },
        .{ .bool = true },
        .{ .string = &long_str },
    };
    // Stack fast-path (<= 16 args, short values): zero heap allocations.
    {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
        var params: PostgresDriver.PgBoundParams = .{};
        defer params.deinit(failing.allocator());
        try params.init(failing.allocator(), args[0..4]);
        try std.testing.expectEqual(@as(usize, 0), failing.allocated_bytes);
        try std.testing.expectEqual(@as(c_int, 1), params.formats[2]); // binary bytes
        try std.testing.expectEqual(@as(c_int, 3), params.lengths[2]);
    }
    // Stack-array + heap-text overflow OOM sweep.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator, values: []const Value) !void {
            var params: PostgresDriver.PgBoundParams = .{};
            defer params.deinit(allocator);
            try params.init(allocator, values);
        }
    }.run, .{@as([]const Value, &args)});

    // Heap-array (> 16 args) OOM sweep.
    const many: [18]Value = @splat(.{ .int = 42 });
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator, values: []const Value) !void {
            var params: PostgresDriver.PgBoundParams = .{};
            defer params.deinit(allocator);
            try params.init(allocator, values);
        }
    }.run, .{@as([]const Value, &many)});
}

test "Postgres: only a reported decimal command tag counts as a known row count" {
    // `PQcmdTuples` is "" for every command that reports no row count — DDL,
    // BEGIN/COMMIT, SET, VACUUM, ANALYZE, DO, TRUNCATE — and libpq always prints
    // the count as decimal for the statements that do report one:
    //   CREATE TABLE -> ""      UPDATE ... WHERE id = -1 -> "0"
    //   COMMIT       -> ""      INSERT ... VALUES (...)  -> "1"
    //   TRUNCATE     -> ""
    // The empty tag is the only one that may become 0, and it must say it is not
    // a count: `TRUNCATE` removes every row and still reports nothing, so 0
    // there would be a count for a statement that emptied the table.
    const none = try reportedRowsFromCommandTag("");
    try std.testing.expectEqual(@as(usize, 0), none.rows);
    try std.testing.expect(!none.known);

    // A reported zero really is a count and has to stay known — this is the tag
    // an `UPDATE ... WHERE` that matched nothing produces, which is exactly what
    // the optimistic-lock check reads.
    const zero = try reportedRowsFromCommandTag("0");
    try std.testing.expectEqual(@as(usize, 0), zero.rows);
    try std.testing.expect(zero.known);

    const one = try reportedRowsFromCommandTag("1");
    try std.testing.expectEqual(@as(usize, 1), one.rows);
    try std.testing.expect(one.known);

    const many = try reportedRowsFromCommandTag("42");
    try std.testing.expectEqual(@as(usize, 42), many.rows);
    try std.testing.expect(many.known);

    // A tag that is neither: a reported 0 would be a lie the flag cannot undo
    // at this layer — `UpdateBuilder.Save` compares it against 0 for the version
    // lock, and `SaveOne` would answer `error.NotFound` for a write that did
    // happen. Failing here leaves the flag false, which the singleton paths
    // report as `error.RowsAffectedUnknown` instead.
    try std.testing.expectError(error.DriverFailed, reportedRowsFromCommandTag("INSERT 0 1"));
    try std.testing.expectError(error.DriverFailed, reportedRowsFromCommandTag("-1"));
    try std.testing.expectError(error.DriverFailed, reportedRowsFromCommandTag("n/a"));
}

test "Postgres: the SQLSTATE of each constraint failure maps to its own error" {
    // The class is the first two characters, so the condition sits at offset 3:
    // every `235xx` code has `5` at offset 2, which is where the not-null and
    // foreign-key codes used to be read from — both answered `UniqueViolation`,
    // the code that happened to be first in that family.
    //
    // Measured (dialect_matrix's foreign-key case, PostgreSQL 17.10): a dangling
    // reference reported `dangling=UniqueViolation` on PostgreSQL while SQLite
    // and MySQL reported `ForeignKeyViolation` for the same statement. The
    // offset is the whole difference, so it is pinned here, code by code.
    try std.testing.expectEqual(driver.Error.UniqueViolation, PostgresDriver.sqlstateCodeToError("23505"));
    try std.testing.expectEqual(driver.Error.NotNullViolation, PostgresDriver.sqlstateCodeToError("23502"));
    try std.testing.expectEqual(driver.Error.ForeignKeyViolation, PostgresDriver.sqlstateCodeToError("23503"));

    // A `235xx` code this driver does not classify stays "a failed statement",
    // not a constraint name a caller would branch on.
    try std.testing.expectEqual(driver.Error.ExecFailed, PostgresDriver.sqlstateCodeToError("23514"));

    // The codes that were already right, so the fix above did not move them.
    try std.testing.expectEqual(driver.Error.QueryTimeout, PostgresDriver.sqlstateCodeToError("57014"));
    try std.testing.expectEqual(driver.Error.DeadlockDetected, PostgresDriver.sqlstateCodeToError("40P01"));
    try std.testing.expectEqual(driver.Error.SerializationFailure, PostgresDriver.sqlstateCodeToError("40001"));
    try std.testing.expectEqual(driver.Error.LockTimeout, PostgresDriver.sqlstateCodeToError("55P03"));
    try std.testing.expectEqual(driver.Error.ConnectionFailed, PostgresDriver.sqlstateCodeToError("08006"));
    try std.testing.expectEqual(driver.Error.TxFailed, PostgresDriver.sqlstateCodeToError("25P02"));
    // Issue #12: shutdown codes are a lost session, not a failed statement.
    try std.testing.expectEqual(driver.Error.ConnectionFailed, PostgresDriver.sqlstateCodeToError("57P01"));
    try std.testing.expectEqual(driver.Error.ConnectionFailed, PostgresDriver.sqlstateCodeToError("57P02"));
    try std.testing.expectEqual(driver.Error.ConnectionFailed, PostgresDriver.sqlstateCodeToError("57P03"));
    // Bind / protocol mistakes stay off the capacity class, and must not
    // mark a healthy socket dead (dialect_matrix known divergence).
    try std.testing.expectEqual(driver.Error.ProtocolError, PostgresDriver.sqlstateCodeToError("08P01"));

    // Shorter than a class: never read past the end for a code that has no
    // condition to read.
    try std.testing.expectEqual(driver.Error.DriverFailed, PostgresDriver.sqlstateCodeToError("2"));
    try std.testing.expectEqual(driver.Error.ExecFailed, PostgresDriver.sqlstateCodeToError("235"));
}

test "Postgres toDriverError keeps a classified connection or deadlock error" {
    // Issue #12: native `exec` already answers ConnectionFailed / DeadlockDetected
    // from sqlstateToError; the vtable used to collapse those to DriverFailed.
    try std.testing.expectEqual(driver.Error.ConnectionFailed, toDriverError(error.ConnectionFailed));
    try std.testing.expectEqual(driver.Error.DeadlockDetected, toDriverError(error.DeadlockDetected));
    try std.testing.expectEqual(driver.Error.ExecFailed, toDriverError(error.ExecFailed));
    try std.testing.expectEqual(driver.Error.ProtocolError, toDriverError(error.ProtocolError));
    try std.testing.expectEqual(driver.Error.PingFailed, toDriverError(error.PostgresPingFailed));
    try std.testing.expectEqual(driver.Error.DriverFailed, toDriverError(error.Unexpected));
    try std.testing.expectEqual(driver.Class.capacity, driver.classify(toDriverError(error.ConnectionFailed)));
}

test "Postgres: PGresult FATAL without SQLSTATE classifies as ConnectionFailed when PQstatus is bad" {
    // Follow-up to #12: on a dropped socket (TCP RST, unexpected EOF, SSL
    // error) libpq often returns a non-NULL PGRES_FATAL_ERROR with no
    // PG_DIAG_SQLSTATE field while PQstatus(conn) is already CONNECTION_BAD.
    // sqlstateToError's missing-SQLSTATE branch used to return DriverFailed
    // unconditionally, which classified as .bug / 500 instead of .capacity / 503.
    try std.testing.expectEqual(driver.Error.ConnectionFailed, PostgresDriver.classifyPgResultError(null, false));
    try std.testing.expectEqual(driver.Error.ConnectionFailed, PostgresDriver.classifyPgResultError("", false));
    try std.testing.expectEqual(driver.Class.capacity, driver.classify(PostgresDriver.classifyPgResultError(null, false)));
    try std.testing.expect(driver.isRetryable(PostgresDriver.classifyPgResultError(null, false)));

    // Without SQLSTATE on a still-healthy connection, stay DriverFailed so an
    // unclassified client-side fault is not mislabelled as capacity.
    try std.testing.expectEqual(driver.Error.DriverFailed, PostgresDriver.classifyPgResultError(null, true));
    try std.testing.expectEqual(driver.Error.DriverFailed, PostgresDriver.classifyPgResultError("", true));

    // A real SQLSTATE still drives classification on a healthy connection,
    // including 57P05 (idle_session_timeout, PG 14+) as a lost session.
    try std.testing.expectEqual(driver.Error.ProtocolError, PostgresDriver.classifyPgResultError("08P01", true));
    try std.testing.expectEqual(driver.Error.UniqueViolation, PostgresDriver.classifyPgResultError("23505", true));
    try std.testing.expectEqual(driver.Error.ConnectionFailed, PostgresDriver.sqlstateCodeToError("57P05"));
    try std.testing.expectEqual(driver.Error.ConnectionFailed, PostgresDriver.classifyPgResultError("57P01", false));

    // When the server/proxy terminated the session (`conn_ok == false`), a
    // FATAL carrying a non-08 SQLSTATE (XX000, 58000, proxy 08P01) promotes to
    // ConnectionFailed rather than collapsing to .bug/.statement (500).
    try std.testing.expectEqual(driver.Error.ConnectionFailed, PostgresDriver.classifyPgResultError("XX000", false));
    try std.testing.expectEqual(driver.Error.ConnectionFailed, PostgresDriver.classifyPgResultError("58000", false));
    try std.testing.expectEqual(driver.Error.ConnectionFailed, PostgresDriver.classifyPgResultError("08P01", false));
    try std.testing.expectEqual(driver.Error.DriverFailed, PostgresDriver.classifyPgResultError("XX000", true));
}

test "connectDb passes each argument to libpq as one intact keyword value" {
    const allocator = std.testing.allocator;
    // Every character the conninfo grammar gives a meaning to: a space would
    // end a value, and a single quote and a backslash need escaping. All three
    // are legal in a password, which is why a public API that cannot carry them
    // is a bug.
    const password = "pa ss'w\\x";
    var params = try buildConnectParams(allocator, "db.internal", 5432, "app", "svc", password);
    defer params.deinit();

    // Parallel keyword/value arrays, in the documented order.
    const expected_keys = [_][]const u8{ "host", "port", "dbname", "user", "password", "sslmode", "connect_timeout" };
    for (expected_keys, 0..) |key, i| {
        try std.testing.expectEqualStrings(key, std.mem.span(@as([*:0]const u8, @ptrCast(params.keywords[i]))));
    }
    // The five dynamic values are the NUL-terminated copies the array points at.
    for (params.owned, 0..) |o, i| {
        try std.testing.expect(@intFromPtr(params.values[i]) == @intFromPtr(o.ptr));
    }
    // ... and the lists are null-terminated, as PQconnectdbParams requires.
    try std.testing.expect(params.keywords[7] == null);
    try std.testing.expect(params.values[7] == null);

    // Each value is exactly what the caller passed. The password above all:
    // the old conninfo interpolation cut it at the first space and read the
    // tail as conninfo syntax.
    try std.testing.expectEqualStrings("db.internal", params.owned[0]);
    try std.testing.expectEqualStrings("5432", params.owned[1]);
    try std.testing.expectEqualStrings("app", params.owned[2]);
    try std.testing.expectEqualStrings("svc", params.owned[3]);
    try std.testing.expectEqualStrings(password, params.owned[4]);

    // The two defaults the previous conninfo string carried are intact.
    try std.testing.expectEqualStrings("prefer", std.mem.span(@as([*:0]const u8, @ptrCast(params.values[5]))));
    try std.testing.expectEqualStrings("10", std.mem.span(@as([*:0]const u8, @ptrCast(params.values[6]))));
}

/// Decode `text` the way `PostgresRows.decodedBytea` does and compare with
/// `expected`: the length is measured first (that is what sizes the buffer) and
/// the fill must then match it exactly.
fn expectByteaDecoded(text: []const u8, expected: []const u8) !void {
    const hex_len = byteaHexLen(text);
    const need = hex_len orelse byteaEscapeLen(text);
    const out = try std.testing.allocator.alloc(u8, need);
    defer std.testing.allocator.free(out);
    const decoded = byteaDecodeInto(out, text, hex_len != null);
    try std.testing.expectEqual(need, decoded.len);
    try std.testing.expectEqualSlices(u8, expected, decoded);
}

test "Postgres: a bytea's text form decodes to the bytes it stands for" {
    // A `bytea` never travels as raw bytes in a text result: PostgreSQL sends
    // `\xdeadbeef` for four bytes, or — under `bytea_output = 'escape'`, which
    // is what pre-9.0 servers and any session that set the GUC back use —
    // `\000\336\255\276\357`. Both were being handed to consumers *as the
    // value*, so `field.Bytes` read back 10 characters for a 4-byte write.
    // Measured against PostgreSQL 17.10: `SELECT '\xdeadbeef'::bytea` answers
    // `\xdeadbeef`, and the same value under `bytea_output = 'escape'` answers
    // `\000\336\255\276\357`; `SELECT '\x00ff'` answers `\000\377` there and
    // `\x00ff` under hex.
    //
    // Hex form — the default since 9.0, and the one `bytea_output = 'hex'`
    // (this machine's default) produces.
    try expectByteaDecoded("\\xdeadbeef", &.{ 0xde, 0xad, 0xbe, 0xef });
    try expectByteaDecoded("\\xDEADBEEF", &.{ 0xde, 0xad, 0xbe, 0xef });
    // The empty bytea: `\x` with no digits.
    try expectByteaDecoded("\\x", &.{});
    // A NUL byte, the value a text round trip loses first.
    try expectByteaDecoded("\\x00ff", &.{ 0x00, 0xff });

    // Escape form: `\nnn` octal escapes, `\\` for a backslash, everything else
    // literal.
    try expectByteaDecoded("\\000\\336\\255\\276\\357", &.{ 0x00, 0xde, 0xad, 0xbe, 0xef });
    try expectByteaDecoded("hello world", "hello world");
    // `\\` is one backslash and the octal escapes around it are two more bytes.
    try expectByteaDecoded("\\\\\\000\\377", &.{ 0x5c, 0x00, 0xff });
    // A leading backslash does not make it hex: escape form doubles it, so the
    // four bytes below are `\`, `x`, `1`, `1` and the text is not `\x`-prefixed.
    try expectByteaDecoded("\\\\x11", &.{ 0x5c, 0x78, 0x31, 0x31 });
    try expectByteaDecoded("", &.{});

    // A `\x` prefix whose tail is not hex is not a `bytea` output at all, so it
    // is left undecoded rather than turned into fabricated bytes.
    try std.testing.expectEqual(@as(?usize, null), byteaHexLen("\\xzz"));
    try std.testing.expectEqual(@as(?usize, null), byteaHexLen("\\xabc")); // odd digit count
    try std.testing.expectEqual(@as(?usize, null), byteaHexLen("hello"));
    try std.testing.expectEqual(@as(?usize, null), byteaHexLen("xdead"));
    // ... while the same prefix over valid digits is the hex form, including
    // the empty value.
    try std.testing.expectEqual(@as(?usize, 0), byteaHexLen("\\x"));
    try std.testing.expectEqual(@as(?usize, 4), byteaHexLen("\\xdeadbeef"));
}

fn pgOidColumnType(oid: c.Oid) driver.ColumnType {
    return switch (oid) {
        16 => .bool, // BOOLOID
        20, 21, 23, 26 => .int, // INT8, INT2, INT4, OID
        700, 701 => .float, // FLOAT4, FLOAT8
        BYTEA_OID => .blob, // 17: BYTEAOID
        18, // CHAROID
        19, // NAMEOID
        25, // TEXTOID
        114, // JSONOID
        142, // XMLOID
        650, // CIDROID
        869, // INETOID
        1042, // BPCHAROID
        1043, // VARCHAROID
        1082, // DATEOID
        1083, // TIMEOID
        1114, // TIMESTAMPOID
        1184, // TIMESTAMPTZOID
        1186, // INTERVALOID
        1266, // TIMETZOID
        1700, // NUMERICOID (decimal kept as text to preserve precision)
        2950, // UUIDOID
        3802, // JSONBOID
        => .text,
        else => .unknown,
    };
}

test "Postgres: pgOidColumnType maps standard pg_type OIDs to ColumnType" {
    try std.testing.expectEqual(driver.ColumnType.bool, pgOidColumnType(16));
    try std.testing.expectEqual(driver.ColumnType.int, pgOidColumnType(21));
    try std.testing.expectEqual(driver.ColumnType.int, pgOidColumnType(23));
    try std.testing.expectEqual(driver.ColumnType.int, pgOidColumnType(20));
    try std.testing.expectEqual(driver.ColumnType.int, pgOidColumnType(26));
    try std.testing.expectEqual(driver.ColumnType.float, pgOidColumnType(700));
    try std.testing.expectEqual(driver.ColumnType.float, pgOidColumnType(701));
    try std.testing.expectEqual(driver.ColumnType.blob, pgOidColumnType(BYTEA_OID));
    try std.testing.expectEqual(driver.ColumnType.text, pgOidColumnType(25));
    try std.testing.expectEqual(driver.ColumnType.text, pgOidColumnType(1043));
    try std.testing.expectEqual(driver.ColumnType.text, pgOidColumnType(1700));
    try std.testing.expectEqual(driver.ColumnType.text, pgOidColumnType(2950));
    try std.testing.expectEqual(driver.ColumnType.text, pgOidColumnType(3802));
    try std.testing.expectEqual(driver.ColumnType.text, pgOidColumnType(1184));
    try std.testing.expectEqual(driver.ColumnType.unknown, pgOidColumnType(705)); // UNKNOWNOID
    try std.testing.expectEqual(driver.ColumnType.unknown, pgOidColumnType(999999));
}

// ------------------------------------------------------------------
// PostgreSQL binary wire format (resultFormat = 1) decoders
// ------------------------------------------------------------------

fn decodeBinaryJsonb(raw: []const u8) ?[]const u8 {
    if (raw.len < 1 or raw[0] != 1) return null;
    return raw[1..];
}

fn decodeBinaryBool(oid: c.Oid, raw: []const u8) ?bool {
    return switch (oid) {
        16 => if (raw.len == 1) raw[0] != 0 else null,
        20, 21, 23, 26 => if (decodeBinaryInt(oid, raw)) |v| v != 0 else null,
        else => if (raw.len >= 1) raw[0] == 't' or raw[0] == 1 else null,
    };
}

fn decodeBinaryInt(oid: c.Oid, raw: []const u8) ?i64 {
    return switch (oid) {
        21 => if (raw.len == 2) @as(i64, std.mem.readInt(i16, raw[0..2], .big)) else null,
        23 => if (raw.len == 4) @as(i64, std.mem.readInt(i32, raw[0..4], .big)) else null,
        20 => if (raw.len == 8) std.mem.readInt(i64, raw[0..8], .big) else null,
        26 => if (raw.len == 4) @as(i64, std.mem.readInt(u32, raw[0..4], .big)) else null,
        16 => if (raw.len == 1) @as(i64, if (raw[0] != 0) 1 else 0) else null,
        1700 => blk: {
            var buf: [512]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&buf);
            var out: std.ArrayListUnmanaged(u8) = .empty;
            appendBinaryNumeric(&out, fba.allocator(), raw) catch break :blk null;
            break :blk std.fmt.parseInt(i64, out.items, 10) catch null;
        },
        18, 19, 25, 1042, 1043 => std.fmt.parseInt(i64, raw, 10) catch null,
        else => null,
    };
}

fn decodeBinaryFloat(oid: c.Oid, raw: []const u8) ?f64 {
    return decodeBinaryFloatWithAlloc(oid, raw, null);
}

fn decodeBinaryFloatWithAlloc(oid: c.Oid, raw: []const u8, allocator: ?std.mem.Allocator) ?f64 {
    return switch (oid) {
        700 => if (raw.len == 4) @as(f64, @as(f32, @bitCast(std.mem.readInt(u32, raw[0..4], .big)))) else null,
        701 => if (raw.len == 8) @as(f64, @bitCast(std.mem.readInt(u64, raw[0..8], .big))) else null,
        20, 21, 23, 26 => if (decodeBinaryInt(oid, raw)) |v| @as(f64, @floatFromInt(v)) else null,
        1700 => blk: {
            var buf: [512]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&buf);
            var out: std.ArrayListUnmanaged(u8) = .empty;
            if (appendBinaryNumeric(&out, fba.allocator(), raw)) |_| {
                break :blk std.fmt.parseFloat(f64, out.items) catch null;
            } else |err| switch (err) {
                error.InvalidNumeric => break :blk null,
                error.OutOfMemory => {
                    const alloc = allocator orelse break :blk null;
                    var heap_out: std.ArrayListUnmanaged(u8) = .empty;
                    defer heap_out.deinit(alloc);
                    appendBinaryNumeric(&heap_out, alloc, raw) catch break :blk null;
                    break :blk std.fmt.parseFloat(f64, heap_out.items) catch null;
                },
            }
        },
        18, 19, 25, 1042, 1043 => std.fmt.parseFloat(f64, raw) catch null,
        else => null,
    };
}

fn formatBinaryUuid(raw: []const u8, buf: *[36]u8) ?[]const u8 {
    if (raw.len != 16) return null;
    const hex = "0123456789abcdef";
    var out_i: usize = 0;
    for (raw, 0..) |b, i| {
        if (i == 4 or i == 6 or i == 8 or i == 10) {
            buf[out_i] = '-';
            out_i += 1;
        }
        buf[out_i] = hex[b >> 4];
        buf[out_i + 1] = hex[b & 0x0f];
        out_i += 2;
    }
    return buf[0..36];
}

const CivilDate = struct { year: i64, month: u8, day: u8 };

/// Convert days since PostgreSQL epoch (2000-01-01) to proleptic Gregorian
/// civil date (Howard Hinnant's algorithm).
fn civilFromPgDays(pg_days: i64) CivilDate {
    const z = pg_days + 10957 + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d: u8 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1);
    const m: u8 = @intCast(mp + (if (mp < 10) @as(i64, 3) else @as(i64, -9)));
    const year = y + (if (m <= 2) @as(i64, 1) else @as(i64, 0));
    return .{ .year = year, .month = m, .day = d };
}

fn formatPgFloatTyped(comptime T: type, v: T, buf: *[64]u8) []const u8 {
    if (std.math.isNan(v)) return "NaN";
    if (std.math.isPositiveInf(v)) return "Infinity";
    if (std.math.isNegativeInf(v)) return "-Infinity";
    const av = @abs(v);
    if (av != 0 and (av >= 1e15 or av < 1e-4)) {
        return std.fmt.bufPrint(buf, "{e}", .{v}) catch unreachable;
    }
    return std.fmt.bufPrint(buf, "{d}", .{v}) catch std.fmt.bufPrint(buf, "{e}", .{v}) catch unreachable;
}

fn formatPgFloat(v: f64, buf: *[64]u8) []const u8 {
    return formatPgFloatTyped(f64, v, buf);
}

fn formatPgFloatF32(v: f32, buf: *[64]u8) []const u8 {
    return formatPgFloatTyped(f32, v, buf);
}

fn formatBinaryDate(raw: []const u8, buf: *[24]u8) ?[]const u8 {
    if (raw.len != 4) return null;
    const days = std.mem.readInt(i32, raw[0..4], .big);
    if (days == std.math.maxInt(i32)) return "infinity";
    if (days == std.math.minInt(i32)) return "-infinity";
    const dt = civilFromPgDays(@as(i64, days));
    if (dt.year <= 0) {
        const bc_year: u64 = @intCast(1 - dt.year);
        return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} BC", .{ bc_year, dt.month, dt.day }) catch null;
    }
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u64, @intCast(dt.year)), dt.month, dt.day }) catch null;
}

fn formatBinaryTime(raw: []const u8, buf: *[24]u8) ?[]const u8 {
    if (raw.len != 8) return null;
    const us = std.mem.readInt(i64, raw[0..8], .big);
    if (us < 0) return null;
    const u: u64 = @intCast(us);
    const total_secs = u / 1_000_000;
    const frac = u % 1_000_000;
    const hh = total_secs / 3600;
    const mm = (total_secs % 3600) / 60;
    const ss = total_secs % 60;
    if (frac == 0) {
        return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ hh, mm, ss }) catch null;
    }
    var frac_buf: [6]u8 = undefined;
    _ = std.fmt.bufPrint(&frac_buf, "{d:0>6}", .{frac}) catch return null;
    const trimmed = std.mem.trimEnd(u8, &frac_buf, "0");
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}.{s}", .{ hh, mm, ss, trimmed }) catch null;
}

fn formatBinaryTimeTz(raw: []const u8, buf: *[36]u8) ?[]const u8 {
    if (raw.len != 12) return null;
    var time_buf: [24]u8 = undefined;
    const time_part = formatBinaryTime(raw[0..8], &time_buf) orelse return null;
    // PostgreSQL stores tz_offset as seconds WEST of UTC (positive west, negative east);
    // ISO-8601 displays sign EAST of UTC, so negate it.
    const tz_west: i64 = std.mem.readInt(i32, raw[8..12], .big);
    const tz_east: i64 = -tz_west;
    const sign: u8 = if (tz_east >= 0) '+' else '-';
    const abs_sec: u64 = @intCast(@abs(tz_east));
    const tz_hh = abs_sec / 3600;
    const tz_mm = (abs_sec % 3600) / 60;
    const tz_ss = abs_sec % 60;
    if (tz_ss != 0) {
        return std.fmt.bufPrint(buf, "{s}{c}{d:0>2}:{d:0>2}:{d:0>2}", .{ time_part, sign, tz_hh, tz_mm, tz_ss }) catch null;
    }
    if (tz_mm != 0) {
        return std.fmt.bufPrint(buf, "{s}{c}{d:0>2}:{d:0>2}", .{ time_part, sign, tz_hh, tz_mm }) catch null;
    }
    return std.fmt.bufPrint(buf, "{s}{c}{d:0>2}", .{ time_part, sign, tz_hh }) catch null;
}

fn formatBinaryTimestamp(raw: []const u8, is_tz: bool, buf: *[48]u8) ?[]const u8 {
    if (raw.len != 8) return null;
    const us = std.mem.readInt(i64, raw[0..8], .big);
    if (us == std.math.maxInt(i64)) return "infinity";
    if (us == std.math.minInt(i64)) return "-infinity";
    const us_per_day: i64 = 86_400_000_000;
    const days = @divFloor(us, us_per_day);
    const rem: u64 = @intCast(@mod(us, us_per_day));
    const dt = civilFromPgDays(days);
    const is_bc = dt.year <= 0;
    const display_year: u64 = if (is_bc) @intCast(1 - dt.year) else @intCast(dt.year);
    const total_secs = rem / 1_000_000;
    const frac = rem % 1_000_000;
    const hh = total_secs / 3600;
    const mm = (total_secs % 3600) / 60;
    const ss = total_secs % 60;
    const tz_suffix: []const u8 = if (is_tz) "+00" else "";
    const bc_suffix: []const u8 = if (is_bc) " BC" else "";
    if (frac == 0) {
        return std.fmt.bufPrint(
            buf,
            "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}{s}{s}",
            .{ display_year, dt.month, dt.day, hh, mm, ss, tz_suffix, bc_suffix },
        ) catch null;
    }
    var frac_buf: [6]u8 = undefined;
    _ = std.fmt.bufPrint(&frac_buf, "{d:0>6}", .{frac}) catch return null;
    const trimmed = std.mem.trimEnd(u8, &frac_buf, "0");
    return std.fmt.bufPrint(
        buf,
        "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{s}{s}{s}",
        .{ display_year, dt.month, dt.day, hh, mm, ss, trimmed, tz_suffix, bc_suffix },
    ) catch null;
}

fn formatBinaryInterval(raw: []const u8, buf: *[96]u8) ?[]const u8 {
    if (raw.len != 16) return null;
    const us = std.mem.readInt(i64, raw[0..8], .big);
    const days = std.mem.readInt(i32, raw[8..12], .big);
    const months = std.mem.readInt(i32, raw[12..16], .big);

    const years = @divTrunc(months, 12);
    const rem_months = @rem(months, 12);

    var pos: usize = 0;
    const appendPart = struct {
        fn put(dst: []u8, p: *usize, comptime fmt: []const u8, args: anytype) bool {
            if (p.* > 0) {
                if (p.* >= dst.len) return false;
                dst[p.*] = ' ';
                p.* += 1;
            }
            const written = std.fmt.bufPrint(dst[p.*..], fmt, args) catch return false;
            p.* += written.len;
            return true;
        }
    }.put;

    if (years != 0) {
        const unit: []const u8 = if (years == 1 or years == -1) "year" else "years";
        if (!appendPart(buf, &pos, "{d} {s}", .{ years, unit })) return null;
    }
    if (rem_months != 0) {
        const unit: []const u8 = if (rem_months == 1 or rem_months == -1) "mon" else "mons";
        if (!appendPart(buf, &pos, "{d} {s}", .{ rem_months, unit })) return null;
    }
    if (days != 0) {
        const unit: []const u8 = if (days == 1 or days == -1) "day" else "days";
        if (!appendPart(buf, &pos, "{d} {s}", .{ days, unit })) return null;
    }
    if (us != 0 or pos == 0) {
        const sign: []const u8 = if (us < 0) "-" else "";
        const abs_us: u64 = @abs(us);
        const total_secs = abs_us / 1_000_000;
        const frac = abs_us % 1_000_000;
        const hh = total_secs / 3600;
        const mm = (total_secs % 3600) / 60;
        const ss = total_secs % 60;
        if (frac == 0) {
            if (!appendPart(buf, &pos, "{s}{d:0>2}:{d:0>2}:{d:0>2}", .{ sign, hh, mm, ss })) return null;
        } else {
            var frac_buf: [6]u8 = undefined;
            _ = std.fmt.bufPrint(&frac_buf, "{d:0>6}", .{frac}) catch return null;
            const trimmed = std.mem.trimEnd(u8, &frac_buf, "0");
            if (!appendPart(buf, &pos, "{s}{d:0>2}:{d:0>2}:{d:0>2}.{s}", .{ sign, hh, mm, ss, trimmed })) return null;
        }
    }
    return buf[0..pos];
}

fn formatBinaryInet(raw: []const u8, force_mask: bool, buf: *[64]u8) ?[]const u8 {
    if (raw.len < 4) return null;
    const family = raw[0];
    const bits = raw[1];
    const is_cidr = raw[2] != 0 or force_mask;
    const nb = raw[3];
    if (raw.len != 4 + @as(usize, nb)) return null;
    const addr = raw[4..];

    var pos: usize = 0;
    if (family == 2) {
        if (nb != 4 or bits > 32) return null;
        const s = std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ addr[0], addr[1], addr[2], addr[3] }) catch return null;
        pos = s.len;
        if (is_cidr or bits != 32) {
            const m = std.fmt.bufPrint(buf[pos..], "/{d}", .{bits}) catch return null;
            pos += m.len;
        }
        return buf[0..pos];
    } else if (family == 3) {
        if (nb != 16 or bits > 128) return null;
        var groups: [8]u16 = undefined;
        for (0..8) |i| {
            groups[i] = std.mem.readInt(u16, addr[i * 2 ..][0..2], .big);
        }
        // RFC 5952: compress the longest run of >= 2 consecutive zero groups (first wins ties).
        var best_start: usize = 8;
        var best_len: usize = 0;
        var i: usize = 0;
        while (i < 8) {
            if (groups[i] == 0) {
                const start = i;
                while (i < 8 and groups[i] == 0) : (i += 1) {}
                const run_len = i - start;
                if (run_len >= 2 and run_len > best_len) {
                    best_start = start;
                    best_len = run_len;
                }
            } else {
                i += 1;
            }
        }
        i = 0;
        while (i < 8) {
            if (i == best_start) {
                if (pos + 2 > buf.len) return null;
                buf[pos] = ':';
                buf[pos + 1] = ':';
                pos += 2;
                i += best_len;
                continue;
            }
            if (pos > 0 and buf[pos - 1] != ':') {
                if (pos >= buf.len) return null;
                buf[pos] = ':';
                pos += 1;
            }
            const g = std.fmt.bufPrint(buf[pos..], "{x}", .{groups[i]}) catch return null;
            pos += g.len;
            i += 1;
        }
        if (is_cidr or bits != 128) {
            const m = std.fmt.bufPrint(buf[pos..], "/{d}", .{bits}) catch return null;
            pos += m.len;
        }
        return buf[0..pos];
    }
    return null;
}

/// Decode PostgreSQL binary `numeric` wire format into exact decimal text.
fn appendBinaryNumeric(
    out: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    raw: []const u8,
) error{ OutOfMemory, InvalidNumeric }!void {
    if (raw.len < 8) return error.InvalidNumeric;
    const ndigits: usize = std.mem.readInt(u16, raw[0..2], .big);
    const weight: i32 = std.mem.readInt(i16, raw[2..4], .big);
    const sign: u16 = std.mem.readInt(u16, raw[4..6], .big);
    const dscale: usize = std.mem.readInt(u16, raw[6..8], .big);

    if (sign == 0xC000) {
        try out.appendSlice(allocator, "NaN");
        return;
    }
    if (sign == 0xD000) {
        try out.appendSlice(allocator, "Infinity");
        return;
    }
    if (sign == 0xF000) {
        try out.appendSlice(allocator, "-Infinity");
        return;
    }
    if (sign != 0x0000 and sign != 0x4000) return error.InvalidNumeric;
    if (raw.len < 8 + ndigits * 2) return error.InvalidNumeric;

    // Validate all base-10000 groups up front so malformed packets return
    // `error.InvalidNumeric` instead of overflowing `[4]u8`.
    for (0..ndigits) |idx| {
        const off = 8 + idx * 2;
        if (std.mem.readInt(u16, raw[off..][0..2], .big) >= 10000) {
            return error.InvalidNumeric;
        }
    }

    if (sign == 0x4000 and ndigits > 0) try out.append(allocator, '-');

    const digitAt = struct {
        fn get(r: []const u8, n: usize, idx: i32) u16 {
            if (idx < 0) return 0;
            const u: usize = @intCast(idx);
            if (u >= n) return 0;
            const off = 8 + u * 2;
            return std.mem.readInt(u16, r[off..][0..2], .big);
        }
    }.get;

    // Integer part: groups 0..=weight
    if (weight < 0 or ndigits == 0) {
        try out.append(allocator, '0');
    } else {
        var i: i32 = 0;
        var started = false;
        while (i <= weight) : (i += 1) {
            const d = digitAt(raw, ndigits, i);
            var gbuf: [4]u8 = undefined;
            if (!started) {
                if (d == 0 and i < weight) continue;
                const s = std.fmt.bufPrint(&gbuf, "{d}", .{d}) catch unreachable;
                try out.appendSlice(allocator, s);
                started = true;
            } else {
                const s = std.fmt.bufPrint(&gbuf, "{d:0>4}", .{d}) catch unreachable;
                try out.appendSlice(allocator, s);
            }
        }
        if (!started) try out.append(allocator, '0');
    }

    // Fractional part: `dscale` decimal digits starting at group `weight + 1`.
    if (dscale > 0) {
        try out.append(allocator, '.');
        var emitted: usize = 0;
        var grp: i32 = weight + 1;
        while (emitted < dscale) : (grp += 1) {
            const d = digitAt(raw, ndigits, grp);
            var gbuf: [4]u8 = undefined;
            const s = std.fmt.bufPrint(&gbuf, "{d:0>4}", .{d}) catch unreachable;
            const take = @min(@as(usize, 4), dscale - emitted);
            try out.appendSlice(allocator, s[0..take]);
            emitted += take;
        }
    }
}

// ------------------------------------------------------------------
// PostgreSQL COPY FROM STDIN helpers
// ------------------------------------------------------------------

fn drainCopyResults(conn: *c.PGconn) bool {
    while (c.PQgetResult(conn)) |extra| {
        const st = c.PQresultStatus(extra);
        c.PQclear(extra);
        if (st == c.PGRES_COPY_IN or st == c.PGRES_COPY_OUT or st == c.PGRES_COPY_BOTH) {
            return false;
        }
    }
    return true;
}

fn validateCopyTableIdent(table: []const u8) sql_ident.InvalidIdentifier!void {
    if (table.len == 0) return error.InvalidIdentifier;
    var it = std.mem.splitScalar(u8, table, '.');
    var count: usize = 0;
    while (it.next()) |part| {
        count += 1;
        if (count > 2 or part.len == 0) return error.InvalidIdentifier;
        try sql_ident.validateIdent(part);
    }
    if (count == 0) return error.InvalidIdentifier;
}

fn buildCopyStatement(
    buf: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    table: []const u8,
    columns: []const []const u8,
) error{OutOfMemory}!void {
    try buf.appendSlice(allocator, "COPY ");
    try appendQuotedPgIdent(buf, allocator, table);
    try buf.appendSlice(allocator, " (");
    for (columns, 0..) |col, i| {
        if (i > 0) try buf.appendSlice(allocator, ", ");
        try appendQuotedPgIdent(buf, allocator, col);
    }
    try buf.appendSlice(allocator, ") FROM STDIN");
}

fn appendQuotedPgIdent(
    buf: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    ident: []const u8,
) error{OutOfMemory}!void {
    var it = std.mem.splitScalar(u8, ident, '.');
    var first = true;
    while (it.next()) |part| {
        if (!first) try buf.append(allocator, '.');
        first = false;
        try buf.append(allocator, '"');
        for (part) |ch| {
            if (ch == '"') {
                try buf.appendSlice(allocator, "\"\"");
            } else {
                try buf.append(allocator, ch);
            }
        }
        try buf.append(allocator, '"');
    }
}

/// Append one row in PostgreSQL COPY text format (tab-delimited, `\N` for NULL,
/// backslash-escaped special characters, `\\x<hex>` for `bytea`, trailing `\n`).
pub fn appendCopyTextRow(
    buf: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    values: []const Value,
) error{OutOfMemory}!void {
    const hex = "0123456789abcdef";
    for (values, 0..) |val, i| {
        if (i > 0) try buf.append(allocator, '\t');
        switch (val) {
            .null => try buf.appendSlice(allocator, "\\N"),
            .bool => |b| try buf.append(allocator, if (b) 't' else 'f'),
            .int => |v| {
                var tmp: [32]u8 = undefined;
                const s = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch unreachable;
                try buf.appendSlice(allocator, s);
            },
            .float => |v| {
                var tmp: [64]u8 = undefined;
                try buf.appendSlice(allocator, formatPgFloat(v, &tmp));
            },
            .string => |s| {
                for (s) |ch| {
                    switch (ch) {
                        '\\' => try buf.appendSlice(allocator, "\\\\"),
                        '\t' => try buf.appendSlice(allocator, "\\t"),
                        '\n' => try buf.appendSlice(allocator, "\\n"),
                        '\r' => try buf.appendSlice(allocator, "\\r"),
                        0x08 => try buf.appendSlice(allocator, "\\b"),
                        0x0c => try buf.appendSlice(allocator, "\\f"),
                        0x0b => try buf.appendSlice(allocator, "\\v"),
                        else => try buf.append(allocator, ch),
                    }
                }
            },
            .bytes => |bytes| {
                // COPY text format parses `\\` -> literal `\`, so `\\x<hex>`
                // arrives at PostgreSQL's `bytea` input function as `\x<hex>`.
                try buf.appendSlice(allocator, "\\\\x");
                try buf.ensureUnusedCapacity(allocator, bytes.len * 2);
                for (bytes) |b| {
                    buf.appendAssumeCapacity(hex[b >> 4]);
                    buf.appendAssumeCapacity(hex[b & 0x0f]);
                }
            },
        }
    }
    try buf.append(allocator, '\n');
}

test "Postgres binary decoders: bool, int2/4/8/oid, float4/8, uuid, date, time, timestamp, numeric" {
    // bool
    try std.testing.expectEqual(@as(?bool, true), decodeBinaryBool(16, &.{1}));
    try std.testing.expectEqual(@as(?bool, false), decodeBinaryBool(16, &.{0}));
    try std.testing.expectEqual(@as(?bool, null), decodeBinaryBool(16, &.{}));

    // int2, int4, int8, oid
    var b2: [2]u8 = undefined;
    std.mem.writeInt(i16, &b2, -321, .big);
    try std.testing.expectEqual(@as(?i64, -321), decodeBinaryInt(21, &b2));

    var b4: [4]u8 = undefined;
    std.mem.writeInt(i32, &b4, 123456, .big);
    try std.testing.expectEqual(@as(?i64, 123456), decodeBinaryInt(23, &b4));

    var b8: [8]u8 = undefined;
    std.mem.writeInt(i64, &b8, -9_000_000_000_000, .big);
    try std.testing.expectEqual(@as(?i64, -9_000_000_000_000), decodeBinaryInt(20, &b8));

    // float4 & float8
    var f4: [4]u8 = undefined;
    std.mem.writeInt(u32, &f4, @bitCast(@as(f32, 1.5)), .big);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), decodeBinaryFloat(700, &f4).?, 1e-6);

    var f8: [8]u8 = undefined;
    std.mem.writeInt(u64, &f8, @bitCast(@as(f64, -3.14159265)), .big);
    try std.testing.expectApproxEqAbs(@as(f64, -3.14159265), decodeBinaryFloat(701, &f8).?, 1e-12);

    // uuid
    const uuid_bytes = [_]u8{ 0xa0, 0xee, 0xbc, 0x99, 0x9c, 0x0b, 0x4e, 0xf8, 0xbb, 0x6d, 0x6b, 0xb9, 0xbd, 0x38, 0x0a, 0x11 };
    var uuid_buf: [36]u8 = undefined;
    try std.testing.expectEqualStrings("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11", formatBinaryUuid(&uuid_bytes, &uuid_buf).?);

    // date: PG epoch 2000-01-01 = 0; 2025-01-15 = 9146 days; infinity/-infinity sentinels
    var d_buf: [24]u8 = undefined;
    var d0: [4]u8 = undefined;
    std.mem.writeInt(i32, &d0, 0, .big);
    try std.testing.expectEqualStrings("2000-01-01", formatBinaryDate(&d0, &d_buf).?);
    std.mem.writeInt(i32, &d0, 9146, .big);
    try std.testing.expectEqualStrings("2025-01-15", formatBinaryDate(&d0, &d_buf).?);
    std.mem.writeInt(i32, &d0, std.math.maxInt(i32), .big);
    try std.testing.expectEqualStrings("infinity", formatBinaryDate(&d0, &d_buf).?);
    std.mem.writeInt(i32, &d0, std.math.minInt(i32), .big);
    try std.testing.expectEqualStrings("-infinity", formatBinaryDate(&d0, &d_buf).?);
    // BC dates: 0001-01-01 BC = -730485 PG days; 0002-12-31 BC = -730486 PG days
    std.mem.writeInt(i32, &d0, -730485, .big);
    try std.testing.expectEqualStrings("0001-01-01 BC", formatBinaryDate(&d0, &d_buf).?);
    std.mem.writeInt(i32, &d0, -730486, .big);
    try std.testing.expectEqualStrings("0002-12-31 BC", formatBinaryDate(&d0, &d_buf).?);

    // time & timetz: 10:30:05.25 and 10:30:05.25+08 / 10:30:05-05:30
    var t_buf: [24]u8 = undefined;
    var t0: [8]u8 = undefined;
    std.mem.writeInt(i64, &t0, ((10 * 3600 + 30 * 60 + 5) * 1_000_000) + 250_000, .big);
    try std.testing.expectEqualStrings("10:30:05.25", formatBinaryTime(&t0, &t_buf).?);

    var tz_buf: [36]u8 = undefined;
    var tz_wire: [12]u8 = undefined;
    @memcpy(tz_wire[0..8], &t0);
    std.mem.writeInt(i32, tz_wire[8..12], -8 * 3600, .big); // UTC+8 -> -28800s west
    try std.testing.expectEqualStrings("10:30:05.25+08", formatBinaryTimeTz(&tz_wire, &tz_buf).?);
    std.mem.writeInt(i64, tz_wire[0..8], (10 * 3600 + 30 * 60 + 5) * 1_000_000, .big);
    std.mem.writeInt(i32, tz_wire[8..12], 5 * 3600 + 30 * 60, .big); // UTC-05:30 -> +19800s west
    try std.testing.expectEqualStrings("10:30:05-05:30", formatBinaryTimeTz(&tz_wire, &tz_buf).?);

    // timestamp & timestamptz (including pre-2000 negative us, BC, and +/-infinity sentinels)
    var ts_buf: [48]u8 = undefined;
    std.mem.writeInt(i64, &t0, -1_000_000, .big);
    try std.testing.expectEqualStrings("1999-12-31 23:59:59+00", formatBinaryTimestamp(&t0, true, &ts_buf).?);
    std.mem.writeInt(i64, &t0, 0, .big);
    try std.testing.expectEqualStrings("2000-01-01 00:00:00", formatBinaryTimestamp(&t0, false, &ts_buf).?);
    std.mem.writeInt(i64, &t0, std.math.maxInt(i64), .big);
    try std.testing.expectEqualStrings("infinity", formatBinaryTimestamp(&t0, true, &ts_buf).?);
    std.mem.writeInt(i64, &t0, std.math.minInt(i64), .big);
    try std.testing.expectEqualStrings("-infinity", formatBinaryTimestamp(&t0, false, &ts_buf).?);
    std.mem.writeInt(i64, &t0, @as(i64, -730485) * 86_400_000_000, .big);
    try std.testing.expectEqualStrings("0001-01-01 00:00:00 BC", formatBinaryTimestamp(&t0, false, &ts_buf).?);
    try std.testing.expectEqualStrings("0001-01-01 00:00:00+00 BC", formatBinaryTimestamp(&t0, true, &ts_buf).?);

    // bool strict length (raw.len == 1)
    try std.testing.expectEqual(@as(?bool, null), decodeBinaryBool(16, &.{ 1, 0 }));
    try std.testing.expectEqual(@as(?i64, null), decodeBinaryInt(16, &.{ 1, 0 }));

    // jsonb version header fail-closed
    try std.testing.expectEqualStrings("{\"k\":1}", decodeBinaryJsonb("\x01{\"k\":1}").?);
    try std.testing.expectEqual(@as(?[]const u8, null), decodeBinaryJsonb(""));
    try std.testing.expectEqual(@as(?[]const u8, null), decodeBinaryJsonb("\x02{\"k\":1}"));

    // fail-closed decodeBinaryInt / decodeBinaryFloat on unknown OIDs
    try std.testing.expectEqual(@as(?i64, 42), decodeBinaryInt(25, "42"));
    try std.testing.expectEqual(@as(?i64, null), decodeBinaryInt(99999, "42"));
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), decodeBinaryFloat(25, "1.25").?, 1e-9);
    try std.testing.expectEqual(@as(?f64, null), decodeBinaryFloat(99999, "1.25"));

    // FLOAT4 native f32 formatting avoids f64 widening noise
    var f32_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("0.1", formatPgFloatF32(@as(f32, 0.1), &f32_buf));

    // interval (16 bytes: i64 us, i32 days, i32 months)
    var iv_buf: [96]u8 = undefined;
    var iv_wire: [16]u8 = undefined;
    std.mem.writeInt(i64, iv_wire[0..8], (3 * 3600 + 4 * 60 + 5) * 1_000_000 + 500_000, .big);
    std.mem.writeInt(i32, iv_wire[8..12], 2, .big);
    std.mem.writeInt(i32, iv_wire[12..16], 1, .big);
    try std.testing.expectEqualStrings("1 mon 2 days 03:04:05.5", formatBinaryInterval(&iv_wire, &iv_buf).?);
    std.mem.writeInt(i64, iv_wire[0..8], 2 * 3600 * 1_000_000, .big);
    std.mem.writeInt(i32, iv_wire[8..12], 1, .big);
    std.mem.writeInt(i32, iv_wire[12..16], 0, .big);
    try std.testing.expectEqualStrings("1 day 02:00:00", formatBinaryInterval(&iv_wire, &iv_buf).?);
    std.mem.writeInt(i64, iv_wire[0..8], 0, .big);
    std.mem.writeInt(i32, iv_wire[8..12], 0, .big);
    std.mem.writeInt(i32, iv_wire[12..16], 0, .big);
    try std.testing.expectEqualStrings("00:00:00", formatBinaryInterval(&iv_wire, &iv_buf).?);

    // inet & cidr (IPv4 + IPv6)
    var inet_buf: [64]u8 = undefined;
    const ipv4_host = [_]u8{ 2, 32, 0, 4, 127, 0, 0, 1 };
    try std.testing.expectEqualStrings("127.0.0.1", formatBinaryInet(&ipv4_host, false, &inet_buf).?);
    const ipv4_cidr = [_]u8{ 2, 8, 1, 4, 10, 0, 0, 0 };
    try std.testing.expectEqualStrings("10.0.0.0/8", formatBinaryInet(&ipv4_cidr, true, &inet_buf).?);
    const ipv6_loopback = [_]u8{ 3, 128, 0, 16, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    try std.testing.expectEqualStrings("::1", formatBinaryInet(&ipv6_loopback, false, &inet_buf).?);
    const ipv6_cidr = [_]u8{ 3, 32, 1, 16, 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectEqualStrings("2001:db8::/32", formatBinaryInet(&ipv6_cidr, true, &inet_buf).?);
    // invalid family/length fails closed
    try std.testing.expectEqual(@as(?[]const u8, null), formatBinaryInet(&.{ 99, 32, 0, 4, 1, 2, 3, 4 }, false, &inet_buf));

    // long numeric (>600 bytes decimal text): 1.5 with dscale=600
    var long_num_wire: [12]u8 = undefined;
    std.mem.writeInt(u16, long_num_wire[0..2], 2, .big); // ndigits=2
    std.mem.writeInt(i16, long_num_wire[2..4], 0, .big); // weight=0
    std.mem.writeInt(u16, long_num_wire[4..6], 0, .big); // positive
    std.mem.writeInt(u16, long_num_wire[6..8], 600, .big); // dscale=600 (>512 stack buf)
    std.mem.writeInt(u16, long_num_wire[8..10], 1, .big);
    std.mem.writeInt(u16, long_num_wire[10..12], 5000, .big);
    try std.testing.expectEqual(@as(?f64, null), decodeBinaryFloat(1700, &long_num_wire));
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), decodeBinaryFloatWithAlloc(1700, &long_num_wire, std.testing.allocator).?, 1e-12);

    // numeric: -12345.6700 (ndigits=3, weight=1, sign=0x4000, dscale=4, digits=[1, 2345, 6700])
    var num_wire: [14]u8 = undefined;
    std.mem.writeInt(u16, num_wire[0..2], 3, .big);
    std.mem.writeInt(i16, num_wire[2..4], 1, .big);
    std.mem.writeInt(u16, num_wire[4..6], 0x4000, .big);
    std.mem.writeInt(u16, num_wire[6..8], 4, .big);
    std.mem.writeInt(u16, num_wire[8..10], 1, .big);
    std.mem.writeInt(u16, num_wire[10..12], 2345, .big);
    std.mem.writeInt(u16, num_wire[12..14], 6700, .big);
    var num_out: std.ArrayListUnmanaged(u8) = .empty;
    defer num_out.deinit(std.testing.allocator);
    try appendBinaryNumeric(&num_out, std.testing.allocator, &num_wire);
    try std.testing.expectEqualStrings("-12345.6700", num_out.items);
    try std.testing.expectApproxEqAbs(@as(f64, -12345.67), decodeBinaryFloat(1700, &num_wire).?, 1e-9);

    // numeric: 0.0005 (ndigits=1, weight=-1, sign=0, dscale=4, digits=[5])
    var small_wire: [10]u8 = undefined;
    std.mem.writeInt(u16, small_wire[0..2], 1, .big);
    std.mem.writeInt(i16, small_wire[2..4], -1, .big);
    std.mem.writeInt(u16, small_wire[4..6], 0, .big);
    std.mem.writeInt(u16, small_wire[6..8], 4, .big);
    std.mem.writeInt(u16, small_wire[8..10], 5, .big);
    num_out.clearRetainingCapacity();
    try appendBinaryNumeric(&num_out, std.testing.allocator, &small_wire);
    try std.testing.expectEqualStrings("0.0005", num_out.items);

    // numeric: malformed base-10000 digit >= 10000 returns InvalidNumeric instead of panicking
    var bad_wire: [10]u8 = undefined;
    std.mem.writeInt(u16, bad_wire[0..2], 1, .big);
    std.mem.writeInt(i16, bad_wire[2..4], 0, .big);
    std.mem.writeInt(u16, bad_wire[4..6], 0, .big);
    std.mem.writeInt(u16, bad_wire[6..8], 0, .big);
    std.mem.writeInt(u16, bad_wire[8..10], 10000, .big);
    num_out.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidNumeric, appendBinaryNumeric(&num_out, std.testing.allocator, &bad_wire));

    // extreme float formatting never overflows or panics
    var flt_buf: [64]u8 = undefined;
    try std.testing.expect(std.mem.indexOfScalar(u8, formatPgFloat(1e100, &flt_buf), 'e') != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, formatPgFloat(-1e-100, &flt_buf), 'e') != null);
    try std.testing.expectEqualStrings("NaN", formatPgFloat(std.math.nan(f64), &flt_buf));
    try std.testing.expectEqualStrings("Infinity", formatPgFloat(std.math.inf(f64), &flt_buf));
    try std.testing.expectEqualStrings("-Infinity", formatPgFloat(-std.math.inf(f64), &flt_buf));
}

test "Postgres COPY text format: escaping, NULL, scalars, bytea, and COPY SQL builder" {
    const alloc = std.testing.allocator;
    var sql_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer sql_buf.deinit(alloc);
    try buildCopyStatement(&sql_buf, alloc, "public.events", &.{ "id", "payload", "raw" });
    try std.testing.expectEqualStrings("COPY \"public\".\"events\" (\"id\", \"payload\", \"raw\") FROM STDIN", sql_buf.items);

    var row_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer row_buf.deinit(alloc);
    try appendCopyTextRow(&row_buf, alloc, &.{
        .{ .int = 42 },
        .{ .bool = true },
        .{ .float = 3.5 },
        .null,
        .{ .string = "a\tb\nc\\d\re" },
        .{ .bytes = &.{ 0xde, 0xad, 0xbe, 0xef } },
    });
    try std.testing.expectEqualStrings("42\tt\t3.5\t\\N\ta\\tb\\nc\\\\d\\re\t\\\\xdeadbeef\n", row_buf.items);

    // Extreme floats round-trip via scientific notation without panicking
    row_buf.clearRetainingCapacity();
    try appendCopyTextRow(&row_buf, alloc, &.{
        .{ .float = 1e100 },
        .{ .float = -1e-100 },
        .{ .float = std.math.nan(f64) },
    });
    try std.testing.expect(std.mem.endsWith(u8, row_buf.items, "\tNaN\n"));

    // CopyIn schema-qualified table validation
    try validateCopyTableIdent("events");
    try validateCopyTableIdent("public.events");
    try std.testing.expectError(error.InvalidIdentifier, validateCopyTableIdent(""));
    try std.testing.expectError(error.InvalidIdentifier, validateCopyTableIdent(".events"));
    try std.testing.expectError(error.InvalidIdentifier, validateCopyTableIdent("public."));
    try std.testing.expectError(error.InvalidIdentifier, validateCopyTableIdent("a.b.c"));
    try std.testing.expectError(error.InvalidIdentifier, validateCopyTableIdent("public.events;drop"));
}

test "Postgres PgBoundParams rejects embedded NUL in text strings but allows NUL in binary bytes" {
    const alloc = std.testing.allocator;

    // Text parameter containing embedded NUL must fail with BindFailed rather
    // than silently truncating at the NUL byte inside libpq.
    {
        var params: PostgresDriver.PgBoundParams = .{};
        defer params.deinit(alloc);
        try std.testing.expectError(
            error.BindFailed,
            params.init(alloc, &.{.{ .string = "admin\x00x" }}),
        );
    }

    // Heap-overflow text (> text_stack_cap) containing NUL also fails cleanly
    // without allocating or leaking.
    {
        var long_nul: [600]u8 = @splat('a');
        long_nul[550] = 0;
        var params: PostgresDriver.PgBoundParams = .{};
        defer params.deinit(alloc);
        try std.testing.expectError(
            error.BindFailed,
            params.init(alloc, &.{.{ .string = &long_nul }}),
        );
    }

    // Prior heap-allocated string and >16 heap-array args before a NUL string:
    // deinit frees all prior allocations (0 leaks under testing.allocator).
    {
        const long_ok: [600]u8 = @splat('z');
        var args: [18]Value = @splat(.{ .int = 1 });
        args[0] = .{ .string = &long_ok };
        args[17] = .{ .string = "bad\x00tail" };
        var params: PostgresDriver.PgBoundParams = .{};
        defer params.deinit(alloc);
        try std.testing.expectError(error.BindFailed, params.init(alloc, &args));
    }

    // Binary `.bytes` uses format = 1 where libpq honors `lengths[i]` and NUL
    // bytes are completely legal.
    {
        const bin = "a\x00b";
        var params: PostgresDriver.PgBoundParams = .{};
        defer params.deinit(alloc);
        try params.init(alloc, &.{.{ .bytes = bin }});
        try std.testing.expectEqual(@as(c_int, 1), params.formats[0]);
        try std.testing.expectEqual(@as(c_int, 3), params.lengths[0]);
        const ptr: [*]const u8 = @ptrCast(params.values[0].?);
        try std.testing.expectEqualSlices(u8, bin, ptr[0..3]);
    }
}

test "Postgres PgBoundParams rejects lengths exceeding maxInt(c_int)" {
    if (std.math.maxInt(usize) <= std.math.maxInt(c_int)) return;
    const alloc = std.testing.allocator;
    const over_c_int: usize = @as(usize, std.math.maxInt(c_int)) + 1;
    const fake_bytes: [*]const u8 = @ptrFromInt(0x1000);
    const huge_slice = fake_bytes[0..over_c_int];

    // Oversized string fails before scanning/copying `huge_slice`.
    {
        var params: PostgresDriver.PgBoundParams = .{};
        defer params.deinit(alloc);
        try std.testing.expectError(error.BindFailed, params.init(alloc, &.{.{ .string = huge_slice }}));
    }

    // Oversized bytes fails before casting length to c_int.
    {
        var params: PostgresDriver.PgBoundParams = .{};
        defer params.deinit(alloc);
        try std.testing.expectError(error.BindFailed, params.init(alloc, &.{.{ .bytes = huge_slice }}));
    }

    // Oversized args slice fails before allocating or casting `args.len`.
    {
        const fake_vals: [*]const Value = @ptrFromInt(@alignOf(Value) * 64);
        var params: PostgresDriver.PgBoundParams = .{};
        defer params.deinit(alloc);
        try std.testing.expectError(error.BindFailed, params.init(alloc, fake_vals[0..over_c_int]));
    }
}

test "Postgres preparedInvalidationForSqlstate classifies 0A000 and 26000" {
    try std.testing.expectEqual(
        PostgresDriver.PreparedInvalidation.drop_local,
        PostgresDriver.preparedInvalidationForSqlstate("26000"),
    );
    try std.testing.expectEqual(
        PostgresDriver.PreparedInvalidation.deallocate_or_mark_stale,
        PostgresDriver.preparedInvalidationForSqlstate("0A000"),
    );
    try std.testing.expectEqual(
        PostgresDriver.PreparedInvalidation.none,
        PostgresDriver.preparedInvalidationForSqlstate("23505"),
    );
    try std.testing.expectEqual(
        PostgresDriver.PreparedInvalidation.none,
        PostgresDriver.preparedInvalidationForSqlstate("42P01"),
    );
    try std.testing.expectEqual(
        PostgresDriver.PreparedInvalidation.none,
        PostgresDriver.preparedInvalidationForSqlstate("0A00"),
    );
    try std.testing.expectEqual(
        PostgresDriver.PreparedInvalidation.none,
        PostgresDriver.preparedInvalidationForSqlstate(""),
    );
    try std.testing.expectEqual(
        PostgresDriver.PreparedInvalidation.none,
        PostgresDriver.preparedInvalidationForSqlstate(null),
    );
}

test "Postgres evictCacheEntry removes a single entry and preserves LRU order" {
    var cch: PreparedCache(4, *PostgresDriver.PgStmt) = .{};
    var s1 = PostgresDriver.PgStmt{ .name_buf = std.mem.zeroes([20]u8), .name_len = 0, .prep = @ptrFromInt(0x1) };
    var s2 = PostgresDriver.PgStmt{ .name_buf = std.mem.zeroes([20]u8), .name_len = 0, .prep = @ptrFromInt(0x2) };
    var s3 = PostgresDriver.PgStmt{ .name_buf = std.mem.zeroes([20]u8), .name_len = 0, .prep = @ptrFromInt(0x3) };

    const Ctx = struct {
        next: *PostgresDriver.PgStmt,
        deinit_calls: usize = 0,
        last_freed: ?*PostgresDriver.PgStmt = null,

        fn prep(ctx: *@This(), _: []const u8) !*PostgresDriver.PgStmt {
            return ctx.next;
        }
        fn deinit(ctx: *@This(), h: *PostgresDriver.PgStmt) void {
            ctx.deinit_calls += 1;
            ctx.last_freed = h;
        }
    };
    var ctx = Ctx{ .next = &s1 };
    _ = try cch.getOrPrepare("SELECT $1", &ctx, Ctx.prep, &ctx, Ctx.deinit);
    ctx.next = &s2;
    _ = try cch.getOrPrepare("SELECT $1 + 1", &ctx, Ctx.prep, &ctx, Ctx.deinit);
    ctx.next = &s3;
    _ = try cch.getOrPrepare("SELECT $1 + 2", &ctx, Ctx.prep, &ctx, Ctx.deinit);
    // LRU order is now [s3 (MRU), s2, s1 (LRU)].
    try std.testing.expectEqual(@as(usize, 3), cch.len);

    // Evict middle entry (s2): s3 remains MRU, s1 remains LRU.
    try std.testing.expect(evictCacheEntry(@TypeOf(cch), &cch, &s2, &ctx, Ctx.deinit));
    try std.testing.expectEqual(@as(usize, 2), cch.len);
    try std.testing.expectEqual(@as(usize, 1), ctx.deinit_calls);
    try std.testing.expectEqual(&s2, ctx.last_freed.?);
    try std.testing.expectEqual(@as(usize, 1), cch.stats().invalidations);
    try std.testing.expectEqual(&s3, cch.stmts[cch.order[0]]);
    try std.testing.expectEqual(&s1, cch.stmts[cch.order[1]]);

    // Missing entry is a no-op returning false.
    try std.testing.expect(!evictCacheEntry(@TypeOf(cch), &cch, &s2, &ctx, Ctx.deinit));
    try std.testing.expectEqual(@as(usize, 1), ctx.deinit_calls);

    // Surviving entries still hit by SQL without re-preparing.
    var extra = PostgresDriver.PgStmt{ .name_buf = std.mem.zeroes([20]u8), .name_len = 0, .prep = @ptrFromInt(0x4) };
    ctx.next = &extra;
    const hit1 = try cch.getOrPrepare("SELECT $1", &ctx, Ctx.prep, &ctx, Ctx.deinit);
    try std.testing.expectEqual(&s1, hit1.stmt);
    const hit3 = try cch.getOrPrepare("SELECT $1 + 2", &ctx, Ctx.prep, &ctx, Ctx.deinit);
    try std.testing.expectEqual(&s3, hit3.stmt);

    // Evict remaining entries down to empty.
    try std.testing.expect(evictCacheEntry(@TypeOf(cch), &cch, &s3, &ctx, Ctx.deinit));
    try std.testing.expectEqual(@as(usize, 1), cch.len);
    try std.testing.expectEqual(&s1, cch.stmts[cch.order[0]]);
    try std.testing.expect(evictCacheEntry(@TypeOf(cch), &cch, &s1, &ctx, Ctx.deinit));
    try std.testing.expectEqual(@as(usize, 0), cch.len);
    try std.testing.expectEqual(@as(usize, 3), ctx.deinit_calls);
}

test "PostgresTx.commit and PostgresSavepoint.commit reject inactive state with TxFailed" {
    var tx_committed = PostgresTx{ .driver = undefined, .state = .committed };
    try std.testing.expectError(error.TxFailed, PostgresTx.commit(&tx_committed));

    var tx_rolled = PostgresTx{ .driver = undefined, .state = .rolled_back };
    try std.testing.expectError(error.TxFailed, PostgresTx.commit(&tx_rolled));

    var sp_inactive = PostgresSavepoint{
        .driver = undefined,
        .name = @constCast("sp1"),
        .active = false,
    };
    try std.testing.expectError(error.TxFailed, sp_inactive.commit());
}
