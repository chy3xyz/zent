//! Integration tests for the PostgreSQL driver against a local server.
//!
//! Expects a database `zent_test` on localhost:5432 accessible by the
//! current OS user without a password (common Homebrew default).
//! Set PG_DSN to override, e.g.:
//!   PG_DSN="host=localhost dbname=zent_test user=postgres password=secret"

const std = @import("std");
const zent = @import("zent");
const pg_c = @import("pg_c");
const PostgresDriver = zent.sql_postgres.PostgresDriver;
const sql_statement = zent.sql_statement;
const buildGraph = zent.codegen.graph.buildGraph;
const Client = zent.codegen.client;
const field = zent.core.field;
const edge = zent.core.edge;
const index = zent.core.index;
const migrate = zent.sql_schema;
const schema = zent.core.schema.Schema;
const privacy = zent.privacy;
const Hook = zent.runtime.hook.Hook;
const HookError = zent.runtime.hook.HookError;
const ConnPool = zent.sql_pool.ConnPool;
const PreparedCache = zent.sql_cache.PreparedCache;
const sql = zent.sql;
const testing = std.testing;

fn connect(allocator: std.mem.Allocator) !PostgresDriver {
    // SKIP_PG skips every PG integration test (checked once at the shared
    // entry point, mirroring SKIP_MYSQL in mysql.zig).
    if (std.process.Environ.getPosix(std.testing.environ, "SKIP_PG") != null) return error.SkipZigTest;
    const dsn = std.process.Environ.getPosix(std.testing.environ, "PG_DSN") orelse {
        const user = std.process.Environ.getPosix(std.testing.environ, "USER") orelse "n0x";
        const conninfo = try allocator.print("host=localhost dbname=zent_test user={s}", .{user});
        defer allocator.free(conninfo);
        return PostgresDriver.connect(allocator, conninfo);
    };
    return PostgresDriver.connect(allocator, dsn);
}

fn skipIfNoServer(e: anyerror) anyerror!void {
    switch (e) {
        error.PostgresConnectFailed => {
            std.log.warn("Postgres integration test skipped: {s}", .{@errorName(e)});
            return error.SkipZigTest;
        },
        else => return e,
    }
}

test "Postgres: a lost connection is marked dead instead of returned to the pool" {
    // The scenario from the report: a server restart (or `pg_terminate_backend`)
    // leaves a socket that fails on every use. The pool discards a *released*
    // connection whose type has `dead` set — that field existed on the MySQL
    // driver only, so on PostgreSQL the corpse went straight back into
    // `available` and kept failing for whoever borrowed it next.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    try testing.expect(!drv.dead);

    // Killing our own backend makes this statement itself fail — that is exactly
    // the connection loss being reproduced. The SQLSTATE for it is 57P01
    // (`admin_shutdown`), which classifies as a generic failure, so the flag is
    // set from `PQstatus` rather than from the error code alone.
    _ = drv.exec("SELECT pg_terminate_backend(pg_backend_pid())", &.{}) catch {};
    try testing.expect(drv.dead);

    // And the next caller fails fast instead of talking to a dead socket.
    try testing.expectError(error.ConnectionFailed, drv.exec("SELECT 1", &.{}));
    try testing.expectError(error.ConnectionFailed, drv.query("SELECT 1", &.{}));
    try testing.expectError(error.ConnectionFailed, drv.beginTx());
}

test "Postgres: ping on a lost connection marks dead" {
    // Health probes were the remaining hole (#3): `ping` returned
    // `PostgresPingFailed` without calling `noteError`/`ensureAlive`, so a
    // readiness path that only pings never set `dead` and the pool kept
    // recycling the same corpse.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = drv.exec("SELECT pg_terminate_backend(pg_backend_pid())", &.{}) catch {};
    try testing.expect(drv.dead);

    // Simulate a borrow that somehow still holds the handle (or a readiness
    // probe that runs before the next exec): clear the flag and ask ping —
    // it must re-mark dead and refuse, not return a soft PingFailed while
    // leaving `dead == false`.
    drv.dead = false;
    try testing.expectError(error.ConnectionFailed, drv.ping());
    try testing.expect(drv.dead);
}

test "Postgres: dropped socket without SQLSTATE returns ConnectionFailed" {
    // Follow-up to #12: shutting down the underlying TCP socket makes libpq
    // synthesize a PGRES_FATAL_ERROR PGresult with no PG_DIAG_SQLSTATE while
    // PQstatus(conn) flips to CONNECTION_BAD. Both exec and query must report
    // ConnectionFailed (not DriverFailed) and mark the connection dead.
    const allocator = testing.allocator;

    {
        var drv = connect(allocator) catch |err| return skipIfNoServer(err);
        defer drv.close();

        const fd = pg_c.PQsocket(drv.conn);
        try testing.expect(fd >= 0);
        _ = std.c.shutdown(fd, std.posix.SHUT.RDWR);

        try testing.expectError(error.ConnectionFailed, drv.exec("SELECT 1", &.{}));
        try testing.expect(drv.dead);
    }

    {
        var drv = connect(allocator) catch |err| return skipIfNoServer(err);
        defer drv.close();

        const fd = pg_c.PQsocket(drv.conn);
        try testing.expect(fd >= 0);
        _ = std.c.shutdown(fd, std.posix.SHUT.RDWR);

        try testing.expectError(error.ConnectionFailed, drv.query("SELECT 1", &.{}));
        try testing.expect(drv.dead);
    }
}

test "Postgres: ping and basic CRUD" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    try drv.ping();

    _ = try drv.exec("DROP TABLE IF EXISTS zent_pg_test", &.{});
    _ = try drv.exec(
        \\CREATE TABLE zent_pg_test (
        \\  id SERIAL PRIMARY KEY,
        \\  name TEXT NOT NULL,
        \\  score INT
        \\)
    , &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_pg_test", &.{}) catch {};

    const res = try drv.exec(
        "INSERT INTO zent_pg_test (name, score) VALUES ($1, $2) RETURNING id",
        &.{ .{ .string = "alice" }, .{ .int = 42 } },
    );
    try testing.expectEqual(@as(usize, 1), res.rows_affected);
    try testing.expect(res.last_insert_id != null);

    var rows = try drv.query("SELECT id, name, score FROM zent_pg_test WHERE score = $1", &.{.{ .int = 42 }});
    defer rows.deinit();

    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqualStrings("alice", row.getText(1).?);
    try testing.expectEqual(@as(i64, 42), row.getInt(2).?);
}

test "Postgres: transaction commit/rollback" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS zent_pg_tx", &.{});
    _ = try drv.exec("CREATE TABLE zent_pg_tx (id SERIAL PRIMARY KEY, val INT)", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_pg_tx", &.{}) catch {};

    {
        var tx = try drv.beginTx();
        defer tx.deinit();
        _ = try tx.exec("INSERT INTO zent_pg_tx (val) VALUES ($1)", &.{.{ .int = 1 }});
        try tx.commit();
    }

    {
        var tx = try drv.beginTx();
        defer tx.deinit();
        _ = try tx.exec("INSERT INTO zent_pg_tx (val) VALUES ($1)", &.{.{ .int = 2 }});
        try tx.rollback();
    }

    var rows = try drv.query("SELECT COUNT(*) FROM zent_pg_tx", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 1), row.getInt(0).?);
}

test "Postgres: SaveOrUpdate with long column name" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // 70 bytes, longer than PostgreSQL's effective identifier limit; the
    // point is that formatting the upsert piece no longer overflows a
    // 128-byte stack buffer before PostgreSQL truncates the identifier.
    const long_name = "a_very_long_column_name_that_used_to_overflow_the_upsert_piece_buffer_";

    const PgLongCol = schema("PgLongCol", .{
        .fields = &.{
            field.Int(long_name),
        },
    });

    const graph = comptime buildGraph(&.{PgLongCol});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_long_col", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b1 = try client.pg_long_col.Create();
    defer b1.deinit();
    _ = try b1.setFieldValue("id", @as(i64, 99));
    _ = try b1.setFieldValue(long_name, @as(i64, 100));
    _ = try b1.SaveOrUpdate();

    var b2 = try client.pg_long_col.Create();
    defer b2.deinit();
    _ = try b2.setFieldValue("id", @as(i64, 99));
    _ = try b2.setFieldValue(long_name, @as(i64, 200));
    _ = try b2.SaveOrUpdate();

    var rows = try drv.query("SELECT " ++ long_name ++ " FROM pg_long_col WHERE id = $1", &.{.{ .int = 99 }});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 200), row.getInt(0).?);
}

test "Postgres: SaveOrUpdate updates existing row" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const PgUpsertUser = schema("PgUpsertUser", .{
        .fields = &.{
            field.Int("score"),
        },
    });

    const graph = comptime buildGraph(&.{PgUpsertUser});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_upsert_user", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b1 = try client.pg_upsert_user.Create();
    defer b1.deinit();
    _ = try b1.setFieldValue("id", @as(i64, 99));
    _ = try b1.setFieldValue("score", @as(i64, 100));
    _ = try b1.SaveOrUpdate();

    var b2 = try client.pg_upsert_user.Create();
    defer b2.deinit();
    _ = try b2.setFieldValue("id", @as(i64, 99));
    _ = try b2.setFieldValue("score", @as(i64, 200));
    _ = try b2.SaveOrUpdate();

    var rows = try drv.query("SELECT score FROM pg_upsert_user WHERE id = $1", &.{.{ .int = 99 }});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 200), row.getInt(0).?);
}

test "Postgres: migrateSchema is idempotent with existing table" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS pg_migration", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_migration", &.{}) catch {};
    _ = try drv.exec("CREATE TABLE pg_migration (id INTEGER PRIMARY KEY, score INTEGER NOT NULL)", &.{});

    const PgMigration = schema("PgMigration", .{
        .fields = &.{
            field.Int("score"),
            field.String("label"),
        },
        .indexes = &.{
            index.Named("idx_pg_migration_score", &.{"score"}),
        },
    });
    const graph = comptime buildGraph(&.{PgMigration});

    try migrate.migrateSchema(allocator, drv.asDriver(), graph.types);
    try migrate.migrateSchema(allocator, drv.asDriver(), graph.types);

    var column_rows = try drv.query(
        "SELECT COUNT(*) FROM information_schema.columns WHERE table_name = $1 AND table_schema = current_schema() AND column_name = $2",
        &.{ .{ .string = "pg_migration" }, .{ .string = "label" } },
    );
    defer column_rows.deinit();
    const column_row = column_rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 1), column_row.getInt(0).?);

    var index_rows = try drv.query(
        "SELECT COUNT(*) FROM pg_indexes WHERE tablename = $1 AND schemaname = current_schema() AND indexname = $2",
        &.{ .{ .string = "pg_migration" }, .{ .string = "idx_pg_migration_score" } },
    );
    defer index_rows.deinit();
    const index_row = index_rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 1), index_row.getInt(0).?);
}

test "Postgres: PG-specific types (TIMESTAMPTZ, JSONB, UUID, BYTEA)" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS pg_type_test", &.{});
    _ = try drv.exec(
        \\CREATE TABLE pg_type_test (
        \\  id SERIAL PRIMARY KEY,
        \\  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
        \\  data JSONB,
        \\  uid UUID DEFAULT gen_random_uuid(),
        \\  payload BYTEA
        \\)
    , &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_type_test", &.{}) catch {};

    const now_str = "2025-01-15T10:30:00+00:00";
    const json_str = "{\"key\":\"value\",\"num\":42}";
    const uuid_str = "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11";
    const bytes_data = "hello world";

    const res = try drv.exec(
        \\INSERT INTO pg_type_test (created_at, data, uid, payload)
        \\VALUES ($1::TIMESTAMPTZ, $2::JSONB, $3::UUID, $4::BYTEA) RETURNING id
    , &.{
        .{ .string = now_str },
        .{ .string = json_str },
        .{ .string = uuid_str },
        .{ .bytes = bytes_data },
    });
    try testing.expectEqual(@as(usize, 1), res.rows_affected);
    try testing.expect(res.last_insert_id != null);

    // Round-trip: read back with text casts.
    var rows = try drv.query(
        \\SELECT id, created_at, data::TEXT, uid::TEXT, encode(payload, 'escape')
        \\FROM pg_type_test WHERE id = $1
    , &.{.{ .int = res.last_insert_id.? }});
    defer rows.deinit();

    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 1), row.getInt(0).?);
    try testing.expect(row.getText(1) != null); // created_at
    try testing.expect(row.getText(2) != null); // JSONB data
    try testing.expectEqualStrings(uuid_str, row.getText(3).?);
    try testing.expectEqualStrings("hello world", row.getText(4).?);

    // Verify Row.columnType across bool, int, float, text/jsonb/uuid, bytea, null, and out-of-range.
    {
        var ct_rows = try drv.query(
            \\SELECT true, id, 2.5::DOUBLE PRECISION, data, uid, payload, NULL::INT
            \\FROM pg_type_test WHERE id = $1
        , &.{.{ .int = res.last_insert_id.? }});
        defer ct_rows.deinit();
        const ct_row = ct_rows.next() orelse return error.NoRow;
        try testing.expectEqual(zent.sql_driver.ColumnType.bool, ct_row.columnType(0));
        try testing.expectEqual(zent.sql_driver.ColumnType.int, ct_row.columnType(1));
        try testing.expectEqual(zent.sql_driver.ColumnType.float, ct_row.columnType(2));
        try testing.expectEqual(zent.sql_driver.ColumnType.text, ct_row.columnType(3));
        try testing.expectEqual(zent.sql_driver.ColumnType.text, ct_row.columnType(4));
        try testing.expectEqual(zent.sql_driver.ColumnType.blob, ct_row.columnType(5));
        try testing.expectEqual(zent.sql_driver.ColumnType.null, ct_row.columnType(6));
        try testing.expectEqual(zent.sql_driver.ColumnType.unknown, ct_row.columnType(7));
    }

    // Verify PG type names in information_schema.
    var type_rows = try drv.query(
        \\SELECT column_name, data_type FROM information_schema.columns
        \\WHERE table_name = $1 AND table_schema = current_schema()
        \\ORDER BY ordinal_position
    , &.{.{ .string = "pg_type_test" }});
    defer type_rows.deinit();

    // id → integer
    {
        const r = type_rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("id", r.getText(0).?);
        try testing.expectEqualStrings("integer", r.getText(1).?);
    }
    // created_at → timestamp with time zone
    {
        const r = type_rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("created_at", r.getText(0).?);
        try testing.expectEqualStrings("timestamp with time zone", r.getText(1).?);
    }
    // data → jsonb
    {
        const r = type_rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("data", r.getText(0).?);
        try testing.expectEqualStrings("jsonb", r.getText(1).?);
    }
    // uid → uuid
    {
        const r = type_rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("uid", r.getText(0).?);
        try testing.expectEqualStrings("uuid", r.getText(1).?);
    }
    // payload → bytea
    {
        const r = type_rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("payload", r.getText(0).?);
        try testing.expectEqualStrings("bytea", r.getText(1).?);
    }
}

test "Postgres: a BYTEA column reads back the bytes it was written with" {
    // The bug this pins: `.bytes` binds in the *binary* format — the server
    // receives the raw bytes — while every read asked for **text** results, and
    // a `bytea`'s text form is an *encoding* of the value (`\xdeadbeef` for four
    // bytes). `getBlob` handed that text back verbatim, so four bytes in came
    // out as ten characters. The payloads below hold what a text round trip
    // loses first: a NUL, non-UTF-8 bytes, and a backslash (which escape form
    // writes as `\\`, the byte the hex form hides as plain hex).
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS pg_bytea_test", &.{});
    _ = try drv.exec("CREATE TABLE pg_bytea_test (id SERIAL PRIMARY KEY, payload BYTEA)", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_bytea_test", &.{}) catch {};

    const payloads = [_][]const u8{
        &.{ 0x00, 0xDE, 0xAD, 0xBE, 0xEF, 0xFF },
        &.{ 0x5C, 0x00, 0xFF, 0x61 },
        &.{},
    };
    var ids: [payloads.len]i64 = undefined;
    for (payloads, 0..) |payload, i| {
        const res = try drv.exec(
            "INSERT INTO pg_bytea_test (payload) VALUES ($1) RETURNING id",
            &.{.{ .bytes = payload }},
        );
        try testing.expectEqual(@as(usize, 1), res.rows_affected);
        ids[i] = res.last_insert_id orelse return error.MissingLastInsertId;
    }

    {
        // The wire form really is the encoded text — this is the string the bug
        // returned as if it were the value. `payload::text` runs the output
        // function and arrives as a `text` column, so it is passed through
        // rather than decoded.
        var raw = try drv.query(
            "SELECT payload::text FROM pg_bytea_test WHERE id = $1",
            &.{.{ .int = ids[0] }},
        );
        defer raw.deinit();
        const r = raw.next() orelse return error.NoRow;
        try testing.expectEqualStrings("\\x00deadbeefff", r.getText(0).?);
    }

    const readBack = struct {
        fn f(d: *PostgresDriver, id: i64, payload: []const u8) !void {
            var rows = try d.query(
                // A NULL `bytea` and the empty one alongside the value: null
                // must stay null, and empty must be empty rather than the two
                // characters `\x`.
                "SELECT payload, NULL::bytea, ''::bytea FROM pg_bytea_test WHERE id = $1",
                &.{.{ .int = id }},
            );
            defer rows.deinit();
            const row = rows.next() orelse return error.NoRow;
            try testing.expectEqualSlices(u8, payload, row.getBlob(0).?);
            // `getText` decodes too: a `bytea`'s text form is never its value,
            // and which getter a consumer reached for must not change that.
            try testing.expectEqualSlices(u8, payload, row.getText(0).?);
            try testing.expect(row.getBlob(1) == null);
            try testing.expect(row.isNull(1));
            try testing.expectEqual(@as(usize, 0), row.getBlob(2).?.len);
        }
    }.f;

    // Both `bytea_output` forms on the plain `PQexecParams` path ...
    for ([_]bool{ false, true }) |escape| {
        _ = try drv.exec(if (escape) "SET bytea_output = 'escape'" else "SET bytea_output = 'hex'", &.{});
        for (payloads, ids) |payload, id| try readBack(&drv, id, payload);
    }
    // ... and again through cached prepared statements, which take
    // `PQexecPrepared` instead. Each of the three result-format arguments in
    // the driver is a text result, and the decode is what makes that OK.
    drv.cache = PreparedCache(16, *PostgresDriver.PgStmt){};
    for ([_]bool{ false, true }) |escape| {
        _ = try drv.exec(if (escape) "SET bytea_output = 'escape'" else "SET bytea_output = 'hex'", &.{});
        for (payloads, ids) |payload, id| try readBack(&drv, id, payload);
    }
    _ = try drv.exec("SET bytea_output = 'hex'", &.{});

    {
        // One `Rows`, several values on the *same* column, smallest first: the
        // second value needs a bigger buffer than the first, which is where the
        // scratch allocation, the reuse of it and the retirement of the old one
        // are exercised — and where a leak or a double free shows up, since
        // every allocation here is counted by the test allocator.
        var ordered = try drv.query("SELECT payload FROM pg_bytea_test ORDER BY length(payload)", &.{});
        defer ordered.deinit();
        var seen: usize = 0;
        while (ordered.next()) |row| {
            try testing.expectEqual(payloads[2 - seen].len, row.getBlob(0).?.len);
            try testing.expectEqualSlices(u8, payloads[2 - seen], row.getBlob(0).?);
            seen += 1;
        }
        if (ordered.nextError()) |err| return err;
        try testing.expectEqual(payloads.len, seen);

        // Two bytea columns of one row, read one after the other: the value read
        // first must survive the second read, which is only true while each
        // column decodes into its own buffer.
        var pair = try drv.query(
            "SELECT payload, ''::bytea FROM pg_bytea_test WHERE id = $1",
            &.{.{ .int = ids[1] }},
        );
        defer pair.deinit();
        const r = pair.next() orelse return error.NoRow;
        const first = r.getBlob(0).?;
        try testing.expectEqual(@as(usize, 0), r.getBlob(1).?.len);
        try testing.expectEqualSlices(u8, payloads[1], first);
    }
}

test "Postgres: field.Bytes round-trips through the client, and the schema reads clean" {
    // The entity-level half of the BYTEA fix: a `field.Bytes` column is a
    // `[]const u8` field like `field.String`, so the scanner reads both with
    // `getText` (`src/sql/scan.zig` says why it cannot tell them apart) — which
    // is exactly why the driver has to decode `bytea` in both getters. Nothing
    // in the tree covered `field.Bytes` before this.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const BlobBase = schema("PgBlob", .{
        .fields = &.{ field.String("name"), field.Bytes("payload") },
    });
    const Blob = struct {
        pub const schema_name = BlobBase.schema_name;
        pub const fields = BlobBase.fields;
        pub const edges = BlobBase.edges;
        pub const indexes = BlobBase.indexes;
        pub const policy = BlobBase.policy;
        pub const is_view = BlobBase.is_view;
        pub const view_sql = BlobBase.view_sql;
        pub const soft_delete = BlobBase.soft_delete;
    };
    const graph = comptime buildGraph(&.{Blob});
    const infos = graph.types;
    try Client.createAllTables(testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_blob", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Every payload below goes out through `Create`, i.e. through
    // `setFieldValue`, which now produces `Value.bytes` for a `field.Bytes`
    // column. That is the write half of this test: the same bytes used to
    // travel as a *text* parameter (`Value.string`, the tag a `String` field
    // gets), and PostgreSQL parses a text-format parameter for `bytea` with its
    // text input function — validated against `client_encoding`, parsed as a C
    // string, backslashes read as escape sequences. So a NUL truncated the
    // value, non-UTF-8 bytes were refused outright
    // (`invalid byte sequence for encoding "UTF8"`), and `\nnn` was silently
    // decoded into a different byte. Each payload below is one of those cases,
    // and each is read back through the *entity* — which is the read half: the
    // stored bytes used to come back as the `\x…` text form of the value.
    const payloads = [_]struct { name: []const u8, payload: []const u8 }{
        // A NUL in the middle, plus non-UTF-8 bytes: the byte string `byteain`
        // cannot carry in text format at all.
        .{ .name = "nul-and-binary", .payload = &.{ 0x00, 0xDE, 0xAD, 0xBE, 0xEF, 0xFF, 0x5C, 0x61 } },
        // A lone backslash and a backslash-escape lookalike: escape format
        // doubles the first, text format decodes the second as `\n`.
        .{ .name = "backslashes", .payload = &.{ 0x5C, 0x5C, 0x6E, 0x5C, 0x78, 0x34, 0x31 } },
        // Valid UTF-8 through the binary path: the shape that worked before
        // must keep working, byte for byte.
        .{ .name = "utf8", .payload = "bytes \u{e9} \u{2713}" },
        // The empty payload, which text format turned into `\x`.
        .{ .name = "empty", .payload = &[_]u8{} },
        // PostgreSQL's own text-format prefix, so a `\x` that is really part of
        // the value cannot be mistaken for an encoding.
        .{ .name = "literal-x-prefix", .payload = &.{ 0x5C, 0x78, 0x30, 0x30 } },
    };

    for (payloads) |case| {
        var b = try client.pg_blob.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", case.name);
        _ = try b.setFieldValue("payload", case.payload);
        var saved = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &saved, allocator);
        try testing.expectEqualSlices(u8, case.payload, saved.payload);
    }

    var q = client.pg_blob.Query();
    defer q.deinit();
    const rows = try q.All();
    defer {
        for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
        rows.deinit();
    }
    try testing.expectEqual(payloads.len, rows.items.len);
    for (payloads) |case| {
        var found = false;
        for (rows.items) |e| {
            if (!std.mem.eql(u8, e.name, case.name)) continue;
            found = true;
            try testing.expectEqualSlices(u8, case.payload, e.payload);
            // The length is asserted separately: `expectEqualSlices` would call
            // two empty slices equal, and the NUL truncation this test is about
            // showed up first as a *short* value.
            try testing.expectEqual(case.payload.len, e.payload.len);
        }
        try testing.expect(found);
    }

    // `BYTEA` is the right DDL for the field, so the migrated database agrees
    // with the schema: no drift at all, and no read-breaking one in particular.
    const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
    defer migrate.freeSchemaDrift(allocator, drifts);
    try testing.expectEqual(@as(usize, 0), drifts.len);
    try migrate.assertSchema(allocator, drv.asDriver(), infos, .any);
}

test "Postgres: prepared statement cache hit" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // Enable the prepared-statement cache.
    drv.cache = PreparedCache(16, *PostgresDriver.PgStmt){};

    _ = try drv.exec("DROP TABLE IF EXISTS pg_cache_test", &.{});
    _ = try drv.exec("CREATE TABLE pg_cache_test (id SERIAL PRIMARY KEY, val INT)", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_cache_test", &.{}) catch {};

    // Execute the same INSERT twice — second call should hit the cache.
    _ = try drv.exec("INSERT INTO pg_cache_test (val) VALUES ($1)", &.{.{ .int = 1 }});
    _ = try drv.exec("INSERT INTO pg_cache_test (val) VALUES ($1)", &.{.{ .int = 2 }});

    // Verify both rows were inserted.
    var rows = try drv.query("SELECT COUNT(*) FROM pg_cache_test", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 2), row.getInt(0).?);

    // The prepared statement should be visible in the session — where the
    // server publishes `pg_prepared_statements`. A wire-compatible server may
    // not carry that view at all (HeliosDB Nano answers `Table
    // 'pg_prepared_statements' does not exist`), and an absent monitoring view
    // is not a broken cache: the rows above already prove the statements ran,
    // and the re-execution below proves the cached handle is reusable.
    if (drv.query("SELECT COUNT(*) FROM pg_prepared_statements WHERE name LIKE 'p\\_%'", &.{})) |prep_rows_const| {
        var prep_rows = prep_rows_const;
        defer prep_rows.deinit();
        const prep_row = prep_rows.next() orelse return error.NoRow;
        try testing.expect(prep_row.getInt(0).? >= 1);
    } else |err| switch (err) {
        // The view is missing on this server: nothing to assert here.
        error.DriverFailed, error.QueryFailed, error.ExecFailed => {},
        else => return err,
    }

    // Execute the same query again (3rd time) — still correct.
    _ = try drv.exec("INSERT INTO pg_cache_test (val) VALUES ($1)", &.{.{ .int = 3 }});
    var rows3 = try drv.query("SELECT COUNT(*) FROM pg_cache_test", &.{});
    defer rows3.deinit();
    const row3 = rows3.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 3), row3.getInt(0).?);
}

test "Postgres: an evicted cached statement is released server-side" {
    // The cache names a prepared statement after a content hash of its SQL, so
    // evicting an entry and then executing that SQL again means `PQprepare`
    // under a name the server still holds. PostgreSQL keeps a prepared
    // statement until the session ends, and a second `PREPARE` under the same
    // name is SQLSTATE 42P05 (`prepared statement "p_x" already exists`), which
    // the driver collapses to `DriverFailed` — so every parameterised statement
    // stopped working after the session's first DDL, and after 16 distinct
    // statements' worth of LRU pressure.
    //
    // The `SELECT *` half is why "treat 42P05 as success" is not a fix: the
    // statement the server kept is re-planned, and a `SELECT *` whose table
    // gained a column fails with 0A000 (`cached plan must not change result
    // type`). Only actually dropping the server-side statement survives both.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();
    drv.cache = PreparedCache(16, *PostgresDriver.PgStmt){};

    _ = try drv.exec("DROP TABLE IF EXISTS pg_evict_test", &.{});
    _ = try drv.exec("CREATE TABLE pg_evict_test (id SERIAL PRIMARY KEY, val INT)", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_evict_test", &.{}) catch {};

    const insert_sql = "INSERT INTO pg_evict_test (val) VALUES ($1)";
    const select_sql = "SELECT * FROM pg_evict_test WHERE val >= $1";

    // First use of each: prepared under the content-hash name and cached.
    try testing.expectEqual(@as(usize, 1), (try drv.exec(insert_sql, &.{.{ .int = 1 }})).rows_affected);
    try testing.expectEqual(@as(usize, 1), (try drv.exec(select_sql, &.{.{ .int = 1 }})).rows_affected);

    // DDL evicts every cached statement.
    _ = try drv.exec("ALTER TABLE pg_evict_test ADD COLUMN extra TEXT", &.{});

    // Both re-prepare under the names they used before — the second `PQprepare`
    // under a name the server still holds is the 42P05 failure.
    try testing.expectEqual(@as(usize, 1), (try drv.exec(insert_sql, &.{.{ .int = 2 }})).rows_affected);
    try testing.expectEqual(@as(usize, 2), (try drv.exec(select_sql, &.{.{ .int = 1 }})).rows_affected);

    // And the re-prepared `SELECT *` resolves the table's *new* shape: the
    // added column is there, so the result has three columns.
    var rows = try drv.query(select_sql, &.{.{ .int = 1 }});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(usize, 3), row.columnCount());
}

test "Postgres: a statement the cache will not keep is still released" {
    // `PreparedCache` refuses SQL past its `max_sql_len` (2048 bytes) and hands
    // the caller a statement the cache does not own. That one is released after
    // the call all the same — a server-side statement the cache has forgotten
    // is the same 42P05 on the next execution, and the handle is the driver's
    // allocation to free.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();
    drv.cache = PreparedCache(16, *PostgresDriver.PgStmt){};

    _ = try drv.exec("DROP TABLE IF EXISTS pg_long_test", &.{});
    _ = try drv.exec("CREATE TABLE pg_long_test (id SERIAL PRIMARY KEY, val INT)", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_long_test", &.{}) catch {};

    // The statement is padded to sit past the cache's SQL length limit; the
    // trailing spaces are the comment-free way to do that.
    var long_sql_buf: [2200]u8 = undefined;
    @memset(&long_sql_buf, ' ');
    const prefix = "INSERT INTO pg_long_test (val) VALUES ($1)";
    @memcpy(long_sql_buf[0..prefix.len], prefix);
    const long_sql = long_sql_buf[0..];
    try testing.expect(long_sql.len > 2048);

    try testing.expectEqual(@as(usize, 1), (try drv.exec(long_sql, &.{.{ .int = 1 }})).rows_affected);
    try testing.expectEqual(@as(usize, 1), (try drv.exec(long_sql, &.{.{ .int = 2 }})).rows_affected);
}

test "Postgres: an empty command tag is 0 rows, a DML count is the count" {
    // The tag vocabulary `PQcmdTuples` actually produces (read off a live
    // server): `""` for every command with no row count, and the decimal count
    // for the ones that have one — including the `"0"` a DML reports when it
    // matched nothing. Both are 0 affected rows, so the driver must derive one
    // from the tag itself, never from a failed parse.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS pg_tag_test", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_tag_test", &.{}) catch {};

    // "" — DDL and TRUNCATE report no rows affected.
    try testing.expectEqual(@as(usize, 0), (try drv.exec("CREATE TABLE pg_tag_test (id SERIAL PRIMARY KEY, n INT)", &.{})).rows_affected);
    try testing.expectEqual(@as(usize, 0), (try drv.exec("TRUNCATE pg_tag_test", &.{})).rows_affected);

    // The PQexecParams path (no args): "INSERT 0 2", "INSERT 0 0", "UPDATE 0".
    try testing.expectEqual(@as(usize, 2), (try drv.exec("INSERT INTO pg_tag_test (n) VALUES (1), (2)", &.{})).rows_affected);
    try testing.expectEqual(@as(usize, 0), (try drv.exec("INSERT INTO pg_tag_test (n) SELECT 9 WHERE false", &.{})).rows_affected);
    try testing.expectEqual(@as(usize, 0), (try drv.exec("UPDATE pg_tag_test SET n = 3 WHERE id = -1", &.{})).rows_affected);

    // A no-arg SELECT issued through exec answers PGRES_TUPLES_OK with the row
    // count in the tag, so it reads as rows returned rather than as "".
    try testing.expectEqual(@as(usize, 2), (try drv.exec("SELECT n FROM pg_tag_test", &.{})).rows_affected);

    // The cached prepared path (PQexecPrepared, args present) parses the same
    // tags: the second UPDATE reuses the statement the first one prepared.
    drv.cache = PreparedCache(16, *PostgresDriver.PgStmt){};
    try testing.expectEqual(@as(usize, 1), (try drv.exec("INSERT INTO pg_tag_test (n) VALUES ($1)", &.{.{ .int = 4 }})).rows_affected);
    try testing.expectEqual(@as(usize, 1), (try drv.exec("UPDATE pg_tag_test SET n = $1 WHERE n = 4", &.{.{ .int = 5 }})).rows_affected);
    try testing.expectEqual(@as(usize, 0), (try drv.exec("UPDATE pg_tag_test SET n = $1 WHERE n = 4", &.{.{ .int = -1 }})).rows_affected);
}

test "Postgres: connection pool basic operations" {
    const allocator = testing.allocator;

    const BorrowReleaseCounters = struct {
        borrow: usize = 0,
        release: usize = 0,
    };
    var counters = BorrowReleaseCounters{};

    var pool = ConnPool(PostgresDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !PostgresDriver {
                if (std.process.Environ.getPosix(std.testing.environ, "PG_DSN")) |dsn| {
                    return PostgresDriver.connect(a, dsn);
                }
                const user = std.process.Environ.getPosix(std.testing.environ, "USER") orelse "n0x";
                const conninfo = try a.print("host=localhost dbname=zent_test user={s}", .{user});
                defer a.free(conninfo);
                return PostgresDriver.connect(a, conninfo);
            }
        }.f,
        .min_connections = 2,
        .max_connections = 2,
        .health_check_on_borrow = false,
        .metrics = .{
            .onBorrow = struct {
                fn f(ctx: ?*anyopaque, _: u32) void {
                    const c: *BorrowReleaseCounters = @ptrCast(@alignCast(ctx));
                    c.borrow += 1;
                }
            }.f,
            .onRelease = struct {
                fn f(ctx: ?*anyopaque) void {
                    const c: *BorrowReleaseCounters = @ptrCast(@alignCast(ctx));
                    c.release += 1;
                }
            }.f,
            .context = &counters,
        },
    }) catch |err| return skipIfNoServer(err);
    defer pool.deinit();

    // Verify warm-up: min_connections opened.
    try testing.expectEqual(@as(usize, 2), pool.all.items.len);
    try testing.expectEqual(@as(usize, 2), pool.available.items.len);

    const drv = pool.asDriver();
    try drv.ping();

    // Create table and CRUD through pooled driver.
    _ = try drv.exec("DROP TABLE IF EXISTS pg_pool_test", &.{});
    _ = try drv.exec("CREATE TABLE pg_pool_test (id SERIAL PRIMARY KEY, name TEXT)", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_pool_test", &.{}) catch {};

    _ = try drv.exec("INSERT INTO pg_pool_test (name) VALUES ($1)", &.{.{ .string = "pooled" }});
    var rows = try drv.query("SELECT name FROM pg_pool_test WHERE name = $1", &.{.{ .string = "pooled" }});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqualStrings("pooled", row.getText(0).?);

    // Metrics should have recorded borrow and release calls.
    try testing.expect(counters.borrow >= 1);
    try testing.expect(counters.release >= 1);
}

test "Postgres: privacy deny blocks query" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const PgPriv = schema("PgPriv", .{
        .fields = &.{
            field.String("name"),
        },
        .policy = privacy.AlwaysDeny,
    });

    const graph = comptime buildGraph(&.{PgPriv});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_priv", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // With a privacy context, AlwaysDeny should block queries.
    var ec = client.pg_priv.withContext(.{ .user_id = 1 });
    var qb = ec.Query();
    try testing.expectError(error.PrivacyDenied, qb.All());

    // Also blocks Create.
    var cb = try ec.Create();
    defer cb.deinit();
    _ = try cb.setFieldValue("id", @as(i64, 1));
    _ = try cb.setFieldValue("name", "test");
    try testing.expectError(error.PrivacyDenied, cb.Save());
}

test "Postgres: hooks fire on create/update" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const PgHook = schema("PgHook", .{
        .fields = &.{
            field.String("name"),
        },
    });

    const graph = comptime buildGraph(&.{PgHook});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_hook", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Track hook invocations.
    const HookState = struct {
        var before_create_called: bool = false;
        var before_table_name: ?[]const u8 = null;
        var after_update_called: bool = false;
    };

    const beforeCreateHook = Hook.initBefore(.create, struct {
        fn f(ctx: *zent.runtime.hook.HookContext) HookError!void {
            HookState.before_create_called = true;
            HookState.before_table_name = ctx.table_name;
        }
    }.f);

    const afterUpdateHook = Hook.initAfter(.update, struct {
        fn f(ctx: *zent.runtime.hook.HookContext) HookError!void {
            HookState.after_update_called = true;
            _ = ctx;
        }
    }.f);

    const hooks = [_]Hook{ beforeCreateHook, afterUpdateHook };
    var ec = client.pg_hook.withHooks(&hooks);

    // Before-create hook fires.
    {
        var b = try ec.Create();
        defer b.deinit();
        _ = try b.setFieldValue("id", @as(i64, 1));
        _ = try b.setFieldValue("name", "hook-test");
        var entity = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &entity, allocator);
        try testing.expect(HookState.before_create_called);
        try testing.expectEqualStrings("pg_hook", HookState.before_table_name.?);
    }

    // After-update hook fires. Use raw SQL to update to avoid type issues.
    {
        _ = try drv.exec("UPDATE pg_hook SET name = $1 WHERE id = $2", &.{ .{ .string = "updated-name" }, .{ .int = 1 } });

        // Also update through the entity client to trigger hooks.
        var ub = ec.Update();
        defer ub.deinit();
        _ = try ub.set("name", .{ .string = "hooked-name" });
        _ = try ub.Where(.{sql.EQ("id", .{ .int = 1 })});
        _ = try ub.Save();
        try testing.expect(HookState.after_update_called);
    }

    // Verify the data was updated.
    {
        var qb = ec.Query();
        var result = try qb.All();
        defer {
            for (result.items) |*e| zent.codegen.deinitEntity(infos, infos[infos.len - 1], e, allocator);
            result.deinit();
        }
        try testing.expectEqual(@as(usize, 1), result.items.len);
        try testing.expectEqualStrings("hooked-name", result.items[0].name);
    }
}

test "Postgres: bulk insert and count" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const PgBulk = schema("PgBulk", .{
        .fields = &.{
            field.String("label"),
        },
    });

    const graph = comptime buildGraph(&.{PgBulk});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_bulk", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // BulkInsert 3 entities.
    var bulk = try client.pg_bulk.BulkInsert();
    defer bulk.deinit();

    _ = try bulk.setFieldValue("id", @as(i64, 1));
    _ = try bulk.setFieldValue("label", "a");
    _ = try bulk.Next();
    _ = try bulk.setFieldValue("id", @as(i64, 2));
    _ = try bulk.setFieldValue("label", "b");
    _ = try bulk.Next();
    _ = try bulk.setFieldValue("id", @as(i64, 3));
    _ = try bulk.setFieldValue("label", "c");

    var ids = try bulk.Save();
    defer ids.deinit();

    try testing.expectEqual(@as(usize, 3), ids.items.len);

    // Verify IDs are returned in insertion order.
    try testing.expectEqual(@as(i64, 1), ids.items[0]);
    try testing.expectEqual(@as(i64, 2), ids.items[1]);
    try testing.expectEqual(@as(i64, 3), ids.items[2]);

    // Count matches.
    var q_count = client.pg_bulk.Query();
    const count = try q_count.Count();
    try testing.expectEqual(@as(i64, 3), count);
}

test "Postgres: ForUpdate / ForShare in transaction" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS pg_lock_test", &.{});
    _ = try drv.exec("CREATE TABLE pg_lock_test (id SERIAL PRIMARY KEY, val INT)", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_lock_test", &.{}) catch {};

    // Insert test data.
    _ = try drv.exec("INSERT INTO pg_lock_test (val) VALUES ($1)", &.{.{ .int = 10 }});
    _ = try drv.exec("INSERT INTO pg_lock_test (val) VALUES ($1)", &.{.{ .int = 20 }});

    // SELECT ... FOR UPDATE inside a transaction.
    {
        var tx = try drv.beginTx();
        defer tx.deinit();

        // Selected by `val`, not by `id`: PostgreSQL drops a table's sequence
        // with the table, so a fresh `SERIAL` starts at 1 there — but a
        // wire-compatible server may keep the sequence across `DROP TABLE`
        // (measured on HeliosDB Nano: a re-created table's rows came back as
        // id 9 and 10), which turns an assumption about the id into a failure
        // that has nothing to do with `FOR UPDATE`.
        var rows = try tx.query("SELECT id, val FROM pg_lock_test WHERE val = $1 FOR UPDATE", &.{.{ .int = 10 }});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqual(@as(i64, 10), row.getInt(1).?);

        // No more rows expected.
        try testing.expect(rows.next() == null);

        try tx.commit();
    }

    // SELECT ... FOR SHARE inside a transaction.
    {
        var tx = try drv.beginTx();
        defer tx.deinit();

        var rows = try tx.query("SELECT id, val FROM pg_lock_test FOR SHARE", &.{});
        defer rows.deinit();

        var count: usize = 0;
        while (rows.next()) |_| {
            count += 1;
        }
        if (rows.nextError()) |err| return err;
        try testing.expectEqual(@as(usize, 2), count);

        try tx.commit();
    }
}

test "Postgres: JSONValue + WhereEntQL has(edge) work" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const CarBase = schema("PqJCar", .{
        .fields = &.{ field.String("model"), field.JSONValue("meta") },
    });
    const UserBase = schema("PqJUser", .{
        .fields = &.{ field.String("name"), field.JSONValue("settings") },
    });
    const Car = struct {
        pub const schema_name = CarBase.schema_name;
        pub const fields = CarBase.fields;
        pub const edges = CarBase.edges;
        pub const indexes = CarBase.indexes;
        pub const policy = CarBase.policy;
        pub const is_view = CarBase.is_view;
        pub const view_sql = CarBase.view_sql;
        pub const soft_delete = CarBase.soft_delete;
    };
    const User = struct {
        pub const schema_name = UserBase.schema_name;
        pub const fields = UserBase.fields;
        pub const edges = &.{edge.To("cars", CarBase)};
        pub const indexes = UserBase.indexes;
        pub const policy = UserBase.policy;
        pub const is_view = UserBase.is_view;
        pub const view_sql = UserBase.view_sql;
        pub const soft_delete = UserBase.soft_delete;
    };
    const graph = comptime buildGraph(&.{ User, Car });
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pq_j_user", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pq_j_car", &.{}) catch {};

    var c = Client.makeClient(infos, allocator, drv.asDriver());

    // User with untyped JSON document.
    var ub = try c.pq_j_user.Create();
    defer ub.deinit();
    _ = try ub.setFieldValue("name", "alice");
    _ = try ub.setFieldValue("settings", std.json.Value{ .string = "s1" });
    var u = try ub.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &u, allocator);

    // Car with untyped JSON + FK to user.
    var cb = try c.pq_j_car.Create();
    defer cb.deinit();
    _ = try cb.setFieldValue("model", "m");
    _ = try cb.setFieldValue("meta", std.json.Value{ .integer = 7 });
    _ = try cb.setFieldValue("pq_j_user_id", u.id);
    var car = try cb.Save();
    defer zent.codegen.deinitEntity(infos, infos[1], &car, allocator);

    // JSONValue round-trip via query.
    {
        var q = c.pq_j_car.Query();
        defer q.deinit();
        var rows = try q.All();
        defer {
            for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[1], e, allocator);
            rows.deinit();
        }
        try testing.expect(rows.items[0].meta == .integer);
        try testing.expectEqual(@as(i64, 7), rows.items[0].meta.integer);
    }

    // WhereEntQL has(cars) returns the user with a car.
    {
        var q = c.pq_j_user.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(cars)");
        var users = try q.All();
        defer {
            for (users.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            users.deinit();
        }
        try testing.expectEqual(@as(usize, 1), users.items.len);
        try testing.expectEqualStrings("alice", users.items[0].name);
    }
}

test "Postgres: UNIQUE violation surfaces as UniqueViolation" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const U = schema("PqErrUser", .{
        .fields = &.{ field.String("email").Unique(), field.String("name") },
    });
    const graph = comptime buildGraph(&.{U});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pq_err_user", &.{}) catch {};

    var c = Client.makeClient(infos, allocator, drv.asDriver());
    var b1 = try c.pq_err_user.Create();
    defer b1.deinit();
    _ = try b1.setFieldValue("email", "a@x.com");
    _ = try b1.setFieldValue("name", "one");
    var user1 = try b1.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &user1, allocator);

    var b2 = try c.pq_err_user.Create();
    defer b2.deinit();
    _ = try b2.setFieldValue("email", "a@x.com");
    _ = try b2.setFieldValue("name", "two");
    if (b2.Save()) |_| {
        return error.UnexpectedInsert;
    } else |err| {
        try testing.expectEqual(error.UniqueViolation, err);
    }
}

test "Postgres: TimeMixin audit columns build (epoch BIGINT)" {
    // .time columns must map to BIGINT: the audit default is
    // EXTRACT(EPOCH FROM now())::bigint, so TIMESTAMPTZ + bigint default
    // made CREATE TABLE fail on Postgres.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const T = schema("TmAudit", .{
        .fields = &.{field.String("name")},
        .mixins = &.{zent.core.mixin.TimeMixin},
    });
    const graph = comptime buildGraph(&.{T});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS tm_audit", &.{}) catch {};

    // Insert picks up the epoch default and round-trips as i64.
    var cb = try Client.makeClient(infos, allocator, drv.asDriver()).tm_audit.Create();
    defer cb.deinit();
    _ = try cb.setFieldValue("name", "x");
    var saved = try cb.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &saved, allocator);

    // created_at is set by the DB default; read it back via a query.
    var q = Client.makeClient(infos, allocator, drv.asDriver()).tm_audit.Query();
    defer q.deinit();
    var rows = try q.All();
    defer {
        for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
        rows.deinit();
    }
    try testing.expectEqual(@as(usize, 1), rows.items.len);
    try testing.expect(rows.items[0].created_at.? > 0);
    try testing.expect(rows.items[0].updated_at.? > 0);
}

test "Postgres: slow query times out" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const User = schema("User", .{
        .fields = &.{
            field.String("name"),
            field.Int("age"),
        },
    });

    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS \"user\"", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Insert a row first: on an empty table the WHERE clause is never
    // evaluated, so pg_sleep never runs and the query returns instantly
    // without ever hitting statement_timeout.
    var cb = try client.user.Create();
    defer cb.deinit();
    _ = try cb.setFieldValue("name", "slow");
    _ = try cb.setFieldValue("age", 1);
    var saved = try cb.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &saved, allocator);

    var q = client.user.Query();
    defer q.deinit();
    _ = q.withTimeout(100);
    _ = try q.Where(&.{sql.Raw("pg_sleep(2) IS NULL")});
    const result = q.All();
    try testing.expectError(error.QueryTimeout, result);

    // Driver should still be usable after the timeout.
    try drv.ping();

    var rows = try drv.query("SELECT 1 AS one", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 1), row.getInt(0).?);
}

test "Postgres: deadline-free statements after a deadline keep statement_timeout consistent" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();
    const d = drv.asDriver();

    // Capture the server default (usually "0") so we can prove it is restored.
    var base_rows = try d.query("SHOW statement_timeout", &.{});
    defer base_rows.deinit();
    const base_row = base_rows.next() orelse return error.NoRow;
    const baseline = try allocator.dupe(u8, base_row.getText(0).?);
    defer allocator.free(baseline);

    // A deadline applies a non-default timeout to the connection.
    var ctx = zent.sql_driver.ExecutionContext{
        .deadline_ns = zent.sql_driver.monotonicNs() + 2 * std.time.ns_per_s,
    };
    _ = try d.execCtx(&ctx, "SELECT 1", &.{});

    // Two statements with no deadline: the first must restore DEFAULT (the
    // connection still carries the 2s value), the second is a no-op for the
    // timeout state. Neither may error.
    _ = try d.exec("SELECT 1", &.{});
    var rows = try d.query("SELECT 1 AS one", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 1), row.getInt(0).?);

    // The connection must be back to the server default, not leaking 2s.
    var after_rows = try d.query("SHOW statement_timeout", &.{});
    defer after_rows.deinit();
    const after_row = after_rows.next() orelse return error.NoRow;
    try testing.expectEqualStrings(baseline, after_row.getText(0).?);
}

test "Postgres: boolean column scans via getBool (t/f wire format)" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const FlagBase = schema("PqFlag", .{
        .fields = &.{ field.String("name"), field.Bool("active") },
    });
    const Flag = struct {
        pub const schema_name = FlagBase.schema_name;
        pub const fields = FlagBase.fields;
        pub const edges = FlagBase.edges;
        pub const indexes = FlagBase.indexes;
        pub const policy = FlagBase.policy;
        pub const is_view = FlagBase.is_view;
        pub const view_sql = FlagBase.view_sql;
        pub const soft_delete = FlagBase.soft_delete;
    };
    const graph = comptime buildGraph(&.{Flag});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pq_flag", &.{}) catch {};

    var c = Client.makeClient(infos, allocator, drv.asDriver());

    // Rows with both boolean values; Postgres stores them as "t"/"f".
    var b1 = try c.pq_flag.Create();
    defer b1.deinit();
    _ = try b1.setFieldValue("name", "on");
    _ = try b1.setFieldValue("active", true);
    var e1 = try b1.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &e1, allocator);

    var b2 = try c.pq_flag.Create();
    defer b2.deinit();
    _ = try b2.setFieldValue("name", "off");
    _ = try b2.setFieldValue("active", false);
    var e2 = try b2.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &e2, allocator);

    var q = c.pq_flag.Query();
    defer q.deinit();
    var rows = try q.All();
    defer {
        for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
        rows.deinit();
    }
    try testing.expectEqual(@as(usize, 2), rows.items.len);
    var seen_on = false;
    var seen_off = false;
    for (rows.items) |e| {
        if (std.mem.eql(u8, e.name, "on")) {
            try testing.expect(e.active);
            seen_on = true;
        } else {
            try testing.expect(!e.active);
            seen_off = true;
        }
    }
    try testing.expect(seen_on and seen_off);
}

test "Postgres: decimal (NUMERIC) field round-trips exact text" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const Money = schema("Money", .{
        .fields = &.{field.Decimal("amount")},
    });
    const graph = comptime buildGraph(&.{Money});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS money", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    {
        var b = try client.money.Create();
        defer b.deinit();
        _ = try b.setFieldValue("amount", "0.1000000001");
        var row = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &row, allocator);
        try testing.expectEqualStrings("0.1000000001", row.amount);
    }

    var q = client.money.Query();
    defer q.deinit();
    const rows = try q.All();
    defer {
        for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
        rows.deinit();
    }
    try testing.expectEqual(@as(usize, 1), rows.items.len);
    try testing.expectEqualStrings("0.1000000001", rows.items[0].amount);
}

test "Postgres: optimistic lock conflict" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const User = schema("PgLockedUser", .{
        .fields = &.{
            field.Int("id"),
            field.String("name"),
            field.Version("version"),
        },
    });

    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_locked_user", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b = try client.pg_locked_user.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    var created = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &created, allocator);
    try testing.expectEqual(@as(i64, 0), created.version);

    // Simulate stale update: the row exists but the version value is wrong.
    var stale = created;
    stale.name = "bob";
    stale.version = 999;

    var ub = client.pg_locked_user.Update();
    defer ub.deinit();
    _ = try ub.set("name", .{ .string = "bob" });
    _ = try ub.setFieldValue("version", stale.version);
    _ = try ub.Where(.{sql.EQ("id", .{ .int = stale.id })});
    const result = ub.SaveOne();
    try testing.expectError(error.OptimisticLockConflict, result);
}

test "Postgres: optimistic lock update increments version" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const User = schema("PgLockedUser", .{
        .fields = &.{
            field.Int("id"),
            field.String("name"),
            field.Version("version"),
        },
    });

    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_locked_user", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b = try client.pg_locked_user.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    var created = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &created, allocator);
    try testing.expectEqual(@as(i64, 0), created.version);

    var update = client.pg_locked_user.Update();
    defer update.deinit();
    _ = try update.set("name", .{ .string = "bob" });
    _ = try update.setFieldValue("version", created.version);
    _ = try update.Where(.{client.pg_locked_user.predicates.idEQ(.{ .int = created.id })});
    const affected = try update.Save();
    try testing.expectEqual(@as(usize, 1), affected);

    var q = client.pg_locked_user.Query();
    defer q.deinit();
    _ = try q.Where(.{client.pg_locked_user.predicates.idEQ(.{ .int = created.id })});
    const results = try q.All();
    defer {
        for (results.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
        results.deinit();
    }
    try testing.expectEqual(@as(usize, 1), results.items.len);
    try testing.expectEqualStrings("bob", results.items[0].name);
    try testing.expectEqual(@as(i64, 1), results.items[0].version);
}

test "Postgres: optimistic lock delete conflict" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const User = schema("PgLockedUser", .{
        .fields = &.{
            field.Int("id"),
            field.String("name"),
            field.Version("version"),
        },
    });

    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_locked_user", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b = try client.pg_locked_user.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    var created = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &created, allocator);
    try testing.expectEqual(@as(i64, 0), created.version);

    var db = client.pg_locked_user.Delete();
    defer db.deinit();
    _ = db.setVersion(999);
    _ = try db.Where(.{client.pg_locked_user.predicates.idEQ(.{ .int = created.id })});
    const result = db.ExecOne();
    try testing.expectError(error.OptimisticLockConflict, result);
}

test "Postgres: optimistic lock soft delete conflict and success" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const SoftLockedUser = schema("PgSoftLockedUser", .{
        .fields = &.{
            field.Int("id"),
            field.String("name"),
            field.Version("version"),
        },
        .mixins = &.{zent.core.mixin.SoftDeleteMixin},
        .soft_delete = true,
    });

    const graph = comptime buildGraph(&.{SoftLockedUser});
    const infos = graph.types;

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_soft_locked_user", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b = try client.pg_soft_locked_user.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    var created = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &created, allocator);
    try testing.expectEqual(@as(i64, 0), created.version);

    // Stale version should fail with optimistic lock conflict.
    {
        var db = client.pg_soft_locked_user.Delete();
        defer db.deinit();
        _ = db.setVersion(999);
        _ = try db.Where(.{client.pg_soft_locked_user.predicates.idEQ(.{ .int = created.id })});
        const result = db.ExecOne();
        try testing.expectError(error.OptimisticLockConflict, result);
    }

    // Correct version should soft-delete the row and bump the version.
    {
        var db = client.pg_soft_locked_user.Delete();
        defer db.deinit();
        _ = db.setVersion(created.version);
        _ = try db.Where(.{client.pg_soft_locked_user.predicates.idEQ(.{ .int = created.id })});
        const affected = try db.Exec();
        try testing.expectEqual(@as(usize, 1), affected);
    }

    // Verify the row is still present but marked deleted and version incremented.
    var rows = try drv.query("SELECT deleted_at, version FROM pg_soft_locked_user WHERE id = $1", &.{
        .{ .int = created.id },
    });
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expect(row.getInt(0) != null);
    try testing.expect(row.getInt(0).? > 0);
    try testing.expectEqual(@as(i64, 1), row.getInt(1).?);
}

test "Postgres: migrateSchema drops removed column" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // Create legacy table with an extra 'obsolete' column not in the schema.
    _ = try drv.exec("DROP TABLE IF EXISTS pg_drop_test", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_drop_test", &.{}) catch {};
    _ = try drv.exec(
        "CREATE TABLE pg_drop_test (id SERIAL PRIMARY KEY, name TEXT, value INTEGER, obsolete TEXT)",
        &.{},
    );

    const DropTest = schema("PgDropTest", .{
        .fields = &.{
            field.String("name"),
            field.Int("value"),
        },
    });

    const graph = comptime buildGraph(&.{DropTest});
    const infos = graph.types;

    const obsolete_count_sql =
        "SELECT COUNT(*) FROM information_schema.columns WHERE table_name = $1 AND table_schema = current_schema() AND column_name = 'obsolete'";

    // Run with drop_columns: false (default) → column remains.
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    {
        var rows = try drv.query(obsolete_count_sql, &.{.{ .string = "pg_drop_test" }});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqual(@as(i64, 1), row.getInt(0).?);
    }

    // Run with drop_columns: true → column gone.
    try migrate.migrateSchemaWithOptions(allocator, drv.asDriver(), infos, migrate.MigrateOptions{
        .drop_columns = true,
    });
    {
        var rows = try drv.query(obsolete_count_sql, &.{.{ .string = "pg_drop_test" }});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqual(@as(i64, 0), row.getInt(0).?);
    }
}

/// `information_schema`'s `is_nullable` for one column.
fn pgColumnNullable(drv: *PostgresDriver, table: []const u8, column: []const u8) !bool {
    var rows = try drv.query(
        "SELECT is_nullable FROM information_schema.columns WHERE table_name = $1 AND table_schema = current_schema() AND column_name = $2",
        &.{ .{ .string = table }, .{ .string = column } },
    );
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    return std.ascii.eqlIgnoreCase(row.getText(0) orelse "", "YES");
}

test "Postgres: allow_nullability_change converges both directions of nullability" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // `loose` is nullable where the schema says NOT NULL (the direction that
    // breaks reads), `strict` is the other way round, and `added` does not
    // exist yet — the column whose absence `migrateSchema` used to fill with a
    // nullable one.
    const legacy =
        "CREATE TABLE pg_nn_doc (id SERIAL PRIMARY KEY, name TEXT NOT NULL, loose TEXT, strict TEXT NOT NULL)";
    const seed = "INSERT INTO pg_nn_doc (name, loose, strict) VALUES ('a', 'v', 'v')";

    const NnDoc = schema("PgNnDoc", .{
        .fields = &.{
            field.String("name"),
            field.String("loose"),
            field.String("strict").Optional(),
            field.String("added").Default("pending"),
        },
    });

    const graph = comptime buildGraph(&.{NnDoc});
    const infos = graph.types;

    const drop = "DROP TABLE IF EXISTS pg_nn_doc";
    defer _ = drv.exec(drop, &.{}) catch {};

    // Default: none of the three moves. `added` arrives nullable, which is the
    // drift `check_nullability` reports at the end of the same run.
    _ = try drv.exec(drop, &.{});
    _ = try drv.exec(legacy, &.{});
    _ = try drv.exec(seed, &.{});

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    try testing.expect(try pgColumnNullable(&drv, "pg_nn_doc", "loose"));
    try testing.expect(!try pgColumnNullable(&drv, "pg_nn_doc", "strict"));
    try testing.expect(try pgColumnNullable(&drv, "pg_nn_doc", "added"));

    // Opted in, against a legacy table of the same age: the added column is
    // created NOT NULL, and the two existing ones are altered to match.
    _ = try drv.exec(drop, &.{});
    _ = try drv.exec(legacy, &.{});
    _ = try drv.exec(seed, &.{});

    try migrate.migrateSchemaWithOptions(allocator, drv.asDriver(), infos, migrate.MigrateOptions{
        .allow_nullability_change = true,
    });
    try testing.expect(!try pgColumnNullable(&drv, "pg_nn_doc", "loose"));
    try testing.expect(try pgColumnNullable(&drv, "pg_nn_doc", "strict"));
    try testing.expect(!try pgColumnNullable(&drv, "pg_nn_doc", "added"));

    // The row that predates `added` took the field's default.
    {
        var rows = try drv.query("SELECT added FROM pg_nn_doc", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("pending", row.getText(0).?);
    }

    // And the schema and the database now agree, which is the point: the run
    // has nothing left for `checkNullability` to report.
    {
        const drifts = try migrate.checkNullability(allocator, drv.asDriver(), infos);
        defer migrate.freeNullabilityDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 0), drifts.len);
    }
}

test "Postgres: migrateSchema dry-run outputs SQL without executing" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const DREntity = schema("PgDrEntity", .{
        .fields = &.{
            field.String("name"),
            field.Int("value"),
        },
        .indexes = &.{
            index.Named("idx_pg_drentity_name", &.{"name"}),
        },
    });

    const graph = comptime buildGraph(&.{DREntity});
    const infos = graph.types;

    // The table must not exist beforehand — drop leftovers from a previous run.
    _ = try drv.exec("DROP TABLE IF EXISTS pg_dr_entity", &.{});

    // Run with dry_run: true — should NOT create any tables.
    try migrate.migrateSchemaWithOptions(allocator, drv.asDriver(), infos, migrate.MigrateOptions{
        .dry_run = true,
    });

    // Verify the table was not created (the DB is shared, so check the
    // specific table rather than counting all tables like the SQLite test).
    var rows = try drv.query(
        "SELECT COUNT(*) FROM information_schema.tables WHERE table_name = $1 AND table_schema = current_schema()",
        &.{.{ .string = "pg_dr_entity" }},
    );
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 0), row.getInt(0).?);
}

test "Postgres: dry-run previews an incremental migration without applying it" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // A legacy table that matches V1 of the schema (created by hand, so the
    // migration history has no create_table version for it).
    _ = try drv.exec("DROP TABLE IF EXISTS pg_dr_inc", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_dr_inc", &.{}) catch {};
    _ = try drv.exec("CREATE TABLE pg_dr_inc (id SERIAL PRIMARY KEY, name TEXT NOT NULL)", &.{});
    _ = try drv.exec("INSERT INTO pg_dr_inc (name) VALUES ('a')", &.{});

    // V2 adds a column.
    const DrInc = schema("PgDrInc", .{
        .fields = &.{
            field.String("name"),
            field.Int("age"),
        },
    });
    const graph = comptime buildGraph(&.{DrInc});

    // The preview: runs clean, changes nothing — the new column is not added.
    try migrate.migrateSchemaWithOptions(allocator, drv.asDriver(), graph.types, migrate.MigrateOptions{
        .dry_run = true,
    });
    {
        var rows = try drv.query(
            "SELECT COUNT(*) FROM information_schema.columns WHERE table_name = 'pg_dr_inc' AND table_schema = current_schema() AND column_name = 'age'",
            &.{},
        );
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqual(@as(i64, 0), row.getInt(0).?);
    }

    // The real run applies what the preview showed.
    try migrate.migrateSchema(allocator, drv.asDriver(), graph.types);
    {
        var rows = try drv.query(
            "SELECT COUNT(*) FROM information_schema.columns WHERE table_name = 'pg_dr_inc' AND table_schema = current_schema() AND column_name = 'age'",
            &.{},
        );
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqual(@as(i64, 1), row.getInt(0).?);
    }
}

test "Postgres: WhereIn chunks OR-joins IN predicates" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const CodeBase = schema("PgWhereInCode", .{
        .fields = &.{field.Int("code")},
    });
    const Code = struct {
        pub const schema_name = CodeBase.schema_name;
        pub const fields = CodeBase.fields;
        pub const edges = CodeBase.edges;
        pub const indexes = CodeBase.indexes;
        pub const policy = CodeBase.policy;
        pub const is_view = CodeBase.is_view;
        pub const view_sql = CodeBase.view_sql;
        pub const soft_delete = CodeBase.soft_delete;
    };
    const graph = comptime buildGraph(&.{Code});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_where_in_code", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Seed rows with codes 0..4 plus one row in the second chunk (500).
    for (0..5) |i| {
        var b = try client.pg_where_in_code.Create();
        defer b.deinit();
        _ = try b.setFieldValue("code", @as(i64, @intCast(i)));
        var e = try b.Save();
        zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
    }
    {
        var b = try client.pg_where_in_code.Create();
        defer b.deinit();
        _ = try b.setFieldValue("code", @as(i64, 500));
        var e = try b.Save();
        zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
    }

    // Empty values -> error.EmptyInValues (no SQL is built).
    {
        var q = client.pg_where_in_code.Query();
        defer q.deinit();
        try testing.expectError(error.EmptyInValues, q.WhereIn("code", &.{}));
    }

    // Single value.
    {
        const one = [_]zent.sql.Value{.{ .int = 3 }};
        var q = client.pg_where_in_code.Query();
        defer q.deinit();
        _ = try q.WhereIn("code", &one);
        var items = try q.All();
        defer {
            for (items.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            items.deinit();
        }
        try testing.expectEqual(@as(usize, 1), items.items.len);
        try testing.expectEqual(@as(i64, 3), items.items[0].code);
    }

    // Multiple values.
    {
        const few = [_]zent.sql.Value{ .{ .int = 1 }, .{ .int = 3 } };
        var q = client.pg_where_in_code.Query();
        defer q.deinit();
        _ = try q.WhereIn("code", &few);
        var items = try q.All();
        defer {
            for (items.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            items.deinit();
        }
        try testing.expectEqual(@as(usize, 2), items.items.len);
        var found_one = false;
        var found_three = false;
        for (items.items) |e| {
            if (e.code == 1) found_one = true;
            if (e.code == 3) found_three = true;
        }
        try testing.expect(found_one and found_three);
    }

    // >500 values force two IN chunks joined by OR (chunk_size = 500);
    // values 0..500 cover the seeded rows across both chunk boundaries,
    // so the second chunk must return the code-500 row.
    {
        var many: [501]zent.sql.Value = undefined;
        for (0..501) |i| many[i] = .{ .int = @intCast(i) };
        var q = client.pg_where_in_code.Query();
        defer q.deinit();
        _ = try q.WhereIn("code", &many);
        var items = try q.All();
        defer {
            for (items.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            items.deinit();
        }
        try testing.expectEqual(@as(usize, 6), items.items.len);
        var found_500 = false;
        for (items.items) |e| {
            if (e.code == 500) found_500 = true;
        }
        try testing.expect(found_500);
    }
}

// Module-level storage for the filter predicate so the opaque pointer
// returned by the Filter rule remains valid through injectPrivacyFilters.
var pg_filter_pred: zent.sql.Predicate = undefined;

fn pgOwnerFilter(ctx: zent.privacy.PrivacyContext) ?*const anyopaque {
    if (ctx.user_id) |uid| {
        pg_filter_pred = zent.sql.EQ("owner_id", .{ .int = uid });
        return @ptrCast(&pg_filter_pred);
    }
    return null;
}

test "Postgres: privacy filter restricts rows by owner_id" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // Schema with owner_id field and a Filter-based privacy policy.
    const FilteredEntity = schema("PgFilteredEntity", .{
        .fields = &.{
            field.String("name"),
            field.Int("owner_id"),
        },
        .policy = zent.privacy.Policy{
            .rules = &.{
                zent.privacy.Allow,
                zent.privacy.Filter(pgOwnerFilter),
            },
        },
    });

    const graph = comptime buildGraph(&.{FilteredEntity});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_filtered_entity", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Insert two rows: one owned by user 1, one owned by user 2.
    {
        var c1 = client.pg_filtered_entity.withContext(.{ .user_id = 1 });
        var b1 = try c1.Create();
        defer b1.deinit();
        _ = try b1.setFieldValue("name", "alice-item");
        _ = try b1.setFieldValue("owner_id", @as(i64, 1));
        var e1 = try b1.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &e1, allocator);
        try testing.expect(e1.id > 0);
    }
    {
        var c2 = client.pg_filtered_entity.withContext(.{ .user_id = 2 });
        var b2 = try c2.Create();
        defer b2.deinit();
        _ = try b2.setFieldValue("name", "bob-item");
        _ = try b2.setFieldValue("owner_id", @as(i64, 2));
        var e2 = try b2.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &e2, allocator);
        try testing.expect(e2.id > 0);
    }

    // User 1 can only see their own row.
    {
        var c1 = client.pg_filtered_entity.withContext(.{ .user_id = 1 });
        var q = c1.Query();
        defer q.deinit();
        const results = try q.All();
        defer {
            for (results.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            results.deinit();
        }
        try testing.expectEqual(@as(usize, 1), results.items.len);
        try testing.expectEqualStrings("alice-item", results.items[0].name);
        try testing.expectEqual(@as(i64, 1), results.items[0].owner_id);
    }

    // User 2 can only see their own row.
    {
        var c2 = client.pg_filtered_entity.withContext(.{ .user_id = 2 });
        var q = c2.Query();
        defer q.deinit();
        const results = try q.All();
        defer {
            for (results.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            results.deinit();
        }
        try testing.expectEqual(@as(usize, 1), results.items.len);
        try testing.expectEqualStrings("bob-item", results.items[0].name);
        try testing.expectEqual(@as(i64, 2), results.items[0].owner_id);
    }

    // User 3 sees nothing (filter doesn't match any row).
    {
        var c3 = client.pg_filtered_entity.withContext(.{ .user_id = 999 });
        var q = c3.Query();
        defer q.deinit();
        const results = try q.All();
        defer {
            for (results.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            results.deinit();
        }
        try testing.expectEqual(@as(usize, 0), results.items.len);
    }

    // Anonymous user (no user_id) gets null from filter → no filter applied, sees all.
    {
        var c_anon = client.pg_filtered_entity.withContext(.{});
        var q = c_anon.Query();
        defer q.deinit();
        const results = try q.All();
        defer {
            for (results.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            results.deinit();
        }
        try testing.expectEqual(@as(usize, 2), results.items.len);
    }
}

test "Postgres: BulkInsert multi-row RETURNING" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const BulkEntity = schema("PgBulkEntity", .{
        .fields = &.{
            field.String("name"),
            field.Int("score"),
        },
    });

    const graph = comptime buildGraph(&.{BulkEntity});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_bulk_entity", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Insert 3 rows in a single round-trip.
    var b = try client.pg_bulk_entity.BulkInsert();
    defer b.deinit();
    _ = try b.setFieldValue("name", "alpha");
    _ = try b.setFieldValue("score", @as(i64, 100));
    _ = try b.Next();
    _ = try b.setFieldValue("name", "beta");
    _ = try b.setFieldValue("score", @as(i64, 200));
    _ = try b.Next();
    _ = try b.setFieldValue("name", "gamma");
    _ = try b.setFieldValue("score", @as(i64, 300));

    const ids = try b.Save();
    defer ids.deinit();

    try testing.expectEqual(@as(usize, 3), ids.items.len);
    // IDs come from a fresh sequence; assert they are distinct and increasing.
    try testing.expect(ids.items[0] > 0);
    try testing.expect(ids.items[1] > ids.items[0]);
    try testing.expect(ids.items[2] > ids.items[1]);

    // Verify rows actually exist in the DB.
    var rows = try drv.query("SELECT id, name, score FROM pg_bulk_entity ORDER BY id", &.{});
    defer rows.deinit();

    const r1 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(ids.items[0], r1.getInt(0).?);
    try testing.expectEqualStrings("alpha", r1.getText(1).?);
    try testing.expectEqual(@as(i64, 100), r1.getInt(2).?);

    const r2 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(ids.items[1], r2.getInt(0).?);
    try testing.expectEqualStrings("beta", r2.getText(1).?);
    try testing.expectEqual(@as(i64, 200), r2.getInt(2).?);

    const r3 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(ids.items[2], r3.getInt(0).?);
    try testing.expectEqualStrings("gamma", r3.getText(1).?);
    try testing.expectEqual(@as(i64, 300), r3.getInt(2).?);

    try testing.expect(rows.next() == null);
}

test "Postgres: file-based migrations" {
    const allocator = testing.allocator;
    const io = testing.io;

    const dir_name = "test_migrations_file_pg";
    try std.Io.Dir.cwd().createDirPath(io, dir_name);
    defer std.Io.Dir.cwd().deleteTree(io, dir_name) catch {};

    {
        var dir = try std.Io.Dir.cwd().openDir(io, dir_name, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{
            .sub_path = "900101_create_pg_file_items.up.sql",
            .data =
            \\CREATE TABLE pg_file_items (id INTEGER PRIMARY KEY, name TEXT);
            \\INSERT INTO pg_file_items (id, name) VALUES (1, 'first');
            ,
        });
        try dir.writeFile(io, .{
            .sub_path = "900101_create_pg_file_items.down.sql",
            .data = "DELETE FROM pg_file_items;",
        });
        try dir.writeFile(io, .{
            .sub_path = "900102_add_second_item.up.sql",
            .data = "INSERT INTO pg_file_items (id, name) VALUES (2, 'second');",
        });
    }

    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // Clean leftovers from a previous run: the shared zent_schema_migrations
    // history would otherwise mark these versions as already applied.
    _ = try drv.exec("DROP TABLE IF EXISTS pg_file_items", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_file_items", &.{}) catch {};
    _ = drv.exec("DELETE FROM zent_schema_migrations WHERE version IN ($1, $2)", &.{ .{ .int = 900101 }, .{ .int = 900102 } }) catch {};
    defer _ = drv.exec("DELETE FROM zent_schema_migrations WHERE version IN ($1, $2)", &.{ .{ .int = 900101 }, .{ .int = 900102 } }) catch {};

    try migrate.migrateFromFiles(io, allocator, drv.asDriver(), dir_name);

    var rows = try drv.query("SELECT COUNT(*) FROM pg_file_items", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 2), row.getInt(0).?);

    try migrate.rollbackFiles(io, allocator, drv.asDriver(), dir_name, 1);

    var rows2 = try drv.query("SELECT COUNT(*) FROM pg_file_items", &.{});
    defer rows2.deinit();
    const row2 = rows2.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 0), row2.getInt(0).?);
}

test "Postgres: database-level cascade delete" {
    const allocator = testing.allocator;

    const User = schema("PgCascadeUser", .{
        .fields = &.{ field.Int("id"), field.String("name") },
    });
    const Order = schema("PgCascadeOrder", .{
        .fields = &.{
            field.Int("id"),
        },
        .edges = &.{
            // O2M From edge: order.user -> user
            edge.From("user", User).Required(),
        },
    });

    const graph = comptime buildGraph(&.{ User, Order });
    const infos = graph.types;

    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS pg_cascade_order", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_cascade_user", &.{});
    // Drop the child first at cleanup: defers run LIFO, and pg_cascade_order
    // holds the FK referencing pg_cascade_user.
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_cascade_user", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_cascade_order", &.{}) catch {};

    // Unlike SQLite, PostgreSQL always enforces declared FK constraints.
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    _ = try drv.exec("INSERT INTO pg_cascade_user (id, name) VALUES (1, 'alice')", &.{});
    _ = try drv.exec("INSERT INTO pg_cascade_order (id, user_id) VALUES (10, 1)", &.{});
    _ = try drv.exec("INSERT INTO pg_cascade_order (id, user_id) VALUES (11, 1)", &.{});

    _ = try drv.exec("DELETE FROM pg_cascade_user WHERE id = 1", &.{});

    var rows = try drv.query("SELECT COUNT(*) FROM pg_cascade_order", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 0), row.getInt(0).?);
}

test "Postgres: stream iterator avoids loading all rows" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const StreamEntity = schema("PgStreamEntity", .{
        .fields = &.{
            field.String("name"),
            field.Int("idx"),
        },
    });

    const graph = comptime buildGraph(&.{StreamEntity});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_stream_entity", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Create 50 entities.
    for (0..50) |i| {
        var b = try client.pg_stream_entity.Create();
        defer b.deinit();
        const name = try allocator.print("entity_{d}", .{i});
        defer allocator.free(name);
        _ = try b.setFieldValue("name", name);
        _ = try b.setFieldValue("idx", @as(i64, @intCast(i)));
        var entity = try b.Save();
        zent.codegen.deinitEntity(infos, infos[0], &entity, allocator);
    }

    // Stream all rows via iterator.
    {
        var q = client.pg_stream_entity.Query();
        defer q.deinit();
        _ = try q.OrderBy(&.{zent.sql.OrderAsc("idx")});
        var iter = try q.Iterate();
        defer iter.deinit();

        var count: usize = 0;
        while (try iter.next()) |entity| {
            const expected_name = try allocator.print("entity_{d}", .{count});
            defer allocator.free(expected_name);
            try testing.expectEqualStrings(expected_name, entity.name);
            try testing.expectEqual(@as(i64, @intCast(count)), entity.idx);
            count += 1;
        }
        try testing.expectEqual(@as(usize, 50), count);
    }
}

test "Postgres: beginTx propagates hooks and privacy_ctx to transaction entity clients" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // Entity with AlwaysAllow policy (requires privacy context to be set)
    // and hooks to verify propagation.
    const TxPropEntity = schema("PgTxPropEntity", .{
        .fields = &.{field.String("name")},
        .policy = zent.privacy.AlwaysAllow,
    });

    const graph = comptime buildGraph(&.{TxPropEntity});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_tx_prop_entity", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Container for verifying hook fired.
    const H = struct {
        var before_called: bool = false;
        fn beforeFn(ctx: *zent.runtime.hook.HookContext) zent.runtime.hook.HookError!void {
            _ = ctx;
            before_called = true;
        }
    };
    H.before_called = false;

    const hooks = &[_]zent.runtime.hook.Hook{
        zent.runtime.hook.Hook.initBefore(.create, H.beforeFn),
    };

    // Set hooks and privacy context on the entity client.
    client.pg_tx_prop_entity = client.pg_tx_prop_entity.withHooks(hooks);
    client.pg_tx_prop_entity = client.pg_tx_prop_entity.withContext(zent.privacy.PrivacyContext{ .user_id = 42 });

    // Verify hooks slice is non-empty on the parent client (precondition).
    try testing.expectEqual(@as(usize, 1), client.pg_tx_prop_entity.hooks.len);

    // Begin a transaction.
    var tx = try Client.beginTx(infos, client);
    defer tx.deinit();

    // Verify hooks propagated to tx client.
    try testing.expectEqual(@as(usize, 1), tx.client.pg_tx_prop_entity.hooks.len);

    // Verify privacy_ctx propagated to tx client.
    try testing.expect(tx.client.pg_tx_prop_entity.privacy_ctx != null);
    try testing.expectEqual(@as(i64, 42), tx.client.pg_tx_prop_entity.privacy_ctx.?.user_id);

    // Perform a create inside the transaction — should succeed (privacy allows)
    // and the before hook should fire.
    var b = try tx.client.pg_tx_prop_entity.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "tx-hook-test");
    var entity = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &entity, allocator);

    try testing.expect(entity.id > 0);
    try testing.expect(H.before_called);
    try testing.expectEqualStrings("tx-hook-test", entity.name);

    try tx.commit();
}

test "Postgres: interceptor injects tenant filter into query/update/delete" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const TenantDoc = schema("PgTenantDoc", .{
        .fields = &.{
            field.String("name"),
            field.Int("tenant_id"),
        },
    });

    const graph = comptime buildGraph(&.{TenantDoc});
    const infos = graph.types;
    _ = try drv.exec("DROP TABLE IF EXISTS pg_tenant_doc", &.{});
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_tenant_doc", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    // Multi-tenant interceptor: transparently scope every query/update/delete
    // to the current tenant (see the SQLite twin test for the full matrix).
    var tenant: i64 = 1;
    try Client.UseInterceptor(infos, &client, .{
        .ctx = &tenant,
        .intercept = struct {
            fn f(ctx: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
                const id: *i64 = @ptrCast(@alignCast(ctx.?));
                try view.whereEq("tenant_id", .{ .int = id.* });
            }
        }.f,
    });

    for ([_]struct { n: []const u8, t: i64 }{ .{ .n = "t1-doc", .t = 1 }, .{ .n = "t2-doc", .t = 2 } }) |s| {
        var b = try client.pg_tenant_doc.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", s.n);
        _ = try b.setFieldValue("tenant_id", s.t);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
    }

    // Query reads only the current tenant's row.
    {
        var q = client.pg_tenant_doc.Query();
        defer q.deinit();
        const rows = try q.All();
        defer {
            for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 1), rows.items.len);
        try testing.expectEqualStrings("t1-doc", rows.items[0].name);
    }

    // Update without an explicit Where touches only the current tenant.
    {
        var u = client.pg_tenant_doc.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "renamed");
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }

    // Delete scoped to tenant 2 removes exactly its row.
    tenant = 2;
    {
        var d = client.pg_tenant_doc.Delete();
        defer d.deinit();
        try testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    // Only tenant 1's renamed row remains.
    tenant = 1;
    var q = client.pg_tenant_doc.Query();
    defer q.deinit();
    const rows = try q.All();
    defer {
        for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
        rows.deinit();
    }
    try testing.expectEqual(@as(usize, 1), rows.items.len);
    try testing.expectEqualStrings("renamed", rows.items[0].name);
}

test "Postgres: eager-loaded children respect interceptor tenant scope" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const ChildBase = schema("PgEagerTenantChild", .{
        .fields = &.{
            field.Int("parent_id"),
            field.String("name"),
            field.Int("tenant_id"),
        },
    });
    const ParentBase = schema("PgEagerTenantParent", .{
        .fields = &.{
            field.String("name"),
            field.Int("tenant_id"),
        },
        .edges = &.{edge.To("children", ChildBase).Field("parent_id")},
    });

    const graph = comptime buildGraph(&.{ ParentBase, ChildBase });
    const infos = graph.types;
    _ = try drv.exec("DROP TABLE IF EXISTS pg_eager_tenant_child CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_eager_tenant_parent CASCADE", &.{});
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_eager_tenant_child CASCADE", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_eager_tenant_parent CASCADE", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    var tenant: i64 = 1;
    try Client.UseInterceptor(infos, &client, .{
        .ctx = &tenant,
        .intercept = struct {
            fn f(ctx: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
                const id: *i64 = @ptrCast(@alignCast(ctx.?));
                try view.whereEq("tenant_id", .{ .int = id.* });
            }
        }.f,
    });

    var p1: i64 = 0;
    {
        var b = try client.pg_eager_tenant_parent.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "p1");
        _ = try b.setFieldValue("tenant_id", @as(i64, 1));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
        p1 = e.id;
    }
    var p2: i64 = 0;
    {
        var b = try client.pg_eager_tenant_parent.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "p2");
        _ = try b.setFieldValue("tenant_id", @as(i64, 2));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
        p2 = e.id;
    }
    for ([_]struct { parent: i64, name: []const u8, t: i64 }{
        .{ .parent = p1, .name = "p1-t1", .t = 1 },
        .{ .parent = p1, .name = "p1-t2", .t = 2 },
        .{ .parent = p2, .name = "p2-t2", .t = 2 },
    }) |s| {
        var b = try client.pg_eager_tenant_child.Create();
        defer b.deinit();
        _ = try b.setFieldValue("parent_id", s.parent);
        _ = try b.setFieldValue("name", s.name);
        _ = try b.setFieldValue("tenant_id", s.t);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[1], &e, allocator);
    }

    // Tenant 1 must not see parent 1's tenant-2 child through the eager load.
    {
        var q = client.pg_eager_tenant_parent.Query();
        defer q.deinit();
        _ = try q.WithEdge("children");
        const parents = try q.All();
        defer {
            for (parents.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            parents.deinit();
        }
        try testing.expectEqual(@as(usize, 1), parents.items.len);
        const children = parents.items[0].edges.children.?;
        try testing.expectEqual(@as(usize, 1), children.len);
        try testing.expectEqualStrings("p1-t1", children[0].name);
    }
}

test "Postgres: eager-load interceptor scope is unambiguous on JOIN edges (m2o + m2m)" {
    // Companion to the o2m test above: the m2o neighbour query joins the
    // source table and the m2m one joins the junction. When either carries the
    // same tenant column as the target, an unqualified interceptor EQ is
    // rejected by PostgreSQL as an ambiguous column reference.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const FileBase = schema("PgXjFile", .{
        .fields = &.{ field.String("path"), field.Int("app_id") },
    });
    const ImageBase = schema("PgXjImage", .{
        .fields = &.{
            field.String("caption"),
            field.Int("app_id"),
            field.Int("file_id").Optional(),
        },
    });
    const TagBase = schema("PgXjTag", .{
        .fields = &.{ field.String("label"), field.Int("app_id") },
    });
    const PostBase = schema("PgXjPost", .{
        .fields = &.{ field.String("title"), field.Int("app_id") },
    });
    const PostTag = schema("PgXjPostTag", .{
        .fields = &.{
            field.Int("pg_xj_post_id"),
            field.Int("pg_xj_tag_id"),
            field.Int("app_id"),
        },
        .indexes = &.{index.Fields(&.{ "pg_xj_post_id", "pg_xj_tag_id" }).Unique()},
    });

    const Image = struct {
        pub const schema_name = ImageBase.schema_name;
        pub const fields = ImageBase.fields;
        pub const edges = &.{edge.From("file", FileBase).Field("file_id")};
        pub const indexes = ImageBase.indexes;
    };
    const Tag = struct {
        pub const schema_name = TagBase.schema_name;
        pub const fields = TagBase.fields;
        pub const edges = &.{edge.To("posts", PostBase).Through(PostTag)};
        pub const indexes = TagBase.indexes;
    };
    const Post = struct {
        pub const schema_name = PostBase.schema_name;
        pub const fields = PostBase.fields;
        pub const edges = &.{edge.To("tags", TagBase).Through(PostTag)};
        pub const indexes = PostBase.indexes;
    };

    const graph = comptime buildGraph(&.{ FileBase, Image, Tag, Post, PostTag });
    const infos = graph.types;
    const file_info = infos[0];
    const image_info = infos[1];
    const tag_info = infos[2];
    const post_info = infos[3];

    // Leftovers from an interrupted run, junction table first: `pg_xj_post_tag`
    // holds foreign keys to both `pg_xj_post` and `pg_xj_tag`. The cleanup
    // `defer`s are registered in the opposite order for the same reason — they
    // run in reverse, so the junction table (registered last) is dropped first.
    // `CASCADE` would paper over the wrong order here (dropping a parent drops
    // the child's constraint with it), which is exactly why the order is stated
    // rather than left to it.
    _ = try drv.exec("DROP TABLE IF EXISTS pg_xj_post_tag CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_xj_image CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_xj_tag CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_xj_post CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_xj_file CASCADE", &.{});
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_xj_file CASCADE", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_xj_post CASCADE", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_xj_tag CASCADE", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_xj_image CASCADE", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_xj_post_tag CASCADE", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    var tenant: i64 = 1;
    try Client.UseInterceptor(infos, &client, .{
        .ctx = &tenant,
        .intercept = struct {
            fn f(ctx: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
                const id: *i64 = @ptrCast(@alignCast(ctx.?));
                try view.whereEq("app_id", .{ .int = id.* });
            }
        }.f,
    });

    // f1/app1, f2/app2, f3/app1.
    var file_ids: [3]i64 = undefined;
    for (&file_ids, 0..) |*out, i| {
        var b = try client.pg_xj_file.Create();
        defer b.deinit();
        _ = try b.setFieldValue("path", if (i == 0) "f1" else if (i == 1) "f2" else "f3");
        _ = try b.setFieldValue("app_id", @as(i64, if (i == 1) 2 else 1));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, file_info, &e, allocator);
        out.* = e.id;
    }
    // i1/app1→f1, i2/app1→f2 (cross-tenant reference), i3/app2→f3.
    for ([_]struct { caption: []const u8, app: i64, file: usize }{
        .{ .caption = "i1", .app = 1, .file = 0 },
        .{ .caption = "i2", .app = 1, .file = 1 },
        .{ .caption = "i3", .app = 2, .file = 2 },
    }) |s| {
        var b = try client.pg_xj_image.Create();
        defer b.deinit();
        _ = try b.setFieldValue("caption", s.caption);
        _ = try b.setFieldValue("app_id", s.app);
        _ = try b.setFieldValue("file_id", file_ids[s.file]);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, image_info, &e, allocator);
    }

    {
        var q = client.pg_xj_image.Query();
        defer q.deinit();
        _ = try q.WithEdge("file");
        const images = try q.All();
        defer {
            for (images.items) |*e| zent.codegen.deinitEntity(infos, image_info, e, allocator);
            images.deinit();
        }
        try testing.expectEqual(@as(usize, 2), images.items.len);
        try testing.expectEqualStrings("f1", images.items[0].edges.file.?[0].path);
        try testing.expect(images.items[1].edges.file == null);
    }
    tenant = 2;
    {
        var q = client.pg_xj_image.Query();
        defer q.deinit();
        _ = try q.WithEdge("file");
        const images = try q.All();
        defer {
            for (images.items) |*e| zent.codegen.deinitEntity(infos, image_info, e, allocator);
            images.deinit();
        }
        try testing.expectEqual(@as(usize, 1), images.items.len);
        try testing.expect(images.items[0].edges.file == null);
    }

    // t1/app1, t2/app2, t3/app1.
    var tag_ids: [3]i64 = undefined;
    for (&tag_ids, 0..) |*out, i| {
        var b = try client.pg_xj_tag.Create();
        defer b.deinit();
        _ = try b.setFieldValue("label", if (i == 0) "t1" else if (i == 1) "t2" else "t3");
        _ = try b.setFieldValue("app_id", @as(i64, if (i == 1) 2 else 1));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, tag_info, &e, allocator);
        out.* = e.id;
    }
    // p1/app1, p2/app2.
    var post_ids: [2]i64 = undefined;
    for (&post_ids, 0..) |*out, i| {
        var b = try client.pg_xj_post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("title", if (i == 0) "p1" else "p2");
        _ = try b.setFieldValue("app_id", @as(i64, @intCast(i + 1)));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, post_info, &e, allocator);
        out.* = e.id;
    }
    for ([_]struct { post: usize, tag: usize }{
        .{ .post = 0, .tag = 0 }, // app1 ↔ app1
        .{ .post = 0, .tag = 1 }, // app1 post linked to an app2 tag
        .{ .post = 1, .tag = 2 }, // app2 post linked to an app1 tag
    }) |l| {
        _ = try drv.exec(
            "INSERT INTO pg_xj_post_tag (pg_xj_post_id, pg_xj_tag_id, app_id) VALUES ($1, $2, $3)",
            &.{
                .{ .int = post_ids[l.post] },
                .{ .int = tag_ids[l.tag] },
                .{ .int = if (l.post == 0) 1 else 2 },
            },
        );
    }

    tenant = 1;
    {
        var q = client.pg_xj_post.Query();
        defer q.deinit();
        _ = try q.WithEdge("tags");
        const posts = try q.All();
        defer {
            for (posts.items) |*e| zent.codegen.deinitEntity(infos, post_info, e, allocator);
            posts.deinit();
        }
        try testing.expectEqual(@as(usize, 1), posts.items.len);
        try testing.expectEqualStrings("p1", posts.items[0].title);
        const tags = posts.items[0].edges.tags.?;
        try testing.expectEqual(@as(usize, 1), tags.len);
        try testing.expectEqualStrings("t1", tags[0].label);
    }
    tenant = 2;
    {
        var q = client.pg_xj_post.Query();
        defer q.deinit();
        _ = try q.WithEdge("tags");
        const posts = try q.All();
        defer {
            for (posts.items) |*e| zent.codegen.deinitEntity(infos, post_info, e, allocator);
            posts.deinit();
        }
        try testing.expectEqual(@as(usize, 1), posts.items.len);
        try testing.expectEqualStrings("p2", posts.items[0].title);
        try testing.expect(posts.items[0].edges.tags == null);
    }
}

test "Postgres: a scope fragment numbers its placeholders after the head's args" {
    // The combination that was never tested, and was broken: a head that binds
    // its own `$1`, with the scope fragment spliced in after it. Numbering the
    // fragment from `$1` makes both predicates share one parameter — the
    // database accepts it and binds the tenant value to `amount`, so the query
    // returns another tenant's rows without any error. `arg_index` fixes it, and
    // this test asserts the *rows*, not the SQL text.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const OrderBase = schema("PgScopeNumOrder", .{
        .fields = &.{
            field.String("code"),
            field.Int("app_id"),
            field.Float("amount"),
        },
        .mixins = &.{zent.core.mixin.SoftDeleteMixin},
        .soft_delete = true,
    });

    const graph = comptime buildGraph(&.{OrderBase});
    const infos = graph.types;

    _ = try drv.exec("DROP TABLE IF EXISTS pg_scope_num_order CASCADE", &.{});
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_scope_num_order CASCADE", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    var tenant: i64 = 1;
    try Client.UseInterceptor(infos, &client, .{
        .ctx = &tenant,
        .intercept = struct {
            fn f(ctx: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
                const id: *i64 = @ptrCast(@alignCast(ctx.?));
                try view.whereEq("app_id", .{ .int = id.* });
            }
        }.f,
    });

    // Two tenants, the same `amount`, so a mis-bound parameter cannot be told
    // apart by the amount alone — only by which tenant's row comes back.
    for ([_]struct { code: []const u8, app: i64 }{
        .{ .code = "t1-order", .app = 1 },
        .{ .code = "t2-order", .app = 2 },
    }) |seed| {
        var b = try client.pg_scope_num_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("code", seed.code);
        _ = try b.setFieldValue("app_id", seed.app);
        _ = try b.setFieldValue("amount", @as(f64, 100.0));
        var e = try b.Save();
        defer client.pg_scope_num_order.deinitRow(&e);
    }

    // Head binds `$1` (amount), so the fragment must start at `$2`.
    {
        var scope = try zent.scope.forClient(infos, "pg_scope_num_order", &client.pg_scope_num_order, .{ .alias = "o", .arg_index = 2 });
        defer scope.deinit();
        try testing.expectEqualStrings("(\"o\".\"deleted_at\" IS NULL AND \"o\".\"app_id\" = $2)", scope.sql);

        const stmt = try zent.scope.withClause(scope, allocator, "SELECT o.app_id, o.code FROM pg_scope_num_order o WHERE o.amount > $1", true);
        defer allocator.free(stmt);

        // The caller's own arguments first, then the fragment's — PostgreSQL
        // reads them by `$N`, not by position.
        var rows = try drv.query(stmt, &.{ .{ .float = 1.0 }, .{ .int = tenant } });
        defer rows.deinit();
        var seen: usize = 0;
        while (rows.next()) |row| {
            seen += 1;
            try testing.expectEqual(tenant, row.getInt(0).?);
            try testing.expectEqualStrings("t1-order", row.getText(1).?);
        }
        if (rows.nextError()) |err| return err;
        try testing.expectEqual(@as(usize, 1), seen);
    }

    // The other tenant gets its own row, so this is a scope and not a constant.
    tenant = 2;
    {
        var scope = try zent.scope.forClient(infos, "pg_scope_num_order", &client.pg_scope_num_order, .{ .alias = "o", .arg_index = 2 });
        defer scope.deinit();
        const stmt = try zent.scope.withClause(scope, allocator, "SELECT o.app_id FROM pg_scope_num_order o WHERE o.amount > $1", true);
        defer allocator.free(stmt);
        var rows = try drv.query(stmt, &.{ .{ .float = 1.0 }, .{ .int = tenant } });
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqual(@as(i64, 2), row.getInt(0).?);
        try testing.expect(rows.next() == null);
    }
}

test "Postgres: QueryEdge edge traversal uses dialect placeholders and quoting" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const CarBase = schema("PgQtCar", .{
        .fields = &.{field.String("model")},
    });
    const GroupBase = schema("PgQtGroup", .{
        .fields = &.{field.String("name")},
        .mixins = &.{zent.core.mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const UserBase = schema("PgQtUser", .{
        .fields = &.{field.String("name")},
    });
    const Car = struct {
        pub const schema_name = CarBase.schema_name;
        pub const fields = CarBase.fields;
        pub const edges = &.{edge.From("owner", UserBase).Ref("cars")};
        pub const indexes = CarBase.indexes;
        pub const policy = CarBase.policy;
        pub const is_view = CarBase.is_view;
        pub const view_sql = CarBase.view_sql;
        pub const soft_delete = CarBase.soft_delete;
    };
    const Group = struct {
        pub const schema_name = GroupBase.schema_name;
        pub const fields = GroupBase.fields;
        pub const edges = &.{edge.To("users", UserBase)};
        pub const indexes = GroupBase.indexes;
        pub const policy = GroupBase.policy;
        pub const is_view = GroupBase.is_view;
        pub const view_sql = GroupBase.view_sql;
        pub const soft_delete = GroupBase.soft_delete;
    };
    const User = struct {
        pub const schema_name = UserBase.schema_name;
        pub const fields = UserBase.fields;
        pub const edges = &.{ edge.To("cars", CarBase), edge.To("groups", GroupBase) };
        pub const indexes = UserBase.indexes;
        pub const policy = UserBase.policy;
        pub const is_view = UserBase.is_view;
        pub const view_sql = UserBase.view_sql;
        pub const soft_delete = UserBase.soft_delete;
    };

    const graph = comptime buildGraph(&.{ User, Car, Group });
    const infos = graph.types;
    const user_info = infos[0];
    const car_info = infos[1];
    const group_info = infos[2];

    // Junction first: it references both entity tables.
    _ = try drv.exec("DROP TABLE IF EXISTS pg_qt_group_pg_qt_user CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_qt_car CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_qt_group CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_qt_user CASCADE", &.{});
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    // One defer (drops run junction → car → group → user) keeps the cleanup
    // order independent of LIFO defer ordering.
    defer {
        _ = drv.exec("DROP TABLE IF EXISTS pg_qt_group_pg_qt_user CASCADE", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS pg_qt_car CASCADE", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS pg_qt_group CASCADE", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS pg_qt_user CASCADE", &.{}) catch {};
    }

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var g1: i64 = 0;
    var g2: i64 = 0;
    var g3: i64 = 0;
    {
        var b = try client.pg_qt_group.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "g1");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, group_info, &e, allocator);
        g1 = e.id;
    }
    {
        var b = try client.pg_qt_group.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "g2");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, group_info, &e, allocator);
        g2 = e.id;
    }
    {
        var b = try client.pg_qt_group.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "g3");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, group_info, &e, allocator);
        g3 = e.id;
    }

    var alice: i64 = 0;
    {
        var b = try client.pg_qt_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "alice");
        _ = try b.AddEdge("groups", &.{ g1, g2 });
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, user_info, &e, allocator);
        alice = e.id;
    }
    var bob: i64 = 0;
    {
        var b = try client.pg_qt_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "bob");
        _ = try b.AddEdge("groups", &.{g3});
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, user_info, &e, allocator);
        bob = e.id;
    }

    var bob_car: i64 = 0;
    {
        var b = try client.pg_qt_car.Create();
        defer b.deinit();
        _ = try b.setFieldValue("model", "a1");
        _ = try b.setFieldValue("owner_id", alice);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, car_info, &e, allocator);
    }
    {
        var b = try client.pg_qt_car.Create();
        defer b.deinit();
        _ = try b.setFieldValue("model", "a2");
        _ = try b.setFieldValue("owner_id", alice);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, car_info, &e, allocator);
    }
    {
        var b = try client.pg_qt_car.Create();
        defer b.deinit();
        _ = try b.setFieldValue("model", "b1");
        _ = try b.setFieldValue("owner_id", bob);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, car_info, &e, allocator);
        bob_car = e.id;
    }

    // Soft-delete one of alice's groups; the traversal must not surface it.
    {
        var d = client.pg_qt_group.Delete();
        defer d.deinit();
        _ = try d.Where(.{client.pg_qt_group.predicates.idEQ(.{ .int = g2 })});
        try testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    // O2M: alice's two cars.
    {
        var cars = try client.pg_qt_user.QueryEdge("cars", &.{alice});
        defer {
            for (cars.items) |*e| zent.codegen.deinitEntity(infos, car_info, e, allocator);
            cars.deinit();
        }
        try testing.expectEqual(@as(usize, 2), cars.items.len);
        var saw_a1 = false;
        var saw_a2 = false;
        for (cars.items) |c| {
            if (std.mem.eql(u8, c.model, "a1")) saw_a1 = true;
            if (std.mem.eql(u8, c.model, "a2")) saw_a2 = true;
        }
        try testing.expect(saw_a1 and saw_a2);
    }

    // Multi-parent O2M: the IN list spans both users.
    {
        var cars = try client.pg_qt_user.QueryEdge("cars", &.{ alice, bob });
        defer {
            for (cars.items) |*e| zent.codegen.deinitEntity(infos, car_info, e, allocator);
            cars.deinit();
        }
        try testing.expectEqual(@as(usize, 3), cars.items.len);
    }

    // M2M: alice belongs to g1 (g2 is soft-deleted).
    {
        var groups = try client.pg_qt_user.QueryEdge("groups", &.{alice});
        defer {
            for (groups.items) |*e| zent.codegen.deinitEntity(infos, group_info, e, allocator);
            groups.deinit();
        }
        try testing.expectEqual(@as(usize, 1), groups.items.len);
        try testing.expectEqual(g1, groups.items[0].id);
    }

    // M2M: bob belongs to g3.
    {
        var groups = try client.pg_qt_user.QueryEdge("groups", &.{bob});
        defer {
            for (groups.items) |*e| zent.codegen.deinitEntity(infos, group_info, e, allocator);
            groups.deinit();
        }
        try testing.expectEqual(@as(usize, 1), groups.items.len);
        try testing.expectEqual(g3, groups.items[0].id);
    }

    // M2O inverse: car -> owner.
    {
        var owners = try client.pg_qt_car.QueryEdge("owner", &.{bob_car});
        defer {
            for (owners.items) |*e| zent.codegen.deinitEntity(infos, user_info, e, allocator);
            owners.deinit();
        }
        try testing.expectEqual(@as(usize, 1), owners.items.len);
        try testing.expectEqualStrings("bob", owners.items[0].name);
    }

    // Empty parent list short-circuits without touching the database.
    {
        var none = try client.pg_qt_user.QueryEdge("cars", &[_]i64{});
        defer none.deinit();
        try testing.expectEqual(@as(usize, 0), none.items.len);
    }
}

test "Postgres: Update edge writes maintain M2M and O2M associations" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const CarBase = schema("PgEwCar", .{
        .fields = &.{ field.String("model"), field.Int("owner_id").Optional() },
    });
    const GroupBase = schema("PgEwGroup", .{
        .fields = &.{field.String("name")},
    });
    const UserBase = schema("PgEwUser", .{
        .fields = &.{field.String("name")},
    });
    const UserGroup = schema("PgEwUserGroup", .{
        .fields = &.{ field.Int("pg_ew_user_id"), field.Int("pg_ew_group_id") },
        // Explicit through schemas need their own uniqueness guarantee for
        // idempotent `INSERT ... ON CONFLICT DO NOTHING`.
        .indexes = &.{index.Fields(&.{ "pg_ew_user_id", "pg_ew_group_id" }).Unique()},
    });
    const Car = struct {
        pub const schema_name = CarBase.schema_name;
        pub const fields = CarBase.fields;
        pub const edges = &.{edge.From("owner", UserBase).Ref("cars")};
        pub const indexes = CarBase.indexes;
    };
    const Group = struct {
        pub const schema_name = GroupBase.schema_name;
        pub const fields = GroupBase.fields;
        pub const edges = &.{edge.To("users", UserBase).Through(UserGroup)};
        pub const indexes = GroupBase.indexes;
    };
    const User = struct {
        pub const schema_name = UserBase.schema_name;
        pub const fields = UserBase.fields;
        pub const edges = &.{
            edge.To("cars", CarBase),
            edge.To("groups", GroupBase).Through(UserGroup),
        };
        pub const indexes = UserBase.indexes;
    };

    const graph = comptime buildGraph(&.{ User, Car, Group, UserGroup });
    const infos = graph.types;
    const user_info = infos[0];
    const car_info = infos[1];
    const group_info = infos[2];

    _ = try drv.exec("DROP TABLE IF EXISTS pg_ew_user_group CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_ew_car CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_ew_group CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_ew_user CASCADE", &.{});
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer {
        _ = drv.exec("DROP TABLE IF EXISTS pg_ew_user_group CASCADE", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS pg_ew_car CASCADE", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS pg_ew_group CASCADE", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS pg_ew_user CASCADE", &.{}) catch {};
    }

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var uids: [2]i64 = undefined;
    for (&uids, 0..) |*out, i| {
        var b = try client.pg_ew_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", if (i == 0) "u1" else "u2");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, user_info, &e, allocator);
        out.* = e.id;
    }
    var gids: [3]i64 = undefined;
    for (&gids, 0..) |*out, i| {
        var b = try client.pg_ew_group.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", if (i == 0) "g1" else if (i == 1) "g2" else "g3");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, group_info, &e, allocator);
        out.* = e.id;
    }
    var cids: [3]i64 = undefined;
    for (&cids, 0..) |*out, i| {
        var b = try client.pg_ew_car.Create();
        defer b.deinit();
        _ = try b.setFieldValue("model", if (i == 0) "c1" else if (i == 1) "c2" else "c3");
        if (i == 0) {
            _ = try b.setFieldValue("owner_id", uids[0]);
        } else if (i == 1) {
            _ = try b.setFieldValue("owner_id", uids[1]);
        }
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, car_info, &e, allocator);
        out.* = e.id;
    }

    const preds = client.pg_ew_user.predicates;

    // M2M Add is idempotent: applying the same ids twice keeps two rows.
    for (0..2) |_| {
        var u = client.pg_ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u1");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[0] })});
        _ = try u.AddEdgeIDs("groups", &.{ gids[0], gids[1] });
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var groups = try client.pg_ew_user.QueryEdge("groups", &.{uids[0]});
        defer {
            for (groups.items) |*e| zent.codegen.deinitEntity(infos, group_info, e, allocator);
            groups.deinit();
        }
        try testing.expectEqual(@as(usize, 2), groups.items.len);
    }

    // Seed u2 with g3 so we can prove scope isolation.
    {
        var u = client.pg_ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u2");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[1] })});
        _ = try u.AddEdgeIDs("groups", &.{gids[2]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }

    // Remove one association from u1 only.
    {
        var u = client.pg_ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u1");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[0] })});
        _ = try u.RemoveEdgeIDs("groups", &.{gids[0]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var groups = try client.pg_ew_user.QueryEdge("groups", &.{uids[0]});
        defer {
            for (groups.items) |*e| zent.codegen.deinitEntity(infos, group_info, e, allocator);
            groups.deinit();
        }
        try testing.expectEqual(@as(usize, 1), groups.items.len);
        try testing.expectEqual(gids[1], groups.items[0].id);
    }

    // Give u2 g1 too, then Clear u1: u2 must keep both associations.
    {
        var u = client.pg_ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u2");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[1] })});
        _ = try u.AddEdgeIDs("groups", &.{gids[0]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var u = client.pg_ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u1");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[0] })});
        _ = try u.ClearEdge("groups");
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var groups = try client.pg_ew_user.QueryEdge("groups", &.{uids[0]});
        defer {
            for (groups.items) |*e| zent.codegen.deinitEntity(infos, group_info, e, allocator);
            groups.deinit();
        }
        try testing.expectEqual(@as(usize, 0), groups.items.len);
    }
    {
        var groups = try client.pg_ew_user.QueryEdge("groups", &.{uids[1]});
        defer {
            for (groups.items) |*e| zent.codegen.deinitEntity(infos, group_info, e, allocator);
            groups.deinit();
        }
        try testing.expectEqual(@as(usize, 2), groups.items.len);
    }

    // O2M Set: detaches c1 from u1 and attaches c3 to u1.
    {
        var u = client.pg_ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u1");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[0] })});
        _ = try u.SetEdgeIDs("cars", &.{cids[2]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectPgCarOwner(&client, infos, car_info, cids[0], null);
    try expectPgCarOwner(&client, infos, car_info, cids[2], uids[0]);
    try expectPgCarOwner(&client, infos, car_info, cids[1], uids[1]);

    // O2M Clear nulls u1's FK; u2's car is untouched.
    {
        var u = client.pg_ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u1");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[0] })});
        _ = try u.ClearEdge("cars");
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectPgCarOwner(&client, infos, car_info, cids[2], null);
    try expectPgCarOwner(&client, infos, car_info, cids[1], uids[1]);

    // Set with empty ids is replace-with-empty: detach only.
    {
        var u = client.pg_ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u2");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[1] })});
        _ = try u.SetEdgeIDs("cars", &.{});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectPgCarOwner(&client, infos, car_info, cids[1], null);

    // A `From` edge (pg_ew_car.owner) writes its FK column in the UPDATE's own
    // SET clause — no companion `setFieldValue`, no detach statement, and the
    // same predicate scopes it. See Z15.
    {
        var u = client.pg_ew_car.Update();
        defer u.deinit();
        _ = try u.Where(.{client.pg_ew_car.predicates.idEQ(.{ .int = cids[0] })});
        _ = try u.SetEdgeIDs("owner", &.{uids[0]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectPgCarOwner(&client, infos, car_info, cids[0], uids[0]);
    // Re-point, then clear — both are single-column writes.
    {
        var u = client.pg_ew_car.Update();
        defer u.deinit();
        _ = try u.Where(.{client.pg_ew_car.predicates.idEQ(.{ .int = cids[0] })});
        _ = try u.SetEdgeIDs("owner", &.{uids[1]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectPgCarOwner(&client, infos, car_info, cids[0], uids[1]);
    {
        var u = client.pg_ew_car.Update();
        defer u.deinit();
        _ = try u.Where(.{client.pg_ew_car.predicates.idEQ(.{ .int = cids[0] })});
        _ = try u.ClearEdge("owner");
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectPgCarOwner(&client, infos, car_info, cids[0], null);
    // A From edge points at one row: two ids is an argument error.
    {
        var u = client.pg_ew_car.Update();
        defer u.deinit();
        _ = try u.Where(.{client.pg_ew_car.predicates.idEQ(.{ .int = cids[0] })});
        try testing.expectError(error.TooManyEdgeTargets, u.SetEdgeIDs("owner", &.{ uids[0], uids[1] }));
    }
}

fn expectPgCarOwner(
    client: anytype,
    comptime infos: []const zent.codegen.graph.TypeInfo,
    comptime car_info: zent.codegen.graph.TypeInfo,
    car_id: i64,
    expected: ?i64,
) !void {
    var q = client.pg_ew_car.Query();
    defer q.deinit();
    _ = try q.Where(.{client.pg_ew_car.predicates.idEQ(.{ .int = car_id })});
    var car = (try q.First()) orelse return error.NoRow;
    defer zent.codegen.deinitEntity(infos, car_info, &car, std.testing.allocator);
    try std.testing.expectEqual(expected, car.owner_id);
}

test "Postgres: outbox claim is exclusive and requeue re-enables a row" {
    const allocator = testing.allocator;
    const outbox = zent.outbox;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const graph = comptime buildGraph(&.{outbox.OutboxMessage});
    const infos = graph.types;
    const OutboxOps = outbox.Outbox(infos, outbox.info);

    _ = try drv.exec("DROP TABLE IF EXISTS outbox_message", &.{});
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    defer _ = drv.exec("DROP TABLE IF EXISTS outbox_message", &.{}) catch {};

    const client = Client.makeClient(infos, allocator, drv.asDriver());

    const id1 = try OutboxOps.enqueue(client, 1000, .{
        .aggregate_type = "p",
        .aggregate_id = 1,
        .event_type = "a",
        .payload = "{}",
    });
    _ = try OutboxOps.enqueue(client, 2000, .{
        .aggregate_type = "p",
        .aggregate_id = 2,
        .event_type = "b",
        .payload = "{}",
    });

    // First claim flips both rows to processing; a second claim gets none.
    const first = try OutboxOps.claim(allocator, client, 10);
    defer OutboxOps.freeEntries(allocator, first);
    try testing.expectEqual(@as(usize, 2), first.len);

    const second = try OutboxOps.claim(allocator, client, 10);
    defer OutboxOps.freeEntries(allocator, second);
    try testing.expectEqual(@as(usize, 0), second.len);

    // Fresh claims carry a non-NULL claimed_at, so a generous stale threshold
    // reclaims nothing; threshold 0 reclaims every processing row.
    try testing.expectEqual(@as(usize, 0), try OutboxOps.requeueStale(allocator, client, 3600));
    try testing.expectEqual(@as(usize, 2), try OutboxOps.requeueStale(allocator, client, 0));
    const reclaimed = try OutboxOps.claim(allocator, client, 10);
    defer OutboxOps.freeEntries(allocator, reclaimed);
    try testing.expectEqual(@as(usize, 2), reclaimed.len);

    // requeue returns a row to pending so it can be claimed again.
    try OutboxOps.requeue(allocator, client, id1, 1);
    const third = try OutboxOps.claim(allocator, client, 10);
    defer OutboxOps.freeEntries(allocator, third);
    try testing.expectEqual(@as(usize, 1), third.len);
    try testing.expectEqual(id1, third[0].id);
}

test "Postgres: migration lock times out while another session holds it" {
    const allocator = testing.allocator;

    // Two independent sessions: the first holds the advisory lock, the second
    // runs the migrator and must give up after a short timeout.
    var holder = connect(allocator) catch |err| return skipIfNoServer(err);
    defer holder.close();
    var waiter = connect(allocator) catch |err| return skipIfNoServer(err);
    defer waiter.close();

    _ = try holder.exec("SELECT pg_advisory_lock($1)", &.{.{ .int = migrate.advisory_lock_key }});
    defer _ = holder.exec("SELECT pg_advisory_unlock($1)", &.{.{ .int = migrate.advisory_lock_key }}) catch {};

    // The schema is irrelevant: the lock is taken before any introspection
    // or DDL, so the migrator fails without touching the database.
    const LockProbe = schema("PgLockProbe", .{
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{LockProbe});
    const infos = graph.types;

    const res = migrate.migrateSchemaWithOptions(allocator, waiter.asDriver(), infos, .{
        .lock_timeout_ms = 250,
    });
    try testing.expectError(error.MigrationLockTimeout, res);
}

test "Postgres: StorageKey maps field names to distinct column names" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = drv.exec("DROP TABLE IF EXISTS pg_storage_account", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_storage_account", &.{}) catch {};

    const PgStorageAccount = schema("PgStorageAccount", .{
        .table_name = "pg_storage_account",
        .fields = &.{
            field.String("userName").StorageKey("user_name"),
            field.String("emailAddr").StorageKey("email_address"),
            field.Int("loginCount").StorageKey("login_count"),
        },
        .mixins = &.{zent.core.mixin.SoftDeleteMixin},
        .soft_delete = true,
        .indexes = &.{index.Fields(&.{"loginCount"})},
    });
    const graph = comptime buildGraph(&.{PgStorageAccount});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    var client = Client.makeClient(infos, allocator, drv.asDriver());
    const preds = client.pg_storage_account.predicates;

    // DDL created the physical columns, not the Zig field names.
    {
        var rows = try drv.query("SELECT user_name, email_address, login_count FROM pg_storage_account", &.{});
        rows.deinit();
    }
    // The index definition references the mapped column.
    {
        var rows = try drv.query(
            "SELECT indexdef FROM pg_indexes WHERE tablename = 'pg_storage_account'",
            &.{},
        );
        defer rows.deinit();
        var found_mapped = false;
        while (rows.next()) |row| {
            const ddl = row.getText(0) orelse continue;
            if (std.mem.indexOf(u8, ddl, "login_count") != null) found_mapped = true;
            try testing.expect(std.mem.indexOf(u8, ddl, "loginCount") == null);
        }
        if (rows.nextError()) |err| return err;
        try testing.expect(found_mapped);
    }

    var b1 = try client.pg_storage_account.Create();
    defer b1.deinit();
    _ = try b1.setFieldValue("userName", "alice");
    _ = try b1.setFieldValue("emailAddr", "alice@example.com");
    _ = try b1.setFieldValue("loginCount", @as(i64, 3));
    var a1 = try b1.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &a1, allocator);

    var b2 = try client.pg_storage_account.Create();
    defer b2.deinit();
    _ = try b2.setFieldValue("userName", "bob");
    _ = try b2.setFieldValue("emailAddr", "bob@example.com");
    _ = try b2.setFieldValue("loginCount", @as(i64, 7));
    var a2 = try b2.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &a2, allocator);

    {
        var rows = try drv.query(
            "SELECT user_name, email_address, login_count FROM pg_storage_account WHERE user_name = $1",
            &.{.{ .string = "alice" }},
        );
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("alice", row.getText(0).?);
        try testing.expectEqualStrings("alice@example.com", row.getText(1).?);
        try testing.expectEqual(@as(i64, 3), row.getInt(2).?);
    }

    {
        var q = client.pg_storage_account.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.idEQ(.{ .int = a1.id })});
        var found = try q.All();
        defer {
            for (found.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            found.deinit();
        }
        try testing.expectEqual(@as(usize, 1), found.items.len);
        try testing.expectEqualStrings("alice", found.items[0].userName);
        try testing.expectEqual(@as(i64, 3), found.items[0].loginCount);
    }

    {
        var q = client.pg_storage_account.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.emailAddrEQ(.{ .string = "bob@example.com" })});
        var found = try q.All();
        defer {
            for (found.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            found.deinit();
        }
        try testing.expectEqual(@as(usize, 1), found.items.len);
        try testing.expectEqualStrings("bob", found.items[0].userName);
    }

    {
        var q = client.pg_storage_account.Query();
        defer q.deinit();
        _ = try q.OrderBy(&.{sql.OrderAsc("userName")});
        var found = try q.All();
        defer {
            for (found.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            found.deinit();
        }
        try testing.expectEqual(@as(usize, 2), found.items.len);
        try testing.expectEqualStrings("alice", found.items[0].userName);
        try testing.expectEqualStrings("bob", found.items[1].userName);
    }

    {
        var q = client.pg_storage_account.Query();
        defer q.deinit();
        _ = q.Select(&.{"userName"});
        _ = try q.Where(.{preds.userNameEQ(.{ .string = "alice" })});
        var found = try q.All();
        defer {
            for (found.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            found.deinit();
        }
        try testing.expectEqual(@as(usize, 1), found.items.len);
        try testing.expectEqualStrings("alice", found.items[0].userName);
    }

    {
        var u = client.pg_storage_account.Update();
        defer u.deinit();
        _ = try u.setFieldValue("emailAddr", "alice2@example.com");
        _ = try u.Where(.{preds.userNameEQ(.{ .string = "alice" })});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var q = client.pg_storage_account.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.emailAddrEQ(.{ .string = "alice2@example.com" })});
        var found = try q.All();
        defer {
            for (found.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            found.deinit();
        }
        try testing.expectEqual(@as(usize, 1), found.items.len);
    }

    {
        var d = client.pg_storage_account.Delete();
        defer d.deinit();
        _ = try d.Where(.{preds.userNameEQ(.{ .string = "bob" })});
        try testing.expectEqual(@as(usize, 1), try d.Exec());
    }
    {
        var q = client.pg_storage_account.Query();
        defer q.deinit();
        var found = try q.All();
        defer {
            for (found.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            found.deinit();
        }
        try testing.expectEqual(@as(usize, 1), found.items.len);
        try testing.expectEqualStrings("alice", found.items[0].userName);
    }

    {
        var d = client.pg_storage_account.Delete();
        defer d.deinit();
        _ = try d.Where(.{preds.userNameEQ(.{ .string = "alice" })});
        try testing.expectEqual(@as(usize, 1), try d.ForceExec());
    }
}

test "Postgres: queryTargetsByValue traverses UUID-keyed parents" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // `field.UUID` types the FK column as a native PostgreSQL UUID, while the
    // driver binds textual parameters. Raw DDL is used here only to pin the
    // exact column type for this parameter-typing test; the DDL the library
    // generates for a UUID primary key is covered by the createAllTables test
    // below.
    const ItemBase = schema("PgUqvItem", .{
        .fields = &.{ field.String("model"), field.UUID("pg_uqv_user_id") },
    });
    const UserBase = schema("PgUqvUser", .{
        .fields = &.{ field.UUID("id"), field.String("name") },
        .edges = &.{edge.To("items", ItemBase).Field("pg_uqv_user_id")},
    });
    const infos = comptime buildGraph(&.{ UserBase, ItemBase }).types;
    const user_info = infos[0];
    const item_info = infos[1];

    _ = try drv.exec("DROP TABLE IF EXISTS pg_uqv_item CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_uqv_user CASCADE", &.{});
    defer {
        _ = drv.exec("DROP TABLE IF EXISTS pg_uqv_item CASCADE", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS pg_uqv_user CASCADE", &.{}) catch {};
    }
    _ = try drv.exec("CREATE TABLE pg_uqv_user (id UUID PRIMARY KEY, name TEXT NOT NULL)", &.{});
    _ = try drv.exec("CREATE TABLE pg_uqv_item (id SERIAL PRIMARY KEY, model TEXT NOT NULL, pg_uqv_user_id UUID NOT NULL)", &.{});

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    const alice_id = "01920000-0000-7000-8000-000000000001";
    const bob_id = "01920000-0000-7000-8000-000000000002";
    const users = [_][]const u8{ alice_id, bob_id };
    for (users, 0..) |uid, i| {
        var b = try client.pg_uqv_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("id", uid);
        _ = try b.setFieldValue("name", if (i == 0) "alice" else "bob");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, user_info, &e, allocator);
    }

    const items = [_][2][]const u8{
        .{ alice_id, "a1" },
        .{ alice_id, "a2" },
        .{ bob_id, "b1" },
    };
    for (items) |item| {
        var b = try client.pg_uqv_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("pg_uqv_user_id", item[0]);
        _ = try b.setFieldValue("model", item[1]);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, item_info, &e, allocator);
    }

    // `WHERE pg_uqv_user_id IN ($1)` binds $1 as text against a native UUID
    // column: PostgreSQL infers the parameter type from the comparison, so no
    // explicit `::uuid` cast is needed.
    {
        var rows = try Client.queryTargetsByValueUnscoped(infos, "PgUqvUser", "items", &.{.{ .string = alice_id }}, allocator, drv.asDriver());
        defer {
            for (rows.items) |*r| zent.codegen.deinitEntity(infos, item_info, r, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 2), rows.items.len);
    }
    {
        var rows = try Client.queryTargetsByValueUnscoped(infos, "PgUqvUser", "items", &.{
            .{ .string = alice_id },
            .{ .string = bob_id },
        }, allocator, drv.asDriver());
        defer {
            for (rows.items) |*r| zent.codegen.deinitEntity(infos, item_info, r, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 3), rows.items.len);
    }
}

test "Postgres: createAllTables keeps a UUID primary key typed as UUID" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // DDL comes from the library rather than raw SQL: the auto-increment
    // rewrite used to mark every id column as auto-increment, which turned a
    // UUID primary key into SERIAL on PostgreSQL and into an unindexable TEXT
    // key on MySQL. This asserts the generated type, then round-trips a row
    // through the generated client to prove the column is usable.
    const DocBase = schema("PgUuidDoc", .{
        .fields = &.{ field.UUID("id"), field.String("title") },
    });
    const infos = comptime buildGraph(&.{DocBase}).types;
    const doc_info = infos[0];

    _ = try drv.exec("DROP TABLE IF EXISTS pg_uuid_doc CASCADE", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_uuid_doc CASCADE", &.{}) catch {};

    try Client.createAllTables(allocator, infos, drv.asDriver());

    {
        var rows = try drv.query(
            "SELECT data_type FROM information_schema.columns " ++
                "WHERE table_name = 'pg_uuid_doc' AND column_name = 'id'",
            &.{},
        );
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("uuid", row.getText(0).?);
    }

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    var b = try client.pg_uuid_doc.Create();
    defer b.deinit();
    _ = try b.setFieldValue("id", "01920000-0000-7000-8000-0000000000f1");
    _ = try b.setFieldValue("title", "t");
    var saved = try b.Save();
    defer zent.codegen.deinitEntity(infos, doc_info, &saved, allocator);
    try testing.expectEqualStrings("01920000-0000-7000-8000-0000000000f1", saved.id);
}

test "Postgres: the caller's arena is the only release for AllIn/FirstIn/SaveIn/queryRowsIn" {
    // PostgreSQL counterpart of the SQLite case: one arena owns the page — the
    // row slice, the strings, the JSONB payload and the eager-loaded edge —
    // so `arena.deinit()` is the entire teardown. The ownership assertion is
    // the leak check at the end of the test: `std.testing.allocator` backs
    // both the client and the arena, so a byte the arena claims but that the
    // client allocator actually allocated is reported as a leak.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const Settings = struct { theme: []const u8 };

    const ArenaChildBase = schema("PgArenaChildRow", .{
        .fields = &.{ field.Int("parent_id"), field.String("name") },
    });
    const ArenaParentBase = schema("PgArenaParentRow", .{
        .fields = &.{ field.String("name"), field.JSON("settings", Settings) },
        .edges = &.{edge.To("children", ArenaChildBase).Field("parent_id")},
    });

    const graph = comptime buildGraph(&.{ ArenaParentBase, ArenaChildBase });
    const infos = graph.types;
    _ = try drv.exec("DROP TABLE IF EXISTS pg_arena_child_row CASCADE", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_arena_parent_row CASCADE", &.{});
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_arena_child_row CASCADE", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_arena_parent_row CASCADE", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var parent_id: i64 = 0;
    {
        var b = try client.pg_arena_parent_row.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "parent");
        _ = try b.setFieldValue("settings", Settings{ .theme = "dark" });
        const e = try b.SaveIn(&arena);
        try testing.expectEqualStrings("parent", e.name);
        try testing.expectEqualStrings("dark", e.settings.theme);
        parent_id = e.id;
    }
    {
        var b = try client.pg_arena_child_row.Create();
        defer b.deinit();
        _ = try b.setFieldValue("parent_id", parent_id);
        _ = try b.setFieldValue("name", "child");
        const e = try b.SaveIn(&arena);
        try testing.expectEqualStrings("child", e.name);
    }

    {
        var q = client.pg_arena_parent_row.Query();
        defer q.deinit();
        _ = try q.WithEdge("children");
        const page = try q.AllIn(&arena);
        try testing.expectEqual(@as(usize, 1), page.len);
        try testing.expectEqualStrings("parent", page[0].name);
        try testing.expectEqualStrings("dark", page[0].settings.theme);
        const children = page[0].edges.children.?;
        try testing.expectEqual(@as(usize, 1), children.len);
        try testing.expectEqualStrings("child", children[0].name);
    }

    {
        var q = client.pg_arena_child_row.Query();
        defer q.deinit();
        const one = try q.FirstIn(&arena);
        try testing.expect(one != null);
        try testing.expectEqualStrings("child", one.?.name);
    }

    {
        const Row = struct { id: i64, name: []const u8 };
        const rows = try zent.crud_helpers.queryRowsIn(Row, drv.asDriver(), "SELECT id, name FROM pg_arena_parent_row ORDER BY id", &.{}, &arena, struct {
            fn f(a: std.mem.Allocator, row: zent.sql_driver.Row) !Row {
                return .{ .id = row.getInt(0) orelse 0, .name = try a.dupe(u8, row.getText(1) orelse "") };
            }
        }.f);
        try testing.expectEqual(@as(usize, 1), rows.len);
        try testing.expectEqualStrings("parent", rows[0].name);
    }
}

test "Postgres: getExistingIndexes reads plain key columns and skips the rest" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS zent_idx_probe CASCADE", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_idx_probe CASCADE", &.{}) catch {};
    _ = try drv.exec(
        "CREATE TABLE zent_idx_probe (id BIGINT PRIMARY KEY, a TEXT NOT NULL, b TEXT, payload JSONB)",
        &.{},
    );
    _ = try drv.exec("CREATE UNIQUE INDEX idx_zent_inspect_ab ON zent_idx_probe (a, b)", &.{});
    _ = try drv.exec("CREATE INDEX idx_zent_inspect_b ON zent_idx_probe (b)", &.{});
    // Four shapes whose key list is not a plain column list, and which must
    // therefore never be compared against a declared index.
    _ = try drv.exec("CREATE INDEX idx_zent_inspect_expr ON zent_idx_probe (lower(a))", &.{});
    _ = try drv.exec("CREATE INDEX idx_zent_inspect_partial ON zent_idx_probe (b) WHERE b IS NOT NULL", &.{});
    _ = try drv.exec("CREATE INDEX idx_zent_inspect_gin ON zent_idx_probe USING gin (payload)", &.{});
    _ = try drv.exec("CREATE INDEX idx_zent_inspect_include ON zent_idx_probe (a) INCLUDE (b)", &.{});

    var indexes = try migrate.getExistingIndexes(allocator, drv.asDriver(), "zent_idx_probe");
    defer migrate.freeExistingIndexes(allocator, &indexes);

    var composite: ?migrate.ExistingIndex = null;
    for (indexes.items) |i| {
        if (std.mem.eql(u8, i.name, "idx_zent_inspect_ab")) composite = i;
    }
    try testing.expect(composite != null);
    try testing.expect(composite.?.unique);
    try testing.expect(composite.?.columns_comparable);
    try testing.expectEqual(@as(usize, 2), composite.?.columns.len);
    try testing.expectEqualStrings("a", composite.?.columns[0]);
    try testing.expectEqualStrings("b", composite.?.columns[1]);

    for ([_][]const u8{
        "idx_zent_inspect_expr",
        "idx_zent_inspect_partial",
        "idx_zent_inspect_gin",
        "idx_zent_inspect_include",
    }) |unreadable| {
        var found: ?migrate.ExistingIndex = null;
        for (indexes.items) |i| {
            if (std.mem.eql(u8, i.name, unreadable)) found = i;
        }
        try testing.expect(found != null);
        try testing.expect(!found.?.columns_comparable);
    }
}

test "Postgres: introspection binds the table name instead of interpolating it" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // The name carries the quote that would close a string literal. Pasted
    // into `WHERE table_name = '…'` the predicate becomes `'zent_we'ird'` and
    // the statement does not parse — which is the injection shape, whether or
    // not a schema can be talked into carrying it. Both queries bind it ($1).
    const weird = "zent_we'ird_probe";
    _ = try drv.exec("DROP TABLE IF EXISTS \"zent_we'ird_probe\" CASCADE", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS \"zent_we'ird_probe\" CASCADE", &.{}) catch {};
    _ = try drv.exec(
        "CREATE TABLE \"zent_we'ird_probe\" (id BIGINT PRIMARY KEY, email TEXT NOT NULL)",
        &.{},
    );
    _ = try drv.exec("CREATE UNIQUE INDEX idx_zent_weird_email ON \"zent_we'ird_probe\" (email)", &.{});

    var cols = try migrate.getExistingColumns(allocator, drv.asDriver(), weird);
    defer migrate.freeExistingColumns(allocator, &cols);
    try testing.expectEqual(@as(usize, 2), cols.items.len);
    var saw_id = false;
    var saw_email = false;
    for (cols.items) |c| {
        if (std.mem.eql(u8, c.name, "id")) saw_id = true;
        if (std.mem.eql(u8, c.name, "email")) saw_email = true;
    }
    try testing.expect(saw_id and saw_email);

    var indexes = try migrate.getExistingIndexes(allocator, drv.asDriver(), weird);
    defer migrate.freeExistingIndexes(allocator, &indexes);

    var found: ?migrate.ExistingIndex = null;
    for (indexes.items) |i| {
        if (std.mem.eql(u8, i.name, "idx_zent_weird_email")) found = i;
    }
    try testing.expect(found != null);
    try testing.expect(found.?.unique);
    try testing.expect(found.?.columns_comparable);
    try testing.expectEqualStrings("email", found.?.columns[0]);
}

test "Postgres: checkSchema reports a UNIQUE column and a foreign key the database lacks" {
    // The two silent gaps this covers: a `Unique()` field is inlined into
    // CREATE TABLE and is not one of `info.indexes`, so nothing compared it;
    // and a foreign key the edge generates is never added to a table that
    // already exists (`migrateSchema` does not ALTER TABLE ADD CONSTRAINT), so
    // the application's "the database rejects orphans" was an assumption.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const PgDriftOwner = schema("PgDriftOwner", .{ .fields = &.{field.String("name")} });

    // Leftovers from an interrupted run, and the child dropped before its
    // parent (the defers run in reverse, so these two are registered owner
    // first): a foreign key makes the parent's own DROP TABLE fail.
    _ = try drv.exec("DROP TABLE IF EXISTS pg_drift_car", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_drift_owner CASCADE", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_drift_owner CASCADE", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_drift_car", &.{}) catch {};

    // The table as it was built: no UNIQUE on `vin`, and no edge yet. Building
    // it with `migrateSchema` is what keeps the columns themselves out of the
    // report — this test is about the two constraints.
    const PgDriftCarBefore = schema("PgDriftCar", .{
        .fields = &.{ field.String("model"), field.String("vin") },
    });
    const before_graph = comptime buildGraph(&.{ PgDriftOwner, PgDriftCarBefore });
    try migrate.migrateSchema(allocator, drv.asDriver(), before_graph.types);

    // The schema as it is now.
    const PgDriftCarAfter = schema("PgDriftCar", .{
        .fields = &.{ field.String("model"), field.String("vin").Unique() },
        .edges = &.{edge.From("owner", PgDriftOwner)},
    });
    const after_graph = comptime buildGraph(&.{ PgDriftOwner, PgDriftCarAfter });
    const infos = after_graph.types;

    // The edge's column exists (added out of band, matching type and
    // nullability), the constraint does not.
    _ = try drv.exec("ALTER TABLE pg_drift_car ADD COLUMN owner_id INTEGER", &.{});

    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);

        var unique_drift: ?migrate.SchemaDrift = null;
        var fk_drift: ?migrate.SchemaDrift = null;
        for (drifts) |d| {
            try testing.expectEqualStrings("pg_drift_car", d.table);
            if (d.kind == .unique_constraint) unique_drift = d;
            if (d.kind == .missing_foreign_key) fk_drift = d;
        }
        try testing.expectEqual(@as(usize, 2), drifts.len);
        try testing.expect(unique_drift != null);
        try testing.expectEqualStrings("vin", unique_drift.?.column);
        try testing.expect(fk_drift != null);
        try testing.expectEqualStrings("owner_id", fk_drift.?.column);
        try testing.expectEqualStrings(
            "schema declares FOREIGN KEY (owner_id) REFERENCES pg_drift_owner (id), database has none",
            fk_drift.?.index_detail,
        );
        // Neither is a broken read: the database accepts a duplicate `vin` and
        // an orphan `owner_id`, and returns every row it returned before.
        try testing.expect(!unique_drift.?.breaksReads());
        try testing.expect(!fk_drift.?.breaksReads());
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .read_breaking_only);
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .any));
    }

    // Both constraints, in the shapes the schema declares: silence. The foreign
    // key is compared by shape, so the name PostgreSQL invents is irrelevant.
    _ = try drv.exec("CREATE UNIQUE INDEX idx_pg_drift_car_vin ON pg_drift_car (vin)", &.{});
    _ = try drv.exec(
        "ALTER TABLE pg_drift_car ADD CONSTRAINT pg_drift_car_owner_fk FOREIGN KEY (owner_id) REFERENCES pg_drift_owner (id)",
        &.{},
    );

    const agreeing = try migrate.checkSchema(allocator, drv.asDriver(), infos);
    defer migrate.freeSchemaDrift(allocator, agreeing);
    try testing.expectEqual(@as(usize, 0), agreeing.len);

    // `getExistingForeignKeys` read that constraint back: the columns, in
    // constraint order, and the table they point at.
    var keys = try migrate.getExistingForeignKeys(allocator, drv.asDriver(), "pg_drift_car");
    defer migrate.freeExistingForeignKeys(allocator, &keys);
    try testing.expectEqual(@as(usize, 1), keys.items.len);
    try testing.expectEqualStrings("owner_id", keys.items[0].columns[0]);
    try testing.expectEqualStrings("pg_drift_owner", keys.items[0].ref_table);
    try testing.expect(keys.items[0].ref_columns_comparable);
    try testing.expectEqualStrings("id", keys.items[0].ref_columns[0]);

    // The table name is bound, and a table that does not exist is an empty
    // answer rather than an error.
    var absent = try migrate.getExistingForeignKeys(allocator, drv.asDriver(), "pg_drift_absent");
    defer migrate.freeExistingForeignKeys(allocator, &absent);
    try testing.expectEqual(@as(usize, 0), absent.items.len);
}

/// Rows in the migration history. Read through the driver rather than an
/// exported helper: the assertion every case below makes is "this run advanced
/// the schema version by nothing", and the table is the record that answers it.
fn pgHistoryCount(drv: *PostgresDriver) !i64 {
    var rows = try drv.query("SELECT COUNT(*) FROM zent_schema_migrations", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return 0;
    return row.getInt(0) orelse 0;
}

/// The foreign keys `checkSchema` would read for `table`, straight from
/// `pg_constraint`.
fn pgForeignKeyCount(drv: *PostgresDriver, table: []const u8) !i64 {
    var rows = try drv.query(
        "SELECT COUNT(*) FROM pg_constraint WHERE conrelid = $1::regclass AND contype = 'f'",
        &.{.{ .string = table }},
    );
    defer rows.deinit();
    const row = rows.next() orelse return 0;
    return row.getInt(0) orelse 0;
}

test "Postgres: add_missing_foreign_keys defaults to report-only, and plans no ALTER" {
    // The Z31 residual: a `FOREIGN KEY` is inline in `CREATE TABLE`, so a table
    // created before the edge existed keeps accepting orphans and only
    // `checkSchema` says so. `MigrateOptions.add_missing_foreign_keys` is the
    // repair; this case pins that the default repairs nothing — the drift is the
    // report it always was, no DDL is planned, and no history row moves.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const PgFkOwner = schema("PgFkOwner", .{ .fields = &.{field.String("name")} });

    // Leftovers from an interrupted run, and the child dropped before its parent
    // (the defers run in reverse): a foreign key makes the parent's own DROP
    // TABLE fail.
    _ = try drv.exec("DROP TABLE IF EXISTS pg_fk_car", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_fk_owner CASCADE", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_fk_owner CASCADE", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_fk_car", &.{}) catch {};

    // The table as it was built: no edge yet, so no foreign key.
    const PgFkCarBefore = schema("PgFkCar", .{
        .fields = &.{ field.String("model"), field.String("vin") },
    });
    const before_graph = comptime buildGraph(&.{ PgFkOwner, PgFkCarBefore });
    try migrate.migrateSchema(allocator, drv.asDriver(), before_graph.types);

    // The schema as it is now.
    const PgFkCar = schema("PgFkCar", .{
        .fields = &.{ field.String("model"), field.String("vin") },
        .edges = &.{edge.From("owner", PgFkOwner)},
    });
    const graph = comptime buildGraph(&.{ PgFkOwner, PgFkCar });
    const infos = graph.types;

    // The edge's column exists out of band (its absence would be a
    // `missing_column`, not the constraint this case is about); the key does not.
    _ = try drv.exec("ALTER TABLE pg_fk_car ADD COLUMN owner_id INTEGER", &.{});

    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 1), drifts.len);
        try testing.expectEqual(migrate.SchemaDrift.Kind.missing_foreign_key, drifts[0].kind);
        try testing.expectEqualStrings("owner_id", drifts[0].column);
        // The classification is unchanged: still a write-only difference, so
        // `read_breaking_only` stays green and `any` is the gate that fails.
        try testing.expect(!drifts[0].breaksReads());
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .read_breaking_only);
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .any));
    }

    // The plan the default produces, read off the planner (the shared diff, not
    // a second opinion): nothing that adds a constraint.
    var plan = try migrate.planMigrateStatements(allocator, drv.asDriver(), infos, .{}, &.{});
    defer migrate.freePlannedStatements(allocator, &plan);
    for (plan.items) |st| {
        try testing.expect(std.mem.indexOf(u8, st.sql, "ADD CONSTRAINT") == null);
        try testing.expect(std.mem.indexOf(u8, st.sql, "VALIDATE CONSTRAINT") == null);
    }

    // And the real run is a no-op: no new history, still no key.
    try testing.expectEqual(@as(i64, 0), try pgForeignKeyCount(&drv, "pg_fk_car"));
    const history_before = try pgHistoryCount(&drv);
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    try testing.expectEqual(history_before, try pgHistoryCount(&drv));
    try testing.expectEqual(@as(i64, 0), try pgForeignKeyCount(&drv, "pg_fk_car"));
}

test "Postgres: add_missing_foreign_keys adds a validated key, then plans nothing" {
    // The opted-in half: the constraint is created under the deterministic name
    // `fk_<table>_<column>`, `NOT VALID` + `VALIDATE` complete it, `checkSchema`
    // reads it back by shape, and a second run plans no ALTER at all.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const PgFkAddOwner = schema("PgFkAddOwner", .{ .fields = &.{field.String("name")} });

    _ = try drv.exec("DROP TABLE IF EXISTS pg_fk_add_car", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_fk_add_owner CASCADE", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_fk_add_owner CASCADE", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_fk_add_car", &.{}) catch {};

    const PgFkAddCarBefore = schema("PgFkAddCar", .{
        .fields = &.{ field.String("model"), field.String("vin") },
    });
    const before_graph = comptime buildGraph(&.{ PgFkAddOwner, PgFkAddCarBefore });
    try migrate.migrateSchema(allocator, drv.asDriver(), before_graph.types);

    const PgFkAddCar = schema("PgFkAddCar", .{
        .fields = &.{ field.String("model"), field.String("vin") },
        .edges = &.{edge.From("owner", PgFkAddOwner)},
    });
    const graph = comptime buildGraph(&.{ PgFkAddOwner, PgFkAddCar });
    const infos = graph.types;

    _ = try drv.exec("ALTER TABLE pg_fk_add_car ADD COLUMN owner_id INTEGER", &.{});

    // The plan, before anything runs: the pair PostgreSQL needs — the add is
    // `NOT VALID` (a catalog update under a short lock; the rows already in the
    // table are not scanned) and the validation is the second statement, so a
    // violating row fails there and names the constraint. The name is the
    // derived `fk_<table>_<column>`; the comparison downstream is by shape, so
    // this name is only the one this layer wrote.
    const opts = migrate.MigrateOptions{ .add_missing_foreign_keys = true };
    const expected_add = "ADD CONSTRAINT \"fk_pg_fk_add_car_owner_id\" FOREIGN KEY (\"owner_id\") REFERENCES \"pg_fk_add_owner\" (\"id\")";
    const expected_validate = "VALIDATE CONSTRAINT \"fk_pg_fk_add_car_owner_id\"";
    var plan = try migrate.planMigrateStatements(allocator, drv.asDriver(), infos, opts, &.{});
    defer migrate.freePlannedStatements(allocator, &plan);
    {
        var added = false;
        var validated = false;
        for (plan.items) |st| {
            if (std.mem.indexOf(u8, st.sql, expected_add) != null) {
                added = true;
                try testing.expect(std.mem.indexOf(u8, st.sql, "NOT VALID") != null);
            }
            if (std.mem.indexOf(u8, st.sql, expected_validate) != null) validated = true;
        }
        try testing.expect(added);
        try testing.expect(validated);
    }

    try migrate.migrateSchemaWithOptions(allocator, drv.asDriver(), infos, opts);

    // It exists under that name, and `VALIDATE` ran: `convalidated` is true.
    {
        var rows = try drv.query(
            "SELECT conname, convalidated FROM pg_constraint WHERE conrelid = 'pg_fk_add_car'::regclass AND contype = 'f'",
            &.{},
        );
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("fk_pg_fk_add_car_owner_id", row.getText(0).?);
        // `VALIDATE` ran: `convalidated` is true, which is the `NOT VALID` half
        // actually being finished rather than left half-done.
        try testing.expect(row.getBool(1).?);
        try testing.expect(rows.next() == null);
    }

    // `checkSchema` agrees — by shape, so the name PostgreSQL would have
    // invented is irrelevant.
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 0), drifts.len);
    }

    // Idempotent: a second plan carries no constraint statement (the shape
    // comparison `foreignKeyPresent` sees the key it just added) …
    var plan2 = try migrate.planMigrateStatements(allocator, drv.asDriver(), infos, opts, &.{});
    defer migrate.freePlannedStatements(allocator, &plan2);
    for (plan2.items) |st| {
        try testing.expect(std.mem.indexOf(u8, st.sql, "ADD CONSTRAINT") == null);
        try testing.expect(std.mem.indexOf(u8, st.sql, "VALIDATE CONSTRAINT") == null);
    }

    // … and the second real run advances nothing and leaves exactly one key.
    const history_before = try pgHistoryCount(&drv);
    try migrate.migrateSchemaWithOptions(allocator, drv.asDriver(), infos, opts);
    try testing.expectEqual(history_before, try pgHistoryCount(&drv));
    try testing.expectEqual(@as(i64, 1), try pgForeignKeyCount(&drv, "pg_fk_add_car"));
}

test "Postgres: add_missing_foreign_keys fails loudly on an orphan and advances nothing" {
    // The reason the option is opt-in: the rows already in the table are the
    // caller's decision. A dangling reference must make the migration fail — the
    // `NOT VALID` add goes through, the `VALIDATE` scan is what refuses — and the
    // failure must not leave a half-added constraint or a recorded version
    // behind.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const PgFkBadOwner = schema("PgFkBadOwner", .{ .fields = &.{field.String("name")} });

    _ = try drv.exec("DROP TABLE IF EXISTS pg_fk_bad_car", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS pg_fk_bad_owner CASCADE", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_fk_bad_owner CASCADE", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_fk_bad_car", &.{}) catch {};

    const PgFkBadCarBefore = schema("PgFkBadCar", .{
        .fields = &.{ field.String("model"), field.String("vin") },
    });
    const before_graph = comptime buildGraph(&.{ PgFkBadOwner, PgFkBadCarBefore });
    try migrate.migrateSchema(allocator, drv.asDriver(), before_graph.types);

    const PgFkBadCar = schema("PgFkBadCar", .{
        .fields = &.{ field.String("model"), field.String("vin") },
        .edges = &.{edge.From("owner", PgFkBadOwner)},
    });
    const graph = comptime buildGraph(&.{ PgFkBadOwner, PgFkBadCar });
    const infos = graph.types;

    _ = try drv.exec("ALTER TABLE pg_fk_bad_car ADD COLUMN owner_id INTEGER", &.{});
    // The row the key must refuse: `model` and `vin` are both declared NOT NULL
    // without a default, so they carry values; `owner_id` names nobody.
    _ = try drv.exec(
        "INSERT INTO pg_fk_bad_car (model, vin, owner_id) VALUES ('orphan', 'vin-orphan', 999999)",
        &.{},
    );

    const opts = migrate.MigrateOptions{ .add_missing_foreign_keys = true };

    // The plan is the same pair as the success case, and the second statement —
    // the one that fails — names the constraint the error will name
    // (`fk_pg_fk_bad_car_owner_id`; PostgreSQL's 23503 message reads
    // `violates foreign key constraint "…"`).
    var plan = try migrate.planMigrateStatements(allocator, drv.asDriver(), infos, opts, &.{});
    defer migrate.freePlannedStatements(allocator, &plan);
    {
        var validated: ?[]const u8 = null;
        for (plan.items) |st| {
            if (std.mem.indexOf(u8, st.sql, "VALIDATE CONSTRAINT \"fk_pg_fk_bad_car_owner_id\"") != null) validated = st.sql;
        }
        try testing.expect(validated != null);
    }

    try testing.expectEqual(@as(i64, 0), try pgForeignKeyCount(&drv, "pg_fk_bad_car"));
    const history_before = try pgHistoryCount(&drv);

    try testing.expectError(
        error.ForeignKeyViolation,
        migrate.migrateSchemaWithOptions(allocator, drv.asDriver(), infos, opts),
    );

    // Both statements were in the migration's one transaction, so the failed
    // `VALIDATE` rolled the `NOT VALID` add back with it: no key, no history
    // row, no version advanced.
    try testing.expectEqual(@as(i64, 0), try pgForeignKeyCount(&drv, "pg_fk_bad_car"));
    try testing.expectEqual(history_before, try pgHistoryCount(&drv));

    // And the drift is still the report it was, for the next attempt.
    const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
    defer migrate.freeSchemaDrift(allocator, drifts);
    try testing.expectEqual(@as(usize, 1), drifts.len);
    try testing.expectEqual(migrate.SchemaDrift.Kind.missing_foreign_key, drifts[0].kind);
}

test "Postgres: checkSchema reports a view the database does not have, and getExistingViews reads one it does" {
    // Views were the one declared shape `checkSchema` never looked at. The
    // failure that let through: the view is declared, `migrateSchema` records
    // `create_view`, the view is later dropped out of band — and nothing
    // re-checked it, so `SELECT … FROM the view` errored while `assertSchema`
    // stayed green.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // Leftovers from an interrupted run. The view is dropped first: a table
    // cannot be dropped while a view still selects from it.
    _ = try drv.exec("DROP VIEW IF EXISTS zent_vw_pg_probe", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS zent_vw_pg_base", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_vw_pg_base", &.{}) catch {};
    defer _ = drv.exec("DROP VIEW IF EXISTS zent_vw_pg_probe", &.{}) catch {};

    const ZentVwPgBase = schema("ZentVwPgBase", .{ .fields = &.{field.String("name")} });
    const ZentVwPgProbe = schema("ZentVwPgProbe", .{
        .view = true,
        .view_sql = "SELECT id, name FROM zent_vw_pg_base",
        .fields = &.{field.String("name")},
    });

    // Both the base table and the view go through the real migration path. This
    // is the assertion that proves the fix: `createViewSQLAlloc` used to emit
    // `CREATE VIEW IF NOT EXISTS`, which PostgreSQL rejects outright (42601,
    // `syntax error at or near "NOT"`) — so a schema declaring a view could not
    // be migrated on PostgreSQL at all. It now emits `CREATE OR REPLACE VIEW`
    // for every dialect but SQLite, and this call fails if that regresses.
    const graph = comptime buildGraph(&.{ ZentVwPgBase, ZentVwPgProbe });
    const infos = graph.types;
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    // The view is a relation `checkSchema` can see, on both gates.
    {
        const agreeing = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, agreeing);
        try testing.expectEqual(@as(usize, 0), agreeing.len);
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .any);

        var views = try migrate.getExistingViews(allocator, drv.asDriver(), "zent_vw_pg_probe");
        defer migrate.freeExistingViews(allocator, &views);
        try testing.expectEqual(@as(usize, 1), views.items.len);
        try testing.expectEqualStrings("zent_vw_pg_probe", views.items[0].name);
        // PostgreSQL stores a **rewritten** query in `pg_views.definition`
        // (casts, added parentheses, schema-qualified names), never the text
        // the schema wrote — which is why nothing compares the two, and why a
        // stale `view_sql` is silent rather than reported.
        try testing.expect(views.items[0].definition.len > 0);
        try testing.expect(!std.mem.eql(u8, views.items[0].definition, ZentVwPgProbe.view_sql.?));
        try testing.expect(std.mem.indexOf(u8, views.items[0].definition, "zent_vw_pg_base") != null);

        // A table of that name is not a view; a name that is not there is an
        // empty answer, not an error.
        var base_is_not_a_view = try migrate.getExistingViews(allocator, drv.asDriver(), "zent_vw_pg_base");
        defer migrate.freeExistingViews(allocator, &base_is_not_a_view);
        try testing.expectEqual(@as(usize, 0), base_is_not_a_view.items.len);

        var absent = try migrate.getExistingViews(allocator, drv.asDriver(), "zent_vw_pg_absent");
        defer migrate.freeExistingViews(allocator, &absent);
        try testing.expectEqual(@as(usize, 0), absent.items.len);
    }

    // Dropped out of band: reported, and the read-breaking gate fails on it.
    _ = try drv.exec("DROP VIEW zent_vw_pg_probe", &.{});
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 1), drifts.len);
        try testing.expectEqual(migrate.SchemaDrift.Kind.missing_view, drifts[0].kind);
        try testing.expectEqualStrings("zent_vw_pg_probe", drifts[0].table);
        try testing.expect(drifts[0].breaksReads());
        // The read really does fail; that is the stake behind `breaksReads`.
        // The error name is the driver's business, so only the failure itself
        // is asserted here.
        if (drv.query("SELECT id, name FROM zent_vw_pg_probe", &.{})) |rows| {
            var r = rows;
            r.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .read_breaking_only));
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .any));
    }
}

// ------------------------------------------------------------------
// M2M junction tables
// ------------------------------------------------------------------

test "Postgres: checkSchema reports a missing M2M junction table" {
    // An M2M edge is joined through a junction table that is not an entity, so
    // the loop `checkSchema` walks — `infos` — never looked at it. The failure
    // that let through: the edge is declared, `migrateSchema` records
    // `create_junction`, the table is later dropped out of band — and nothing
    // re-checked it, so a query over the edge errored while `assertSchema`
    // stayed green.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // Leftovers from an interrupted run. The junction table goes first: it
    // holds foreign keys to both entity tables. The cleanup `defer`s are
    // registered in the opposite order for the same reason — they run in
    // reverse, so the junction table (registered last) is dropped first.
    _ = try drv.exec("DROP TABLE IF EXISTS zent_jc_pg_member_zent_jc_pg_tag", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS zent_jc_pg_member", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS zent_jc_pg_tag", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_jc_pg_tag", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_jc_pg_member", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_jc_pg_member_zent_jc_pg_tag", &.{}) catch {};

    const ZentJcPgMemberBase = schema("ZentJcPgMember", .{ .fields = &.{field.String("name")} });
    const ZentJcPgTagBase = schema("ZentJcPgTag", .{ .fields = &.{field.String("label")} });
    // Both sides declare the edge, which is what makes it M2M — and what makes
    // an absent junction table a single report rather than two.
    const ZentJcPgMember = struct {
        pub const schema_name = ZentJcPgMemberBase.schema_name;
        pub const fields = ZentJcPgMemberBase.fields;
        pub const edges = &.{edge.To("tags", ZentJcPgTagBase)};
        pub const indexes = ZentJcPgMemberBase.indexes;
    };
    const ZentJcPgTag = struct {
        pub const schema_name = ZentJcPgTagBase.schema_name;
        pub const fields = ZentJcPgTagBase.fields;
        pub const edges = &.{edge.To("members", ZentJcPgMemberBase)};
        pub const indexes = ZentJcPgTagBase.indexes;
    };
    const graph = comptime buildGraph(&.{ ZentJcPgMember, ZentJcPgTag });
    const infos = graph.types;

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    // The junction table `migrateSchema` built is there, and its own primary
    // key and foreign keys produce no other drift: agreement on both gates.
    {
        const agreeing = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, agreeing);
        try testing.expectEqual(@as(usize, 0), agreeing.len);
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .any);
    }

    // Dropped out of band: reported, and the read-breaking gate fails on it.
    _ = try drv.exec("DROP TABLE zent_jc_pg_member_zent_jc_pg_tag", &.{});
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 1), drifts.len);
        try testing.expectEqual(migrate.SchemaDrift.Kind.missing_junction_table, drifts[0].kind);
        try testing.expectEqualStrings("zent_jc_pg_member_zent_jc_pg_tag", drifts[0].table);
        try testing.expectEqualStrings("", drifts[0].column);
        try testing.expect(std.mem.indexOf(u8, drifts[0].index_detail, "zent_jc_pg_member <-> zent_jc_pg_tag") != null);
        try testing.expect(std.mem.indexOf(u8, drifts[0].index_detail, "database has no relation named zent_jc_pg_member_zent_jc_pg_tag") != null);
        try testing.expect(drifts[0].breaksReads());
        // The relation query really does fail; that is the stake behind
        // `breaksReads`. The error name is the driver's business, so only the
        // failure itself is asserted here.
        if (drv.query("SELECT zent_jc_pg_member_id, zent_jc_pg_tag_id FROM zent_jc_pg_member_zent_jc_pg_tag", &.{})) |rows| {
            var r = rows;
            r.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .read_breaking_only));
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .any));
    }

    // `migrateSchema` heals it: the recorded `create_junction` version is
    // present but the relation is gone, so the junction table is re-created.
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    const healed = try migrate.checkSchema(allocator, drv.asDriver(), infos);
    defer migrate.freeSchemaDrift(allocator, healed);
    try testing.expectEqual(@as(usize, 0), healed.len);
}

test "Postgres: checkSchema reports a present M2M junction table whose shape is wrong" {
    // The other half of the junction check: a relation of the right *name* is
    // not a junction table. A missing column fails the relation query with
    // `column … does not exist`, and a table with nothing keying the pair
    // accepts the same link twice. Both were silent while only existence was
    // compared.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    // Leftovers from an interrupted run. The junction table goes first: it
    // holds foreign keys to both entity tables. The cleanup `defer`s are
    // registered in the opposite order for the same reason — they run in
    // reverse, so the junction table (registered last) is dropped first.
    _ = try drv.exec("DROP TABLE IF EXISTS zent_jc_pg_shape_zent_jc_pg_tag", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS zent_jc_pg_shape", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS zent_jc_pg_tag", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_jc_pg_tag", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_jc_pg_shape", &.{}) catch {};
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_jc_pg_shape_zent_jc_pg_tag", &.{}) catch {};

    const ZentJcPgShapeBase = schema("ZentJcPgShape", .{ .fields = &.{field.String("name")} });
    const ZentJcPgTagBase = schema("ZentJcPgTag", .{ .fields = &.{field.String("label")} });
    const ZentJcPgShape = struct {
        pub const schema_name = ZentJcPgShapeBase.schema_name;
        pub const fields = ZentJcPgShapeBase.fields;
        pub const edges = &.{edge.To("tags", ZentJcPgTagBase)};
        pub const indexes = ZentJcPgShapeBase.indexes;
    };
    const ZentJcPgTag = struct {
        pub const schema_name = ZentJcPgTagBase.schema_name;
        pub const fields = ZentJcPgTagBase.fields;
        pub const edges = &.{edge.To("shapes", ZentJcPgShapeBase)};
        pub const indexes = ZentJcPgTagBase.indexes;
    };
    const graph = comptime buildGraph(&.{ ZentJcPgShape, ZentJcPgTag });
    const infos = graph.types;

    // The junction table `migrateSchema` builds is the reference shape, and it
    // has to satisfy all three comparisons: PostgreSQL reports the composite
    // primary key as `…_pkey` in `pg_index` and the two foreign keys through
    // `pg_constraint`, and both must read as the shape the schema derives.
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    {
        const agreeing = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, agreeing);
        try testing.expectEqual(@as(usize, 0), agreeing.len);
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .any);
    }

    // Hand-created with neither the columns nor the keys: two missing columns,
    // the pair nothing forces unique, two foreign keys that are not there.
    _ = try drv.exec("DROP TABLE zent_jc_pg_shape_zent_jc_pg_tag", &.{});
    _ = try drv.exec("CREATE TABLE zent_jc_pg_shape_zent_jc_pg_tag (id INTEGER PRIMARY KEY)", &.{});
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 5), drifts.len);

        var missing_columns: usize = 0;
        var pair_uniqueness: usize = 0;
        var missing_fks: usize = 0;
        for (drifts) |d| {
            try testing.expectEqualStrings("zent_jc_pg_shape_zent_jc_pg_tag", d.table);
            switch (d.kind) {
                .missing_column => {
                    missing_columns += 1;
                    try testing.expect(d.breaksReads());
                },
                .junction_pair_uniqueness => pair_uniqueness += 1,
                .missing_foreign_key => missing_fks += 1,
                else => return error.TestUnexpectedResult,
            }
        }
        try testing.expectEqual(@as(usize, 2), missing_columns);
        try testing.expectEqual(@as(usize, 1), pair_uniqueness);
        try testing.expectEqual(@as(usize, 2), missing_fks);
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .read_breaking_only));
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .any));
    }

    // Right columns, no key over the pair and no foreign keys: the relation
    // query runs, so `read_breaking_only` passes while `.any` reports.
    _ = try drv.exec("DROP TABLE zent_jc_pg_shape_zent_jc_pg_tag", &.{});
    _ = try drv.exec("CREATE TABLE zent_jc_pg_shape_zent_jc_pg_tag (zent_jc_pg_shape_id INTEGER NOT NULL, zent_jc_pg_tag_id INTEGER NOT NULL)", &.{});
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 3), drifts.len);
        for (drifts) |d| {
            try testing.expect(d.kind == .junction_pair_uniqueness or d.kind == .missing_foreign_key);
            try testing.expect(!d.breaksReads());
        }
        // The relation query really does run — the stake behind `breaksReads`
        // being false for these two kinds. The error name is the driver's
        // business, so only the failure itself is asserted.
        if (drv.query("SELECT zent_jc_pg_shape_id, zent_jc_pg_tag_id FROM zent_jc_pg_shape_zent_jc_pg_tag", &.{})) |rows| {
            var r = rows;
            r.deinit();
        } else |_| return error.TestUnexpectedResult;
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .read_breaking_only);
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .any));
    }

    // The shape the junction should have had, created by hand — the only thing
    // that makes the check green again, since `migrateSchema` never reshapes a
    // junction table.
    _ = try drv.exec("DROP TABLE zent_jc_pg_shape_zent_jc_pg_tag", &.{});
    _ = try drv.exec(
        "CREATE TABLE zent_jc_pg_shape_zent_jc_pg_tag (" ++
            "zent_jc_pg_shape_id INTEGER NOT NULL, zent_jc_pg_tag_id INTEGER NOT NULL, " ++
            "PRIMARY KEY (zent_jc_pg_shape_id, zent_jc_pg_tag_id), " ++
            "FOREIGN KEY (zent_jc_pg_shape_id) REFERENCES zent_jc_pg_shape (id) ON DELETE CASCADE ON UPDATE CASCADE, " ++
            "FOREIGN KEY (zent_jc_pg_tag_id) REFERENCES zent_jc_pg_tag (id) ON DELETE CASCADE ON UPDATE CASCADE)",
        &.{},
    );
    {
        const agreeing = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, agreeing);
        try testing.expectEqual(@as(usize, 0), agreeing.len);
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .any);
    }
}

// ------------------------------------------------------------------
// checkStatement: prepare-and-discard validation of a raw statement
// ------------------------------------------------------------------

test "Postgres: checkStatement accepts a valid statement and its parameter list" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS zent_chk_pg", &.{});
    _ = try drv.exec("CREATE TABLE zent_chk_pg (id INT PRIMARY KEY, name TEXT)", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_chk_pg", &.{}) catch {};

    var d = try sql_statement.checkStatement(
        allocator,
        drv.asDriver(),
        "SELECT name FROM zent_chk_pg WHERE id = $1",
        &.{.{ .int = 1 }},
    );
    defer sql_statement.freeStatementDiagnosis(allocator, &d);

    try testing.expectEqual(sql_statement.Status.ok, d.status());
    try testing.expectEqual(sql_statement.Problem.none, d.problem);
    // The count comes from PQdescribePrepared, not from args.len: with zero
    // parameters PQprepare infers rather than asserts, so args.len alone would
    // report every parameterized statement as fine.
    try testing.expectEqual(@as(?usize, 1), d.param_count);
}

test "Postgres: checkStatement rejects a syntax error" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    var d = try sql_statement.checkStatement(allocator, drv.asDriver(), "SELEC 1", &.{});
    defer sql_statement.freeStatementDiagnosis(allocator, &d);

    try testing.expectEqual(sql_statement.Status.failed, d.status());
    try testing.expectEqual(sql_statement.Problem.syntax, d.problem);
    try testing.expectEqualStrings("42601", d.sqlstate.?);
    // PostgreSQL names the class structurally, so the label is not a guess.
    try testing.expect(!d.problem_heuristic);
    try testing.expect(std.mem.indexOf(u8, d.message.?, "syntax error") != null);
}

test "Postgres: checkStatement rejects a statement naming a missing table" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    var d = try sql_statement.checkStatement(allocator, drv.asDriver(), "SELECT * FROM zent_chk_absent", &.{});
    defer sql_statement.freeStatementDiagnosis(allocator, &d);

    try testing.expectEqual(sql_statement.Problem.missing_relation, d.problem);
    try testing.expectEqual(sql_statement.Status.failed, d.status());
    try testing.expectEqualStrings("42P01", d.sqlstate.?);
    try testing.expect(std.mem.indexOf(u8, d.message.?, "does not exist") != null);
    try testing.expect(!d.problem_heuristic);
}

test "Postgres: checkStatement rejects a statement naming a missing column" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS zent_chk_pg", &.{});
    _ = try drv.exec("CREATE TABLE zent_chk_pg (id INT PRIMARY KEY, name TEXT)", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_chk_pg", &.{}) catch {};

    var d = try sql_statement.checkStatement(allocator, drv.asDriver(), "SELECT zent_chk_bogus FROM zent_chk_pg", &.{});
    defer sql_statement.freeStatementDiagnosis(allocator, &d);

    try testing.expectEqual(sql_statement.Problem.missing_column, d.problem);
    try testing.expectEqualStrings("42703", d.sqlstate.?);
    try testing.expect(std.mem.indexOf(u8, d.message.?, "does not exist") != null);
    try testing.expect(!d.problem_heuristic);
}

test "Postgres: checkStatement reports a parameter the statement does not take" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS zent_chk_pg", &.{});
    _ = try drv.exec("CREATE TABLE zent_chk_pg (id INT PRIMARY KEY, name TEXT)", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_chk_pg", &.{}) catch {};

    // PostgreSQL accepts a Parse that declares no parameters for a statement
    // that uses $1: the count has to come from the Describe.
    var d = try sql_statement.checkStatement(allocator, drv.asDriver(), "SELECT name FROM zent_chk_pg WHERE id = $1", &.{});
    defer sql_statement.freeStatementDiagnosis(allocator, &d);

    try testing.expectEqual(sql_statement.Problem.parameter_mismatch, d.problem);
    try testing.expectEqual(@as(?usize, 1), d.param_count);
    try testing.expect(std.mem.indexOf(u8, d.message.?, "takes 1") != null);
}

test "Postgres: a checked INSERT adds no row" {
    // PQprepare is Parse + Describe and stops there — no Bind, no Execute.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS zent_chk_pg", &.{});
    _ = try drv.exec("CREATE TABLE zent_chk_pg (id INT PRIMARY KEY, name TEXT)", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_chk_pg", &.{}) catch {};

    var d = try sql_statement.checkStatement(
        allocator,
        drv.asDriver(),
        "INSERT INTO zent_chk_pg (id, name) VALUES (999, 'x')",
        &.{},
    );
    defer sql_statement.freeStatementDiagnosis(allocator, &d);
    try testing.expectEqual(sql_statement.Status.ok, d.status());

    var rows = try drv.query("SELECT COUNT(*) FROM zent_chk_pg", &.{});
    defer rows.deinit();
    try testing.expectEqual(@as(i64, 0), (rows.next() orelse return error.NoRow).getInt(0).?);

    // The unnamed statement the check left behind does not disturb ordinary use.
    _ = try drv.exec("INSERT INTO zent_chk_pg (id, name) VALUES (1, 'real')", &.{});
    var rows2 = try drv.query("SELECT COUNT(*) FROM zent_chk_pg", &.{});
    defer rows2.deinit();
    try testing.expectEqual(@as(i64, 1), (rows2.next() orelse return error.NoRow).getInt(0).?);
}

test "Postgres: exec reports a count only for the commands that published one" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();
    const d = drv.asDriver();

    _ = try d.exec("DROP TABLE IF EXISTS pg_rowcount", &.{});
    // DDL carries no count: libpq's command tag is empty and `PQcmdTuples`
    // returns "". Reporting 0 was a number this statement never gave.
    const created = try d.exec("CREATE TABLE pg_rowcount (id INT PRIMARY KEY, v TEXT)", &.{});
    try testing.expectEqual(@as(usize, 0), created.rows_affected);
    try testing.expect(!created.rows_affected_known);
    defer _ = d.exec("DROP TABLE IF EXISTS pg_rowcount", &.{}) catch {};

    // Transaction control and SET are the same shape: PGRES_COMMAND_OK, no tag.
    {
        const begin = try d.exec("BEGIN", &.{});
        try testing.expectEqual(@as(usize, 0), begin.rows_affected);
        try testing.expect(!begin.rows_affected_known);
        const commit = try d.exec("COMMIT", &.{});
        try testing.expectEqual(@as(usize, 0), commit.rows_affected);
        try testing.expect(!commit.rows_affected_known);
    }
    const set = try d.exec("SET statement_timeout = 0", &.{});
    try testing.expectEqual(@as(usize, 0), set.rows_affected);
    try testing.expect(!set.rows_affected_known);

    // DML publishes its count — zero included, which is the value the
    // optimistic-lock check and the NotFound paths read.
    const inserted = try d.exec("INSERT INTO pg_rowcount VALUES (1,'a'),(2,'b'),(3,'c')", &.{});
    try testing.expectEqual(@as(usize, 3), inserted.rows_affected);
    try testing.expect(inserted.rows_affected_known);

    const updated = try d.exec("UPDATE pg_rowcount SET v = 'z' WHERE id = 1", &.{});
    try testing.expectEqual(@as(usize, 1), updated.rows_affected);
    try testing.expect(updated.rows_affected_known);

    const matched_none = try d.exec("UPDATE pg_rowcount SET v = 'z' WHERE id = 999", &.{});
    try testing.expectEqual(@as(usize, 0), matched_none.rows_affected);
    try testing.expect(matched_none.rows_affected_known);

    const deleted_none = try d.exec("DELETE FROM pg_rowcount WHERE id = 999", &.{});
    try testing.expectEqual(@as(usize, 0), deleted_none.rows_affected);
    try testing.expect(deleted_none.rows_affected_known);

    // PostgreSQL does publish a SELECT's row count, unlike SQLite — the
    // dialects differ here and the flag reports each one as it is.
    const selected = try d.exec("SELECT * FROM pg_rowcount", &.{});
    try testing.expectEqual(@as(usize, 3), selected.rows_affected);
    try testing.expect(selected.rows_affected_known);

    // TRUNCATE is why an empty tag cannot be read as "zero rows": it removes
    // every row and still reports no count.
    const truncated = try d.exec("TRUNCATE pg_rowcount", &.{});
    try testing.expectEqual(@as(usize, 0), truncated.rows_affected);
    try testing.expect(!truncated.rows_affected_known);

    var rows = try drv.query("SELECT COUNT(*) FROM pg_rowcount", &.{});
    defer rows.deinit();
    try testing.expectEqual(@as(i64, 0), (rows.next() orelse return error.NoRow).getInt(0).?);
}

// ------------------------------------------------------------------
// Extension, custom and array column types (`field.Other` / `.SqlType`)
// ------------------------------------------------------------------

/// What PostgreSQL's catalog answers for a column, straight from the server —
/// the raw shape `checkSchema`'s comparison resolves, read here without going
/// through the introspection code under test.
const PgCatalogType = struct {
    data_type: []const u8,
    udt_name: []const u8,
};

fn pgCatalogType(allocator: std.mem.Allocator, drv: *PostgresDriver, table: []const u8, column: []const u8) !PgCatalogType {
    var rows = try drv.query(
        "SELECT data_type, udt_name FROM information_schema.columns WHERE table_name = $1 AND column_name = $2 AND table_schema = current_schema()",
        &.{ .{ .string = table }, .{ .string = column } },
    );
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    const out: PgCatalogType = .{
        .data_type = try allocator.dupe(u8, row.getText(0) orelse ""),
        .udt_name = try allocator.dupe(u8, row.getText(1) orelse ""),
    };
    errdefer {
        allocator.free(out.data_type);
        allocator.free(out.udt_name);
    }
    if (rows.nextError()) |err| return err;
    return out;
}

fn freePgCatalogType(allocator: std.mem.Allocator, t: PgCatalogType) void {
    allocator.free(t.data_type);
    allocator.free(t.udt_name);
}

/// Whether a type name exists in the server's catalog at all — for the shapes an
/// extension only provides from a certain version on (`halfvec` is pgvector
/// 0.7+), where the case that needs it is skipped rather than failed.
fn pgTypeExists(drv: *PostgresDriver, type_name: []const u8) !bool {
    var rows = try drv.query("SELECT 1 FROM pg_type WHERE typname = $1", &.{.{ .string = type_name }});
    defer rows.deinit();
    const found = rows.next() != null;
    if (rows.nextError()) |err| return err;
    return found;
}

test "Postgres: declared array columns are created and drift-free, and a wrong element type is still reported" {
    // `field.Other(name, "integer[]")` is the declaration side of this feature:
    // without it a declared array cannot be expressed at all, and once it can,
    // `checkSchema` has to compare it against what the catalog answers —
    // `ARRAY` + `_int4`, not the `integer[]` the schema wrote. Comparing
    // `data_type` reported a `type_mismatch` for the column zent itself had just
    // created.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS zent_pg_custom_type CASCADE", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_pg_custom_type CASCADE", &.{}) catch {};

    const ZentPgCustomType = schema("ZentPgCustomType", .{
        .fields = &.{
            field.Other("tags", "integer[]"),
            field.Other("labels", "text[]").Optional(),
            field.Other("addr", "inet"),
            // Built into PostgreSQL (no extension), and *not* `USER-DEFINED`:
            // they take the comparison the schema always used.
            field.Other("span", "int4range").Optional(),
            field.Other("search", "tsvector").Optional(),
        },
    });
    const graph = comptime buildGraph(&.{ZentPgCustomType});
    const infos = graph.types;

    // The real migration creates the table, so the declaration reaches the
    // server's DDL (a verbatim `integer[]`, or `CREATE TABLE` fails here).
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    {
        const tags = try pgCatalogType(allocator, &drv, "zent_pg_custom_type", "tags");
        defer freePgCatalogType(allocator, tags);
        try testing.expectEqualStrings("ARRAY", tags.data_type);
        try testing.expectEqualStrings("_int4", tags.udt_name);

        const labels = try pgCatalogType(allocator, &drv, "zent_pg_custom_type", "labels");
        defer freePgCatalogType(allocator, labels);
        try testing.expectEqualStrings("ARRAY", labels.data_type);
        try testing.expectEqualStrings("_text", labels.udt_name);

        // A built-in type whose name is its own answer on both sides.
        const addr = try pgCatalogType(allocator, &drv, "zent_pg_custom_type", "addr");
        defer freePgCatalogType(allocator, addr);
        try testing.expectEqualStrings("inet", addr.data_type);
        try testing.expectEqualStrings("inet", addr.udt_name);
    }

    // Zero drift, and the read-breaking gate — which is what a consumer's
    // startup check runs.
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        for (drifts) |d| {
            std.debug.print("unexpected drift: {s}.{s} {s}\n", .{ d.table, d.column, @tagName(d.kind) });
        }
        try testing.expectEqual(@as(usize, 0), drifts.len);
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .any);
    }

    // The column is usable through the generated client, not merely declarable:
    // an array value travels as its text form (`{1,2,3}`) and reads back.
    {
        var client = Client.makeClient(infos, allocator, drv.asDriver());
        var cb = try client.zent_pg_custom_type.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("tags", "{1,2,3}");
        _ = try cb.setFieldValue("addr", "127.0.0.1");
        var created = try cb.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &created, allocator);
        try testing.expectEqualStrings("{1,2,3}", created.tags);
        try testing.expectEqualStrings("127.0.0.1", created.addr);

        var q = client.zent_pg_custom_type.Query();
        defer q.deinit();
        var rows = try q.All();
        defer {
            for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 1), rows.items.len);
        try testing.expectEqualStrings("{1,2,3}", rows.items[0].tags);
        try testing.expectEqualStrings("127.0.0.1", rows.items[0].addr);
    }

    // The counterexample the comparison must keep: the *same* table, declared
    // with `text[]` and `cidr` where the database really holds `integer[]` and
    // `inet`. Both sides answer `ARRAY`/`USER-DEFINED`-shaped names, so a
    // branch that matched on that alone would call this clean.
    const ZentPgCustomTypeWrong = schema("ZentPgCustomType", .{
        .fields = &.{
            field.Other("tags", "text[]"),
            field.Other("labels", "text[]").Optional(),
            field.Other("addr", "cidr"),
            field.Other("span", "int4range").Optional(),
            field.Other("search", "tsvector").Optional(),
        },
    });
    const wrong_graph = comptime buildGraph(&.{ZentPgCustomTypeWrong});
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), wrong_graph.types);
        defer migrate.freeSchemaDrift(allocator, drifts);
        var mismatches: usize = 0;
        for (drifts) |d| {
            if (d.kind == .type_mismatch) {
                mismatches += 1;
                try testing.expect(std.mem.eql(u8, d.column, "tags") or std.mem.eql(u8, d.column, "addr"));
            }
        }
        try testing.expectEqual(@as(usize, 2), mismatches);
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), wrong_graph.types, .any));
    }
}

test "Postgres: a declared vector(1536) column is drift-free when pgvector is installed" {
    // The extension type: `data_type` is `USER-DEFINED` for it (the name is not
    // PostgreSQL's own) and the real name is in `udt_name`. pgvector is a
    // `CREATE EXTENSION`, so a server may not have it — CI's may not — and the
    // case skips there rather than failing: the array half above is the part
    // that runs everywhere.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    {
        var rows = drv.query("SELECT 1 FROM pg_available_extensions WHERE name = 'vector'", &.{}) catch |err| return skipIfNoServer(err);
        defer rows.deinit();
        if (rows.next() == null) {
            if (rows.nextError()) |err| return err;
            return error.SkipZigTest;
        }
        if (rows.nextError()) |err| return err;
    }
    _ = drv.exec("CREATE EXTENSION IF NOT EXISTS vector", &.{}) catch return error.SkipZigTest;

    _ = try drv.exec("DROP TABLE IF EXISTS zent_pg_vector_type CASCADE", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_pg_vector_type CASCADE", &.{}) catch {};

    const ZentPgVectorType = schema("ZentPgVectorType", .{
        .fields = &.{
            field.Other("embedding", "vector(1536)"),
            // An array of an extension type as well: `_vector`.
            field.Other("extra", "vector[]").Optional(),
        },
    });
    const graph = comptime buildGraph(&.{ZentPgVectorType});
    const infos = graph.types;
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    {
        const embedding = try pgCatalogType(allocator, &drv, "zent_pg_vector_type", "embedding");
        defer freePgCatalogType(allocator, embedding);
        try testing.expectEqualStrings("USER-DEFINED", embedding.data_type);
        try testing.expectEqualStrings("vector", embedding.udt_name);

        const extra = try pgCatalogType(allocator, &drv, "zent_pg_vector_type", "extra");
        defer freePgCatalogType(allocator, extra);
        try testing.expectEqualStrings("ARRAY", extra.data_type);
        try testing.expectEqualStrings("_vector", extra.udt_name);
    }

    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        for (drifts) |d| {
            std.debug.print("unexpected drift: {s}.{s} {s}\n", .{ d.table, d.column, @tagName(d.kind) });
        }
        try testing.expectEqual(@as(usize, 0), drifts.len);
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .any);
    }

    // The dimension is *not* compared, and cannot be from this answer: the
    // catalog reports the type name only (`vector` for a `vector(3)` column as
    // well), so a declaration of a different dimension reads as an agreement.
    // Reading `pg_attribute.atttypmod` would be a second introspection query
    // with a per-built-in answer shape; this branch deliberately does not, and
    // the boundary is pinned rather than left to be rediscovered.
    _ = try drv.exec("ALTER TABLE zent_pg_vector_type ALTER COLUMN embedding TYPE vector(3) USING embedding::vector(3)", &.{});
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 0), drifts.len);
    }

    // A genuinely different type is still reported — `vector` is not `halfvec`.
    // (`halfvec` arrives with pgvector 0.7; a server whose extension predates it
    // skips this half rather than failing, like the extension check above.)
    if (try pgTypeExists(&drv, "halfvec")) {
        _ = try drv.exec("ALTER TABLE zent_pg_vector_type ALTER COLUMN embedding TYPE halfvec(3) USING embedding::halfvec(3)", &.{});
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        var mismatches: usize = 0;
        for (drifts) |d| {
            if (d.kind == .type_mismatch) {
                mismatches += 1;
                try testing.expectEqualStrings("embedding", d.column);
            }
        }
        try testing.expectEqual(@as(usize, 1), mismatches);
    }
}

test "Postgres: the ALTER TYPE plan names the dialect's declared type, not the graph's SQLite spelling" {
    // `buildGraph` resolves `FieldInfo.sql_type` through `fromSchema`, which is
    // SQLite's mapping — `TEXT` for an `.other`/`.SqlType` column even when the
    // migration runs on PostgreSQL. The plan's ALTER TYPE used to hand that field
    // to `alterColumnTypeSQL`, so the "repair" would have renamed the column's
    // type to the one it already had on this dialect (and a declared
    // `VarChar(n)` never reached the ALTER at all). The type now comes from
    // `columnSQLType` — the same resolution the drift report and the CREATE
    // TABLE use — and the planned statement is run here against the server.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS zent_pg_alter_type CASCADE", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_pg_alter_type CASCADE", &.{}) catch {};
    // The drifted shape, with a row whose value has to survive the conversion.
    _ = try drv.exec("CREATE TABLE zent_pg_alter_type (id SERIAL PRIMARY KEY, tags TEXT NOT NULL)", &.{});
    _ = try drv.exec("INSERT INTO zent_pg_alter_type (tags) VALUES ('{1,2}')", &.{});

    const ZentPgAlterType = schema("ZentPgAlterType", .{
        .fields = &.{field.Other("tags", "integer[]")},
    });
    const graph = comptime buildGraph(&.{ZentPgAlterType});
    const infos = graph.types;
    // The graph's own spelling is the SQLite one; only `columnSQLType` knows the
    // dialect this run is on.
    try testing.expectEqualStrings("TEXT", infos[0].fields[1].sql_type);

    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 1), drifts.len);
        try testing.expectEqual(migrate.SchemaDrift.Kind.type_mismatch, drifts[0].kind);
    }

    // An empty history snapshot, so the plan is what would run next on this
    // database state however many times this test has run before.
    var plan = try migrate.planMigrateStatements(allocator, drv.asDriver(), infos, .{ .allow_data_loss = true }, &.{});
    defer migrate.freePlannedStatements(allocator, &plan);

    var alter: ?[]const u8 = null;
    for (plan.items) |st| {
        if (std.mem.indexOf(u8, st.sql, "ALTER COLUMN \"tags\"") != null) alter = st.sql;
    }
    const stmt = alter orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(
        "ALTER TABLE \"zent_pg_alter_type\" ALTER COLUMN \"tags\" TYPE integer[] USING \"tags\"::integer[]",
        stmt,
    );
    _ = try drv.exec(stmt, &.{});

    // The server took it, the row converted with the column, and the schema now
    // agrees — which is the whole point of the repair.
    {
        const tags = try pgCatalogType(allocator, &drv, "zent_pg_alter_type", "tags");
        defer freePgCatalogType(allocator, tags);
        try testing.expectEqualStrings("ARRAY", tags.data_type);
        try testing.expectEqualStrings("_int4", tags.udt_name);
    }
    {
        var rows = try drv.query("SELECT tags FROM zent_pg_alter_type", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("{1,2}", row.getText(0).?);
        if (rows.nextError()) |err| return err;
    }
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 0), drifts.len);
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .any);
    }
}

test "Postgres: field.Vector is a real pgvector column and round-trips through the client" {
    // `field.Vector("embedding", 3)` is the first-class field kind: PostgreSQL
    // gets pgvector's `vector(3)` (not a `TEXT` column that merely holds a
    // vector), the Zig field is an owned `[]const f32`, and the value travels
    // in pgvector's own text form. The three halves this pins are the DDL, the
    // write path (dimension-checked here, not by the server) and the read path
    // (parsed back into `[]f32`).
    //
    // pgvector is a `CREATE EXTENSION`, so a server may not have it — CI's may
    // not — and the case skips there rather than failing, like the
    // `vector(1536)` declaration test above and for the same reason.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    {
        var rows = drv.query("SELECT 1 FROM pg_available_extensions WHERE name = 'vector'", &.{}) catch |err| return skipIfNoServer(err);
        defer rows.deinit();
        if (rows.next() == null) {
            if (rows.nextError()) |err| return err;
            return error.SkipZigTest;
        }
        if (rows.nextError()) |err| return err;
    }
    _ = drv.exec("CREATE EXTENSION IF NOT EXISTS vector", &.{}) catch return error.SkipZigTest;

    const EmbedBase = schema("ZtVecDoc", .{
        .fields = &.{
            field.String("name"),
            field.Vector("embedding", 3),
            // A nullable vector: NULL stays null, which is the contract every
            // other optional field already has.
            field.Vector("spare", 2).Optional(),
        },
    });
    const Embed = struct {
        pub const schema_name = EmbedBase.schema_name;
        pub const fields = EmbedBase.fields;
        pub const edges = EmbedBase.edges;
        pub const indexes = EmbedBase.indexes;
        pub const policy = EmbedBase.policy;
        pub const is_view = EmbedBase.is_view;
        pub const view_sql = EmbedBase.view_sql;
        pub const soft_delete = EmbedBase.soft_delete;
    };
    const graph = comptime buildGraph(&.{Embed});
    const infos = graph.types;

    try Client.createAllTables(testing.allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS zt_vec_doc", &.{}) catch {};

    // The column really is pgvector's type on the server, not the `TEXT`
    // mapping MySQL/SQLite get.
    {
        const embedding = try pgCatalogType(allocator, &drv, "zt_vec_doc", "embedding");
        defer freePgCatalogType(allocator, embedding);
        try testing.expectEqualStrings("USER-DEFINED", embedding.data_type);
        try testing.expectEqualStrings("vector", embedding.udt_name);
        const spare = try pgCatalogType(allocator, &drv, "zt_vec_doc", "spare");
        defer freePgCatalogType(allocator, spare);
        try testing.expectEqualStrings("vector", spare.udt_name);
    }

    // The declaration and the catalog agree: `vector(3)` against
    // `USER-DEFINED`/`vector` is zero drift, including the read-breaking gate a
    // consumer's startup check runs.
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        for (drifts) |d| {
            std.debug.print("unexpected drift: {s}.{s} {s}\n", .{ d.table, d.column, @tagName(d.kind) });
        }
        try testing.expectEqual(@as(usize, 0), drifts.len);
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .any);
    }

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // The write path: a `[]const f32` is encoded to `[1,2.5,-3]` and the value
    // comes back through the entity's own scan.
    const exact = [_]f32{ 1, 2.5, -3 };
    {
        var b = try client.zt_vec_doc.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "exact");
        _ = try b.setFieldValue("embedding", &exact);
        var saved = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &saved, allocator);
        try testing.expectEqualSlices(f32, &exact, saved.embedding);
        try testing.expect(saved.spare == null);
    }

    // The element count is the schema's business, checked before the statement
    // leaves: the server would answer `expected 3 dimensions, not 2`, which is
    // neither a named error nor one a caller can act on.
    {
        var b = try client.zt_vec_doc.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "wrong");
        try testing.expectError(error.ValidationFailed, b.setFieldValue("embedding", &[_]f32{ 1, 2 }));
        try testing.expectError(error.ValidationFailed, b.setFieldValue("embedding", &[_]f32{ 1, 2, 3, 4 }));
        // The declared dimension of the other column, through the same check.
        try testing.expectError(error.ValidationFailed, b.setFieldValue("spare", @as(?[]const f32, &.{ 1, 2, 3 })));
    }

    // A second row, so the read path reads a page rather than one RETURNING.
    const approximate = [_]f32{ 0.1, -0.25, 1.0 / 3.0 };
    {
        var b = try client.zt_vec_doc.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "approx");
        _ = try b.setFieldValue("embedding", &approximate);
        _ = try b.setFieldValue("spare", @as(?[]const f32, &.{ -7, 7 }));
        var saved = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &saved, allocator);
        // pgvector's element type is `float4` and so is the Zig type, so the
        // round trip is exact — the tolerance below is what a `f64` input
        // would need, asserted as equality here to pin that no widening
        // happens anywhere on the path.
        try testing.expectEqualSlices(f32, &approximate, saved.embedding);
        try testing.expectEqualSlices(f32, &[_]f32{ -7, 7 }, saved.spare.?);
    }

    {
        var q = client.zt_vec_doc.Query();
        defer q.deinit();
        var rows = try q.All();
        defer {
            for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 2), rows.items.len);
        for (rows.items) |e| {
            if (std.mem.eql(u8, e.name, "exact")) {
                try testing.expectEqualSlices(f32, &exact, e.embedding);
                try testing.expect(e.spare == null);
            } else {
                try testing.expectEqualSlices(f32, &approximate, e.embedding);
                try testing.expectEqualSlices(f32, &[_]f32{ -7, 7 }, e.spare.?);
            }
        }
    }

    // The column is a *vector* column as far as the server is concerned: its
    // text form is the string the codec produced, and the distance operators
    // work on it. That is what `TEXT` could not have done.
    {
        var rows = try drv.query(
            "SELECT embedding::text, embedding <-> '[1,2.5,-3]'::vector FROM zt_vec_doc WHERE name = 'exact'",
            &.{},
        );
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("[1,2.5,-3]", row.getText(0).?);
        try testing.expectEqual(@as(f64, 0), row.getFloat(1).?);
        if (rows.nextError()) |err| return err;
    }
}

test "Postgres: pgvector nearest-neighbour search through the fluent API" {
    // The end-to-end half of the distance predicates: a `field.Vector` column
    // with an `hnsw` index, rows written through the client, then the two
    // query shapes the fluent API now builds —
    //
    //   * `OrderByVectorDistance` (`ORDER BY "embedding" <=> $1`) for the
    //     nearest neighbours, and
    //   * `VectorL2Distance` (`WHERE "embedding" <-> $1 < $2`) for a radius.
    //
    // The expected order is **hand-computed cosine distance from `[1,0,0]`**,
    // hardcoded below rather than asked of SQL — a test that computes its
    // expectation with the same operator it is testing proves only that the
    // server is deterministic.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    {
        var rows = drv.query("SELECT 1 FROM pg_available_extensions WHERE name = 'vector'", &.{}) catch |err| return skipIfNoServer(err);
        defer rows.deinit();
        if (rows.next() == null) {
            if (rows.nextError()) |err| return err;
            return error.SkipZigTest;
        }
        if (rows.nextError()) |err| return err;
    }
    _ = drv.exec("CREATE EXTENSION IF NOT EXISTS vector", &.{}) catch return error.SkipZigTest;

    const SearchBase = schema("ZtVecSearchDoc", .{
        .fields = &.{
            field.String("name"),
            field.Vector("embedding", 3),
        },
        .indexes = &.{
            // `vector_cosine_ops` because the search below orders by `<=>`:
            // pgvector picks the operator class from the operator, and an
            // `hnsw` index with the wrong opclass is silently unused.
            index.Named("idx_zt_vec_search_doc_emb_hnsw", &.{"embedding"})
                .Using("hnsw", "vector_cosine_ops"),
        },
    });
    const SearchDoc = struct {
        pub const schema_name = SearchBase.schema_name;
        pub const fields = SearchBase.fields;
        pub const edges = SearchBase.edges;
        pub const indexes = SearchBase.indexes;
        pub const policy = SearchBase.policy;
        pub const is_view = SearchBase.is_view;
        pub const view_sql = SearchBase.view_sql;
        pub const soft_delete = SearchBase.soft_delete;
    };
    const graph = comptime buildGraph(&.{SearchDoc});
    const infos = graph.types;

    _ = try drv.exec("DROP TABLE IF EXISTS zt_vec_search_doc CASCADE", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zt_vec_search_doc CASCADE", &.{}) catch {};

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    // The index is a real `hnsw` index on the server, not a btree the
    // declaration happened to name "hnsw": `pg_class.relam` is the access
    // method the planner reads.
    {
        var rows = try drv.query(
            "SELECT am.amname FROM pg_class c JOIN pg_am am ON am.oid = c.relam WHERE c.relname = $1",
            &.{.{ .string = "idx_zt_vec_search_doc_emb_hnsw" }},
        );
        defer rows.deinit();
        const row = rows.next() orelse return error.NoIndex;
        try testing.expectEqualStrings("hnsw", row.getText(0).?);
        if (rows.nextError()) |err| return err;
    }
    {
        var rows = try drv.query(
            "SELECT indexdef FROM pg_indexes WHERE schemaname = current_schema() AND tablename = $1 AND indexname = $2",
            &.{ .{ .string = "zt_vec_search_doc" }, .{ .string = "idx_zt_vec_search_doc_emb_hnsw" } },
        );
        defer rows.deinit();
        const row = rows.next() orelse return error.NoIndex;
        const def = row.getText(0) orelse return error.NoIndex;
        try testing.expect(std.mem.indexOf(u8, def, "USING hnsw") != null);
        try testing.expect(std.mem.indexOf(u8, def, "vector_cosine_ops") != null);
        if (rows.nextError()) |err| return err;
    }

    // A declared `hnsw` index is not a false drift: `checkSchema` is clean on
    // the table it just created, which is what a consumer's startup gate runs.
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        for (drifts) |d| {
            std.debug.print("unexpected drift: {s}.{s} {s}\n", .{ d.table, d.column, @tagName(d.kind) });
        }
        try testing.expectEqual(@as(usize, 0), drifts.len);
    }

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Rows: unit-length directions around `[1,0,0]`, so the cosine distances
    // are exact and hand-checkable. `same` is the query vector itself, `near`
    // is 45° off it, `orthogonal` is 90°, `opposite` is 180°.
    //
    // `var` and a runtime `for`: `setFieldValue` writes `[]const f32`
    // **through the pointer it is handed**, so the vectors have to be runtime
    // storage, not comptime values a pointer cannot reach.
    var rows_spec = [4]struct { name: []const u8, vec: [3]f32 }{
        .{ .name = "same", .vec = .{ 1, 0, 0 } },
        .{ .name = "near", .vec = .{ 1, 1, 0 } },
        .{ .name = "orthogonal", .vec = .{ 0, 1, 0 } },
        .{ .name = "opposite", .vec = .{ -1, 0, 0 } },
    };
    for (&rows_spec) |spec| {
        var b = try client.zt_vec_search_doc.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", spec.name);
        _ = try b.setFieldValue("embedding", &spec.vec);
        var saved = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &saved, allocator);
    }

    const query_vec = [_]f32{ 1, 0, 0 };
    const query_text = try field.encodeVector(allocator, &query_vec);
    defer allocator.free(query_text);

    // Hand-computed, from `cos(q, v) = dot / (|q||v|)` on `q = [1,0,0]`:
    //   same       [1,0,0]  dot 1, |v| 1        → cos 1      → distance 0
    //   near       [1,1,0]  dot 1, |v| sqrt(2)  → cos 0.7071 → distance 0.2929
    //   orthogonal [0,1,0]  dot 0, |v| 1        → cos 0      → distance 1
    //   opposite   [-1,0,0] dot -1, |v| 1       → cos -1     → distance 2
    const expected_order = [_][]const u8{ "same", "near", "orthogonal", "opposite" };

    {
        var q = client.zt_vec_search_doc.Query();
        defer q.deinit();
        // `desc = false` is ASC — nearest first, for `<#>` too, since it is
        // already the negative inner product.
        _ = try q.OrderBy(&.{sql.OrderByVectorDistance("embedding", .cosine, .{ .string = query_text }, false)});
        _ = q.Limit(4);
        var rows = try q.All();
        defer {
            for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, expected_order.len), rows.items.len);
        for (rows.items, expected_order) |e, want| {
            try testing.expectEqualStrings(want, e.name);
        }
        // The page is a real entity page, not just names: the vector round
        // trips through the same scan the storage test pins.
        try testing.expectEqualSlices(f32, &[_]f32{ 1, 0, 0 }, rows.items[0].embedding);
    }

    // The same order with `DESC` — farthest first.
    {
        var q = client.zt_vec_search_doc.Query();
        defer q.deinit();
        _ = try q.OrderBy(&.{sql.OrderByVectorDistance("embedding", .cosine, .{ .string = query_text }, true)});
        _ = q.Limit(2);
        var rows = try q.All();
        defer {
            for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 2), rows.items.len);
        try testing.expectEqualStrings("opposite", rows.items[0].name);
        try testing.expectEqualStrings("orthogonal", rows.items[1].name);
    }

    // A WHERE radius, inclusive: L2 from `[1,0,0]` is 0 for `same`, 1 for
    // `near`, sqrt(2) ≈ 1.4142 for `orthogonal` and 2 for `opposite`, so
    // `<= 1` picks exactly the first two — and it does so *inclusively*
    // (`near` sits exactly on the boundary).
    {
        var q = client.zt_vec_search_doc.Query();
        defer q.deinit();
        _ = try q.Where(&.{sql.VectorL2Distance("embedding", .{ .string = query_text }, .lte, .{ .float = 1.0 })});
        var rows = try q.All();
        defer {
            for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 2), rows.items.len);
        var seen_same = false;
        var seen_near = false;
        for (rows.items) |e| {
            if (std.mem.eql(u8, e.name, "same")) seen_same = true;
            if (std.mem.eql(u8, e.name, "near")) seen_near = true;
        }
        try testing.expect(seen_same and seen_near);
    }

    // The exclusive spelling of the same boundary drops `near`: `< 1` is only
    // `same`. Without this the inclusive case above is not evidence that the
    // comparison operator reached the statement at all.
    {
        var q = client.zt_vec_search_doc.Query();
        defer q.deinit();
        _ = try q.Where(&.{sql.VectorL2Distance("embedding", .{ .string = query_text }, .lt, .{ .float = 1.0 })});
        var rows = try q.All();
        defer {
            for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 1), rows.items.len);
        try testing.expectEqualStrings("same", rows.items[0].name);
    }

    // The SQL the fluent path actually built. The order assertions above would
    // also pass if the planner chose the index for some other reason; this is
    // the statement text, with the placeholder numbering the WHERE wrote before
    // the ORDER BY (the fluent builder's `$1`/`$2`/`$3`), so an operator the
    // builders rendered differently from the hand-written one is visible rather
    // than inferred.
    {
        var q = client.zt_vec_search_doc.Query();
        defer q.deinit();
        _ = try q.Where(&.{sql.VectorL2Distance("embedding", .{ .string = query_text }, .lte, .{ .float = 1.0 })});
        _ = try q.OrderBy(&.{sql.OrderByVectorDistance("embedding", .cosine, .{ .string = query_text }, false)});
        _ = q.Limit(4);
        var explained = try q.Explain(allocator, .text);
        defer explained.deinit(allocator);
        try testing.expect(std.mem.indexOf(u8, explained.sql, "\"embedding\" <-> $1 <= $2") != null);
        try testing.expect(std.mem.indexOf(u8, explained.sql, "ORDER BY \"embedding\" <=> $3") != null);
        try testing.expect(std.mem.indexOf(u8, explained.sql, "LIMIT 4") != null);
    }
}

/// The library's own diagnostics (`zent.runtime.log`), captured so a test can
/// assert the line an error name cannot carry — the same sink `migrate.zig`'s
/// own tests install, local here because the PG cases that assert a warning are
/// in this file.
const LogCapture = struct {
    var buf: [2048]u8 = undefined;
    var len: usize = 0;

    fn sink(_: zent.runtime.log.Level, message: []const u8) void {
        const n = @min(message.len, buf.len - len);
        if (n == 0) return;
        @memcpy(buf[len..][0..n], message[0..n]);
        len += n;
        if (len < buf.len) {
            buf[len] = '\n';
            len += 1;
        }
    }

    fn reset() void {
        len = 0;
    }

    fn occurrences(needle: []const u8) usize {
        return std.mem.count(u8, buf[0..len], needle);
    }
};

/// Whether a relation of this name exists in the current schema. Asked of
/// `information_schema` rather than `to_regclass`, whose `regclass` answer is
/// not a value the row readers convert.
fn pgRelationExists(drv: *PostgresDriver, name: []const u8) !bool {
    var rows = try drv.query(
        "SELECT count(*) FROM information_schema.tables WHERE table_name = $1 AND table_schema = current_schema()",
        &.{.{ .string = name }},
    );
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    const count = row.getInt(0) orelse return error.NoRow;
    if (rows.nextError()) |err| return err;
    return count > 0;
}

/// How many versions `zent_schema_migrations` holds, or `-1` when the table is
/// not there at all. The distinction matters: other tests in this file migrate
/// against the same database, so the table usually exists and its *absence* is
/// not something a run can be blamed for — but a run that wrote no row cannot
/// hide behind that.
fn migrationHistoryRows(drv: *PostgresDriver) !i64 {
    if (!try pgRelationExists(drv, "zent_schema_migrations")) return -1;
    var rows = try drv.query("SELECT count(*) FROM zent_schema_migrations", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    const count = row.getInt(0) orelse return error.NoRow;
    if (rows.nextError()) |err| return err;
    return count;
}

test "Postgres: a schema that needs a missing extension is refused before any DDL, and migrates once it is installed" {
    // Without this pre-check the only thing a user sees is
    // `ERROR: type "vector" does not exist` from inside the first CREATE TABLE:
    // it does not say that a *database extension* is missing, and it arrives
    // after whatever DDL of the run had already been issued.
    //
    // Which extension is exercised is chosen at runtime, because the case worth
    // testing is "not installed" and a server may have any of them: the first
    // candidate this database lacks is the one that runs. On a database that has
    // all four there is nothing to assert and the case skips — the deterministic
    // coverage of the missing branch is the stub test in `migrate.zig`, which
    // answers `pg_extension` itself.
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const VecDoc = schema("ZentPgMissingExtVector", .{
        .fields = &.{ field.Int("id"), field.Vector("embedding", 3) },
    });
    const LtreeDoc = schema("ZentPgMissingExtLtree", .{
        .fields = &.{ field.Int("id"), field.Other("path", "ltree") },
    });
    const HstoreDoc = schema("ZentPgMissingExtHstore", .{
        .fields = &.{ field.Int("id"), field.Other("props", "hstore").Optional() },
    });
    const GeomDoc = schema("ZentPgMissingExtGeom", .{
        .fields = &.{ field.Int("id"), field.Text("geom").SqlType("geometry").Optional() },
    });

    // Four declaration shapes on purpose (`field.Vector`, `field.Other`,
    // `.SqlType(…)`), since which one a schema reaches for is not what decides
    // whether the catalog is asked.
    const candidates = .{
        .{ .table = "zent_pg_missing_ext_vector", .column = "embedding", .extension = "vector", .udt = "vector", .infos = comptime buildGraph(&.{VecDoc}).types },
        .{ .table = "zent_pg_missing_ext_ltree", .column = "path", .extension = "ltree", .udt = "ltree", .infos = comptime buildGraph(&.{LtreeDoc}).types },
        .{ .table = "zent_pg_missing_ext_hstore", .column = "props", .extension = "hstore", .udt = "hstore", .infos = comptime buildGraph(&.{HstoreDoc}).types },
        .{ .table = "zent_pg_missing_ext_geom", .column = "geom", .extension = "postgis", .udt = "geometry", .infos = comptime buildGraph(&.{GeomDoc}).types },
    };

    LogCapture.reset();
    zent.runtime.log.setSink(LogCapture.sink);
    defer zent.runtime.log.setSink(null);

    var exercised: ?[]const u8 = null;

    inline for (candidates) |case| {
        // Only the first missing one runs; `inline for` still compiles the
        // others, which is what keeps each declaration shape typechecked.
        if (exercised == null) {
            var rows = try drv.query(
                "SELECT 1 FROM pg_extension WHERE extname = $1",
                &.{.{ .string = case.extension }},
            );
            defer rows.deinit();
            const installed = rows.next() != null;
            if (rows.nextError()) |err| return err;

            if (!installed) {
                exercised = case.extension;

                // A table of that name may be left over from an earlier run of
                // this test; the check that matters is that *this* run does not
                // create it.
                _ = try drv.exec("DROP TABLE IF EXISTS " ++ case.table ++ " CASCADE", &.{});
                // Cleanup, registered so the `defer`s run table-then-extension:
                // an extension a column still references cannot be dropped, so
                // the reverse order would leak it into the shared test database
                // and quietly turn a later run into a skip.
                defer _ = drv.exec("DROP EXTENSION IF EXISTS " ++ case.extension, &.{}) catch {};
                defer _ = drv.exec("DROP TABLE IF EXISTS " ++ case.table ++ " CASCADE", &.{}) catch {};

                const history_before = try migrationHistoryRows(&drv);

                // The refused run: a named error (not the server's own, which
                // says neither "extension" nor which one), and nothing written —
                // the target table stays absent and the history table gains no
                // row, so a fixed environment can simply re-run it.
                try testing.expectError(
                    error.MissingPostgresExtension,
                    migrate.migrateSchema(allocator, drv.asDriver(), case.infos),
                );
                try testing.expect(!try pgRelationExists(&drv, case.table));
                try testing.expectEqual(history_before, try migrationHistoryRows(&drv));

                // The line names the extension *and* the statement that fixes
                // it, which is the whole deliverable.
                try testing.expectEqual(@as(usize, 1), LogCapture.occurrences("PostgreSQL extension '" ++ case.extension ++ "'"));
                try testing.expectEqual(@as(usize, 1), LogCapture.occurrences("CREATE EXTENSION IF NOT EXISTS " ++ case.extension ++ ";"));

                // Now the fix the line named. A server whose extension files are
                // not installed, or a role without the privilege, skips the rest:
                // the refused half above is the part that holds everywhere.
                const create_ext = try allocator.print("CREATE EXTENSION IF NOT EXISTS {s}", .{case.extension});
                defer allocator.free(create_ext);
                _ = drv.exec(create_ext, &.{}) catch return error.SkipZigTest;

                // The same migration now goes through — so what stopped it was
                // the extension, not the schema — and the column really is the
                // extension's type.
                try migrate.migrateSchema(allocator, drv.asDriver(), case.infos);
                try testing.expect(try pgRelationExists(&drv, case.table));

                const col = try pgCatalogType(allocator, &drv, case.table, case.column);
                defer freePgCatalogType(allocator, col);
                try testing.expectEqualStrings("USER-DEFINED", col.data_type);
                try testing.expectEqualStrings(case.udt, col.udt_name);
            }
        }
    }

    // Every candidate is installed on this database, so there is no missing
    // extension to refuse on. Said out loud rather than passed over: the
    // deterministic coverage of that branch is the stub test in `migrate.zig`,
    // which answers `pg_extension` itself, and this case is the one that
    // exercises a real server.
    if (exercised == null) {
        std.log.warn("zent: every candidate extension is installed on this server; the missing-extension case is covered by the stub test in migrate.zig", .{});
        return error.SkipZigTest;
    }
}

test "Postgres: a ?-style raw statement runs after translatePlaceholdersAlloc" {
    // The consumer-facing escape hatch, end to end: `?` is not portable (it is
    // SQLite/MySQL's own placeholder, and PostgreSQL reads it as a literal), so
    // the documented port is translate-then-execute. This pins that the pair
    // actually works against a server rather than only against the unit tests'
    // expected strings — a translation that only *looks* right is exactly the
    // failure mode that costs a consumers' afternoon.
    const allocator = std.testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS zent_pg_ph_test", &.{});
    _ = try drv.exec(
        \\CREATE TABLE zent_pg_ph_test (
        \\  id SERIAL PRIMARY KEY,
        \\  note TEXT NOT NULL,
        \\  amount INT NOT NULL
        \\)
    , &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_pg_ph_test", &.{}) catch {};

    // A `?` inside the literal is data, and proves the scan rather than a blind
    // replace: a rewritten literal would insert "why$1".
    const written_with_question_marks =
        "INSERT INTO zent_pg_ph_test (note, amount) VALUES ('why?', ?)";
    const translated = try zent.sql_dialect.translatePlaceholdersAlloc(
        zent.sql_dialect.Dialect.postgres,
        allocator,
        written_with_question_marks,
    );
    defer allocator.free(translated);
    try testing.expectEqualStrings(
        "INSERT INTO zent_pg_ph_test (note, amount) VALUES ('why?', $1)",
        translated,
    );
    _ = try drv.exec(translated, &.{.{ .int = 7 }});

    var rows = try drv.query("SELECT note, amount FROM zent_pg_ph_test", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqualStrings("why?", row.getText(0).?);
    try testing.expectEqual(@as(i64, 7), row.getInt(1).?);
}

test "Postgres: Modify GroupBy Aggregate ScanStrict report DTO" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const Order = schema("PgModOrder", .{
        .fields = &.{ field.String("status"), field.Int("amount") },
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_mod_order CASCADE", &.{}) catch {};
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    inline for (.{ .{ "paid", @as(i64, 10) }, .{ "paid", @as(i64, 5) }, .{ "open", @as(i64, 100) } }) |spec| {
        var b = try client.pg_mod_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("status", spec[0]);
        _ = try b.setFieldValue("amount", spec[1]);
        var row = try b.Save();
        defer client.pg_mod_order.deinitRow(&row);
    }

    const Report = struct {
        status: []const u8 = "",
        total: i64 = 0,
    };
    var q = client.pg_mod_order.Query();
    defer q.deinit();
    _ = try q.GroupBy(&.{"status"});
    _ = try q.Aggregate(&.{zent.codegen.AggExpr.sum("amount", "total")});
    var rows = try q.ScanStrict(Report);
    defer client.pg_mod_order.deinitScanRows(Report, &rows);
    try testing.expectEqual(@as(usize, 2), rows.items.len);
    var paid: ?i64 = null;
    var open: ?i64 = null;
    for (rows.items) |r| {
        if (std.mem.eql(u8, r.status, "paid")) paid = r.total;
        if (std.mem.eql(u8, r.status, "open")) open = r.total;
    }
    try testing.expectEqual(@as(i64, 15), paid.?);
    try testing.expectEqual(@as(i64, 100), open.?);
}

test "Postgres: Modify appendSelectAs + selectValue" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const User = schema("PgValUser", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });
    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_val_user CASCADE", &.{}) catch {};
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    {
        var b = try client.pg_val_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "alice");
        _ = try b.setFieldValue("age", @as(i64, 30));
        var row = try b.Save();
        defer client.pg_val_user.deinitRow(&row);
    }

    var q = client.pg_val_user.Query();
    defer q.deinit();
    _ = q.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *zent.sql.Selector) anyerror!void {
            _ = try s.appendSelectAs("LENGTH(name)", "name_length");
        }
    }.modify);
    const maybe = try q.First();
    try testing.expect(maybe != null);
    var row = maybe.?;
    defer client.pg_val_user.deinitRow(&row);
    const v = try client.pg_val_user.selectValue(&row, "name_length");
    try testing.expectEqual(@as(i64, 5), v.int);
    try testing.expectError(error.ValueNotSelected, client.pg_val_user.selectValue(&row, "missing"));
}

test "Postgres: Update.Modify as+join multi-table SET" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const Customer = schema("PgUpdCustomer", .{
        .fields = &.{field.String("name")},
    });
    const Order = schema("PgUpdOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.String("status"), field.Int("amount") },
        .edges = &.{edge.From("buyer", Customer).Field("buyer_id")},
    });
    const graph = comptime buildGraph(&.{ Customer, Order });
    const infos = graph.types;
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    defer {
        _ = drv.exec("DROP TABLE IF EXISTS pg_upd_order CASCADE", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS pg_upd_customer CASCADE", &.{}) catch {};
    }
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var cust = blk: {
        var b = try client.pg_upd_customer.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "acme");
        break :blk try b.Save();
    };
    defer client.pg_upd_customer.deinitRow(&cust);

    {
        var b = try client.pg_upd_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", cust.id);
        _ = try b.setFieldValue("status", "open");
        _ = try b.setFieldValue("amount", @as(i64, 10));
        var row = try b.Save();
        defer client.pg_upd_order.deinitRow(&row);
    }

    var u = client.pg_upd_order.Update();
    defer u.deinit();
    _ = u.Modify(null, struct {
        fn modify(_: ?*anyopaque, b: *zent.sql.UpdateBuilder) anyerror!void {
            _ = b.as("o");
            _ = try b.join(.{
                .kind = .inner,
                .table = .{ .name = "pg_upd_customer", .alias = "c" },
                .on_columns = .{
                    .left = "buyer_id",
                    .left_qualifier = "o",
                    .right = "id",
                    .right_qualifier = "c",
                },
            });
            _ = try b.set("o.status", .{ .string = "paid" });
            _ = try b.where(zent.sql.EQ("c.name", .{ .string = "acme" }));
        }
    }.modify);
    const n = try u.Save();
    try testing.expectEqual(@as(usize, 1), n);

    var q = client.pg_upd_order.Query();
    defer q.deinit();
    var row = (try q.First()).?;
    defer client.pg_upd_order.deinitRow(&row);
    try testing.expectEqualStrings("paid", row.status);
}

test "Postgres: pool session reset clears leftover SET and temp table" {
    const allocator = testing.allocator;
    var probe = connect(allocator) catch |err| return skipIfNoServer(err);
    probe.close();

    var pool = try ConnPool(PostgresDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !PostgresDriver {
                if (std.process.Environ.getPosix(std.testing.environ, "PG_DSN")) |dsn| {
                    return PostgresDriver.connect(a, dsn);
                }
                const user = std.process.Environ.getPosix(std.testing.environ, "USER") orelse "n0x";
                const conninfo = try a.print("host=localhost dbname=zent_test user={s}", .{user});
                defer a.free(conninfo);
                return PostgresDriver.connect(a, conninfo);
            }
        }.f,
        .min_connections = 1,
        .max_connections = 1,
        .health_check_on_borrow = false,
        .max_retries = 0,
    });
    defer pool.deinit();

    {
        const conn = try pool.borrow();
        try testing.expect(conn.cache != null);
        // HeliosDB Nano accepts SET/SHOW but treats RESET ALL as a silent
        // no-op, and to_regclass is missing. Those are PostgreSQL session
        // features, not a pool regression — skip rather than fail the wire
        // baseline. Release before returning: a skipped borrow still belongs
        // to the pool.
        _ = conn.exec("SET statement_timeout = '1234ms'", &.{}) catch {
            pool.release(conn);
            return error.SkipZigTest;
        };
        _ = conn.exec("RESET ALL", &.{}) catch {
            pool.release(conn);
            return error.SkipZigTest;
        };
        {
            var reset_probe = conn.query("SHOW statement_timeout", &.{}) catch {
                pool.release(conn);
                return error.SkipZigTest;
            };
            defer reset_probe.deinit();
            const prow = reset_probe.next() orelse {
                pool.release(conn);
                return error.NoRow;
            };
            if (reset_probe.nextError()) |err| {
                pool.release(conn);
                return err;
            }
            const shown = prow.getText(0) orelse {
                pool.release(conn);
                return error.UnexpectedNull;
            };
            if (std.mem.eql(u8, shown, "1234ms")) {
                pool.release(conn);
                return error.SkipZigTest;
            }
        }
        _ = conn.exec("SET statement_timeout = '1234ms'", &.{}) catch {
            pool.release(conn);
            return error.SkipZigTest;
        };
        _ = conn.exec("CREATE TEMP TABLE leak_pool_reset (id INT)", &.{}) catch {
            pool.release(conn);
            return error.SkipZigTest;
        };
        pool.release(conn);
    }
    {
        const conn = try pool.borrow();
        defer pool.release(conn);
        var rows = conn.query("SHOW statement_timeout", &.{}) catch return error.SkipZigTest;
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        if (rows.nextError()) |err| return err;
        const timeout = row.getText(0) orelse return error.UnexpectedNull;
        try testing.expect(!std.mem.eql(u8, timeout, "1234ms"));

        var temp = conn.query("SELECT to_regclass('pg_temp.leak_pool_reset') IS NULL", &.{}) catch return error.SkipZigTest;
        defer temp.deinit();
        const trow = temp.next() orelse return error.NoRow;
        if (temp.nextError()) |err| return err;
        if (trow.getBool(0)) |b| {
            try testing.expect(b);
        } else if (trow.getText(0)) |t| {
            try testing.expect(std.mem.eql(u8, t, "t") or std.mem.eql(u8, t, "true"));
        } else return error.UnexpectedNull;
    }
}

test "Postgres: pool reset evicts prepared cache by default and keeps it when opted in" {
    const allocator = testing.allocator;
    var probe = connect(allocator) catch |err| return skipIfNoServer(err);
    defer probe.close();
    // Partial PG-wire servers may not implement DEALLOCATE ALL.
    _ = probe.exec("DEALLOCATE ALL", &.{}) catch return error.SkipZigTest;

    const connectFn = struct {
        fn f(a: std.mem.Allocator) !PostgresDriver {
            if (std.process.Environ.getPosix(std.testing.environ, "PG_DSN")) |dsn| {
                return PostgresDriver.connect(a, dsn);
            }
            const user = std.process.Environ.getPosix(std.testing.environ, "USER") orelse "n0x";
            const conninfo = try a.print("host=localhost dbname=zent_test user={s}", .{user});
            defer a.free(conninfo);
            return PostgresDriver.connect(a, conninfo);
        }
    }.f;

    // Default: a release evicts the cache, so the next borrow re-prepares the
    // same parameterised SQL (issue #14's reproduction shape).
    {
        var pool = try ConnPool(PostgresDriver).init(allocator, .{
            .connect = connectFn,
            .min_connections = 1,
            .max_connections = 1,
            .health_check_on_borrow = false,
            .statement_cache = true,
            .reset_session_on_release = true,
        });
        defer pool.deinit();

        {
            const conn = try pool.borrow();
            defer pool.release(conn);
            _ = try conn.exec("SELECT $1::int", &.{.{ .int = 1 }});
        }
        const first = pool.stats();
        try testing.expectEqual(@as(usize, 1), first.cache_prepares);
        try testing.expectEqual(@as(usize, 0), first.cache_hits);
        try testing.expect(first.cache_invalidations >= 1);

        {
            const conn = try pool.borrow();
            defer pool.release(conn);
            var rows = try conn.query("SELECT $1::int", &.{.{ .int = 2 }});
            defer rows.deinit();
            const row = rows.next() orelse return error.NoRow;
            if (rows.nextError()) |err| return err;
            try testing.expectEqual(@as(i64, 2), row.getInt(0) orelse return error.UnexpectedNull);
        }
        const second = pool.stats();
        try testing.expectEqual(@as(usize, 2), second.cache_prepares);
        try testing.expectEqual(@as(usize, 0), second.cache_hits);
    }

    // Opt-in: release still resets the session, but the named statement stays
    // cached and the next borrow hits it instead of re-preparing.
    {
        var pool = try ConnPool(PostgresDriver).init(allocator, .{
            .connect = connectFn,
            .min_connections = 1,
            .max_connections = 1,
            .health_check_on_borrow = false,
            .statement_cache = true,
            .reset_session_on_release = true,
            .preserve_prepared_on_reset = true,
        });
        defer pool.deinit();

        {
            const conn = try pool.borrow();
            defer pool.release(conn);
            _ = try conn.exec("SELECT $1::int", &.{.{ .int = 1 }});
        }
        const first = pool.stats();
        try testing.expectEqual(@as(usize, 1), first.cache_prepares);
        try testing.expectEqual(@as(usize, 0), first.cache_invalidations);

        {
            const conn = try pool.borrow();
            defer pool.release(conn);
            var rows = try conn.query("SELECT $1::int", &.{.{ .int = 2 }});
            defer rows.deinit();
            const row = rows.next() orelse return error.NoRow;
            if (rows.nextError()) |err| return err;
            try testing.expectEqual(@as(i64, 2), row.getInt(0) orelse return error.UnexpectedNull);
        }
        const second = pool.stats();
        try testing.expectEqual(@as(usize, 1), second.cache_prepares);
        try testing.expect(second.cache_hits >= 1);
        try testing.expectEqual(@as(usize, 0), second.cache_invalidations);
    }
}

test "PostgreSQL: Tx.savepoint / savepointRollback / savepointRelease round-trip" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    _ = try drv.exec("DROP TABLE IF EXISTS zent_pg_sp_tx", &.{});
    _ = try drv.exec("CREATE TABLE zent_pg_sp_tx (id INT PRIMARY KEY)", &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_pg_sp_tx", &.{}) catch {};

    var tx = try drv.beginTx();
    defer tx.deinit();

    _ = try tx.exec("INSERT INTO zent_pg_sp_tx (id) VALUES (1)", &.{});
    try tx.savepoint("sp1");
    _ = try tx.exec("INSERT INTO zent_pg_sp_tx (id) VALUES (2)", &.{});
    try tx.savepointRollback("sp1");
    _ = try tx.exec("INSERT INTO zent_pg_sp_tx (id) VALUES (3)", &.{});
    try tx.savepointRelease("sp1");
    try tx.commit();

    try testing.expectError(error.TxFailed, tx.savepoint("sp_after"));

    var rows = try drv.query("SELECT id FROM zent_pg_sp_tx ORDER BY id", &.{});
    defer rows.deinit();
    const r1 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 1), r1.getInt(0).?);
    const r2 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 3), r2.getInt(0).?);
    try testing.expect(rows.next() == null);
    try testing.expect(rows.nextError() == null);
}

fn isHeliosDB(drv: *zent.sql_postgres.PostgresDriver) bool {
    var rows = drv.query("SELECT version()", &.{}) catch return false;
    defer rows.deinit();
    const row = rows.next() orelse return false;
    const ver = row.getText(0) orelse return false;
    return std.mem.indexOf(u8, ver, "HeliosDB") != null;
}

test "PostgreSQL: binary wire protocol (resultFormat=1) round-trips all scalar, bytea, jsonb, uuid, temporal, and numeric types" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();
    if (isHeliosDB(&drv)) return error.SkipZigTest;

    drv.setResultFormat(.binary);
    defer drv.setResultFormat(.text);

    var rows = try drv.query(
        \\SELECT
        \\  true,
        \\  42::INT2,
        \\  100000::INT4,
        \\  9000000000000::INT8,
        \\  1.5::FLOAT4,
        \\  -3.14159265::FLOAT8,
        \\  '-12345.6700'::NUMERIC(12,4),
        \\  'hello world'::TEXT,
        \\  '{"k":1}'::JSONB,
        \\  'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::UUID,
        \\  '2025-01-15'::DATE,
        \\  '2025-01-15 10:30:05.25'::TIMESTAMP,
        \\  '\x00deadbeef'::BYTEA,
        \\  NULL::INT4,
        \\  '10:30:05.25+08'::TIMETZ,
        \\  'infinity'::DATE,
        \\  '-infinity'::TIMESTAMPTZ,
        \\  0.1::FLOAT4,
        \\  '0001-01-01 BC'::DATE,
        \\  '1 day 2 hours'::INTERVAL,
        \\  '127.0.0.1'::INET,
        \\  '10.0.0.0/8'::CIDR,
        \\  1.5::NUMERIC(600, 550)
    , &.{});
    defer rows.deinit();

    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(?bool, true), row.getBool(0));
    try testing.expectEqual(@as(?i64, 42), row.getInt(1));
    try testing.expectEqual(@as(?i64, 100000), row.getInt(2));
    try testing.expectEqual(@as(?i64, 9_000_000_000_000), row.getInt(3));
    try testing.expectApproxEqAbs(@as(f64, 1.5), row.getFloat(4).?, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, -3.14159265), row.getFloat(5).?, 1e-9);
    try testing.expectEqualStrings("-12345.6700", row.getText(6).?);
    try testing.expectEqualStrings("hello world", row.getText(7).?);
    try testing.expectEqualStrings("{\"k\": 1}", row.getText(8).?);
    try testing.expectEqualStrings("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11", row.getText(9).?);
    try testing.expectEqualStrings("2025-01-15", row.getText(10).?);
    try testing.expectEqualStrings("2025-01-15 10:30:05.25", row.getText(11).?);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0xde, 0xad, 0xbe, 0xef }, row.getBlob(12).?);
    try testing.expect(row.isNull(13));
    try testing.expectEqual(zent.sql_driver.ColumnType.null, row.columnType(13));
    try testing.expectEqual(zent.sql_driver.ColumnType.blob, row.columnType(12));
    try testing.expectEqualStrings("10:30:05.25+08", row.getText(14).?);
    try testing.expectEqualStrings("infinity", row.getText(15).?);
    try testing.expectEqualStrings("-infinity", row.getText(16).?);
    try testing.expectEqualStrings("0.1", row.getText(17).?);
    try testing.expectEqualStrings("0001-01-01 BC", row.getText(18).?);
    try testing.expectEqualStrings("1 day 02:00:00", row.getText(19).?);
    try testing.expectEqualStrings("127.0.0.1", row.getText(20).?);
    try testing.expectEqualStrings("10.0.0.0/8", row.getText(21).?);
    try testing.expectApproxEqAbs(@as(f64, 1.5), row.getFloat(22).?, 1e-12);
    try testing.expect(rows.next() == null);
    try testing.expect(rows.nextError() == null);
}

test "PostgreSQL: COPY FROM STDIN bulk ingestion and streaming CopyIn round-trip" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();
    if (isHeliosDB(&drv)) return error.SkipZigTest;

    _ = try drv.exec("DROP TABLE IF EXISTS zent_pg_copy_test", &.{});
    _ = try drv.exec(
        \\CREATE TABLE zent_pg_copy_test (
        \\  id BIGINT PRIMARY KEY,
        \\  active BOOLEAN NOT NULL,
        \\  score DOUBLE PRECISION,
        \\  note TEXT,
        \\  raw BYTEA
        \\)
    , &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_pg_copy_test", &.{}) catch {};

    const cols = [_][]const u8{ "id", "active", "score", "note", "raw" };
    const r0 = [_]zent.sql.Value{ .{ .int = 1 }, .{ .bool = true }, .{ .float = 9.5 }, .{ .string = "line1\nwith\ttab\\slash" }, .{ .bytes = "\x00\xde\xad" } };
    const r1 = [_]zent.sql.Value{ .{ .int = 2 }, .{ .bool = false }, .null, .null, .null };
    const batch = [_][]const zent.sql.Value{ &r0, &r1 };

    const inserted = try drv.copyFrom("zent_pg_copy_test", &cols, &batch);
    try testing.expectEqual(@as(usize, 2), inserted);

    // Dotted column names are rejected before issuing COPY
    try testing.expectError(error.QueryFailed, drv.beginCopyIn("zent_pg_copy_test", &.{"zent_pg_copy_test.id"}));

    // Streaming CopyIn for a third row via schema-qualified table name (including an extreme-magnitude float)
    {
        var stream = try drv.beginCopyIn("public.zent_pg_copy_test", &cols);
        defer stream.deinit();
        try stream.writeRow(&.{ .{ .int = 3 }, .{ .bool = true }, .{ .float = 1e100 }, .{ .string = "streamed" }, .{ .bytes = "ok" } });
        try testing.expectEqual(@as(usize, 1), try stream.finish());
    }

    // Abort mid-stream leaves connection healthy for subsequent queries
    {
        var aborted = try drv.beginCopyIn("zent_pg_copy_test", &cols);
        defer aborted.deinit();
        try aborted.writeRow(&.{ .{ .int = 99 }, .{ .bool = false }, .null, .{ .string = "rolled_back" }, .null });
        aborted.abort();
    }

    var rows = try drv.query("SELECT id, active, score, note, raw FROM zent_pg_copy_test ORDER BY id", &.{});
    defer rows.deinit();

    const row1 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(?i64, 1), row1.getInt(0));
    try testing.expectEqual(@as(?bool, true), row1.getBool(1));
    try testing.expectApproxEqAbs(@as(f64, 9.5), row1.getFloat(2).?, 1e-9);
    try testing.expectEqualStrings("line1\nwith\ttab\\slash", row1.getText(3).?);
    try testing.expectEqualSlices(u8, "\x00\xde\xad", row1.getBlob(4).?);

    const row2 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(?i64, 2), row2.getInt(0));
    try testing.expectEqual(@as(?bool, false), row2.getBool(1));
    try testing.expect(row2.isNull(2));
    try testing.expect(row2.isNull(3));
    try testing.expect(row2.isNull(4));

    const row3 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(?i64, 3), row3.getInt(0));
    try testing.expectApproxEqRel(@as(f64, 1e100), row3.getFloat(2).?, 1e-9);
    try testing.expectEqualStrings("streamed", row3.getText(3).?);
    try testing.expectEqualSlices(u8, "ok", row3.getBlob(4).?);

    try testing.expect(rows.next() == null);
    try testing.expect(rows.nextError() == null);
}

test "PostgreSQL: reverse.generateFromDriver preserves custom PK and PG array types" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();
    if (isHeliosDB(&drv)) return error.SkipZigTest;

    _ = try drv.exec("DROP TABLE IF EXISTS zent_rev_orders", &.{});
    _ = try drv.exec(
        \\CREATE TABLE zent_rev_orders (
        \\  order_id UUID PRIMARY KEY,
        \\  tags TEXT[],
        \\  total NUMERIC(12, 2) NOT NULL
        \\)
    , &.{});
    defer _ = drv.exec("DROP TABLE IF EXISTS zent_rev_orders", &.{}) catch {};

    const zig_src = try zent.migrate.reverse.generateFromDriver(allocator, drv.asDriver(), .{});
    defer allocator.free(zig_src);

    try testing.expect(std.mem.indexOf(u8, zig_src, "pub const ZentRevOrders = Schema(\"ZentRevOrders\", .{") != null);
    try testing.expect(std.mem.indexOf(u8, zig_src, ".pk = \"order_id\",") != null);
    try testing.expect(std.mem.indexOf(u8, zig_src, "field.UUID(\"order_id\"),") != null);
    try testing.expect(std.mem.indexOf(u8, zig_src, "field.Other(\"tags\", \"text[]\").Optional(),") != null);
    try testing.expect(std.mem.indexOf(u8, zig_src, "field.Decimal(\"total\"),") != null);
}

test "Postgres: renderScoped binds head and tenant args to distinct $N placeholders (#17)" {
    const allocator = testing.allocator;
    var drv = connect(allocator) catch |err| return skipIfNoServer(err);
    defer drv.close();

    const ItemBase = schema("PgRenderScopedItem", .{
        .fields = &.{
            field.String("code"),
            field.Int("app_id"),
            field.Int("amount"),
        },
    });
    const graph = comptime buildGraph(&.{ItemBase});
    const infos = graph.types;

    _ = try drv.exec("DROP TABLE IF EXISTS pg_render_scoped_item CASCADE", &.{});
    try Client.createAllTables(allocator, infos, drv.asDriver());
    defer _ = drv.exec("DROP TABLE IF EXISTS pg_render_scoped_item CASCADE", &.{}) catch {};

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    // Seed tenants with the SAME amount so a swapped parameter shows up immediately.
    for ([_]struct { code: []const u8, app: i64 }{
        .{ .code = "t-one", .app = 9999 },
        .{ .code = "t-two", .app = 2 },
    }) |seed| {
        var b = try client.pg_render_scoped_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("code", seed.code);
        _ = try b.setFieldValue("app_id", seed.app);
        _ = try b.setFieldValue("amount", 100);
        var e = try b.Save();
        defer client.pg_render_scoped_item.deinitRow(&e);
    }

    var tenant: i64 = 9999;
    try Client.UseInterceptor(infos, &client, .{
        .ctx = &tenant,
        .intercept = struct {
            fn f(ctx: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
                const id: *i64 = @ptrCast(@alignCast(ctx.?));
                try view.whereEq("app_id", .{ .int = id.* });
            }
        }.f,
    });

    var scope = try zent.scope.forClient(infos, "pg_render_scoped_item", &client.pg_render_scoped_item, .{ .alias = "o" });
    defer scope.deinit();
    var q = try zent.scope.renderScoped(scope, allocator, "SELECT o.code, o.app_id FROM pg_render_scoped_item o WHERE o.amount >= ?", &.{.{ .int = 50 }}, true);
    defer q.deinit(allocator);
    try testing.expect(std.mem.indexOf(u8, q.sql, "$1") != null);
    try testing.expect(std.mem.indexOf(u8, q.sql, "$2") != null);
    try testing.expectEqual(@as(usize, 2), q.args.len);

    // Scope built BEFORE tenant switched to 2; q holds bound value 9999 for $2.
    tenant = 2;
    {
        var rows = try drv.query(q.sql, q.args);
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("t-one", row.getText(0).?);
        try testing.expectEqual(@as(i64, 9999), row.getInt(1).?);
        try testing.expect(rows.next() == null);
        if (rows.nextError()) |err| return err;
    }

    // Fresh scope for tenant 2: same amount threshold must only return t-two.
    var scope2 = try zent.scope.forClient(infos, "pg_render_scoped_item", &client.pg_render_scoped_item, .{ .alias = "o" });
    defer scope2.deinit();
    var q2 = try zent.scope.renderScoped(scope2, allocator, "SELECT o.code FROM pg_render_scoped_item o WHERE o.amount >= ?", &.{.{ .int = 50 }}, true);
    defer q2.deinit(allocator);
    {
        var rows = try drv.query(q2.sql, q2.args);
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("t-two", row.getText(0).?);
        try testing.expect(rows.next() == null);
        if (rows.nextError()) |err| return err;
    }

    // Also exercise renderArgs with nullable parameters on real libpq binding.
    // PG needs a type hint on a bare `$1 IS NULL` parameter (`?::int8`).
    const nil_opt: ?i64 = null;
    var ra = try sql_statement.renderArgs(zent.sql_dialect.Dialect.postgres, allocator, "SELECT count(*) FROM pg_render_scoped_item WHERE (?::int8 IS NULL OR app_id = ?)", .{ nil_opt, @as(i64, 2) });
    defer ra.deinit(allocator);
    {
        var rows = try drv.query(ra.sql, ra.args);
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqual(@as(i64, 2), row.getInt(0).?);
        if (rows.nextError()) |err| return err;
    }
    const some_opt: ?i64 = 2;
    var ra2 = try sql_statement.renderArgs(zent.sql_dialect.Dialect.postgres, allocator, "SELECT count(*) FROM pg_render_scoped_item WHERE (?::int8 IS NULL OR app_id = ?)", .{ some_opt, @as(i64, 2) });
    defer ra2.deinit(allocator);
    {
        var rows = try drv.query(ra2.sql, ra2.args);
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqual(@as(i64, 1), row.getInt(0).?);
        if (rows.nextError()) |err| return err;
    }
}
