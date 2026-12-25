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
            cch.evictAll(self, releaseStmt);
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
    pub fn resetSession(self: *PostgresDriver) !void {
        try self.ensureAlive();
        if (self.cache) |*cch| {
            cch.evictAll(self, releaseStmt);
        }
        // Execute all four cleanup statements in one simple-query round trip.
        // Drop temp objects and reset GUCs (search_path, role, statement_timeout)
        // BEFORE unlocking advisory locks, and schema-qualify `pg_catalog.` so a
        // previous borrower cannot shadow `pg_advisory_unlock_all()` via pg_temp.
        try self.execSimple(
            "DISCARD TEMP; RESET ALL; SELECT pg_catalog.pg_advisory_unlock_all(); SET client_encoding TO 'UTF8'",
        );
        self.current_statement_timeout = .default;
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
                        const empty: [:0]const u8 = "";
                        self.values[i] = if (v.len == 0) empty.ptr else @ptrCast(v.ptr);
                        self.lengths[i] = @intCast(v.len);
                        self.formats[i] = 1;
                    },
                }
            }
        }

        fn putText(self: *PgBoundParams, allocator: std.mem.Allocator, i: usize, s: []const u8) !void {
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

    pub fn exec(self: *PostgresDriver, sql: []const u8, args: []const Value) driver.Error!driver.Result {
        try self.ensureAlive();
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
                .nParams = @intCast(args.len),
                .hash = std.hash.Wyhash.hash(0, sql),
            };

            const prepared = cch.getOrPrepare(sql, pctx, preparePgStmt, self, releaseStmt) catch |err| return self.noteError(driver.asDriverError(err));

            // The cache keeps the handle only when it had room for it. A
            // statement it could not keep is ours to release after the call —
            // otherwise the server-side statement outlives it, and the next
            // `PQprepare` under that name is the 42P05 failure.
            defer if (!prepared.cached) releaseStmt(self, prepared.stmt);

            const res = c.PQexecPrepared(
                self.conn,
                prepared.stmt.name(),
                @intCast(args.len),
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
                logPgResultError(self.conn, res, "exec-prepared");
                return self.noteError(sqlstateToError(self.conn, res.?));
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
            @intCast(args.len),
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
                .nParams = @intCast(args.len),
                .hash = std.hash.Wyhash.hash(0, query_sql),
            };

            const prepared = cch.getOrPrepare(query_sql, pctx, preparePgStmt, self, releaseStmt) catch |err| return self.noteError(driver.asDriverError(err));

            // The cache keeps the handle only when it had room for it. A
            // statement it could not keep is ours to release after the call —
            // otherwise the server-side statement outlives it, and the next
            // `PQprepare` under that name is the 42P05 failure.
            defer if (!prepared.cached) releaseStmt(self, prepared.stmt);

            const res = c.PQexecPrepared(
                self.conn,
                prepared.stmt.name(),
                @intCast(args.len),
                params.valuesPtr(),
                params.lengthsPtr(),
                params.formatsPtr(),
                0, // text results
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
            @intCast(args.len),
            null,
            params.valuesPtr(),
            params.lengthsPtr(),
            params.formatsPtr(),
            0,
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
        const sql_z = try self.allocator.dupeSentinel(u8, sql, 0);
        defer self.allocator.free(sql_z);

        const res = c.PQprepare(self.conn, "", sql_z.ptr, @intCast(args.len), null) orelse {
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
                const tx_status = c.PQtransactionStatus(self_ptr.conn);
                const is_rollback_or_commit = blk: {
                    const kw = cache_mod.firstKeyword(q);
                    break :blk std.ascii.eqlIgnoreCase(kw, "ROLLBACK") or std.ascii.eqlIgnoreCase(kw, "COMMIT");
                };
                if (tx_status != c.PQTRANS_INERROR and !is_rollback_or_commit) {
                    try self_ptr.applyStatementTimeout(ctx);
                }
                const res = self_ptr.exec(q, a) catch |err| return toDriverError(err);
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
    return stmt;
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
        if (!self.active) return;
        try execSavepointStmt(self.driver, "RELEASE", self.name);
        self.active = false;
    }

    fn rollback(self: *PostgresSavepoint) !void {
        if (!self.active) return;
        try execSavepointStmt(self.driver, "ROLLBACK TO", self.name);
        self.driver.current_statement_timeout = .unknown;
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
        if (self.state != .active) return;
        const was_aborted = c.PQtransactionStatus(self.driver.conn) == c.PQTRANS_INERROR;
        _ = self.driver.exec("COMMIT", &.{}) catch |err| return toDriverError(err);
        if (was_aborted) {
            // COMMIT on an aborted tx rolls back transactional SETs.
            self.driver.current_statement_timeout = .unknown;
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
        const row = self.currentRow();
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

    fn getInt(ptr: *anyopaque, index: usize) ?i64 {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        const text = self.textOf(index) orelse return null;
        return std.fmt.parseInt(i64, text, 10) catch null;
    }

    fn getFloat(ptr: *anyopaque, index: usize) ?f64 {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        const text = self.textOf(index) orelse return null;
        return std.fmt.parseFloat(f64, text) catch null;
    }

    /// The column's value as text.
    ///
    /// A `bytea` column is decoded to its raw bytes here as well, so that
    /// `getText` and `getBlob` mean the same thing for it: a `bytea`'s text form
    /// is an *encoding* of the value (`\xdeadbeef` for four bytes), never the
    /// value, and which getter a consumer reached for must not change that. A
    /// caller who wants the encoded text asks the server for it
    /// (`encode(col,'hex')`), which arrives as `text` and is passed through.
    fn getText(ptr: *anyopaque, index: usize) ?[]const u8 {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        const text = self.textOf(index) orelse return null;
        if (!self.isByteaColumn(index)) return text;
        return self.decodedBytea(index, text);
    }

    /// The column's bytes: a `bytea` decoded from its text form, everything else
    /// the text libpq delivered — which for a non-`bytea` column is what a blob
    /// reader has always been handed, so nothing else moves.
    fn getBlob(ptr: *anyopaque, index: usize) ?[]const u8 {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        if (c.PQgetisnull(self.result, self.currentRow(), @intCast(index)) != 0) return null;
        const val = c.PQgetvalue(self.result, self.currentRow(), @intCast(index));
        if (val == null) return null;
        // PQgetlength, not the span: a text result is sliced by its length.
        const length = c.PQgetlength(self.result, self.currentRow(), @intCast(index));
        if (length < 0) return null;
        const raw = val[0..@intCast(length)];
        if (!self.isByteaColumn(index)) return raw;
        return self.decodedBytea(index, raw);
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
        const grown = try self.allocator.alloc(u8, need);
        errdefer self.allocator.free(grown);
        try self.bytea_retired.append(self.allocator, current);
        self.bytea_bufs.items[index] = grown;
        return grown;
    }

    fn getBool(ptr: *anyopaque, index: usize) ?bool {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        const text = self.textOf(index) orelse return null;
        // An empty text answers false, as the raw `val[0]` read of the NUL
        // terminator did; the length guard keeps the slice access in bounds.
        return text.len != 0 and text[0] == 't';
    }

    fn isNull(ptr: *anyopaque, index: usize) bool {
        const self: *PostgresRows = @ptrCast(@alignCast(ptr));
        return c.PQgetisnull(self.result, self.currentRow(), @intCast(index)) != 0;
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
