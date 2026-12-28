const std = @import("std");
const c = @import("mysql_c");
const Value = @import("builder.zig").Value;
const Dialect = @import("../base/dialect.zig").Dialect;
const driver = @import("driver.zig");
const cache = @import("cache.zig");
const sql_ident = @import("ident.zig");
const zent_log = @import("../base/log.zig");

/// The value `mysql_affected_rows` and `mysql_stmt_affected_rows` return when
/// they have no count to give. The C API documents it as `(my_ulonglong)-1`, so
/// it is the all-ones value rather than a negative number — comparing the
/// unsigned result against this constant is what keeps it out of `usize`.
const no_affected_rows: c.my_ulonglong = ~@as(c.my_ulonglong, 0);

fn toDriverError(err: anyerror) driver.Error {
    return switch (err) {
        error.MySQLInitFailed, error.MySQLConnectFailed, error.MySQLConfigFailed => error.ConnectionFailed,
        error.MySQLExecFailed => error.ExecFailed,
        error.MySQLParamCountMismatch => error.ParamCountMismatch,
        error.MySQLStmtFailed, error.MySQLBindResultFailed, error.MySQLNotAQuery => error.QueryFailed,
        error.MySQLPingFailed => error.PingFailed,
        error.MySQLDataTruncated => error.ProtocolError,
        error.MySQLFetchFailed => error.ProtocolError,
        else => driver.asDriverError(err),
    };
}

/// Errnos whose driver.Error carries caller-actionable meaning (constraint
/// violations, timeouts, retryable transaction aborts, and a lost connection)
/// and must be propagated verbatim instead of collapsing into the generic
/// MySQLExecFailed / MySQLStmtFailed. `ConnectionFailed` belongs here because
/// the pool has to tell "this connection is gone, discard it" from "this
/// statement failed"; the PostgreSQL driver reports the same condition, so
/// leaving it out also made the two dialects answer differently.
fn isDistinctErrno(err: driver.Error) bool {
    return switch (err) {
        error.ConnectionFailed,
        error.QueryTimeout,
        error.UniqueViolation,
        error.NotNullViolation,
        error.ForeignKeyViolation,
        error.DeadlockDetected,
        error.SerializationFailure,
        error.LockTimeout,
        => true,
        else => false,
    };
}

/// Log a failed mysql_options call (non-fatal: connection can still proceed
/// with defaults, e.g. a missing socket timeout just loses the guard).
fn checkOpt(name: []const u8, rc: c_int) void {
    if (rc != 0) zent_log.warn("mysql_options({s}) failed rc={d}", .{ name, rc });
}

/// Hard-fail when a security-relevant option could not be applied. Silently
/// downgrading SSL enforcement would violate the caller's stated policy.
fn requireOpt(name: []const u8, rc: c_int) !void {
    if (rc != 0) {
        zent_log.err("mysql_options({s}) failed rc={d}", .{ name, rc });
        return error.MySQLConfigFailed;
    }
}

/// Apply `SslConfig` to an initialized (not yet connected) handle.
///
/// Pulled out of `connectOptsSslSocket` so the preferred/disabled verify-off
/// contract can be pinned without a server (Connector/C 3.4's auth plugin
/// force-SSL when `tls_allow_invalid_server_cert` stays at its calloc 0 —
/// see the block comment inside).
fn applySslConfig(conn: *c.MYSQL, cfg: MySQLDriver.SslConfig) !void {
    // mysql_ssl_set's parameter order is (key, cert, ca, capath, cipher).
    const key_ptr: ?[*:0]const u8 = if (cfg.key) |v| v.ptr else null;
    const cert_ptr: ?[*:0]const u8 = if (cfg.cert) |v| v.ptr else null;
    const ca_ptr: ?[*:0]const u8 = if (cfg.ca) |v| v.ptr else null;
    const capath_ptr: ?[*:0]const u8 = if (cfg.capath) |v| v.ptr else null;
    const cipher_ptr: ?[*:0]const u8 = if (cfg.cipher) |v| v.ptr else null;
    const has_material = cfg.ca != null or cfg.capath != null or
        cfg.cert != null or cfg.key != null or cfg.cipher != null;

    // SSL mode. Note: this mariadb-connector-c build exposes
    // MYSQL_OPT_SSL_ENFORCE but not MYSQL_OPT_SSL_MODE; calling
    // mysql_ssl_set implicitly enforces SSL (that combination broke
    // plain servers like the CI mariadb container), so PREFERRED does not
    // touch SSL at all unless the caller explicitly supplied material —
    // those files would otherwise be silently ignored, and a caller that
    // names a CA/cert wants TLS regardless of the fallback hint.
    // Connector/C 3.4's auth plugin (plugins/auth/my_auth.c) does:
    //
    //   if (ssl_key|cert|ca|…|use_ssl|tls_fp|…|!tls_allow_invalid_server_cert)
    //       use_ssl = 1;
    //
    // so a fresh handle — `extension` calloc'd with
    // `tls_allow_invalid_server_cert == 0` — **forces SSL** even when
    // `MYSQL_OPT_SSL_ENFORCE` was set to 0. Against a server with
    // `have_ssl=DISABLED` (compose MariaDB, CI's plain image) that then
    // answers `TLS/SSL error: SSL is required, but the server does not
    // support it`. `MYSQL_OPT_SSL_VERIFY_SERVER_CERT=0` flips
    // `tls_allow_invalid_server_cert` to 1 (the option stores the
    // negation), which both stops the force-on and lets a plaintext
    // fallback succeed when the server has no SSL. Homebrew 3.4.x hits
    // this; CI's older Ubuntu `libmariadb` did not surface it the same
    // way — keep the verify-off on preferred/disabled so both agree.
    switch (cfg.mode) {
        .required => {
            _ = c.mysql_ssl_set(conn, key_ptr, cert_ptr, ca_ptr, capath_ptr, cipher_ptr);
            const enforce: c.my_bool = 1;
            try requireOpt("ssl_enforce(required)", c.mysql_options(conn, c.MYSQL_OPT_SSL_ENFORCE, &enforce));
        },
        .preferred => {
            if (has_material) {
                _ = c.mysql_ssl_set(conn, key_ptr, cert_ptr, ca_ptr, capath_ptr, cipher_ptr);
            } else {
                // No material: do not force peer verification (see block
                // comment above). With material, mysql_ssl_set already
                // implied TLS; leave verify at the connector default.
                const verify: c.my_bool = 0;
                checkOpt("ssl_verify(preferred)", c.mysql_options(conn, c.MYSQL_OPT_SSL_VERIFY_SERVER_CERT, &verify));
            }
            const enforce: c.my_bool = 0;
            checkOpt("ssl_enforce(preferred)", c.mysql_options(conn, c.MYSQL_OPT_SSL_ENFORCE, &enforce));
        },
        .disabled => {
            // No SSL at all; any TLS material is intentionally ignored.
            const enforce: c.my_bool = 0;
            checkOpt("ssl_enforce(disabled)", c.mysql_options(conn, c.MYSQL_OPT_SSL_ENFORCE, &enforce));
            const verify: c.my_bool = 0;
            checkOpt("ssl_verify(disabled)", c.mysql_options(conn, c.MYSQL_OPT_SSL_VERIFY_SERVER_CERT, &verify));
        },
        .verify_ca => {
            _ = c.mysql_ssl_set(conn, key_ptr, cert_ptr, ca_ptr, capath_ptr, cipher_ptr);
            const enforce: c.my_bool = 1;
            try requireOpt("ssl_enforce(verify_ca)", c.mysql_options(conn, c.MYSQL_OPT_SSL_ENFORCE, &enforce));
            const verify: c.my_bool = 1;
            try requireOpt("ssl_verify_server_cert", c.mysql_options(conn, c.MYSQL_OPT_SSL_VERIFY_SERVER_CERT, &verify));
        },
    }
}

/// Map a MySQL errno to a driver.Error variant.
pub fn errnoToError(errno: c_uint) driver.Error {
    return switch (errno) {
        1040, 1043, 1129, 1130 => error.ConnectionFailed, // Too many connections / host blocked
        1045, 1044 => error.ConnectionFailed, // Access denied
        1053, 1927 => error.ConnectionFailed, // Server shutdown / MariaDB connection killed
        1062, 1586 => error.UniqueViolation, // Duplicate entry
        1048 => error.NotNullViolation, // Column cannot be null
        1451, 1452 => error.ForeignKeyViolation, // FK constraint fails
        1064, 1146, 1054, 1060 => error.QueryFailed, // Syntax / no such table / bad column
        1142, 1143 => error.ExecFailed, // Permission denied
        1213 => error.DeadlockDetected, // ER_LOCK_DEADLOCK
        1205 => error.LockTimeout, // ER_LOCK_WAIT_TIMEOUT
        1317, 1406 => error.ExecFailed, // Query interrupted / data too long
        1969 => error.QueryTimeout, // MariaDB ER_STATEMENT_TIMEOUT
        2002, 2003, 2006, 2013, 2026, 2055 => error.ConnectionFailed, // Connection lost / SSL error
        3024 => error.QueryTimeout, // ER_QUERY_TIMEOUT
        else => error.DriverFailed,
    };
}

/// Read the errno for a failed prepared-statement C call. Statement-level
/// errors live on `stmt` (`mysql_stmt_errno`), while connection-level errors
/// may only be recorded on `conn` (`mysql_errno`), so prefer `stmt` and fall
/// back to `conn` when `stmt` reports 0.
fn stmtErrno(conn: *c.MYSQL, stmt: *c.MYSQL_STMT) c_uint {
    const se = c.mysql_stmt_errno(stmt);
    return if (se != 0) se else c.mysql_errno(conn);
}

pub const MySQLDriver = struct {
    conn: *c.MYSQL,
    allocator: std.mem.Allocator,
    /// Default socket timeouts used when no ExecutionContext deadline is present.
    default_read_timeout: c_uint = 30,
    default_write_timeout: c_uint = 30,
    /// Tracks whether the connection currently has an active transaction.
    in_tx: bool = false,
    /// Set when the server-side connection is lost (errno 2002/2003/2006/2013).
    /// Once dead, every operation fails fast WITHOUT touching the C handle —
    /// libmysqlclient dereferences freed/poisoned memory on dead connections,
    /// which segfaults under concurrent load. Pool must close & discard it.
    dead: bool = false,
    /// Optional prepared-statement cache. Set this field after `connect()` to
    /// enable caching; null (the default) disables it.
    cache: ?cache.PreparedCache(16, *c.MYSQL_STMT) = null,
    /// Server-side statement timeout currently set on this connection, in
    /// milliseconds. `null` means the server DEFAULT (no timeout). Tracked so
    /// a statement only pays a `SET SESSION` round trip when the desired value
    /// differs from what the connection already has.
    current_server_timeout_ms: ?u32 = null,
    /// True after a statement that can change session state. The pool skips
    /// `resetSession` when this is still false. `ping` uses `mysql_ping` and
    /// does not set it.
    session_dirty: bool = false,

    /// Fail fast when the connection has been lost (avoids segfault on the
    /// stale libmysqlclient handle).
    fn ensureAlive(self: *MySQLDriver) driver.Error!void {
        if (self.dead) {
            @branchHint(.cold);
            return error.ConnectionFailed;
        }
    }

    /// Mark the connection dead after a lost-connection errno.
    inline fn markDead(self: *MySQLDriver, err: anyerror) void {
        if (err == error.ConnectionFailed) self.dead = true;
    }

    /// Record a failed C call on the driver and return the classification to
    /// report, or `null` when the caller must collapse it into its generic
    /// failure.
    ///
    /// Every collapse site funnels through here so a lost connection is always
    /// flagged (`markDead`, so the pool discards the handle and nothing reads
    /// from it again) and always reported as `ConnectionFailed` — the retryable
    /// class callers switch on — rather than as `ExecFailed` / `QueryFailed`.
    /// Timeouts and constraint violations keep their own classification for the
    /// same reason; anything else returns `null`.
    fn classifyFailure(self: *MySQLDriver, errno: c_uint) ?driver.Error {
        const err = errnoToError(errno);
        self.markDead(err);
        return if (isDistinctErrno(err)) err else null;
    }

    /// MySQL SSL mode.
    pub const SslMode = enum(u32) {
        disabled = 1,
        preferred = 2,
        required = 3,
        verify_ca = 4,
    };

    /// TLS material for the `connectOptsSsl*` entry points. Paths are PEM
    /// files, all null-terminated, and are borrowed only for the duration of
    /// the connect call.
    ///
    /// The mode on its own is not enough to verify anything: `verify_ca`
    /// needs `ca` (or `capath`) to have something to validate the server
    /// certificate against — with neither, the connector can still complete
    /// the handshake, so the mode alone is only a policy hint. Mutual TLS
    /// (e.g. a server-side `REQUIRE X509`) needs both `cert` and `key`;
    /// supplying only one leaves the server unsatisfied.
    ///
    /// Supplying any path also makes the handshake mandatory in this
    /// connector build (`mysql_ssl_set` implies enforcement), so `preferred`
    /// falls back to plaintext only when no material is given.
    pub const SslConfig = struct {
        mode: SslMode = .preferred,
        /// PEM bundle of trusted CAs (mysql_ssl_set's `ca`).
        ca: ?[:0]const u8 = null,
        /// Directory of hashed CA certificates (mysql_ssl_set's `capath`).
        capath: ?[:0]const u8 = null,
        /// Client certificate for mutual TLS (mysql_ssl_set's `cert`).
        cert: ?[:0]const u8 = null,
        /// Client private key for mutual TLS (mysql_ssl_set's `key`).
        key: ?[:0]const u8 = null,
        /// Cipher list (mysql_ssl_set's `cipher`).
        cipher: ?[:0]const u8 = null,
    };

    pub fn connect(allocator: std.mem.Allocator, host: [:0]const u8, port: u32, user: [:0]const u8, passwd: [:0]const u8, dbname: [:0]const u8) !MySQLDriver {
        return connectOpts(allocator, host, port, user, passwd, dbname, .preferred);
    }

    pub fn connectOpts(allocator: std.mem.Allocator, host: [:0]const u8, port: u32, user: [:0]const u8, passwd: [:0]const u8, dbname: [:0]const u8, ssl_mode: SslMode) !MySQLDriver {
        return connectOptsSsl(allocator, host, port, user, passwd, dbname, .{ .mode = ssl_mode });
    }

    /// Connect with a unix socket instead of TCP. `unix_socket == null`
    /// means TCP.
    pub fn connectOptsSocket(allocator: std.mem.Allocator, host: [:0]const u8, port: u32, user: [:0]const u8, passwd: [:0]const u8, dbname: [:0]const u8, ssl_mode: SslMode, unix_socket: ?[:0]const u8) !MySQLDriver {
        return connectOptsSslSocket(allocator, host, port, user, passwd, dbname, .{ .mode = ssl_mode }, unix_socket);
    }

    /// Like `connectOpts`, but carries CA/client-certificate/key/cipher.
    pub fn connectOptsSsl(allocator: std.mem.Allocator, host: [:0]const u8, port: u32, user: [:0]const u8, passwd: [:0]const u8, dbname: [:0]const u8, cfg: SslConfig) !MySQLDriver {
        return connectOptsSslSocket(allocator, host, port, user, passwd, dbname, cfg, null);
    }

    pub fn connectOptsSslSocket(allocator: std.mem.Allocator, host: [:0]const u8, port: u32, user: [:0]const u8, passwd: [:0]const u8, dbname: [:0]const u8, cfg: SslConfig, unix_socket: ?[:0]const u8) !MySQLDriver {
        const conn = c.mysql_init(null);
        if (conn == null) return error.MySQLInitFailed;
        errdefer c.mysql_close(conn);

        // Set connect timeout (10s) and read/write timeouts (30s).
        const default_read_timeout: c_uint = 30;
        const default_write_timeout: c_uint = 30;
        {
            const connect_timeout: c_uint = 10;
            checkOpt("connect_timeout", c.mysql_options(conn, c.MYSQL_OPT_CONNECT_TIMEOUT, &connect_timeout));
            checkOpt("read_timeout", c.mysql_options(conn, c.MYSQL_OPT_READ_TIMEOUT, &default_read_timeout));
            checkOpt("write_timeout", c.mysql_options(conn, c.MYSQL_OPT_WRITE_TIMEOUT, &default_write_timeout));
        }

        try applySslConfig(conn, cfg);

        const sock_ptr: ?[*:0]const u8 = if (unix_socket) |s| s.ptr else null;
        const ret = c.mysql_real_connect(conn, host.ptr, user.ptr, passwd.ptr, dbname.ptr, @intCast(port), sock_ptr, 0);
        if (ret == null) {
            const msg = c.mysql_error(conn);
            // warn (not err): a refused connection is an expected, recoverable
            // outcome (server not running / integration-test skip path), and
            // the test framework fails on err-level logs even in skipped tests.
            zent_log.warn("mysql connect failed: {s}", .{std.mem.span(msg)});
            return error.MySQLConnectFailed;
        }

        // Set UTF-8
        _ = c.mysql_set_character_set(conn, "utf8mb4");

        return MySQLDriver{
            .conn = conn,
            .allocator = allocator,
            .default_read_timeout = default_read_timeout,
            .default_write_timeout = default_write_timeout,
        };
    }

    /// Drop session leftovers so a pooled connection can be reused safely.
    ///
    /// `mysql_reset_connection` clears user variables, session settings and
    /// temp tables, and **also drops prepared statements**. The cache is
    /// evicted first so the next borrower does not execute a closed stmt.
    /// Charset is restored to utf8mb4 afterwards.
    pub fn resetSession(self: *MySQLDriver) !void {
        try self.ensureAlive();
        if (self.cache) |*cached| {
            cached.evictAll({}, closeStmt);
        }
        if (comptime !@hasDecl(c, "mysql_reset_connection")) {
            @compileError("mysql_reset_connection is required for pooled session reset");
        }
        if (c.mysql_reset_connection(self.conn) != 0) {
            const errno = c.mysql_errno(self.conn);
            logMySQLError(self, self.conn, "session reset");
            if (self.classifyFailure(errno)) |err| return err;
            return error.MySQLExecFailed;
        }
        if (c.mysql_set_character_set(self.conn, "utf8mb4") != 0) {
            const errno = c.mysql_errno(self.conn);
            logMySQLError(self, self.conn, "session reset charset");
            if (self.classifyFailure(errno)) |err| return err;
            return error.MySQLExecFailed;
        }
        self.current_server_timeout_ms = null;
        self.session_dirty = false;
        self.in_tx = false;
    }

    pub fn close(self: *MySQLDriver) void {
        if (self.cache) |*cached| {
            cached.evictAll({}, closeStmt);
        }
        c.mysql_close(self.conn);
    }

    /// A read-only snapshot of the prepared-statement cache's counters.
    ///
    /// `null` when no cache is attached (the default: `cache` is null until a
    /// caller opts in) — no cache means no lookups, not a cache that missed
    /// everything. See `cache.PreparedCacheSized.Stats` for what each counter
    /// means.
    ///
    /// The driver has no lock of its own (one connection, one user — the pool
    /// is what makes connections shareable), so this is a plain read; a caller
    /// that drives a single connection from several threads needs its own
    /// synchronization, exactly as it does for `exec`/`query`.
    pub fn cacheStats(self: *MySQLDriver) ?cache.PreparedCache(16, *c.MYSQL_STMT).Stats {
        if (self.cache) |*cached| return cached.stats();
        return null;
    }

    /// Prepare `sql` and read its parameter list back, then close the statement
    /// without executing it (`mysql_stmt_prepare` is the whole of it — the row
    /// count of a checked `INSERT` is where it was before).
    ///
    /// Because MySQL's driver always runs parameterized SQL through the
    /// prepared-statement protocol, this is the same channel `exec` uses, with
    /// one exception worth knowing about: the protocol rejects some perfectly
    /// valid statements (`BEGIN`, `LOCK TABLES`, ... — errno 1295), and those
    /// are reported as `CheckReport.Kind.unsupported` rather than as a
    /// statement defect. `exec` runs them through `mysql_real_query` instead,
    /// so "unsupported" means "this channel cannot judge it", not "invalid".
    ///
    /// Not logged, unlike the exec path: a statement that fails to prepare is
    /// the expected outcome of a check.
    pub fn prepareCheck(self: *MySQLDriver, allocator: std.mem.Allocator, sql: []const u8, args: []const Value, out: *driver.CheckReport) driver.Error!void {
        try self.ensureAlive();

        const stmt = c.mysql_stmt_init(self.conn) orelse {
            if (self.classifyFailure(c.mysql_errno(self.conn))) |err| return err;
            return error.DriverFailed;
        };
        // Closing the statement frees the buffer `mysql_stmt_error` points
        // into, so the text is copied before this runs.
        defer _ = c.mysql_stmt_close(stmt);

        const sql_z = try self.allocator.dupeSentinel(u8, sql, 0);
        defer self.allocator.free(sql_z);

        if (c.mysql_stmt_prepare(stmt, sql_z.ptr, @intCast(sql_z.len)) != 0) {
            const errno = stmtErrno(self.conn, stmt);
            // A dead socket is not a statement verdict. markDead keeps the
            // pool from handing this connection to the next borrower.
            const err = errnoToError(errno);
            self.markDead(err);
            if (err == error.ConnectionFailed) return error.ConnectionFailed;
            out.* = .{
                .kind = if (errno == 1295) .unsupported else .prepare_failed,
                .native_code = @intCast(errno),
                .message = try allocator.dupe(u8, std.mem.span(c.mysql_stmt_error(stmt))),
            };
            return;
        }

        const n_params: usize = @intCast(c.mysql_stmt_param_count(stmt));
        out.* = if (n_params == args.len)
            .{ .kind = .ok, .param_count = n_params }
        else
            .{ .kind = .param_mismatch, .param_count = n_params };
    }

    fn logMySQLError(drv: *MySQLDriver, conn: *c.MYSQL, context: []const u8) void {
        // 连接已死时禁止触碰 C 句柄（mysql_error 在已释放句柄上会段错误）。
        if (drv.dead) return;
        const msg = c.mysql_error(conn);
        const errno = c.mysql_errno(conn);
        // `warn`, not `err`: a failed statement is the caller's to handle (a
        // constraint violation, a deadlock, an expected 4xx), and the caller already
        // receives the error. Error level would mean double-reporting into whatever
        // alerts on it — and, concretely, a test could not exercise a failure path at
        // all, because Zig's test runner treats a logged error as a test failure.
        // `connect` failures have been `warn` for the same reason.
        zent_log.warn("mysql error ({s}) [errno={d}]: {s}", .{ context, errno, std.mem.span(msg) });
    }

    const SavedTimeouts = struct {
        read: c_uint,
        write: c_uint,
    };

    fn applySocketTimeout(self: *MySQLDriver, ctx: ?*const driver.ExecutionContext, saved: *SavedTimeouts) driver.Error!void {
        try self.ensureAlive();
        saved.* = .{
            .read = self.default_read_timeout,
            .write = self.default_write_timeout,
        };
        if (ctx) |cx| {
            if (cx.remainingMs()) |ms| {
                if (ms == 0) return error.QueryTimeout;
                const sec: c_uint = @intCast(@min((@as(u64, ms) + 999) / 1000, std.math.maxInt(c_uint)));
                _ = c.mysql_options(self.conn, c.MYSQL_OPT_READ_TIMEOUT, &sec);
                _ = c.mysql_options(self.conn, c.MYSQL_OPT_WRITE_TIMEOUT, &sec);
            }
        }
        return {};
    }

    fn restoreSocketTimeout(self: *MySQLDriver, saved: SavedTimeouts) void {
        if (self.dead) return;
        _ = c.mysql_options(self.conn, c.MYSQL_OPT_READ_TIMEOUT, &saved.read);
        _ = c.mysql_options(self.conn, c.MYSQL_OPT_WRITE_TIMEOUT, &saved.write);
    }

    /// Server-side statement timeout. Socket read timeouts do not interrupt a
    /// query the server is already executing, so SELECTs with a deadline also
    /// set max_execution_time (MySQL 8) or max_statement_time (MariaDB; the
    /// variable name is unknown to MySQL and vice versa, hence the fallback).
    /// max_execution_time takes milliseconds; max_statement_time takes seconds.
    ///
    /// Only sends `SET SESSION` when the desired value differs from the
    /// connection's current one: a statement with no deadline costs zero extra
    /// round trips (the old code reset unconditionally after every statement),
    /// and a statement with a deadline skips the trailing reset because the
    /// next statement restores DEFAULT for itself. Leaving a non-default value
    /// on a pooled connection is harmless for the same reason.
    fn applyServerTimeout(self: *MySQLDriver, ctx: ?*const driver.ExecutionContext) driver.Error!void {
        const desired: ?u32 = if (ctx) |cx| cx.remainingMs() else null;
        if (desired) |ms| {
            // An already-expired deadline must fail before touching the wire;
            // sending `max_execution_time = 0` on MySQL 8 disables the timeout!
            if (ms == 0) return error.QueryTimeout;
        }
        if (self.current_server_timeout_ms == desired) return;
        try self.ensureAlive();

        if (desired == null) {
            const reset_mysql_sql = "SET SESSION max_execution_time = DEFAULT";
            if (c.mysql_real_query(self.conn, reset_mysql_sql.ptr, @intCast(reset_mysql_sql.len)) == 0) {
                if (c.mysql_store_result(self.conn)) |res| c.mysql_free_result(res);
                self.current_server_timeout_ms = null;
                return;
            }
            const errno1 = c.mysql_errno(self.conn);
            if (self.classifyFailure(errno1)) |err| {
                if (err == error.ConnectionFailed) return error.ConnectionFailed;
            }
            // MariaDB doesn't know max_execution_time.
            const reset_mariadb_sql = "SET SESSION max_statement_time = DEFAULT";
            if (c.mysql_real_query(self.conn, reset_mariadb_sql.ptr, @intCast(reset_mariadb_sql.len)) == 0) {
                if (c.mysql_store_result(self.conn)) |res| c.mysql_free_result(res);
                self.current_server_timeout_ms = null;
                return;
            }
            const errno2 = c.mysql_errno(self.conn);
            if (self.classifyFailure(errno2)) |err| {
                return err;
            }
            zent_log.warn("mysql: could not reset server-side statement timeout (errno {d}, {d})", .{ errno1, errno2 });
            return error.ExecFailed;
        }

        const ms = desired.?;
        // Stack buffer: `SET SESSION max_execution_time = <u32>` fits well
        // under 64 bytes. Mirrors PostgreSQL's `applyStatementTimeout`.
        var sql_buf: [64]u8 = undefined;
        const sql_z: [:0]const u8 = blk: {
            const written = std.fmt.bufPrint(&sql_buf, "SET SESSION max_execution_time = {d}", .{ms}) catch
                return error.DriverFailed;
            sql_buf[written.len] = 0;
            break :blk sql_buf[0..written.len :0];
        };
        if (c.mysql_real_query(self.conn, sql_z.ptr, @intCast(sql_z.len)) == 0) {
            // Drain any unexpected result set the way the no-arg `exec` path does.
            if (c.mysql_store_result(self.conn)) |res| c.mysql_free_result(res);
            self.current_server_timeout_ms = desired;
            return;
        }
        const errno1 = c.mysql_errno(self.conn);
        // Stop immediately on a lost socket: touching a dead libmysqlclient
        // handle a second time risks a segfault and hides ConnectionFailed.
        if (self.classifyFailure(errno1)) |err| {
            if (err == error.ConnectionFailed) return error.ConnectionFailed;
        }
        // MySQL 8 accepts max_execution_time; MariaDB doesn't, so fall
        // back to max_statement_time (seconds). If that also fails the
        // query will run without a server-side timeout — log it rather
        // than hanging silently.
        const sec: u32 = @intCast((@as(u64, ms) + 999) / 1000);
        const sql2_z: [:0]const u8 = blk: {
            const written = std.fmt.bufPrint(&sql_buf, "SET SESSION max_statement_time = {d}", .{sec}) catch
                return error.DriverFailed;
            sql_buf[written.len] = 0;
            break :blk sql_buf[0..written.len :0];
        };
        if (c.mysql_real_query(self.conn, sql2_z.ptr, @intCast(sql2_z.len)) == 0) {
            if (c.mysql_store_result(self.conn)) |res| c.mysql_free_result(res);
            self.current_server_timeout_ms = desired;
            return;
        }
        const errno2 = c.mysql_errno(self.conn);
        if (self.classifyFailure(errno2)) |err| {
            if (err == error.ConnectionFailed) return error.ConnectionFailed;
        }
        zent_log.warn("mysql: could not set server-side statement timeout (errno {d}, {d})", .{ errno1, errno2 });
    }

    /// Cap for the stack-backed bind path. Typical ORM statements stay well
    /// under this; larger batches fall through to the heap.
    const bind_stack_cap = 16;

    /// Scratch for `mysql_stmt_bind_param`: typed value cells libmysql reads
    /// until `mysql_stmt_execute` returns. String/bytes point at the caller's
    /// `Value` slices (libmysql copies them on execute — no dupe).
    const StmtParams = struct {
        binds: []c.MYSQL_BIND,
        is_nulls: []c.my_bool,
        ints: []i64,
        floats: []f64,
        bools: []i8,
        heap_binds: ?[]c.MYSQL_BIND = null,
        heap_nulls: ?[]c.my_bool = null,
        heap_ints: ?[]i64 = null,
        heap_floats: ?[]f64 = null,
        heap_bools: ?[]i8 = null,

        fn deinit(self: *StmtParams, allocator: std.mem.Allocator) void {
            if (self.heap_binds) |p| allocator.free(p);
            if (self.heap_nulls) |p| allocator.free(p);
            if (self.heap_ints) |p| allocator.free(p);
            if (self.heap_floats) |p| allocator.free(p);
            if (self.heap_bools) |p| allocator.free(p);
            self.* = undefined;
        }

        fn init(
            allocator: std.mem.Allocator,
            n: usize,
            binds_s: *[bind_stack_cap]c.MYSQL_BIND,
            nulls_s: *[bind_stack_cap]c.my_bool,
            ints_s: *[bind_stack_cap]i64,
            floats_s: *[bind_stack_cap]f64,
            bools_s: *[bind_stack_cap]i8,
        ) !StmtParams {
            if (n <= bind_stack_cap) {
                return .{
                    .binds = binds_s[0..n],
                    .is_nulls = nulls_s[0..n],
                    .ints = ints_s[0..n],
                    .floats = floats_s[0..n],
                    .bools = bools_s[0..n],
                };
            }
            var self: StmtParams = .{
                .binds = undefined,
                .is_nulls = undefined,
                .ints = undefined,
                .floats = undefined,
                .bools = undefined,
            };
            errdefer self.deinit(allocator);
            self.heap_binds = try allocator.alloc(c.MYSQL_BIND, n);
            self.binds = self.heap_binds.?;
            self.heap_nulls = try allocator.alloc(c.my_bool, n);
            self.is_nulls = self.heap_nulls.?;
            self.heap_ints = try allocator.alloc(i64, n);
            self.ints = self.heap_ints.?;
            self.heap_floats = try allocator.alloc(f64, n);
            self.floats = self.heap_floats.?;
            self.heap_bools = try allocator.alloc(i8, n);
            self.bools = self.heap_bools.?;
            return self;
        }

        /// Fill `binds` from `args`. Keep `self` alive until
        /// `mysql_stmt_execute` returns; libmysql copies values then.
        fn bind(self: *StmtParams, args: []const Value) void {
            @memset(self.binds, std.mem.zeroes(c.MYSQL_BIND));
            @memset(self.is_nulls, 0);
            for (args, 0..) |arg, i| {
                self.binds[i].is_null = &self.is_nulls[i];
                switch (arg) {
                    .null => {
                        self.binds[i].buffer_type = c.MYSQL_TYPE_NULL;
                        self.is_nulls[i] = 1;
                    },
                    .bool => |v| {
                        self.binds[i].buffer_type = c.MYSQL_TYPE_TINY;
                        self.bools[i] = if (v) 1 else 0;
                        self.binds[i].buffer = &self.bools[i];
                    },
                    .int => |v| {
                        self.binds[i].buffer_type = c.MYSQL_TYPE_LONGLONG;
                        self.ints[i] = v;
                        self.binds[i].buffer = &self.ints[i];
                    },
                    .float => |v| {
                        self.binds[i].buffer_type = c.MYSQL_TYPE_DOUBLE;
                        self.floats[i] = v;
                        self.binds[i].buffer = &self.floats[i];
                    },
                    .string => |v| {
                        const empty: [:0]const u8 = "";
                        const ptr = if (v.len == 0) empty.ptr else v.ptr;
                        self.binds[i].buffer_type = c.MYSQL_TYPE_STRING;
                        self.binds[i].buffer = @constCast(ptr);
                        self.binds[i].buffer_length = @intCast(v.len);
                    },
                    .bytes => |v| {
                        const empty: [:0]const u8 = "";
                        const ptr = if (v.len == 0) empty.ptr else v.ptr;
                        self.binds[i].buffer_type = c.MYSQL_TYPE_BLOB;
                        self.binds[i].buffer = @constCast(ptr);
                        self.binds[i].buffer_length = @intCast(v.len);
                    },
                }
            }
        }
    };

    pub fn exec(self: *MySQLDriver, sql: []const u8, args: []const Value) !driver.Result {
        try self.ensureAlive();
        self.session_dirty = true;
        // DDL invalidates cached prepared statements on BOTH the simple
        // (`args.len == 0`) and parameterized paths. Previously this ran only
        // after the `args.len == 0` early return, so no-arg DDL (`ALTER TABLE`,
        // `DROP TABLE`, etc.) never evicted stale cached statements.
        if (self.cache) |*cached| {
            if (cache.isDDL(sql)) {
                cached.evictAll({}, closeStmt);
            }
        }
        if (args.len == 0) {
            // Simple query without parameters
            const sql_z = try self.allocator.dupeSentinel(u8, sql, 0);
            defer self.allocator.free(sql_z);

            if (c.mysql_real_query(self.conn, sql_z.ptr, @intCast(sql_z.len)) != 0) {
                const errno = c.mysql_errno(self.conn);
                // 1193 = "Unknown system variable": this is the expected
                // probe failure when applyServerTimeout tries
                // max_execution_time against MariaDB — not a real error.
                if (errno != 1193) logMySQLError(self, self.conn, "exec");
                if (self.classifyFailure(errno)) |err| return err;
                return error.MySQLExecFailed;
            }

            // A statement that returns rows (a no-arg `SELECT` issued through
            // exec) leaves its result set pending; libmysql then rejects the
            // next command with errno 2014 "Commands out of sync". Consume and
            // free it. Statements with no result set (INSERT/UPDATE/DDL) yield
            // NULL here with errno 0 — the common exec path.
            if (c.mysql_store_result(self.conn)) |res| {
                c.mysql_free_result(res);
            } else if (c.mysql_errno(self.conn) != 0) {
                if (self.classifyFailure(c.mysql_errno(self.conn))) |err| return err;
                return error.MySQLExecFailed;
            }

            const raw = c.mysql_affected_rows(self.conn);
            // `mysql_insert_id()` documents 0 as "no AUTO_INCREMENT value was
            // set (and no rows were written)" — the C API's "no id", not a key
            // of 0. Reporting `null` here is what makes a plain insert into a
            // table without AUTO_INCREMENT surface as `MissingLastInsertId`
            // instead of silently writing pk = 0. `ON DUPLICATE KEY UPDATE`
            // keeps an id on both branches — the insert reports the new row's,
            // the update branch the updated row's — so `null` never means "the
            // row was already there".
            const raw_id = c.mysql_insert_id(self.conn);
            return driver.Result{
                .rows_affected = if (raw == no_affected_rows) 0 else @intCast(raw),
                .rows_affected_known = raw != no_affected_rows,
                .last_insert_id = insertIdFromRaw(raw_id),
            };
        }

        // Use prepared statement for parameterized query
        var owns_stmt = true;
        const stmt = if (self.cache) |*cached| blk: {
            const p = try cached.getOrPrepare(sql, self, prepareMySQLStmt, {}, closeStmt);
            owns_stmt = !p.cached;
            break :blk p.stmt;
        } else try prepareMySQLStmt(self, sql);
        var stmt_evicted = false;
        defer {
            // Always close an owned local C MYSQL_STMT struct, even after a
            // lost connection (`self.dead == true`), so the client-side handle
            // is never leaked.
            if (owns_stmt) _ = c.mysql_stmt_close(stmt);
        }
        errdefer {
            if (!owns_stmt and !stmt_evicted and !self.dead) {
                _ = c.mysql_stmt_free_result(stmt);
                _ = c.mysql_stmt_reset(stmt);
            }
        }

        // Reset before rebinding (needed when stmt came from cache).
        _ = c.mysql_stmt_reset(stmt);

        // Bind parameters
        const n_params = c.mysql_stmt_param_count(stmt);
        if (n_params != args.len) {
            // `warn`, not `err`: the caller gets the error back and has to
            // handle it, and a test that pins this path could not run at all if
            // the log level made the test runner fail (same reason the SQLite
            // driver logs its statement failures at warn).
            zent_log.warn("mysql: expected {d} params, got {d}", .{ n_params, args.len });
            return error.MySQLParamCountMismatch;
        }

        var binds_s: [bind_stack_cap]c.MYSQL_BIND = undefined;
        var nulls_s: [bind_stack_cap]c.my_bool = undefined;
        var ints_s: [bind_stack_cap]i64 = undefined;
        var floats_s: [bind_stack_cap]f64 = undefined;
        var bools_s: [bind_stack_cap]i8 = undefined;
        var params = try StmtParams.init(self.allocator, args.len, &binds_s, &nulls_s, &ints_s, &floats_s, &bools_s);
        defer params.deinit(self.allocator);
        params.bind(args);

        if (c.mysql_stmt_bind_param(stmt, params.binds.ptr) != 0) {
            logMySQLError(self, self.conn, "stmt_bind_param");
            return error.MySQLStmtFailed;
        }

        if (c.mysql_stmt_execute(stmt) != 0) {
            const errno = stmtErrno(self.conn, stmt);
            if (!owns_stmt and isStaleStmtErrno(errno)) {
                evictCachedStmt(&self.cache.?, stmt);
                stmt_evicted = true;
            }
            if (self.classifyFailure(errno)) |err| return err;
            logMySQLError(self, self.conn, "stmt_execute");
            return error.MySQLStmtFailed;
        }

        // `mysql_stmt_affected_rows` answers `(my_ulonglong)-1` — not 0 — while
        // it has no count: on error, and for a statement whose result set has
        // not been consumed (measured with a zero error code, so it is live).
        // `@intCast`ing that to `usize` used to store 18446744073709551615.
        // A result-set statement — a SELECT routed through exec — therefore
        // stores its set first, the same drain the simple path's
        // `mysql_store_result` above and the query path's
        // `mysql_stmt_store_result` both do, so the count reads back as the
        // row count and `rows_affected_known` agrees across exec shapes (this
        // closes the v0.63.0 divergence). The common DML path has no result
        // set: no store, no materialization, zero change.
        const raw = blk: {
            const meta = c.mysql_stmt_result_metadata(stmt) orelse
                break :blk c.mysql_stmt_affected_rows(stmt);
            defer c.mysql_free_result(meta);
            if (c.mysql_stmt_store_result(stmt) != 0) {
                if (self.classifyFailure(stmtErrno(self.conn, stmt))) |err| return err;
                logMySQLError(self, self.conn, "stmt_store_result");
                return error.MySQLStmtFailed;
            }
            const count = c.mysql_stmt_affected_rows(stmt);
            _ = c.mysql_stmt_free_result(stmt);
            break :blk count;
        };
        // Same "0 is no id" rule as the simple path above: the C API documents
        // `mysql_stmt_insert_id()` as answering 0 when the statement produced
        // no AUTO_INCREMENT value. `ON DUPLICATE KEY UPDATE` reports the
        // updated row's own id on its update branch (the emitted
        // `id=LAST_INSERT_ID(id)` is what makes that so), so `null` here is
        // exactly "the driver has no id".
        const raw_id = c.mysql_stmt_insert_id(stmt);
        return driver.Result{
            .rows_affected = if (raw == no_affected_rows) 0 else @intCast(raw),
            .rows_affected_known = raw != no_affected_rows,
            .last_insert_id = insertIdFromRaw(raw_id),
        };
    }

    pub fn query(self: *MySQLDriver, query_sql: []const u8, args: []const Value) !driver.Rows {
        try self.ensureAlive();
        self.session_dirty = true;
        var cache_slot: ?usize = null;
        const stmt = if (self.cache) |*cached| blk: {
            const t = try cached.takeOrPrepare(query_sql, self, prepareMySQLStmt, {}, closeStmt);
            cache_slot = t.slot;
            break :blk t.stmt;
        } else try prepareMySQLStmt(self, query_sql);
        // Failure before the Rows iterator takes ownership: a statement held
        // on a taken slot goes back to the cache (reset first, the way
        // `MySQLRows.deinit` returns it) instead of being closed beneath an
        // entry that still points at it and keeps the slot reserved — that
        // burned one slot per distinct SQL that hit and failed, until the
        // connection's prepare cache never hit again. A caller-owned handle
        // (oversized SQL or no evictable slot) is closed. When the connection
        // died or the server reported a stale prepared handle (1615/1243),
        // skip network reset and evict/close the local handle directly so it
        // neither leaks nor poisons the cache.
        var evict_on_err = false;
        errdefer {
            if (self.dead or evict_on_err) {
                if (self.cache) |*cached| {
                    evictTakenStmt(cached, cache_slot, stmt);
                } else {
                    _ = c.mysql_stmt_close(stmt);
                }
            } else {
                if (self.cache) |*cached| {
                    _ = c.mysql_stmt_free_result(stmt);
                    _ = c.mysql_stmt_reset(stmt);
                    cached.releaseTaken(cache_slot, stmt, {}, closeStmt);
                } else {
                    _ = c.mysql_stmt_close(stmt);
                }
            }
        }

        // Reset before rebinding (needed when stmt came from cache).
        _ = c.mysql_stmt_free_result(stmt);
        _ = c.mysql_stmt_reset(stmt);

        // Bind parameters
        const n_params = c.mysql_stmt_param_count(stmt);
        if (n_params != args.len) {
            // `warn`, not `err`: the caller gets the error back and has to
            // handle it, and a test that pins this path could not run at all if
            // the log level made the test runner fail (same reason the SQLite
            // driver logs its statement failures at warn).
            zent_log.warn("mysql: expected {d} params, got {d}", .{ n_params, args.len });
            return error.MySQLParamCountMismatch;
        }

        var binds_s: [bind_stack_cap]c.MYSQL_BIND = undefined;
        var nulls_s: [bind_stack_cap]c.my_bool = undefined;
        var ints_s: [bind_stack_cap]i64 = undefined;
        var floats_s: [bind_stack_cap]f64 = undefined;
        var bools_s: [bind_stack_cap]i8 = undefined;
        var params = try StmtParams.init(self.allocator, args.len, &binds_s, &nulls_s, &ints_s, &floats_s, &bools_s);
        defer params.deinit(self.allocator);
        params.bind(args);

        if (c.mysql_stmt_bind_param(stmt, params.binds.ptr) != 0) {
            logMySQLError(self, self.conn, "stmt_bind_param");
            return error.MySQLStmtFailed;
        }

        // Ask the client to compute the actual max length of each column so
        // we can size row buffers accurately and avoid silent truncation.
        var update_max_length: c.my_bool = 1;
        if (c.mysql_stmt_attr_set(stmt, c.STMT_ATTR_UPDATE_MAX_LENGTH, &update_max_length) != 0) {
            logMySQLError(self, self.conn, "stmt_attr_set");
            return error.MySQLStmtFailed;
        }

        if (c.mysql_stmt_execute(stmt) != 0) {
            const errno = stmtErrno(self.conn, stmt);
            if (isStaleStmtErrno(errno)) {
                evict_on_err = true;
            }
            if (self.classifyFailure(errno)) |err| return err;
            logMySQLError(self, self.conn, "stmt_execute");
            return error.MySQLStmtFailed;
        }

        // Get result metadata
        const metadata = c.mysql_stmt_result_metadata(stmt);
        if (metadata == null) {
            // Not a result set (e.g. INSERT/UPDATE)
            return error.MySQLNotAQuery;
        }
        errdefer c.mysql_free_result(metadata);

        const num_fields = c.mysql_num_fields(metadata);
        const fields = c.mysql_fetch_fields(metadata);

        // Store result on client side
        if (c.mysql_stmt_store_result(stmt) != 0) {
            // Statement timeouts (the intended outcome of withTimeout) and a
            // lost connection are both distinct; the latter also marks the
            // handle dead so the pool discards it.
            if (self.classifyFailure(stmtErrno(self.conn, stmt))) |err| return err;
            logMySQLError(self, self.conn, "stmt_store_result");
            return error.MySQLStmtFailed;
        }

        const rows_ptr = try self.allocator.create(MySQLRows);
        errdefer self.allocator.destroy(rows_ptr);
        rows_ptr.* = MySQLRows{
            .stmt = stmt,
            .metadata = metadata,
            .fields = fields,
            .num_fields = @intCast(num_fields),
            .allocator = self.allocator,
            .done = false,
            .last_error = null,
            .cache = if (cache_slot != null) &self.cache.? else null,
            .cache_slot = cache_slot,
            .driver_ref = self,
        };

        return driver.Rows{
            .ptr = rows_ptr,
            .vtable = &MySQLRows.vtable,
        };
    }

    pub fn ping(self: *MySQLDriver) !void {
        try self.ensureAlive();
        if (c.mysql_ping(self.conn) != 0) {
            logMySQLError(self, self.conn, "ping");
            self.markDead(error.ConnectionFailed);
            return error.MySQLPingFailed;
        }
    }

    /// Returns true if the connection currently has an active transaction,
    /// checking both the client-side `in_tx` flag and the server protocol
    /// `SERVER_STATUS_IN_TRANS` bit (so raw `BEGIN` / `START TRANSACTION`
    /// is also caught on pool release).
    pub fn inTransaction(self: *MySQLDriver) bool {
        if (self.in_tx) return true;
        if (self.dead) return false;
        return (self.conn.server_status & c.SERVER_STATUS_IN_TRANS) != 0;
    }

    pub fn beginTx(self: *MySQLDriver) !driver.Tx {
        try self.ensureAlive();
        self.session_dirty = true;

        const tx_ptr = try self.allocator.create(MySQLTx);
        errdefer self.allocator.destroy(tx_ptr);
        tx_ptr.* = MySQLTx{
            .driver = self,
            .state = .active,
        };

        // MySQL autocommit is on by default, so BEGIN disables it within the tx
        _ = try self.exec("BEGIN", &.{});
        self.in_tx = true;

        return driver.Tx{
            .inner = self.asDriver(),
            .commitFn = MySQLTx.commit,
            .rollbackFn = MySQLTx.rollback,
            .deinitFn = MySQLTx.deinit,
            .savepointFn = struct {
                fn f(ptr: *anyopaque, name: []const u8) driver.Error!void {
                    const tx: *MySQLTx = @ptrCast(@alignCast(ptr));
                    if (tx.state != .active) return error.TxFailed;
                    return execSavepointStmt(tx.driver, "SAVEPOINT", name) catch |err| return toDriverError(err);
                }
            }.f,
            .savepointRollbackFn = struct {
                fn f(ptr: *anyopaque, name: []const u8) driver.Error!void {
                    const tx: *MySQLTx = @ptrCast(@alignCast(ptr));
                    if (tx.state != .active) return error.TxFailed;
                    return execSavepointStmt(tx.driver, "ROLLBACK TO SAVEPOINT", name) catch |err| return toDriverError(err);
                }
            }.f,
            .savepointReleaseFn = struct {
                fn f(ptr: *anyopaque, name: []const u8) driver.Error!void {
                    const tx: *MySQLTx = @ptrCast(@alignCast(ptr));
                    if (tx.state != .active) return error.TxFailed;
                    return execSavepointStmt(tx.driver, "RELEASE SAVEPOINT", name) catch |err| return toDriverError(err);
                }
            }.f,
            .ptr = tx_ptr,
        };
    }

    /// Open a nested savepoint on an already-active transaction.
    pub fn beginSavepoint(self: *MySQLDriver, name: []const u8) !driver.Tx {
        try sql_ident.validateIdent(name);
        // Allocate handle + name before emitting SAVEPOINT so an OOM cannot
        // leave an orphan savepoint open on the connection (matching beginTx).
        const sp = try self.allocator.create(MySQLSavepoint);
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
                    const s: *MySQLSavepoint = @ptrCast(@alignCast(ptr));
                    return s.commit() catch |err| return toDriverError(err);
                }
            }.f,
            .rollbackFn = struct {
                fn f(ptr: *anyopaque) driver.Error!void {
                    const s: *MySQLSavepoint = @ptrCast(@alignCast(ptr));
                    return s.rollback() catch |err| return toDriverError(err);
                }
            }.f,
            .deinitFn = struct {
                fn f(ptr: *anyopaque) void {
                    const s: *MySQLSavepoint = @ptrCast(@alignCast(ptr));
                    s.deinit();
                }
            }.f,
            .ptr = sp,
        };
    }

    pub fn asDriver(self: *MySQLDriver) driver.Driver {
        return driver.Driver{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable = driver.Driver.VTable{
        .exec = struct {
            fn f(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext, q: []const u8, a: []const Value) driver.Error!driver.Result {
                const self_ptr: *MySQLDriver = @ptrCast(@alignCast(ptr));
                var saved: SavedTimeouts = undefined;
                try self_ptr.applySocketTimeout(ctx, &saved);
                defer self_ptr.restoreSocketTimeout(saved);
                try self_ptr.applyServerTimeout(ctx);
                return self_ptr.exec(q, a) catch |err| return toDriverError(err);
            }
        }.f,
        .query = struct {
            fn f(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext, q: []const u8, a: []const Value) driver.Error!driver.Rows {
                const self_ptr: *MySQLDriver = @ptrCast(@alignCast(ptr));
                var saved: SavedTimeouts = undefined;
                try self_ptr.applySocketTimeout(ctx, &saved);
                defer self_ptr.restoreSocketTimeout(saved);
                // applyServerTimeout only sends SET when the connection's
                // current value differs, so no trailing reset is needed.
                try self_ptr.applyServerTimeout(ctx);
                return self_ptr.query(q, a) catch |err| return toDriverError(err);
            }
        }.f,
        .prepareCheck = struct {
            fn f(ptr: *anyopaque, allocator: std.mem.Allocator, q: []const u8, a: []const Value, out: *driver.CheckReport) driver.Error!void {
                const self_ptr: *MySQLDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.prepareCheck(allocator, q, a, out);
            }
        }.f,
        .beginTx = struct {
            fn f(ptr: *anyopaque) driver.Error!driver.Tx {
                const self_ptr: *MySQLDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.beginTx() catch |err| return toDriverError(err);
            }
        }.f,
        .close = struct {
            fn f(ptr: *anyopaque) void {
                const self_ptr: *MySQLDriver = @ptrCast(@alignCast(ptr));
                self_ptr.close();
            }
        }.f,
        .dialect = struct {
            fn f(_: *anyopaque) Dialect {
                return Dialect.mysql;
            }
        }.f,
        .ping = struct {
            fn f(ptr: *anyopaque) driver.Error!void {
                const self_ptr: *MySQLDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.ping() catch |err| return toDriverError(err);
            }
        }.f,
        .inTransaction = struct {
            fn f(ptr: *anyopaque) bool {
                const self_ptr: *MySQLDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.inTransaction();
            }
        }.f,
        .beginSavepoint = struct {
            fn f(ptr: *anyopaque, name: []const u8) driver.Error!driver.Tx {
                const self_ptr: *MySQLDriver = @ptrCast(@alignCast(ptr));
                return self_ptr.beginSavepoint(name) catch |err| return toDriverError(err);
            }
        }.f,
    };
};

fn execSavepointStmt(d: *MySQLDriver, stmt: []const u8, name: []const u8) !void {
    try sql_ident.validateIdent(name);
    const sql = try d.allocator.print("{s} `{s}`", .{ stmt, name });
    defer d.allocator.free(sql);
    _ = try d.exec(sql, &.{});
}

const MySQLSavepoint = struct {
    driver: *MySQLDriver,
    name: []u8,
    active: bool,

    fn commit(self: *MySQLSavepoint) !void {
        if (!self.active) return error.TxFailed;
        try execSavepointStmt(self.driver, "RELEASE SAVEPOINT", self.name);
        self.active = false;
    }

    fn rollback(self: *MySQLSavepoint) !void {
        if (!self.active) return;
        try execSavepointStmt(self.driver, "ROLLBACK TO SAVEPOINT", self.name);
        try execSavepointStmt(self.driver, "RELEASE SAVEPOINT", self.name);
        self.active = false;
    }

    fn deinit(self: *MySQLSavepoint) void {
        self.rollback() catch |err| {
            zent_log.warn("mysql savepoint deinit: rollback failed ({s})", .{@errorName(err)});
        };
        self.driver.allocator.free(self.name);
        self.driver.allocator.destroy(self);
    }
};

const MySQLTx = struct {
    driver: *MySQLDriver,
    state: enum { active, committed, rolled_back },

    fn commit(ptr: *anyopaque) driver.Error!void {
        const self: *MySQLTx = @ptrCast(@alignCast(ptr));
        if (self.state != .active) return error.TxFailed;
        self.driver.applyServerTimeout(null) catch {};
        _ = self.driver.exec("COMMIT", &.{}) catch |err| return toDriverError(err);
        self.state = .committed;
        self.driver.in_tx = false;
    }

    fn rollback(ptr: *anyopaque) driver.Error!void {
        const self: *MySQLTx = @ptrCast(@alignCast(ptr));
        if (self.state != .active) return;
        self.driver.applyServerTimeout(null) catch {};
        _ = self.driver.exec("ROLLBACK", &.{}) catch |err| return toDriverError(err);
        self.state = .rolled_back;
        self.driver.in_tx = false;
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *MySQLTx = @ptrCast(@alignCast(ptr));
        if (self.state == .active) {
            // Same stance as SQLite/PostgreSQL: a leaked transaction must be
            // loud even when the undo itself succeeds.
            zent_log.warn("mysql tx deinit without commit/rollback; rolling back", .{});
            self.driver.applyServerTimeout(null) catch {};
            // Clear the flag only after the ROLLBACK actually succeeded. The
            // pool reads `inTransaction()` to decide whether a returned
            // connection still holds a transaction, so clearing it up front
            // would let a connection whose rollback failed (for any reason
            // other than a lost connection) go back into `available` while a
            // server-side transaction is still open — the next borrower would
            // then run inside it. ConnPool.release reasons the same way and
            // drops a connection it could not clean.
            if (self.driver.exec("ROLLBACK", &.{})) |_| {
                self.driver.in_tx = false;
            } else |err| {
                zent_log.warn("mysql tx deinit: rollback failed ({s})", .{@errorName(err)});
            }
        }
        self.driver.allocator.destroy(self);
    }
};

pub const MySQLRows = struct {
    stmt: *c.MYSQL_STMT,
    metadata: *c.MYSQL_RES,
    fields: [*c]c.MYSQL_FIELD,
    num_fields: usize,
    allocator: std.mem.Allocator,
    done: bool,
    last_error: ?anyerror = null,
    cache: ?*cache.PreparedCache(16, *c.MYSQL_STMT) = null,
    cache_slot: ?usize = null,
    driver_ref: ?*MySQLDriver = null,

    // Per-row buffer. Every column is bound as MYSQL_TYPE_STRING and read
    // through `string_buffers`; typed int/float scratch lists were allocated
    // and never touched — dropped.
    row_bind: ?[]c.MYSQL_BIND = null,
    string_buffers: ?std.ArrayListUnmanaged([]u8) = null,
    null_indicators: ?std.ArrayListUnmanaged(c.my_bool) = null,
    error_indicators: ?std.ArrayListUnmanaged(c.my_bool) = null,
    lengths: ?std.ArrayListUnmanaged(c_ulong) = null,

    const vtable = driver.Rows.VTable{
        .next = next,
        .deinit = deinit,
        .nextError = nextErrorVTable,
    };

    fn ensureBuffers(self: *MySQLRows) !void {
        if (self.row_bind != null) return;

        const n = self.num_fields;
        var binds = try self.allocator.alloc(c.MYSQL_BIND, n);
        errdefer self.allocator.free(binds);

        var str_bufs = std.ArrayListUnmanaged([]u8).empty;
        var nulls = std.ArrayListUnmanaged(c.my_bool).empty;
        var errors = std.ArrayListUnmanaged(c.my_bool).empty;
        var lens = std.ArrayListUnmanaged(c_ulong).empty;

        resize_all: {
            try str_bufs.resize(self.allocator, n);
            errdefer str_bufs.deinit(self.allocator);
            try nulls.resize(self.allocator, n);
            errdefer nulls.deinit(self.allocator);
            try errors.resize(self.allocator, n);
            errdefer errors.deinit(self.allocator);
            try lens.resize(self.allocator, n);
            errdefer lens.deinit(self.allocator);
            break :resize_all;
        }

        @memset(binds, std.mem.zeroes(c.MYSQL_BIND));

        {
            var i: usize = 0;
            errdefer {
                for (str_bufs.items[0..i]) |s| self.allocator.free(s);
                str_bufs.deinit(self.allocator);
                nulls.deinit(self.allocator);
                errors.deinit(self.allocator);
                lens.deinit(self.allocator);
            }
            while (i < n) : (i += 1) {
                const field = &self.fields[i];

                // Size buffers from field metadata when available; fallback to a
                // conservative default. Long TEXT/BLOB values previously truncated
                // silently because this was hard-coded to 256 bytes.
                const buf_len: usize = if (field.max_length > 0) field.max_length else 256;
                const buf = try self.allocator.alloc(u8, buf_len);
                str_bufs.items[i] = buf;

                binds[i].buffer_type = c.MYSQL_TYPE_STRING;
                binds[i].buffer = buf.ptr;
                binds[i].buffer_length = @intCast(buf_len);
                binds[i].is_null = &nulls.items[i];
                binds[i].length = &lens.items[i];
                binds[i].@"error" = &errors.items[i];
            }
        }

        if (c.mysql_stmt_bind_result(self.stmt, binds.ptr) != 0) {
            // Let the outer errdefer free `binds`; clean up the rest here.
            for (str_bufs.items) |s| self.allocator.free(s);
            str_bufs.deinit(self.allocator);
            nulls.deinit(self.allocator);
            errors.deinit(self.allocator);
            lens.deinit(self.allocator);
            return error.MySQLBindResultFailed;
        }

        self.row_bind = binds;
        self.string_buffers = str_bufs;
        self.null_indicators = nulls;
        self.error_indicators = errors;
        self.lengths = lens;
    }

    fn nextErrorVTable(ptr: *anyopaque) ?driver.Error {
        const self: *MySQLRows = @ptrCast(@alignCast(ptr));
        return self.nextError();
    }

    fn next(ptr: *anyopaque) ?driver.Row {
        const self: *MySQLRows = @ptrCast(@alignCast(ptr));
        if (self.done) return null;
        self.last_error = null;

        self.ensureBuffers() catch |err| {
            self.done = true;
            self.last_error = err;
            return null;
        };

        const rc = c.mysql_stmt_fetch(self.stmt);
        if (rc == c.MYSQL_NO_DATA) {
            self.done = true;
            return null;
        }
        if (rc == c.MYSQL_DATA_TRUNCATED) {
            self.last_error = error.MySQLDataTruncated;
            self.done = true;
            return null;
        }
        if (rc != 0) {
            const errno = if (self.driver_ref) |d| stmtErrno(d.conn, self.stmt) else c.mysql_stmt_errno(self.stmt);
            const mapped = errnoToError(errno);
            if (self.driver_ref) |d| d.markDead(mapped);
            if (isDistinctErrno(mapped)) {
                self.last_error = mapped;
            } else {
                self.last_error = error.MySQLFetchFailed;
            }
            self.done = true;
            return null;
        }

        return driver.Row{
            .ptr = self,
            .vtable = &row_vtable,
        };
    }

    /// Returns the last error encountered while iterating, if any. Consumers
    /// should check this after `next()` returns null to distinguish normal
    /// end-of-results from fetch failures or silent data truncation.
    pub fn nextError(self: *MySQLRows) ?driver.Error {
        const err = self.last_error orelse return null;
        return toDriverError(err);
    }

    fn deinit(ptr: *anyopaque) void {
        const self: *MySQLRows = @ptrCast(@alignCast(ptr));
        const driver_dead = self.driver_ref != null and self.driver_ref.?.dead;
        c.mysql_free_result(self.metadata);
        if (!driver_dead) {
            _ = c.mysql_stmt_free_result(self.stmt);

            if (self.cache_slot) |slot| {
                _ = c.mysql_stmt_reset(self.stmt);
                self.cache.?.returnStmt(slot, self.stmt, {}, closeStmt);
            } else {
                _ = c.mysql_stmt_close(self.stmt);
            }
        } else {
            // Connection is dead: skip network reset/free_result, but still
            // free the local C MYSQL_STMT struct and evict its cache slot so
            // it neither leaks nor gets double-closed on MySQLDriver.close().
            if (self.cache) |cached| {
                evictTakenStmt(cached, self.cache_slot, self.stmt);
            } else {
                _ = c.mysql_stmt_close(self.stmt);
            }
        }

        if (self.row_bind) |binds| {
            self.allocator.free(binds);
        }
        if (self.string_buffers) |sb| {
            var sb_mut = sb;
            for (sb_mut.items) |s| {
                self.allocator.free(s);
            }
            sb_mut.deinit(self.allocator);
        }
        if (self.null_indicators) |ni| {
            var ni_mut = ni;
            ni_mut.deinit(self.allocator);
        }
        if (self.error_indicators) |ei| {
            var ei_mut = ei;
            ei_mut.deinit(self.allocator);
        }
        if (self.lengths) |l| {
            var l_mut = l;
            l_mut.deinit(self.allocator);
        }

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
        const self: *MySQLRows = @ptrCast(@alignCast(ptr));
        return self.num_fields;
    }

    fn columnName(ptr: *anyopaque, index: usize) []const u8 {
        const self: *MySQLRows = @ptrCast(@alignCast(ptr));
        if (index >= self.num_fields) return "";
        const name = self.fields[index].name;
        if (name == null) return "";
        return std.mem.span(name);
    }

    fn columnType(ptr: *anyopaque, index: usize) driver.ColumnType {
        const self: *MySQLRows = @ptrCast(@alignCast(ptr));
        if (index >= self.num_fields) return .unknown;
        if (isNull(ptr, index)) return .null;
        return mysqlFieldColumnType(self.fields[index].type, self.fields[index].charsetnr);
    }

    /// The column's text as bound by the last fetch, or null when the cell is
    /// NULL. getBool/getInt/getFloat parse from this one copy; isNull cannot
    /// share it (it reads `null_indicators`, not the row bind).
    fn textOf(self: *MySQLRows, index: usize) ?[]const u8 {
        if (index >= self.num_fields) return null;
        const binds = self.row_bind orelse return null;
        if (binds[index].is_null.* != 0) return null;
        const sb = self.string_buffers.?;
        const len = self.lengths.?;
        return sb.items[index][0..len.items[index]];
    }

    fn getBool(ptr: *anyopaque, index: usize) ?bool {
        const self: *MySQLRows = @ptrCast(@alignCast(ptr));
        const text = self.textOf(index) orelse return null;
        const field_type: MySQLFieldType = if (index < self.num_fields and self.fields != null)
            self.fields[index].type
        else
            c.MYSQL_TYPE_VAR_STRING;
        return parseBoolValue(field_type, text);
    }

    fn getInt(ptr: *anyopaque, index: usize) ?i64 {
        const self: *MySQLRows = @ptrCast(@alignCast(ptr));
        const text = self.textOf(index) orelse return null;
        return parseIntText(text);
    }

    fn getFloat(ptr: *anyopaque, index: usize) ?f64 {
        const self: *MySQLRows = @ptrCast(@alignCast(ptr));
        const text = self.textOf(index) orelse return null;
        return std.fmt.parseFloat(f64, text) catch null;
    }

    fn getText(ptr: *anyopaque, index: usize) ?[]const u8 {
        const self: *MySQLRows = @ptrCast(@alignCast(ptr));
        return self.textOf(index);
    }

    fn getBlob(ptr: *anyopaque, index: usize) ?[]const u8 {
        const self: *MySQLRows = @ptrCast(@alignCast(ptr));
        return self.textOf(index);
    }

    fn isNull(ptr: *anyopaque, index: usize) bool {
        const self: *MySQLRows = @ptrCast(@alignCast(ptr));
        if (index >= self.num_fields or self.row_bind == null) return true;
        const ni = self.null_indicators.?;
        return ni.items[index] != 0;
    }
};

// ------------------------------------------------------------------
// Prepared-statement cache helpers
// ------------------------------------------------------------------

fn closeStmt(_: void, stmt: *c.MYSQL_STMT) void {
    _ = c.mysql_stmt_close(stmt);
}

/// Errnos indicating that a server-side prepared statement handle is stale or
/// no longer valid and must be evicted from the cache so the next call
/// re-prepares it instead of failing forever:
/// - 1615: ER_NEED_REPREPARE (metadata changed / table definition cache evicted)
/// - 1243: ER_UNKNOWN_STMT_HANDLER (server dropped the statement handle)
fn isStaleStmtErrno(errno: c_uint) bool {
    return errno == 1615 or errno == 1243;
}

/// Convert `mysql_insert_id` / `mysql_stmt_insert_id` (`my_ulonglong`) to
/// `?i64`. `0` means no AUTO_INCREMENT value was produced, and values exceeding
/// `maxInt(i64)` (BIGINT UNSIGNED) cannot fit in `i64` without panicking on
/// `@intCast`, so both map to `null`.
fn insertIdFromRaw(raw_id: c.my_ulonglong) ?i64 {
    return if (raw_id != 0 and raw_id <= std.math.maxInt(i64)) @as(?i64, @intCast(raw_id)) else null;
}

/// Remove slot `idx` from `cached` and close `stmt` once without breaking LRU
/// `order` invariants or invalidating any other open `Rows` iterator's saved
/// `cache_slot`.
fn evictSlotAt(cached: *cache.PreparedCache(16, *c.MYSQL_STMT), idx: usize, stmt: *c.MYSQL_STMT) void {
    const was_taken = cached.taken[idx];
    const last = cached.len - 1;
    if (idx == last or !cached.taken[last]) {
        var pos: usize = 0;
        while (pos < cached.len) : (pos += 1) {
            if (cached.order[pos] == idx) break;
        }
        if (pos < cached.len) {
            var j = pos;
            while (j + 1 < cached.len) : (j += 1) {
                cached.order[j] = cached.order[j + 1];
            }
        }
        if (idx != last) {
            cached.sql_hashes[idx] = cached.sql_hashes[last];
            cached.sql_lens[idx] = cached.sql_lens[last];
            cached.taken[idx] = cached.taken[last];
            cached.stmts[idx] = cached.stmts[last];
            @memcpy(cached.sql_bufs[idx][0..cached.sql_lens[last]], cached.sql_bufs[last][0..cached.sql_lens[last]]);
            for (cached.order[0..last]) |*o| {
                if (o.* == last) o.* = idx;
            }
        }
        cached.len = last;
        _ = cached.counts.invalidations.fetchAdd(1, .monotonic);
        _ = c.mysql_stmt_close(stmt);
    } else {
        // Slot `last` is held by another active Rows iterator whose saved
        // `cache_slot == last` would be invalidated by a swap-remove. Fall
        // back to `evictAll` (which leaves other taken handles to their
        // iterators) and close `stmt` if it was taken.
        cached.evictAll({}, closeStmt);
        if (was_taken) _ = c.mysql_stmt_close(stmt);
    }
}

/// Evict and close a non-taken cached statement (from the `exec` path).
fn evictCachedStmt(cached: *cache.PreparedCache(16, *c.MYSQL_STMT), stmt: *c.MYSQL_STMT) void {
    for (0..cached.len) |i| {
        if (!cached.taken[i] and cached.stmts[i] == stmt) {
            evictSlotAt(cached, i, stmt);
            return;
        }
    }
}

/// Evict and close a statement checked out via `takeOrPrepare` (from `query`
/// `errdefer` or `MySQLRows.deinit` when the handle is dead or stale).
fn evictTakenStmt(cached: *cache.PreparedCache(16, *c.MYSQL_STMT), slot: ?usize, stmt: *c.MYSQL_STMT) void {
    if (slot) |s| {
        if (s < cached.len and cached.taken[s] and cached.stmts[s] == stmt) {
            evictSlotAt(cached, s, stmt);
        } else {
            _ = c.mysql_stmt_close(stmt);
            _ = cached.counts.stale_returns.fetchAdd(1, .monotonic);
        }
    } else {
        _ = c.mysql_stmt_close(stmt);
        _ = cached.counts.released_uncached.fetchAdd(1, .monotonic);
    }
}

fn prepareMySQLStmt(drv: *MySQLDriver, sql: []const u8) !*c.MYSQL_STMT {
    try drv.ensureAlive();
    const stmt = c.mysql_stmt_init(drv.conn) orelse {
        if (drv.classifyFailure(c.mysql_errno(drv.conn))) |err| return err;
        MySQLDriver.logMySQLError(drv, drv.conn, "stmt_init");
        return error.MySQLStmtFailed;
    };
    errdefer _ = c.mysql_stmt_close(stmt);

    const sql_z = try drv.allocator.dupeSentinel(u8, sql, 0);
    defer drv.allocator.free(sql_z);

    if (c.mysql_stmt_prepare(stmt, sql_z.ptr, @intCast(sql_z.len)) != 0) {
        if (drv.classifyFailure(stmtErrno(drv.conn, stmt))) |err| return err;
        MySQLDriver.logMySQLError(drv, drv.conn, "stmt_prepare");
        zent_log.debug("mysql stmt_prepare sql: {s}", .{sql});
        return error.MySQLStmtFailed;
    }
    return stmt;
}

/// Parse a MySQL text cell as `i64`. Accepts plain integers and
/// integer-valued DECIMAL text (`15.0000`) — `SUM`/`AVG` over INT often
/// round-trips that way through the string bind path.
fn parseIntText(text: []const u8) ?i64 {
    if (std.mem.indexOfScalar(u8, text, '_') != null) return null;
    if (std.fmt.parseInt(i64, text, 10)) |v| return v else |_| {}
    // Plain integer text that failed parseInt either overflowed i64 or is not
    // numeric; do not fall through to f64 where [-2^63 - 1024, -2^63 - 1]
    // rounds back to minInt(i64).
    if (std.mem.indexOfAny(u8, text, ".eE") == null) return null;
    // Exact fast path for fixed-point DECIMAL integers like `9223372036854775807.0000`:
    // avoids IEEE-754 f64 precision loss above 2^53 and keeps bounds exact.
    if (std.mem.indexOfScalar(u8, text, '.')) |dot| {
        if (std.mem.indexOfAny(u8, text, "eE") == null) {
            const frac = text[dot + 1 ..];
            if (frac.len == 0) return null;
            for (frac) |ch| {
                if (ch != '0') return null;
            }
            return std.fmt.parseInt(i64, text[0..dot], 10) catch null;
        }
    }
    const f = std.fmt.parseFloat(f64, text) catch return null;
    if (!std.math.isFinite(f) or f != @trunc(f)) return null;
    // In IEEE-754 f64, `minInt(i64)` (-2^63) is exact, while `@floatFromInt(maxInt(i64))`
    // rounds UP to +2^63 (9223372036854775808.0). Strictly `< +2^63` is required
    // so `@intFromFloat(f)` never panics on `2^63`.
    const min_i64_f: f64 = @floatFromInt(std.math.minInt(i64));
    const max_i64_exclusive_f: f64 = 9223372036854775808.0; // 2^63
    if (f < min_i64_f or f >= max_i64_exclusive_f) return null;
    return @intFromFloat(f);
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "MySQL preferred/disabled SSL options clear enforce and peer-verify (no server)" {
    // Pins the Connector/C 3.4 force-SSL fix without needing a live MariaDB:
    // preferred (no material) and disabled must leave use_ssl/enforce at 0
    // *and* peer-verify at 0 (so `tls_allow_invalid_server_cert` is 1 and the
    // auth plugin does not force SSL back on). A fresh handle starts with
    // verify effectively "on" (calloc 0 → `!allow_invalid`).
    const conn = c.mysql_init(null) orelse return error.MySQLInitFailed;
    defer c.mysql_close(conn);

    // Baseline: before apply, enforce reads as unset/false; after preferred
    // it must stay 0 and verify must be readable as 0.
    try applySslConfig(conn, .{ .mode = .preferred });
    var enforce: c.my_bool = 99;
    var verify: c.my_bool = 99;
    try std.testing.expectEqual(@as(c_int, 0), c.mysql_get_option(conn, c.MYSQL_OPT_SSL_ENFORCE, &enforce));
    try std.testing.expectEqual(@as(c_int, 0), c.mysql_get_option(conn, c.MYSQL_OPT_SSL_VERIFY_SERVER_CERT, &verify));
    try std.testing.expectEqual(@as(c.my_bool, 0), enforce);
    try std.testing.expectEqual(@as(c.my_bool, 0), verify);

    const conn2 = c.mysql_init(null) orelse return error.MySQLInitFailed;
    defer c.mysql_close(conn2);
    try applySslConfig(conn2, .{ .mode = .disabled });
    enforce = 99;
    verify = 99;
    try std.testing.expectEqual(@as(c_int, 0), c.mysql_get_option(conn2, c.MYSQL_OPT_SSL_ENFORCE, &enforce));
    try std.testing.expectEqual(@as(c_int, 0), c.mysql_get_option(conn2, c.MYSQL_OPT_SSL_VERIFY_SERVER_CERT, &verify));
    try std.testing.expectEqual(@as(c.my_bool, 0), enforce);
    try std.testing.expectEqual(@as(c.my_bool, 0), verify);
}

test "MySQL parseIntText accepts integer-valued DECIMAL text" {
    try std.testing.expectEqual(@as(?i64, 15), parseIntText("15"));
    try std.testing.expectEqual(@as(?i64, 15), parseIntText("15.0000"));
    try std.testing.expectEqual(@as(?i64, -3), parseIntText("-3.0"));
    try std.testing.expectEqual(@as(?i64, 0), parseIntText("0.000"));
    try std.testing.expect(parseIntText("15.5") == null);
    try std.testing.expect(parseIntText("abc") == null);
    try std.testing.expect(parseIntText("") == null);
}

test "MySQL placeholder style" {
    var buf: [16]u8 = undefined;
    const ph = try Dialect.mysql.placeholder(&buf, 1);
    try std.testing.expectEqualStrings("?", ph);
}

test "MySQL quote ident" {
    var buf: [64]u8 = undefined;
    const q = try Dialect.mysql.quoteIdent(&buf, "my_table");
    try std.testing.expectEqualStrings("`my_table`", q);
}

test "MySQL errnoToError maps common errnos" {
    try std.testing.expectEqual(driver.Error.UniqueViolation, errnoToError(1062));
    try std.testing.expectEqual(driver.Error.UniqueViolation, errnoToError(1586));
    try std.testing.expectEqual(driver.Error.NotNullViolation, errnoToError(1048));
    try std.testing.expectEqual(driver.Error.ForeignKeyViolation, errnoToError(1451));
    try std.testing.expectEqual(driver.Error.ForeignKeyViolation, errnoToError(1452));
    try std.testing.expectEqual(driver.Error.DeadlockDetected, errnoToError(1213));
    try std.testing.expectEqual(driver.Error.LockTimeout, errnoToError(1205));
    try std.testing.expect(driver.isRetryable(errnoToError(1213)));
    try std.testing.expect(driver.isRetryable(errnoToError(1205)));
    try std.testing.expectEqual(driver.Error.QueryTimeout, errnoToError(1969));
    try std.testing.expectEqual(driver.Error.QueryTimeout, errnoToError(3024));
    try std.testing.expectEqual(driver.Error.ConnectionFailed, errnoToError(2006));
    try std.testing.expectEqual(driver.Error.DriverFailed, errnoToError(999999));
}

test "MySQL toDriverError maps native errors to the unified set" {
    try std.testing.expectEqual(driver.Error.ConnectionFailed, toDriverError(error.MySQLConnectFailed));
    try std.testing.expectEqual(driver.Error.ExecFailed, toDriverError(error.MySQLExecFailed));
    try std.testing.expectEqual(driver.Error.QueryFailed, toDriverError(error.MySQLStmtFailed));
    // Not `QueryFailed`: the caller can now tell "my argument list is wrong"
    // from "the query failed", and the same name is what SQLite reports for
    // the same mistake.
    try std.testing.expectEqual(driver.Error.ParamCountMismatch, toDriverError(error.MySQLParamCountMismatch));
    try std.testing.expectEqual(driver.Error.ProtocolError, toDriverError(error.MySQLDataTruncated));
    try std.testing.expectEqual(driver.Error.QueryTimeout, toDriverError(error.QueryTimeout));
    try std.testing.expectEqual(driver.Error.UniqueViolation, toDriverError(error.UniqueViolation));
    // Issue #12: classifyFailure already answers these; the vtable used to
    // collapse them to DriverFailed.
    try std.testing.expectEqual(driver.Error.ConnectionFailed, toDriverError(error.ConnectionFailed));
    try std.testing.expectEqual(driver.Error.DeadlockDetected, toDriverError(error.DeadlockDetected));
    try std.testing.expectEqual(driver.Error.LockTimeout, toDriverError(error.LockTimeout));
    try std.testing.expectEqual(driver.Error.DriverFailed, toDriverError(error.Unexpected));
}

// ------------------------------------------------------------------
// Lost-connection handling
// ------------------------------------------------------------------

test "MySQL: a lost connection keeps its classification instead of collapsing" {
    // The collapse sites (`exec`, `query` and the prepared-statement failures)
    // must keep a distinction the caller and the pool act on. `ConnectionFailed`
    // used to be missing from the whitelist, so a lost connection came back as
    // MySQLExecFailed / MySQLStmtFailed: the pool could not tell it should
    // discard the handle, and a consumer switching on the error got a different
    // answer than the PostgreSQL driver gives for the same condition.
    try std.testing.expect(driver.isRetryable(error.ConnectionFailed));
    try std.testing.expect(isDistinctErrno(errnoToError(2002))); // CR_CONN_HOST_ERROR
    try std.testing.expect(isDistinctErrno(errnoToError(2003))); // CR_CONNECTION_ERROR
    try std.testing.expect(isDistinctErrno(errnoToError(2006))); // CR_SERVER_GONE_ERROR
    try std.testing.expect(isDistinctErrno(errnoToError(2013))); // CR_SERVER_LOST
    try std.testing.expect(isDistinctErrno(errnoToError(1053))); // ER_SERVER_SHUTDOWN
    try std.testing.expect(isDistinctErrno(errnoToError(1927))); // MariaDB ER_CONNECTION_KILLED
    try std.testing.expect(isDistinctErrno(errnoToError(2026))); // CR_SSL_CONNECTION_ERROR
    try std.testing.expect(isDistinctErrno(errnoToError(2055))); // CR_SERVER_LOST_EXTENDED

    // The exact decision every collapse site makes: propagate the lost
    // connection (and remember the handle is unusable) instead of collapsing.
    var drv: MySQLDriver = .{ .conn = undefined, .allocator = undefined };
    try std.testing.expectEqual(driver.Error.ConnectionFailed, drv.classifyFailure(2006).?);
    try std.testing.expect(drv.dead);

    // ... but the whitelist did not become a catch-all: an ordinary exec
    // failure still collapses to the caller's generic error, while a
    // caller-actionable errno still survives.
    var drv2: MySQLDriver = .{ .conn = undefined, .allocator = undefined };
    try std.testing.expect(drv2.classifyFailure(1142) == null); // ER_TABLEACCESS_DENIED_ERROR -> ExecFailed
    try std.testing.expect(!drv2.dead);
    try std.testing.expectEqual(driver.Error.UniqueViolation, drv2.classifyFailure(1062).?); // ER_DUP_ENTRY
}

test "MySQL: cacheStats is null without a cache and reads the counters with one" {
    // No server needed: the accessor only reads the cache field, and the
    // counters are driven here by the cache's own entry points.
    var drv: MySQLDriver = .{ .conn = undefined, .allocator = undefined };
    try std.testing.expect(drv.cacheStats() == null);

    drv.cache = cache.PreparedCache(16, *c.MYSQL_STMT){};
    try std.testing.expectEqual(cache.PreparedCache(16, *c.MYSQL_STMT).Stats{}, drv.cacheStats().?);

    const sql = "SELECT 1";
    var prepared: c.MYSQL_STMT = undefined;
    _ = try drv.cache.?.getOrPrepare(sql, &prepared, struct {
        fn f(ctx: *c.MYSQL_STMT, _: []const u8) !*c.MYSQL_STMT {
            return ctx;
        }
    }.f, {}, struct {
        fn f(_: void, _: *c.MYSQL_STMT) void {}
    }.f);
    const st = drv.cacheStats().?;
    try std.testing.expectEqual(@as(usize, 1), st.misses);
    try std.testing.expectEqual(@as(usize, 1), st.prepares);
    try std.testing.expectEqual(@as(usize, 0), st.hits);
}

test "MySQL: prepare failure on a lost connection marks the driver dead and reports ConnectionFailed" {
    // Defect C (path 1): `prepareMySQLStmt` used to return MySQLStmtFailed
    // without calling markDead, so the pool would hand the lost handle to the
    // next borrower and the error looked like a bad statement.
    var drv = try disconnectedDriver();
    defer drv.close();
    try std.testing.expectError(error.ConnectionFailed, prepareMySQLStmt(&drv, "SELECT 1"));
    try std.testing.expect(drv.dead);
}

test "MySQL: applyServerTimeout on a lost connection returns ConnectionFailed and marks dead" {
    // Setting or resetting the server-side statement timeout used to swallow
    // errno 2006/2013, touch the dead C handle a second time, and leave
    // `dead == false`.
    {
        var drv = try disconnectedDriver();
        defer drv.close();
        const ctx = driver.ExecutionContext{ .deadline_ns = driver.monotonicNs() + 5_000 * std.time.ns_per_ms };
        try std.testing.expectError(error.ConnectionFailed, drv.applyServerTimeout(&ctx));
        try std.testing.expect(drv.dead);
    }
    {
        var drv = try disconnectedDriver();
        defer drv.close();
        drv.current_server_timeout_ms = 5_000;
        try std.testing.expectError(error.ConnectionFailed, drv.applyServerTimeout(null));
        try std.testing.expect(drv.dead);
    }
}

test "MySQL: store_result failure on a lost connection marks the driver dead and reports ConnectionFailed" {
    // Defect C (path 2), the `query` store_result branch. Without a server the
    // statement can neither be prepared nor executed, so this asserts the
    // decision the branch now shares with the prepare path above (which is
    // exercised end to end) rather than the C call that cannot run here. Before
    // the fix the branch neither marked the handle dead nor reported the lost
    // connection — and it is the branch that runs after a result set is
    // fetched, where a dropped connection is most likely.
    var drv: MySQLDriver = .{ .conn = undefined, .allocator = undefined };
    try std.testing.expectEqual(driver.Error.ConnectionFailed, drv.classifyFailure(2013).?);
    try std.testing.expect(drv.dead);
}

test "MySQL: tx deinit keeps in_tx set when the rollback fails" {
    // Defect E: deinit used to clear `in_tx` before issuing ROLLBACK, so a
    // rollback that failed for a non-connection reason left the flag false
    // while the server-side transaction stayed open — and ConnPool.release
    // reads `inTransaction()` to decide whether it must clean the connection
    // up before reuse. The failure is injected through the allocation `exec`
    // does for the NUL-terminated SQL, so it is a non-connection failure
    // (OutOfMemory) and the driver is not marked dead: the connection is one
    // the pool would otherwise consider reusable.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var drv: MySQLDriver = .{
        .conn = undefined,
        .allocator = failing.allocator(),
        .in_tx = true,
    };
    const tx = try std.testing.allocator.create(MySQLTx);
    tx.* = .{ .driver = &drv, .state = .active };
    MySQLTx.deinit(tx);
    try std.testing.expect(!drv.dead);
    try std.testing.expect(drv.inTransaction());
}

test "MySQL: parseIntText preserves full i64 DECIMAL precision and rejects 2^63 without panic" {
    try std.testing.expectEqual(@as(?i64, 15), parseIntText("15.0000"));
    try std.testing.expectEqual(@as(?i64, -42), parseIntText("-42.00"));
    try std.testing.expectEqual(@as(?i64, 9007199254740993), parseIntText("9007199254740993.0000"));
    try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), parseIntText("9223372036854775807.0000"));
    try std.testing.expectEqual(@as(?i64, std.math.minInt(i64)), parseIntText("-9223372036854775808.0000"));
    try std.testing.expectEqual(@as(?i64, 1000), parseIntText("1e3"));

    // 2^63 rounds to `@floatFromInt(maxInt(i64))` in f64; previously `f > max`
    // failed to reject it and `@intFromFloat(f)` panicked at runtime.
    try std.testing.expectEqual(@as(?i64, null), parseIntText("9223372036854775808.0"));
    try std.testing.expectEqual(@as(?i64, null), parseIntText("9.223372036854775808e18"));
    try std.testing.expectEqual(@as(?i64, null), parseIntText("1e100"));
    try std.testing.expectEqual(@as(?i64, null), parseIntText("-1e100"));
    try std.testing.expectEqual(@as(?i64, null), parseIntText("15.5"));
    try std.testing.expectEqual(@as(?i64, null), parseIntText("NaN"));
    try std.testing.expectEqual(@as(?i64, null), parseIntText("inf"));
}

/// A real libmariadb handle that was never connected. Every C call on it fails
/// with errno 2006 ("server has gone away") without a server, which is how the
/// lost-connection paths are reached in these tests.
fn disconnectedDriver() !MySQLDriver {
    return .{
        .conn = c.mysql_init(null) orelse return error.MySQLInitFailed,
        .allocator = std.testing.allocator,
    };
}

/// Binary charset number in MySQL/MariaDB (`BINARY_CHARSET_NR = 63`).
/// `TEXT`/`VARCHAR`/`CHAR` and `BLOB`/`VARBINARY`/`BINARY` share
/// `enum_field_types` values; only true binary columns carry `charsetnr == 63`.
const MYSQL_BINARY_CHARSET_NR: c_uint = 63;

const MySQLFieldType = @FieldType(c.MYSQL_FIELD, "type");

/// `MYSQL_TYPE_JSON` wire code (245 in MySQL 5.7+ and MariaDB 10.2+).
/// Defined explicitly so older Connector/C headers without the enum still build.
const MYSQL_TYPE_JSON_CODE: MySQLFieldType = 245;

fn mysqlFieldColumnType(field_type: MySQLFieldType, charsetnr: c_uint) driver.ColumnType {
    return switch (field_type) {
        c.MYSQL_TYPE_NULL => .null,
        c.MYSQL_TYPE_TINY,
        c.MYSQL_TYPE_SHORT,
        c.MYSQL_TYPE_INT24,
        c.MYSQL_TYPE_LONG,
        c.MYSQL_TYPE_LONGLONG,
        c.MYSQL_TYPE_YEAR,
        => .int,
        c.MYSQL_TYPE_FLOAT,
        c.MYSQL_TYPE_DOUBLE,
        => .float,
        c.MYSQL_TYPE_BIT => .blob,
        c.MYSQL_TYPE_TINY_BLOB,
        c.MYSQL_TYPE_MEDIUM_BLOB,
        c.MYSQL_TYPE_LONG_BLOB,
        c.MYSQL_TYPE_BLOB,
        c.MYSQL_TYPE_VARCHAR,
        c.MYSQL_TYPE_VAR_STRING,
        c.MYSQL_TYPE_STRING,
        => if (charsetnr == MYSQL_BINARY_CHARSET_NR) .blob else .text,
        c.MYSQL_TYPE_DECIMAL,
        c.MYSQL_TYPE_NEWDECIMAL,
        c.MYSQL_TYPE_DATE,
        c.MYSQL_TYPE_TIME,
        c.MYSQL_TYPE_DATETIME,
        c.MYSQL_TYPE_TIMESTAMP,
        c.MYSQL_TYPE_NEWDATE,
        c.MYSQL_TYPE_ENUM,
        c.MYSQL_TYPE_SET,
        MYSQL_TYPE_JSON_CODE,
        => .text,
        else => .unknown,
    };
}

test "MySQL: mysqlFieldColumnType distinguishes text vs blob via charsetnr and maps scalar types" {
    try std.testing.expectEqual(driver.ColumnType.null, mysqlFieldColumnType(c.MYSQL_TYPE_NULL, 63));
    try std.testing.expectEqual(driver.ColumnType.int, mysqlFieldColumnType(c.MYSQL_TYPE_TINY, 63));
    try std.testing.expectEqual(driver.ColumnType.int, mysqlFieldColumnType(c.MYSQL_TYPE_LONG, 63));
    try std.testing.expectEqual(driver.ColumnType.int, mysqlFieldColumnType(c.MYSQL_TYPE_LONGLONG, 63));
    try std.testing.expectEqual(driver.ColumnType.float, mysqlFieldColumnType(c.MYSQL_TYPE_FLOAT, 63));
    try std.testing.expectEqual(driver.ColumnType.float, mysqlFieldColumnType(c.MYSQL_TYPE_DOUBLE, 63));
    try std.testing.expectEqual(driver.ColumnType.blob, mysqlFieldColumnType(c.MYSQL_TYPE_BIT, 63));
    // TEXT and BLOB share MYSQL_TYPE_BLOB; charsetnr == 63 separates them.
    try std.testing.expectEqual(driver.ColumnType.text, mysqlFieldColumnType(c.MYSQL_TYPE_BLOB, 45));
    try std.testing.expectEqual(driver.ColumnType.blob, mysqlFieldColumnType(c.MYSQL_TYPE_BLOB, 63));
    try std.testing.expectEqual(driver.ColumnType.text, mysqlFieldColumnType(c.MYSQL_TYPE_VAR_STRING, 45));
    try std.testing.expectEqual(driver.ColumnType.blob, mysqlFieldColumnType(c.MYSQL_TYPE_VAR_STRING, 63));
    try std.testing.expectEqual(driver.ColumnType.text, mysqlFieldColumnType(c.MYSQL_TYPE_NEWDECIMAL, 63));
    try std.testing.expectEqual(driver.ColumnType.text, mysqlFieldColumnType(c.MYSQL_TYPE_DATETIME, 63));
    try std.testing.expectEqual(driver.ColumnType.text, mysqlFieldColumnType(MYSQL_TYPE_JSON_CODE, 45));
    try std.testing.expectEqual(driver.ColumnType.unknown, mysqlFieldColumnType(255, 63));
}

fn parseBoolValue(field_type: MySQLFieldType, text: []const u8) bool {
    if (field_type == c.MYSQL_TYPE_BIT) {
        for (text) |b| {
            if (b != 0) return true;
        }
        return false;
    }
    if (text.len == 0 or
        std.mem.eql(u8, text, "0") or
        std.ascii.eqlIgnoreCase(text, "false") or
        std.ascii.eqlIgnoreCase(text, "f"))
    {
        return false;
    }
    return true;
}

test "MySQL: parseBoolValue handles BIT(1), empty string, and false/f" {
    // BIT columns carry raw binary bytes: b'0' = "\x00", b'1' = "\x01".
    try std.testing.expect(!parseBoolValue(c.MYSQL_TYPE_BIT, "\x00"));
    try std.testing.expect(!parseBoolValue(c.MYSQL_TYPE_BIT, "\x00\x00"));
    try std.testing.expect(!parseBoolValue(c.MYSQL_TYPE_BIT, ""));
    try std.testing.expect(parseBoolValue(c.MYSQL_TYPE_BIT, "\x01"));
    try std.testing.expect(parseBoolValue(c.MYSQL_TYPE_BIT, "\x00\x01"));
    try std.testing.expect(parseBoolValue(c.MYSQL_TYPE_BIT, "\x80"));

    // Non-BIT columns treat "", "0", "false", "f" (case-insensitive) as false.
    try std.testing.expect(!parseBoolValue(c.MYSQL_TYPE_TINY, "0"));
    try std.testing.expect(!parseBoolValue(c.MYSQL_TYPE_VAR_STRING, ""));
    try std.testing.expect(!parseBoolValue(c.MYSQL_TYPE_VAR_STRING, "0"));
    try std.testing.expect(!parseBoolValue(c.MYSQL_TYPE_VAR_STRING, "false"));
    try std.testing.expect(!parseBoolValue(c.MYSQL_TYPE_VAR_STRING, "FALSE"));
    try std.testing.expect(!parseBoolValue(c.MYSQL_TYPE_VAR_STRING, "f"));
    try std.testing.expect(!parseBoolValue(c.MYSQL_TYPE_VAR_STRING, "F"));
    try std.testing.expect(parseBoolValue(c.MYSQL_TYPE_TINY, "1"));
    try std.testing.expect(parseBoolValue(c.MYSQL_TYPE_VAR_STRING, "true"));
    try std.testing.expect(parseBoolValue(c.MYSQL_TYPE_VAR_STRING, "t"));
}

test "MySQL: MySQLTx.commit after rollback or commit returns TxFailed" {
    var drv: MySQLDriver = .{
        .conn = undefined,
        .allocator = std.testing.allocator,
        .in_tx = false,
    };
    {
        const tx = try std.testing.allocator.create(MySQLTx);
        tx.* = .{ .driver = &drv, .state = .rolled_back };
        defer MySQLTx.deinit(tx);
        try std.testing.expectError(error.TxFailed, MySQLTx.commit(tx));
    }
    {
        const tx = try std.testing.allocator.create(MySQLTx);
        tx.* = .{ .driver = &drv, .state = .committed };
        defer MySQLTx.deinit(tx);
        try std.testing.expectError(error.TxFailed, MySQLTx.commit(tx));
    }
}

test "MySQL: applySslConfig sets my_bool enforce/verify for required and verify_ca" {
    const conn1 = c.mysql_init(null) orelse return error.MySQLInitFailed;
    defer c.mysql_close(conn1);
    try applySslConfig(conn1, .{ .mode = .required });
    var enforce: c.my_bool = 99;
    try std.testing.expectEqual(@as(c_int, 0), c.mysql_get_option(conn1, c.MYSQL_OPT_SSL_ENFORCE, &enforce));
    try std.testing.expectEqual(@as(c.my_bool, 1), enforce);

    const conn2 = c.mysql_init(null) orelse return error.MySQLInitFailed;
    defer c.mysql_close(conn2);
    try applySslConfig(conn2, .{ .mode = .verify_ca });
    enforce = 99;
    var verify: c.my_bool = 99;
    try std.testing.expectEqual(@as(c_int, 0), c.mysql_get_option(conn2, c.MYSQL_OPT_SSL_ENFORCE, &enforce));
    try std.testing.expectEqual(@as(c_int, 0), c.mysql_get_option(conn2, c.MYSQL_OPT_SSL_VERIFY_SERVER_CERT, &verify));
    try std.testing.expectEqual(@as(c.my_bool, 1), enforce);
    try std.testing.expectEqual(@as(c.my_bool, 1), verify);
}

test "MySQL: parseIntText rejects negative i64 overflow range and underscores" {
    try std.testing.expectEqual(@as(?i64, std.math.minInt(i64)), parseIntText("-9223372036854775808"));
    try std.testing.expectEqual(@as(?i64, null), parseIntText("-9223372036854775809"));
    try std.testing.expectEqual(@as(?i64, null), parseIntText("-9223372036854776832"));
    try std.testing.expectEqual(@as(?i64, null), parseIntText("9223372036854775808"));
    try std.testing.expectEqual(@as(?i64, null), parseIntText("1_000"));
    try std.testing.expectEqual(@as(?i64, null), parseIntText("-9223372036854775808.5"));
}

test "MySQL: insertIdFromRaw rejects 0 and BIGINT UNSIGNED > maxInt(i64)" {
    try std.testing.expectEqual(@as(?i64, null), insertIdFromRaw(0));
    try std.testing.expectEqual(@as(?i64, 1), insertIdFromRaw(1));
    try std.testing.expectEqual(@as(?i64, std.math.maxInt(i64)), insertIdFromRaw(@as(c.my_ulonglong, std.math.maxInt(i64))));
    try std.testing.expectEqual(@as(?i64, null), insertIdFromRaw(@as(c.my_ulonglong, std.math.maxInt(i64)) + 1));
    try std.testing.expectEqual(@as(?i64, null), insertIdFromRaw(std.math.maxInt(c.my_ulonglong)));
}

test "MySQL: StmtParams.bind uses valid non-undefined buffer pointer for empty slices" {
    var binds_s: [MySQLDriver.bind_stack_cap]c.MYSQL_BIND = undefined;
    var nulls_s: [MySQLDriver.bind_stack_cap]c.my_bool = undefined;
    var ints_s: [MySQLDriver.bind_stack_cap]i64 = undefined;
    var floats_s: [MySQLDriver.bind_stack_cap]f64 = undefined;
    var bools_s: [MySQLDriver.bind_stack_cap]i8 = undefined;
    var params = try MySQLDriver.StmtParams.init(
        std.testing.allocator,
        2,
        &binds_s,
        &nulls_s,
        &ints_s,
        &floats_s,
        &bools_s,
    );
    defer params.deinit(std.testing.allocator);

    const empty_slice: []const u8 = &.{};
    params.bind(&.{ .{ .string = empty_slice }, .{ .bytes = empty_slice } });
    try std.testing.expect(params.binds[0].buffer != null);
    try std.testing.expectEqual(@as(c_ulong, 0), params.binds[0].buffer_length);
    try std.testing.expect(params.binds[1].buffer != null);
    try std.testing.expectEqual(@as(c_ulong, 0), params.binds[1].buffer_length);
}

test "MySQL: MySQLSavepoint.commit on inactive savepoint returns TxFailed" {
    var drv: MySQLDriver = .{
        .conn = undefined,
        .allocator = std.testing.allocator,
    };
    const name = try std.testing.allocator.dupe(u8, "sp1");
    const sp = try std.testing.allocator.create(MySQLSavepoint);
    sp.* = .{ .driver = &drv, .name = name, .active = false };
    defer sp.deinit();
    try std.testing.expectError(error.TxFailed, sp.commit());
}

test "MySQL: stale statement errnos and cache slot eviction avoid leaks and double-close" {
    try std.testing.expect(isStaleStmtErrno(1615));
    try std.testing.expect(isStaleStmtErrno(1243));
    try std.testing.expect(!isStaleStmtErrno(1062));
    try std.testing.expect(!isStaleStmtErrno(2006));

    var drv = try disconnectedDriver();
    defer drv.close();
    drv.cache = cache.PreparedCache(16, *c.MYSQL_STMT){};

    const allocStmt = struct {
        fn f(d: *MySQLDriver, _: []const u8) !*c.MYSQL_STMT {
            return c.mysql_stmt_init(d.conn) orelse return error.MySQLStmtFailed;
        }
    }.f;

    // 1. Cached exec statement eviction removes only the poisoned slot.
    const p1 = try drv.cache.?.getOrPrepare("SELECT 1", &drv, allocStmt, {}, closeStmt);
    const p2 = try drv.cache.?.getOrPrepare("SELECT 2", &drv, allocStmt, {}, closeStmt);
    try std.testing.expect(p1.cached and p2.cached);
    try std.testing.expectEqual(@as(usize, 2), drv.cache.?.len);

    evictCachedStmt(&drv.cache.?, p1.stmt);
    try std.testing.expectEqual(@as(usize, 1), drv.cache.?.len);
    try std.testing.expectEqual(p2.stmt, drv.cache.?.stmts[0]);
    try std.testing.expectEqual(@as(usize, 0), drv.cache.?.order[0]);

    // 2. Taken query statement eviction on dead/stale path closes stmt and
    //    frees the slot so drv.close()'s evictAll does not double-close it.
    const t = try drv.cache.?.takeOrPrepare("SELECT 2", &drv, allocStmt, {}, closeStmt);
    try std.testing.expect(t.slot != null);
    evictTakenStmt(&drv.cache.?, t.slot, t.stmt);
    try std.testing.expectEqual(@as(usize, 0), drv.cache.?.len);
}
