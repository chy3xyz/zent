//! `gen_schema` — CLI front end for `zent.migrate.reverse`.
//!
//! Converts SQL DDL files (`CREATE TABLE`, `CREATE [UNIQUE] INDEX`,
//! `ALTER TABLE ... ADD FOREIGN KEY`) or a live database (`--dsn sqlite:...` /
//! `postgres://...` / `mysql://...`) into ready-to-compile Zig `zent`
//! `Schema(...)` declarations.

const std = @import("std");
const zent = @import("zent");
const build_options = @import("build_options");

const reverse = zent.migrate.reverse;
const sql_driver = zent.sql_driver;
const SQLiteDriver = zent.sql_sqlite.SQLiteDriver;
const PostgresDriver = if (build_options.have_pg) zent.sql_postgres.PostgresDriver else void;
const MySQLDriver = if (build_options.have_mysql) zent.sql_mysql.MySQLDriver else void;

pub const exit_ok: u8 = 0;
pub const exit_error: u8 = 1;
pub const exit_usage: u8 = 2;

const max_file_bytes: usize = 64 * 1024 * 1024;

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: anytype,
    err: anytype,
    argv: []const []const u8,
) !u8 {
    var files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer files.deinit(gpa);
    var inline_sql: std.ArrayListUnmanaged([]const u8) = .empty;
    defer inline_sql.deinit(gpa);

    var dsn: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var opts = reverse.Options{};

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try out.writeAll(usage);
            return exit_ok;
        } else if (std.mem.eql(u8, arg, "--dsn")) {
            i += 1;
            if (i >= argv.len) {
                try err.writeAll("gen_schema: --dsn requires a value\n");
                return exit_usage;
            }
            dsn = argv[i];
        } else if (std.mem.eql(u8, arg, "--sql")) {
            i += 1;
            if (i >= argv.len) {
                try err.writeAll("gen_schema: --sql requires a value\n");
                return exit_usage;
            }
            try inline_sql.append(gpa, argv[i]);
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--out")) {
            i += 1;
            if (i >= argv.len) {
                try err.writeAll("gen_schema: -o/--out requires a path\n");
                return exit_usage;
            }
            out_path = argv[i];
        } else if (std.mem.eql(u8, arg, "--always-table-name")) {
            opts.always_emit_table_name = true;
        } else if (std.mem.eql(u8, arg, "--include-internal")) {
            opts.skip_internal_tables = false;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try err.print("gen_schema: unknown option '{s}'\n", .{arg});
            return exit_usage;
        } else {
            try files.append(gpa, arg);
        }
    }

    if (dsn == null and files.items.len == 0 and inline_sql.items.len == 0) {
        try err.writeAll("gen_schema: no input: pass one or more .sql files, --sql \"CREATE TABLE ...\", or --dsn <uri>\n");
        try err.writeAll("gen_schema: run 'gen_schema --help' for usage\n");
        return exit_usage;
    }
    if (dsn != null and (files.items.len > 0 or inline_sql.items.len > 0)) {
        try err.writeAll("gen_schema: cannot combine --dsn with SQL files or --sql\n");
        return exit_usage;
    }

    const zig_src = if (dsn) |uri| blk: {
        var conn = connectFromDsn(gpa, uri) catch |e| {
            try err.print("gen_schema: cannot connect: {s}\n", .{@errorName(e)});
            return exit_error;
        };
        defer conn.close();
        break :blk reverse.generateFromDriver(gpa, conn.asDriver(), opts) catch |e| {
            try err.print("gen_schema: introspection failed: {s}\n", .{@errorName(e)});
            return exit_error;
        };
    } else blk: {
        var combined: std.ArrayListUnmanaged(u8) = .empty;
        defer combined.deinit(gpa);

        for (files.items) |path| {
            const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes)) catch |e| {
                try err.print("gen_schema: cannot read '{s}': {s}\n", .{ path, @errorName(e) });
                return exit_error;
            };
            defer gpa.free(text);
            try combined.appendSlice(gpa, text);
            try combined.appendSlice(gpa, "\n;\n");
        }
        for (inline_sql.items) |snippet| {
            try combined.appendSlice(gpa, snippet);
            try combined.appendSlice(gpa, "\n;\n");
        }

        break :blk reverse.generateFromSql(gpa, combined.items, opts) catch |e| {
            try err.print("gen_schema: generation failed: {s}\n", .{@errorName(e)});
            return exit_error;
        };
    };
    defer gpa.free(zig_src);

    if (out_path) |path| {
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = zig_src }) catch |e| {
            try err.print("gen_schema: cannot write '{s}': {s}\n", .{ path, @errorName(e) });
            return exit_error;
        };
        try err.print("gen_schema: wrote {d} bytes to {s}\n", .{ zig_src.len, path });
    } else {
        try out.writeAll(zig_src);
    }
    return exit_ok;
}

const AnyDriver = union(enum) {
    sqlite: SQLiteDriver,
    postgres: PostgresDriver,
    mysql: MySQLDriver,

    fn asDriver(self: *AnyDriver) sql_driver.Driver {
        return switch (self.*) {
            .sqlite => |*d| d.asDriver(),
            .postgres => |*d| if (comptime build_options.have_pg) d.asDriver() else unreachable,
            .mysql => |*d| if (comptime build_options.have_mysql) d.asDriver() else unreachable,
        };
    }

    fn close(self: *AnyDriver) void {
        switch (self.*) {
            .sqlite => |*d| d.close(),
            .postgres => |*d| if (comptime build_options.have_pg) d.close(),
            .mysql => |*d| if (comptime build_options.have_mysql) d.close(),
        }
    }
};

fn connectFromDsn(allocator: std.mem.Allocator, dsn: []const u8) !AnyDriver {
    if (std.mem.startsWith(u8, dsn, "sqlite:")) {
        return .{ .sqlite = try SQLiteDriver.open(allocator, dsn[7..]) };
    }
    if (std.mem.startsWith(u8, dsn, "postgres://") or std.mem.startsWith(u8, dsn, "postgresql://") or
        std.mem.indexOf(u8, dsn, "host=") != null)
    {
        if (comptime build_options.have_pg) {
            return .{ .postgres = try PostgresDriver.connect(allocator, dsn) };
        }
        return error.UnsupportedDriver;
    }
    if (std.mem.startsWith(u8, dsn, "mysql://")) {
        if (comptime build_options.have_mysql) {
            return .{ .mysql = try connectMysqlUri(allocator, dsn[8..]) };
        }
        return error.UnsupportedDriver;
    }
    return error.UnsupportedDriver;
}

fn connectMysqlUri(allocator: std.mem.Allocator, rest: []const u8) !MySQLDriver {
    // Minimal `[user[:pass]@]host[:port]/dbname` parser.
    var auth: []const u8 = "";
    var host_db: []const u8 = rest;
    if (std.mem.lastIndexOfScalar(u8, rest, '@')) |at_pos| {
        auth = rest[0..at_pos];
        host_db = rest[at_pos + 1 ..];
    }
    const slash = std.mem.indexOfScalar(u8, host_db, '/') orelse return error.InvalidDsn;
    const host_port = host_db[0..slash];
    const db_part = host_db[slash + 1 ..];
    const db_name = if (std.mem.indexOfScalar(u8, db_part, '?')) |q| db_part[0..q] else db_part;

    var user: []const u8 = auth;
    var pass: []const u8 = "";
    if (std.mem.indexOfScalar(u8, auth, ':')) |colon| {
        user = auth[0..colon];
        pass = auth[colon + 1 ..];
    }

    var host: []const u8 = host_port;
    var port: u16 = 3306;
    if (std.mem.lastIndexOfScalar(u8, host_port, ':')) |colon| {
        host = host_port[0..colon];
        port = std.fmt.parseInt(u16, host_port[colon + 1 ..], 10) catch return error.InvalidDsn;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    return MySQLDriver.connect(
        allocator,
        try a.dupeSentinel(u8, host, 0),
        port,
        try a.dupeSentinel(u8, user, 0),
        try a.dupeSentinel(u8, pass, 0),
        try a.dupeSentinel(u8, db_name, 0),
    );
}

const usage =
    \\gen_schema — SQL DDL / live database -> Zig zent Schema(...) reverse generator
    \\
    \\Usage:
    \\  gen_schema [options] <file.sql> [...]
    \\  gen_schema --sql "CREATE TABLE ..." [-o schemas.zig]
    \\  gen_schema --dsn sqlite:app.db [-o schemas.zig]
    \\  gen_schema --dsn "postgres://user:pass@localhost:5432/mydb" [-o schemas.zig]
    \\
    \\Options:
    \\  --dsn <uri>           Introspect a live database instead of SQL files
    \\  --sql <ddl>           Inline SQL DDL text (repeatable)
    \\  -o, --out <path>      Write generated Zig source to a file (default: stdout)
    \\  --always-table-name   Emit `.table_name = "..."` on every Schema
    \\  --include-internal    Include internal migration tables (e.g. zent_migrations)
    \\  -h, --help            Show this help message
    \\
;
