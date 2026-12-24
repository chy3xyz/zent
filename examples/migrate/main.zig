const std = @import("std");
const zent = @import("zent");
const build_options = @import("build_options");

const SQLiteDriver = zent.sql_sqlite.SQLiteDriver;
// PG/MySQL are only referenced when their C bindings were discovered at
// build time (see build.zig discoverPg/discoverMySQL); a `void` placeholder
// keeps the union uniform on machines without the headers, and every use is
// guarded by a comptime branch so the placeholder is never analyzed.
const PostgresDriver = if (build_options.have_pg) zent.sql_postgres.PostgresDriver else void;
const MySQLDriver = if (build_options.have_mysql) zent.sql_mysql.MySQLDriver else void;
const migrate = zent.sql_schema;

const AnyDriver = union(enum) {
    sqlite: SQLiteDriver,
    postgres: PostgresDriver,
    mysql: MySQLDriver,

    fn asDriver(self: *AnyDriver) zent.sql_driver.Driver {
        switch (self.*) {
            .sqlite => |*drv| return drv.asDriver(),
            .postgres => |*drv| {
                if (comptime build_options.have_pg) return drv.asDriver();
                unreachable;
            },
            .mysql => |*drv| {
                if (comptime build_options.have_mysql) return drv.asDriver();
                unreachable;
            },
        }
    }

    fn close(self: *AnyDriver) void {
        switch (self.*) {
            .sqlite => |*drv| drv.close(),
            .postgres => |*drv| {
                if (comptime build_options.have_pg) drv.close();
            },
            .mysql => |*drv| {
                if (comptime build_options.have_mysql) drv.close();
            },
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    const dsn = init.environ_map.get("ZENT_DSN") orelse "sqlite:zent.db";
    const dir = init.environ_map.get("ZENT_MIGRATIONS_DIR") orelse "migrations";
    // `zig build migrate-rollback` passes the command as `--cmd down` instead
    // of `setEnvironmentVariable`: any run-step variable replaces the child's
    // whole environment with a map materialised from the build-script process,
    // which would cut the caller's $ZENT_DSN off. The variable still works for
    // a direct `zig-out/bin/migrate` invocation; the flag wins when both are
    // set.
    var command: []const u8 = init.environ_map.get("ZENT_MIGRATE_CMD") orelse "up";
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var i: usize = 1; // argv[0] is the program name.
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--cmd")) {
            if (i + 1 >= argv.len) {
                std.debug.print("--cmd needs a value (expected 'up' or 'down')\n", .{});
                return error.MissingCommandValue;
            }
            command = argv[i + 1];
            i += 1;
        } else {
            // Fail rather than fall through to "up": a typo'd flag on a
            // rollback must not turn into a fresh apply.
            std.debug.print("Unknown argument: {s} (only --cmd <up|down> is accepted)\n", .{argv[i]});
            return error.UnknownArgument;
        }
    }

    var any_driver = try connectFromDsn(allocator, dsn);
    defer any_driver.close();
    const driver = any_driver.asDriver();

    if (std.mem.eql(u8, command, "up")) {
        try migrate.migrateFromFiles(init.io, allocator, driver, dir);
        std.debug.print("Migrations applied successfully.\n", .{});
    } else if (std.mem.eql(u8, command, "down")) {
        const steps_str = init.environ_map.get("ZENT_MIGRATE_STEPS") orelse "1";
        const steps = try std.fmt.parseInt(usize, steps_str, 10);
        try migrate.rollbackFiles(init.io, allocator, driver, dir, steps);
        std.debug.print("Rolled back {d} migration(s).\n", .{steps});
    } else {
        std.debug.print("Unknown migration command: {s} (expected 'up' or 'down'; set via --cmd or $ZENT_MIGRATE_CMD)\n", .{command});
        return error.InvalidCommand;
    }
}

fn connectFromDsn(allocator: std.mem.Allocator, dsn: []const u8) !AnyDriver {
    if (std.mem.startsWith(u8, dsn, "sqlite:")) {
        const path = dsn[7..];
        return .{ .sqlite = try SQLiteDriver.open(allocator, path) };
    }

    if (std.mem.startsWith(u8, dsn, "postgres://") or std.mem.startsWith(u8, dsn, "postgresql://")) {
        if (comptime build_options.have_pg) {
            return .{ .postgres = try PostgresDriver.connect(allocator, dsn) };
        }
        return error.UnsupportedDriver;
    }

    if (std.mem.startsWith(u8, dsn, "mysql://")) {
        if (comptime build_options.have_mysql) {
            // `mysql_real_connect` copies these strings while connecting (the
            // driver keeps no pointer to them), so the parse scratch and the
            // sentinels are needed only until `connect` returns: an arena ends
            // both lifetimes here instead of handing four parsed strings and
            // four sentinels to the caller's allocator, which nothing owns and
            // nothing frees. Same shape as examples/check_sql/cli.zig.
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const arena = scratch.allocator();

            const parsed = try parseMysqlDsn(arena, dsn[8..]);
            return .{ .mysql = try MySQLDriver.connect(
                allocator,
                try arena.dupeSentinel(u8, parsed.host, 0),
                parsed.port,
                try arena.dupeSentinel(u8, parsed.user, 0),
                try arena.dupeSentinel(u8, parsed.pass, 0),
                try arena.dupeSentinel(u8, parsed.db, 0),
            ) };
        }
        return error.UnsupportedDriver;
    }

    // libpq takes its own keyword/value conninfo (`host=… dbname=… user=…`),
    // not only a URI — and that is the shape `PG_DSN` has in CI. Stopping at
    // the URI made this example unusable with the DSN a project already has in
    // its environment. Same detection as `examples/check_sql/cli.zig`.
    if (comptime build_options.have_pg) {
        if (isPgKeywordConninfo(dsn)) {
            return .{ .postgres = try PostgresDriver.connect(allocator, dsn) };
        }
    }

    return error.UnsupportedDriver;
}

/// `host=… dbname=…`: a keyword/value conninfo rather than a URI or a path.
fn isPgKeywordConninfo(dsn: []const u8) bool {
    const equals = std.mem.indexOfScalar(u8, dsn, '=') orelse return false;
    const colon = std.mem.indexOfScalar(u8, dsn, ':');
    return colon == null or colon.? > equals;
}

const MysqlDsn = struct {
    user: []const u8,
    pass: []const u8,
    host: []const u8,
    port: u32,
    db: []const u8,
};

/// Split `user[:pass]@host[:port]/db[?query]`. The four returned strings are
/// allocations the **caller owns**; the call site above passes an arena-scoped
/// allocator, so they are released when the connect call returns.
fn parseMysqlDsn(allocator: std.mem.Allocator, s: []const u8) !MysqlDsn {
    // Use the LAST '@' before the path so passwords containing '@' do not split early.
    const authority_end = std.mem.indexOfAny(u8, s, "/?") orelse s.len;
    const at = std.mem.lastIndexOfScalar(u8, s[0..authority_end], '@') orelse return error.InvalidDsn;
    const creds = s[0..at];
    const host_port_db = s[at + 1 ..];

    const colon = std.mem.indexOfScalar(u8, creds, ':');
    const user = if (colon) |c| creds[0..c] else creds;
    const pass = if (colon) |c| creds[c + 1 ..] else "";

    const slash = std.mem.indexOfScalar(u8, host_port_db, '/') orelse return error.InvalidDsn;
    const host_port = host_port_db[0..slash];
    const raw_db = host_port_db[slash + 1 ..];
    const db = if (std.mem.indexOfScalar(u8, raw_db, '?')) |q| raw_db[0..q] else raw_db;

    var host: []const u8 = host_port;
    var port: u32 = 3306;
    if (host_port.len > 0 and host_port[0] == '[') {
        const close = std.mem.indexOfScalar(u8, host_port, ']') orelse return error.InvalidDsn;
        host = host_port[1..close];
        if (close + 1 < host_port.len) {
            if (host_port[close + 1] != ':') return error.InvalidDsn;
            port = try std.fmt.parseInt(u32, host_port[close + 2 ..], 10);
        }
    } else if (std.mem.lastIndexOfScalar(u8, host_port, ':')) |c| {
        host = host_port[0..c];
        port = try std.fmt.parseInt(u32, host_port[c + 1 ..], 10);
    }

    return MysqlDsn{
        .user = try allocator.dupe(u8, user),
        .pass = try allocator.dupe(u8, pass),
        .host = try allocator.dupe(u8, host),
        .port = port,
        .db = try allocator.dupe(u8, db),
    };
}
