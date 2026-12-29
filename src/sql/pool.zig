//! Generic, mutex-backed database connection pool.
//!
//! The pool is driver-agnostic: `ConnPool(D)` stores instances of driver
//! struct `D` (e.g. `SQLiteDriver`) and exposes the same `driver.Driver`
//! interface via `pool.asDriver()`, so it can be passed to generated clients
//! without code changes.

const std = @import("std");
const assert = std.debug.assert;
const driver = @import("driver.zig");
const Dialect = @import("../base/dialect.zig").Dialect;
const Value = @import("builder.zig").Value;
const zent_log = @import("../base/log.zig");
const walltime = @import("walltime.zig");

/// Current Unix timestamp in seconds. Zig 0.17 removed the timestamp helpers
/// from `std.time`, and the read is `zent.walltime.nowSecs` — one
/// implementation for the library, which answers 0 and warns if the syscall
/// fails. Kept as a same-named seconds-granularity wrapper because the pool's
/// age/idle arithmetic and its tests are written in whole seconds.
fn unixTimestamp() i64 {
    return walltime.nowSecs();
}

/// Errors returned by the connection pool.
pub const Error = error{
    PoolClosed,
    PoolExhausted,
    /// The caller's budget for waiting on a connection ran out (see
    /// `borrowWithTimeout` / `borrowCtx`). Deliberately not `PoolExhausted`:
    /// "the pool is too small" and "this request had only 200 ms to spare" are
    /// different facts, and only the second one is fixed by a shorter query.
    PoolWaitTimeout,
};

/// A mutex-backed connection pool for driver type `D`.
///
/// `D` must provide:
///   - `asDriver(self: *D) driver.Driver`
///   - `close(self: *D) void`
///
/// Construction of `D` instances is supplied by the caller via `Options.connect`.
pub fn ConnPool(comptime D: type) type {
    comptime {
        if (!std.meta.hasFn(D, "asDriver")) {
            @compileError(@typeName(D) ++ " must provide `asDriver()` to be pooled");
        }
        if (!std.meta.hasFn(D, "close")) {
            @compileError(@typeName(D) ++ " must provide `close()` to be pooled");
        }
    }

    return struct {
        const Self = @This();

        /// Factory used to create a new `D` instance.
        pub const ConnectFn = *const fn (allocator: std.mem.Allocator) anyerror!D;

        /// Optional metrics callbacks. Borrow/release/error callbacks run after
        /// the pool mutex is released, so they may safely re-enter the pool
        /// (e.g. read pool state) without deadlocking; slow-query callbacks run
        /// after the driver call. Callbacks should still be fast and
        /// non-blocking to avoid delaying the caller.
        ///
        /// Driver I/O no longer runs under the mutex: the borrow-path health
        /// check, `openConnection`, leak-`ROLLBACK` and session reset on
        /// `release`, and `pingIdleConnections` all drop the lock across the
        /// network round trip. Bookkeeping (list edits, `pending_connects`,
        /// waiter tickets) stays under the mutex; `close()` on a dropped
        /// connection runs only after the entry has been unlinked.
        pub const Metrics = struct {
            /// Called when a connection is successfully borrowed.
            /// `wait_ms` is the total time spent waiting for a connection.
            onBorrow: ?*const fn (ctx: ?*anyopaque, wait_ms: u32) void = null,
            /// Called when a connection is released back to the pool.
            onRelease: ?*const fn (ctx: ?*anyopaque) void = null,
            /// Called when a borrow ends (normal return or max-lifetime
            /// eviction), with how long the caller held the connection in
            /// milliseconds (from borrow to `release`). Same points as
            /// `onRelease`; useful for separating a long-held `Lease` from a
            /// long query (`zent_pool_borrow_hold_ms`).
            onBorrowHold: ?*const fn (ctx: ?*anyopaque, hold_ms: u32) void = null,
            /// Called when a caller starts waiting for an available connection.
            /// Fires at most once per `borrow`, after the pool mutex is
            /// released, and only when `max_wait_ms > 0` actually blocks the
            /// caller.
            onWait: ?*const fn (ctx: ?*anyopaque) void = null,
            /// Called when borrow fails with a pool-level or connection error.
            onError: ?*const fn (ctx: ?*anyopaque, err: anyerror) void = null,
            /// Called after a query or exec reaches the configured slow-query threshold.
            onSlowQuery: ?*const fn (ctx: ?*anyopaque, sql: []const u8, elapsed_ms: u64) void = null,
            /// User context passed to every callback.
            context: ?*anyopaque = null,
        };

        pub const Options = struct {
            /// Initial number of connections opened during `init`.
            min_connections: usize = 1,
            /// Hard upper bound on total connections.
            max_connections: usize = 8,
            /// Run `ping()` before handing out a connection. Default **on**;
            /// set `false` on a fiber / async IO runtime that must not block on
            /// a round trip (rely on `@hasField(D, "dead")` eviction instead),
            /// or on a fast local server where the ping costs more than it saves.
            ///
            /// `asDriver()` borrows per statement, so a request pays this ping
            /// once per statement. Hold a `Lease` for the request to pay it once.
            health_check_on_borrow: bool = true,
            /// Minimum age (milliseconds) between health-check pings for the
            /// same connection when `health_check_on_borrow` is true. 0 = ping
            /// on every borrow (legacy). A positive value pings only when the
            /// connection has not been checked within this many milliseconds —
            /// with a request-scoped `Lease` that removes one round trip per
            /// request on hot paths (measured ~+20% throughput on PostgreSQL).
            health_check_interval_ms: u64 = 0,
            /// Attach the driver's prepared-statement cache when the pool opens
            /// a connection. **On by default** for pooled connections: the same
            /// handle is reused, so a repeated statement skips prepare. Direct
            /// `Driver.open` stays opt-in (`cache` remains null). Capacity is
            /// the driver's comptime 16; this knob only turns the cache on.
            statement_cache: bool = true,
            /// Clear session state before a released connection re-enters the
            /// idle set (temp tables, session GUCs / user variables, leftover
            /// timeouts and advisory locks). **On by default.** A reset that
            /// fails drops the connection instead of handing the next borrower
            /// someone else's session. Skipped when the borrower issued no
            /// statement (`session_dirty` is still false). PostgreSQL resets
            /// session state and evicts cached named statements by default
            /// (see `preserve_prepared_on_reset`); SQLite keeps prepared
            /// statements across the reset; MySQL `mysql_reset_connection`
            /// drops them, so that connection's cache is evicted and the next
            /// statements refill it. Hold a `Lease` (or a transaction) across a
            /// request when MySQL cache hits between statements matter.
            reset_session_on_release: bool = true,
            /// Keep prepared statements cached across the release-path
            /// `resetSession` instead of evicting them. **Off by default**:
            /// PostgreSQL named statements bind relation OIDs to the
            /// `search_path` / temp objects active when prepared, so evicting
            /// on reset prevents a later borrower from resolving against a
            /// previous borrower's schema (or a dropped `TEMP TABLE`). Enable
            /// only when borrowers never change `search_path`, `ROLE` /
            /// `SESSION AUTHORIZATION` or use TEMP objects / DDL on pooled
            /// connections; reset still drops temp objects, resets GUCs and
            /// timeouts, releases advisory locks and restores client_encoding.
            /// PostgreSQL only: SQLite already keeps its cache across reset,
            /// and MySQL's `mysql_reset_connection` deallocates server-side
            /// prepared statements so its cache is always evicted.
            preserve_prepared_on_reset: bool = false,
            /// Factory that opens a new connection. Omit when `connectCtx`
            /// is provided (e.g. a factory closing over runtime config).
            connect: ?ConnectFn = null,
            /// Optional context + factory pair: lets the connect factory close
            /// over runtime configuration (e.g. a file path) instead of
            /// relying on globals. When set, `connectCtx` wins over `connect`.
            connect_ctx: ?*anyopaque = null,
            connectCtx: ?*const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror!D = null,
            /// I/O abstraction used for blocking synchronization. When omitted, the pool
            /// creates and owns a thread-safe `std.Io.Threaded` instance. Applications that
            /// want to share an `Io` across multiple pools or use a custom implementation
            /// can provide an explicit `std.Io` here.
            io: ?std.Io = null,
            /// Total time budget in milliseconds that a single `borrow` may
            /// spend waiting for a connection once the pool is exhausted. It is
            /// an **upper bound**: when the budget is used up, `borrow` returns
            /// `error.PoolWaitTimeout` without the extra
            /// `max_retries` + `retry_backoff_ms` attempts, which used to make
            /// the documented budget overshoot by their sum.
            ///
            /// When non-zero, a borrower blocks on the pool condition variable
            /// instead of polling **while waiting can be served** — the pool at
            /// its ceiling with every connection lent out — and is woken as soon
            /// as a connection is released. With room below the ceiling the
            /// attempt is retried on the `max_retries` / `retry_backoff_ms` path
            /// rather than parked on a wake-up nobody can send (see `borrow` for
            /// the waiting/fairness contract).
            /// `borrowWithTimeout` / `borrowCtx` cap this per call: their own
            /// budget can only shorten the wait, never extend it.
            ///
            /// Zero (the default) means non-blocking: no waiting happens, and a
            /// failed attempt is retried `max_retries` times before it reports
            /// why — `error.PoolExhausted` when the pool sat at its ceiling with
            /// everything lent out, the connection error itself otherwise (a
            /// health check that failed, a refused connect). A
            /// `borrowWithTimeout` cannot turn a non-blocking pool back into a
            /// blocking one.
            max_wait_ms: u32 = 0,
            /// Elapsed time in milliseconds at which a pooled query/exec is
            /// reported through `Metrics.onSlowQuery`. Zero disables reporting.
            /// Applies to every handle the pool hands out: `asDriver()`,
            /// `Lease.asDriver()` and statements inside pooled transactions.
            slow_query_threshold_ms: u32 = 0,
            /// Max retry attempts for borrowing a connection. 0 = no retry.
            max_retries: u32 = 3,
            /// Retry backoff base in milliseconds.
            retry_backoff_ms: u32 = 100,
            /// Max idle time for a connection in seconds. 0 = permanent.
            max_idle_secs: u32 = 300,
            /// Max total lifetime for a connection in seconds. 0 = permanent.
            max_lifetime_secs: u32 = 3600,
            /// Optional metrics callbacks.
            metrics: Metrics = .{},
            /// Optional per-query timeout in milliseconds. When set and a builder
            /// does not provide its own deadline, the pool computes an absolute
            /// deadline before invoking the underlying driver. The deadline
            /// covers waiting for a connection too: a statement that spends its
            /// whole budget queued behind a saturated pool fails with
            /// `error.PoolWaitTimeout` instead of running with no time left.
            query_timeout_ms: ?u32 = null,

            /// Production starting point: brief queue on saturation, ping on
            /// borrow, idle/lifetime caps. Overlay `connect` / `connectCtx` /
            /// `metrics`, and size `max_connections` so
            /// `instances × max_connections` fits the server. The zero default
            /// for `max_wait_ms` is deliberate for low-latency fail-fast; most
            /// request-serving apps want this overlay (or at least a non-zero
            /// `max_wait_ms`) — see `docs/BEST_PRACTICES.md` §5f and issue #6.
            pub fn productionRecommended() Options {
                return .{
                    .min_connections = 4,
                    .max_connections = 16,
                    .max_wait_ms = 2_000,
                    .health_check_on_borrow = true,
                    // One borrow per request (Lease) no longer needs a ping
                    // round trip on every request; a connection checked within
                    // the last 5s is handed out without one. Set 0 to restore
                    // ping-every-borrow, or tune per deployment.
                    .health_check_interval_ms = 5_000,
                    .max_idle_secs = 300,
                    .max_lifetime_secs = 3_600,
                    .max_retries = 3,
                    .retry_backoff_ms = 100,
                    .statement_cache = true,
                    .reset_session_on_release = true,
                };
            }

            /// Return a copy of `self` with every field present on `patch`
            /// overwritten. `patch` is an anonymous struct (or another
            /// `Options`) — typically the few knobs an env loader sets after
            /// `productionRecommended()` (issue #8). Does not read the
            /// environment; does not resize a live pool.
            pub fn with(self: Options, patch: anytype) Options {
                var out = self;
                inline for (@typeInfo(@TypeOf(patch)).@"struct".field_names) |name| {
                    @field(out, name) = @field(patch, name);
                }
                return out;
            }
        };

        /// Cumulative prepared-statement cache counters for the pool.
        ///
        /// `Stats.cache_*` reports live connections plus the counters retired
        /// with closed connections: a driver's cache dies with its connection,
        /// so summing only live connections would make the exported Prometheus
        /// `*_total` counters go *backwards* whenever a connection is reaped,
        /// evicted by max lifetime, or dropped as dead.
        const CacheTotals = struct {
            hits: usize = 0,
            misses: usize = 0,
            taken_misses: usize = 0,
            prepares: usize = 0,
            evictions: usize = 0,
            invalidations: usize = 0,
            oversized_bypass: usize = 0,
            uncached_inserts: usize = 0,
            returned: usize = 0,
            stale_returns: usize = 0,
            released_uncached: usize = 0,

            fn add(self: *CacheTotals, other: anytype) void {
                const T = @TypeOf(other);
                self.hits += other.hits;
                self.misses += other.misses;
                self.taken_misses += other.taken_misses;
                self.prepares += other.prepares;
                self.evictions += other.evictions;
                self.invalidations += other.invalidations;
                self.oversized_bypass += if (comptime @hasField(T, "oversized_bypass")) other.oversized_bypass else 0;
                self.uncached_inserts += if (comptime @hasField(T, "uncached_inserts")) other.uncached_inserts else 0;
                self.returned += if (comptime @hasField(T, "returned")) other.returned else 0;
                self.stale_returns += if (comptime @hasField(T, "stale_returns")) other.stale_returns else 0;
                self.released_uncached += if (comptime @hasField(T, "released_uncached")) other.released_uncached else 0;
            }
        };

        /// A pooled connection entry wrapping the driver with bookkeeping metadata.
        pub const PooledEntry = struct {
            /// The actual driver instance.
            conn: D,
            /// Unix timestamp when this entry was created.
            created_at: i64,
            /// Unix timestamp when the connection was last released to the pool,
            /// or null when currently borrowed.
            idle_since: ?i64,
            /// Unix timestamp when the connection was taken out of the pool, or
            /// null when it is idle. `idle_since` says the same thing from the
            /// other side; both are kept because "how long has this been lent
            /// out" is the number a stuck consumer needs (see
            /// `Stats.oldest_borrow_ms` and the exhaustion warning), and
            /// deriving it from a null would mean reading the clock at every
            /// status call.
            borrowed_at: ?i64,
            /// Monotonic timestamp (ns) of the borrower hand-off, for the
            /// borrow-hold histogram. Paired with `borrowed_at`; 0 while idle.
            borrowed_mono_ns: i64 = 0,
            /// Wall-clock seconds of the last successful health-check ping.
            /// Only consulted when `Options.health_check_interval_ms > 0`.
            last_health_check_at: i64 = 0,
        };

        allocator: std.mem.Allocator,
        options: Options,
        dialect: Dialect,
        io: std.Io,
        mutex: std.Io.Mutex = .init,
        cond: std.Io.Condition = .init,
        all: std.ArrayListUnmanaged(*PooledEntry) = .empty,
        available: std.ArrayListUnmanaged(*PooledEntry) = .empty,
        /// Connections this pool has *reserved* a slot for and is opening right
        /// now. Counted with `all.len` against `max_connections`, which is what
        /// keeps the ceiling a ceiling without holding the mutex across the
        /// handshake — a slow or hung `openConnection` used to freeze every
        /// other borrower (and every `release`, which is why a request that had
        /// already committed could hang before rendering its response).
        pending_connects: u32 = 0,
        closed: bool = false,
        /// Source of waiter tickets, handed out under `mutex`. See `borrow`.
        next_ticket: u64 = 0,
        /// Tickets of the borrowers currently blocked on `cond`, in ascending
        /// arrival order (tickets are assigned under the mutex, so appends stay
        /// sorted). Best-effort fairness bookkeeping only — see `borrow`.
        wait_tickets: std.ArrayListUnmanaged(u64) = .empty,
        owned_io: ?*std.Io.Threaded = null,
        /// Total borrows that gave up, for a dashboard: the number that says
        /// "the pool is too small" or "the database is gone". Incremented under
        /// the mutex (see `borrow`'s failure tail), which is also where `stats`
        /// reads it.
        exhausted_total: u64 = 0,
        /// Health-check pings performed by this pool (see `Stats.ping_total`).
        /// Atomic because the ping itself runs outside the pool mutex.
        ping_total: std.atomic.Value(u64) = .init(0),
        /// Cache counters carried over from connections that have been closed,
        /// so `Stats.cache_*` stays monotonic across connection churn.
        /// Written and read under the mutex.
        cache_retired: CacheTotals = .{},
        /// Why the most recent borrow attempt produced nothing. `tryBorrowNoLock`
        /// can fail for reasons that are *not* exhaustion — a refused connection,
        /// bad credentials, OOM — and folding all of them into `PoolExhausted`
        /// tells the caller to retry a configuration fault (consumers have mapped
        /// it to 503). Written and read under the mutex.
        last_attempt_error: ?anyerror = null,

        /// Create a thread-safe Io instance owned by the pool.
        fn createOwnedIo(allocator: std.mem.Allocator) !*std.Io.Threaded {
            const threaded = try allocator.create(std.Io.Threaded);
            errdefer allocator.destroy(threaded);
            threaded.* = std.Io.Threaded.init(allocator, .{});
            return threaded;
        }

        /// Open a pool and warm up `min_connections`.
        pub fn init(allocator: std.mem.Allocator, options: Options) !Self {
            assert(options.min_connections > 0);
            assert(options.min_connections <= options.max_connections);

            var self = Self{
                .allocator = allocator,
                .options = options,
                .dialect = Dialect.sqlite, // overwritten after first conn
                .io = undefined,
            };

            if (options.io) |io| {
                self.io = io;
            } else {
                const threaded = try createOwnedIo(allocator);
                self.owned_io = threaded;
                self.io = threaded.io();
            }
            errdefer self.deinit();

            try self.all.ensureTotalCapacity(allocator, options.max_connections);
            try self.available.ensureTotalCapacity(allocator, options.max_connections);

            // Warm up the pool.
            for (0..options.min_connections) |_| {
                try self.addConnection();
            }

            // Cache dialect from the first connection.
            self.dialect = self.all.items[0].conn.asDriver().dialect();

            return self;
        }

        /// Close every connection and free pool bookkeeping.
        ///
        /// # Caller contract
        ///
        /// No other thread may be inside `borrow`, `release`, or any `asDriver`
        /// operation — **including a thread currently blocked waiting for a
        /// connection** — while `deinit` runs. Waiters are woken by the
        /// `broadcast` below and return `error.PoolClosed` once they observe
        /// `closed`, but that observation requires the pool mutex and the
        /// owned `Io` to still be alive: `deinit` destroys the owned `Io`
        /// immediately after releasing the mutex and then sets `self` to
        /// `undefined`, so a waiter still inside `borrow` at that point touches
        /// freed state. Using `deinit` to interrupt blocked borrowers is
        /// therefore undefined behavior; drain or cancel them first.
        pub fn deinit(self: *Self) void {
            const io = self.io;
            self.mutex.lockUncancelable(io);
            self.closed = true;
            // Wake any waiters so they observe the closed state (see the
            // caller contract above: this is only safe when none are blocked).
            self.cond.broadcast(io);
            for (self.all.items) |entry| {
                entry.conn.close();
                self.allocator.destroy(entry);
            }
            self.all.deinit(self.allocator);
            self.available.deinit(self.allocator);
            self.wait_tickets.deinit(self.allocator);
            self.mutex.unlock(io);
            if (self.owned_io) |t| {
                t.deinit();
                self.allocator.destroy(t);
            }
            self.* = undefined;
        }

        fn addConnection(self: *Self) !void {
            var conn = try self.openConnection();
            errdefer conn.close();

            // Each entry lives in its own heap allocation so its address is
            // stable for the connection's lifetime. `available` holds raw
            // pointers into `all`; if entries were stored by value in `all`,
            // a `swapRemove` would move a still-borrowed entry and leave a
            // borrowed pointer aliasing a recycled slot (use-after-free).
            const entry = try self.allocator.create(PooledEntry);
            errdefer self.allocator.destroy(entry);

            entry.* = .{
                .conn = conn,
                .created_at = unixTimestamp(),
                .idle_since = unixTimestamp(),
                .borrowed_at = null,
            };

            try self.all.append(self.allocator, entry);
            errdefer _ = self.all.pop();

            try self.available.append(self.allocator, entry);
        }

        /// Map a recorded failure onto the bounded set `borrow` returns. The
        /// specific members a caller already switches on are preserved —
        /// `PoolExhausted` (capacity) stays distinguishable from
        /// `ConnectionFailed` (connectivity) — and anything else folds into
        /// `PoolExhausted` rather than widening this signature to `anyerror`,
        /// which would break `asDriver()`'s explicit error sets. The log line
        /// above carries the unmapped name, so nothing is hidden from operators.
        fn borrowErrorFor(err: anyerror) error{ ConnectionFailed, PingFailed, OutOfMemory, DriverFailed, PoolClosed, PoolExhausted, PoolWaitTimeout } {
            return switch (err) {
                // Real driver connect/open factories return dialect-native error
                // names (`PostgresConnectFailed`, `MySQLConnectFailed`, ...) rather
                // than `ConnectionFailed`; map them here so a database outage
                // does not surface as `PoolExhausted`.
                error.ConnectionFailed,
                error.PostgresConnectFailed,
                error.MySQLConnectFailed,
                error.MySQLInitFailed,
                error.MySQLConfigFailed,
                error.SqliteOpenFailed,
                => error.ConnectionFailed,
                error.PingFailed,
                error.PostgresPingFailed,
                error.MySQLPingFailed,
                => error.PingFailed,
                error.OutOfMemory => error.OutOfMemory,
                error.DriverFailed => error.DriverFailed,
                error.PoolClosed => error.PoolClosed,
                error.PoolWaitTimeout => error.PoolWaitTimeout,
                else => error.PoolExhausted,
            };
        }

        /// Open a new connection honoring either factory (connectCtx wins),
        /// then apply pool-owned connection setup (statement cache).
        fn openConnection(self: *Self) !D {
            var conn = if (self.options.connectCtx) |f|
                try f(self.options.connect_ctx, self.allocator)
            else if (self.options.connect) |f|
                try f(self.allocator)
            else
                return error.MissingConnectFactory;
            self.configureOpened(&conn);
            return conn;
        }

        /// Pool-owned setup after the factory returns. A factory that already
        /// attached a cache keeps it; otherwise `statement_cache` installs the
        /// driver's default empty cache.
        fn configureOpened(self: *Self, conn: *D) void {
            if (self.options.statement_cache) {
                if (comptime @hasField(D, "cache")) {
                    if (conn.cache == null) conn.cache = .{};
                }
            }
            if (comptime @hasField(D, "preserve_prepared_on_reset")) {
                conn.preserve_prepared_on_reset = self.options.preserve_prepared_on_reset;
            }
        }

        /// Remove a connection from the pool lists. The caller must hold
        /// `self.mutex`. Does **not** close the driver — that is a network
        /// round trip and belongs outside the lock via `destroyConnection`.
        ///
        /// Entries are heap-allocated and never move, so removal is by pointer
        /// identity from both lists — no `swapRemove` and no pointer-patching.
        /// The entry being unlinked is never currently borrowed by another
        /// thread (callers only drop idle, health-failed, or self-held
        /// entries), so it can appear in `available` at most once.
        fn unlinkConnection(self: *Self, entry: *PooledEntry) *PooledEntry {
            const all_idx = for (self.all.items, 0..) |item, i| {
                if (item == entry) break i;
            } else unreachable;
            _ = self.all.orderedRemove(all_idx);

            for (self.available.items, 0..) |item, i| {
                if (item == entry) {
                    _ = self.available.orderedRemove(i);
                    break;
                }
            }
            return entry;
        }

        /// Carry a connection's cache counters into the pool's retired totals
        /// before its driver is closed. Called without `self.mutex`, so the
        /// driver read is uncontended and the lock only guards the sum.
        fn retireCacheStats(self: *Self, entry: *PooledEntry) void {
            if (comptime @hasDecl(D, "cacheStats")) {
                if (entry.conn.cacheStats()) |cs| {
                    self.mutex.lockUncancelable(self.io);
                    defer self.mutex.unlock(self.io);
                    self.cache_retired.add(cs);
                }
            }
        }

        /// `retireCacheStats` for the cold `unlinkForDestroy` OOM path that
        /// already holds `self.mutex`.
        fn retireCacheStatsLocked(self: *Self, entry: *PooledEntry) void {
            if (comptime @hasDecl(D, "cacheStats")) {
                if (entry.conn.cacheStats()) |cs| self.cache_retired.add(cs);
            }
        }

        /// Close the driver and free the entry. Must **not** hold `self.mutex`
        /// — `conn.close()` may block on the socket.
        fn destroyConnection(self: *Self, entry: *PooledEntry) void {
            self.retireCacheStats(entry);
            entry.conn.close();
            self.allocator.destroy(entry);
        }

        /// Destroy every entry in `doomed`. Caller must not hold `self.mutex`.
        fn destroyConnections(self: *Self, doomed: *std.ArrayListUnmanaged(*PooledEntry)) void {
            for (doomed.items) |entry| self.destroyConnection(entry);
            doomed.clearRetainingCapacity();
        }

        /// Unlink `entry` and park it on `doomed` for an unlocked destroy. On
        /// append OOM the entry is closed under the lock rather than leaked —
        /// that path is cold (the lists are pre-reserved to `max_connections`).
        fn unlinkForDestroy(self: *Self, entry: *PooledEntry, doomed: *std.ArrayListUnmanaged(*PooledEntry)) void {
            const e = self.unlinkConnection(entry);
            doomed.append(self.allocator, e) catch {
                self.retireCacheStatsLocked(e);
                e.conn.close();
                self.allocator.destroy(e);
            };
        }

        /// What `selectNoLock` decided: hand out this idle entry, or open one.
        /// Opening is *not* done there — it is a network round trip, and the
        /// mutex is not held across one any more (see `pending_connects`).
        const Selection = union(enum) {
            /// An idle entry, already marked borrowed.
            entry: *PooledEntry,
            /// Room below the ceiling and nothing idle: the caller opens one,
            /// with the mutex released, after reserving the slot.
            open: void,
        };

        /// Non-blocking selection: hand out an idle connection (evicting stale
        /// ones) or open a new one, marking it borrowed. No health check runs
        /// here — `tryBorrowNoLock` runs that after dropping the mutex. Stale
        /// idle entries are unlinked onto `doomed` for an unlocked destroy.
        /// The caller must hold `self.mutex`.
        fn selectNoLock(self: *Self, doomed: *std.ArrayListUnmanaged(*PooledEntry)) ?Selection {
            // Each attempt answers for itself; a later success means the earlier
            // reason no longer matters.
            self.last_attempt_error = null;
            while (true) {
                const entry = self.available.pop() orelse {
                    // The ceiling counts the connections being opened right now
                    // (`pending_connects`), which is what the reservation under
                    // the mutex buys: two borrowers cannot both decide there is
                    // room for the last slot and open a connection each.
                    if (self.all.items.len + self.pending_connects < self.options.max_connections) {
                        return .open;
                    }
                    return null;
                };

                // Idle eviction: if the connection has been idle too long, unlink
                // it for unlocked destroy and try the next one.
                if (self.options.max_idle_secs > 0) {
                    if (entry.idle_since) |idle_since| {
                        const idle_secs = unixTimestamp() - idle_since;
                        if (idle_secs > self.options.max_idle_secs) {
                            self.unlinkForDestroy(entry, doomed);
                            // Unlinking frees room below `max_connections`, so a
                            // parked borrower may be able to open a fresh one
                            // instead of waiting out its budget.
                            self.cond.signal(self.io);
                            continue;
                        }
                    }
                }

                // Max-lifetime eviction: an idle connection whose age exceeds
                // `max_lifetime_secs` is retired on borrow even if it was never
                // released after expiring.
                if (self.options.max_lifetime_secs > 0) {
                    const age_secs = unixTimestamp() - entry.created_at;
                    if (age_secs > self.options.max_lifetime_secs) {
                        self.unlinkForDestroy(entry, doomed);
                        self.cond.signal(self.io);
                        continue;
                    }
                }

                // Mark as borrowed (no longer idle) and stamp borrow time so
                // `oldestBorrowMsNoLock` and exhaustion diagnostics observe
                // warm-up and reused connections as well as newly-opened ones.
                entry.idle_since = null;
                entry.borrowed_at = unixTimestamp();
                entry.borrowed_mono_ns = driver.monotonicNs();
                return .{ .entry = entry };
            }
        }

        /// `selectNoLock` plus the borrow-path health check, which runs
        /// **outside** the mutex: a ping is a network round trip, and holding
        /// the pool mutex across it serialized every other borrower behind one
        /// slow `PQping` (`ZENT_IMPROVEMENTS.md` item 4). This function
        /// therefore releases and re-acquires `self.mutex` around the ping; the
        /// caller must hold it on entry and holds it again on return.
        ///
        /// The selected entry is safe to ping unlocked: it has been popped from
        /// `available` and only its borrower can reach it, while `reapIdle` /
        /// `pingIdle` only look at entries still in `available` and `release`
        /// only accepts a pointer its own borrower holds.
        /// Ping a pooled connection and count it in `Stats.ping_total`. Runs
        /// outside the pool mutex at every call site.
        fn pingConnection(self: *Self, conn: *D) driver.Error!void {
            _ = self.ping_total.fetchAdd(1, .monotonic);
            return conn.asDriver().ping();
        }

        fn tryBorrowNoLock(self: *Self, want_open: *bool, last_error: *?anyerror) ?*PooledEntry {
            const io = self.io;
            var doomed: std.ArrayListUnmanaged(*PooledEntry) = .empty;
            // Safety net: any entry left on `doomed` when we return still holding
            // the lock is closed here rather than leaked. The happy paths flush
            // outside the lock first.
            defer {
                for (doomed.items) |e| {
                    e.conn.close();
                    self.allocator.destroy(e);
                }
                doomed.deinit(self.allocator);
            }
            while (true) {
                const selected = switch (self.selectNoLock(&doomed) orelse {
                    if (doomed.items.len > 0) {
                        self.mutex.unlock(io);
                        self.destroyConnections(&doomed);
                        self.mutex.lockUncancelable(io);
                    }
                    return null;
                }) {
                    .open => {
                        // Reserve the ceiling slot while holding `self.mutex`,
                        // before dropping it to destroy doomed idle connections,
                        // so a woken thread cannot claim the same slot and push
                        // the pool past `max_connections`.
                        self.pending_connects += 1;
                        want_open.* = true;
                        if (doomed.items.len > 0) {
                            self.mutex.unlock(io);
                            self.destroyConnections(&doomed);
                            self.mutex.lockUncancelable(io);
                            if (self.closed) {
                                self.pending_connects -= 1;
                                want_open.* = false;
                            }
                        }
                        return null;
                    },
                    .entry => |entry| entry,
                };
                if (doomed.items.len > 0) {
                    self.mutex.unlock(io);
                    self.destroyConnections(&doomed);
                    self.mutex.lockUncancelable(io);
                }
                if (!self.options.health_check_on_borrow) return selected;
                if (self.options.health_check_interval_ms > 0) {
                    const last = selected.last_health_check_at;
                    const age_ms: u64 = @intCast(@max(0, unixTimestamp() - last) * 1000);
                    if (last != 0 and age_ms < self.options.health_check_interval_ms) return selected;
                }

                self.mutex.unlock(io);
                const checked = self.pingConnection(&selected.conn);
                self.mutex.lockUncancelable(io);

                if (checked) |_| {
                    selected.last_health_check_at = unixTimestamp();
                    return selected;
                } else |err| {
                    self.unlinkForDestroy(selected, &doomed);
                    // Unlinking frees room below `max_connections`, so a parked
                    // borrower may be able to open a fresh one instead of
                    // waiting out its budget.
                    self.cond.signal(io);
                    // An idle connection that fails its check is dropped and the
                    // next one is tried. The ping's own error is recorded as the
                    // reason no connection could be handed out: "the health check
                    // failed" is what the caller is told, and `PoolExhausted`
                    // would claim the pool is too small, which it is not — the
                    // pool just made room by closing this entry.
                    self.last_attempt_error = err;
                    last_error.* = err;
                    self.mutex.unlock(io);
                    self.destroyConnections(&doomed);
                    self.mutex.lockUncancelable(io);
                    continue;
                }
            }
        }

        /// Open one connection and register it as borrowed — with the mutex
        /// **released** across the handshake.
        ///
        /// The caller has already reserved the slot (`pending_connects += 1`
        /// under the mutex), which is what keeps `max_connections` a ceiling now
        /// that the connect is not serialized by the pool lock. Every path
        /// releases that reservation exactly once, under the mutex.
        ///
        /// `ping` is the borrow-path health check for a connection nobody has
        /// used yet: a server that accepts the handshake and then refuses a
        /// round trip is not a usable connection. It also runs unlocked.
        ///
        /// Returns null when the connection could not be opened or failed its
        /// check, recording `last_attempt_error` under the mutex first.
        fn openAndTake(self: *Self, ping: bool, last_error: *?anyerror) ?*PooledEntry {
            const io = self.io;

            var conn = self.openConnection() catch |err| {
                self.mutex.lockUncancelable(io);
                self.pending_connects -= 1;
                self.last_attempt_error = err;
                last_error.* = err;
                // The reservation held a slot; releasing it is room a parked
                // borrower can use.
                self.cond.signal(io);
                self.mutex.unlock(io);
                return null;
            };

            self.mutex.lockUncancelable(io);
            self.pending_connects -= 1;
            const entry = self.allocator.create(PooledEntry) catch {
                self.last_attempt_error = error.OutOfMemory;
                last_error.* = error.OutOfMemory;
                self.cond.signal(io);
                self.mutex.unlock(io);
                conn.close();
                return null;
            };
            entry.* = .{
                .conn = conn,
                .created_at = unixTimestamp(),
                .idle_since = null,
                .borrowed_at = unixTimestamp(),
                .borrowed_mono_ns = driver.monotonicNs(),
            };
            self.all.append(self.allocator, entry) catch {
                self.last_attempt_error = error.OutOfMemory;
                last_error.* = error.OutOfMemory;
                self.cond.signal(io);
                self.mutex.unlock(io);
                entry.conn.close();
                self.allocator.destroy(entry);
                return null;
            };
            self.mutex.unlock(io);

            if (ping) {
                if (self.pingConnection(&entry.conn)) |_| {
                    self.mutex.lockUncancelable(io);
                    entry.last_health_check_at = unixTimestamp();
                    self.mutex.unlock(io);
                } else |err| {
                    self.mutex.lockUncancelable(io);
                    const doomed = self.unlinkConnection(entry);
                    self.last_attempt_error = err;
                    last_error.* = err;
                    self.cond.signal(io);
                    self.mutex.unlock(io);
                    self.destroyConnection(doomed);
                    return null;
                }
            }
            return entry;
        }

        /// How many times a younger waiter steps aside for an older ticket
        /// before taking an available connection itself. Bounds the fairness
        /// deferral so a descheduled or about-to-time-out older waiter can
        /// never stall another borrower.
        const max_fair_deferrals: u32 = 8;

        /// Best-effort fairness decision: true when `ticket` should let an
        /// older waiting ticket take a connection that the pool looks able to
        /// hand out right now. The caller must hold `self.mutex`.
        fn shouldDeferNoLock(self: *Self, ticket: u64) bool {
            if (self.wait_tickets.items.len == 0) return false;
            // Tickets are assigned and appended under the mutex, so the list is
            // sorted by arrival and the head is the oldest waiting ticket.
            if (self.wait_tickets.items[0] >= ticket) return false;
            return self.available.items.len > 0 or self.all.items.len + self.pending_connects < self.options.max_connections;
        }

        /// Whether parking this borrower could ever be served. A parked
        /// borrower is only ever woken by somebody else's `release` (or by a
        /// close that frees a slot), so waiting is meaningful exactly when the
        /// pool is at its ceiling with every connection lent out.
        ///
        /// With room below the ceiling, or with an idle connection left behind
        /// by another thread, there is nothing to wait for: the pool can hand
        /// out or open a connection right now, so a borrower that failed its
        /// attempt retries instead of spending the caller's budget on a signal
        /// nobody can send. That is the shape behind a real stall: a *freshly
        /// opened* connection fails its health check, `tryBorrowNoLock` drops it
        /// and reports no selection — and because that close is also what freed
        /// the room, a pool that parked here waited out `max_wait_ms` with
        /// nobody left to wake it, reporting `PoolWaitTimeout` instead of the
        /// connection error that actually happened.
        ///
        /// The caller must hold `self.mutex`.
        fn atCeilingNoLock(self: *Self) bool {
            return self.available.items.len == 0 and
                self.all.items.len + self.pending_connects >= self.options.max_connections;
        }

        /// Milliseconds still left of this call's budget, measured from `start`;
        /// `budget_ms` when the call has no budget, and never negative. The
        /// retry path uses it to keep a budgeted borrow inside its budget while
        /// it retries.
        fn budgetRemainingMs(io: std.Io, start: ?std.Io.Clock.Timestamp, budget_ms: u32) i64 {
            const from = start orelse return budget_ms;
            const elapsed_ms = from.untilNow(io).raw.toMilliseconds();
            return @max(@as(i64, budget_ms) - elapsed_ms, 0);
        }

        /// Claim the next waiter ticket and record it as waiting. Returns null
        /// when the bookkeeping allocation fails; the caller then falls back to
        /// the non-blocking retry path instead of blocking untracked. The
        /// caller must hold `self.mutex`.
        fn registerWaiterNoLock(self: *Self) ?u64 {
            const ticket = self.next_ticket;
            self.wait_tickets.append(self.allocator, ticket) catch return null;
            self.next_ticket += 1;
            return ticket;
        }

        /// Drop `ticket` from the waiting set; no-op when it is not present.
        /// The caller must hold `self.mutex`.
        fn unregisterWaiterNoLock(self: *Self, ticket: u64) void {
            for (self.wait_tickets.items, 0..) |t, i| {
                if (t == ticket) {
                    _ = self.wait_tickets.orderedRemove(i);
                    return;
                }
            }
        }

        /// Release the ticket held by this call, if any. The caller must hold
        /// `self.mutex`.
        fn dropTicketNoLock(self: *Self, ticket: *?u64) void {
            if (ticket.*) |t| {
                self.unregisterWaiterNoLock(t);
                ticket.* = null;
            }
        }

        /// Borrow a connection from the pool, waiting at most
        /// `options.max_wait_ms`.
        ///
        /// Performs idle eviction and health checks on each attempt; the health
        /// check runs outside the pool mutex (see `tryBorrowNoLock`).
        ///
        /// With the default `max_wait_ms == 0` the call is non-blocking: a
        /// failed attempt is retried up to `max_retries` times with linear
        /// `retry_backoff_ms` backoff, then reports why no connection could be
        /// handed out — `error.PoolExhausted` when the pool was at its ceiling
        /// with everything lent out, the connection error itself otherwise.
        ///
        /// When `max_wait_ms > 0` the caller blocks on the pool condition
        /// variable instead of polling — but only while waiting can actually be
        /// served: at the pool's ceiling with every connection lent out, where
        /// the only thing that can hand a connection back is another borrower's
        /// `release`. With room below the ceiling a failed attempt is retried
        /// instead (up to `max_retries` times with linear `retry_backoff_ms`
        /// backoff), because the pool can open a connection itself and no
        /// release is coming: parking there waited out the whole budget with
        /// nobody able to wake the borrower, and reported `error.PoolWaitTimeout`
        /// in place of the connection error that actually happened.
        /// `max_wait_ms` is the total budget for the whole call, measured from
        /// entry, and it is a **hard upper bound** for waiting *and* for those
        /// retries: when it runs out the call reports `error.PoolWaitTimeout`
        /// rather than adding the legacy retry/backoff attempts on top of it. A
        /// failure that kept connections away (a refused connect, a failed
        /// health check, OOM) is reported as itself when it is what ended the
        /// call; a closed pool reports `error.PoolClosed`.
        ///
        /// Waiting is **best-effort fair, not strict FIFO**: every blocked
        /// borrower holds a ticket and defers to a lower (older) ticket that is
        /// still waiting when a connection looks available. A waiter that is
        /// descheduled, timing out, or could not be ticketed (bookkeeping OOM)
        /// never blocks another borrower forever — after a bounded number of
        /// deferrals the connection goes to whichever waiter is awake.
        pub fn borrow(self: *Self) !*D {
            const budget: ?u32 = if (self.options.max_wait_ms > 0) self.options.max_wait_ms else null;
            return self.borrowWithBudget(budget);
        }

        /// `borrow` with a request-level budget of `request_ms`: the wait is
        /// capped at `min(request_ms, options.max_wait_ms)`, so a request can
        /// shorten the pool's wait but never lengthen it. A pool configured
        /// non-blocking (`max_wait_ms == 0`) stays non-blocking whatever the
        /// request asks for.
        ///
        /// Expiry reports `error.PoolWaitTimeout`, which says "this call's
        /// budget is gone" — not `PoolExhausted`, which says "the pool is too
        /// small" and is the answer to a different question
        /// (`ZENT_IMPROVEMENTS.md` item 3).
        pub fn borrowWithTimeout(self: *Self, request_ms: u32) !*D {
            if (self.options.max_wait_ms == 0 and request_ms > 0) {
                return self.borrowWithBudget(null);
            }
            return self.borrowWithBudget(@min(request_ms, self.options.max_wait_ms));
        }

        /// `borrow` bounded by the caller's own deadline: the budget is the
        /// execution context's remaining time, or `options.max_wait_ms` when
        /// the context carries no deadline, capped by `options.max_wait_ms`
        /// exactly like `borrowWithTimeout`. An already-expired deadline gets a
        /// single non-blocking attempt.
        ///
        /// Every pooled statement goes through here, so
        /// `Query().withTimeout(200)` spends that budget waiting for a
        /// connection instead of borrowing first (potentially for
        /// `max_wait_ms`) and only then noticing the deadline.
        pub fn borrowCtx(self: *Self, ctx: ?*const driver.ExecutionContext) !*D {
            if (ctx) |cx| {
                if (cx.remainingMs()) |rem| {
                    return self.borrowWithTimeout(rem);
                }
            }
            const budget: ?u32 = if (self.options.max_wait_ms > 0) self.options.max_wait_ms else null;
            return self.borrowWithBudget(budget);
        }

        /// Shared body of every borrow entry point. `budget_opt` is the total
        /// wall-clock budget for this call: `null` selects the legacy
        /// non-blocking retry/backoff path; `0` means the caller's budget is
        /// already exhausted (single non-blocking attempt, no backoff sleep,
        /// reports `PoolWaitTimeout` if saturated).
        fn borrowWithBudget(self: *Self, budget_opt: ?u32) !*D {
            const io = self.io;
            const has_budget = budget_opt != null;
            const budget_ms: u32 = budget_opt orelse 0;
            const waiting_enabled = budget_ms > 0;

            const wait_start: ?std.Io.Clock.Timestamp = if (waiting_enabled)
                std.Io.Clock.Timestamp.now(io, .awake)
            else
                null;
            const wait_deadline: std.Io.Timeout = if (wait_start) |start|
                .{ .deadline = start.addDuration(.{
                    .raw = std.Io.Duration.fromMilliseconds(@intCast(budget_ms)),
                    .clock = .awake,
                }) }
            else
                .none;

            var ticket: ?u64 = null;
            var deferrals: u32 = 0;
            var wait_done = !waiting_enabled;
            var attempt: u32 = 0;
            // Set when this call's budget is what ended it: either the blocked
            // wait ran out or the retry path ran out of budget. The caller had a
            // budget and the budget is the answer, which is a different one from
            // "the pool is too small".
            var timed_out = false;
            var last_error: ?anyerror = null;

            while (true) {
                // The locked section only records the outcome; the metrics
                // callbacks fire after the mutex is released so they can safely
                // re-enter the pool.
                var borrowed: ?*PooledEntry = null;
                var was_closed = false;
                var deferred = false;
                var started_waiting = false;
                // Set when the attempt failed with room left below the ceiling:
                // there is no release to wait for, so this call retries on the
                // bounded path below instead of parking (see `atCeilingNoLock`).
                var retry_instead_of_park = false;
                // Set when this attempt decided the pool should open a
                // connection: the reservation is already counted under the
                // mutex, and the handshake happens below, unlocked.
                var needs_open = false;
                var want_open = false;

                self.mutex.lockUncancelable(io);
                {
                    if (self.closed) {
                        self.dropTicketNoLock(&ticket);
                        was_closed = true;
                    } else if (!wait_done and ticket != null and
                        deferrals < max_fair_deferrals and self.shouldDeferNoLock(ticket.?))
                    {
                        deferrals += 1;
                        deferred = true;
                        // Wake the head waiter that may still be parked on
                        // `self.cond` when `release()` only signaled us.
                        self.cond.broadcast(io);
                    } else if (self.tryBorrowNoLock(&want_open, &last_error)) |entry| {
                        self.dropTicketNoLock(&ticket);
                        borrowed = entry;
                    } else if (want_open) {
                        // Slot was already reserved atomically inside
                        // `tryBorrowNoLock` before any unlocked teardown.
                        needs_open = true;
                        self.dropTicketNoLock(&ticket);
                    } else if (!wait_done and self.atCeilingNoLock()) {
                        if (ticket == null) {
                            ticket = self.registerWaiterNoLock();
                            started_waiting = ticket != null;
                        }
                        if (ticket != null) {
                            // Registration above and this wait share one critical
                            // section, so a `release` cannot slip in between and
                            // lose its signal. `waitTimeout` drops the mutex while
                            // blocked and re-acquires it before returning.
                            self.cond.waitTimeout(io, &self.mutex, wait_deadline) catch |err| switch (err) {
                                error.Timeout => {
                                    wait_done = true;
                                    timed_out = true;
                                },
                                // `borrow` has no `Canceled` in its error set
                                // (callers go through `driver.Error`), so treat
                                // a canceled wait as the end of the wait.
                                error.Canceled => wait_done = true,
                            };
                            if (wait_done) self.dropTicketNoLock(&ticket);
                        } else {
                            // No ticket available, so do not block untracked.
                            wait_done = true;
                        }
                    } else if (!wait_done) {
                        // The pool has room below its ceiling (or an idle
                        // connection was left behind while this attempt pinged
                        // one outside the mutex), so the attempt failed for a
                        // connection reason — a refused open, a fresh connection
                        // that failed its health check — rather than for
                        // capacity. Nobody can signal a borrower here: the only
                        // thing that hands a connection back is a `release`, and
                        // the pool does not need one, it can open a connection
                        // itself. Parking would spend the caller's budget on a
                        // wake-up that never comes and report `PoolWaitTimeout`
                        // in place of the error that actually happened, so retry
                        // instead, and keep the ticket off the waiting set while
                        // doing it so no waiter defers to a borrower that is not
                        // waiting.
                        self.dropTicketNoLock(&ticket);
                        retry_instead_of_park = true;
                    }
                }
                self.mutex.unlock(io);

                if (needs_open) {
                    // Any failure here is a failed attempt like any other: the
                    // retry/backoff tail below applies, and its budget check is
                    // what stops a caller from retrying past its deadline.
                    borrowed = self.openAndTake(self.options.health_check_on_borrow, &last_error);
                    if (borrowed == null) retry_instead_of_park = true;
                }

                if (borrowed) |entry| {
                    if (self.options.metrics.onBorrow) |cb| {
                        const wait_ms: u32 = if (wait_start) |start| blk: {
                            const elapsed = start.untilNow(io).raw.toMilliseconds();
                            break :blk @intCast(std.math.clamp(elapsed, 0, std.math.maxInt(u32)));
                        } else 0;
                        cb(self.options.metrics.context, wait_ms);
                    }
                    return &entry.conn;
                }
                if (was_closed) return error.PoolClosed;
                if (started_waiting) {
                    if (self.options.metrics.onWait) |cb| cb(self.options.metrics.context);
                }
                if (deferred) {
                    // Let the older ticket reach the mutex first.
                    io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch {};
                    continue;
                }
                if (!retry_instead_of_park) {
                    if (!wait_done) continue;
                    // With a budget in effect, that budget is the whole budget:
                    // once the wait ends (including a 0ms / already-expired
                    // budget), the legacy retry/backoff attempts would silently
                    // overshoot the documented ceiling by
                    // `max_retries × retry_backoff_ms`.
                    if (has_budget) {
                        if (!waiting_enabled) timed_out = true;
                        break;
                    }
                }

                if (attempt >= self.options.max_retries) break;
                const backoff_ms: i64 = @as(i64, self.options.retry_backoff_ms) * (@as(i64, attempt) + 1);
                // A budget in effect is a hard ceiling for this call too: a
                // backoff that would land past it ends the call here (and the
                // reason says the budget did), and one that only partly fits is
                // shortened to what is left.
                const remaining_ms = budgetRemainingMs(io, wait_start, budget_ms);
                if (has_budget and remaining_ms <= 0) {
                    timed_out = true;
                    break;
                }
                attempt += 1;
                const sleep_ms: i64 = if (has_budget) @min(backoff_ms, remaining_ms) else backoff_ms;
                io.sleep(std.Io.Duration.fromMilliseconds(sleep_ms), .awake) catch {};
            }

            // `PoolExhausted` only when the pool really is at its ceiling with
            // everything lent out and nothing in this call ran out of time;
            // otherwise the failure that actually happened travels to the
            // caller, and a consumer can tell "capacity" from
            // "misconfiguration" (see `ZENT_IMPROVEMENTS.md` item 3). A budget
            // that ran out is the third case and wins over a reason recorded
            // earlier in the call: "I gave up after my budget" is the answer to
            // why this call has no connection, whatever it ran into on the way.
            // Both writes are O(1) bookkeeping that belongs under the mutex:
            // `stats()` reads `exhausted_total` while holding it, and
            // `last_attempt_error` is documented as written and read under it —
            // two concurrent failed borrows would otherwise race the counter
            // and the reason.
            self.mutex.lockUncancelable(io);
            self.exhausted_total += 1;
            const reason: anyerror = if (timed_out)
                error.PoolWaitTimeout
            else
                last_error orelse error.PoolExhausted;
            self.mutex.unlock(io);
            if (self.options.metrics.onError) |cb| cb(self.options.metrics.context, reason);
            // Silent exhaustion was the other half of that report: the pool had
            // no log line at all.
            const waited_ms: u64 = if (wait_start) |start|
                @intCast(@max(start.untilNow(io).raw.toMilliseconds(), 0))
            else
                0;
            // The number that turns "the pool is exhausted" into a diagnosis: a
            // connection lent out long ago and never returned is a borrower that
            // was abandoned (a cancelled fiber, a `defer release` that never
            // ran), not a pool that is too small.
            self.mutex.lockUncancelable(io);
            const oldest_borrow_ms = self.oldestBorrowMsNoLock();
            self.mutex.unlock(io);
            var age_note_buf: [96]u8 = undefined;
            const age_note: []const u8 = if (oldest_borrow_ms >= 1_000)
                std.fmt.bufPrint(
                    &age_note_buf,
                    " — the oldest borrow has been held for {d} ms (borrowed and never released?)",
                    .{oldest_borrow_ms},
                ) catch ""
            else
                "";
            // Non-blocking saturation is the shape that looks like a DB outage
            // downstream (zim saw 11% PoolExhausted with max_wait_ms=0). Spell
            // the remedy in the warn so a metrics-less deploy still notices.
            const wait_hint: []const u8 = if (self.options.max_wait_ms == 0 and reason == error.PoolExhausted)
                " — pool is non-blocking (max_wait_ms=0); set max_wait_ms (e.g. 2000) to queue, or raise max_connections"
            else
                "";
            zent_log.warn(
                "zent pool: no connection could be handed out after {d} attempt(s) and {d} ms of waiting: {s}{s}{s}",
                .{ attempt + 1, waited_ms, @errorName(reason), age_note, wait_hint },
            );
            return borrowErrorFor(reason);
        }

        /// Return a borrowed connection to the pool.
        pub fn release(self: *Self, conn: *D) void {
            const entry: *PooledEntry = @fieldParentPtr("conn", conn);
            const io = self.io;
            // Only the outcomes that currently report `onRelease` (normal
            // return and max-lifetime eviction) set this; the dead-connection
            // path stays silent. The callback fires after the mutex is
            // released so it can safely re-enter the pool.
            var notify_release = false;
            var to_destroy: ?*PooledEntry = null;
            var hold_ms: u32 = 0;

            self.mutex.lockUncancelable(io);
            if (self.closed) {
                self.mutex.unlock(io);
                return;
            }
            const found = for (self.all.items) |item| {
                if (item == entry) break true;
            } else false;
            if (!found) {
                self.mutex.unlock(io);
                return;
            }

            // Prevent double-release (both serial and concurrent): a borrowed
            // entry always has `borrowed_at != null` and is absent from
            // `available`. Clearing `borrowed_at` before unlocking for
            // `ROLLBACK` / `resetSession` claims this release so a concurrent
            // second caller returns immediately instead of racing on the same
            // handle or pushing a duplicate into `available`.
            if (entry.borrowed_at == null) {
                self.mutex.unlock(io);
                return;
            }
            const already_available = for (self.available.items) |item| {
                if (item == entry) break true;
            } else false;
            if (already_available) {
                self.mutex.unlock(io);
                return;
            }
            // Snapshot the hold duration before any release-path round trips
            // (leak ROLLBACK / session reset); the histogram measures how long
            // the caller held the connection, not how long cleanup took.
            const held_ns = driver.monotonicNs() -| entry.borrowed_mono_ns;
            hold_ms = @intCast(@min(@divTrunc(held_ns, std.time.ns_per_ms), std.math.maxInt(u32)));
            entry.borrowed_at = null;

            // 连接已死（Lost connection）→ 直接关闭丢弃，不再回池复用；
            // 否则后续操作触碰 libmysql 已释放句柄会段错误。
            if (@hasField(D, "dead") and conn.dead) {
                to_destroy = self.unlinkConnection(entry);
                self.cond.signal(io);
                self.mutex.unlock(io);
                self.destroyConnection(to_destroy.?);
                return;
            }

            // Transaction leak protection: roll back **outside** the mutex — a
            // stuck ROLLBACK must not freeze every other borrower. The entry
            // stays out of `available` (still "borrowed") for the round trip.
            const needs_rollback = conn.asDriver().inTransaction();
            if (needs_rollback) {
                self.mutex.unlock(io);
                // Bool, not the error union: the success/fail branch below
                // re-locks and must not consume `rolled` twice.
                const rolled_ok = if (conn.asDriver().exec("ROLLBACK", &.{})) |_| true else |_| false;
                if (rolled_ok) {
                    // MySQL tracks transaction state client-side; clear the
                    // stale flag only after a rollback that actually worked.
                    if (@hasField(D, "in_tx")) {
                        conn.in_tx = false;
                    }
                }
                self.mutex.lockUncancelable(io);
                if (self.closed) {
                    // `deinit` owns every entry still in `all`.
                    self.mutex.unlock(io);
                    return;
                }
                const still = for (self.all.items) |item| {
                    if (item == entry) break true;
                } else false;
                if (!still) {
                    self.mutex.unlock(io);
                    return;
                }
                if (!rolled_ok) {
                    // A rollback that **fails** is not ignorable: the connection
                    // may still be inside that transaction, and the next borrower
                    // would then run its statements inside someone else's
                    // transaction. Drop it, do not hand it on.
                    to_destroy = self.unlinkConnection(entry);
                    self.cond.signal(io);
                    self.mutex.unlock(io);
                    self.destroyConnection(to_destroy.?);
                    return;
                }
                // Fall through to lifetime / available under the lock.
            }

            // Max lifetime eviction / return to available — bookkeeping only.
            var evicted = false;
            if (self.options.max_lifetime_secs > 0) {
                const age_secs = unixTimestamp() - entry.created_at;
                if (age_secs > self.options.max_lifetime_secs) {
                    to_destroy = self.unlinkConnection(entry);
                    self.cond.signal(io);
                    evicted = true;
                }
            }

            // Session reset runs **outside** the mutex, same as the leak
            // ROLLBACK: a stuck `DISCARD` / `mysql_reset_connection` must not
            // freeze every other borrower. Lifetime-evicted connections skip
            // the round trip — they are about to be closed.
            const session_dirty = if (comptime @hasField(D, "session_dirty")) conn.session_dirty else true;
            if (!evicted and session_dirty and self.options.reset_session_on_release and comptime @hasDecl(D, "resetSession")) {
                self.mutex.unlock(io);
                const reset_ok = if (conn.resetSession()) |_| true else |err| blk: {
                    zent_log.warn("zent pool: session reset failed ({s}); dropping connection", .{@errorName(err)});
                    break :blk false;
                };
                self.mutex.lockUncancelable(io);
                if (self.closed) {
                    self.mutex.unlock(io);
                    return;
                }
                const still_reset = for (self.all.items) |item| {
                    if (item == entry) break true;
                } else false;
                if (!still_reset) {
                    self.mutex.unlock(io);
                    return;
                }
                if (!reset_ok) {
                    // A failed reset is not ignorable: the next borrower would
                    // inherit temp tables, session GUCs, or a half-reset handle.
                    to_destroy = self.unlinkConnection(entry);
                    self.cond.signal(io);
                    self.mutex.unlock(io);
                    self.destroyConnection(to_destroy.?);
                    return;
                }
            }

            // Bookkeeping failure is fatal for this entry: unlink it rather than
            // leaving a borrowed connection unreachable. Destroy happens after
            // the unlock below.
            if (!evicted) {
                if (self.available.append(self.allocator, entry)) |_| {
                    entry.idle_since = unixTimestamp();
                    entry.borrowed_at = null;
                } else |_| {
                    to_destroy = self.unlinkConnection(entry);
                }
                self.cond.signal(io);
            }
            notify_release = true;
            self.mutex.unlock(io);

            if (to_destroy) |e| self.destroyConnection(e);
            if (notify_release) {
                if (self.options.metrics.onRelease) |cb| cb(self.options.metrics.context);
                if (self.options.metrics.onBorrowHold) |cb| cb(self.options.metrics.context, hold_ms);
            }
        }

        /// Proactively scan idle connections in the pool and close those that have been
        /// idle for longer than `max_idle_secs`. Returns the number of reaped connections.
        ///
        /// Never drops the pool below `options.min_connections` (issue #10): only
        /// connections *above* the floor are eligible, so a timer-driven reap cannot
        /// empty a warm pool and force every next borrow through a cold connect.
        /// Borrowed connections count toward the floor — an idle that would leave
        /// `all.len` under `min_connections` stays. Call `ensureMinConnections` after
        /// a path that closed connections for other reasons (failed ping, max
        /// lifetime) if you want the floor refilled without waiting for borrow.
        pub fn reapIdleConnections(self: *Self, max_idle_secs: i64) usize {
            const io = self.io;
            var doomed: std.ArrayListUnmanaged(*PooledEntry) = .empty;
            defer {
                for (doomed.items) |e| {
                    e.conn.close();
                    self.allocator.destroy(e);
                }
                doomed.deinit(self.allocator);
            }

            self.mutex.lockUncancelable(io);
            if (self.closed or max_idle_secs <= 0) {
                self.mutex.unlock(io);
                return 0;
            }

            const now = unixTimestamp();
            var reaped: usize = 0;
            var i: usize = self.available.items.len;
            while (i > 0) {
                i -= 1;
                // Floor on total size, not idle count: a fully-borrowed pool at
                // `min_connections` must not lose its last idle spare either.
                if (self.all.items.len <= self.options.min_connections) break;
                const entry = self.available.items[i];
                if (entry.idle_since) |idle_since| {
                    if (now - idle_since >= max_idle_secs) {
                        // Unlink under the lock; destroy after unlock.
                        self.unlinkForDestroy(entry, &doomed);
                        reaped += 1;
                    }
                }
            }
            // Unlinking frees room below `max_connections`, so blocked
            // borrowers may be able to open a fresh one instead of waiting out
            // their `max_wait_ms` budget.
            if (reaped > 0) self.cond.broadcast(io);
            self.mutex.unlock(io);
            self.destroyConnections(&doomed);
            return reaped;
        }

        /// Open idle connections until `all.len >= min_connections` (never past
        /// `max_connections`). Returns how many were added.
        ///
        /// The connect handshake runs **outside** the mutex with a
        /// `pending_connects` reservation (same shape as `openAndTake`), and the
        /// new entry is registered idle — ready for the next `borrow`. Safe to
        /// call from a timer after `pingIdleConnections` / `reapIdleConnections`
        /// when a failed health check or lifetime eviction left the pool under
        /// the floor that reap itself now respects.
        pub fn ensureMinConnections(self: *Self) !usize {
            const io = self.io;
            var added: usize = 0;
            while (true) {
                self.mutex.lockUncancelable(io);
                if (self.closed) {
                    self.mutex.unlock(io);
                    return added;
                }
                const total = self.all.items.len + self.pending_connects;
                if (total >= self.options.min_connections or total >= self.options.max_connections) {
                    self.mutex.unlock(io);
                    return added;
                }
                self.pending_connects += 1;
                self.mutex.unlock(io);

                var conn = self.openConnection() catch |err| {
                    self.mutex.lockUncancelable(io);
                    self.pending_connects -= 1;
                    self.last_attempt_error = err;
                    self.cond.signal(io);
                    self.mutex.unlock(io);
                    return err;
                };

                self.mutex.lockUncancelable(io);
                self.pending_connects -= 1;
                if (self.closed) {
                    self.mutex.unlock(io);
                    conn.close();
                    return added;
                }
                const entry = self.allocator.create(PooledEntry) catch {
                    self.cond.signal(io);
                    self.mutex.unlock(io);
                    conn.close();
                    return error.OutOfMemory;
                };
                entry.* = .{
                    .conn = conn,
                    .created_at = unixTimestamp(),
                    .idle_since = unixTimestamp(),
                    .borrowed_at = null,
                };
                self.all.append(self.allocator, entry) catch {
                    self.cond.signal(io);
                    self.mutex.unlock(io);
                    entry.conn.close();
                    self.allocator.destroy(entry);
                    return error.OutOfMemory;
                };
                self.available.append(self.allocator, entry) catch {
                    _ = self.all.pop();
                    self.cond.signal(io);
                    self.mutex.unlock(io);
                    entry.conn.close();
                    self.allocator.destroy(entry);
                    return error.OutOfMemory;
                };
                added += 1;
                // A parked borrower can take this idle entry immediately.
                self.cond.signal(io);
                self.mutex.unlock(io);
            }
        }

        /// A snapshot of the pool, for a metrics scrape or a health endpoint.
        ///
        /// Everything a consumer previously had to read out of the internal
        /// lists — one of them without holding the mutex, which is a data race
        /// waiting to happen (`examples/pool/main.zig` did exactly that).
        pub const Stats = struct {
            /// Connections the pool holds, idle or lent out.
            total: usize,
            /// Lent out right now.
            in_use: usize,
            /// Idle and available.
            available: usize,
            /// Borrowers blocked on the condition variable.
            waiters: usize,
            /// Borrows that gave up since the pool was created.
            exhausted_total: u64,
            /// How long the oldest currently-borrowed connection has been lent
            /// out, in milliseconds (0 when nothing is borrowed). A number that
            /// keeps growing while `in_use` stays at `total` is the signature of
            /// a borrower that never released — the shape a consumer saw as
            /// "connections slowly get used up after requests time out".
            oldest_borrow_ms: i64,
            /// Health-check pings issued by the pool since creation: borrow-path
            /// checks, new-connection checks, idle sweeps and explicit
            /// `asDriver().ping()` calls. Compare against `borrow_total` to see
            /// whether `health_check_interval_ms` is suppressing pings.
            ping_total: u64 = 0,
            /// Milliseconds since the newest successful health-check ping, or
            /// `null` when no pooled connection has been checked yet.
            last_health_check_age_ms: ?i64 = null,
            /// Prepared-statement cache counters accumulated across live and
            /// retired connections, so exported `*_total` counters never go
            /// backwards when a connection is evicted or dropped. Zero when the
            /// driver has no cache (`cacheStats`).
            cache_hits: usize = 0,
            cache_misses: usize = 0,
            cache_taken_misses: usize = 0,
            cache_prepares: usize = 0,
            cache_evictions: usize = 0,
            cache_invalidations: usize = 0,
            cache_oversized_bypass: usize = 0,
            cache_uncached_inserts: usize = 0,
            cache_returned: usize = 0,
            cache_stale_returns: usize = 0,
            cache_released_uncached: usize = 0,
            closed: bool,
        };

        pub fn stats(self: *Self) Stats {
            const io = self.io;
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            var newest_check: i64 = 0;
            var totals: CacheTotals = self.cache_retired;
            for (self.all.items) |entry| {
                if (entry.last_health_check_at > newest_check) newest_check = entry.last_health_check_at;
                if (comptime @hasDecl(D, "cacheStats")) {
                    if (entry.conn.cacheStats()) |cs| totals.add(cs);
                }
            }
            const now = unixTimestamp();
            const last_age_ms: ?i64 = if (newest_check != 0)
                @max(@as(i64, 0), now - newest_check) * 1000
            else
                null;
            return .{
                .total = self.all.items.len,
                .in_use = self.all.items.len - self.available.items.len,
                .available = self.available.items.len,
                .waiters = self.wait_tickets.items.len,
                .exhausted_total = self.exhausted_total,
                .oldest_borrow_ms = self.oldestBorrowMsNoLock(),
                .ping_total = self.ping_total.load(.monotonic),
                .last_health_check_age_ms = last_age_ms,
                .cache_hits = totals.hits,
                .cache_misses = totals.misses,
                .cache_taken_misses = totals.taken_misses,
                .cache_prepares = totals.prepares,
                .cache_evictions = totals.evictions,
                .cache_invalidations = totals.invalidations,
                .cache_oversized_bypass = totals.oversized_bypass,
                .cache_uncached_inserts = totals.uncached_inserts,
                .cache_returned = totals.returned,
                .cache_stale_returns = totals.stale_returns,
                .cache_released_uncached = totals.released_uncached,
                .closed = self.closed,
            };
        }

        /// Age of the oldest borrow, in milliseconds. The caller must hold
        /// `self.mutex`.
        fn oldestBorrowMsNoLock(self: *Self) i64 {
            const now = unixTimestamp();
            var oldest: i64 = 0;
            for (self.all.items) |entry| {
                const since = entry.borrowed_at orelse continue;
                const age = now - since;
                if (age > oldest) oldest = age;
            }
            return oldest *| 1000;
        }

        /// Actively ping all idle connections in the pool and drop dead ones.
        /// Returns the count of remaining healthy idle connections.
        ///
        /// Each ping runs **outside** the mutex: the entry is popped from
        /// `available` (so no other borrower can take it), pinged unlocked,
        /// then either put back or unlinked and destroyed. One slow/half-open
        /// socket therefore cannot freeze every concurrent `borrow`/`release`.
        ///
        /// The pass is bounded by a snapshot of `available.len` taken up front
        /// (issue #9): a healthy connection is appended back after its ping, so
        /// a plain "pop until empty" loop would re-ping the same entry forever.
        /// Connections that land in `available` mid-pass (a concurrent
        /// `release`) wait for the next call; entries borrowed away mid-pass
        /// simply shrink the remaining budget early via a null `pop`.
        pub fn pingIdleConnections(self: *Self) usize {
            const io = self.io;
            var healthy: usize = 0;
            var dropped: usize = 0;

            self.mutex.lockUncancelable(io);
            var remaining = self.available.items.len;
            self.mutex.unlock(io);

            while (remaining > 0) : (remaining -= 1) {
                self.mutex.lockUncancelable(io);
                if (self.closed) {
                    self.mutex.unlock(io);
                    break;
                }
                if (self.available.items.len == 0) {
                    self.mutex.unlock(io);
                    break;
                }
                // Dequeue from the front so returning healthy entries to the
                // tail rotates through every idle connection once (FIFO),
                // instead of popping and re-pushing the same tail entry N times.
                const entry = self.available.orderedRemove(0);
                // Out of `available`, still in `all` — same shape as a borrow.
                self.mutex.unlock(io);

                const ok = self.pingConnection(&entry.conn);

                self.mutex.lockUncancelable(io);
                if (self.closed) {
                    // `deinit` owns every entry still in `all`; do not put it
                    // back into `available`.
                    self.mutex.unlock(io);
                    break;
                }
                if (ok) |_| {
                    entry.last_health_check_at = unixTimestamp();
                    if (self.available.append(self.allocator, entry)) |_| {
                        healthy += 1;
                        // Wake any borrower that parked while this entry was
                        // popped out of `available` for its unlocked ping.
                        self.cond.signal(io);
                        self.mutex.unlock(io);
                    } else |_| {
                        // Cannot return it — drop rather than leave it borrowed.
                        const doomed = self.unlinkConnection(entry);
                        self.cond.signal(io);
                        self.mutex.unlock(io);
                        self.destroyConnection(doomed);
                        dropped += 1;
                    }
                } else |_| {
                    const doomed = self.unlinkConnection(entry);
                    self.cond.signal(io);
                    self.mutex.unlock(io);
                    self.destroyConnection(doomed);
                    dropped += 1;
                }
            }
            // Dropping dead connections frees room below `max_connections`, so
            // blocked borrowers may be able to open a fresh one.
            if (dropped > 0) {
                self.mutex.lockUncancelable(io);
                self.cond.broadcast(io);
                self.mutex.unlock(io);
            }
            return healthy;
        }

        /// Return a `driver.Driver` view of this pool.
        ///
        /// The returned handle borrows a connection per operation and returns
        /// it automatically. Transactions keep a connection checked out until
        /// `Tx.deinit` is called. A request that issues several statements
        /// should hold a `Lease` instead: one borrow, one health check, and
        /// the prepared-statement cache stays warm for the whole request.
        pub fn asDriver(self: *Self) driver.Driver {
            return .{
                .ptr = self,
                .vtable = &driver_vtable,
            };
        }

        /// One connection held for the duration of a request.
        ///
        /// `asDriver()` checks a connection out per statement, so N statements
        /// pay N borrows and N health-check pings, and a MySQL session reset
        /// on each release drops the statement cache. A lease pays the borrow
        /// once and keeps the same handle — cache included — until `release`.
        /// Call `release` exactly once, including on error paths; a second
        /// call is a no-op.
        pub const Lease = struct {
            pool: *Self,
            conn: ?*D,

            /// Driver view of the leased connection. Invalid after `release`.
            ///
            /// The returned view forwards every operation to the leased
            /// connection and, when the caller passes an `ExecutionContext`
            /// carrying `stats`, updates that `QueryStats` for statement counts,
            /// query duration and transaction begin/commit/rollback.
            pub fn asDriver(self: *const Lease) driver.Driver {
                return .{ .ptr = @constCast(self), .vtable = &lease_vtable };
            }

            /// Return the connection to the pool. Safe to call twice.
            pub fn release(self: *Lease) void {
                const conn = self.conn orelse return;
                self.conn = null;
                self.pool.release(conn);
            }

            fn inner(self: *const Lease) driver.Driver {
                return self.conn.?.asDriver();
            }

            const lease_vtable = driver.Driver.VTable{
                .exec = leaseExec,
                .query = leaseQuery,
                .prepareCheck = leasePrepareCheck,
                .beginTx = leaseBeginTx,
                .beginTxCtx = leaseBeginTxCtx,
                .close = leaseClose,
                .dialect = leaseDialect,
                .ping = leasePing,
                .inTransaction = leaseInTransaction,
                .beginSavepoint = leaseBeginSavepoint,
            };

            fn leaseExec(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext, sql_text: []const u8, args: []const Value) driver.Error!driver.Result {
                const self: *Lease = @ptrCast(@alignCast(ptr));
                const d = self.inner();
                const qstats: ?*driver.QueryStats = if (ctx) |cx| cx.stats else null;
                const timing = qstats != null or self.pool.options.slow_query_threshold_ms > 0;
                if (qstats) |st| st.execs += 1;
                const start = if (timing) driver.monotonicNs() else 0;
                const res = d.execCtx(ctx, sql_text, args);
                if (timing) {
                    if (qstats) |st| st.query_us += elapsedUsSince(start);
                    self.pool.reportSlowQuery(sql_text, elapsedMsSince(start));
                }
                return res;
            }

            fn leaseQuery(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext, sql_text: []const u8, args: []const Value) driver.Error!driver.Rows {
                const self: *Lease = @ptrCast(@alignCast(ptr));
                const d = self.inner();
                const qstats: ?*driver.QueryStats = if (ctx) |cx| cx.stats else null;
                const timing = qstats != null or self.pool.options.slow_query_threshold_ms > 0;
                if (qstats) |st| st.queries += 1;
                const start = if (timing) driver.monotonicNs() else 0;
                const res = d.queryCtx(ctx, sql_text, args);
                if (timing) {
                    if (qstats) |st| st.query_us += elapsedUsSince(start);
                    self.pool.reportSlowQuery(sql_text, elapsedMsSince(start));
                }
                return res;
            }

            fn leasePrepareCheck(ptr: *anyopaque, allocator: std.mem.Allocator, sql_text: []const u8, args: []const Value, out: *driver.CheckReport) driver.Error!void {
                const self: *Lease = @ptrCast(@alignCast(ptr));
                return self.inner().prepareCheck(allocator, sql_text, args, out);
            }

            fn leaseBeginTx(ptr: *anyopaque) driver.Error!driver.Tx {
                const self: *Lease = @ptrCast(@alignCast(ptr));
                return leaseBeginTxInner(self, null);
            }

            fn leaseBeginTxCtx(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext) driver.Error!driver.Tx {
                const self: *Lease = @ptrCast(@alignCast(ptr));
                return leaseBeginTxInner(self, ctx);
            }

            fn leaseBeginTxInner(self: *Lease, ctx: ?*const driver.ExecutionContext) driver.Error!driver.Tx {
                const d = self.inner();
                const qstats: ?*driver.QueryStats = if (ctx) |cx| cx.stats else null;
                const tx = if (ctx) |cx| try d.beginTxCtx(cx) else try d.beginTx();
                const wrapped = try self.pool.wrapStatsTx(tx, qstats, true);
                if (qstats) |st| st.tx_begin += 1;
                return wrapped;
            }

            fn leaseClose(ptr: *anyopaque) void {
                const self: *Lease = @ptrCast(@alignCast(ptr));
                self.inner().close();
            }

            fn leaseDialect(ptr: *anyopaque) Dialect {
                const self: *Lease = @ptrCast(@alignCast(ptr));
                return self.inner().dialect();
            }

            fn leasePing(ptr: *anyopaque) driver.Error!void {
                const self: *Lease = @ptrCast(@alignCast(ptr));
                const conn = self.conn.?;
                try self.pool.pingConnection(conn);
                // An explicit lease ping is also a successful health check:
                // stamp the entry so `Stats.last_health_check_age_ms` and
                // `health_check_interval_ms` see it too.
                const entry: *PooledEntry = @fieldParentPtr("conn", conn);
                self.pool.mutex.lockUncancelable(self.pool.io);
                defer self.pool.mutex.unlock(self.pool.io);
                entry.last_health_check_at = unixTimestamp();
            }

            fn leaseInTransaction(ptr: *anyopaque) bool {
                const self: *Lease = @ptrCast(@alignCast(ptr));
                return self.inner().inTransaction();
            }

            fn leaseBeginSavepoint(ptr: *anyopaque, name: []const u8) driver.Error!driver.Tx {
                const self: *Lease = @ptrCast(@alignCast(ptr));
                const tx = try self.inner().beginSavepoint(name);
                return self.pool.wrapStatsTx(tx, null, false);
            }
        };

        /// Borrow one connection and wrap it in a `Lease`.
        pub fn lease(self: *Self) !Lease {
            return .{ .pool = self, .conn = try self.borrow() };
        }

        /// `lease` bounded by `ctx`: the deadline bounds the borrow wait and
        /// `ctx.stats.wait_us` records it (including a timed-out wait).
        /// `ctx = null` behaves as `lease()`.
        pub fn leaseCtx(self: *Self, ctx: ?*const driver.ExecutionContext) !Lease {
            const qstats: ?*driver.QueryStats = if (ctx) |cx| cx.stats else null;
            const conn = try self.borrowWithStats(ctx, qstats);
            return .{ .pool = self, .conn = conn };
        }

        fn borrowForDriver(self: *Self) driver.Error!*D {
            return self.borrow();
        }

        const PooledTx = struct {
            pool: *Self,
            conn: *D,
            tx: driver.Tx,
            state: enum { active, committed, rolled_back } = .active,
            /// Per-request counters captured from the `ExecutionContext` passed
            /// to `beginTxCtx`; statements through this transaction also flow
            /// through `tx_stats`.
            stats: ?*driver.QueryStats = null,
            tx_stats: TxStatsDriver = undefined,
        };

        /// Driver wrapper handed to `TxClient` as `tx.inner` so statements run
        /// inside a pooled transaction are counted in `QueryStats` too.
        const TxStatsDriver = struct {
            pool: *Self,
            inner: driver.Driver,
            stats: ?*driver.QueryStats,

            const vtable = driver.Driver.VTable{
                .exec = txExec,
                .query = txQuery,
                .prepareCheck = txPrepareCheck,
                .beginTx = txBeginTx,
                .beginTxCtx = txBeginTxCtx,
                .close = txClose,
                .dialect = txDialect,
                .ping = txPing,
                .inTransaction = txInTransaction,
                .beginSavepoint = txBeginSavepoint,
            };

            fn txExec(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext, sql_text: []const u8, args: []const Value) driver.Error!driver.Result {
                const self: *TxStatsDriver = @ptrCast(@alignCast(ptr));
                const timing = self.stats != null or self.pool.options.slow_query_threshold_ms > 0;
                if (self.stats) |st| st.execs += 1;
                const start = if (timing) driver.monotonicNs() else 0;
                const res = self.inner.execCtx(ctx, sql_text, args);
                if (timing) {
                    if (self.stats) |st| st.query_us += elapsedUsSince(start);
                    self.pool.reportSlowQuery(sql_text, elapsedMsSince(start));
                }
                return res;
            }

            fn txQuery(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext, sql_text: []const u8, args: []const Value) driver.Error!driver.Rows {
                const self: *TxStatsDriver = @ptrCast(@alignCast(ptr));
                const timing = self.stats != null or self.pool.options.slow_query_threshold_ms > 0;
                if (self.stats) |st| st.queries += 1;
                const start = if (timing) driver.monotonicNs() else 0;
                const res = self.inner.queryCtx(ctx, sql_text, args);
                if (timing) {
                    if (self.stats) |st| st.query_us += elapsedUsSince(start);
                    self.pool.reportSlowQuery(sql_text, elapsedMsSince(start));
                }
                return res;
            }

            fn txPrepareCheck(ptr: *anyopaque, allocator: std.mem.Allocator, sql_text: []const u8, args: []const Value, out: *driver.CheckReport) driver.Error!void {
                const self: *TxStatsDriver = @ptrCast(@alignCast(ptr));
                return self.inner.prepareCheck(allocator, sql_text, args, out);
            }

            fn txBeginTx(ptr: *anyopaque) driver.Error!driver.Tx {
                const self: *TxStatsDriver = @ptrCast(@alignCast(ptr));
                return self.inner.beginTx();
            }

            fn txBeginTxCtx(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext) driver.Error!driver.Tx {
                const self: *TxStatsDriver = @ptrCast(@alignCast(ptr));
                return self.inner.beginTxCtx(ctx);
            }

            fn txClose(ptr: *anyopaque) void {
                const self: *TxStatsDriver = @ptrCast(@alignCast(ptr));
                self.inner.close();
            }

            fn txDialect(ptr: *anyopaque) Dialect {
                const self: *TxStatsDriver = @ptrCast(@alignCast(ptr));
                return self.inner.dialect();
            }

            fn txPing(ptr: *anyopaque) driver.Error!void {
                const self: *TxStatsDriver = @ptrCast(@alignCast(ptr));
                return self.inner.ping();
            }

            fn txInTransaction(ptr: *anyopaque) bool {
                const self: *TxStatsDriver = @ptrCast(@alignCast(ptr));
                return self.inner.inTransaction();
            }

            fn txBeginSavepoint(ptr: *anyopaque, name: []const u8) driver.Error!driver.Tx {
                const self: *TxStatsDriver = @ptrCast(@alignCast(ptr));
                const tx = try self.inner.beginSavepoint(name);
                return self.pool.wrapStatsTx(tx, self.stats, false);
            }
        };

        /// Wrapped transaction/savepoint handle returned when `QueryStats`
        /// or slow-query observation needs a `TxStatsDriver` in front of the
        /// inner handle. `count_tx` separates a real transaction (its commit
        /// and rollback update `tx_commit` / `tx_rollback`) from a savepoint
        /// (statements are observed, but releasing a savepoint is not a commit).
        const StatsTx = struct {
            allocator: std.mem.Allocator,
            tx: driver.Tx,
            stats: ?*driver.QueryStats = null,
            count_tx: bool = false,
            stats_driver: TxStatsDriver = undefined,
        };

        /// Wrap a transaction or savepoint so statements run through it are
        /// observed by `QueryStats` (when `qstats` is set) and by the pool's
        /// slow-query callback. Without either, `tx` is returned unchanged:
        /// the allocation is avoided unless something is actually observed.
        ///
        /// Used by `Lease.asDriver()` (`beginTx`, `beginSavepoint`) and by
        /// `TxStatsDriver.beginSavepoint`, so a savepoint nested inside a
        /// pooled transaction (including `TxClient`'s re-entrant `beginTx`
        /// degradation) keeps the enclosing transaction's stats and slow-query
        /// observation.
        fn wrapStatsTx(self: *Self, tx: driver.Tx, qstats: ?*driver.QueryStats, count_tx: bool) driver.Error!driver.Tx {
            if (qstats == null and self.options.slow_query_threshold_ms == 0) return tx;
            const wrapper = self.allocator.create(StatsTx) catch {
                tx.rollback() catch {};
                tx.deinit();
                return error.OutOfMemory;
            };
            wrapper.* = .{
                .allocator = self.allocator,
                .tx = tx,
                .stats = qstats,
                .count_tx = count_tx,
                .stats_driver = .{ .pool = self, .inner = tx.inner, .stats = qstats },
            };
            return .{
                .inner = .{ .ptr = &wrapper.stats_driver, .vtable = &TxStatsDriver.vtable },
                .commitFn = statsTxCommit,
                .rollbackFn = statsTxRollback,
                .deinitFn = statsTxDeinit,
                .savepointFn = if (tx.savepointFn != null) statsTxSavepoint else null,
                .savepointRollbackFn = if (tx.savepointRollbackFn != null) statsTxSavepointRollback else null,
                .savepointReleaseFn = if (tx.savepointReleaseFn != null) statsTxSavepointRelease else null,
                .ptr = wrapper,
            };
        }

        fn statsTxCommit(ptr: *anyopaque) driver.Error!void {
            const w: *StatsTx = @ptrCast(@alignCast(ptr));
            try w.tx.commit();
            if (w.count_tx) {
                if (w.stats) |st| st.tx_commit += 1;
            }
        }

        fn statsTxRollback(ptr: *anyopaque) driver.Error!void {
            const w: *StatsTx = @ptrCast(@alignCast(ptr));
            try w.tx.rollback();
            if (w.count_tx) {
                if (w.stats) |st| st.tx_rollback += 1;
            }
        }

        fn statsTxDeinit(ptr: *anyopaque) void {
            const w: *StatsTx = @ptrCast(@alignCast(ptr));
            w.tx.deinit();
            w.allocator.destroy(w);
        }

        fn statsTxSavepoint(ptr: *anyopaque, name: []const u8) driver.Error!void {
            const w: *StatsTx = @ptrCast(@alignCast(ptr));
            return w.tx.savepointFn.?(w.tx.ptr, name);
        }

        fn statsTxSavepointRollback(ptr: *anyopaque, name: []const u8) driver.Error!void {
            const w: *StatsTx = @ptrCast(@alignCast(ptr));
            return w.tx.savepointRollbackFn.?(w.tx.ptr, name);
        }

        fn statsTxSavepointRelease(ptr: *anyopaque, name: []const u8) driver.Error!void {
            const w: *StatsTx = @ptrCast(@alignCast(ptr));
            return w.tx.savepointReleaseFn.?(w.tx.ptr, name);
        }

        /// Query rows wrapper that holds the borrowed connection until
        /// `deinit()`, so callers can safely iterate rows without another
        /// thread reusing the connection (and its prepared statements).
        const PooledRows = struct {
            pool: *Self,
            conn: *D,
            inner: driver.Rows,

            fn next(ptr: *anyopaque) ?driver.Row {
                const self: *PooledRows = @ptrCast(@alignCast(ptr));
                return self.inner.next();
            }

            fn nextError(ptr: *anyopaque) ?driver.Error {
                const self: *PooledRows = @ptrCast(@alignCast(ptr));
                if (self.inner.vtable.nextError) |ne| return ne(self.inner.ptr);
                return null;
            }

            fn deinit(ptr: *anyopaque) void {
                const self: *PooledRows = @ptrCast(@alignCast(ptr));
                self.inner.deinit();
                self.pool.release(self.conn);
                self.pool.allocator.destroy(self);
            }
        };

        const pooled_rows_vtable = driver.Rows.VTable{
            .next = PooledRows.next,
            .deinit = PooledRows.deinit,
            .nextError = PooledRows.nextError,
        };

        fn pooledCommit(ptr: *anyopaque) driver.Error!void {
            const wrapper: *PooledTx = @ptrCast(@alignCast(ptr));
            if (wrapper.state != .active) return error.TxFailed;
            try wrapper.tx.commit();
            if (wrapper.stats) |st| st.tx_commit += 1;
            wrapper.state = .committed;
        }

        fn pooledRollback(ptr: *anyopaque) driver.Error!void {
            const wrapper: *PooledTx = @ptrCast(@alignCast(ptr));
            if (wrapper.state != .active) return;
            try wrapper.tx.rollback();
            if (wrapper.stats) |st| st.tx_rollback += 1;
            wrapper.state = .rolled_back;
        }

        fn pooledTxDeinit(ptr: *anyopaque) void {
            const wrapper: *PooledTx = @ptrCast(@alignCast(ptr));
            wrapper.tx.deinit();
            wrapper.pool.release(wrapper.conn);
            wrapper.pool.allocator.destroy(wrapper);
        }

        fn pooledSavepoint(ptr: *anyopaque, name: []const u8) driver.Error!void {
            const wrapper: *PooledTx = @ptrCast(@alignCast(ptr));
            if (wrapper.state != .active) return error.TxFailed;
            return wrapper.tx.savepointFn.?(wrapper.tx.ptr, name);
        }

        fn pooledSavepointRollback(ptr: *anyopaque, name: []const u8) driver.Error!void {
            const wrapper: *PooledTx = @ptrCast(@alignCast(ptr));
            if (wrapper.state != .active) return error.TxFailed;
            return wrapper.tx.savepointRollbackFn.?(wrapper.tx.ptr, name);
        }

        fn pooledSavepointRelease(ptr: *anyopaque, name: []const u8) driver.Error!void {
            const wrapper: *PooledTx = @ptrCast(@alignCast(ptr));
            if (wrapper.state != .active) return error.TxFailed;
            return wrapper.tx.savepointReleaseFn.?(wrapper.tx.ptr, name);
        }

        fn mergeExecutionContext(pool: *Self, ctx: ?*const driver.ExecutionContext) driver.ExecutionContext {
            var merged: driver.ExecutionContext = .{};
            if (ctx) |cx| {
                merged.deadline_ns = cx.deadline_ns;
                merged.stats = cx.stats;
            }
            if (merged.deadline_ns == null) {
                if (pool.options.query_timeout_ms) |ms| {
                    merged.deadline_ns = driver.monotonicNs() + @as(i64, ms) * std.time.ns_per_ms;
                }
            }
            return merged;
        }

        fn elapsedUsSince(start_ns: i64) u64 {
            const now = driver.monotonicNs();
            if (now <= start_ns) return 0;
            return @intCast(@divTrunc(now - start_ns, std.time.ns_per_us));
        }

        fn elapsedMsSince(start_ns: i64) u64 {
            const now = driver.monotonicNs();
            if (now <= start_ns) return 0;
            return @intCast(@divTrunc(now - start_ns, std.time.ns_per_ms));
        }

        /// Deliver `Options.metrics.onSlowQuery` for a statement that took
        /// `elapsed_ms`. Shared by every handle the pool hands out
        /// (`asDriver()`, `Lease.asDriver()`, pooled transactions) so slow
        /// query accounting does not depend on which one issued the SQL.
        fn reportSlowQuery(self: *Self, sql_text: []const u8, elapsed_ms: u64) void {
            if (self.options.slow_query_threshold_ms == 0) return;
            if (elapsed_ms < self.options.slow_query_threshold_ms) return;
            if (self.options.metrics.onSlowQuery) |cb| cb(self.options.metrics.context, sql_text, elapsed_ms);
        }

        fn recordWait(qstats: ?*driver.QueryStats, started: bool, start_ns: i64) void {
            if (!started) return;
            if (qstats) |st| st.wait_us += elapsedUsSince(start_ns);
        }

        /// Borrow for a stats-instrumented path, recording the wait even when
        /// the borrow fails: a request that timed out waiting for a connection
        /// should show that time in `wait_us`, not zero.
        fn borrowWithStats(self: *Self, ctx: ?*const driver.ExecutionContext, qstats: ?*driver.QueryStats) driver.Error!*D {
            const started = qstats != null;
            const start_ns = if (started) driver.monotonicNs() else 0;
            const conn = self.borrowCtx(ctx) catch |err| {
                recordWait(qstats, started, start_ns);
                return err;
            };
            recordWait(qstats, started, start_ns);
            return conn;
        }

        fn recordQueryDuration(qstats: ?*driver.QueryStats, start_ns: i64) void {
            if (qstats) |st| st.query_us += elapsedUsSince(start_ns);
        }

        fn driverExec(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext, query_sql: []const u8, args: []const Value) driver.Error!driver.Result {
            const pool: *Self = @ptrCast(@alignCast(ptr));
            // The deadline is computed *before* borrowing so it covers the
            // wait for a connection: previously the statement's budget only
            // started once a connection had been found, so on a saturated pool
            // twelve statements each waited out `max_wait_ms` and then ran with
            // the time already spent (`ZENT_IMPROVEMENTS.md` item 3).
            var merged = pool.mergeExecutionContext(ctx);
            const ctx_ptr: ?*const driver.ExecutionContext = if (merged.deadline_ns != null or merged.stats != null) &merged else null;
            const qstats = merged.stats;
            const conn = try pool.borrowWithStats(ctx_ptr, qstats);
            if (qstats) |st| st.execs += 1;
            defer pool.release(conn);
            if (pool.options.slow_query_threshold_ms > 0) {
                const start = std.Io.Clock.Timestamp.now(pool.io, .awake);
                const q_start = if (qstats != null) driver.monotonicNs() else 0;
                const result = conn.asDriver().execCtx(ctx_ptr, query_sql, args);
                const elapsed_ms: u64 = @intCast(start.untilNow(pool.io).raw.toMilliseconds());
                recordQueryDuration(qstats, q_start);
                pool.reportSlowQuery(query_sql, elapsed_ms);
                return result;
            }
            const q_start = if (qstats != null) driver.monotonicNs() else 0;
            const result = conn.asDriver().execCtx(ctx_ptr, query_sql, args);
            recordQueryDuration(qstats, q_start);
            return result;
        }

        fn driverQuery(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext, query_sql: []const u8, args: []const Value) driver.Error!driver.Rows {
            const pool: *Self = @ptrCast(@alignCast(ptr));
            var merged = pool.mergeExecutionContext(ctx);
            const ctx_ptr: ?*const driver.ExecutionContext = if (merged.deadline_ns != null or merged.stats != null) &merged else null;
            const qstats = merged.stats;
            const conn = try pool.borrowWithStats(ctx_ptr, qstats);
            if (qstats) |st| st.queries += 1;
            const result = if (pool.options.slow_query_threshold_ms > 0) blk: {
                const start = std.Io.Clock.Timestamp.now(pool.io, .awake);
                const q_start = if (qstats != null) driver.monotonicNs() else 0;
                const inner = conn.asDriver().queryCtx(ctx_ptr, query_sql, args);
                const elapsed_ms: u64 = @intCast(start.untilNow(pool.io).raw.toMilliseconds());
                recordQueryDuration(qstats, q_start);
                pool.reportSlowQuery(query_sql, elapsed_ms);
                break :blk inner;
            } else blk: {
                const q_start = if (qstats != null) driver.monotonicNs() else 0;
                const inner = conn.asDriver().queryCtx(ctx_ptr, query_sql, args);
                recordQueryDuration(qstats, q_start);
                break :blk inner;
            };

            // 关键：Rows 持有连接直到 deinit。若在此 release，调用方迭代 Rows 时
            // 连接已回池，另一线程借出执行查询（预编译缓存驱逐 stmt）→ use-after-free。
            const inner = result catch |err| {
                pool.release(conn);
                return err;
            };
            const wrapper = pool.allocator.create(PooledRows) catch {
                inner.deinit();
                pool.release(conn);
                return error.OutOfMemory;
            };
            wrapper.* = .{ .pool = pool, .conn = conn, .inner = inner };
            return .{ .ptr = wrapper, .vtable = &pooled_rows_vtable };
        }

        fn driverPrepareCheck(ptr: *anyopaque, allocator: std.mem.Allocator, sql: []const u8, args: []const Value, out: *driver.CheckReport) driver.Error!void {
            const pool: *Self = @ptrCast(@alignCast(ptr));
            const conn = try pool.borrowForDriver();
            defer pool.release(conn);
            return conn.asDriver().prepareCheck(allocator, sql, args, out);
        }

        fn driverBeginTx(ptr: *anyopaque) driver.Error!driver.Tx {
            const pool: *Self = @ptrCast(@alignCast(ptr));
            return beginTxWithCtx(pool, null);
        }

        fn driverBeginTxCtx(ptr: *anyopaque, ctx: ?*const driver.ExecutionContext) driver.Error!driver.Tx {
            const pool: *Self = @ptrCast(@alignCast(ptr));
            return beginTxWithCtx(pool, ctx);
        }

        /// Acquiring a transaction is a borrow plus a `BEGIN`, and the borrow is
        /// the part that can block. With a deadline in `ctx` it is bounded by
        /// that deadline: a request with 200 ms left must fail there rather than
        /// queue for `max_wait_ms` behind a saturated pool and then run its
        /// statements with no time left. Without one the pool's `max_wait_ms`
        /// applies, exactly as `borrow` would.
        fn beginTxWithCtx(pool: *Self, ctx: ?*const driver.ExecutionContext) driver.Error!driver.Tx {
            const qstats: ?*driver.QueryStats = if (ctx) |cx| cx.stats else null;
            const conn = try pool.borrowWithStats(ctx, qstats);
            errdefer pool.release(conn);

            const tx = try conn.asDriver().beginTxCtx(ctx);
            errdefer tx.deinit();
            if (qstats) |st| st.tx_begin += 1;

            const wrapper = try pool.allocator.create(PooledTx);
            errdefer pool.allocator.destroy(wrapper);
            wrapper.* = .{
                .pool = pool,
                .conn = conn,
                .tx = tx,
                .stats = qstats,
                .tx_stats = .{ .pool = pool, .inner = tx.inner, .stats = qstats },
            };

            return .{
                .inner = .{ .ptr = &wrapper.tx_stats, .vtable = &TxStatsDriver.vtable },
                .commitFn = pooledCommit,
                .rollbackFn = pooledRollback,
                .deinitFn = pooledTxDeinit,
                .savepointFn = if (tx.savepointFn != null) pooledSavepoint else null,
                .savepointRollbackFn = if (tx.savepointRollbackFn != null) pooledSavepointRollback else null,
                .savepointReleaseFn = if (tx.savepointReleaseFn != null) pooledSavepointRelease else null,
                .ptr = wrapper,
            };
        }

        fn driverBeginSavepoint(ptr: *anyopaque, name: []const u8) driver.Error!driver.Tx {
            const pool: *Self = @ptrCast(@alignCast(ptr));
            const conn = try pool.borrowForDriver();
            errdefer pool.release(conn);

            const tx = try conn.asDriver().beginSavepoint(name);
            errdefer tx.deinit();

            const wrapper = try pool.allocator.create(PooledTx);
            errdefer pool.allocator.destroy(wrapper);
            wrapper.* = .{
                .pool = pool,
                .conn = conn,
                .tx = tx,
                .stats = null,
                .tx_stats = .{ .pool = pool, .inner = tx.inner, .stats = null },
            };

            return .{
                .inner = .{ .ptr = &wrapper.tx_stats, .vtable = &TxStatsDriver.vtable },
                .commitFn = pooledCommit,
                .rollbackFn = pooledRollback,
                .deinitFn = pooledTxDeinit,
                .savepointFn = if (tx.savepointFn != null) pooledSavepoint else null,
                .savepointRollbackFn = if (tx.savepointRollbackFn != null) pooledSavepointRollback else null,
                .savepointReleaseFn = if (tx.savepointReleaseFn != null) pooledSavepointRelease else null,
                .ptr = wrapper,
            };
        }

        fn driverClose(ptr: *anyopaque) void {
            const pool: *Self = @ptrCast(@alignCast(ptr));
            pool.deinit();
        }

        fn driverDialect(ptr: *anyopaque) Dialect {
            // Cached during init; no need to borrow a connection.
            const pool: *Self = @ptrCast(@alignCast(ptr));
            return pool.dialect;
        }

        fn driverPing(ptr: *anyopaque) driver.Error!void {
            const pool: *Self = @ptrCast(@alignCast(ptr));
            const conn = try pool.borrowForDriver();
            defer pool.release(conn);
            return pool.pingConnection(conn);
        }

        // ConnPool.asDriver() is not bound to a single connection and never
        // holds an ambient transaction: idle connections are cleaned by
        // release() before returning to the pool, and active transactions run
        // on the single-connection Driver inside `driver.Tx`. Borrowing here
        // would ignore the caller's ExecutionContext deadline in beginTxCtx
        // and block up to max_wait_ms on a saturated pool.
        fn driverInTransaction(_: *anyopaque) bool {
            return false;
        }

        const driver_vtable = driver.Driver.VTable{
            .exec = driverExec,
            .query = driverQuery,
            .prepareCheck = driverPrepareCheck,
            .beginTx = driverBeginTx,
            .beginTxCtx = driverBeginTxCtx,
            .beginSavepoint = driverBeginSavepoint,
            .close = driverClose,
            .dialect = driverDialect,
            .ping = driverPing,
            .inTransaction = driverInTransaction,
        };
    };
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "ConnPool warms up and reuses connections" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 2,
        .max_connections = 4,
    });
    defer pool.deinit();

    try std.testing.expectEqual(@as(usize, 2), pool.all.items.len);
    try std.testing.expectEqual(@as(usize, 2), pool.available.items.len);

    const c1 = try pool.borrow();
    try std.testing.expectEqual(@as(usize, 1), pool.available.items.len);
    pool.release(c1);
    try std.testing.expectEqual(@as(usize, 2), pool.available.items.len);
}

test "ConnPool enables statement cache by default" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
    });
    defer pool.deinit();

    const conn = try pool.borrow();
    try std.testing.expect(conn.cache != null);
    _ = try conn.exec("CREATE TABLE cache_pool (id INTEGER)", &.{});
    _ = try conn.exec("INSERT INTO cache_pool VALUES (?)", &.{.{ .int = 1 }});
    var rows = try conn.query("SELECT id FROM cache_pool WHERE id = ?", &.{.{ .int = 1 }});
    rows.deinit();
    rows = try conn.query("SELECT id FROM cache_pool WHERE id = ?", &.{.{ .int = 1 }});
    rows.deinit();
    const stats = conn.cacheStats() orelse return error.TestUnexpectedResult;
    try std.testing.expect(stats.hits >= 1);
    pool.release(conn);

    var plain = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .statement_cache = false,
    });
    defer plain.deinit();
    const bare = try plain.borrow();
    try std.testing.expect(bare.cache == null);
    plain.release(bare);
}

test "ConnPool lease holds one connection across statements" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 2,
        .health_check_on_borrow = false,
    });
    defer pool.deinit();

    var held = try pool.lease();
    defer held.release();
    const first = held.conn.?;
    _ = try held.asDriver().exec("CREATE TABLE lease_t (id INTEGER)", &.{});
    _ = try held.asDriver().exec("INSERT INTO lease_t VALUES (1)", &.{});
    try std.testing.expect(held.conn.? == first);
    try std.testing.expectEqual(@as(usize, 1), pool.stats().in_use);
    held.release();
    try std.testing.expect(held.conn == null);
    try std.testing.expectEqual(@as(usize, 0), pool.stats().in_use);
    held.release();
}

test "ConnPool session reset drops a leftover temp table" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
    });
    defer pool.deinit();

    {
        const conn = try pool.borrow();
        _ = try conn.exec("CREATE TEMP TABLE leak_t (id INTEGER)", &.{});
        pool.release(conn);
    }
    {
        const conn = try pool.borrow();
        defer pool.release(conn);
        var rows = try conn.query("SELECT count(*) FROM sqlite_temp_master WHERE name = 'leak_t'", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.TestUnexpectedResult;
        if (rows.nextError()) |err| return err;
        try std.testing.expectEqual(@as(i64, 0), row.getInt(0).?);
    }

    var keep = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .reset_session_on_release = false,
    });
    defer keep.deinit();
    {
        const conn = try keep.borrow();
        _ = try conn.exec("CREATE TEMP TABLE leak_t (id INTEGER)", &.{});
        keep.release(conn);
    }
    {
        const conn = try keep.borrow();
        defer keep.release(conn);
        var rows = try conn.query("SELECT count(*) FROM sqlite_temp_master WHERE name = 'leak_t'", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.TestUnexpectedResult;
        if (rows.nextError()) |err| return err;
        try std.testing.expectEqual(@as(i64, 1), row.getInt(0).?);
    }
}

test "ConnPool asDriver exec and query reuse connection" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 2,
    });
    defer pool.deinit();

    const drv = pool.asDriver();
    _ = try drv.exec("CREATE TABLE t (id INTEGER)", &.{});
    _ = try drv.exec("INSERT INTO t (id) VALUES (?)", &.{.{ .int = 42 }});

    var rows = try drv.query("SELECT id FROM t", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 42), row.getInt(0).?);
}

test "ConnPool transaction holds connection" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
    });
    defer pool.deinit();

    const drv = pool.asDriver();
    _ = try drv.exec("CREATE TABLE t (id INTEGER)", &.{});

    var tx = try drv.beginTx();
    _ = try tx.exec("INSERT INTO t (id) VALUES (?)", &.{.{ .int = 1 }});
    try tx.commit();
    tx.deinit();

    // Pool should have released the connection after tx.deinit.
    try std.testing.expectEqual(@as(usize, 1), pool.available.items.len);
}

test "ConnPool rolls back leaked transaction on release" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
    });
    defer pool.deinit();

    const drv = pool.asDriver();
    _ = try drv.exec("CREATE TABLE t (id INTEGER)", &.{});

    // Begin a transaction directly on the pooled driver and deliberately
    // leak it by calling deinit before commit/rollback.
    var tx = try drv.beginTx();
    _ = try tx.exec("INSERT INTO t (id) VALUES (?)", &.{.{ .int = 1 }});
    tx.deinit();

    // The leaked transaction should have been rolled back, so the row is gone.
    var rows = try drv.query("SELECT COUNT(*) FROM t", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 0), row.getInt(0).?);
}

test "ConnPool exhausted returns PoolExhausted without wait" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .max_wait_ms = 0,
        .max_retries = 0,
    });
    defer pool.deinit();

    const c1 = try pool.borrow();
    try std.testing.expectError(error.PoolExhausted, pool.borrow());
    pool.release(c1);
}

test "ConnPool.Options.productionRecommended queues on saturation" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var opts = ConnPool(SQLiteDriver).Options.productionRecommended();
    try std.testing.expectEqual(@as(u32, 2_000), opts.max_wait_ms);
    try std.testing.expect(opts.health_check_on_borrow);
    try std.testing.expectEqual(@as(u64, 5_000), opts.health_check_interval_ms);
    // Safe default: PostgreSQL resets evict cached prepared statements.
    try std.testing.expect(!opts.preserve_prepared_on_reset);
    opts.connect = struct {
        fn f(a: std.mem.Allocator) !SQLiteDriver {
            return SQLiteDriver.open(a, ":memory:");
        }
    }.f;
    opts.min_connections = 1;
    opts.max_connections = 1;
    opts.max_retries = 0;
    opts.health_check_on_borrow = false;
    var pool = try ConnPool(SQLiteDriver).init(allocator, opts);
    defer pool.deinit();

    const c1 = try pool.borrow();
    // Budget is short so the test stays fast; still the waiting path, not the
    // non-blocking PoolExhausted cliff.
    try std.testing.expectError(error.PoolWaitTimeout, pool.borrowWithTimeout(20));
    pool.release(c1);
}

test "ConnPool.Options.with overlays named fields" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const base = ConnPool(SQLiteDriver).Options.productionRecommended();
    const opts = base.with(.{ .min_connections = 2, .max_connections = 8, .max_wait_ms = 500 });
    try std.testing.expectEqual(@as(usize, 2), opts.min_connections);
    try std.testing.expectEqual(@as(usize, 8), opts.max_connections);
    try std.testing.expectEqual(@as(u32, 500), opts.max_wait_ms);
    // Untouched production defaults remain.
    try std.testing.expect(opts.health_check_on_borrow);
    try std.testing.expectEqual(@as(u32, 300), opts.max_idle_secs);
}

test "ConnPool.pingIdleConnections returns after one pass over healthy idles" {
    // Issue #9: appending a healthy entry back into `available` used to make
    // the pop-until-empty loop re-select it forever. A pool with min=max=1
    // that never returns is the minimal hang.
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 2,
        .max_connections = 2,
        .max_retries = 0,
        .health_check_on_borrow = false,
        .io = std.testing.io,
    });
    defer pool.deinit();

    try std.testing.expectEqual(@as(usize, 2), pool.stats().available);
    const healthy = pool.pingIdleConnections();
    try std.testing.expectEqual(@as(usize, 2), healthy);
    try std.testing.expectEqual(@as(usize, 2), pool.stats().available);
    // A second pass must also finish (idempotent, no leftover "already pinged"
    // state that would stall a timer-driven caller).
    try std.testing.expectEqual(@as(usize, 2), pool.pingIdleConnections());
}

test "ConnPool.reapIdleConnections keeps min_connections floor" {
    // Issue #10: a timer-driven reap used to empty a warm pool (2 → 0).
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 2,
        .max_connections = 4,
        .max_retries = 0,
        .health_check_on_borrow = false,
        .io = std.testing.io,
    });
    defer pool.deinit();

    // Grow past the floor: hold the warm pair so the next borrows open new
    // connections (releasing idle ones alone never raises `all.len`).
    var warm: [2]*SQLiteDriver = undefined;
    for (&warm) |*slot| slot.* = try pool.borrow();
    var extra: [2]*SQLiteDriver = undefined;
    for (&extra) |*slot| slot.* = try pool.borrow();
    for (extra) |c| pool.release(c);
    for (warm) |c| pool.release(c);
    try std.testing.expectEqual(@as(usize, 4), pool.stats().total);

    const io = pool.io;
    pool.mutex.lockUncancelable(io);
    const now = unixTimestamp();
    for (pool.available.items) |entry| entry.idle_since = now - 60;
    pool.mutex.unlock(io);

    const reaped = pool.reapIdleConnections(1);
    try std.testing.expectEqual(@as(usize, 2), reaped);
    try std.testing.expectEqual(@as(usize, 2), pool.stats().total);
    try std.testing.expectEqual(@as(usize, 2), pool.stats().available);

    // A second pass at the floor reaps nothing.
    pool.mutex.lockUncancelable(io);
    for (pool.available.items) |entry| entry.idle_since = unixTimestamp() - 60;
    pool.mutex.unlock(io);
    try std.testing.expectEqual(@as(usize, 0), pool.reapIdleConnections(1));
    try std.testing.expectEqual(@as(usize, 2), pool.stats().total);
}

test "ConnPool.ensureMinConnections refills after forced drop under floor" {
    // Issue #10: public refill API when a failed ping / lifetime eviction left
    // the pool under min (reap itself now floors, so this exercises the
    // unlock-open path with a manual unlink).
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 2,
        .max_connections = 4,
        .max_retries = 0,
        .health_check_on_borrow = false,
        .io = std.testing.io,
    });
    defer pool.deinit();

    // Drop both warm connections the way a failed ping would.
    var doomed: std.ArrayListUnmanaged(*ConnPool(SQLiteDriver).PooledEntry) = .empty;
    defer doomed.deinit(allocator);
    const io = pool.io;
    pool.mutex.lockUncancelable(io);
    while (pool.available.items.len > 0) {
        const entry = pool.available.items[pool.available.items.len - 1];
        pool.unlinkForDestroy(entry, &doomed);
    }
    pool.mutex.unlock(io);
    pool.destroyConnections(&doomed);
    try std.testing.expectEqual(@as(usize, 0), pool.stats().total);

    const added = try pool.ensureMinConnections();
    try std.testing.expectEqual(@as(usize, 2), added);
    try std.testing.expectEqual(@as(usize, 2), pool.stats().total);
    try std.testing.expectEqual(@as(usize, 2), pool.stats().available);
    // Idempotent once at the floor.
    try std.testing.expectEqual(@as(usize, 0), try pool.ensureMinConnections());
}

test "ConnPool metrics hooks fire" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    const Counters = struct {
        borrow: usize = 0,
        release: usize = 0,
        slow_query: usize = 0,
    };
    var counters = Counters{};

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .max_retries = 0,
        .slow_query_threshold_ms = 1,
        .metrics = .{
            .onBorrow = struct {
                fn f(ctx: ?*anyopaque, _: u32) void {
                    const c: *Counters = @ptrCast(@alignCast(ctx));
                    c.borrow += 1;
                }
            }.f,
            .onRelease = struct {
                fn f(ctx: ?*anyopaque) void {
                    const c: *Counters = @ptrCast(@alignCast(ctx));
                    c.release += 1;
                }
            }.f,
            .onSlowQuery = struct {
                fn f(ctx: ?*anyopaque, _: []const u8, _: u64) void {
                    const c: *Counters = @ptrCast(@alignCast(ctx));
                    c.slow_query += 1;
                }
            }.f,
            .context = &counters,
        },
    });
    defer pool.deinit();

    const c1 = try pool.borrow();
    try std.testing.expectEqual(@as(usize, 1), counters.borrow);
    try std.testing.expectEqual(@as(usize, 0), counters.release);

    pool.release(c1);
    try std.testing.expectEqual(@as(usize, 1), counters.borrow);
    try std.testing.expectEqual(@as(usize, 1), counters.release);

    const drv = pool.asDriver();
    const slow_sql = "WITH RECURSIVE cnt(x) AS (VALUES(0) UNION ALL SELECT x + 1 FROM cnt WHERE x < 100000) SELECT sum(x) FROM cnt";
    _ = try drv.exec(slow_sql, &.{});
    try std.testing.expectEqual(@as(usize, 1), counters.slow_query);

    // A `Lease`-backed statement reports through the same hook; the
    // statement-scoped driver is not the only pool handle.
    var lease = try pool.lease();
    defer lease.release();
    _ = try lease.asDriver().exec(slow_sql, &.{});
    try std.testing.expectEqual(@as(usize, 2), counters.slow_query);
    lease.release();

    // A statement inside a pooled transaction is counted the same way.
    {
        var tx = try drv.beginTx();
        defer tx.deinit();
        _ = try tx.exec(slow_sql, &.{});
        try tx.commit();
    }
    try std.testing.expectEqual(@as(usize, 3), counters.slow_query);

    // A transaction opened on a `Lease` follows the same rule even without an
    // `ExecutionContext`: the wrapper exists for slow-query observation, not
    // only for `QueryStats`.
    var lease2 = try pool.lease();
    defer lease2.release();
    {
        var ltx = try lease2.asDriver().beginTx();
        defer ltx.deinit();
        _ = try ltx.exec(slow_sql, &.{});
        try ltx.commit();
    }
    try std.testing.expectEqual(@as(usize, 4), counters.slow_query);

    // A savepoint opened on the lease is wrapped the same way.
    {
        var sp = try lease2.asDriver().beginSavepoint("sp_slow");
        defer sp.deinit();
        _ = try sp.exec(slow_sql, &.{});
        try sp.commit();
    }
    try std.testing.expectEqual(@as(usize, 5), counters.slow_query);
    lease2.release();
}

test "ConnPool reports borrow hold duration through metrics" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    const HoldCounters = struct {
        calls: usize = 0,
        last_hold_ms: u32 = 0,
    };
    var counters = HoldCounters{};

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .metrics = .{
            .onBorrowHold = struct {
                fn f(ctx: ?*anyopaque, hold_ms: u32) void {
                    const c: *HoldCounters = @ptrCast(@alignCast(ctx));
                    c.calls += 1;
                    c.last_hold_ms = hold_ms;
                }
            }.f,
            .context = &counters,
        },
    });
    defer pool.deinit();

    // Statement-scoped borrow/release still reports a (near-zero) hold time.
    const conn = try pool.borrow();
    try std.testing.expectEqual(@as(usize, 0), counters.calls);
    pool.release(conn);
    try std.testing.expectEqual(@as(usize, 1), counters.calls);

    // A lease held across work reports the elapsed milliseconds.
    var lease = try pool.lease();
    pool.io.sleep(std.Io.Duration.fromMilliseconds(15), .awake) catch {};
    lease.release();
    try std.testing.expectEqual(@as(usize, 2), counters.calls);
    try std.testing.expect(counters.last_hold_ms >= 10);
}

test "ConnPool closes connection when bookkeeping allocation fails" {
    const MockDriver = struct {
        pub var opens: usize = 0;
        pub var closes: usize = 0;

        id: usize = 0,

        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        pub fn close(self: *@This()) void {
            _ = self;
            closes += 1;
        }

        fn mockExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            unreachable;
        }
        fn mockQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
            unreachable;
        }
        fn mockBeginTx(_: *anyopaque) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) driver.Error!void {
            unreachable;
        }
        fn mockInTransaction(_: *anyopaque) bool {
            unreachable;
        }

        const vtable = driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };

    MockDriver.opens = 0;
    MockDriver.closes = 0;

    const allocator = std.testing.allocator;
    var pool = try ConnPool(MockDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !MockDriver {
                _ = a;
                MockDriver.opens += 1;
                return MockDriver{};
            }
        }.f,
        .min_connections = 1,
        .max_connections = 2,
        .health_check_on_borrow = false,
    });
    defer pool.deinit();

    // Make the next entry allocation fail: the freshly-opened connection must
    // be closed exactly once and no entry added to `all`.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    pool.allocator = failing.allocator();

    const all_len_before = pool.all.items.len;
    try std.testing.expectError(error.OutOfMemory, pool.addConnection());

    try std.testing.expectEqual(@as(usize, all_len_before), pool.all.items.len);
    try std.testing.expectEqual(@as(usize, 1), MockDriver.closes);
    try std.testing.expectEqual(@as(usize, 2), MockDriver.opens);

    pool.allocator = allocator;
}

test "ConnPool closes connection once when available.append fails" {
    const MockDriver = struct {
        pub var opens: usize = 0;
        pub var closes: usize = 0;

        id: usize = 0,

        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        pub fn close(self: *@This()) void {
            _ = self;
            closes += 1;
        }

        fn mockExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            unreachable;
        }
        fn mockQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
            unreachable;
        }
        fn mockBeginTx(_: *anyopaque) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) driver.Error!void {
            unreachable;
        }
        fn mockInTransaction(_: *anyopaque) bool {
            unreachable;
        }

        const vtable = driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };

    MockDriver.opens = 0;
    MockDriver.closes = 0;

    const allocator = std.testing.allocator;
    var pool = try ConnPool(MockDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !MockDriver {
                _ = a;
                MockDriver.opens += 1;
                return MockDriver{};
            }
        }.f,
        .min_connections = 1,
        .max_connections = 2,
        .health_check_on_borrow = false,
    });
    defer pool.deinit();

    // Force the next available.append to allocate by freeing the available
    // buffer. Entry allocation (#0) and all.append succeed (capacity was
    // reserved during init), so the failure lands on available.append (#1).
    pool.available.shrinkAndFree(allocator, 0);

    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
    pool.allocator = failing.allocator();

    const all_len_before = pool.all.items.len;
    try std.testing.expectError(error.OutOfMemory, pool.addConnection());

    // The pointer must be rolled back and the connection closed exactly once.
    try std.testing.expectEqual(@as(usize, all_len_before), pool.all.items.len);
    try std.testing.expectEqual(@as(usize, 1), MockDriver.closes);
    try std.testing.expectEqual(@as(usize, 2), MockDriver.opens);

    pool.allocator = allocator;
}

test "ConnPool borrow reports OutOfMemory when all.append fails" {
    const MockDriver = struct {
        pub var opens: usize = 0;
        pub var closes: usize = 0;

        id: usize = 0,

        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        pub fn close(self: *@This()) void {
            _ = self;
            closes += 1;
        }

        fn mockExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            unreachable;
        }
        fn mockQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
            unreachable;
        }
        fn mockBeginTx(_: *anyopaque) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) driver.Error!void {
            unreachable;
        }
        fn mockInTransaction(_: *anyopaque) bool {
            return false;
        }

        const vtable = driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };

    MockDriver.opens = 0;
    MockDriver.closes = 0;

    const allocator = std.testing.allocator;
    var pool = try ConnPool(MockDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !MockDriver {
                _ = a;
                MockDriver.opens += 1;
                return MockDriver{};
            }
        }.f,
        .min_connections = 1,
        .max_connections = 2,
        .health_check_on_borrow = false,
        .max_retries = 0,
    });
    defer pool.deinit();

    // Take the warmed connection so the next borrow runs the create path
    // (`available` empty, room below `max_connections`), then free `all`'s
    // spare capacity — init pre-reserves `max_connections`, so without this
    // the create path's all.append would not allocate at all.
    const held = try pool.borrow();
    pool.all.shrinkAndFree(allocator, pool.all.items.len);

    // Entry create (#0) succeeds; all.append's in-place remap is denied
    // (resize_fail_index 0) and its fresh allocation (#1) fails, so the pool
    // must report the OOM itself, not fold it into PoolExhausted.
    var failing = std.testing.FailingAllocator.init(allocator, .{
        .fail_index = 1,
        .resize_fail_index = 0,
    });
    pool.allocator = failing.allocator();

    try std.testing.expectError(error.OutOfMemory, pool.borrow());
    try std.testing.expectEqual(@as(?anyerror, error.OutOfMemory), pool.last_attempt_error);
    try std.testing.expectEqual(@as(usize, 1), pool.all.items.len);
    try std.testing.expectEqual(@as(usize, 1), MockDriver.closes);
    try std.testing.expectEqual(@as(usize, 2), MockDriver.opens);

    pool.allocator = allocator;
    pool.release(held);
}

test "pool retries on exhaustion with backoff" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_retries = 2,
        .retry_backoff_ms = 10,
    });
    defer pool.deinit();

    // Borrow the only connection — exhausts the pool.
    const c1 = try pool.borrow();
    defer pool.release(c1);

    // Second borrow should retry twice and then fail with PoolExhausted.
    try std.testing.expectError(error.PoolExhausted, pool.borrow());
}

test "ConnPool evicts connection on failed health check during borrow" {
    const MockDriver = struct {
        pub var opens: usize = 0;
        pub var closes: usize = 0;
        pub var pings: usize = 0;
        pub var ping_should_fail: bool = false;

        id: usize = 0,

        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        pub fn close(self: *@This()) void {
            _ = self;
            closes += 1;
        }

        fn mockExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            unreachable;
        }
        fn mockQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
            unreachable;
        }
        fn mockBeginTx(_: *anyopaque) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) driver.Error!void {
            pings += 1;
            if (ping_should_fail) return error.ConnectionFailed;
        }
        fn mockInTransaction(_: *anyopaque) bool {
            unreachable;
        }

        const vtable = driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };

    MockDriver.opens = 0;
    MockDriver.closes = 0;
    MockDriver.pings = 0;
    MockDriver.ping_should_fail = true;

    const allocator = std.testing.allocator;
    var pool = try ConnPool(MockDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !MockDriver {
                _ = a;
                MockDriver.opens += 1;
                return MockDriver{};
            }
        }.f,
        .min_connections = 1,
        .max_connections = 2,
        .health_check_on_borrow = true,
        .max_retries = 0,
    });
    defer pool.deinit();

    // The only available connection fails the health check, so it is closed;
    // the pool (which is below its ceiling after that close) opens another, and
    // that fresh connection fails too. The borrow reports the failure it ran
    // into — the ping's own error, which is what `last_attempt_error` carries —
    // rather than `PoolExhausted`: the pool is not out of capacity, it is out of
    // connections that pass their check, and telling the caller "too small"
    // sends it to resize a pool that is not the problem.
    try std.testing.expectError(error.ConnectionFailed, pool.borrow());
    // One ping for the initial idle connection and one for the newly created
    // connection that also failed the health check.
    try std.testing.expectEqual(@as(usize, 2), MockDriver.pings);
    try std.testing.expectEqual(@as(usize, 2), MockDriver.closes);
}

test "a fresh connection failing its health check fails fast, not after the budget" {
    // A health check that fails on a connection the pool has just opened means
    // the server is refusing everything. The borrow used to park on the pool
    // condition variable until `max_wait_ms` ran out — and the failed check is
    // what closed the candidate and freed the room to open another, so with no
    // other borrower in the pool there was nobody left to signal it. The caller
    // spent its whole budget waiting for a wake-up that could not come and was
    // told `PoolWaitTimeout`, not what actually happened. Waiting is worth
    // something only at the ceiling, where another borrower's `release` is what
    // can serve the waiter.
    const MockDriver = struct {
        pub var opens: usize = 0;
        pub var closes: usize = 0;
        pub var pings: usize = 0;

        id: usize = 0,

        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        pub fn close(self: *@This()) void {
            _ = self;
            closes += 1;
        }

        fn mockExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            unreachable;
        }
        fn mockQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
            unreachable;
        }
        fn mockBeginTx(_: *anyopaque) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) driver.Error!void {
            pings += 1;
            return error.PingFailed;
        }
        fn mockInTransaction(_: *anyopaque) bool {
            return false;
        }

        const vtable = driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };

    MockDriver.opens = 0;
    MockDriver.closes = 0;
    MockDriver.pings = 0;

    const allocator = std.testing.allocator;
    const P = ConnPool(MockDriver);
    var pool = try P.init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !MockDriver {
                _ = a;
                MockDriver.opens += 1;
                return MockDriver{};
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = true,
        .max_wait_ms = 5000,
        .max_retries = 0,
    });
    defer pool.deinit();

    const started = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.PingFailed, pool.borrow());
    const elapsed_ms = started.untilNow(pool.io).raw.toMilliseconds();

    // Timing evidence: the budget is 5 s and the failing check has to end the
    // call on its own. A parked borrow would spend every millisecond of it —
    // this pool has one connection and nobody else to release a second one.
    try std.testing.expect(elapsed_ms < 1000);
    // It never parked: no ticket was taken and no wait path was entered.
    try std.testing.expectEqual(@as(usize, 0), pool.wait_tickets.items.len);
    // The two candidates it tried: the warm-up connection, then a fresh one.
    try std.testing.expectEqual(@as(usize, 2), MockDriver.opens);
    try std.testing.expectEqual(@as(usize, 2), MockDriver.pings);
    try std.testing.expectEqual(@as(usize, 2), MockDriver.closes);
    try std.testing.expectEqual(@as(u64, 1), pool.stats().exhausted_total);
}

test "a failed health check is reported as that error, not PoolWaitTimeout" {
    // The reason a caller hears has to be the one the pool ran into. With a
    // budget in effect it used to always be `PoolWaitTimeout` — the budget
    // expiring — because the borrow parked on a signal nobody could send; the
    // health check it actually met never reached the caller, and neither did
    // the metrics callback, which is what a dashboard classifies on. The
    // bounded retries keep the driver's own error.
    const MockDriver = struct {
        pub var opens: usize = 0;
        pub var closes: usize = 0;
        pub var pings: usize = 0;

        id: usize = 0,

        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        pub fn close(self: *@This()) void {
            _ = self;
            closes += 1;
        }

        fn mockExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            unreachable;
        }
        fn mockQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
            unreachable;
        }
        fn mockBeginTx(_: *anyopaque) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) driver.Error!void {
            pings += 1;
            // A driver-level failure that is not named `PingFailed`, so the
            // assertion below cannot pass by the pool substituting a constant.
            return error.ConnectionFailed;
        }
        fn mockInTransaction(_: *anyopaque) bool {
            return false;
        }

        const vtable = driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };
    const OnError = struct {
        fn f(ctx: ?*anyopaque, err: anyerror) void {
            const slot: *?anyerror = @ptrCast(@alignCast(ctx.?));
            slot.* = err;
        }
    };

    MockDriver.opens = 0;
    MockDriver.closes = 0;
    MockDriver.pings = 0;

    const allocator = std.testing.allocator;
    const P = ConnPool(MockDriver);
    var seen: ?anyerror = null;
    var pool = try P.init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !MockDriver {
                _ = a;
                MockDriver.opens += 1;
                return MockDriver{};
            }
        }.f,
        .min_connections = 1,
        .max_connections = 2,
        .health_check_on_borrow = true,
        .max_wait_ms = 5000,
        .max_retries = 2,
        .retry_backoff_ms = 5,
        .metrics = .{ .context = &seen, .onError = OnError.f },
    });
    defer pool.deinit();

    const started = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.ConnectionFailed, pool.borrow());
    const elapsed_ms = started.untilNow(pool.io).raw.toMilliseconds();

    // Same timing evidence as above: 5 s of budget were available and the
    // failing checks, not the budget, ended the call.
    try std.testing.expect(elapsed_ms < 1000);
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionFailed), seen);
    try std.testing.expectEqual(@as(usize, 0), pool.wait_tickets.items.len);
    // One attempt plus `max_retries` retries, each a fresh connection and its
    // check: the retry/backoff path is what the failed attempt went through
    // instead of the wait path.
    try std.testing.expectEqual(@as(usize, 4), MockDriver.opens);
    try std.testing.expectEqual(@as(usize, 4), MockDriver.pings);
    try std.testing.expectEqual(@as(usize, 4), MockDriver.closes);
}

test "a pool at its ceiling still parks, and its budget still ends the borrow" {
    // The other half of the rule: waiting belongs to a pool at its ceiling with
    // everything lent out, where a release is the only thing that can serve the
    // borrower. A failing health check does not change that — a pool with
    // nowhere to put a connection it opened has nothing to hand out — so the
    // wait still happens and `max_wait_ms` still ends it with
    // `PoolWaitTimeout`.
    const MockDriver = struct {
        pub var opens: usize = 0;
        pub var closes: usize = 0;
        pub var pings: usize = 0;
        pub var ping_should_fail: bool = false;

        id: usize = 0,

        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        pub fn close(self: *@This()) void {
            _ = self;
            closes += 1;
        }

        fn mockExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            unreachable;
        }
        fn mockQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
            unreachable;
        }
        fn mockBeginTx(_: *anyopaque) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) driver.Error!void {
            pings += 1;
            if (ping_should_fail) return error.PingFailed;
        }
        fn mockInTransaction(_: *anyopaque) bool {
            // `release` asks this of every connection it takes back.
            return false;
        }

        const vtable = driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };
    const CountWait = struct {
        fn f(ctx: ?*anyopaque) void {
            const waits: *usize = @ptrCast(@alignCast(ctx.?));
            waits.* += 1;
        }
    };

    MockDriver.opens = 0;
    MockDriver.closes = 0;
    MockDriver.pings = 0;
    MockDriver.ping_should_fail = false;

    const allocator = std.testing.allocator;
    const P = ConnPool(MockDriver);
    var waits: usize = 0;
    var pool = try P.init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !MockDriver {
                _ = a;
                MockDriver.opens += 1;
                return MockDriver{};
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = true,
        .max_wait_ms = 200,
        .max_retries = 0,
        .metrics = .{ .context = &waits, .onWait = CountWait.f },
    });
    defer pool.deinit();

    // Take the only connection while the pool still answers its checks, so the
    // second borrow finds the pool at its ceiling.
    const held = try pool.borrow();
    defer pool.release(held);
    try std.testing.expectEqual(@as(usize, 1), MockDriver.pings);

    // Every check from here on fails. The ceiling, not the health check, is
    // what decides whether this borrower waits — it is the state the wait was
    // always meant for.
    MockDriver.ping_should_fail = true;

    const started = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.PoolWaitTimeout, pool.borrow());
    const elapsed_ms = started.untilNow(pool.io).raw.toMilliseconds();

    try std.testing.expect(elapsed_ms >= 150);
    // It really waited — `onWait` fires when a borrower commits to parking —
    // and left no ticket behind for later waiters to defer to.
    try std.testing.expectEqual(@as(usize, 1), waits);
    try std.testing.expectEqual(@as(usize, 0), pool.wait_tickets.items.len);
    // The ceiling held: with nothing to hand out the pool opened no connection
    // and so never reached a health check.
    try std.testing.expectEqual(@as(usize, 1), MockDriver.opens);
    try std.testing.expectEqual(@as(usize, 1), MockDriver.pings);
}

test "ConnPool evicts connection exceeding max lifetime on release" {
    const MockDriver = struct {
        pub var opens: usize = 0;
        pub var closes: usize = 0;

        id: usize = 0,

        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        pub fn close(self: *@This()) void {
            _ = self;
            closes += 1;
        }

        fn mockExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            unreachable;
        }
        fn mockQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
            unreachable;
        }
        fn mockBeginTx(_: *anyopaque) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) driver.Error!void {}
        fn mockInTransaction(_: *anyopaque) bool {
            return false;
        }

        const vtable = driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };

    MockDriver.opens = 0;
    MockDriver.closes = 0;

    const allocator = std.testing.allocator;
    var pool = try ConnPool(MockDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !MockDriver {
                _ = a;
                MockDriver.opens += 1;
                return MockDriver{};
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_lifetime_secs = 1,
        .max_retries = 0,
    });
    defer pool.deinit();

    const c1 = try pool.borrow();
    // Wait long enough for the connection to exceed its 1-second lifetime.
    pool.io.sleep(std.Io.Duration.fromMilliseconds(2100), .awake) catch {};
    pool.release(c1);

    try std.testing.expectEqual(@as(usize, 1), MockDriver.closes);
    try std.testing.expectEqual(@as(usize, 0), pool.available.items.len);
}

test "ConnPool never aliases a borrowed entry when another is closed" {
    const MockDriver = struct {
        pub var opens: usize = 0;
        pub var closes: usize = 0;

        id: usize = 0,

        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        pub fn close(self: *@This()) void {
            _ = self;
            closes += 1;
        }

        fn mockExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            unreachable;
        }
        fn mockQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
            unreachable;
        }
        fn mockBeginTx(_: *anyopaque) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) driver.Error!void {}
        fn mockInTransaction(_: *anyopaque) bool {
            return false;
        }

        const vtable = driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };

    MockDriver.opens = 0;
    MockDriver.closes = 0;

    const allocator = std.testing.allocator;
    var pool = try ConnPool(MockDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !MockDriver {
                _ = a;
                MockDriver.opens += 1;
                return .{ .id = MockDriver.opens };
            }
        }.f,
        .min_connections = 2,
        .max_connections = 2,
        .health_check_on_borrow = false,
        .max_retries = 0,
    });
    defer pool.deinit();

    // available = [e0, e1]; borrow pops the last entry (e1).
    const borrowed = try pool.borrow();
    const borrowed_id = borrowed.id;
    try std.testing.expectEqual(@as(usize, 2), MockDriver.opens);

    // Close the *other* entry (e0) while e1 is still borrowed. The old
    // value-array + swapRemove design moved e1 into e0's slot and left a
    // stale copy that a subsequent append overwrote, aliasing the borrowed
    // pointer (use-after-free).
    const other = pool.available.items[0];
    {
        const io = pool.io;
        pool.mutex.lockUncancelable(io);
        const doomed = pool.unlinkConnection(other);
        pool.mutex.unlock(io);
        pool.destroyConnection(doomed);
    }
    try std.testing.expectEqual(@as(usize, 1), MockDriver.closes);

    // Force a new connection to fill the (previously recycled) slot.
    const extra = try pool.borrow();
    try std.testing.expectEqual(@as(usize, 3), MockDriver.opens);
    try std.testing.expect(extra.id != borrowed_id);

    // Releasing the original borrow must not be confused by the new entry.
    pool.release(borrowed);
    try std.testing.expectEqual(@as(usize, 1), pool.available.items.len);
    pool.release(extra);
    try std.testing.expectEqual(@as(usize, 2), pool.available.items.len);
}

test "ConnPool supports concurrent borrow and release across threads" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    // std.testing.allocator (SafeAllocator) is single-threaded; sharing it
    // across the spawned threads is UB and intermittently corrupts its
    // bookkeeping. Use a thread-safe allocator for the concurrency exercise.
    const allocator = std.heap.page_allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                var drv = try SQLiteDriver.open(a, "file::memory:?cache=shared");
                _ = try drv.exec("CREATE TABLE IF NOT EXISTS t (id INTEGER)", &.{});
                return drv;
            }
        }.f,
        .min_connections = 1,
        .max_connections = 4,
        .health_check_on_borrow = false,
        .max_retries = 0,
    });
    defer pool.deinit();

    const Ctx = struct {
        pool: *ConnPool(SQLiteDriver),
        done: std.atomic.Value(usize),

        fn run(ctx: *@This()) void {
            for (0..50) |_| {
                const conn = ctx.pool.borrow() catch unreachable;
                _ = conn.asDriver().exec("INSERT INTO t (id) VALUES (?)", &.{.{ .int = 1 }}) catch unreachable;
                ctx.pool.release(conn);
            }
            _ = ctx.done.fetchAdd(1, .monotonic);
        }
    };

    var ctx = Ctx{
        .pool = &pool,
        .done = std.atomic.Value(usize).init(0),
    };

    const thread_count = 4;
    var threads: [thread_count]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = std.Thread.spawn(.{}, Ctx.run, .{&ctx}) catch unreachable;
    }
    for (&threads) |*t| {
        t.join();
    }

    try std.testing.expectEqual(@as(usize, thread_count), ctx.done.load(.monotonic));

    var rows = try pool.asDriver().query("SELECT COUNT(*) FROM t", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 50 * thread_count), row.getInt(0).?);
}

test "ConnPool explicit io is not owned or destroyed by the pool" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var threaded_io = std.Io.Threaded.init(allocator, .{});
    defer threaded_io.deinit();

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .io = threaded_io.io(),
    });
    defer pool.deinit();

    // The pool should not have created an owned Io.
    try std.testing.expectEqual(@as(?*std.Io.Threaded, null), pool.owned_io);

    // A borrow/release cycle should still work with the explicit Io.
    const conn = try pool.borrow();
    pool.release(conn);
}

test "ConnPool metrics callbacks run outside the mutex and may re-enter" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;
    const P = ConnPool(SQLiteDriver);

    const Ctx = struct {
        pool: *P = undefined,
        borrow_calls: usize = 0,
        release_calls: usize = 0,
        reentered_borrow: bool = false,
        reentered_release: bool = false,

        fn onBorrow(ctx: ?*anyopaque, _: u32) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.borrow_calls += 1;
            // Re-enter exactly once: the nested borrow runs this callback
            // again, so gate it on a flag (bounded recursion).
            if (!c.reentered_borrow) {
                c.reentered_borrow = true;
                const inner = c.pool.borrow() catch return;
                c.pool.release(inner);
            }
        }

        fn onRelease(ctx: ?*anyopaque) void {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            c.release_calls += 1;
            if (!c.reentered_release) {
                c.reentered_release = true;
                const inner = c.pool.borrow() catch return;
                c.pool.release(inner);
            }
        }
    };

    var ctx = Ctx{};
    var pool = try P.init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 2,
        .max_connections = 2,
        .health_check_on_borrow = false,
        .metrics = .{
            .onBorrow = Ctx.onBorrow,
            .onRelease = Ctx.onRelease,
            .context = &ctx,
        },
    });
    defer pool.deinit();
    ctx.pool = &pool;

    // If the callbacks ran while the mutex was held, these re-entrant
    // borrows would deadlock on the non-recursive pool mutex.
    const c1 = try pool.borrow();
    pool.release(c1);

    try std.testing.expect(ctx.reentered_borrow);
    try std.testing.expect(ctx.reentered_release);
    try std.testing.expect(ctx.borrow_calls >= 2);
    try std.testing.expect(ctx.release_calls >= 2);

    // State is intact: the pool still hands out and takes back connections.
    const c2 = try pool.borrow();
    pool.release(c2);
    try std.testing.expectEqual(@as(usize, 2), pool.available.items.len);
}

/// Minimal driver for the blocking-borrow tests: it opens, closes, and reports
/// "not in a transaction" (the only driver call `release` makes on the plain
/// return path). These tests never execute SQL, so the rest is `unreachable`.
const StubDriver = struct {
    /// Present so the driver has non-trivial alignment; `release` derives the
    /// enclosing `PooledEntry` with `@fieldParentPtr("conn", …)`.
    id: usize = 0,

    pub fn asDriver(self: *@This()) driver.Driver {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn close(self: *@This()) void {
        _ = self;
    }

    fn stubExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
        unreachable;
    }
    fn stubQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
        unreachable;
    }
    fn stubBeginTx(_: *anyopaque) driver.Error!driver.Tx {
        unreachable;
    }
    fn stubBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
        unreachable;
    }
    fn stubClose(_: *anyopaque) void {
        unreachable;
    }
    fn stubDialect(_: *anyopaque) Dialect {
        return .sqlite;
    }
    fn stubPing(_: *anyopaque) driver.Error!void {}
    fn stubInTransaction(_: *anyopaque) bool {
        return false;
    }

    const vtable = driver.Driver.VTable{
        .exec = stubExec,
        .query = stubQuery,
        .beginTx = stubBeginTx,
        .close = stubClose,
        .dialect = stubDialect,
        .ping = stubPing,
        .inTransaction = stubInTransaction,
        .beginSavepoint = stubBeginSavepoint,
    };
};

fn stubConnect(allocator: std.mem.Allocator) anyerror!StubDriver {
    _ = allocator;
    return StubDriver{};
}

/// A driver that claims to be inside a transaction and **fails** to roll it
/// back — the shape the pool's transaction-leak protection has to refuse to hand
/// on. `close` records the id so a test can tell whether the pool dropped the
/// connection or put it back in `available`.
const StuckTxDriver = struct {
    id: usize = 0,

    var next_id: usize = 0;
    var closed_id: usize = 0;

    pub fn asDriver(self: *@This()) driver.Driver {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn close(self: *@This()) void {
        closed_id = self.id;
    }

    fn stuckExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
        // The only statement this path issues is `ROLLBACK`, and it fails: the
        // connection is stuck inside someone else's transaction.
        return error.ExecFailed;
    }
    fn stuckQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
        unreachable;
    }
    fn stuckBeginTx(_: *anyopaque) driver.Error!driver.Tx {
        unreachable;
    }
    fn stuckBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
        unreachable;
    }
    fn stuckClose(_: *anyopaque) void {
        unreachable;
    }
    fn stuckDialect(_: *anyopaque) Dialect {
        return .sqlite;
    }
    fn stuckPing(_: *anyopaque) driver.Error!void {}
    fn stuckInTransaction(_: *anyopaque) bool {
        return true;
    }

    const vtable = driver.Driver.VTable{
        .exec = stuckExec,
        .query = stuckQuery,
        .beginTx = stuckBeginTx,
        .close = stuckClose,
        .dialect = stuckDialect,
        .ping = stuckPing,
        .inTransaction = stuckInTransaction,
        .beginSavepoint = stuckBeginSavepoint,
    };
};

fn stuckConnect(allocator: std.mem.Allocator) anyerror!StuckTxDriver {
    _ = allocator;
    StuckTxDriver.next_id += 1;
    return StuckTxDriver{ .id = StuckTxDriver.next_id };
}

test "a connection whose leaked transaction cannot be rolled back is dropped" {
    // The leak protection rolls back a connection returned with an active
    // transaction. When that rollback FAILS the connection may still be inside
    // the transaction, and pooling it would leave the next borrower running its
    // statements inside someone else's — so it must be closed instead. The
    // successful-rollback case has a test; the failing one did not, which is
    // why the error was swallowed rather than acted on.
    const allocator = std.heap.page_allocator;
    const P = ConnPool(StuckTxDriver);
    StuckTxDriver.closed_id = 0;

    var pool = try P.init(allocator, .{
        .connect = stuckConnect,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_retries = 0,
    });
    defer pool.deinit();

    const conn = try pool.borrow();
    try std.testing.expectEqual(@as(usize, 1), pool.stats().total);
    const id = conn.id;

    pool.release(conn);

    // Not pooled: the pool grew a connection to lend and holds none after it.
    try std.testing.expectEqual(id, StuckTxDriver.closed_id);
    const stats = pool.stats();
    try std.testing.expectEqual(@as(usize, 0), stats.total);
    try std.testing.expectEqual(@as(usize, 0), stats.available);
}

test "ConnPool blocked borrow is served by a release" {
    // std.testing.allocator (SafeAllocator) is single-threaded; the pool here is
    // shared with spawned threads, so use a thread-safe allocator.
    const allocator = std.heap.page_allocator;
    const P = ConnPool(StubDriver);

    var pool = try P.init(allocator, .{
        .connect = stubConnect,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 5000,
        .max_retries = 0,
    });
    defer pool.deinit();

    const Holder = struct {
        pool: *P,
        held: std.atomic.Value(bool),
        release_now: std.atomic.Value(bool),

        fn run(self: *@This()) void {
            const conn = self.pool.borrow() catch unreachable;
            self.held.store(true, .release);
            // `std.Thread.yield` rather than `Io.sleep`: this thread was not
            // spawned by the pool's `Io`. The loop is bounded because every
            // main-thread path (including failures) flips `release_now`.
            while (!self.release_now.load(.acquire)) std.Thread.yield() catch {};
            self.pool.release(conn);
        }
    };

    const Waiter = struct {
        pool: *P,
        got: std.atomic.Value(bool),

        fn run(self: *@This()) void {
            const conn = self.pool.borrow() catch return;
            self.pool.release(conn);
            self.got.store(true, .release);
        }
    };

    var holder = Holder{
        .pool = &pool,
        .held = std.atomic.Value(bool).init(false),
        .release_now = std.atomic.Value(bool).init(false),
    };
    var waiter = Waiter{ .pool = &pool, .got = std.atomic.Value(bool).init(false) };

    const holder_thread = try std.Thread.spawn(.{}, Holder.run, .{&holder});
    var holder_ready = false;
    var spins: usize = 0;
    while (!holder_ready and spins < 5000) : (spins += 1) {
        holder_ready = holder.held.load(.acquire);
        if (!holder_ready) pool.io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }

    const waiter_thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});

    // Deterministic synchronization point: a waiter registers its ticket and
    // starts waiting inside one critical section, so once the ticket is visible
    // the waiter is committed to parking and cannot miss the release. No
    // timing-based ordering is involved.
    var waiter_parked = false;
    spins = 0;
    while (!waiter_parked and spins < 5000) : (spins += 1) {
        const io = pool.io;
        pool.mutex.lockUncancelable(io);
        waiter_parked = pool.wait_tickets.items.len > 0;
        pool.mutex.unlock(io);
        if (!waiter_parked) pool.io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }

    // Release unconditionally so a broken borrow fails assertions (or the
    // bounded `max_wait_ms` elapses) instead of hanging the test.
    holder.release_now.store(true, .release);
    holder_thread.join();
    waiter_thread.join();

    try std.testing.expect(holder_ready);
    try std.testing.expect(waiter_parked);
    try std.testing.expect(waiter.got.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), pool.wait_tickets.items.len);
}

test "ConnPool zero wait budget does not park a borrower" {
    const allocator = std.testing.allocator;
    const P = ConnPool(StubDriver);

    var pool = try P.init(allocator, .{
        .connect = stubConnect,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 0,
        .max_retries = 0,
    });
    defer pool.deinit();

    const c1 = try pool.borrow();
    defer pool.release(c1);

    const started = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.PoolExhausted, pool.borrow());
    const elapsed_ms = started.untilNow(pool.io).raw.toMilliseconds();

    // The wait path is never entered: no ticket is taken and no condition wait
    // happens. The elapsed check is a generous sanity bound, not a timing
    // assertion.
    try std.testing.expectEqual(@as(usize, 0), pool.wait_tickets.items.len);
    try std.testing.expect(elapsed_ms < 1000);
}

test "ConnPool wait budget expiry returns PoolWaitTimeout" {
    const allocator = std.testing.allocator;
    const P = ConnPool(StubDriver);

    var pool = try P.init(allocator, .{
        .connect = stubConnect,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 50,
        .max_retries = 0,
    });
    defer pool.deinit();

    // Hold the only connection: the second borrow must park for its whole
    // budget and then report *its own* budget expiring rather than returning at
    // once, waiting forever, or answering `PoolExhausted` — which says "the
    // pool is too small" and is the wrong thing to tell a caller that asked for
    // a bounded wait (`ZENT_IMPROVEMENTS.md` item 3).
    const c1 = try pool.borrow();
    defer pool.release(c1);

    const started = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.PoolWaitTimeout, pool.borrow());
    const elapsed_ms = started.untilNow(pool.io).raw.toMilliseconds();

    try std.testing.expect(elapsed_ms >= 40);
    // The timed-out waiter must not leave a phantom ticket behind, or later
    // waiters would defer to a borrower that is no longer there.
    try std.testing.expectEqual(@as(usize, 0), pool.wait_tickets.items.len);
    try std.testing.expectEqual(@as(u64, 1), pool.stats().exhausted_total);
}

test "max_wait_ms is a hard upper bound, not a floor for the retry path" {
    const allocator = std.testing.allocator;
    const P = ConnPool(StubDriver);

    var pool = try P.init(allocator, .{
        .connect = stubConnect,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 50,
        // With the legacy fallback these add 100+200+…+800 = 3600 ms of sleeps
        // *after* the 50 ms budget, which is how a documented budget turned into
        // "whatever the retry policy says".
        .max_retries = 8,
        .retry_backoff_ms = 100,
    });
    defer pool.deinit();

    const c1 = try pool.borrow();
    defer pool.release(c1);

    const started = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.PoolWaitTimeout, pool.borrow());
    const elapsed_ms = started.untilNow(pool.io).raw.toMilliseconds();

    try std.testing.expect(elapsed_ms >= 40);
    try std.testing.expect(elapsed_ms < 500);
}

test "borrowWithTimeout caps the wait, and cannot un-cap a non-blocking pool" {
    const allocator = std.testing.allocator;
    const P = ConnPool(StubDriver);

    // A 50 ms request budget under a 1000 ms pool budget: the request wins.
    var pool = try P.init(allocator, .{
        .connect = stubConnect,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 1000,
        .max_retries = 0,
    });
    defer pool.deinit();

    const c1 = try pool.borrow();
    defer pool.release(c1);

    const started = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.PoolWaitTimeout, pool.borrowWithTimeout(50));
    const elapsed_ms = started.untilNow(pool.io).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms >= 40);
    try std.testing.expect(elapsed_ms < 400);

    // A pool that never blocks stays that way: the request budget can only
    // shorten the pool's wait, never introduce one.
    var nb = try P.init(allocator, .{
        .connect = stubConnect,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 0,
        .max_retries = 0,
    });
    defer nb.deinit();

    const nb_held = try nb.borrow();
    defer nb.release(nb_held);

    const nb_started = std.Io.Clock.Timestamp.now(nb.io, .awake);
    try std.testing.expectError(error.PoolExhausted, nb.borrowWithTimeout(500));
    const nb_elapsed_ms = nb_started.untilNow(nb.io).raw.toMilliseconds();
    try std.testing.expect(nb_elapsed_ms < 200);
    try std.testing.expectEqual(@as(usize, 0), nb.wait_tickets.items.len);
}

test "borrowCtx spends the request deadline, not the pool budget" {
    const allocator = std.testing.allocator;
    const P = ConnPool(StubDriver);

    var pool = try P.init(allocator, .{
        .connect = stubConnect,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 1000,
        .max_retries = 0,
    });
    defer pool.deinit();

    const c1 = try pool.borrow();
    defer pool.release(c1);

    // The deadline a builder puts on a statement (`Query().withTimeout(…)`)
    // becomes the borrow budget, so a request that is nearly out of time does
    // not queue for the pool's full second.
    const ctx = driver.ExecutionContext{ .deadline_ns = driver.monotonicNs() + 50 * std.time.ns_per_ms };
    const started = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.PoolWaitTimeout, pool.borrowCtx(&ctx));
    const elapsed_ms = started.untilNow(pool.io).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms >= 40);
    try std.testing.expect(elapsed_ms < 400);

    // The cap works in both directions: a request with 5 s to spare still gets
    // the pool's 50 ms, so no caller can extend the wait the pool was
    // configured with.
    var tight = try P.init(allocator, .{
        .connect = stubConnect,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 50,
        .max_retries = 0,
    });
    defer tight.deinit();

    const held = try tight.borrow();
    defer tight.release(held);

    const generous = driver.ExecutionContext{ .deadline_ns = driver.monotonicNs() + 5000 * std.time.ns_per_ms };
    const started2 = std.Io.Clock.Timestamp.now(tight.io, .awake);
    try std.testing.expectError(error.PoolWaitTimeout, tight.borrowCtx(&generous));
    const elapsed_ms2 = started2.untilNow(tight.io).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms2 >= 40);
    try std.testing.expect(elapsed_ms2 < 400);
}

test "an unusable factory reports its own error instead of PoolExhausted" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    // `PoolExhausted` means "at the ceiling with everything lent out". A refused
    // connection or a bad password is not that, and consumers act on the
    // difference (one mapped `PoolExhausted` to 503 and retried a configuration
    // fault forever). The cause must survive, and the metrics callback must see
    // it rather than a constant.
    const allocator = std.testing.allocator;
    const testing = std.testing;

    // Succeeds once (so `init` can warm up), then refuses: the second borrow has
    // to open a connection, which is the path being tested.
    const Factory = struct {
        opened: usize = 0,

        fn f(ctx: ?*anyopaque, a: std.mem.Allocator) anyerror!SQLiteDriver {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.opened += 1;
            if (self.opened == 1) return SQLiteDriver.open(a, ":memory:");
            return error.ConnectionFailed;
        }
    };
    const OnError = struct {
        fn f(ctx: ?*anyopaque, err: anyerror) void {
            const slot: *?anyerror = @ptrCast(@alignCast(ctx.?));
            slot.* = err;
        }
    };

    var factory = Factory{};
    var seen: ?anyerror = null;
    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .min_connections = 1,
        .max_connections = 2,
        .connect_ctx = &factory,
        .connectCtx = Factory.f,
        .health_check_on_borrow = false,
        .max_retries = 0,
        .metrics = .{ .context = &seen, .onError = OnError.f, .onWait = null },
    });
    defer pool.deinit();

    const first = try pool.borrow();
    // `stats()` is the observability the report asked for (#13): a snapshot
    // under the mutex, where the shipping example used to read the internal
    // lists unlocked.
    {
        const held = pool.stats();
        try testing.expectEqual(@as(usize, 1), held.total);
        try testing.expectEqual(@as(usize, 1), held.in_use);
        try testing.expectEqual(@as(usize, 0), held.available);
        try testing.expectEqual(@as(u64, 0), held.exhausted_total);
    }
    // Nothing is available and the pool is below its ceiling, so this one has to
    // open a connection — and the factory refuses.
    //
    // The line this failure produces is the one a consumer greps for, and it
    // travels through `runtime.log` like every other diagnostic in this
    // directory. Pin its text here: a sink is the only way to read the pool's
    // own copy back, and without this a rewording is invisible until someone's
    // log gate breaks.
    const Capture = struct {
        var level: zent_log.Level = .warn;
        var count: usize = 0;
        var message: [256]u8 = undefined;
        var len: usize = 0;

        fn sink(l: zent_log.Level, text: []const u8) void {
            level = l;
            count += 1;
            len = @min(text.len, message.len);
            @memcpy(message[0..len], text[0..len]);
        }
    };
    Capture.count = 0;
    zent_log.setSink(Capture.sink);
    defer zent_log.setSink(null);

    try std.testing.expectError(error.ConnectionFailed, pool.borrow());
    try std.testing.expectEqual(@as(?anyerror, error.ConnectionFailed), seen);
    try testing.expectEqual(@as(usize, 1), Capture.count);
    try testing.expectEqual(zent_log.Level.warn, Capture.level);
    try testing.expectEqualStrings(
        "zent pool: no connection could be handed out after 1 attempt(s) and 0 ms of waiting: ConnectionFailed",
        Capture.message[0..Capture.len],
    );
    try testing.expectEqual(@as(u64, 1), pool.stats().exhausted_total);
    pool.release(first);
    {
        const idle = pool.stats();
        try testing.expectEqual(@as(usize, 0), idle.in_use);
        try testing.expectEqual(@as(usize, 1), idle.available);
    }
}

test "a pooled statement's deadline bounds its wait for a connection" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 1000,
        .max_retries = 0,
    });
    defer pool.deinit();

    // Hold the only connection: the statement below has nowhere to run. Its own
    // 50 ms deadline must end the call — the deadline used to be merged only
    // *after* a connection had been borrowed, so a request could spend the
    // whole pool budget queued and then run its statements with no time left
    // (`ZENT_IMPROVEMENTS.md` item 3: twelve statements per request, each
    // waiting `max_wait_ms`).
    const held = try pool.borrow();
    defer pool.release(held);

    const ctx = driver.ExecutionContext{ .deadline_ns = driver.monotonicNs() + 50 * std.time.ns_per_ms };
    const started = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.PoolWaitTimeout, pool.asDriver().execCtx(&ctx, "SELECT 1", &.{}));
    const elapsed_ms = started.untilNow(pool.io).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms >= 40);
    try std.testing.expect(elapsed_ms < 400);
}

test "a pooled transaction's deadline bounds its wait for a connection" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 1000,
        .max_retries = 0,
    });
    defer pool.deinit();
    const drv = pool.asDriver();

    // The fallback path stays intact: no ctx, no deadline, the pool's own
    // budget applies and an uncontended acquisition just works.
    {
        var tx = try drv.beginTxCtx(null);
        try tx.commit();
        tx.deinit();
    }

    const held = try pool.borrow();
    defer pool.release(held);

    const ctx = driver.ExecutionContext{ .deadline_ns = driver.monotonicNs() + 50 * std.time.ns_per_ms };
    const started = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.PoolWaitTimeout, drv.beginTxCtx(&ctx));
    const elapsed_ms = started.untilNow(pool.io).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms >= 40);
    try std.testing.expect(elapsed_ms < 400);
}

test "ConnPool runs the borrow-path health check outside the mutex" {
    // A ping is a network round trip. Running it under the pool mutex made
    // `health_check_on_borrow` serialize every borrower behind one slow
    // `PQping`; the consumer measured that and turned the check off, which left
    // them no way to notice a dead connection at all.
    const BlockingPing = struct {
        pub var ping_started = std.atomic.Value(bool).init(false);
        pub var release_ping = std.atomic.Value(bool).init(false);

        id: usize = 0,

        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        pub fn close(self: *@This()) void {
            _ = self;
        }

        fn mockExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            unreachable;
        }
        fn mockQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
            unreachable;
        }
        fn mockBeginTx(_: *anyopaque) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) driver.Error!void {
            ping_started.store(true, .release);
            while (!release_ping.load(.acquire)) std.Thread.yield() catch {};
        }
        fn mockInTransaction(_: *anyopaque) bool {
            // `release` asks this of every connection it takes back.
            return false;
        }

        const vtable = driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };

    // Threads share the pool, so the single-threaded testing allocator is out.
    const allocator = std.heap.page_allocator;
    const P = ConnPool(BlockingPing);

    var pool = try P.init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !BlockingPing {
                _ = a;
                return BlockingPing{};
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = true,
        .max_wait_ms = 0,
        .max_retries = 0,
    });
    defer pool.deinit();

    const Borrower = struct {
        pool: *P,
        got: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            const conn = self.pool.borrow() catch return;
            self.pool.release(conn);
            self.got.store(true, .release);
        }
    };
    const Observer = struct {
        pool: *P,
        stats_done: std.atomic.Value(bool),

        fn run(self: *@This()) void {
            _ = self.pool.stats();
            self.stats_done.store(true, .release);
        }
    };

    var borrower = Borrower{ .pool = &pool };
    const borrower_thread = try std.Thread.spawn(.{}, Borrower.run, .{&borrower});

    // The borrower is now inside the driver's ping, which blocks until we let
    // it go — so whatever the pool does next, it does while a ping is in flight.
    var spins: usize = 0;
    while (!BlockingPing.ping_started.load(.acquire) and spins < 5000) : (spins += 1) {
        pool.io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(BlockingPing.ping_started.load(.acquire));

    var observer = Observer{ .pool = &pool, .stats_done = std.atomic.Value(bool).init(false) };
    const observer_thread = try std.Thread.spawn(.{}, Observer.run, .{&observer});

    spins = 0;
    while (!observer.stats_done.load(.acquire) and spins < 300) : (spins += 1) {
        pool.io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    // Read *before* the ping is released: if the mutex were held across the
    // ping, `stats()` could not have returned while the ping was in flight.
    const stats_returned_during_ping = observer.stats_done.load(.acquire);

    // Unblock unconditionally, so a regression fails the assertion below
    // instead of hanging the run.
    BlockingPing.release_ping.store(true, .release);
    borrower_thread.join();
    observer_thread.join();

    try std.testing.expect(stats_returned_during_ping);
    try std.testing.expect(borrower.got.load(.acquire));
}

// ------------------------------------------------------------------
// Stress tests: a pool under concurrent borrow, release and eviction
// ------------------------------------------------------------------
//
// Both of the pool's historical failures were bookkeeping bugs, not logic
// bugs: one entry lent to two borrowers while a `swapRemove` recycled the slot
// it lived in (the borrowed pointer aliased a recycled slot), and one
// connection returned to `available` still carrying somebody else's
// transaction. Neither is reachable from a single-threaded test, and neither
// shows up as a *timing* claim: where the bug lands depends on the scheduler,
// so a timing assertion would be flaky rather than wrong.
//
// Everything below therefore asserts invariants — facts that must hold after
// every operation, whatever the interleaving — and never an ordering or a
// duration. Each invariant is a probe for one of those shapes:
//
//   1. a connection is never inside two borrowers at once (`holder`,
//      `live`);
//   2. a borrowed connection is still its own entry after a storm of
//      insert/evict churn (`guard`);
//   3. closing connections concurrently with borrowing them (ping failures,
//      `reapIdleConnections`, `pingIdleConnections`) does not break 1 or 2;
//   4. the books balance once everyone has let go: `total == available`,
//      `in_use == 0`, `waiters == 0`;
//   5. the pool never lends out more than `max_connections` at one time;
//   6. every parked waiter is eventually served.

/// A spin lock for the harness registry. `std.atomic.Mutex` is a raw try-lock
/// and that is enough here: the critical sections are a couple of hash-map
/// operations wide, and the lock is taken from threads the pool did not spawn
/// (an `Io.Mutex` needs an `Io` to unlock).
const StressLock = struct {
    inner: std.atomic.Mutex = .unlocked,

    fn lock(self: *@This()) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlock(self: *@This()) void {
        self.inner.unlock();
    }
};

/// Shared, cross-thread bookkeeping for the stress tests.
///
/// The registry (`live`) is the direct probe for a double lend: a connection
/// address that is already in the table when another borrower arrives is the
/// pool having handed one entry to two borrowers. `peak` is the same table's
/// high-water mark, which is what proves `max_connections` stayed a ceiling.
const StressState = struct {
    allocator: std.mem.Allocator,
    lock: StressLock = .{},

    /// Connection address -> borrower token, one entry per live borrow.
    live: std.AutoHashMapUnmanaged(usize, u64) = .empty,
    /// Highest number of simultaneous borrows seen.
    peak: usize = 0,
    /// Borrows registered, releases unregistered.
    borrows: usize = 0,
    releases: usize = 0,
    /// A borrower found the driver canary overwritten (invariant 2).
    guard_violations: usize = 0,
    /// A borrower entered, or left, a connection whose holder slot said
    /// somebody else was inside it (invariant 1).
    holder_violations: usize = 0,
    /// A connection address was already registered as lent (invariant 1).
    double_lends: usize = 0,
    /// A release unregistered an address that was never lent.
    stray_releases: usize = 0,
    /// The harness itself could not record — an allocation failure, not a pool
    /// bug, but it would silently blind the probes, so it fails the test too.
    registry_failures: usize = 0,

    connects: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    closes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    pings: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    ping_failures: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    /// Borrows that returned an error instead of a connection.
    borrow_errors: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    /// Borrows that had to park (`Metrics.onWait`).
    waits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    /// Connections `reapIdleConnections` dropped, and how often it ran.
    reaped: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    reap_passes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    idle_ping_passes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    /// 0 = every connection passes its health check. Otherwise a connection
    /// fails from its `fail_ping_after`-th check onwards, so the pool drops it
    /// — from `selectNoLock`'s borrow path, or from `pingIdleConnections` —
    /// and opens a replacement while other threads are inside other entries.
    /// That close-open pair is where the historical slot-recycling aliased a
    /// live borrow.
    ///
    /// The check right after the pool opened a connection has to pass, which is
    /// why this counts checks per connection rather than connections: a *fresh*
    /// connection that fails its check is dropped, and the borrow that opened it
    /// ends without a connection (`tryBorrowNoLock` reports no selection). The
    /// pool then has room and retries, but with the storms' `max_retries = 0`
    /// there is no retry left to take, so the borrowers would count
    /// `borrow_errors` instead of doing the work these tests are about. What
    /// drops a connection while another is in flight is the *later* checks, and
    /// that is what this knob is for.
    fail_ping_after: usize = 0,
    /// Tells the threads that outlive the borrowers (the reaper, the holder)
    /// that the storm is over.
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// A live borrow: the connection and the token registered for it.
    const Borrow = struct {
        conn: *StressDriver,
        token: u64,
    };

    fn setup(self: *StressState, allocator: std.mem.Allocator) !void {
        self.* = .{ .allocator = allocator };
        // Reserved up front: `enter` runs under a spin lock and must not
        // allocate there.
        try self.live.ensureTotalCapacity(allocator, 64);
    }

    /// Pool options shared by the stress tests: a real health check on borrow
    /// (the path that evicts stale entries), no legacy retry/backoff, and a
    /// wait budget so a borrower queues instead of failing outright.
    fn options(self: *StressState, min: usize, max: usize, wait_ms: u32) StressPool.Options {
        return .{
            .connect_ctx = self,
            .connectCtx = StressDriver.connectCtx,
            .min_connections = min,
            .max_connections = max,
            .health_check_on_borrow = true,
            .max_wait_ms = wait_ms,
            .max_retries = 0,
            .metrics = .{ .context = self, .onWait = onWait },
        };
    }

    fn onWait(ctx: ?*anyopaque) void {
        const self: *StressState = @ptrCast(@alignCast(ctx.?));
        _ = self.waits.fetchAdd(1, .monotonic);
    }

    /// Borrow and register. Null when the pool reported an error instead of a
    /// connection (the caller counts it; the tests assert on how many).
    fn borrowOne(self: *StressState, pool: *StressPool) ?Borrow {
        const conn = pool.borrow() catch {
            _ = self.borrow_errors.fetchAdd(1, .monotonic);
            return null;
        };
        return .{ .conn = conn, .token = self.enter(conn) };
    }

    /// Unregister and hand back. The probes run first: after `release` the
    /// entry may be closed and its memory gone.
    fn releaseOne(self: *StressState, pool: *StressPool, b: Borrow) void {
        self.leave(b.conn, b.token);
        pool.release(b.conn);
    }

    /// Run the borrow-side probes and register the connection as lent. Returns
    /// the token `leave` expects.
    fn enter(self: *StressState, conn: *StressDriver) u64 {
        self.lock.lock();
        defer self.lock.unlock();

        if (conn.guard != StressDriver.guard_value) self.guard_violations += 1;

        self.borrows += 1;
        const token: u64 = self.borrows;
        if (conn.holder.cmpxchgStrong(0, token, .acq_rel, .acquire) != null) {
            // Somebody else is already inside this connection.
            self.holder_violations += 1;
        }

        const slot = self.live.getOrPut(self.allocator, @intFromPtr(conn)) catch {
            self.registry_failures += 1;
            return token;
        };
        if (slot.found_existing) {
            self.double_lends += 1;
        } else {
            slot.value_ptr.* = token;
        }
        const lent = self.live.count();
        if (lent > self.peak) self.peak = lent;
        return token;
    }

    /// Run the release-side probes and unregister the connection.
    fn leave(self: *StressState, conn: *StressDriver, token: u64) void {
        self.lock.lock();
        defer self.lock.unlock();

        if (conn.guard != StressDriver.guard_value) self.guard_violations += 1;
        self.releases += 1;
        if (conn.holder.cmpxchgStrong(token, 0, .acq_rel, .acquire) != null) {
            // The slot was not ours any more: either the entry was lent twice,
            // or the memory we are standing on is no longer our entry.
            self.holder_violations += 1;
        }
        if (!self.live.remove(@intFromPtr(conn))) self.stray_releases += 1;
    }
};

/// A connection for the stress tests. The fields are probes rather than
/// payload:
///
///   * `guard` is a canary written once, when the pool constructs the
///     connection. Borrowers re-read it on entry and before handing the
///     connection back, so memory that was moved or recycled underneath a live
///     borrow shows up as a missing canary instead of as a silent alias.
///   * `holder` names the borrower currently inside the connection, `0` when
///     nobody holds it. The pool must never lend one entry to two borrowers,
///     and that is what the `cmpxchg` in `enter` refuses to let happen twice.
///   * `checks` counts the health checks this one connection has answered; see
///     `StressState.fail_ping_after` for what the count drives.
const StressDriver = struct {
    const guard_value: u64 = 0x5eed_0cce_c0de_5eed;

    guard: u64 = guard_value,
    holder: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    checks: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    state: *StressState,

    pub fn asDriver(self: *@This()) driver.Driver {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn close(self: *@This()) void {
        _ = self.state.closes.fetchAdd(1, .monotonic);
    }

    fn connectCtx(ctx: ?*anyopaque, _: std.mem.Allocator) anyerror!StressDriver {
        const state: *StressState = @ptrCast(@alignCast(ctx.?));
        _ = state.connects.fetchAdd(1, .monotonic);
        return .{ .state = state };
    }

    fn stressExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
        unreachable;
    }
    fn stressQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
        unreachable;
    }
    fn stressBeginTx(_: *anyopaque) driver.Error!driver.Tx {
        unreachable;
    }
    fn stressBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
        unreachable;
    }
    fn stressClose(_: *anyopaque) void {
        unreachable;
    }
    fn stressDialect(_: *anyopaque) Dialect {
        return .sqlite;
    }
    fn stressPing(ptr: *anyopaque) driver.Error!void {
        const self: *StressDriver = @ptrCast(@alignCast(ptr));
        _ = self.state.pings.fetchAdd(1, .monotonic);
        const after = self.state.fail_ping_after;
        if (after != 0 and self.checks.fetchAdd(1, .monotonic) + 1 >= after) {
            _ = self.state.ping_failures.fetchAdd(1, .monotonic);
            return error.PingFailed;
        }
    }
    fn stressInTransaction(_: *anyopaque) bool {
        return false;
    }

    const vtable = driver.Driver.VTable{
        .exec = stressExec,
        .query = stressQuery,
        .beginTx = stressBeginTx,
        .close = stressClose,
        .dialect = stressDialect,
        .ping = stressPing,
        .inTransaction = stressInTransaction,
        .beginSavepoint = stressBeginSavepoint,
    };
};

const StressPool = ConnPool(StressDriver);

/// A borrower that hammers the pool the way a request-serving thread does.
const StressWorker = struct {
    state: *StressState,
    pool: *StressPool,
    iterations: usize,
    /// Backdate the entry this worker holds, so the pool's own max-lifetime
    /// rule drops it in `release` instead of pooling it. That makes the
    /// close-a-connection-while-another-is-borrowed race deterministic: without
    /// it the pool can sit at its ceiling with the same connections for a whole
    /// run and never recycle an entry, which is exactly what made the first
    /// version of this test miss the path it was written for. `created_at` is
    /// only read by `release` (by this same thread) and written at creation, so
    /// the borrower may touch it before handing the connection back.
    evict_on_release: bool = false,

    fn run(self: *@This()) void {
        for (0..self.iterations) |_| {
            const b = self.state.borrowOne(self.pool) orelse continue;
            // Hold the connection across a scheduling point so the threads
            // really contend for the same slots instead of running one after
            // the other.
            std.Thread.yield() catch {};
            if (self.evict_on_release) {
                const entry: *StressPool.PooledEntry = @fieldParentPtr("conn", b.conn);
                entry.created_at = unixTimestamp() - 3600;
            }
            self.state.releaseOne(self.pool, b);
        }
    }
};

/// A borrower that stays inside one connection for the whole storm.
///
/// The *pointer* a borrower holds cannot move — what can move is the memory at
/// the other end of it, which is exactly what the historical entry-recycling
/// bug did (an entry `swapRemove`d while borrowed, or a `PooledEntry` freed and
/// re-created at the same address for another borrower). The borrowed driver
/// carries a canary and its own holder slot, so re-reading both after the storm
/// says whether the connection is still the same live entry; touching it
/// afterwards is the use-after-free the old layout produced.
const StressHolder = struct {
    state: *StressState,
    pool: *StressPool,
    /// Set once the connection is in hand, so the test starts the storm knowing
    /// a live borrow is in flight.
    holding: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Set when the connection still passed its probes after the storm.
    intact: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *@This()) void {
        const b = self.state.borrowOne(self.pool) orelse {
            // Nothing to hold: unblock the test instead of hanging it.
            self.state.stop.store(true, .release);
            return;
        };
        self.holding.store(true, .release);
        while (!self.state.stop.load(.acquire)) std.Thread.yield() catch {};

        const canary_ok = b.conn.guard == StressDriver.guard_value;
        const still_ours = b.conn.holder.load(.acquire) == b.token;
        // Use the connection the way its borrower would after the storm. With
        // the entry freed or recycled underneath it, this read is the
        // use-after-free the old layout produced (the historical symptom was a
        // segfault inside the driver's own health check).
        b.conn.asDriver().ping() catch {};
        self.intact.store(canary_ok and still_ours, .release);

        self.state.releaseOne(self.pool, b);
    }
};

/// The eviction pressure: everything the pool closes while other threads are
/// borrowing.
const StressReaper = struct {
    state: *StressState,
    pool: *StressPool,
    /// Set once a full pass has run, so the test can start its assertions
    /// knowing the idle-scan paths met live borrowers rather than trusting that
    /// the thread was scheduled.
    passed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *@This()) void {
        while (!self.state.stop.load(.acquire)) {
            // Idleness is measured in whole `unixTimestamp()` seconds, so a
            // real reap would need the test to sit idle for a second — and even
            // then it would only happen if a connection was idle across a
            // second boundary. Backdating what is idle right now is the same
            // thing from the pool's point of view while the pool mutex is held,
            // and it keeps the storm short.
            //
            // A borrower that picks up a backdated entry usually closes it
            // itself (`selectNoLock` applies the same idle rule), so what the
            // reap below catches is whatever the borrowers left behind — the
            // point of the pass is that closing and borrowing overlap, not that
            // a particular call site does the closing.
            const io = self.pool.io;
            self.pool.mutex.lockUncancelable(io);
            const now = unixTimestamp();
            for (self.pool.available.items) |entry| entry.idle_since = now - 60;
            self.pool.mutex.unlock(io);

            _ = self.state.idle_ping_passes.fetchAdd(1, .monotonic);
            _ = self.pool.pingIdleConnections();
            _ = self.state.reap_passes.fetchAdd(1, .monotonic);
            _ = self.state.reaped.fetchAdd(self.pool.reapIdleConnections(1), .monotonic);
            self.passed.store(true, .release);
        }
    }
};

/// A waiter that parks, is woken, and does it again.
const StressWaiter = struct {
    state: *StressState,
    pool: *StressPool,
    cycles: usize,

    fn run(self: *@This()) void {
        for (0..self.cycles) |_| {
            const b = self.state.borrowOne(self.pool) orelse return;
            std.Thread.yield() catch {};
            self.state.releaseOne(self.pool, b);
        }
    }
};

/// The invariants every stress test must leave behind, split by what they are
/// about: the registry (nothing was lent twice, nothing was lost track of), the
/// ceiling, and the pool's own accounting.
fn expectStressInvariants(state: *StressState, pool: *StressPool, max_connections: usize) !void {
    const testing = std.testing;
    // Invariant 1 and 2: no connection was live twice, and no canary went
    // missing while a borrower was inside it.
    try testing.expectEqual(@as(usize, 0), state.double_lends);
    try testing.expectEqual(@as(usize, 0), state.holder_violations);
    try testing.expectEqual(@as(usize, 0), state.guard_violations);
    try testing.expectEqual(@as(usize, 0), state.stray_releases);
    try testing.expectEqual(@as(usize, 0), state.registry_failures);
    // Every borrow the harness recorded was handed back, and none twice.
    try testing.expectEqual(state.borrows, state.releases);
    try testing.expectEqual(@as(usize, 0), state.live.count());
    // Invariant 5: the ceiling held the whole way through.
    try testing.expect(state.peak <= max_connections);
    // Invariant 4: drained, with the pool's totals agreeing with reality.
    const snapshot = pool.stats();
    try testing.expectEqual(@as(usize, 0), snapshot.in_use);
    try testing.expectEqual(snapshot.total, snapshot.available);
    try testing.expectEqual(@as(usize, 0), snapshot.waiters);
}

test "ConnPool stress: a connection is never lent to two borrowers" {
    // `std.testing.allocator` is a `SafeAllocator`, which is documented
    // thread-safe (per-thread tables, atomic counters) in this Zig version, so
    // unlike the older concurrency tests in this file it can be handed to the
    // spawned threads — and the run keeps its leak detection. That matters
    // here: entry create/destroy is the pool's allocation traffic, and this is
    // the test that hammers it.
    const allocator = std.testing.allocator;
    var state: StressState = undefined;
    try state.setup(allocator);
    defer state.live.deinit(allocator);

    const max_connections = 4;
    const thread_count = 8;
    const iterations = 50;

    var pool = try StressPool.init(allocator, state.options(2, max_connections, 3000));
    defer pool.deinit();

    var workers: [thread_count]StressWorker = undefined;
    var threads: [thread_count]std.Thread = undefined;
    for (&workers, &threads) |*worker, *thread| {
        worker.* = .{ .state = &state, .pool = &pool, .iterations = iterations };
        thread.* = try std.Thread.spawn(.{}, StressWorker.run, .{worker});
    }
    for (&threads) |*thread| thread.join();

    // Eight threads turning four connections over: a borrow that gives up means
    // a parked borrower was not woken inside its 3 s budget.
    try std.testing.expectEqual(@as(usize, 0), state.borrow_errors.load(.monotonic));
    try std.testing.expectEqual(@as(usize, thread_count * iterations), state.borrows);
    try expectStressInvariants(&state, &pool, max_connections);
}

test "ConnPool stress: eviction racing with borrow never recycles a live connection" {
    const allocator = std.testing.allocator;
    var state: StressState = undefined;
    try state.setup(allocator);
    defer state.live.deinit(allocator);
    // Every connection starts failing its health check after the first one, so
    // the pool keeps dropping entries and opening replacements while borrowers
    // are inside other ones.
    state.fail_ping_after = 4;

    const max_connections = 4;
    const thread_count = 8;
    const iterations = 30;

    var options = state.options(1, max_connections, 1000);
    // An entry the reaper backdated is stale by the pool's own rule too, so the
    // borrow-path eviction can drop it as well; and `max_lifetime_secs` is what
    // turns the evicting workers' backdated `created_at` into a close.
    options.max_idle_secs = 30;
    options.max_lifetime_secs = 1;
    var pool = try StressPool.init(allocator, options);
    defer pool.deinit();

    // The idle-scan entry points, checked once deterministically before the
    // storm. They have no other coverage in this file, and the storm itself
    // cannot assert on them: which thread closes a backdated entry depends on
    // who reaches the pool mutex first, and a borrower that picks one up closes
    // it in `selectNoLock` rather than leaving it for the reaper.
    //
    // Grow past `min_connections` first: issue #10 floors reap at min, so a
    // fresh pool (total == min) would answer 0 and skip the path this probe
    // is here to exercise.
    {
        var extra: [3]*StressDriver = undefined;
        for (&extra) |*slot| slot.* = try pool.borrow();
        for (extra) |c| pool.release(c);

        const io = pool.io;
        pool.mutex.lockUncancelable(io);
        const now = unixTimestamp();
        for (pool.available.items) |entry| entry.idle_since = now - 60;
        const idle_now = pool.available.items.len;
        const min = pool.options.min_connections;
        pool.mutex.unlock(io);
        try std.testing.expect(idle_now > min);
        try std.testing.expectEqual(idle_now - min, pool.reapIdleConnections(1));
        try std.testing.expectEqual(min, pool.stats().total);
    }

    // The holder goes first, and the borrowers are not spawned until it is
    // actually holding: "a connection stayed lent for the whole storm" is then a
    // construction rather than a hope about the scheduler. Spawning the
    // borrowers first (as this test used to) let them finish their whole loop
    // before the holder ever got a connection on a machine with few free cores,
    // and the run then observed a peak of one — the coverage guard below failed
    // on CI's Linux runner for exactly that reason while passing everywhere
    // else. Every spawn failure below still has a bounded way out, so a failure
    // cannot leave a thread running past the test body.
    var holder = StressHolder{ .state = &state, .pool = &pool };
    const holder_thread = std.Thread.spawn(.{}, StressHolder.run, .{&holder}) catch |err| {
        return err;
    };
    var spins: usize = 0;
    while (!holder.holding.load(.acquire) and spins < 5000) : (spins += 1) {
        pool.io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    const holder_started = holder.holding.load(.acquire);
    if (!holder_started) {
        // Nothing to storm against: the holder never got a connection, so the
        // run would be about the setup rather than about the race. Unwind and
        // report it as the failure it is.
        state.stop.store(true, .release);
        holder_thread.join();
        return error.HolderNeverBorrowed;
    }

    var workers: [thread_count]StressWorker = undefined;
    var threads: [thread_count]std.Thread = undefined;
    var spawned: usize = 0;
    for (&workers, &threads, 0..) |*worker, *thread, i| {
        // One borrower in four drops the connection it was given instead of
        // pooling it, so `unlinkConnection`/`destroyConnection` keep running
        // against live borrows while the other three hand connections back and
        // forth — which is what keeps both halves of the race alive at once:
        // entries being closed, and entries being lent and returned. Leaving
        // most of the borrowers pooling their connections also keeps the pool
        // from draining to nothing, where every borrow would have no choice
        // but to open a connection and the entries would never be shared at all.
        worker.* = .{
            .state = &state,
            .pool = &pool,
            .iterations = iterations,
            .evict_on_release = (i % 4) == 3,
        };
        thread.* = std.Thread.spawn(.{}, StressWorker.run, .{worker}) catch |err| {
            state.stop.store(true, .release);
            for (threads[0..spawned]) |*t| t.join();
            holder_thread.join();
            return err;
        };
        spawned += 1;
    }

    var reaper = StressReaper{ .state = &state, .pool = &pool };
    const reaper_thread = std.Thread.spawn(.{}, StressReaper.run, .{&reaper}) catch |err| {
        state.stop.store(true, .release);
        for (&threads) |*thread| thread.join();
        holder_thread.join();
        return err;
    };
    // Wait for a full pass before letting the storm end, so "the idle scans ran
    // while connections were lent out" is a fact about this run rather than
    // about the scheduler.
    spins = 0;
    while (!reaper.passed.load(.acquire) and spins < 5000) : (spins += 1) {
        pool.io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    const reaper_passed = reaper.passed.load(.acquire);

    for (&threads) |*thread| thread.join();
    state.stop.store(true, .release);
    reaper_thread.join();
    holder_thread.join();

    // Invariant 2: the connection was in one borrower's hands for the whole
    // storm, and it is still the entry the pool lent out. The peak is a fact
    // about the run's construction rather than about the scheduler: the holder
    // was holding before the first borrower was spawned, so any borrower that
    // borrowed at all makes it two.
    try std.testing.expect(holder_started);
    try std.testing.expect(holder.intact.load(.acquire));
    try std.testing.expect(state.peak >= 2);
    // ... and the storm really did close connections while others were lent
    // out: the reaper's scans ran against live borrowers, the evicting
    // borrowers saw their own connection dropped on release, and the health
    // checks dropped pooled connections whose replacement the pool then opened.
    // The pool holds at most `max_connections`, so the borrows that are served
    // on top of that are served by reusing or opening — and with the borrowers
    // that drop what they were given, `connects` has to run far above the eight
    // a connection needs to reach its fourth check below.
    try std.testing.expect(reaper_passed);
    try std.testing.expect(state.reap_passes.load(.monotonic) > 0);
    try std.testing.expect(state.closes.load(.monotonic) > 0);
    try std.testing.expect(state.connects.load(.monotonic) >= 8);
    try std.testing.expect(state.ping_failures.load(.monotonic) > 0);
    // Every borrower was served: with a 1 s budget and the pool's own release
    // and reap signals in flight, a borrow that gives up means a parked
    // borrower was not woken.
    try std.testing.expectEqual(@as(usize, 0), state.borrow_errors.load(.monotonic));
    try std.testing.expectEqual(@as(usize, thread_count * iterations + 1), state.borrows);
    try expectStressInvariants(&state, &pool, max_connections);
}

test "ConnPool stress: every parked waiter is served when connections come back" {
    const allocator = std.testing.allocator;
    var state: StressState = undefined;
    try state.setup(allocator);
    defer state.live.deinit(allocator);

    // More borrowers than connections, all of them parked before a single
    // connection is handed back: the pool has to wake every waiter it parked,
    // not just the first one it happens to serve.
    const max_connections = 4;
    const waiters = 8;
    const cycles = 5;

    var pool = try StressPool.init(allocator, state.options(max_connections, max_connections, 8000));
    defer pool.deinit();

    // Take the whole pool, so the waiters have nowhere to go.
    var held: [max_connections]StressState.Borrow = undefined;
    for (&held) |*b| b.* = state.borrowOne(&pool) orelse return error.PoolExhausted;

    var waiter_states: [waiters]StressWaiter = undefined;
    var threads: [waiters]std.Thread = undefined;
    for (&waiter_states, &threads) |*waiter, *thread| {
        waiter.* = .{ .state = &state, .pool = &pool, .cycles = cycles };
        thread.* = try std.Thread.spawn(.{}, StressWaiter.run, .{waiter});
    }

    // Deterministic synchronization point (the same one the single-waiter case
    // uses): a waiter registers its ticket and starts waiting inside one
    // critical section, so once all eight tickets are visible every thread is
    // committed to parking and cannot miss a release.
    var all_parked = false;
    var spins: usize = 0;
    while (!all_parked and spins < 2000) : (spins += 1) {
        const io = pool.io;
        pool.mutex.lockUncancelable(io);
        all_parked = pool.wait_tickets.items.len == waiters;
        pool.mutex.unlock(io);
        if (!all_parked) pool.io.sleep(std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }

    // Release unconditionally, so a pool that loses a wake-up fails the
    // assertions below (on the waiter's budget) instead of hanging the run.
    for (&held) |*b| state.releaseOne(&pool, b.*);

    for (&threads) |*thread| thread.join();

    try std.testing.expect(all_parked);
    // Coverage rather than timing: the parks were observed above, so the wait
    // path was entered and `onWait` cannot have stayed at zero.
    try std.testing.expect(state.waits.load(.monotonic) >= waiters);
    try std.testing.expectEqual(@as(usize, 0), state.borrow_errors.load(.monotonic));
    try std.testing.expectEqual(@as(usize, max_connections + waiters * cycles), state.borrows);
    try expectStressInvariants(&state, &pool, max_connections);
}

test "ConnPool does not hold its mutex while rolling back a leaked transaction" {
    // Twin of the openConnection regression: a stuck `ROLLBACK` on `release`
    // used to run under the pool mutex, so one half-open socket froze every
    // concurrent borrow/release/stats. The entry stays out of `available`
    // for the round trip; the lock does not.
    const allocator = std.heap.page_allocator;
    const Result = driver.Result;

    const Gate = struct {
        var open = std.atomic.Value(bool).init(true);
        var entered = std.atomic.Value(bool).init(false);
        var stats_done = std.atomic.Value(bool).init(false);
        var next_id: usize = 0;

        const SlowTx = struct {
            id: usize = 0,

            pub fn asDriver(self: *@This()) driver.Driver {
                return .{ .ptr = self, .vtable = &vtable };
            }
            pub fn close(self: *@This()) void {
                _ = self;
            }

            fn gExec(_: *anyopaque, _: ?*const driver.ExecutionContext, sql: []const u8, _: []const Value) driver.Error!Result {
                if (std.mem.eql(u8, sql, "ROLLBACK")) {
                    entered.store(true, .release);
                    while (!open.load(.acquire)) std.Thread.yield() catch {};
                }
                return .{ .rows_affected = 0, .last_insert_id = null, .rows_affected_known = true };
            }
            fn gQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
                unreachable;
            }
            fn gBeginTx(_: *anyopaque) driver.Error!driver.Tx {
                unreachable;
            }
            fn gBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
                unreachable;
            }
            fn gClose(_: *anyopaque) void {
                unreachable;
            }
            fn gDialect(_: *anyopaque) Dialect {
                return .sqlite;
            }
            fn gPing(_: *anyopaque) driver.Error!void {}
            fn gInTransaction(_: *anyopaque) bool {
                return true;
            }

            const vtable = driver.Driver.VTable{
                .exec = gExec,
                .query = gQuery,
                .beginTx = gBeginTx,
                .close = gClose,
                .dialect = gDialect,
                .ping = gPing,
                .inTransaction = gInTransaction,
                .beginSavepoint = gBeginSavepoint,
            };
        };

        fn connect(a: std.mem.Allocator) !SlowTx {
            _ = a;
            next_id += 1;
            return .{ .id = next_id };
        }

        fn releaseHold(pool: *ConnPool(SlowTx), conn: *SlowTx) void {
            pool.release(conn);
        }

        fn readStats(pool: *ConnPool(SlowTx)) void {
            _ = pool.stats();
            stats_done.store(true, .release);
        }
    };

    var pool = try ConnPool(Gate.SlowTx).init(allocator, .{
        .connect = Gate.connect,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
    });
    defer pool.deinit();

    const held = try pool.borrow();
    Gate.open.store(false, .release);
    Gate.entered.store(false, .release);
    Gate.stats_done.store(false, .release);

    const releaser = try std.Thread.spawn(.{}, Gate.releaseHold, .{ &pool, held });
    var spins: usize = 0;
    while (!Gate.entered.load(.acquire) and spins < 200_000) : (spins += 1) {
        std.Thread.yield() catch {};
    }
    try std.testing.expect(Gate.entered.load(.acquire));

    const reader = try std.Thread.spawn(.{}, Gate.readStats, .{&pool});
    var waited: usize = 0;
    while (!Gate.stats_done.load(.acquire) and waited < 200) : (waited += 1) {
        std.Io.sleep(pool.io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    const blocked = !Gate.stats_done.load(.acquire);

    Gate.open.store(true, .release);
    releaser.join();
    reader.join();

    try std.testing.expect(!blocked);
}

test "ConnPool does not hold its mutex while a connection is opening" {
    // The regression behind BUG-043 in a consumer: a request commits its
    // transaction and then needs the pool again — to return the connection, to
    // borrow one for the response, or merely to read `stats()` — while another
    // thread is inside `openConnection`. Connecting while holding the pool's
    // mutex turns one slow handshake into a freeze of *every* request: 0% CPU,
    // nothing in flight in the database, and hangs that start right after a
    // commit (which is exactly where the release happens).
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const Pool = ConnPool(SQLiteDriver);
    const allocator = std.heap.page_allocator;

    const Gate = struct {
        var open = std.atomic.Value(bool).init(true);
        var entered = std.atomic.Value(bool).init(false);
        var holding = std.atomic.Value(bool).init(false);
        var release_now = std.atomic.Value(bool).init(false);
        var stats_done = std.atomic.Value(bool).init(false);

        fn connect(a: std.mem.Allocator) !SQLiteDriver {
            entered.store(true, .release);
            while (!open.load(.acquire)) std.Thread.yield() catch {};
            return SQLiteDriver.open(a, ":memory:");
        }

        /// Takes the one idle connection and holds it, so the second borrower
        /// has to open a new one.
        fn hold(pool: *Pool) void {
            const c = pool.borrow() catch return;
            holding.store(true, .release);
            while (!release_now.load(.acquire)) std.Thread.yield() catch {};
            pool.release(c);
        }

        fn borrowSecond(pool: *Pool) void {
            const c = pool.borrow() catch return;
            pool.release(c);
        }

        fn readStats(pool: *Pool) void {
            _ = pool.stats();
            stats_done.store(true, .release);
        }
    };

    // `init` warms `min_connections` through the same factory, so the gate is
    // open for that and closed afterwards.
    var pool = try Pool.init(allocator, .{
        .connect = Gate.connect,
        .min_connections = 1,
        .max_connections = 2,
        .health_check_on_borrow = false,
        .max_wait_ms = 2_000,
    });
    defer pool.deinit();
    Gate.open.store(false, .release);
    Gate.entered.store(false, .release);

    const holder = try std.Thread.spawn(.{}, Gate.hold, .{&pool});
    var spins: usize = 0;
    while (!Gate.holding.load(.acquire) and spins < 200_000) : (spins += 1) {
        std.Thread.yield() catch {};
    }
    try std.testing.expect(Gate.holding.load(.acquire));

    // The second borrower must open a connection: the gate holds it inside the
    // factory, which is the window under test.
    const opener = try std.Thread.spawn(.{}, Gate.borrowSecond, .{&pool});
    spins = 0;
    while (!Gate.entered.load(.acquire) and spins < 200_000) : (spins += 1) {
        std.Thread.yield() catch {};
    }
    try std.testing.expect(Gate.entered.load(.acquire));

    // With the handshake still in flight, another caller must still get the
    // mutex. `stats()` is the cheapest such caller and reads only bookkeeping.
    const reader = try std.Thread.spawn(.{}, Gate.readStats, .{&pool});
    var waited: usize = 0;
    while (!Gate.stats_done.load(.acquire) and waited < 200) : (waited += 1) {
        std.Io.sleep(pool.io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
    }
    const blocked = !Gate.stats_done.load(.acquire);

    // Release the handshake either way, so the test cannot hang on the bug it
    // is looking for.
    Gate.open.store(true, .release);
    opener.join();
    Gate.release_now.store(true, .release);
    holder.join();
    reader.join();

    try std.testing.expect(!blocked);
}

test "ConnPool reports the age of the oldest outstanding borrow" {
    // The diagnosis for "connections slowly get used up": a borrow that is taken
    // and never released. `stats().oldest_borrow_ms` is the number a watchdog
    // reads, and the exhaustion warning carries it too.
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
    });
    defer pool.deinit();

    try std.testing.expectEqual(@as(i64, 0), pool.stats().oldest_borrow_ms);

    const c = try pool.borrow();
    // The stamp has second resolution (`unixTimestamp`), so a same-second check
    // only asserts "something is borrowed"; a sleep would make the test slow
    // without making it stronger.
    try std.testing.expectEqual(@as(usize, 1), pool.stats().in_use);
    try std.testing.expect(pool.stats().oldest_borrow_ms >= 0);

    pool.release(c);
    try std.testing.expectEqual(@as(i64, 0), pool.stats().oldest_borrow_ms);
    try std.testing.expectEqual(@as(usize, 0), pool.stats().in_use);
}

test "ConnPool: a transaction holding the only connection makes a second borrow time out, not deadlock" {
    // The shape a consumer hit as "the request hangs after commit". A pool of
    // one, a transaction that still owns that connection (`tx.deinit` is what
    // returns it), and code below it that borrows another: there is no second
    // connection to hand out, so the second borrow waits out its budget and
    // reports `PoolWaitTimeout` — and, because the first borrow is still
    // outstanding, the warning names its age. Sizing the pool for the
    // concurrency, or finishing the transaction before borrowing, is the fix;
    // this test pins that zent says so instead of blocking forever.
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_wait_ms = 20,
    });
    defer pool.deinit();

    // The driver-level entry point is what a transaction goes through; it takes
    // the pool's only connection and holds it until `deinit`.
    const drv = pool.asDriver();
    var tx = try drv.beginTx();
    defer tx.deinit();

    try std.testing.expectEqual(@as(usize, 1), pool.stats().in_use);
    try std.testing.expectError(error.PoolWaitTimeout, pool.borrow());

    // The transaction still owns the connection and is still usable: the failed
    // borrow did not disturb it.
    _ = try tx.exec("CREATE TABLE t (id INTEGER)", &.{});
}

test "ConnPool: dialect-native connect errors map to ConnectionFailed, not PoolExhausted" {
    // Real drivers return PostgresConnectFailed / MySQLConnectFailed /
    // SqliteOpenFailed from their connect factories (unlike mocks that return
    // ConnectionFailed directly). Without mapping them in borrowErrorFor, a
    // database outage surfaced as PoolExhausted.
    const allocator = std.testing.allocator;
    const NativeConnectFailDriver = struct {
        id: usize = 0,
        pub fn close(_: *@This()) void {}
        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }
        const vtable = driver.Driver.VTable{
            .exec = struct {
                fn f(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
                    unreachable;
                }
            }.f,
            .query = struct {
                fn f(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
                    unreachable;
                }
            }.f,
            .beginTx = struct {
                fn f(_: *anyopaque) driver.Error!driver.Tx {
                    unreachable;
                }
            }.f,
            .close = struct {
                fn f(_: *anyopaque) void {}
            }.f,
            .dialect = struct {
                fn f(_: *anyopaque) Dialect {
                    return .postgres;
                }
            }.f,
            .ping = struct {
                fn f(_: *anyopaque) driver.Error!void {}
            }.f,
            .inTransaction = struct {
                fn f(_: *anyopaque) bool {
                    return false;
                }
            }.f,
            .beginSavepoint = struct {
                fn f(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
                    unreachable;
                }
            }.f,
        };
    };

    inline for (.{
        error.PostgresConnectFailed,
        error.MySQLConnectFailed,
        error.MySQLInitFailed,
        error.MySQLConfigFailed,
        error.SqliteOpenFailed,
    }) |connect_err| {
        const State = struct {
            var calls: usize = 0;
            fn f(_: std.mem.Allocator) !NativeConnectFailDriver {
                calls += 1;
                if (calls == 1) return .{};
                return connect_err;
            }
        };
        State.calls = 0;
        var pool = try ConnPool(NativeConnectFailDriver).init(allocator, .{
            .connect = State.f,
            .min_connections = 1,
            .max_connections = 2,
            .max_retries = 0,
            .health_check_on_borrow = false,
            .reset_session_on_release = false,
        });
        defer pool.deinit();

        // Hold the initial connection so the next borrow must open a new one,
        // exercising the factory's dialect-native failure path.
        const first = try pool.borrow();
        defer pool.release(first);

        try std.testing.expectError(error.ConnectionFailed, pool.borrow());
    }
}

test "ConnPool: pooled Tx forwards savepoint, savepointRollback, and savepointRelease" {
    const allocator = std.testing.allocator;
    const sqlite = @import("sqlite.zig");
    var pool = try ConnPool(sqlite.SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !sqlite.SQLiteDriver {
                return sqlite.SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .reset_session_on_release = false,
    });
    defer pool.deinit();

    const drv = pool.asDriver();
    _ = try drv.exec("CREATE TABLE pooled_sp (id INTEGER PRIMARY KEY)", &.{});

    {
        var tx = try drv.beginTx();
        defer tx.deinit();
        _ = try tx.exec("INSERT INTO pooled_sp (id) VALUES (1)", &.{});
        try tx.savepoint("sp1");
        _ = try tx.exec("INSERT INTO pooled_sp (id) VALUES (2)", &.{});
        try tx.savepointRollback("sp1");
        _ = try tx.exec("INSERT INTO pooled_sp (id) VALUES (3)", &.{});
        try tx.savepointRelease("sp1");
        try tx.commit();

        try std.testing.expectError(error.TxFailed, tx.savepoint("sp_done"));
    }

    var rows = try drv.query("SELECT id FROM pooled_sp ORDER BY id", &.{});
    defer rows.deinit();
    const r1 = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 1), r1.getInt(0).?);
    const r2 = rows.next() orelse return error.NoRow;
    try std.testing.expectEqual(@as(i64, 3), r2.getInt(0).?);
    try std.testing.expect(rows.next() == null);
    try std.testing.expect(rows.nextError() == null);
}

test "ConnPool: selectNoLock stamps borrowed_at on warm and reused connections" {
    const allocator = std.testing.allocator;
    const sqlite = @import("sqlite.zig");
    var pool = try ConnPool(sqlite.SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !sqlite.SQLiteDriver {
                return sqlite.SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .reset_session_on_release = false,
    });
    defer pool.deinit();

    // Warmed-up connection (never opened through openAndTake): previously
    // `borrowed_at` stayed null forever, so `oldest_borrow_ms` was always 0.
    const c1 = try pool.borrow();
    const entry1: *@TypeOf(pool).PooledEntry = @fieldParentPtr("conn", c1);
    try std.testing.expect(entry1.borrowed_at != null);
    // Backdate borrowed_at by 5s to assert stats().oldest_borrow_ms observes it.
    entry1.borrowed_at = unixTimestamp() - 5;
    try std.testing.expect(pool.stats().oldest_borrow_ms >= 5_000);
    pool.release(c1);
    try std.testing.expectEqual(@as(i64, 0), pool.stats().oldest_borrow_ms);

    // Re-borrowed connection must also stamp borrowed_at again.
    const c2 = try pool.borrow();
    defer pool.release(c2);
    const entry2: *@TypeOf(pool).PooledEntry = @fieldParentPtr("conn", c2);
    try std.testing.expect(entry2.borrowed_at != null);
    entry2.borrowed_at = unixTimestamp() - 3;
    try std.testing.expect(pool.stats().oldest_borrow_ms >= 3_000);
}

test "ConnPool: pingIdleConnections wakes a borrower parked while the entry was popped" {
    const allocator = std.testing.allocator;
    const SlowPingDriver = struct {
        ping_entered: *std.atomic.Value(bool),
        allow_ping_finish: *std.atomic.Value(bool),

        const SelfDrv = @This();

        pub fn close(_: *SelfDrv) void {}

        pub fn asDriver(self: *SelfDrv) driver.Driver {
            return .{
                .ptr = self,
                .vtable = &.{
                    .exec = struct {
                        fn f(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
                            return .{ .rows_affected = 0, .last_insert_id = null };
                        }
                    }.f,
                    .query = struct {
                        fn f(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
                            return error.QueryFailed;
                        }
                    }.f,
                    .beginTx = struct {
                        fn f(_: *anyopaque) driver.Error!driver.Tx {
                            return error.TxFailed;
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
                        fn f(ptr: *anyopaque) driver.Error!void {
                            const s: *SelfDrv = @ptrCast(@alignCast(ptr));
                            s.ping_entered.store(true, .release);
                            while (!s.allow_ping_finish.load(.acquire)) {
                                std.Thread.yield() catch {};
                            }
                        }
                    }.f,
                    .inTransaction = struct {
                        fn f(_: *anyopaque) bool {
                            return false;
                        }
                    }.f,
                    .beginSavepoint = struct {
                        fn f(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
                            return error.TxFailed;
                        }
                    }.f,
                },
            };
        }
    };

    const Shared = struct {
        ping_entered: std.atomic.Value(bool) = .init(false),
        allow_ping_finish: std.atomic.Value(bool) = .init(false),
    };
    var shared = Shared{};

    const Pool = ConnPool(SlowPingDriver);
    var pool = try Pool.init(allocator, .{
        .connect_ctx = &shared,
        .connectCtx = struct {
            fn f(ctx: ?*anyopaque, _: std.mem.Allocator) !SlowPingDriver {
                const s: *Shared = @ptrCast(@alignCast(ctx));
                return .{
                    .ping_entered = &s.ping_entered,
                    .allow_ping_finish = &s.allow_ping_finish,
                };
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .max_wait_ms = 2_000,
        .health_check_on_borrow = false,
    });
    defer pool.deinit();

    // Thread 1: pings the single idle connection (popping it out of available).
    const pinger = try std.Thread.spawn(.{}, struct {
        fn run(p: *Pool) void {
            _ = p.pingIdleConnections();
        }
    }.run, .{&pool});

    while (!shared.ping_entered.load(.acquire)) {
        std.Thread.yield() catch {};
    }

    // Thread 2: attempts to borrow while the single connection is popped for
    // pinging -> parks on pool.cond.
    var borrow_ok = std.atomic.Value(bool).init(false);
    const borrower = try std.Thread.spawn(.{}, struct {
        fn run(p: *Pool, ok_flag: *std.atomic.Value(bool)) void {
            if (p.borrow()) |conn| {
                p.release(conn);
                ok_flag.store(true, .release);
            } else |_| {}
        }
    }.run, .{ &pool, &borrow_ok });

    // Wait until borrower is registered as a waiter, then let ping finish.
    while (pool.stats().waiters == 0) {
        std.Thread.yield() catch {};
    }
    shared.allow_ping_finish.store(true, .release);

    pinger.join();
    borrower.join();
    try std.testing.expect(borrow_ok.load(.acquire));
}

test "ConnPool.pingIdleConnections inspects every idle connection (FIFO), not just the tail" {
    const allocator = std.testing.allocator;

    const ProbeConn = struct {
        id: usize,
        fail_ping: *std.atomic.Value(bool),
        ping_count: *std.atomic.Value(usize),

        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }
        pub fn close(_: *@This()) void {}
        fn execFn(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            return .{ .rows_affected = 0, .rows_affected_known = true, .last_insert_id = null };
        }
        fn queryFn(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
            unreachable;
        }
        fn beginTxFn(_: *anyopaque) driver.Error!driver.Tx {
            unreachable;
        }
        fn closeFn(_: *anyopaque) void {}
        fn dialectFn(_: *anyopaque) Dialect {
            return Dialect.sqlite;
        }
        fn pingFn(ptr: *anyopaque) driver.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            _ = self.ping_count.fetchAdd(1, .monotonic);
            if (self.fail_ping.load(.acquire)) return error.ConnectionFailed;
        }
        fn inTxFn(_: *anyopaque) bool {
            return false;
        }
        fn spFn(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            unreachable;
        }
        const vtable = driver.Driver.VTable{
            .exec = execFn,
            .query = queryFn,
            .beginTx = beginTxFn,
            .close = closeFn,
            .dialect = dialectFn,
            .ping = pingFn,
            .inTransaction = inTxFn,
            .beginSavepoint = spFn,
        };
    };

    var fails = [_]std.atomic.Value(bool){
        std.atomic.Value(bool).init(true), // conn 0 (front): dead
        std.atomic.Value(bool).init(true), // conn 1 (middle): dead
        std.atomic.Value(bool).init(false), // conn 2 (tail): healthy
    };
    var pings = [_]std.atomic.Value(usize){
        std.atomic.Value(usize).init(0),
        std.atomic.Value(usize).init(0),
        std.atomic.Value(usize).init(0),
    };
    var next_id = std.atomic.Value(usize).init(0);

    const Factory = struct {
        fails: *[3]std.atomic.Value(bool),
        pings: *[3]std.atomic.Value(usize),
        next_id: *std.atomic.Value(usize),

        fn open(ctx: ?*anyopaque, _: std.mem.Allocator) anyerror!ProbeConn {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const i = self.next_id.fetchAdd(1, .monotonic);
            return .{ .id = i, .fail_ping = &self.fails[i], .ping_count = &self.pings[i] };
        }
    };
    var factory = Factory{ .fails = &fails, .pings = &pings, .next_id = &next_id };

    const Pool = ConnPool(ProbeConn);
    var pool = try Pool.init(allocator, .{
        .connect_ctx = &factory,
        .connectCtx = Factory.open,
        .min_connections = 3,
        .max_connections = 3,
        .health_check_on_borrow = false,
    });
    defer pool.deinit();

    const healthy = pool.pingIdleConnections();
    try std.testing.expectEqual(@as(usize, 1), healthy);
    try std.testing.expectEqual(@as(usize, 1), pool.stats().total);
    try std.testing.expectEqual(@as(usize, 1), pool.stats().available);
    for (&pings) |*pc| {
        try std.testing.expectEqual(@as(usize, 1), pc.load(.monotonic));
    }
}

test "Pass 27 pool: borrowWithTimeout(0) returns PoolWaitTimeout immediately and driverInTransaction does not block" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .max_wait_ms = 2000,
        .max_retries = 3,
        .retry_backoff_ms = 100,
        .health_check_on_borrow = false,
    });
    defer pool.deinit();

    const held = try pool.borrow();
    defer pool.release(held);

    // Saturated pool: driverInTransaction must return false immediately without
    // borrowing or incrementing exhausted_total.
    const drv = pool.asDriver();
    try std.testing.expect(!drv.inTransaction());
    try std.testing.expectEqual(@as(u64, 0), pool.stats().exhausted_total);

    // borrowWithTimeout(0) must return PoolWaitTimeout immediately without
    // sleeping through max_retries * retry_backoff_ms (600ms).
    const t0 = std.Io.Clock.Timestamp.now(pool.io, .awake);
    try std.testing.expectError(error.PoolWaitTimeout, pool.borrowWithTimeout(0));
    const elapsed_ms = t0.untilNow(pool.io).raw.toMilliseconds();
    try std.testing.expect(elapsed_ms < 200);
}

test "ConnPool: double release is idempotent and does not duplicate available entry" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var release_count = std.atomic.Value(usize).init(0);
    const onRelease = struct {
        fn cb(ctx: ?*anyopaque) void {
            const c: *std.atomic.Value(usize) = @ptrCast(@alignCast(ctx.?));
            _ = c.fetchAdd(1, .monotonic);
        }
    }.cb;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .metrics = .{
            .context = &release_count,
            .onRelease = onRelease,
        },
    });
    defer pool.deinit();

    const conn = try pool.borrow();
    try std.testing.expectEqual(@as(usize, 0), pool.stats().available);

    // Serial double-release must be a no-op on the second call.
    pool.release(conn);
    pool.release(conn);

    try std.testing.expectEqual(@as(usize, 1), pool.stats().total);
    try std.testing.expectEqual(@as(usize, 1), pool.stats().available);
    try std.testing.expectEqual(@as(usize, 1), release_count.load(.monotonic));

    // Re-borrowing still hands out the single healthy connection.
    const conn2 = try pool.borrow();
    try std.testing.expectEqual(conn, conn2);
    try std.testing.expectEqual(@as(usize, 0), pool.stats().available);
    pool.release(conn2);
    try std.testing.expectEqual(@as(usize, 1), pool.stats().available);
}

test "ConnPool: PooledTx commit after rollback returns TxFailed and rollback stays idempotent" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
    });
    defer pool.deinit();

    const drv = pool.asDriver();

    // Rollback -> repeat rollback (idempotent) -> commit (must fail with TxFailed).
    {
        var tx = try drv.beginTx();
        defer tx.deinit();
        try tx.rollback();
        try tx.rollback();
        try std.testing.expectError(error.TxFailed, tx.commit());
    }

    // Commit -> repeat commit (must fail with TxFailed) -> rollback (idempotent).
    {
        var tx = try drv.beginTx();
        defer tx.deinit();
        try tx.commit();
        try std.testing.expectError(error.TxFailed, tx.commit());
        try tx.rollback();
    }

    try std.testing.expectEqual(@as(usize, 1), pool.stats().available);
}

test "ConnPool.borrowCtx with max_wait_ms = 0 and positive deadline retries and reports real errors" {
    const allocator = std.testing.allocator;

    const FlakyState = struct {
        var succeed_initial: usize = 0;
        var fail_remaining: usize = 0;
        var attempts: usize = 0;

        fn connect(_: std.mem.Allocator) !StubDriver {
            if (succeed_initial > 0) {
                succeed_initial -= 1;
                return .{};
            }
            attempts += 1;
            if (fail_remaining > 0) {
                fail_remaining -= 1;
                return error.ConnectionFailed;
            }
            return .{};
        }
    };

    const positive_ctx = driver.ExecutionContext{
        .deadline_ns = driver.monotonicNs() + 5_000 * std.time.ns_per_ms,
    };

    // (a1) Transient connect failure retries and succeeds (not PoolWaitTimeout).
    FlakyState.succeed_initial = 1;
    FlakyState.fail_remaining = 1;
    FlakyState.attempts = 0;
    {
        var pool = try ConnPool(StubDriver).init(allocator, .{
            .connect = FlakyState.connect,
            .min_connections = 1,
            .max_connections = 2,
            .max_wait_ms = 0,
            .max_retries = 2,
            .retry_backoff_ms = 1,
            .health_check_on_borrow = false,
        });
        defer pool.deinit();

        const c1 = try pool.borrow();
        defer pool.release(c1);

        const c2 = try pool.borrowCtx(&positive_ctx);
        pool.release(c2);
        try std.testing.expectEqual(@as(usize, 2), FlakyState.attempts);
    }

    // (a2) Persistent connect failure exhausts retries and surfaces ConnectionFailed (not PoolWaitTimeout).
    FlakyState.succeed_initial = 1;
    FlakyState.fail_remaining = 10;
    FlakyState.attempts = 0;
    {
        var pool = try ConnPool(StubDriver).init(allocator, .{
            .connect = FlakyState.connect,
            .min_connections = 1,
            .max_connections = 2,
            .max_wait_ms = 0,
            .max_retries = 2,
            .retry_backoff_ms = 1,
            .health_check_on_borrow = false,
        });
        defer pool.deinit();

        const c1 = try pool.borrow();
        defer pool.release(c1);

        try std.testing.expectError(error.ConnectionFailed, pool.borrowCtx(&positive_ctx));
        try std.testing.expectEqual(@as(usize, 3), FlakyState.attempts);
    }

    // (b) Full pool with max_wait_ms = 0 and positive deadline returns PoolExhausted (not PoolWaitTimeout).
    {
        var pool = try ConnPool(StubDriver).init(allocator, .{
            .connect = stubConnect,
            .min_connections = 1,
            .max_connections = 1,
            .max_wait_ms = 0,
            .max_retries = 2,
            .retry_backoff_ms = 1,
            .health_check_on_borrow = false,
        });
        defer pool.deinit();

        const held = try pool.borrow();
        defer pool.release(held);

        try std.testing.expectError(error.PoolExhausted, pool.borrowCtx(&positive_ctx));

        // (c) Already-expired deadline (remainingMs() == 0) still returns PoolWaitTimeout immediately.
        const expired_ctx = driver.ExecutionContext{
            .deadline_ns = driver.monotonicNs() - 10 * std.time.ns_per_ms,
        };
        try std.testing.expectEqual(@as(?u32, 0), expired_ctx.remainingMs());
        try std.testing.expectError(error.PoolWaitTimeout, pool.borrowCtx(&expired_ctx));
    }

    // (c2) Already-expired deadline performs only a single non-blocking attempt without retrying.
    FlakyState.succeed_initial = 1;
    FlakyState.fail_remaining = 10;
    FlakyState.attempts = 0;
    {
        var pool = try ConnPool(StubDriver).init(allocator, .{
            .connect = FlakyState.connect,
            .min_connections = 1,
            .max_connections = 2,
            .max_wait_ms = 0,
            .max_retries = 2,
            .retry_backoff_ms = 1,
            .health_check_on_borrow = false,
        });
        defer pool.deinit();

        const c1 = try pool.borrow();
        defer pool.release(c1);

        const expired_ctx = driver.ExecutionContext{
            .deadline_ns = driver.monotonicNs() - 10 * std.time.ns_per_ms,
        };
        try std.testing.expectError(error.PoolWaitTimeout, pool.borrowCtx(&expired_ctx));
        try std.testing.expectEqual(@as(usize, 1), FlakyState.attempts);
    }
}

test "ConnPool.selectNoLock evicts idle connection exceeding max_lifetime_secs on borrow" {
    const MockDriver = struct {
        pub var opens: usize = 0;
        pub var closes: usize = 0;

        id: usize = 0,

        pub fn asDriver(self: *@This()) driver.Driver {
            return .{ .ptr = self, .vtable = &vtable };
        }

        pub fn close(_: *@This()) void {
            closes += 1;
        }

        fn mockExec(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Result {
            unreachable;
        }
        fn mockQuery(_: *anyopaque, _: ?*const driver.ExecutionContext, _: []const u8, _: []const Value) driver.Error!driver.Rows {
            unreachable;
        }
        fn mockBeginTx(_: *anyopaque) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockBeginSavepoint(_: *anyopaque, _: []const u8) driver.Error!driver.Tx {
            unreachable;
        }
        fn mockClose(_: *anyopaque) void {
            unreachable;
        }
        fn mockDialect(_: *anyopaque) Dialect {
            return .sqlite;
        }
        fn mockPing(_: *anyopaque) driver.Error!void {}
        fn mockInTransaction(_: *anyopaque) bool {
            return false;
        }

        const vtable = driver.Driver.VTable{
            .exec = mockExec,
            .query = mockQuery,
            .beginTx = mockBeginTx,
            .close = mockClose,
            .dialect = mockDialect,
            .ping = mockPing,
            .inTransaction = mockInTransaction,
            .beginSavepoint = mockBeginSavepoint,
        };
    };

    MockDriver.opens = 0;
    MockDriver.closes = 0;

    const allocator = std.testing.allocator;
    var pool = try ConnPool(MockDriver).init(allocator, .{
        .connect = struct {
            fn f(_: std.mem.Allocator) !MockDriver {
                MockDriver.opens += 1;
                return MockDriver{ .id = MockDriver.opens };
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .max_idle_secs = 0,
        .max_lifetime_secs = 5,
        .health_check_on_borrow = false,
        .max_retries = 0,
    });
    defer pool.deinit();

    try std.testing.expectEqual(@as(usize, 1), MockDriver.opens);
    try std.testing.expectEqual(@as(usize, 1), pool.available.items.len);

    // Age the idle connection past max_lifetime_secs while max_idle_secs is disabled.
    pool.available.items[0].created_at = unixTimestamp() - 10;

    const fresh = try pool.borrow();
    defer pool.release(fresh);

    try std.testing.expectEqual(@as(usize, 1), MockDriver.closes);
    try std.testing.expectEqual(@as(usize, 2), MockDriver.opens);
    try std.testing.expectEqual(@as(usize, 2), fresh.id);
}

test "ConnPool health_check_interval_ms skips the borrow ping within the interval" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = true,
        .health_check_interval_ms = 60_000,
    });
    defer pool.deinit();

    // First borrow: no prior check → the ping runs and stamps last_health_check_at.
    const c1 = try pool.borrow();
    try std.testing.expect(pool.all.items[0].last_health_check_at != 0);
    pool.release(c1);

    // Pretend the last check was 1s ago (inside the 60s interval): borrow should
    // skip the ping and leave the timestamp untouched.
    pool.all.items[0].last_health_check_at = unixTimestamp() - 1;
    const stale_mark = pool.all.items[0].last_health_check_at;
    const c2 = try pool.borrow();
    try std.testing.expectEqual(stale_mark, pool.all.items[0].last_health_check_at);
    pool.release(c2);

    const stats = pool.stats();
    // One ping on the first borrow; the skipped second borrow adds none.
    try std.testing.expectEqual(@as(u64, 1), stats.ping_total);
    try std.testing.expect(stats.last_health_check_age_ms != null);
}

test "QueryStats counts statements, query_time, waits and transactions across pool, lease and tx" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .max_wait_ms = 20,
        .health_check_on_borrow = false,
        .max_retries = 0,
    });
    defer pool.deinit();

    const drv = pool.asDriver();
    _ = try drv.exec("CREATE TABLE t (id INTEGER)", &.{});

    // Pooled one-statement driver path.
    var st: driver.QueryStats = .{};
    var ctx: driver.ExecutionContext = .{ .stats = &st };
    _ = try drv.execCtx(&ctx, "INSERT INTO t VALUES (1)", &.{});
    var rows = try drv.queryCtx(&ctx, "SELECT id FROM t", &.{});
    rows.deinit();
    try std.testing.expectEqual(@as(usize, 1), st.execs);
    try std.testing.expectEqual(@as(usize, 1), st.queries);
    try std.testing.expectEqual(@as(usize, 2), st.statementCount());
    try std.testing.expectEqual(@as(usize, 0), st.tx_begin);

    // Lease + pooled transaction wrapper.
    {
        var lst: driver.QueryStats = .{};
        var lctx: driver.ExecutionContext = .{ .stats = &lst };
        var lease = try pool.leaseCtx(&lctx);
        defer lease.release();
        const ld = lease.asDriver();
        _ = try ld.execCtx(&lctx, "INSERT INTO t VALUES (2)", &.{});
        const tx = try ld.beginTxCtx(&lctx);
        defer tx.deinit();
        _ = try tx.exec("INSERT INTO t VALUES (3)", &.{});
        try tx.commit();
        try std.testing.expectEqual(@as(usize, 2), lst.execs);
        try std.testing.expectEqual(@as(usize, 1), lst.tx_begin);
        try std.testing.expectEqual(@as(usize, 1), lst.tx_commit);
        try std.testing.expectEqual(@as(usize, 0), lst.tx_rollback);
    }

    // `pool.asDriver().beginTxCtx` records into the same caller stats and
    // counts statements run through the returned Tx.
    var tst: driver.QueryStats = .{};
    var tctx: driver.ExecutionContext = .{ .stats = &tst };
    {
        const tx = try drv.beginTxCtx(&tctx);
        defer tx.deinit();
        _ = try tx.exec("INSERT INTO t VALUES (4)", &.{});
        try tx.rollback();
    }
    try std.testing.expectEqual(@as(usize, 1), tst.tx_begin);
    try std.testing.expectEqual(@as(usize, 0), tst.tx_commit);
    try std.testing.expectEqual(@as(usize, 1), tst.tx_rollback);
    try std.testing.expectEqual(@as(usize, 1), tst.execs);

    // A timed-out borrow still records the wait it spent and counts no statement.
    var waited: driver.QueryStats = .{};
    {
        const held = try pool.borrow();
        defer pool.release(held);
        var wctx: driver.ExecutionContext = .{
            .deadline_ns = driver.monotonicNs() + 2 * std.time.ns_per_ms,
            .stats = &waited,
        };
        try std.testing.expectError(error.PoolWaitTimeout, drv.execCtx(&wctx, "SELECT 1", &.{}));
    }
    try std.testing.expect(waited.wait_us > 0);
    try std.testing.expectEqual(@as(usize, 0), waited.statementCount());
}

test "Pool.Stats aggregates prepared-cache counters and health-check ping totals" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = true,
        .health_check_interval_ms = 60_000,
        .statement_cache = true,
        .reset_session_on_release = false,
    });
    defer pool.deinit();

    const drv = pool.asDriver();
    for (0..2) |_| {
        var rows = try drv.query("SELECT 1", &.{});
        rows.deinit();
    }
    const stats = pool.stats();
    try std.testing.expect(stats.cache_prepares >= 1);
    try std.testing.expect(stats.cache_hits >= 1);
    try std.testing.expect(stats.ping_total >= 1);
    try std.testing.expect(stats.last_health_check_age_ms != null);

    // A successful lease ping is a health check too: it counts in `ping_total`
    // and refreshes the entry's health-check timestamp.
    {
        var lease = try pool.lease();
        defer lease.release();
        pool.all.items[0].last_health_check_at = 0;
        const before_ping = pool.stats().ping_total;
        try lease.asDriver().ping();
        try std.testing.expect(pool.all.items[0].last_health_check_at != 0);
        try std.testing.expectEqual(before_ping + 1, pool.stats().ping_total);
    }
}

test "Pool.Stats cache counters stay monotonic when a connection is retired" {
    const SQLiteDriver = @import("sqlite.zig").SQLiteDriver;
    const allocator = std.testing.allocator;

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, ":memory:");
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .statement_cache = true,
        .reset_session_on_release = false,
    });
    defer pool.deinit();

    const drv = pool.asDriver();
    for (0..2) |_| {
        var rows = try drv.query("SELECT 1", &.{});
        rows.deinit();
    }
    const before = pool.stats();
    try std.testing.expect(before.cache_prepares >= 1);
    try std.testing.expect(before.cache_hits >= 1);

    // Evict the cached connection (the shape idle reaping / lifetime eviction /
    // dead-connection drops all use). The next borrow opens a fresh driver
    // whose cache starts at zero; the pool's exported counters must not.
    const doomed = pool.unlinkConnection(pool.all.items[0]);
    pool.destroyConnection(doomed);
    var rows = try drv.query("SELECT 1", &.{});
    rows.deinit();

    const after = pool.stats();
    try std.testing.expect(after.cache_prepares >= before.cache_prepares);
    try std.testing.expect(after.cache_hits >= before.cache_hits);
    try std.testing.expect(after.cache_misses >= before.cache_misses);
}
