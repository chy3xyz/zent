const std = @import("std");
const Value = @import("builder.zig").Value;
const OwnedQuery = @import("builder.zig").OwnedQuery;
const Dialect = @import("../base/dialect.zig").Dialect;
const walltime = @import("walltime.zig");
const zent_log = @import("../base/log.zig");

pub const Result = struct {
    rows_affected: usize,
    last_insert_id: ?i64,
    /// False when `rows_affected` is not a count the driver actually obtained,
    /// and `rows_affected` is then 0 as a placeholder rather than an answer.
    ///
    /// `rows_affected: usize` cannot express "the driver does not know", so a
    /// statement whose row count was never learned would otherwise be
    /// indistinguishable from one that matched nothing — and a consumer
    /// comparing it with 0 reads "not known" as "matched no row". Three
    /// dialects produce that case, each for its own reason:
    ///
    ///   * SQLite — `sqlite3_changes` answers for the most recent INSERT /
    ///     UPDATE / DELETE on the connection and nothing else resets it, so
    ///     after a SELECT, a PRAGMA or a DDL statement it still returns the
    ///     *previous* DML's count.
    ///   * MySQL — `mysql_stmt_affected_rows` yields `(my_ulonglong)-1` until
    ///     the statement's result set is consumed, which the parameterized
    ///     `exec` path never does; the naive cast stored 18446744073709551615.
    ///   * PostgreSQL — `PQcmdTuples` is `""` for every command that reports no
    ///     count (DDL, `BEGIN`, `SET`, `VACUUM`, `TRUNCATE`, ...).
    ///
    /// **A consumer must read this field before `rows_affected`.** `rows == 0`
    /// asks "did the driver count zero rows?"; `rows_affected_known and rows ==
    /// 0` asks "did the statement match nothing?", which is the question the
    /// optimistic-lock checks in `codegen/update_delete.zig` mean — and the one
    /// `SaveOne`/`ExecOne` answer with `error.RowsAffectedUnknown` rather than
    /// `NotFound` when the flag is false. An UPDATE or DELETE whose count the
    /// driver did obtain sets this true on all three dialects, so those paths
    /// keep their meaning; the default is `true` because every in-tree
    /// construction site either counts rows itself or is a mock.
    rows_affected_known: bool = true,
};

/// What a driver can report about a statement it prepared (and discarded)
/// without executing it — the body of `Driver.VTable.prepareCheck`.
///
/// The two fields that carry text are allocated with the allocator handed to
/// the hook and are **owned by the caller**; a driver that has nothing to say
/// leaves them null rather than allocating an empty slice.
pub const CheckReport = struct {
    kind: Kind = .ok,
    /// The dialect's own numeric code: SQLite's extended result code, MySQL's
    /// errno. PostgreSQL reports a SQLSTATE instead, so this stays 0 there.
    native_code: i32 = 0,
    /// The PostgreSQL SQLSTATE (e.g. `"42P01"`), owned. Null on the dialects
    /// that have no such code.
    sqlstate: ?[]const u8 = null,
    /// The driver's own error text, owned. This is the part the caller cannot
    /// reconstruct from a numeric code.
    message: ?[]const u8 = null,
    /// How many parameters the driver says the statement takes; null when it
    /// could not get that far.
    param_count: ?usize = null,

    pub const Kind = enum {
        /// The statement prepared and takes exactly `args.len` parameters.
        /// Nothing was bound or executed (prepare-and-discard on every dialect).
        ok,
        /// It did not prepare at all.
        prepare_failed,
        /// It prepared, but does not take exactly `args.len` parameters.
        param_mismatch,
        /// Nothing was learned, and nothing was executed: either the driver has
        /// no prepare hook, or the statement kind is one its prepare protocol
        /// does not accept (MySQL errno 1295 — `BEGIN`, `LOCK TABLES`, ...).
        /// Says nothing about whether the statement is valid.
        unsupported,
    };

    /// Release the owned text. A no-op after the first call, so a caller that
    /// hands the report on to a `StatementDiagnosis` cannot double-free.
    pub fn deinit(self: *CheckReport, allocator: std.mem.Allocator) void {
        if (self.sqlstate) |s| allocator.free(s);
        if (self.message) |m| allocator.free(m);
        self.* = .{};
    }
};

/// Unified error set returned by all driver implementations.
pub const Error = error{
    OutOfMemory,
    /// The pool has no idle connections and has reached its maximum size.
    PoolExhausted,
    /// The caller's own budget for waiting on a pool connection ran out while
    /// the pool was at its ceiling with everything lent out. Distinct from
    /// `PoolExhausted`, which is reported without waiting: "the pool is too
    /// small" and "I gave up after my budget" call for different answers (a
    /// bigger pool vs. a cheaper request), and a request-scoped deadline must
    /// not be reported as the global capacity answer.
    PoolWaitTimeout,
    /// The pool has been shut down and cannot serve new requests.
    PoolClosed,
    ConnectionFailed,
    ExecFailed,
    QueryFailed,
    TxFailed,
    PingFailed,
    BindFailed,
    PrepareFailed,
    ProtocolError,
    DriverFailed,
    /// The statement and the argument list disagree on the number of
    /// parameters: the caller supplied more bindings than the statement has
    /// parameters, or fewer. One name for every dialect that can tell (SQLite,
    /// MySQL), so a caller can distinguish "I got the arguments wrong" from
    /// "the query failed" without switching on the driver. PostgreSQL does not
    /// report it here: libpq answers the same mistake from its own Bind error
    /// (`ProtocolError` after issue #12; previously collapsed to
    /// `DriverFailed`), and its diagnostics are not folded into this name.
    ParamCountMismatch,
    /// Retained for source compatibility; pooled operations no longer synthesize
    /// timeout errors after a driver operation has already completed.
    QueryTimeout,
    /// An UPDATE or DELETE affected zero rows because the optimistic-lock
    /// version value did not match the current row.
    OptimisticLockConflict,
    /// A UNIQUE index/constraint was violated (duplicate key).
    UniqueViolation,
    /// A NOT NULL constraint was violated.
    NotNullViolation,
    /// A foreign key constraint was violated.
    ForeignKeyViolation,
    /// The server detected a deadlock between concurrent transactions and
    /// aborted this one (PostgreSQL SQLSTATE 40P01, MySQL errno 1213). The
    /// whole transaction must be replayed; see `retryTx`.
    DeadlockDetected,
    /// The transaction could not be serialized against a concurrent commit
    /// (PostgreSQL SQLSTATE 40001). Produced only under SERIALIZABLE /
    /// REPEATABLE READ isolation; the whole transaction must be replayed.
    SerializationFailure,
    /// A lock (or the statement) exceeded the configured lock/statement
    /// timeout (PostgreSQL SQLSTATE 55P03, MySQL errno 1205, SQLite
    /// SQLITE_BUSY / SQLITE_LOCKED). The statement may succeed on retry once
    /// the competing transaction finishes.
    LockTimeout,
};

/// Returns true when `err` is transient and the operation may be retried.
///
/// These errors do not indicate a bad statement or bad data; they mean the
/// attempt lost a race (deadlock, serialization conflict, lock timeout) or the
/// connection dropped. For transaction-scoped errors the retry must replay the
/// whole transaction — use `retryTx` rather than retrying a single statement.
/// What a caller should *do* about an error, which is a different question from
/// which error it is. Three error sets exist in this library (`driver.Error`,
/// `runtime.error`'s `DbError`/`DriverError`, and the pool's `PoolClosed` /
/// `PoolExhausted`), and a service that has to answer "is this a 503, a 500, or
/// the caller's fault?" should not have to enumerate them.
pub const Class = enum {
    /// Not the request's fault and not the data's: the database or its
    /// connection is unavailable, or the pool is at capacity. Retry, back off,
    /// and answer 503 if it persists.
    capacity,
    /// The request lost a race — a deadlock, a serialization failure, a lock
    /// timeout, a transaction that died. Retrying the same work is the remedy.
    transient,
    /// The *data* violated a constraint the schema enforces: unique key, NOT
    /// NULL, foreign key. The caller can change the input and retry — typical
    /// HTTP mapping is 409 / 400. Split from `.statement` in issue #11 so a
    /// status-code table does not report a missing column as "user error".
    constraint,
    /// The statement itself is wrong: syntax, missing column, bind-count
    /// mismatch, schema drift. Retrying the same SQL changes nothing; typical
    /// HTTP mapping is **500** (an application / schema defect), not 4xx.
    statement,
    /// The caller asked for something that is not there (`NotFound`). Distinct
    /// from `.constraint` (the write was refused) and `.statement` (the SQL is
    /// broken) — typical HTTP mapping is 404.
    client,
    /// The same input would fail every time and nothing about it is the
    /// caller's to fix — a bind/prepare failure, a protocol error, a driver bug.
    bug,
};

/// Keep an error that is already a member of `Error`; fold anything else
/// into `DriverFailed`.
///
/// Each dialect's `toDriverError` maps its native names first, then calls
/// this. Without the pass-through, a classification the driver already
/// made (`ConnectionFailed` from SQLSTATE `08`, `DeadlockDetected` from
/// `40P01`) was collapsed at the vtable and `classify` answered `.bug`
/// (issue #12).
pub fn asDriverError(err: anyerror) Error {
    const names = @typeInfo(Error).error_set.error_names.?;
    inline for (names) |name| {
        if (err == @field(anyerror, name)) return @errorCast(err);
    }
    return error.DriverFailed;
}

/// Classify an error for the "what now?" decision. `anyerror` because the
/// caller's own error values flow through here too.
pub fn classify(err: anyerror) Class {
    return switch (err) {
        // Capacity: nothing to do with the statement.
        error.ConnectionFailed,
        // `PingFailed` means a connection was lost; `PoolExhausted`/`PoolClosed`
        // mean the pool has nothing to give, and `PoolWaitTimeout` means it had
        // nothing to give within the caller's budget. All answer 503, not 500.
        error.PingFailed,
        error.PoolExhausted,
        error.PoolWaitTimeout,
        error.PoolClosed,
        error.OutOfMemory,
        error.QueryTimeout,
        => .capacity,

        error.DeadlockDetected,
        error.SerializationFailure,
        error.LockTimeout,
        error.TxFailed,
        error.OptimisticLockConflict,
        => .transient,

        error.UniqueViolation,
        error.NotNullViolation,
        error.ForeignKeyViolation,
        => .constraint,

        // A refused / malformed statement — schema drift, bad SQL, wrong bind
        // count. Not `.bug` (the driver did its job) and not `.constraint`
        // (no row was rejected for a constraint): map to 500 so monitors do
        // not read it as "the user typed wrong".
        error.ExecFailed,
        error.QueryFailed,
        error.ParamCountMismatch,
        => .statement,

        error.NotFound,
        => .client,

        else => .bug,
    };
}

/// Whether retrying the same operation could plausibly succeed.
///
/// Broader than a four-name list but deliberately not `classify(…) ==
/// .capacity or .transient`: `OutOfMemory` and `QueryTimeout` are capacity
/// problems for a *status code*, and retrying them usually makes things worse
/// rather than better. The pool's own errors are here because that is the error
/// a consumer most needs to answer "capacity or my bug?" for, and it was
/// reported as not retryable.
/// Whether `err` is a transient conflict or connection failure worth
/// retrying. Takes `anyerror` (like `classify`) so a wider builder or service
/// error set — e.g. `SaveErr` containing hook or validation errors alongside
/// `DeadlockDetected` — compiles without narrowing at the call site.
pub fn isRetryable(err: anyerror) bool {
    return isRetryableAny(err);
}

/// `anyerror`-accepting form of `isRetryable`, used by `retryTx` whose body
/// may surface errors outside `driver.Error`.
fn isRetryableAny(err: anyerror) bool {
    return switch (err) {
        error.DeadlockDetected,
        error.SerializationFailure,
        error.LockTimeout,
        error.TxFailed,
        error.OptimisticLockConflict,
        error.ConnectionFailed,
        error.PingFailed,
        error.PoolExhausted,
        error.PoolWaitTimeout,
        error.PoolClosed,
        => true,
        else => false,
    };
}

/// Backoff policy for `retryTx`.
pub const RetryOpts = struct {
    /// Total attempts, including the first. `1` disables retrying.
    max_attempts: u32 = 3,
    /// Delay before the first retry; doubled on every subsequent retry.
    base_backoff_ms: u32 = 50,
    /// Upper bound for a single retry delay.
    max_backoff_ms: u32 = 1000,
};

/// A single database row exposed for scanning.
///
/// **Every getter that answers a slice *borrows* it.** `getText`, `getBlob` and
/// `columnName` return a view into memory the driver owns, never a copy, so a
/// row value does not stay readable for as long as the `Row` value itself does.
/// The scalar getters (`getBool`, `getInt`, `getFloat`) answer by value and have
/// no lifetime to observe.
///
/// **A text or blob value is guaranteed valid until the next `Rows.next()` on
/// the `Rows` that produced the row, or `Rows.deinit()`, whichever comes
/// first.** That is the intersection of the three drivers, and the only lifetime
/// a portable consumer may build on. Anything that has to outlive its row — a
/// value compared against the previous loop iteration's, a struct field, a
/// return value — must be copied while the row is still current: `textDup` /
/// `blobDup`, or `allocator.dupe` on the slice.
///
/// Each driver keeps the bytes alive for *at least* that long, and two of them
/// keep them longer. The guarantee above is what may be relied on; the extra time
/// is an implementation detail, and leaning on it is how a program works on one
/// dialect and dangles on another:
///
///   * SQLite — `sqlite3_column_text` / `sqlite3_column_blob` answer a pointer
///     into SQLite's per-statement value buffer. SQLite's own documentation
///     invalidates it at the next `sqlite3_step`, `sqlite3_reset` or
///     `sqlite3_finalize` (and at a read that converts the type of that same
///     column), which is exactly the next `next()` / `deinit()`
///     (`sql/sqlite.zig`, `getText` / `getBlob`).
///   * MySQL — the slice points into the per-column buffer that
///     `mysql_stmt_fetch` filled, owned by `MySQLRows` (`sql/mysql.zig`,
///     `textOf`). The buffer's *address* survives until `Rows.deinit()`, but the
///     next fetch overwrites its bytes.
///   * PostgreSQL — `PQgetvalue` answers a pointer into the `PGresult`, which
///     stays valid until `Rows.deinit()` clears it (`sql/postgres.zig`, `textOf`),
///     so a text value really does outlive the next `next()` there. **A `bytea`
///     column is the exception**: it is decoded into a per-column buffer of this
///     driver's own, and reading that same column again overwrites the bytes an
///     earlier read of it handed back. The address does not move; the value does.
///
/// `columnName` is the different case: it reads the statement's metadata, not the
/// row, and no fetch overwrites it. It is therefore good for as long as the
/// `Rows` object lives — MySQL's `MYSQL_FIELD` array and PostgreSQL's `PQfname`
/// both live in the result the driver frees in `deinit`. SQLite's C API is
/// narrower: a later `sqlite3_column_name` for the *same* column may invalidate an
/// earlier pointer, so a SQLite name is reliably valid only until the next such
/// call (fetching rows does not invalidate it).
/// Storage/wire type category of a column in the current row, returned by
/// `Row.columnType`.
///
/// Mirrors the scalar getters on `Row` (`getBool`, `getInt`, `getFloat`,
/// `getText`, `getBlob`, `isNull`) plus `.unknown` for custom drivers/mocks
/// that leave `Row.VTable.columnType` unset (`null`), for out-of-range column
/// indices, or for vendor-specific wire types outside these categories.
pub const ColumnType = enum {
    unknown,
    null,
    bool,
    int,
    float,
    text,
    blob,
};

pub const Row = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        columnCount: *const fn (ptr: *anyopaque) usize,
        /// Name of column `index`, from the statement's metadata. Borrowed;
        /// see the lifetime contract on `Row` (a fetch does not overwrite a
        /// name, so it lasts as long as the `Rows` object).
        columnName: *const fn (ptr: *anyopaque, index: usize) []const u8,
        getBool: *const fn (ptr: *anyopaque, index: usize) ?bool,
        getInt: *const fn (ptr: *anyopaque, index: usize) ?i64,
        getFloat: *const fn (ptr: *anyopaque, index: usize) ?f64,
        /// Column `index` as text. Borrowed: valid only until the next
        /// `Rows.next()` / `Rows.deinit()` — see the lifetime contract on `Row`.
        getText: *const fn (ptr: *anyopaque, index: usize) ?[]const u8,
        /// Column `index` as bytes; same borrow and lifetime as `getText`.
        getBlob: *const fn (ptr: *anyopaque, index: usize) ?[]const u8,
        isNull: *const fn (ptr: *anyopaque, index: usize) bool,
        /// Optional hook reporting the storage/wire type category of column
        /// `index` in the current row. Left `null` by mocks and custom drivers
        /// that do not need dynamic column typing; `Row.columnType` returns
        /// `.unknown` when unset.
        columnType: ?*const fn (ptr: *anyopaque, index: usize) ColumnType = null,
    };

    pub fn columnCount(self: Row) usize {
        return self.vtable.columnCount(self.ptr);
    }

    /// The column's name, from the statement's metadata rather than from the
    /// row. Borrowed — see the lifetime contract on `Row`; a fetch does not
    /// overwrite a name, so it stays valid for as long as the `Rows` object.
    pub fn columnName(self: Row, index: usize) []const u8 {
        return self.vtable.columnName(self.ptr, index);
    }

    /// Storage/wire type category of column `index` in the current row.
    ///
    /// Built-in drivers return `.null` when the cell is SQL `NULL`, and
    /// `.unknown` when `index` is out of bounds or the wire type is not one of
    /// the scalar categories. Drivers or mocks that omit `VTable.columnType`
    /// always answer `.unknown`.
    pub fn columnType(self: Row, index: usize) ColumnType {
        if (self.vtable.columnType) |f| return f(self.ptr, index);
        return .unknown;
    }

    pub fn getBool(self: Row, index: usize) ?bool {
        return self.vtable.getBool(self.ptr, index);
    }

    pub fn getInt(self: Row, index: usize) ?i64 {
        return self.vtable.getInt(self.ptr, index);
    }

    pub fn getFloat(self: Row, index: usize) ?f64 {
        return self.vtable.getFloat(self.ptr, index);
    }

    /// The column's value as text. **Borrowed** — valid only until the next
    /// `Rows.next()` on the producing `Rows`, or its `deinit()`; see the
    /// lifetime contract on `Row`. Use `textDup` to keep it past the row.
    pub fn getText(self: Row, index: usize) ?[]const u8 {
        return self.vtable.getText(self.ptr, index);
    }

    /// The column's value as bytes; same borrow and lifetime as `getText` (see
    /// the contract on `Row`). Use `blobDup` to keep it past the row.
    pub fn getBlob(self: Row, index: usize) ?[]const u8 {
        return self.vtable.getBlob(self.ptr, index);
    }

    pub fn isNull(self: Row, index: usize) bool {
        return self.vtable.isNull(self.ptr, index);
    }

    /// Look up a column's zero-based index by name (e.g. a `SelectExpr`
    /// alias). Returns null when no column carries that name.
    pub fn columnIndex(self: Row, name: []const u8) ?usize {
        var i: usize = 0;
        while (i < self.columnCount()) : (i += 1) {
            if (std.mem.eql(u8, self.columnName(i), name)) return i;
        }
        return null;
    }

    pub const GetError = error{NullColumn};

    /// Error-union variant of `getBool`. Returns `error.NullColumn` when the
    /// column is NULL.
    pub fn tryGetBool(self: Row, index: usize) GetError!bool {
        return self.getBool(index) orelse error.NullColumn;
    }

    /// Error-union variant of `getInt`. Returns `error.NullColumn` when the
    /// column is NULL.
    pub fn tryGetInt(self: Row, index: usize) GetError!i64 {
        return self.getInt(index) orelse error.NullColumn;
    }

    /// Error-union variant of `getFloat`. Returns `error.NullColumn` when the
    /// column is NULL.
    pub fn tryGetFloat(self: Row, index: usize) GetError!f64 {
        return self.getFloat(index) orelse error.NullColumn;
    }

    /// Error-union variant of `getText`. Returns `error.NullColumn` when the
    /// column is NULL.
    pub fn tryGetText(self: Row, index: usize) GetError![]const u8 {
        return self.getText(index) orelse error.NullColumn;
    }

    /// Error-union variant of `getBlob`. Returns `error.NullColumn` when the
    /// column is NULL.
    pub fn tryGetBlob(self: Row, index: usize) GetError![]const u8 {
        return self.getBlob(index) orelse error.NullColumn;
    }

    /// Owned copy of `getText(index)`, for a value that has to outlive the row
    /// it came from (`getText` borrows a slice the driver may reuse or free at
    /// the next `Rows.next()` — see the lifetime contract on `Row`).
    ///
    /// Returns `null` when the column is NULL, exactly as `getText` does, and
    /// `error.OutOfMemory` when the copy cannot be allocated. The returned bytes
    /// are **owned by the caller**: release them with `allocator.free`.
    pub fn textDup(self: Row, allocator: std.mem.Allocator, index: usize) error{OutOfMemory}!?[]const u8 {
        const text = self.getText(index) orelse return null;
        return try allocator.dupe(u8, text);
    }

    /// Owned copy of `getBlob(index)` — `textDup`'s byte-slice twin, with the
    /// same NULL semantics, the same `error.OutOfMemory`, and the same caller
    /// ownership of the returned bytes.
    pub fn blobDup(self: Row, allocator: std.mem.Allocator, index: usize) error{OutOfMemory}!?[]const u8 {
        const blob = self.getBlob(index) orelse return null;
        return try allocator.dupe(u8, blob);
    }
};

/// Iterator over query results.
pub const Rows = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        next: *const fn (ptr: *anyopaque) ?Row,
        deinit: *const fn (ptr: *anyopaque) void,
        /// Optional accessor for per-iteration errors that are not reported
        /// through `next()` returning a Row (e.g. MySQL fetch/truncation).
        nextError: ?*const fn (ptr: *anyopaque) ?Error = null,
    };

    /// Advance to the next row, or null at the end of the result set. Check
    /// `nextError` after a null to tell a finished iteration from a driver
    /// failure.
    ///
    /// The returned `Row`'s slice getters (`getText` / `getBlob`) borrow the
    /// driver's row buffer, and **that borrow expires at the next `next()` or at
    /// `deinit()`** — see the lifetime contract on `Row`. Read (or `textDup` /
    /// `blobDup`) a row's values before advancing past it.
    pub fn next(self: Rows) ?Row {
        return self.vtable.next(self.ptr);
    }

    pub fn deinit(self: Rows) void {
        self.vtable.deinit(self.ptr);
    }

    /// Returns the last per-iteration error, if the driver exposes one.
    /// Call after `next()` returns null to distinguish EOF from fetch failures.
    pub fn nextError(self: Rows) ?Error {
        const f = self.vtable.nextError orelse return null;
        return f(self.ptr);
    }
};

/// Read a clock into nanoseconds, or null when the syscall fails.
fn readClockNs(clock: std.c.CLOCK) ?i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(clock, &ts) != 0) return null;
    return @as(i64, ts.sec) * std.time.ns_per_s + @as(i64, ts.nsec);
}

pub fn monotonicNs() i64 {
    if (readClockNs(std.c.CLOCK.MONOTONIC)) |ns| return ns;
    // CLOCK_MONOTONIC is always available on the platforms this library
    // targets, but a hard `unreachable` here would be undefined behaviour in
    // ReleaseFast and would abort the process in ReleaseSafe. Degrade to the
    // wall clock (non-monotonic, so deadline arithmetic is approximate) and
    // say so rather than trapping.
    zent_log.warn("clock_gettime(CLOCK_MONOTONIC) failed; timing falls back to the wall clock", .{});
    // The wall-clock read is `zent.walltime`'s, so its syscall and its failure
    // answer (0, with a warn) have one implementation for the library instead
    // of one per caller.
    return walltime.nowNanos();
}

/// Per-request statement accounting carried on an `ExecutionContext`.
///
/// Attach one to a request and every statement that goes through a pooled
/// driver (`pool.asDriver()`, `lease.asDriver()`, transactions begun with
/// `beginTxCtx`) updates it in place — the caller reads the totals once the
/// request has finished. Counters are plain integers: one `QueryStats` belongs
/// to one request thread (a shared instance from several threads needs the
/// caller's own synchronization).
///
/// ```zig
/// var stats: zent.sql_driver.QueryStats = .{};
/// ctx.stats = &stats;
/// // ... run the request ...
/// emit("zent_queries_per_request", stats.statementCount());
/// ```
///
/// `queries` / `execs` count driver `query` / `exec` calls (plus statements run
/// through a pooled transaction), `query_us` is the time spent inside those
/// driver calls, and `wait_us` is the time spent waiting for a pooled
/// connection. Row iteration after a `query` returns is not included in
/// `query_us` (streaming drivers such as SQLite step rows on `next()`).
pub const QueryStats = struct {
    /// `query()` calls executed through the instrumentation point.
    queries: usize = 0,
    /// `exec()` calls executed through the instrumentation point.
    execs: usize = 0,
    /// Time spent inside driver query/exec calls, in microseconds.
    query_us: u64 = 0,
    /// Time spent waiting to borrow a pooled connection, in microseconds.
    wait_us: u64 = 0,
    /// Transactions started (`BEGIN`, including savepoint-free `beginTxCtx`).
    tx_begin: usize = 0,
    /// Transactions committed successfully.
    tx_commit: usize = 0,
    /// Transactions rolled back.
    tx_rollback: usize = 0,

    /// Statements issued so far: `queries + execs`.
    pub fn statementCount(self: *const QueryStats) usize {
        return self.queries + self.execs;
    }

    /// Reset every counter to zero, e.g. to reuse one struct for the next
    /// request on a worker thread.
    pub fn reset(self: *QueryStats) void {
        self.* = .{};
    }
};

/// Execution context carried by driver operations.
///
/// Holds an absolute monotonic deadline (drivers may use it to bound waiting
/// for locks, network I/O, or query execution time) and optional per-request
/// `stats` that a pooled driver updates as statements run.
pub const ExecutionContext = struct {
    deadline_ns: ?i64 = null,
    /// Optional statement accounting updated by the pooled driver. See
    /// `QueryStats`.
    stats: ?*QueryStats = null,

    pub fn remainingMs(self: ExecutionContext) ?u32 {
        const d = self.deadline_ns orelse return null;
        const now = monotonicNs();
        if (now >= d) return 0;
        const remaining = @as(u64, @intCast(d - now)) / std.time.ns_per_ms;
        return if (remaining > std.math.maxInt(u32)) std.math.maxInt(u32) else @intCast(remaining);
    }
};

test "ExecutionContext.remainingMs around deadline" {
    const past = monotonicNs() - 1_000_000;
    const ctx_past = ExecutionContext{ .deadline_ns = past };
    try std.testing.expectEqual(@as(?u32, 0), ctx_past.remainingMs());

    const future = monotonicNs() + 10 * std.time.ns_per_ms;
    const ctx_future = ExecutionContext{ .deadline_ns = future };
    const remaining = ctx_future.remainingMs().?;
    try std.testing.expect(remaining <= 10);

    const ctx_null = ExecutionContext{ .deadline_ns = null };
    try std.testing.expectEqual(@as(?u32, null), ctx_null.remainingMs());
}

/// Transaction handle.
///
/// The caller MUST call `deinit` exactly once, regardless of whether
/// `commit` or `rollback` was used. After deinit, the handle is invalid.
pub const Tx = struct {
    inner: Driver,
    commitFn: *const fn (ptr: *anyopaque) Error!void,
    rollbackFn: *const fn (ptr: *anyopaque) Error!void,
    deinitFn: *const fn (ptr: *anyopaque) void,
    ptr: *anyopaque,
    savepointFn: ?*const fn (ptr: *anyopaque, name: []const u8) Error!void = null,
    savepointRollbackFn: ?*const fn (ptr: *anyopaque, name: []const u8) Error!void = null,
    savepointReleaseFn: ?*const fn (ptr: *anyopaque, name: []const u8) Error!void = null,

    pub fn commit(self: Tx) !void {
        return self.commitFn(self.ptr);
    }

    pub fn rollback(self: Tx) !void {
        return self.rollbackFn(self.ptr);
    }

    pub fn deinit(self: Tx) void {
        self.deinitFn(self.ptr);
    }

    pub fn savepoint(self: Tx, name: []const u8) !void {
        if (self.savepointFn) |f| return f(self.ptr, name);
        return error.SavepointUnsupported;
    }

    pub fn savepointRollback(self: Tx, name: []const u8) !void {
        if (self.savepointRollbackFn) |f| return f(self.ptr, name);
        return error.SavepointUnsupported;
    }

    pub fn savepointRelease(self: Tx, name: []const u8) !void {
        if (self.savepointReleaseFn) |f| return f(self.ptr, name);
        return error.SavepointUnsupported;
    }

    pub fn exec(self: Tx, sql: []const u8, args: []const Value) !Result {
        return self.inner.exec(sql, args);
    }

    pub fn query(self: Tx, sql: []const u8, args: []const Value) !Rows {
        return self.inner.query(sql, args);
    }

    pub fn execCtx(self: Tx, ctx: ?*const ExecutionContext, sql: []const u8, args: []const Value) !Result {
        return self.inner.execCtx(ctx, sql, args);
    }

    pub fn queryCtx(self: Tx, ctx: ?*const ExecutionContext, sql: []const u8, args: []const Value) !Rows {
        return self.inner.queryCtx(ctx, sql, args);
    }
};

/// Database driver abstraction.
///
/// **Placeholders are the dialect's own, not a portable `?`.** Everything zent
/// builds through a `Builder` is translated as it is built (`Builder.arg` →
/// `Dialect.placeholder`), so a fluent query is correct by construction; the
/// two methods below take the statement as written, which means `$1, $2, …` on
/// PostgreSQL and `?` on SQLite and MySQL. A raw statement written in the
/// `?` style and handed to a PostgreSQL driver is *sent as written* and the
/// server answers `syntax error at or near "..."` — translate it with
/// `sql_dialect.translatePlaceholdersAlloc(.postgres, allocator, sql)` first.
/// This is the one contract difference a consumer porting raw SQL from MySQL to
/// PostgreSQL has to act on, so it is stated here rather than discovered from
/// the server's error text.
pub const Driver = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        exec: *const fn (ptr: *anyopaque, ctx: ?*const ExecutionContext, query: []const u8, args: []const Value) Error!Result,
        query: *const fn (ptr: *anyopaque, ctx: ?*const ExecutionContext, query: []const u8, args: []const Value) Error!Rows,
        /// Optional: prepare `sql` with `args` and discard it, reporting what
        /// the server thought. **Never executes the statement** — a driver that
        /// implements this must stop after prepare (sqlite3_prepare_v2 with no
        /// step, PQprepare with no Bind, mysql_stmt_prepare with no execute).
        ///
        /// A statement that does not prepare is not an error of the call: the
        /// channel worked and the answer is "this statement is broken". The
        /// error union is for the check itself failing (a dead connection, OOM).
        ///
        /// A driver that leaves this null has `Driver.prepareCheck` report
        /// `CheckReport.Kind.unsupported`, which is the honest answer for a
        /// driver with no prepare channel of its own.
        prepareCheck: ?*const fn (ptr: *anyopaque, allocator: std.mem.Allocator, sql: []const u8, args: []const Value, out: *CheckReport) Error!void = null,
        beginTx: *const fn (ptr: *anyopaque) Error!Tx,
        /// Optional deadline-carrying variant of `beginTx`.
        ///
        /// Acquiring a transaction is not free: behind a pool it waits for a
        /// connection, and that wait is where a request-scoped budget belongs
        /// (a fiber per request cannot spend its whole budget queued behind one
        /// saturated pool). A driver that has nothing to bound leaves this null
        /// and `Driver.beginTxCtx` falls back to `beginTx`; there is no way to
        /// report that the deadline was ignored, so a driver that keeps it null
        /// is saying its `beginTx` never blocks.
        beginTxCtx: ?*const fn (ptr: *anyopaque, ctx: ?*const ExecutionContext) Error!Tx = null,
        close: *const fn (ptr: *anyopaque) void,
        dialect: *const fn (ptr: *anyopaque) Dialect,
        ping: *const fn (ptr: *anyopaque) Error!void,
        /// Returns true if the connection currently has an active transaction.
        inTransaction: *const fn (ptr: *anyopaque) bool,
        beginSavepoint: *const fn (ptr: *anyopaque, name: []const u8) Error!Tx,
    };

    pub fn exec(self: Driver, query_sql: []const u8, args: []const Value) !Result {
        return self.vtable.exec(self.ptr, null, query_sql, args);
    }

    pub fn query(self: Driver, query_sql: []const u8, args: []const Value) !Rows {
        return self.vtable.query(self.ptr, null, query_sql, args);
    }

    /// Prepare `sql` with `args` and discard it — see `VTable.prepareCheck`.
    ///
    /// A driver without a prepare hook fills `out` with
    /// `CheckReport.Kind.unsupported` rather than failing, so a caller that
    /// walks a list of statements gets an answer per statement instead of an
    /// exception.
    pub fn prepareCheck(self: Driver, allocator: std.mem.Allocator, query_sql: []const u8, args: []const Value, out: *CheckReport) Error!void {
        const f = self.vtable.prepareCheck orelse {
            out.* = .{ .kind = .unsupported };
            return;
        };
        return f(self.ptr, allocator, query_sql, args, out);
    }

    /// Execute an `OwnedQuery` built by `Builder.takeQuery` /
    /// `Selector.takeQuery`. The query stays owned by the caller — `deinit`
    /// it after the returned `Rows` are consumed.
    pub fn queryOwned(self: Driver, q: OwnedQuery) !Rows {
        return self.vtable.query(self.ptr, null, q.sql, q.args);
    }

    pub fn execCtx(self: Driver, ctx: ?*const ExecutionContext, query_sql: []const u8, args: []const Value) !Result {
        return self.vtable.exec(self.ptr, ctx, query_sql, args);
    }

    pub fn queryCtx(self: Driver, ctx: ?*const ExecutionContext, query_sql: []const u8, args: []const Value) !Rows {
        return self.vtable.query(self.ptr, ctx, query_sql, args);
    }

    pub fn beginTx(self: Driver) !Tx {
        return self.vtable.beginTx(self.ptr);
    }

    /// `beginTx` with a deadline the driver may use to bound acquiring the
    /// transaction (a pooled driver bounds its wait for a connection with it).
    /// Falls back to `beginTx` when the driver does not implement the
    /// ctx-carrying entry point.
    pub fn beginTxCtx(self: Driver, ctx: ?*const ExecutionContext) !Tx {
        if (self.vtable.beginTxCtx) |f| return f(self.ptr, ctx);
        return self.vtable.beginTx(self.ptr);
    }

    pub fn close(self: Driver) void {
        self.vtable.close(self.ptr);
    }

    pub fn dialect(self: Driver) Dialect {
        return self.vtable.dialect(self.ptr);
    }

    pub fn ping(self: Driver) !void {
        return self.vtable.ping(self.ptr);
    }

    pub fn inTransaction(self: Driver) bool {
        return self.vtable.inTransaction(self.ptr);
    }

    pub fn beginSavepoint(self: Driver, name: []const u8) !Tx {
        return self.vtable.beginSavepoint(self.ptr, name);
    }
};

fn sleepBackoffMs(ms: u64) void {
    if (ms == 0) return;
    var req = std.c.timespec{
        .sec = @intCast(ms / std.time.ms_per_s),
        .nsec = @intCast((ms % std.time.ms_per_s) * std.time.ns_per_ms),
    };
    _ = std.c.nanosleep(&req, null);
}

var backoff_jitter_seq: std.atomic.Value(u64) = .init(1);

fn backoffDelay(attempt: u32, opts: RetryOpts) u64 {
    const cap: u64 = opts.max_backoff_ms;
    var delay: u64 = @min(@as(u64, opts.base_backoff_ms), cap);
    var i: u32 = 1;
    while (i < attempt) : (i += 1) {
        delay = @min(delay *| 2, cap);
    }
    return equalJitter(delay);
}

/// Equal jitter: a delay of `d` becomes a value in `[d/2, d]`. Zero stays
/// zero so tests (and a caller that disables backoff) do not sleep. Spreading
/// retries keeps a stampede of deadlocks from lining up on the same wake-up.
fn equalJitter(delay: u64) u64 {
    if (delay <= 1) return delay;
    const half = delay / 2;
    const span = delay - half + 1;
    const seq = backoff_jitter_seq.fetchAdd(1, .monotonic);
    const mix = @as(u64, @bitCast(walltime.nowMicros())) ^ (seq *% 0x9E3779B97F4A7C15);
    return half + (mix % span);
}

/// Run `body` inside a transaction, replaying the WHOLE transaction when an
/// attempt fails with a retryable error (`isRetryable`).
///
/// Retrying a single statement is not enough: PostgreSQL's 40001/40P01 and
/// MySQL's 1205/1213 abort the transaction, so every statement issued after
/// the failure is rejected until the transaction is rolled back. `retryTx`
/// therefore opens a fresh transaction per attempt.
///
/// `body` is invoked as `body(ctx, tx)` and runs statements through
/// `tx.exec` / `tx.query`; it must NOT call `tx.commit` / `tx.rollback` /
/// `tx.deinit` itself — the helper owns the transaction lifecycle. On success
/// the transaction is committed; on failure it is rolled back. `Tx.deinit` is
/// called exactly once per attempt (the driver contract), including attempts
/// that fail and attempts that are retried. Between retryable attempts the
/// helper sleeps with exponential backoff derived from `opts`.
///
/// Example:
///     fn transfer(ctx: *Ctx, tx: driver.Tx) anyerror!void {
///         _ = try tx.exec("UPDATE account SET bal = bal - 1 WHERE id = $1", &.{...});
///     }
///     try driver.retryTx(d, &ctx, transfer, .{ .max_attempts = 5 });
pub fn retryTx(d: Driver, ctx: anytype, body: anytype, opts: RetryOpts) anyerror!void {
    return retryTxCtx(d, null, ctx, body, opts);
}

/// Like `retryTx`, with an optional `driver.ExecutionContext` passed to the
/// driver's ctx-carrying `beginTxCtx`. A deadline bounds waiting for a pooled
/// connection (and is forwarded to drivers that implement `beginTxCtx`), and a
/// `QueryStats` pointer on the context receives the transaction counters
/// across attempts (including retries) — the same accounting as
/// `ConnPool.beginTxCtx`.
pub fn retryTxCtx(d: Driver, exec_ctx: ?*const ExecutionContext, ctx: anytype, body: anytype, opts: RetryOpts) anyerror!void {
    var attempt: u32 = 0;
    while (true) {
        attempt += 1;
        const tx = (if (exec_ctx) |ec| d.beginTxCtx(ec) else d.beginTx()) catch |err| {
            if (isRetryableAny(err) and attempt < opts.max_attempts) {
                sleepBackoffMs(backoffDelay(attempt, opts));
                continue;
            }
            return err;
        };

        if (body(ctx, tx)) |_| {
            tx.commit() catch |err| {
                // A failed commit still requires exactly one deinit.
                // Best-effort undo: the commit error is what the caller sees,
                // but a stuck transaction must not be silent (same stance as
                // migration savepoints / `crud_helpers.withTx`).
                tx.rollback() catch |rb_err| {
                    zent_log.warn(
                        "zent: retryTx rollback failed after a rejected commit ({s}) ({s}); the transaction may still be open on the connection",
                        .{ @errorName(err), @errorName(rb_err) },
                    );
                };
                tx.deinit();
                if (isRetryableAny(err) and attempt < opts.max_attempts) {
                    sleepBackoffMs(backoffDelay(attempt, opts));
                    continue;
                }
                return err;
            };
            tx.deinit();
            return;
        } else |err| {
            tx.rollback() catch |rb_err| {
                zent_log.warn(
                    "zent: retryTx rollback failed after the body returned '{s}' ({s}); the transaction may still be open on the connection",
                    .{ @errorName(err), @errorName(rb_err) },
                );
            };
            tx.deinit();
            if (isRetryableAny(err) and attempt < opts.max_attempts) {
                sleepBackoffMs(backoffDelay(attempt, opts));
                continue;
            }
            return err;
        }
    }
}

const MockTxState = struct {
    begin_calls: u32 = 0,
    begin_ctx_calls: u32 = 0,
    commit_calls: u32 = 0,
    rollback_calls: u32 = 0,
    deinit_calls: u32 = 0,
    body_calls: u32 = 0,
    fail_times: u32 = 0,
    fail_with: anyerror = error.DeadlockDetected,
};

fn mockExec(_: *anyopaque, _: ?*const ExecutionContext, _: []const u8, _: []const Value) Error!Result {
    return .{ .rows_affected = 0, .last_insert_id = null };
}

fn mockQuery(_: *anyopaque, _: ?*const ExecutionContext, _: []const u8, _: []const Value) Error!Rows {
    return error.QueryFailed;
}

fn mockCommit(ptr: *anyopaque) Error!void {
    const s: *MockTxState = @ptrCast(@alignCast(ptr));
    s.commit_calls += 1;
}

fn mockRollback(ptr: *anyopaque) Error!void {
    const s: *MockTxState = @ptrCast(@alignCast(ptr));
    s.rollback_calls += 1;
}

fn mockTxDeinit(ptr: *anyopaque) void {
    const s: *MockTxState = @ptrCast(@alignCast(ptr));
    s.deinit_calls += 1;
}

const mock_vtable = Driver.VTable{
    .exec = mockExec,
    .query = mockQuery,
    .beginTx = struct {
        fn f(ptr: *anyopaque) Error!Tx {
            const s: *MockTxState = @ptrCast(@alignCast(ptr));
            s.begin_calls += 1;
            return Tx{
                .inner = .{ .ptr = ptr, .vtable = &mock_vtable },
                .commitFn = mockCommit,
                .rollbackFn = mockRollback,
                .deinitFn = mockTxDeinit,
                .ptr = ptr,
            };
        }
    }.f,
    .close = struct {
        fn f(_: *anyopaque) void {}
    }.f,
    .dialect = struct {
        fn f(_: *anyopaque) Dialect {
            return Dialect.sqlite;
        }
    }.f,
    .ping = struct {
        fn f(_: *anyopaque) Error!void {}
    }.f,
    .inTransaction = struct {
        fn f(_: *anyopaque) bool {
            return false;
        }
    }.f,
    .beginSavepoint = struct {
        fn f(_: *anyopaque, _: []const u8) Error!Tx {
            return error.QueryFailed;
        }
    }.f,
};

/// Same mock, but with the optional ctx-carrying `beginTx` hook filled in.
const mock_ctx_vtable: Driver.VTable = blk: {
    var v = mock_vtable;
    v.beginTxCtx = struct {
        fn f(ptr: *anyopaque, ctx: ?*const ExecutionContext) Error!Tx {
            // The deadline has to arrive, not just be accepted: a hook that
            // ignores its ctx would silently disable every request budget.
            if (ctx == null or ctx.?.deadline_ns == null) return error.TxFailed;
            const s: *MockTxState = @ptrCast(@alignCast(ptr));
            s.begin_ctx_calls += 1;
            return Tx{
                .inner = .{ .ptr = ptr, .vtable = &mock_ctx_vtable },
                .commitFn = mockCommit,
                .rollbackFn = mockRollback,
                .deinitFn = mockTxDeinit,
                .ptr = ptr,
            };
        }
    }.f;
    break :blk v;
};

test "beginTxCtx falls back to beginTx, and forwards ctx when a driver has a hook" {
    const ctx = ExecutionContext{ .deadline_ns = monotonicNs() + std.time.ns_per_s };

    // A driver that keeps the optional hook null (every in-tree driver except
    // the pool) must still open a transaction.
    var plain_state = MockTxState{};
    const plain = Driver{ .ptr = &plain_state, .vtable = &mock_vtable };
    const plain_tx = try plain.beginTxCtx(&ctx);
    plain_tx.deinit();
    try std.testing.expectEqual(@as(u32, 1), plain_state.begin_calls);
    try std.testing.expectEqual(@as(u32, 0), plain_state.begin_ctx_calls);

    // With the hook present the deadline travels with the call.
    var ctx_state = MockTxState{};
    const carrying = Driver{ .ptr = &ctx_state, .vtable = &mock_ctx_vtable };
    const ctx_tx = try carrying.beginTxCtx(&ctx);
    ctx_tx.deinit();
    try std.testing.expectEqual(@as(u32, 0), ctx_state.begin_calls);
    try std.testing.expectEqual(@as(u32, 1), ctx_state.begin_ctx_calls);
    try std.testing.expectEqual(@as(u32, 1), ctx_state.deinit_calls);
}

test "isRetryable accepts wider builder or service error sets (#20)" {
    const SaveErr = error{ DeadlockDetected, SerializationFailure, OutOfMemory, CustomHookRejected };
    const f = struct {
        fn run(e: SaveErr) bool {
            return isRetryable(e);
        }
    }.run;
    try std.testing.expect(f(error.DeadlockDetected));
    try std.testing.expect(f(error.SerializationFailure));
    try std.testing.expect(!f(error.CustomHookRejected));
}

test "isRetryable classifies transient errors" {
    try std.testing.expect(isRetryable(error.DeadlockDetected));
    try std.testing.expect(isRetryable(error.SerializationFailure));
    try std.testing.expect(isRetryable(error.LockTimeout));
    try std.testing.expect(isRetryable(error.ConnectionFailed));
    // Non-transient: a duplicate key or a syntax error will fail again.
    try std.testing.expect(!isRetryable(error.UniqueViolation));
    try std.testing.expect(!isRetryable(error.ExecFailed));
    try std.testing.expect(!isRetryable(error.OutOfMemory));
    // The pool's own errors are capacity, and retrying is the right answer to
    // them (the report's consumers had no way to ask this).
    try std.testing.expect(isRetryable(error.PoolExhausted));
    try std.testing.expect(isRetryable(error.PoolWaitTimeout));
    try std.testing.expect(isRetryable(error.PoolClosed));
    try std.testing.expect(isRetryable(error.PingFailed));
    try std.testing.expect(isRetryable(error.TxFailed));
    // `classify` answers the 503-vs-500 question, which is a different one:
    // `OutOfMemory` is capacity for a status code without being retryable.
    try std.testing.expectEqual(Class.capacity, classify(error.PoolExhausted));
    // A budget that ran out is capacity, not a bug: the request is worth
    // retrying, the same way a saturated pool is.
    try std.testing.expectEqual(Class.capacity, classify(error.PoolWaitTimeout));
    try std.testing.expectEqual(Class.capacity, classify(error.ConnectionFailed));
    try std.testing.expectEqual(Class.capacity, classify(error.OutOfMemory));
    try std.testing.expectEqual(Class.transient, classify(error.DeadlockDetected));
    // Constraint vs statement vs client (issue #11): a unique violation is the
    // caller's data (4xx), a bind-count / exec failure is the application's
    // SQL (500), and NotFound stays the 404 arm.
    try std.testing.expectEqual(Class.constraint, classify(error.UniqueViolation));
    try std.testing.expectEqual(Class.constraint, classify(error.NotNullViolation));
    try std.testing.expectEqual(Class.constraint, classify(error.ForeignKeyViolation));
    try std.testing.expectEqual(Class.statement, classify(error.ExecFailed));
    try std.testing.expectEqual(Class.statement, classify(error.QueryFailed));
    try std.testing.expectEqual(Class.statement, classify(error.ParamCountMismatch));
    try std.testing.expect(!isRetryable(error.ParamCountMismatch));
    try std.testing.expectEqual(Class.client, classify(error.NotFound));
    try std.testing.expectEqual(Class.bug, classify(error.PrepareFailed));
    // An error from outside this library (a caller's own) is not ours to
    // classify as anything but a bug.
    try std.testing.expectEqual(Class.bug, classify(error.SomeAppError));
    try std.testing.expectEqual(Class.bug, classify(error.DriverFailed));
    try std.testing.expectEqual(Class.bug, classify(error.ProtocolError));
}

test "asDriverError keeps a classified error and folds the rest" {
    // Issue #12: the vtable wrappers used to collapse anything outside a
    // short native-name list, so ConnectionFailed / DeadlockDetected
    // arrived as DriverFailed and classify answered .bug.
    try std.testing.expectEqual(Error.ConnectionFailed, asDriverError(error.ConnectionFailed));
    try std.testing.expectEqual(Error.DeadlockDetected, asDriverError(error.DeadlockDetected));
    try std.testing.expectEqual(Error.ExecFailed, asDriverError(error.ExecFailed));
    try std.testing.expectEqual(Error.DriverFailed, asDriverError(error.DriverFailed));
    try std.testing.expectEqual(Error.DriverFailed, asDriverError(error.SomeNativeError));
    try std.testing.expectEqual(Class.capacity, classify(asDriverError(error.ConnectionFailed)));
    try std.testing.expect(isRetryable(asDriverError(error.ConnectionFailed)));
    try std.testing.expect(isRetryable(asDriverError(error.DeadlockDetected)));
}

fn bodyFailFirst(state: *MockTxState, tx: Tx) anyerror!void {
    _ = tx;
    state.body_calls += 1;
    if (state.body_calls <= state.fail_times) return state.fail_with;
}

test "retryTxCtx forwards the execution context to beginTxCtx" {
    var state = MockTxState{};
    const ctx = ExecutionContext{ .deadline_ns = monotonicNs() + std.time.ns_per_s };
    const drv = Driver{ .ptr = &state, .vtable = &mock_ctx_vtable };
    try retryTxCtx(drv, &ctx, &state, bodyFailFirst, .{ .max_attempts = 2, .base_backoff_ms = 0, .max_backoff_ms = 0 });
    try std.testing.expectEqual(@as(u32, 0), state.begin_calls);
    try std.testing.expectEqual(@as(u32, 1), state.begin_ctx_calls);
    try std.testing.expectEqual(@as(u32, 1), state.commit_calls);
    try std.testing.expectEqual(@as(u32, 1), state.deinit_calls);
}

test "retryTx replays the whole transaction on a retryable error" {
    var state = MockTxState{ .fail_times = 1, .fail_with = error.DeadlockDetected };
    const drv = Driver{ .ptr = &state, .vtable = &mock_vtable };

    try retryTx(drv, &state, bodyFailFirst, .{ .max_attempts = 3, .base_backoff_ms = 0, .max_backoff_ms = 0 });

    try std.testing.expectEqual(@as(u32, 2), state.body_calls);
    try std.testing.expectEqual(@as(u32, 2), state.begin_calls);
    // First attempt rolled back, second committed.
    try std.testing.expectEqual(@as(u32, 1), state.rollback_calls);
    try std.testing.expectEqual(@as(u32, 1), state.commit_calls);
    // deinit exactly once per attempt (the hard driver contract).
    try std.testing.expectEqual(@as(u32, 2), state.deinit_calls);
}

test "retryTx does not retry a non-retryable error" {
    var state = MockTxState{ .fail_times = 5, .fail_with = error.UniqueViolation };
    const drv = Driver{ .ptr = &state, .vtable = &mock_vtable };

    try std.testing.expectError(
        error.UniqueViolation,
        retryTx(drv, &state, bodyFailFirst, .{ .max_attempts = 3, .base_backoff_ms = 0, .max_backoff_ms = 0 }),
    );

    try std.testing.expectEqual(@as(u32, 1), state.body_calls);
    try std.testing.expectEqual(@as(u32, 1), state.begin_calls);
    try std.testing.expectEqual(@as(u32, 1), state.rollback_calls);
    try std.testing.expectEqual(@as(u32, 0), state.commit_calls);
    try std.testing.expectEqual(@as(u32, 1), state.deinit_calls);
}

test "retryTx backoff jitter stays inside the equal-jitter window" {
    const opts = RetryOpts{ .base_backoff_ms = 40, .max_backoff_ms = 1000 };
    try std.testing.expectEqual(@as(u64, 0), backoffDelay(1, .{ .base_backoff_ms = 0, .max_backoff_ms = 0 }));
    var i: usize = 0;
    var saw_below_cap = false;
    while (i < 48) : (i += 1) {
        const d = backoffDelay(1, opts);
        try std.testing.expect(d >= 20 and d <= 40);
        if (d < 40) saw_below_cap = true;
        const d3 = backoffDelay(3, opts);
        // attempt 3 uncapped delay is 160; jitter lands in [80, 160].
        try std.testing.expect(d3 >= 80 and d3 <= 160);
    }
    try std.testing.expect(saw_below_cap);
}

test "retryTx stops after max_attempts and returns the last error" {
    var state = MockTxState{ .fail_times = 100, .fail_with = error.LockTimeout };
    const drv = Driver{ .ptr = &state, .vtable = &mock_vtable };

    try std.testing.expectError(
        error.LockTimeout,
        retryTx(drv, &state, bodyFailFirst, .{ .max_attempts = 3, .base_backoff_ms = 0, .max_backoff_ms = 0 }),
    );

    try std.testing.expectEqual(@as(u32, 3), state.begin_calls);
    try std.testing.expectEqual(@as(u32, 3), state.deinit_calls);
    try std.testing.expectEqual(@as(u32, 0), state.commit_calls);
}

/// Minimal `Row` over caller-owned buffers, for pinning the borrowed-vs-owned
/// contract (`textDup` / `blobDup`) without a database.
///
/// The slices it hands out point at memory the test still owns and can rewrite —
/// which is what a real driver does to its row buffer between fetches — so a test
/// can show a duplicated value surviving that rewrite while a borrowed one does
/// not.
const MockRow = struct {
    text: ?[]const u8,
    blob: ?[]const u8,

    fn state(ptr: *anyopaque) *MockRow {
        return @ptrCast(@alignCast(ptr));
    }

    fn columnCount(_: *anyopaque) usize {
        return 1;
    }

    fn columnName(_: *anyopaque, _: usize) []const u8 {
        return "col";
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
        return state(ptr).text;
    }

    fn getBlob(ptr: *anyopaque, _: usize) ?[]const u8 {
        return state(ptr).blob;
    }

    fn isNull(_: *anyopaque, _: usize) bool {
        return false;
    }

    const vtable = Row.VTable{
        .columnCount = columnCount,
        .columnName = columnName,
        .getBool = getBool,
        .getInt = getInt,
        .getFloat = getFloat,
        .getText = getText,
        .getBlob = getBlob,
        .isNull = isNull,
    };

    fn row(self: *MockRow) Row {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

test "textDup and blobDup return copies that survive a rewrite of the row buffer" {
    var buf = [_]u8{ 'a', 'b', 'c' };
    var state = MockRow{ .text = buf[0..], .blob = buf[0..] };
    const row = state.row();

    const text = (try row.textDup(std.testing.allocator, 0)).?;
    defer std.testing.allocator.free(text);
    const blob = (try row.blobDup(std.testing.allocator, 0)).?;
    defer std.testing.allocator.free(blob);

    try std.testing.expectEqualStrings("abc", text);
    // Not a view onto the driver's buffer: a different allocation...
    try std.testing.expect(text.ptr != row.getText(0).?.ptr);
    // ...so rewriting the borrowed bytes — what the next fetch does to a row
    // buffer — leaves both copies as they were.
    buf[0] = 'z';
    try std.testing.expectEqualStrings("abc", text);
    try std.testing.expectEqualStrings("abc", blob);
    try std.testing.expectEqualStrings("zbc", row.getText(0).?);
}

test "textDup and blobDup keep NULL as null and allocate nothing" {
    var state = MockRow{ .text = null, .blob = null };
    const row = state.row();

    // A NULL column is the `null` the plain getters answer, not an empty
    // allocation: the failing allocator would turn any attempt to copy the cell
    // into `error.OutOfMemory` instead of the null a caller has nothing to free.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const alloc = failing.allocator();
    try std.testing.expectEqual(@as(?[]const u8, null), try row.textDup(alloc, 0));
    try std.testing.expectEqual(@as(?[]const u8, null), try row.blobDup(alloc, 0));
    try std.testing.expectEqual(@as(usize, 0), failing.allocated_bytes);
}

test "textDup and blobDup unwind cleanly when any single allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var buf = [_]u8{ 'x', 'y' };
            var state = MockRow{ .text = buf[0..], .blob = buf[0..] };
            const row = state.row();

            const text = (try row.textDup(allocator, 0)) orelse return error.MissingValue;
            defer allocator.free(text);
            try std.testing.expectEqualStrings("xy", text);

            const blob = (try row.blobDup(allocator, 0)) orelse return error.MissingValue;
            defer allocator.free(blob);
            try std.testing.expectEqualStrings("xy", blob);
        }
    }.run, .{});
}

test "backoffDelay caps attempt 1 to max_backoff_ms when base exceeds max" {
    const opts = RetryOpts{
        .max_attempts = 4,
        .base_backoff_ms = 500,
        .max_backoff_ms = 100,
    };
    for (1..5) |attempt| {
        const d = backoffDelay(@intCast(attempt), opts);
        try std.testing.expect(d >= 50);
        try std.testing.expect(d <= 100);
    }
    try std.testing.expectEqual(@as(u64, 0), backoffDelay(1, .{ .base_backoff_ms = 500, .max_backoff_ms = 0 }));
}

test "Row.columnType defaults to .unknown when VTable hook is omitted and forwards when provided" {
    // MockRow leaves `.columnType` unset (default null): backwards-compatible.
    var mock = MockRow{ .text = "hi", .blob = null };
    try std.testing.expectEqual(ColumnType.unknown, mock.row().columnType(0));

    const TypedMock = struct {
        types: []const ColumnType,
        fn columnCount(ptr: *anyopaque) usize {
            const self: *const @This() = @ptrCast(@alignCast(ptr));
            return self.types.len;
        }
        fn columnName(_: *anyopaque, _: usize) []const u8 {
            return "c";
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
        fn getText(_: *anyopaque, _: usize) ?[]const u8 {
            return null;
        }
        fn getBlob(_: *anyopaque, _: usize) ?[]const u8 {
            return null;
        }
        fn isNull(_: *anyopaque, _: usize) bool {
            return true;
        }
        fn columnType(ptr: *anyopaque, idx: usize) ColumnType {
            const self: *const @This() = @ptrCast(@alignCast(ptr));
            if (idx >= self.types.len) return .unknown;
            return self.types[idx];
        }
        const vt = Row.VTable{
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
    };

    var typed = TypedMock{ .types = &.{ .null, .bool, .int, .float, .text, .blob } };
    const r = Row{ .ptr = &typed, .vtable = &TypedMock.vt };
    try std.testing.expectEqual(ColumnType.null, r.columnType(0));
    try std.testing.expectEqual(ColumnType.bool, r.columnType(1));
    try std.testing.expectEqual(ColumnType.int, r.columnType(2));
    try std.testing.expectEqual(ColumnType.float, r.columnType(3));
    try std.testing.expectEqual(ColumnType.text, r.columnType(4));
    try std.testing.expectEqual(ColumnType.blob, r.columnType(5));
    try std.testing.expectEqual(ColumnType.unknown, r.columnType(6));
}
