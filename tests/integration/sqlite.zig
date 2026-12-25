//! Integration tests for the SQLite driver.
//! Tests the full CRUD flow plus transactions and edge cases.

const std = @import("std");
const zent = @import("zent");
const SQLiteDriver = zent.sql_sqlite.SQLiteDriver;
const ConnPool = zent.sql_pool.ConnPool;
const sql_statement = zent.sql_statement;
const Dialect = zent.sql_dialect.Dialect;
const scanRow = zent.sql_scan.scanRow;
const buildGraph = zent.codegen.graph.buildGraph;
const Client = zent.codegen.client;
const migrate = zent.sql_schema;
const field = zent.core.field;
const index = zent.core.index;
const edge = zent.core.edge;
const schema = zent.core.schema.Schema;
const testing = std.testing;

test "SQLite: CREATE TABLE and INSERT" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, price REAL, qty INTEGER)", &.{});

    const res = try drv.exec("INSERT INTO items (name, price, qty) VALUES (?, ?, ?)", &.{
        .{ .string = "widget" },
        .{ .float = 9.99 },
        .{ .int = 42 },
    });
    try testing.expectEqual(@as(usize, 1), res.rows_affected);
    try testing.expect(res.last_insert_id != null);
    try testing.expect(res.last_insert_id.? > 0);
}

test "SQLite: basic SELECT" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, age INTEGER)", &.{});
    _ = try drv.exec("INSERT INTO users VALUES (1, 'alice', 30)", &.{});
    _ = try drv.exec("INSERT INTO users VALUES (2, 'bob', 25)", &.{});

    var rows = try drv.query("SELECT id, name, age FROM users ORDER BY id", &.{});
    defer rows.deinit();

    // alice
    const row1 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 1), row1.getInt(0).?);
    try testing.expectEqualStrings("alice", row1.getText(1).?);
    try testing.expectEqual(@as(i64, 30), row1.getInt(2).?);

    // bob
    const row2 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 2), row2.getInt(0).?);
    try testing.expectEqualStrings("bob", row2.getText(1).?);
    try testing.expectEqual(@as(i64, 25), row2.getInt(2).?);

    // no more rows
    try testing.expect(rows.next() == null);
}

test "SQLite: parameterized query" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (id INTEGER, name TEXT)", &.{});
    _ = try drv.exec("INSERT INTO t VALUES (1, 'hello')", &.{});
    _ = try drv.exec("INSERT INTO t VALUES (2, 'world')", &.{});

    var rows = try drv.query("SELECT name FROM t WHERE id = ?", &.{.{ .int = 2 }});
    defer rows.deinit();

    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqualStrings("world", row.getText(0).?);
    try testing.expect(rows.next() == null);
}

test "SQLite: NULL handling" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (id INTEGER, val INTEGER)", &.{});
    _ = try drv.exec("INSERT INTO t VALUES (1, NULL)", &.{});
    _ = try drv.exec("INSERT INTO t VALUES (2, 42)", &.{});

    var rows = try drv.query("SELECT id, val FROM t ORDER BY id", &.{});
    defer rows.deinit();

    const row1 = rows.next() orelse return error.NoRow;
    try testing.expect(row1.isNull(1));
    try testing.expect(row1.getInt(1) == null);

    const row2 = rows.next() orelse return error.NoRow;
    try testing.expect(!row2.isNull(1));
    try testing.expectEqual(@as(i64, 42), row2.getInt(1).?);
}

test "SQLite: UPDATE" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (id INTEGER, val TEXT)", &.{});
    _ = try drv.exec("INSERT INTO t VALUES (1, 'old')", &.{});

    const res = try drv.exec("UPDATE t SET val = ? WHERE id = ?", &.{ .{ .string = "new" }, .{ .int = 1 } });
    try testing.expectEqual(@as(usize, 1), res.rows_affected);

    var rows = try drv.query("SELECT val FROM t WHERE id = 1", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqualStrings("new", row.getText(0).?);
}

test "SQLite: DELETE" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (id INTEGER)", &.{});
    _ = try drv.exec("INSERT INTO t VALUES (1)", &.{});
    _ = try drv.exec("INSERT INTO t VALUES (2)", &.{});

    const res = try drv.exec("DELETE FROM t WHERE id = ?", &.{.{ .int = 1 }});
    try testing.expectEqual(@as(usize, 1), res.rows_affected);

    var rows = try drv.query("SELECT COUNT(*) FROM t", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 1), row.getInt(0).?);
}

test "SQLite: transaction commit" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (id INTEGER)", &.{});

    // Begin transaction
    var tx = try drv.beginTx();
    defer tx.deinit();
    _ = try tx.exec("INSERT INTO t VALUES (42)", &.{});
    _ = try tx.exec("INSERT INTO t VALUES (99)", &.{});
    try tx.commit();

    // Verify data persisted
    var rows = try drv.query("SELECT id FROM t ORDER BY id", &.{});
    defer rows.deinit();
    const row1 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 42), row1.getInt(0).?);
    const row2 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 99), row2.getInt(0).?);
}

test "SQLite: transaction rollback" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (id INTEGER)", &.{});

    var tx = try drv.beginTx();
    defer tx.deinit();
    _ = try tx.exec("INSERT INTO t VALUES (1)", &.{});
    try tx.rollback();

    var rows = try drv.query("SELECT COUNT(*) FROM t", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 0), row.getInt(0).?);
}

test "SQLite: scanRow primitive" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (val INTEGER)", &.{});
    _ = try drv.exec("INSERT INTO t VALUES (42)", &.{});

    var rows = try drv.query("SELECT val FROM t", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    const val = try scanRow(i64, allocator, row);
    try testing.expectEqual(@as(i64, 42), val);
}

test "SQLite: scanRow struct" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (id INTEGER, name TEXT, score REAL)", &.{});
    _ = try drv.exec("INSERT INTO t VALUES (1, 'alice', 95.5)", &.{});

    const MyStruct = struct {
        id: i64,
        name: []const u8,
        score: f64,
    };

    var rows = try drv.query("SELECT id, name, score FROM t", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    const val = try scanRow(MyStruct, allocator, row);
    defer allocator.free(val.name);
    try testing.expectEqual(@as(i64, 1), val.id);
    try testing.expectEqualStrings("alice", val.name);
    try testing.expectEqual(@as(f64, 95.5), val.score);
}

test "SQLite: BLOB roundtrip" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (id INTEGER, data BLOB)", &.{});
    const blob_data = &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    _ = try drv.exec("INSERT INTO t VALUES (1, ?)", &.{.{ .bytes = blob_data }});

    var rows = try drv.query("SELECT data FROM t WHERE id = 1", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    const result = row.getBlob(0).?;
    try testing.expectEqualSlices(u8, blob_data, result);
}

test "SQLite: column names" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE t (a INTEGER, b TEXT, c REAL)", &.{});
    _ = try drv.exec("INSERT INTO t VALUES (1, 'x', 1.0)", &.{});
    var rows = try drv.query("SELECT a, b, c FROM t", &.{});
    defer rows.deinit();

    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(usize, 3), row.columnCount());
    try testing.expectEqualStrings("a", row.columnName(0));
    try testing.expectEqualStrings("b", row.columnName(1));
    try testing.expectEqualStrings("c", row.columnName(2));
}

test "SQLite: SaveOrUpdate updates existing row" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const UpsertUser = schema("UpsertUser", .{
        .fields = &.{
            field.Int("score"),
        },
    });

    const graph = comptime buildGraph(&.{UpsertUser});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b1 = try client.upsert_user.Create();
    defer b1.deinit();
    _ = try b1.setFieldValue("id", @as(i64, 99));
    _ = try b1.setFieldValue("score", @as(i64, 100));
    _ = try b1.SaveOrUpdate();

    var b2 = try client.upsert_user.Create();
    defer b2.deinit();
    _ = try b2.setFieldValue("id", @as(i64, 99));
    _ = try b2.setFieldValue("score", @as(i64, 200));
    _ = try b2.SaveOrUpdate();

    var rows = try drv.query("SELECT score FROM upsert_user WHERE id = ?", &.{.{ .int = 99 }});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 200), row.getInt(0).?);
}

test "SQLite: Max/Min Rows deinit on numeric and empty paths" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const Product = schema("Product", .{
        .fields = &.{
            field.String("name"),
            field.Int("qty"),
            field.Float("price"),
        },
    });
    const EmptyProduct = schema("EmptyProduct", .{
        .fields = &.{
            field.String("name"),
            field.Int("qty"),
            field.Float("price"),
        },
    });

    const graph = comptime buildGraph(&.{ Product, EmptyProduct });
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Insert rows directly via SQL to avoid Entity cleanup.
    _ = try drv.exec("INSERT INTO product (name, qty, price) VALUES (?, ?, ?)", &.{
        .{ .string = "alice" },
        .{ .int = 3 },
        .{ .float = 1.50 },
    });
    _ = try drv.exec("INSERT INTO product (name, qty, price) VALUES (?, ?, ?)", &.{
        .{ .string = "charlie" },
        .{ .int = 7 },
        .{ .float = 9.99 },
    });
    _ = try drv.exec("INSERT INTO product (name, qty, price) VALUES (?, ?, ?)", &.{
        .{ .string = "bob" },
        .{ .int = 5 },
        .{ .float = 4.50 },
    });

    // Numeric aggregates.
    {
        var q = client.product.Query();
        defer q.deinit();
        const max_qty = try q.Max("qty");
        try testing.expect(max_qty == .int);
        try testing.expectEqual(@as(i64, 7), max_qty.int);

        var q2 = client.product.Query();
        defer q2.deinit();
        const min_price = try q2.Min("price");
        try testing.expect(min_price == .float);
        try testing.expectApproxEqAbs(@as(f64, 1.50), min_price.float, 1e-9);

        var q3 = client.product.Query();
        defer q3.deinit();
        const max_name = try q3.Max("name");
        defer if (max_name == .string) allocator.free(max_name.string);
        try testing.expect(max_name == .string);
        try testing.expectEqualStrings("charlie", max_name.string);
    }

    // Empty aggregate returns null.
    {
        var q = client.empty_product.Query();
        defer q.deinit();
        const max_name = try q.Max("name");
        try testing.expect(max_name == .null);

        var q2 = client.empty_product.Query();
        defer q2.deinit();
        const min_qty = try q2.Min("qty");
        try testing.expect(min_qty == .null);
    }
}

test "SQLite: JSON struct field arena is freed by deinitEntity" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const Settings = struct {
        theme: []const u8,
        notifications: bool,
    };

    const JsonUser = schema("JsonUser", .{
        .fields = &.{
            field.String("name"),
            field.JSON("settings", Settings),
        },
    });

    const graph = comptime buildGraph(&.{JsonUser});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b = try client.json_user.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("settings", Settings{ .theme = "dark", .notifications = true });
    var entity = try b.Save();

    try testing.expectEqualStrings("alice", entity.name);
    try testing.expectEqualStrings("dark", entity.settings.theme);
    try testing.expectEqual(true, entity.settings.notifications);
    try testing.expect(entity.json_arena != null);

    zent.codegen.deinitEntity(infos, infos[0], &entity, allocator);
}

test "SQLite: eager-loaded edge JSON is arena-owned and freed" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const Settings = struct { theme: []const u8, notes: []const u8 };
    const CarBase = schema("CarEager", .{
        .fields = &.{ field.String("model"), field.JSON("meta", Settings) },
    });
    const UserBase = schema("UserEager", .{
        .fields = &.{ field.String("name"), field.JSON("settings", Settings) },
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
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var ub = try client.user_eager.Create();
    defer ub.deinit();
    _ = try ub.setFieldValue("name", "u");
    _ = try ub.setFieldValue("settings", Settings{ .theme = "dark", .notes = "n1\nn2" });
    var u = try ub.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &u, allocator);

    var cb = try client.car_eager.Create();
    defer cb.deinit();
    _ = try cb.setFieldValue("model", "m");
    _ = try cb.setFieldValue("meta", Settings{ .theme = "red", .notes = "x\ny" });
    // user_eager_id is the NOT NULL FK column the To edge generated.
    _ = try cb.setFieldValue("user_eager_id", u.id);
    var c = try cb.Save();
    defer zent.codegen.deinitEntity(infos, infos[1], &c, allocator);

    // Eager-load cars (including their JSON) and deinit the parent: the
    // loaded edge items' json_arena must be freed too (leak check).
    var q = client.user_eager.Query();
    defer q.deinit();
    _ = try q.WithEdge("cars");
    var users = try q.All();
    defer {
        for (users.items) |*it| zent.codegen.deinitEntity(infos, infos[0], it, allocator);
        users.deinit();
    }
    try testing.expect(users.items.len == 1);
    try testing.expect(users.items[0].edges.cars != null);
    try testing.expect(users.items[0].edges.cars.?.len == 1);
    try testing.expectEqualStrings("x\ny", users.items[0].edges.cars.?[0].meta.notes);
}

test "SQLite: scan-path JSON is arena-owned and freed by deinitEntity" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const Settings = struct {
        theme: []const u8,
        notes: []const u8,
        notifications: bool,
    };
    const JsonUser = schema("JsonUserScan", .{
        .fields = &.{ field.String("name"), field.JSON("settings", Settings) },
    });
    const graph = comptime buildGraph(&.{JsonUser});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Create path (arena) is a prerequisite for the scan path below.
    var b = try client.json_user_scan.Create();
    defer b.deinit();
    // Escaped string forces std.json to allocate (zero-copy only for
    // unescaped short strings), exercising the arena ownership contract.
    _ = try b.setFieldValue("name", "alice");
    _ = try b.setFieldValue("settings", Settings{ .theme = "dark", .notes = "line1\nline2", .notifications = true });
    var saved = try b.Save();
    zent.codegen.deinitEntity(infos, infos[0], &saved, allocator);

    // Scan path: JSON must land in the entity's json_arena so a single
    // deinitEntity frees it (leak check catches regressions).
    var q = client.json_user_scan.Query();
    defer q.deinit();
    var users = try q.All();
    defer {
        for (users.items) |*u| zent.codegen.deinitEntity(infos, infos[0], u, allocator);
        users.deinit();
    }
    try testing.expect(users.items.len == 1);
    try testing.expect(users.items[0].json_arena != null);
    try testing.expectEqualStrings("dark", users.items[0].settings.theme);
    try testing.expectEqualStrings("line1\nline2", users.items[0].settings.notes);
    try testing.expectEqual(true, users.items[0].settings.notifications);
}

test "SQLite: migrateSchema is idempotent with zent_schema_migrations" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Pre-existing legacy table that needs columns added.
    _ = try drv.exec(
        "CREATE TABLE zent_sqlite_migration (id INTEGER PRIMARY KEY AUTOINCREMENT, score INTEGER NOT NULL)",
        &.{},
    );

    const SqliteMigration = schema("ZentSqliteMigration", .{
        .fields = &.{
            field.Int("score"),
            field.String("label"),
        },
        .indexes = &.{
            index.Named("idx_zent_sqlite_migration_score", &.{"score"}),
        },
    });
    const graph = comptime buildGraph(&.{SqliteMigration});

    // First migration adds the missing column and the missing index.
    try migrate.migrateSchema(allocator, drv.asDriver(), graph.types);

    // Count the rows recorded after the first run.
    var rows1 = try drv.query("SELECT COUNT(*) FROM zent_schema_migrations", &.{});
    defer rows1.deinit();
    const row1 = rows1.next() orelse return error.NoRow;
    const count_after_first: i64 = row1.getInt(0).?;
    try testing.expect(count_after_first > 0);

    // Capture every recorded version after the first run.
    var rows_versions1 = try drv.query(
        "SELECT version FROM zent_schema_migrations ORDER BY version",
        &.{},
    );
    defer rows_versions1.deinit();
    var first_versions = std.array_list.Managed(i64).init(allocator);
    defer first_versions.deinit();
    while (rows_versions1.next()) |r| {
        if (r.getInt(0)) |v| try first_versions.append(v);
    }
    if (rows_versions1.nextError()) |err| return err;
    const first_count = first_versions.items.len;
    const first_slice = try allocator.dupe(i64, first_versions.items);
    defer allocator.free(first_slice);

    // Second migration must not produce additional history rows for objects
    // that already exist; the live schema is authoritative, so duplicate
    // INSERTs are suppressed by ON CONFLICT DO NOTHING.
    try migrate.migrateSchema(allocator, drv.asDriver(), graph.types);

    var rows2 = try drv.query("SELECT COUNT(*) FROM zent_schema_migrations", &.{});
    defer rows2.deinit();
    const row2 = rows2.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, @intCast(first_count)), row2.getInt(0).?);

    // Versions recorded on the second run must match the first exactly.
    var rows_versions2 = try drv.query(
        "SELECT version FROM zent_schema_migrations ORDER BY version",
        &.{},
    );
    defer rows_versions2.deinit();
    var second_versions = std.array_list.Managed(i64).init(allocator);
    defer second_versions.deinit();
    while (rows_versions2.next()) |r| {
        if (r.getInt(0)) |v| try second_versions.append(v);
    }
    if (rows_versions2.nextError()) |err| return err;
    try testing.expectEqual(first_slice.len, second_versions.items.len);
    for (first_slice, second_versions.items) |a, b| {
        try testing.expectEqual(a, b);
    }

    // Confirm the actual schema is still as expected after two runs.
    var cols = try drv.query("PRAGMA table_info(zent_sqlite_migration)", &.{});
    defer cols.deinit();
    var found_label = false;
    while (cols.next()) |r| {
        if (std.mem.eql(u8, r.getText(1) orelse "", "label")) found_label = true;
    }
    if (cols.nextError()) |err| return err;
    try testing.expect(found_label);

    var idxs = try drv.query("PRAGMA index_list(zent_sqlite_migration)", &.{});
    defer idxs.deinit();
    var found_idx = false;
    while (idxs.next()) |r| {
        if (std.mem.eql(u8, r.getText(1) orelse "", "idx_zent_sqlite_migration_score")) found_idx = true;
    }
    if (idxs.nextError()) |err| return err;
    try testing.expect(found_idx);
}

test "SQLite: DDL rolled back on mid-transaction failure" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Helper that mirrors the errdefer tx.deinit() pattern in migrateSchema.
    // Returns a deliberate error after valid DDL to test that the errdefer
    // fires and rolls back all operations within the transaction.
    const run = struct {
        fn doit(d: *SQLiteDriver) !void {
            var tx = try d.beginTx();
            errdefer tx.deinit();

            _ = try tx.exec(
                "CREATE TABLE should_rollback (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)",
                &.{},
            );
            _ = try tx.exec(
                "INSERT INTO should_rollback (name) VALUES (?)",
                &.{.{ .string = "test-data" }},
            );

            // Force a mid-transaction failure to trigger the errdefer above.
            return error.ForceRollback;
        }
    }.doit;

    _ = run(&drv) catch {};

    // After the errdefer rollback, the table should not exist.
    var table_rows = try drv.query(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='should_rollback'",
        &.{},
    );
    defer table_rows.deinit();
    try testing.expect(table_rows.next() == null);
}

test "SQLite: migrateSchema rollback leaves neither schema nor history" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Helper that mimics the structure of migrateSchema: bootstrap the
    // history table outside the transaction, then run DDL + history writes
    // inside a transaction. Returns a deliberate error to force errdefer rollback.
    const doMigrate = struct {
        fn run(d: *SQLiteDriver) !void {
            // Bootstrap the history table outside the transaction (idempotent).
            _ = try d.exec(
                "CREATE TABLE IF NOT EXISTS zent_schema_migrations (version INTEGER PRIMARY KEY, applied_at INTEGER NOT NULL, checksum TEXT)",
                &.{},
            );

            var tx = try d.beginTx();
            errdefer tx.deinit();

            // Create an entity table (DDL inside transaction).
            _ = try tx.exec(
                \\CREATE TABLE IF NOT EXISTS rollback_entity (
                \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
                \\  name TEXT NOT NULL,
                \\  val INTEGER NOT NULL
                \\)
            , &.{});

            // Record a migration history row (DML inside transaction).
            _ = try tx.exec(
                "INSERT INTO zent_schema_migrations (version, applied_at, checksum) VALUES (?, ?, ?)",
                &.{ .{ .int = 100 }, .{ .int = 0 }, .null },
            );

            // Force a mid-transaction failure to trigger the errdefer above.
            return error.ForceRollback;
        }
    }.run;

    _ = doMigrate(&drv) catch {};

    // After the errdefer rollback:
    //   1. The entity table should not exist (DDL was rolled back).
    //   2. The history insert should not be visible (rolled back).
    var table_rows = try drv.query(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='rollback_entity'",
        &.{},
    );
    defer table_rows.deinit();
    try testing.expect(table_rows.next() == null);

    // History table itself exists (created outside the tx), but has zero rows.
    var hist_rows = try drv.query(
        "SELECT COUNT(*) FROM zent_schema_migrations",
        &.{},
    );
    defer hist_rows.deinit();
    const hist_row = hist_rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 0), hist_row.getInt(0).?);
}

test "SQLite: Deny policy blocks query and create" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Schema with AlwaysDeny policy
    const DenyEntity = schema("DenyEntity", .{
        .fields = &.{
            field.String("name"),
        },
        .policy = zent.privacy.AlwaysDeny,
    });

    const graph = comptime buildGraph(&.{DenyEntity});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Query should be denied (no privacy_ctx → null context triggers deny)
    {
        var q = client.deny_entity.Query();
        defer q.deinit();
        if (q.All()) |_| {
            return error.UnexpectedAllow;
        } else |err| {
            try testing.expectEqual(error.PrivacyDenied, err);
        }
    }

    // Create should be denied
    {
        var b = try client.deny_entity.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "test");
        if (b.Save()) |_| {
            return error.UnexpectedAllow;
        } else |err| {
            try testing.expectEqual(error.PrivacyDenied, err);
        }
    }

    // Delete should be denied
    {
        var d = client.deny_entity.Delete();
        defer d.deinit();
        _ = try d.Where(.{client.deny_entity.predicates.nameEQ(.{ .string = "test" })});
        if (d.Exec()) |_| {
            return error.UnexpectedAllow;
        } else |err| {
            try testing.expectEqual(error.PrivacyDenied, err);
        }
    }

    // Update should be denied
    {
        var u = client.deny_entity.Update();
        defer u.deinit();
        _ = try u.set("name", .{ .string = "x" });
        if (u.Save()) |_| {
            return error.UnexpectedAllow;
        } else |err| {
            try testing.expectEqual(error.PrivacyDenied, err);
        }
    }
}

test "SQLite: constraint violations map to specific errors (not NotFound)" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const U = schema("ErrUser", .{
        .fields = &.{ field.String("email").Unique(), field.String("name") },
    });
    const graph = comptime buildGraph(&.{U});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b1 = try client.err_user.Create();
    defer b1.deinit();
    _ = try b1.setFieldValue("email", "a@x.com");
    _ = try b1.setFieldValue("name", "one");
    var user1 = try b1.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &user1, allocator);

    // Duplicate UNIQUE email must surface as UniqueViolation, not NotFound.
    {
        var b2 = try client.err_user.Create();
        defer b2.deinit();
        _ = try b2.setFieldValue("email", "a@x.com");
        _ = try b2.setFieldValue("name", "two");
        if (b2.Save()) |_| {
            return error.UnexpectedInsert;
        } else |err| {
            try testing.expectEqual(error.UniqueViolation, err);
        }
    }
}

test "SQLite: JSONValue untyped document field round-trips" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const Doc = schema("JsonValueDoc", .{
        .fields = &.{ field.String("name"), field.JSONValue("payload") },
    });
    const graph = comptime buildGraph(&.{Doc});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Create with an untyped document (nested object + array).
    var b = try client.json_value_doc.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "spec");
    _ = try b.setFieldValue("payload", std.json.Value{ .string = "plain-doc" });
    var saved = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &saved, allocator);

    // Scan path: the document round-trips and the arena owns its memory.
    var q = client.json_value_doc.Query();
    defer q.deinit();
    var docs = try q.All();
    defer {
        for (docs.items) |*d| zent.codegen.deinitEntity(infos, infos[0], d, allocator);
        docs.deinit();
    }
    try testing.expect(docs.items.len == 1);
    try testing.expectEqualStrings("spec", docs.items[0].name);
    try testing.expect(docs.items[0].json_arena != null);
    try testing.expect(docs.items[0].payload == .string);
    try testing.expectEqualStrings("plain-doc", docs.items[0].payload.string);
}

test "SQLite: WhereIn chunks OR-joins IN predicates" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const CodeBase = schema("WhereInCode", .{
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
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Seed rows with codes 0..4 plus one row in the second chunk (500).
    for (0..5) |i| {
        var b = try client.where_in_code.Create();
        defer b.deinit();
        _ = try b.setFieldValue("code", @as(i64, @intCast(i)));
        var e = try b.Save();
        zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
    }
    {
        var b = try client.where_in_code.Create();
        defer b.deinit();
        _ = try b.setFieldValue("code", @as(i64, 500));
        var e = try b.Save();
        zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
    }

    // Empty values -> error.EmptyInValues (no SQL is built).
    {
        var q = client.where_in_code.Query();
        defer q.deinit();
        try testing.expectError(error.EmptyInValues, q.WhereIn("code", &.{}));
    }

    // Single value.
    {
        const one = [_]zent.sql.Value{.{ .int = 3 }};
        var q = client.where_in_code.Query();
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
        var q = client.where_in_code.Query();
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
        var q = client.where_in_code.Query();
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

test "SQLite: WhereEntQL has(edge) lowers to EXISTS subquery" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const CarBase = schema("EntqlCar", .{
        .fields = &.{ field.String("model"), field.Int("price") },
    });
    const UserBase = schema("EntqlUser", .{
        .fields = &.{field.String("name")},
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
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Two users; only alice gets a car.
    var b1 = try client.entql_user.Create();
    defer b1.deinit();
    _ = try b1.setFieldValue("name", "alice");
    var user1 = try b1.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &user1, allocator);

    var b2 = try client.entql_user.Create();
    defer b2.deinit();
    _ = try b2.setFieldValue("name", "bob");
    var user2 = try b2.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &user2, allocator);

    var cb = try client.entql_car.Create();
    defer cb.deinit();
    _ = try cb.setFieldValue("model", "x");
    _ = try cb.setFieldValue("price", 10);
    _ = try cb.setFieldValue("entql_user_id", user1.id);
    var c = try cb.Save();
    defer zent.codegen.deinitEntity(infos, infos[1], &c, allocator);

    // has(cars) -> only alice (EXISTS subquery on the edge FK).
    {
        var q = client.entql_user.Query();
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

    // has(cars, price > 5) also matches alice; not_has(cars) matches bob.
    {
        var q = client.entql_user.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("has(cars, price > 5)");
        var users = try q.All();
        defer {
            for (users.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            users.deinit();
        }
        try testing.expectEqual(@as(usize, 1), users.items.len);
    }
    {
        var q = client.entql_user.Query();
        defer q.deinit();
        _ = try q.WhereEntQL("not_has(cars)");
        var users = try q.All();
        defer {
            for (users.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            users.deinit();
        }
        try testing.expectEqual(@as(usize, 1), users.items.len);
        try testing.expectEqualStrings("bob", users.items[0].name);
    }
}

test "SQLite: OnCreate denies create but allows query (per-op)" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const User = schema("OnCreateUser", .{
        .fields = &.{field.String("name")},
        .policy = zent.privacy.OnCreate,
    });
    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    const ctx = zent.privacy.PrivacyContext{ .user_id = 1 };
    const user_client = client.on_create_user.withContext(ctx);

    // create must be denied (OnCreate fires for op == .create).
    {
        var b = try user_client.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "x");
        if (b.Save()) |_| {
            return error.UnexpectedAllow;
        } else |err| {
            try testing.expectEqual(error.PrivacyDenied, err);
        }
    }

    // query must pass (OnCreate does not match op == .query).
    {
        var q = user_client.Query();
        defer q.deinit();
        var users = try q.All();
        defer {
            for (users.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            users.deinit();
        }
        try testing.expectEqual(@as(usize, 0), users.items.len);
    }
}

test "SQLite: privacy WithContext propagates context to allow/deny decisions" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Two entities: one with AlwaysAllow, one with AlwaysDeny.
    // Both have a policy, so both require WithContext.
    const AllowEntity = schema("AllowEntity", .{
        .fields = &.{field.String("name")},
        .policy = zent.privacy.AlwaysAllow,
    });
    const DenyEntity = schema("DenyEntity", .{
        .fields = &.{field.String("name")},
        .policy = zent.privacy.AlwaysDeny,
    });

    const graph = comptime buildGraph(&.{ AllowEntity, DenyEntity });
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    const tenant1 = zent.privacy.PrivacyContext{ .tenant_id = 1 };
    const tenant2 = zent.privacy.PrivacyContext{ .tenant_id = 2 };

    // --- AlwaysAllow: Query with context succeeds for both tenants ---
    {
        var c1 = client.allow_entity.withContext(tenant1);
        var q1 = c1.Query();
        defer q1.deinit();
        const results = try q1.All();
        defer {
            for (results.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            results.deinit();
        }
        try testing.expectEqual(@as(usize, 0), results.items.len);
    }
    {
        var c2 = client.allow_entity.withContext(tenant2);
        var q2 = c2.Query();
        defer q2.deinit();
        const results = try q2.All();
        defer {
            for (results.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            results.deinit();
        }
        try testing.expectEqual(@as(usize, 0), results.items.len);
    }

    // --- AlwaysAllow: Create with context succeeds ---
    {
        var c = client.allow_entity.withContext(tenant1);
        var b = try c.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "tenant1-item");
        var entity = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &entity, allocator);
        try testing.expectEqualStrings("tenant1-item", entity.name);
        try testing.expect(entity.id > 0);
    }

    // --- AlwaysDeny: Query with context still fails ---
    {
        var c = client.deny_entity.withContext(tenant1);
        var q = c.Query();
        defer q.deinit();
        if (q.All()) |_| {
            return error.UnexpectedAllow;
        } else |err| {
            try testing.expectEqual(error.PrivacyDenied, err);
        }
    }

    // --- AlwaysDeny: Create with context still fails ---
    {
        var c = client.deny_entity.withContext(tenant2);
        var b = try c.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "should-not-save");
        if (b.Save()) |_| {
            return error.UnexpectedAllow;
        } else |err| {
            try testing.expectEqual(error.PrivacyDenied, err);
        }
    }
}

test "SQLite: privacy denies all operations without WithContext" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Any entity with a policy must have WithContext called;
    // using the builder without it should return PrivacyDenied.
    const SecureEntity = schema("SecureEntity", .{
        .fields = &.{field.String("name")},
        .policy = zent.privacy.AlwaysAllow,
    });

    const graph = comptime buildGraph(&.{SecureEntity});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Query without WithContext → PrivacyDenied
    {
        var q = client.secure_entity.Query();
        defer q.deinit();
        if (q.All()) |_| {
            return error.UnexpectedAllow;
        } else |err| {
            try testing.expectEqual(error.PrivacyDenied, err);
        }
    }

    // Create without WithContext → PrivacyDenied
    {
        var b = try client.secure_entity.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "no-ctx");
        if (b.Save()) |_| {
            return error.UnexpectedAllow;
        } else |err| {
            try testing.expectEqual(error.PrivacyDenied, err);
        }
    }

    // Update without WithContext → PrivacyDenied
    {
        var u = client.secure_entity.Update();
        defer u.deinit();
        _ = try u.set("name", .{ .string = "x" });
        if (u.Save()) |_| {
            return error.UnexpectedAllow;
        } else |err| {
            try testing.expectEqual(error.PrivacyDenied, err);
        }
    }

    // Delete without WithContext → PrivacyDenied
    {
        var d = client.secure_entity.Delete();
        defer d.deinit();
        _ = try d.Where(.{client.secure_entity.predicates.nameEQ(.{ .string = "no-ctx" })});
        if (d.Exec()) |_| {
            return error.UnexpectedAllow;
        } else |err| {
            try testing.expectEqual(error.PrivacyDenied, err);
        }
    }
}

test "SQLite: before hook abort prevents creation" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const HookEntity = schema("HookEntity", .{
        .fields = &.{field.String("name")},
    });

    const graph = comptime buildGraph(&.{HookEntity});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    const before_fn = struct {
        fn f(ctx: *zent.runtime.hook.HookContext) zent.runtime.hook.HookError!void {
            _ = ctx;
            return error.Forbidden;
        }
    }.f;

    const hooks = &[_]zent.runtime.hook.Hook{
        zent.runtime.hook.Hook.initBefore(.create, before_fn),
    };
    client.hook_entity = client.hook_entity.withHooks(hooks);

    // Try to create — should be rejected by before hook.
    var b = try client.hook_entity.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "should-not-exist");
    if (b.Save()) |_| {
        return error.UnexpectedAllow;
    } else |err| {
        try testing.expectEqual(error.Forbidden, err);
    }

    // Verify no row was inserted.
    var q = client.hook_entity.Query();
    defer q.deinit();
    const count = try q.Count();
    try testing.expectEqual(@as(i64, 0), count);
}

test "SQLite: after hook sees created entity" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const HookEntity = schema("HookEntity", .{
        .fields = &.{field.String("name")},
    });

    const graph = comptime buildGraph(&.{HookEntity});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Container-level variable for communicating between hook and test body.
    const H = struct {
        var saw_id: i64 = 0;
        fn afterFn(ctx: *zent.runtime.hook.HookContext) zent.runtime.hook.HookError!void {
            if (ctx.entity) |entity_ptr| {
                const ptr: *align(@alignOf(i64)) i64 = @ptrCast(@alignCast(entity_ptr));
                saw_id = ptr.*;
            }
        }
    };
    H.saw_id = 0;

    const hooks = &[_]zent.runtime.hook.Hook{
        zent.runtime.hook.Hook.initAfter(.create, H.afterFn),
    };
    client.hook_entity = client.hook_entity.withHooks(hooks);

    var b = try client.hook_entity.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "test-entity");
    var entity = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &entity, allocator);

    try testing.expect(entity.id > 0);
    try testing.expectEqualStrings("test-entity", entity.name);
    // After hook should have seen the entity id.
    try testing.expect(H.saw_id > 0);
    try testing.expectEqual(entity.id, H.saw_id);
}

test "SQLite: migrateSchema drops removed column" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Create legacy table with an extra 'obsolete' column not in the schema.
    _ = try drv.exec(
        "CREATE TABLE drop_test (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, value INTEGER, obsolete TEXT)",
        &.{},
    );

    const DropTest = schema("DropTest", .{
        .fields = &.{
            field.String("name"),
            field.Int("value"),
        },
    });

    const graph = comptime buildGraph(&.{DropTest});
    const infos = graph.types;

    // Run with drop_columns: false (default) → column remains.
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    {
        var rows = try drv.query("PRAGMA table_info(drop_test)", &.{});
        defer rows.deinit();
        var found_obsolete = false;
        while (rows.next()) |row| {
            if (std.mem.eql(u8, row.getText(1) orelse "", "obsolete")) found_obsolete = true;
        }
        if (rows.nextError()) |err| return err;
        try testing.expect(found_obsolete);
    }

    // Run with drop_columns: true → column gone.
    try migrate.migrateSchemaWithOptions(allocator, drv.asDriver(), infos, migrate.MigrateOptions{
        .drop_columns = true,
    });
    {
        var rows = try drv.query("PRAGMA table_info(drop_test)", &.{});
        defer rows.deinit();
        var found_obsolete = false;
        while (rows.next()) |row| {
            if (std.mem.eql(u8, row.getText(1) orelse "", "obsolete")) found_obsolete = true;
        }
        if (rows.nextError()) |err| return err;
        try testing.expect(!found_obsolete);
    }
}

test "SQLite: migrateSchema dry-run outputs SQL without executing" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const DREntity = schema("DREntity", .{
        .fields = &.{
            field.String("name"),
            field.Int("value"),
        },
        .indexes = &.{
            index.Named("idx_drentity_name", &.{"name"}),
        },
    });

    const graph = comptime buildGraph(&.{DREntity});
    const infos = graph.types;

    // Run with dry_run: true — should NOT create any tables.
    try migrate.migrateSchemaWithOptions(allocator, drv.asDriver(), infos, migrate.MigrateOptions{
        .dry_run = true,
    });

    // Verify no tables were created.
    var rows = try drv.query("SELECT name FROM sqlite_master WHERE type='table'", &.{});
    defer rows.deinit();
    var table_count: usize = 0;
    while (rows.next()) |_| {
        table_count += 1;
    }
    if (rows.nextError()) |err| return err;
    try testing.expectEqual(@as(usize, 0), table_count);
}

test "SQLite: dry-run previews an incremental migration without applying it" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // V1 shape, migrated for real: the history table records create_table,
    // so the V2 preview below exercises the incremental diff path (the case
    // the old dry-run never showed: an ALTER on a table that already exists).
    const DrInc = schema("DrInc", .{
        .fields = &.{
            field.String("name"),
        },
    });
    const graph_v1 = comptime buildGraph(&.{DrInc});
    try migrate.migrateSchema(allocator, drv.asDriver(), graph_v1.types);

    // V2 adds a column.
    const DrIncV2 = schema("DrInc", .{
        .fields = &.{
            field.String("name"),
            field.Int("age"),
        },
    });
    const graph_v2 = comptime buildGraph(&.{DrIncV2});

    // The preview: runs clean, changes nothing.
    try migrate.migrateSchemaWithOptions(allocator, drv.asDriver(), graph_v2.types, migrate.MigrateOptions{
        .dry_run = true,
    });
    try testing.expectEqual(@as(?bool, null), try sqliteColumnNotNull(&drv, "dr_inc", "age"));

    // The real run applies what the preview showed.
    try migrate.migrateSchema(allocator, drv.asDriver(), graph_v2.types);
    try testing.expectEqual(@as(?bool, false), try sqliteColumnNotNull(&drv, "dr_inc", "age"));
}

/// `PRAGMA table_info` column 3 (`notnull`) for one column, or null when the
/// column does not exist at all.
fn sqliteColumnNotNull(drv: *SQLiteDriver, table: []const u8, column: []const u8) !?bool {
    var buf: [128]u8 = undefined;
    const pragma = try std.fmt.bufPrint(&buf, "PRAGMA table_info(\"{s}\")", .{table});
    var rows = try drv.query(pragma, &.{});
    defer rows.deinit();
    while (rows.next()) |row| {
        if (std.mem.eql(u8, row.getText(1) orelse "", column)) return (row.getInt(3) orelse 0) != 0;
    }
    if (rows.nextError()) |err| return err;
    return null;
}

test "SQLite: migrateSchema creates the NOT NULL column it used to leave nullable" {
    const allocator = testing.allocator;

    // A legacy table that agrees with the schema about `name`, and does not
    // have `status` at all. Adding that column nullable is what made
    // `migrateSchema` create the drift its own `check_nullability` reported.
    const NnDoc = schema("NnDoc", .{
        .fields = &.{
            field.String("name"),
            field.String("status").Default("pending"),
        },
    });

    const graph = comptime buildGraph(&.{NnDoc});
    const infos = graph.types;

    const legacy =
        "CREATE TABLE nn_doc (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)";

    // Default (no option): the column arrives nullable — the old behaviour,
    // pinned so the opt-in is the only thing that changes it.
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    _ = try drv.exec(legacy, &.{});
    _ = try drv.exec("INSERT INTO nn_doc (name) VALUES ('before')", &.{});

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    try testing.expectEqual(false, (try sqliteColumnNotNull(&drv, "nn_doc", "status")).?);

    // The migration created the drift it warns about: `status` is NOT NULL in
    // the schema and nullable in the database.
    {
        const drifts = try migrate.checkNullability(allocator, drv.asDriver(), infos);
        defer migrate.freeNullabilityDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 1), drifts.len);
        try testing.expectEqualStrings("status", drifts[0].column);
        try testing.expect(drifts[0].breaksReads());
    }

    // The same shape with the option on, on a fresh database of the same age.
    var strict_drv = try SQLiteDriver.open(allocator, ":memory:");
    defer strict_drv.close();
    _ = try strict_drv.exec(legacy, &.{});
    _ = try strict_drv.exec("INSERT INTO nn_doc (name) VALUES ('before')", &.{});

    try migrate.migrateSchemaWithOptions(allocator, strict_drv.asDriver(), infos, migrate.MigrateOptions{
        .allow_nullability_change = true,
    });
    try testing.expectEqual(true, (try sqliteColumnNotNull(&strict_drv, "nn_doc", "status")).?);

    // The rows already in the table were backfilled from the field's default,
    // not left NULL — and nothing is left for `checkNullability` to report.
    {
        var rows = try strict_drv.query("SELECT status FROM nn_doc", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("pending", row.getText(0).?);

        const drifts = try migrate.checkNullability(allocator, strict_drv.asDriver(), infos);
        defer migrate.freeNullabilityDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 0), drifts.len);
    }
}

test "SQLite: a NOT NULL column with no DEFAULT refuses to be added" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE nnd_doc (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL)", &.{});
    _ = try drv.exec("INSERT INTO nnd_doc (name) VALUES ('before')", &.{});

    // `status` is non-optional and has no default, so there is no value to fill
    // the existing row with. Choosing one is the caller's decision — inventing
    // `''`/`0`, or silently adding the column nullable, are both wrong answers.
    const NndDoc = schema("NndDoc", .{
        .fields = &.{
            field.String("name"),
            field.String("status"),
        },
    });

    const graph = comptime buildGraph(&.{NndDoc});
    const infos = graph.types;

    try testing.expectError(error.NotNullNeedsDefault, migrate.migrateSchemaWithOptions(
        allocator,
        drv.asDriver(),
        infos,
        migrate.MigrateOptions{ .allow_nullability_change = true },
    ));

    // The refusal is a whole-migration failure: nothing was half-applied.
    try testing.expect(try sqliteColumnNotNull(&drv, "nnd_doc", "status") == null);
}

// Module-level storage for the filter predicate so the opaque pointer
// returned by the Filter rule remains valid through injectPrivacyFilters.
var filter_pred: zent.sql.Predicate = undefined;

fn ownerFilter(ctx: zent.privacy.PrivacyContext) ?*const anyopaque {
    if (ctx.user_id) |uid| {
        filter_pred = zent.sql.EQ("owner_id", .{ .int = uid });
        return @ptrCast(&filter_pred);
    }
    return null;
}

test "SQLite: privacy filter restricts rows by owner_id" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Schema with owner_id field and a Filter-based privacy policy.
    const FilteredEntity = schema("FilteredEntity", .{
        .fields = &.{
            field.String("name"),
            field.Int("owner_id"),
        },
        .policy = zent.privacy.Policy{
            .rules = &.{
                zent.privacy.Allow,
                zent.privacy.Filter(ownerFilter),
            },
        },
    });

    const graph = comptime buildGraph(&.{FilteredEntity});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Insert two rows: one owned by user 1, one owned by user 2.
    {
        var c1 = client.filtered_entity.withContext(.{ .user_id = 1 });
        var b1 = try c1.Create();
        defer b1.deinit();
        _ = try b1.setFieldValue("name", "alice-item");
        _ = try b1.setFieldValue("owner_id", @as(i64, 1));
        var e1 = try b1.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &e1, allocator);
        try testing.expect(e1.id > 0);
    }
    {
        var c2 = client.filtered_entity.withContext(.{ .user_id = 2 });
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
        var c1 = client.filtered_entity.withContext(.{ .user_id = 1 });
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
        var c2 = client.filtered_entity.withContext(.{ .user_id = 2 });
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
        var c3 = client.filtered_entity.withContext(.{ .user_id = 999 });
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
        var c_anon = client.filtered_entity.withContext(.{});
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

test "SQLite: beginTx propagates hooks and privacy_ctx to transaction entity clients" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Entity with AlwaysAllow policy (requires privacy context to be set)
    // and hooks to verify propagation.
    const TxPropEntity = schema("TxPropEntity", .{
        .fields = &.{field.String("name")},
        .policy = zent.privacy.AlwaysAllow,
    });

    const graph = comptime buildGraph(&.{TxPropEntity});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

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
    client.tx_prop_entity = client.tx_prop_entity.withHooks(hooks);
    client.tx_prop_entity = client.tx_prop_entity.withContext(zent.privacy.PrivacyContext{ .user_id = 42 });

    // Verify hooks slice is non-empty on the parent client (precondition).
    try testing.expectEqual(@as(usize, 1), client.tx_prop_entity.hooks.len);

    // Begin a transaction.
    var tx = try Client.beginTx(infos, client);
    defer tx.deinit();

    // Verify hooks propagated to tx client.
    try testing.expectEqual(@as(usize, 1), tx.client.tx_prop_entity.hooks.len);

    // Verify privacy_ctx propagated to tx client.
    try testing.expect(tx.client.tx_prop_entity.privacy_ctx != null);
    try testing.expectEqual(@as(i64, 42), tx.client.tx_prop_entity.privacy_ctx.?.user_id);

    // Perform a create inside the transaction — should succeed (privacy allows)
    // and the before hook should fire.
    var b = try tx.client.tx_prop_entity.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "tx-hook-test");
    var entity = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &entity, allocator);

    try testing.expect(entity.id > 0);
    try testing.expect(H.before_called);
    try testing.expectEqualStrings("tx-hook-test", entity.name);

    try tx.commit();
}

test "SQLite: stream iterator avoids loading all rows" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const StreamEntity = schema("StreamEntity", .{
        .fields = &.{
            field.String("name"),
            field.Int("idx"),
        },
    });

    const graph = comptime buildGraph(&.{StreamEntity});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Create 50 entities.
    for (0..50) |i| {
        var b = try client.stream_entity.Create();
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
        var q = client.stream_entity.Query();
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

test "SQLite: BulkInsert multi-row RETURNING" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const BulkEntity = schema("BulkEntity", .{
        .fields = &.{
            field.String("name"),
            field.Int("score"),
        },
    });

    const graph = comptime buildGraph(&.{BulkEntity});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Insert 3 rows in a single round-trip.
    var b = try client.bulk_entity.BulkInsert();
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
    // IDs should be sequential integers starting from 1.
    try testing.expectEqual(@as(i64, 1), ids.items[0]);
    try testing.expectEqual(@as(i64, 2), ids.items[1]);
    try testing.expectEqual(@as(i64, 3), ids.items[2]);

    // Verify rows actually exist in the DB.
    var rows = try drv.query("SELECT id, name, score FROM bulk_entity ORDER BY id", &.{});
    defer rows.deinit();

    const r1 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 1), r1.getInt(0).?);
    try testing.expectEqualStrings("alpha", r1.getText(1).?);
    try testing.expectEqual(@as(i64, 100), r1.getInt(2).?);

    const r2 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 2), r2.getInt(0).?);
    try testing.expectEqualStrings("beta", r2.getText(1).?);
    try testing.expectEqual(@as(i64, 200), r2.getInt(2).?);

    const r3 = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 3), r3.getInt(0).?);
    try testing.expectEqualStrings("gamma", r3.getText(1).?);
    try testing.expectEqual(@as(i64, 300), r3.getInt(2).?);

    try testing.expect(rows.next() == null);
}

test "SQLite: file-based migrations" {
    const allocator = testing.allocator;
    const io = testing.io;

    const dir_name = "test_migrations_file";
    try std.Io.Dir.cwd().createDirPath(io, dir_name);
    defer std.Io.Dir.cwd().deleteTree(io, dir_name) catch {};

    {
        var dir = try std.Io.Dir.cwd().openDir(io, dir_name, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{
            .sub_path = "001_create_items.up.sql",
            .data =
            \\CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT);
            \\INSERT INTO items (id, name) VALUES (1, 'first');
            ,
        });
        try dir.writeFile(io, .{
            .sub_path = "001_create_items.down.sql",
            .data = "DELETE FROM items;",
        });
        try dir.writeFile(io, .{
            .sub_path = "002_add_second_item.up.sql",
            .data = "INSERT INTO items (id, name) VALUES (2, 'second');",
        });
    }

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    try migrate.migrateFromFiles(io, allocator, drv.asDriver(), dir_name);

    var rows = try drv.query("SELECT COUNT(*) FROM items", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 2), row.getInt(0).?);

    try migrate.rollbackFiles(io, allocator, drv.asDriver(), dir_name, 1);

    var rows2 = try drv.query("SELECT COUNT(*) FROM items", &.{});
    defer rows2.deinit();
    const row2 = rows2.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 0), row2.getInt(0).?);
}

test "SQLite: database-level cascade delete" {
    const allocator = testing.allocator;

    const User = schema("User", .{
        .fields = &.{ field.Int("id"), field.String("name") },
    });
    const Order = schema("Order", .{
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

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Nothing here turns `PRAGMA foreign_keys` on: `open` does, on every
    // connection. The delete below therefore cascades because the switch is on,
    // not because this test asked for it — and the DDL's action is `CASCADE`
    // because that is `ForeignKeyDef`'s default.
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    _ = try drv.exec("INSERT INTO user (id, name) VALUES (1, 'alice')", &.{});
    _ = try drv.exec("INSERT INTO \"order\" (id, user_id) VALUES (10, 1)", &.{});
    _ = try drv.exec("INSERT INTO \"order\" (id, user_id) VALUES (11, 1)", &.{});

    _ = try drv.exec("DELETE FROM user WHERE id = 1", &.{});

    var rows = try drv.query("SELECT COUNT(*) FROM \"order\"", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 0), row.getInt(0).?);
}

test "SQLite: optimistic lock conflict" {
    const allocator = testing.allocator;
    const User = schema("LockedUser", .{
        .fields = &.{
            field.Int("id"),
            field.String("name"),
            field.Version("version"),
        },
    });

    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b = try client.locked_user.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    var created = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &created, allocator);
    try testing.expectEqual(@as(i64, 0), created.version);

    // Simulate stale update: the row exists but the version value is wrong.
    var stale = created;
    stale.name = "bob";
    stale.version = 999;

    var ub = client.locked_user.Update();
    defer ub.deinit();
    _ = try ub.set("name", .{ .string = "bob" });
    _ = try ub.setFieldValue("version", stale.version);
    _ = try ub.Where(.{zent.sql.EQ("id", .{ .int = stale.id })});
    const result = ub.SaveOne();
    try testing.expectError(error.OptimisticLockConflict, result);
}

test "SQLite: optimistic lock update increments version" {
    const allocator = testing.allocator;
    const User = schema("LockedUser", .{
        .fields = &.{
            field.Int("id"),
            field.String("name"),
            field.Version("version"),
        },
    });

    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b = try client.locked_user.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    var created = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &created, allocator);
    try testing.expectEqual(@as(i64, 0), created.version);

    var update = client.locked_user.Update();
    defer update.deinit();
    _ = try update.set("name", .{ .string = "bob" });
    _ = try update.setFieldValue("version", created.version);
    _ = try update.Where(.{client.locked_user.predicates.idEQ(.{ .int = created.id })});
    const affected = try update.Save();
    try testing.expectEqual(@as(usize, 1), affected);

    var q = client.locked_user.Query();
    defer q.deinit();
    _ = try q.Where(.{client.locked_user.predicates.idEQ(.{ .int = created.id })});
    const results = try q.All();
    defer {
        for (results.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
        results.deinit();
    }
    try testing.expectEqual(@as(usize, 1), results.items.len);
    try testing.expectEqualStrings("bob", results.items[0].name);
    try testing.expectEqual(@as(i64, 1), results.items[0].version);
}

test "SQLite: optimistic lock delete conflict" {
    const allocator = testing.allocator;
    const User = schema("LockedUser", .{
        .fields = &.{
            field.Int("id"),
            field.String("name"),
            field.Version("version"),
        },
    });

    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b = try client.locked_user.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    var created = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &created, allocator);
    try testing.expectEqual(@as(i64, 0), created.version);

    var db = client.locked_user.Delete();
    defer db.deinit();
    _ = db.setVersion(999);
    _ = try db.Where(.{client.locked_user.predicates.idEQ(.{ .int = created.id })});
    const result = db.ExecOne();
    try testing.expectError(error.OptimisticLockConflict, result);
}

test "SQLite: optimistic lock soft delete conflict and success" {
    const allocator = testing.allocator;
    const SoftLockedUser = schema("SoftLockedUser", .{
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

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b = try client.soft_locked_user.Create();
    defer b.deinit();
    _ = try b.setFieldValue("name", "alice");
    var created = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &created, allocator);
    try testing.expectEqual(@as(i64, 0), created.version);

    // Stale version should fail with optimistic lock conflict.
    {
        var db = client.soft_locked_user.Delete();
        defer db.deinit();
        _ = db.setVersion(999);
        _ = try db.Where(.{client.soft_locked_user.predicates.idEQ(.{ .int = created.id })});
        const result = db.ExecOne();
        try testing.expectError(error.OptimisticLockConflict, result);
    }

    // Correct version should soft-delete the row and bump the version.
    {
        var db = client.soft_locked_user.Delete();
        defer db.deinit();
        _ = db.setVersion(created.version);
        _ = try db.Where(.{client.soft_locked_user.predicates.idEQ(.{ .int = created.id })});
        const affected = try db.Exec();
        try testing.expectEqual(@as(usize, 1), affected);
    }

    // Verify the row is still present but marked deleted and version incremented.
    var rows = try drv.query("SELECT deleted_at, version FROM soft_locked_user WHERE id = ?", &.{
        .{ .int = created.id },
    });
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expect(row.getInt(0) != null);
    try testing.expect(row.getInt(0).? > 0);
    try testing.expectEqual(@as(i64, 1), row.getInt(1).?);
}

test "SQLite: query with timeout succeeds" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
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

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var q = client.user.Query();
    defer q.deinit();
    _ = q.withTimeout(1_000);
    const users = try q.All();
    defer {
        for (users.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
        users.deinit();
    }
    try testing.expectEqual(@as(usize, 0), users.items.len);
}

test "SQLite: decimal field round-trips exact text" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const Money = schema("Money", .{
        .fields = &.{field.Decimal("amount")},
    });
    const graph = comptime buildGraph(&.{Money});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    {
        var b = try client.money.Create();
        defer b.deinit();
        _ = try b.setFieldValue("amount", "19.99");
        var row = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &row, allocator);
        try testing.expectEqualStrings("19.99", row.amount);
    }

    var q = client.money.Query();
    defer q.deinit();
    const rows = try q.All();
    defer {
        for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
        rows.deinit();
    }
    try testing.expectEqual(@as(usize, 1), rows.items.len);
    // TEXT affinity: the literal bytes come back verbatim (no REAL rewrite).
    try testing.expectEqualStrings("19.99", rows.items[0].amount);
}

test "SQLite: interceptor injects tenant filter into query/update/delete" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const TenantDoc = schema("TenantDoc", .{
        .fields = &.{
            field.String("name"),
            field.Int("tenant_id"),
        },
    });

    const graph = comptime buildGraph(&.{TenantDoc});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    // Multi-tenant interceptor: transparently scope every query/update/delete
    // to the current tenant. `ctx` is read per call, so flipping `tenant`
    // re-scopes the same registered interceptor.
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

    // Seed one row per tenant with an explicit tenant_id (kept as-is:
    // create injection is if-missing, so this still writes tenant 2).
    for ([_]struct { n: []const u8, t: i64 }{ .{ .n = "t1-doc", .t = 1 }, .{ .n = "t2-doc", .t = 2 } }) |s| {
        var b = try client.tenant_doc.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", s.n);
        _ = try b.setFieldValue("tenant_id", s.t);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
    }

    // Query reads only the current tenant's row.
    {
        var q = client.tenant_doc.Query();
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
        var u = client.tenant_doc.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "renamed");
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }

    // TxClient inherits the interceptor chain pointer.
    {
        var tx = try Client.beginTx(infos, client);
        defer tx.deinit();
        try testing.expect(tx.client.tenant_doc.interceptors != null);
        var q = tx.client.tenant_doc.Query();
        defer q.deinit();
        try testing.expectEqual(@as(i64, 1), try q.Count());
        try tx.rollback();
    }

    // Switch the tenant context: the same interceptor now scopes to tenant 2.
    tenant = 2;
    {
        var q = client.tenant_doc.Query();
        defer q.deinit();
        const rows = try q.All();
        defer {
            for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 1), rows.items.len);
        // Tenant 2's row was untouched by the tenant-1 update above.
        try testing.expectEqualStrings("t2-doc", rows.items[0].name);
    }

    // Delete scoped to tenant 2 removes exactly its row.
    {
        var d = client.tenant_doc.Delete();
        defer d.deinit();
        try testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    // Only tenant 1's renamed row remains.
    tenant = 1;
    var q = client.tenant_doc.Query();
    defer q.deinit();
    const rows = try q.All();
    defer {
        for (rows.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
        rows.deinit();
    }
    try testing.expectEqual(@as(usize, 1), rows.items.len);
    try testing.expectEqualStrings("renamed", rows.items[0].name);
}

test "SQLite: interceptor fills omitted tenant_id on create" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const TenantDoc = schema("TenantDocInject", .{
        .fields = &.{
            field.String("name"),
            field.Int("tenant_id"),
        },
    });

    const graph = comptime buildGraph(&.{TenantDoc});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    var tenant: i64 = 7;
    try Client.UseInterceptor(infos, &client, .{
        .ctx = &tenant,
        .intercept = struct {
            fn f(ctx: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
                const id: *i64 = @ptrCast(@alignCast(ctx.?));
                try view.whereEq("tenant_id", .{ .int = id.* });
            }
        }.f,
    });

    {
        var b = try client.tenant_doc_inject.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "omitted");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
        try testing.expectEqual(@as(i64, 7), e.tenant_id);
    }

    // Explicit value is kept (if-missing).
    {
        var b = try client.tenant_doc_inject.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "explicit");
        _ = try b.setFieldValue("tenant_id", @as(i64, 9));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
        try testing.expectEqual(@as(i64, 9), e.tenant_id);
    }

    var q = client.tenant_doc_inject.Query();
    defer q.deinit();
    try testing.expectEqual(@as(i64, 1), try q.Count());
}

test "SQLite: interceptor with unknown field aborts with InterceptFailed" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const BadScope = schema("BadScope", .{
        .fields = &.{field.String("name")},
    });

    const graph = comptime buildGraph(&.{BadScope});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    try Client.UseInterceptor(infos, &client, .{
        .intercept = struct {
            fn f(_: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
                try view.whereEq("no_such_field", .{ .int = 1 });
            }
        }.f,
    });

    var q = client.bad_scope.Query();
    defer q.deinit();
    try testing.expectError(error.InterceptFailed, q.All());
}

test "SQLite: eager-loaded children respect soft delete" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const ChildBase = schema("SoftEagerChild", .{
        .fields = &.{
            field.Int("parent_id"),
            field.String("name"),
        },
        .mixins = &.{zent.core.mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const ParentBase = schema("SoftEagerParent", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("children", ChildBase).Field("parent_id")},
    });

    const graph = comptime buildGraph(&.{ ParentBase, ChildBase });
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var pb = try client.soft_eager_parent.Create();
    defer pb.deinit();
    _ = try pb.setFieldValue("name", "p");
    var parent = try pb.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &parent, allocator);

    var live_id: i64 = 0;
    {
        var cb = try client.soft_eager_child.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("parent_id", parent.id);
        _ = try cb.setFieldValue("name", "live");
        var c = try cb.Save();
        defer zent.codegen.deinitEntity(infos, infos[1], &c, allocator);
        live_id = c.id;
    }
    var trashed_id: i64 = 0;
    {
        var cb = try client.soft_eager_child.Create();
        defer cb.deinit();
        _ = try cb.setFieldValue("parent_id", parent.id);
        _ = try cb.setFieldValue("name", "trashed");
        var c = try cb.Save();
        defer zent.codegen.deinitEntity(infos, infos[1], &c, allocator);
        trashed_id = c.id;
    }

    // Soft-delete one child; the row stays in the table with deleted_at set.
    {
        var d = client.soft_eager_child.Delete();
        defer d.deinit();
        _ = try d.Where(.{client.soft_eager_child.predicates.idEQ(.{ .int = trashed_id })});
        try testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    // Without WithTrashed the eager load must not surface the soft-deleted row.
    {
        var q = client.soft_eager_parent.Query();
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
        try testing.expectEqualStrings("live", children[0].name);
        try testing.expectEqual(live_id, children[0].id);
    }

    // WithTrashed lifts the scope for eager-loaded targets too.
    {
        var q = client.soft_eager_parent.Query();
        defer q.deinit();
        _ = q.WithTrashed();
        _ = try q.WithEdge("children");
        const parents = try q.All();
        defer {
            for (parents.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            parents.deinit();
        }
        try testing.expectEqual(@as(usize, 1), parents.items.len);
        const children = parents.items[0].edges.children.?;
        try testing.expectEqual(@as(usize, 2), children.len);
    }
}

test "SQLite: eager-loaded children respect interceptor tenant scope" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const ChildBase = schema("TenantEagerChild", .{
        .fields = &.{
            field.Int("parent_id"),
            field.String("name"),
            field.Int("tenant_id"),
        },
    });
    const ParentBase = schema("TenantEagerParent", .{
        .fields = &.{
            field.String("name"),
            field.Int("tenant_id"),
        },
        .edges = &.{edge.To("children", ChildBase).Field("parent_id")},
    });

    const graph = comptime buildGraph(&.{ ParentBase, ChildBase });
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    // Multi-tenant interceptor: scopes every query (including eager loads)
    // to the current tenant.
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

    // Seed two parents and, under parent 1, one child per tenant.
    var p1: i64 = 0;
    {
        var b = try client.tenant_eager_parent.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "p1");
        _ = try b.setFieldValue("tenant_id", @as(i64, 1));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
        p1 = e.id;
    }
    var p2: i64 = 0;
    {
        var b = try client.tenant_eager_parent.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "p2");
        _ = try b.setFieldValue("tenant_id", @as(i64, 2));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
        p2 = e.id;
    }
    const seeds = [_]struct { parent: i64, name: []const u8, t: i64 }{
        .{ .parent = p1, .name = "p1-t1", .t = 1 },
        .{ .parent = p1, .name = "p1-t2", .t = 2 },
        .{ .parent = p2, .name = "p2-t2", .t = 2 },
    };
    for (seeds) |s| {
        var b = try client.tenant_eager_child.Create();
        defer b.deinit();
        _ = try b.setFieldValue("parent_id", s.parent);
        _ = try b.setFieldValue("name", s.name);
        _ = try b.setFieldValue("tenant_id", s.t);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[1], &e, allocator);
    }

    // Tenant 1: only parent 1 and only its tenant-1 child (pre-fix the eager
    // load returned p1-t2 as well — the cross-tenant leak).
    {
        var q = client.tenant_eager_parent.Query();
        defer q.deinit();
        _ = try q.WithEdge("children");
        const parents = try q.All();
        defer {
            for (parents.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            parents.deinit();
        }
        try testing.expectEqual(@as(usize, 1), parents.items.len);
        try testing.expectEqualStrings("p1", parents.items[0].name);
        const children = parents.items[0].edges.children.?;
        try testing.expectEqual(@as(usize, 1), children.len);
        try testing.expectEqualStrings("p1-t1", children[0].name);
    }

    // Tenant 2: parent 2 and its tenant-2 child.
    tenant = 2;
    {
        var q = client.tenant_eager_parent.Query();
        defer q.deinit();
        _ = try q.WithEdge("children");
        const parents = try q.All();
        defer {
            for (parents.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            parents.deinit();
        }
        try testing.expectEqual(@as(usize, 1), parents.items.len);
        try testing.expectEqualStrings("p2", parents.items[0].name);
        const children = parents.items[0].edges.children.?;
        try testing.expectEqual(@as(usize, 1), children.len);
        try testing.expectEqualStrings("p2-t2", children[0].name);
    }
}

test "SQLite: eager-load interceptor scope is unambiguous on JOIN edges (m2o + m2m)" {
    // Companion to the o2m test above. The o2m neighbour query is a flat
    // `SELECT … FROM target WHERE fk IN (…)`, so a bare interceptor EQ could
    // never be ambiguous there. The two other edge shapes JOIN a second table
    // into the same FROM clause — `s` (the source) for m2o, `j` (the junction)
    // for m2m — and when that second table owns the same tenant column the
    // unqualified EQ fails at prepare time with "ambiguous column name".
    // The m2m junction below deliberately carries its own `app_id`.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const XjFileBase = schema("XjFile", .{
        .fields = &.{ field.String("path"), field.Int("app_id") },
    });
    const XjImageBase = schema("XjImage", .{
        .fields = &.{
            field.String("caption"),
            field.Int("app_id"),
            field.Int("file_id").Optional(),
        },
    });
    const XjTagBase = schema("XjTag", .{
        .fields = &.{ field.String("label"), field.Int("app_id") },
    });
    const XjPostBase = schema("XjPost", .{
        .fields = &.{ field.String("title"), field.Int("app_id") },
    });
    const XjPostTag = schema("XjPostTag", .{
        .fields = &.{
            field.Int("xj_post_id"),
            field.Int("xj_tag_id"),
            field.Int("app_id"),
        },
        // An explicit through schema must declare its own uniqueness.
        .indexes = &.{index.Fields(&.{ "xj_post_id", "xj_tag_id" }).Unique()},
    });

    const XjImage = struct {
        pub const schema_name = XjImageBase.schema_name;
        pub const fields = XjImageBase.fields;
        pub const edges = &.{edge.From("file", XjFileBase).Field("file_id")};
        pub const indexes = XjImageBase.indexes;
    };
    const XjTag = struct {
        pub const schema_name = XjTagBase.schema_name;
        pub const fields = XjTagBase.fields;
        pub const edges = &.{edge.To("posts", XjPostBase).Through(XjPostTag)};
        pub const indexes = XjTagBase.indexes;
    };
    const XjPost = struct {
        pub const schema_name = XjPostBase.schema_name;
        pub const fields = XjPostBase.fields;
        pub const edges = &.{edge.To("tags", XjTagBase).Through(XjPostTag)};
        pub const indexes = XjPostBase.indexes;
    };

    const graph = comptime buildGraph(&.{ XjFileBase, XjImage, XjTag, XjPost, XjPostTag });
    const infos = graph.types;
    const file_info = infos[0];
    const image_info = infos[1];
    const tag_info = infos[2];
    const post_info = infos[3];

    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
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

    // Files: f1/app1, f2/app2, f3/app1. Images: i1/app1→f1, i2/app1→f2 (a
    // cross-tenant reference), i3/app2→f3.
    var file_ids: [3]i64 = undefined;
    for (&file_ids, 0..) |*out, i| {
        var b = try client.xj_file.Create();
        defer b.deinit();
        _ = try b.setFieldValue("path", if (i == 0) "f1" else if (i == 1) "f2" else "f3");
        _ = try b.setFieldValue("app_id", @as(i64, if (i == 1) 2 else 1));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, file_info, &e, allocator);
        out.* = e.id;
    }
    const image_seeds = [_]struct { caption: []const u8, app: i64, file: usize }{
        .{ .caption = "i1", .app = 1, .file = 0 },
        .{ .caption = "i2", .app = 1, .file = 1 },
        .{ .caption = "i3", .app = 2, .file = 2 },
    };
    for (image_seeds) |s| {
        var b = try client.xj_image.Create();
        defer b.deinit();
        _ = try b.setFieldValue("caption", s.caption);
        _ = try b.setFieldValue("app_id", s.app);
        _ = try b.setFieldValue("file_id", file_ids[s.file]);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, image_info, &e, allocator);
    }

    // m2o: the neighbour query joins the source table (`xj_image s`), which
    // also owns `app_id`.
    {
        var q = client.xj_image.Query();
        defer q.deinit();
        _ = try q.WithEdge("file");
        const images = try q.All();
        defer {
            for (images.items) |*e| zent.codegen.deinitEntity(infos, image_info, e, allocator);
            images.deinit();
        }
        try testing.expectEqual(@as(usize, 2), images.items.len);
        // i1 → own-tenant file.
        try testing.expectEqualStrings("f1", images.items[0].edges.file.?[0].path);
        // i2 → the referenced file belongs to tenant 2, so the eager load
        // must drop it rather than leak another tenant's row.
        try testing.expect(images.items[1].edges.file == null);
    }
    tenant = 2;
    {
        var q = client.xj_image.Query();
        defer q.deinit();
        _ = try q.WithEdge("file");
        const images = try q.All();
        defer {
            for (images.items) |*e| zent.codegen.deinitEntity(infos, image_info, e, allocator);
            images.deinit();
        }
        try testing.expectEqual(@as(usize, 1), images.items.len);
        // i3's file (f3) belongs to tenant 1.
        try testing.expect(images.items[0].edges.file == null);
    }

    // m2m: the neighbour query joins the junction (`j`), which carries its own
    // `app_id` here.
    var tag_ids: [3]i64 = undefined;
    for (&tag_ids, 0..) |*out, i| {
        var b = try client.xj_tag.Create();
        defer b.deinit();
        _ = try b.setFieldValue("label", if (i == 0) "t1" else if (i == 1) "t2" else "t3");
        _ = try b.setFieldValue("app_id", @as(i64, if (i == 1) 2 else 1));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, tag_info, &e, allocator);
        out.* = e.id;
    }
    var post_ids: [2]i64 = undefined;
    for (&post_ids, 0..) |*out, i| {
        var b = try client.xj_post.Create();
        defer b.deinit();
        _ = try b.setFieldValue("title", if (i == 0) "p1" else "p2");
        _ = try b.setFieldValue("app_id", @as(i64, @intCast(i + 1)));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, post_info, &e, allocator);
        out.* = e.id;
    }
    const links = [_]struct { post: usize, tag: usize }{
        .{ .post = 0, .tag = 0 }, // app1 ↔ app1
        .{ .post = 0, .tag = 1 }, // app1 post linked to an app2 tag
        .{ .post = 1, .tag = 2 }, // app2 post linked to an app1 tag
    };
    for (links) |l| {
        const sql_text = "INSERT INTO xj_post_tag (xj_post_id, xj_tag_id, app_id) VALUES (?, ?, ?)";
        _ = try drv.exec(sql_text, &.{
            .{ .int = post_ids[l.post] },
            .{ .int = tag_ids[l.tag] },
            .{ .int = if (l.post == 0) 1 else 2 },
        });
    }

    // Tenant 1: p1 only, and only its tenant-1 tag — the join must still work
    // (a filter that broke the join would return zero tags instead of one).
    tenant = 1;
    {
        var q = client.xj_post.Query();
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
    // Tenant 2: p2 only, and its only link points at a tenant-1 tag.
    tenant = 2;
    {
        var q = client.xj_post.Query();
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

test "SQLite: eager-loaded children respect privacy filters" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const ChildBase = schema("PrivacyEagerChild", .{
        .fields = &.{
            field.Int("parent_id"),
            field.String("name"),
            field.Int("owner_id"),
        },
        .policy = zent.privacy.Policy{
            .rules = &.{
                zent.privacy.Allow,
                zent.privacy.Filter(ownerFilter),
            },
        },
    });
    const ParentBase = schema("PrivacyEagerParent", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("children", ChildBase).Field("parent_id")},
    });

    const graph = comptime buildGraph(&.{ ParentBase, ChildBase });
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var parent = blk: {
        var b = try client.privacy_eager_parent.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "p");
        break :blk try b.Save();
    };
    defer zent.codegen.deinitEntity(infos, infos[0], &parent, allocator);
    for ([_]struct { name: []const u8, owner: i64 }{
        .{ .name = "mine", .owner = 1 },
        .{ .name = "theirs", .owner = 2 },
    }) |s| {
        var cc = client.privacy_eager_child.withContext(.{ .user_id = s.owner });
        var b = try cc.Create();
        defer b.deinit();
        _ = try b.setFieldValue("parent_id", parent.id);
        _ = try b.setFieldValue("name", s.name);
        _ = try b.setFieldValue("owner_id", s.owner);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[1], &e, allocator);
    }

    // The target's Filter policy must scope the eager load to the caller.
    {
        var c = client.privacy_eager_parent.withContext(.{ .user_id = 1 });
        var q = c.Query();
        defer q.deinit();
        _ = try q.WithEdge("children");
        const parents = try q.All();
        defer {
            for (parents.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            parents.deinit();
        }
        const children = parents.items[0].edges.children.?;
        try testing.expectEqual(@as(usize, 1), children.len);
        try testing.expectEqualStrings("mine", children[0].name);
    }
}

test "SQLite: QueryEdge edge traversal covers O2M, M2M and M2O" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const CarBase = schema("QtCar", .{
        .fields = &.{field.String("model")},
    });
    const GroupBase = schema("QtGroup", .{
        .fields = &.{field.String("name")},
        .mixins = &.{zent.core.mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const UserBase = schema("QtUser", .{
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
    _ = try drv.exec("DROP TABLE IF EXISTS qt_group_qt_user", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS qt_car", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS qt_group", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS qt_user", &.{});
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    // Single defer so the drops run junction → car → group → user (reverse
    // order would hit the FK constraints still in place).
    defer {
        _ = drv.exec("DROP TABLE IF EXISTS qt_group_qt_user", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS qt_car", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS qt_group", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS qt_user", &.{}) catch {};
    }

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var g1: i64 = 0;
    var g2: i64 = 0;
    var g3: i64 = 0;
    {
        var b = try client.qt_group.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "g1");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, group_info, &e, allocator);
        g1 = e.id;
    }
    {
        var b = try client.qt_group.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "g2");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, group_info, &e, allocator);
        g2 = e.id;
    }
    {
        var b = try client.qt_group.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "g3");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, group_info, &e, allocator);
        g3 = e.id;
    }

    var alice: i64 = 0;
    {
        var b = try client.qt_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "alice");
        _ = try b.AddEdge("groups", &.{ g1, g2 });
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, user_info, &e, allocator);
        alice = e.id;
    }
    var bob: i64 = 0;
    {
        var b = try client.qt_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "bob");
        _ = try b.AddEdge("groups", &.{g3});
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, user_info, &e, allocator);
        bob = e.id;
    }

    var bob_car: i64 = 0;
    {
        var b = try client.qt_car.Create();
        defer b.deinit();
        _ = try b.setFieldValue("model", "a1");
        _ = try b.setFieldValue("owner_id", alice);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, car_info, &e, allocator);
    }
    {
        var b = try client.qt_car.Create();
        defer b.deinit();
        _ = try b.setFieldValue("model", "a2");
        _ = try b.setFieldValue("owner_id", alice);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, car_info, &e, allocator);
    }
    {
        var b = try client.qt_car.Create();
        defer b.deinit();
        _ = try b.setFieldValue("model", "b1");
        _ = try b.setFieldValue("owner_id", bob);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, car_info, &e, allocator);
        bob_car = e.id;
    }

    // Soft-delete one of alice's groups; the traversal must not surface it.
    {
        var d = client.qt_group.Delete();
        defer d.deinit();
        _ = try d.Where(.{client.qt_group.predicates.idEQ(.{ .int = g2 })});
        try testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    // O2M: alice's two cars.
    {
        var cars = try client.qt_user.QueryEdge("cars", &.{alice});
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
        var cars = try client.qt_user.QueryEdge("cars", &.{ alice, bob });
        defer {
            for (cars.items) |*e| zent.codegen.deinitEntity(infos, car_info, e, allocator);
            cars.deinit();
        }
        try testing.expectEqual(@as(usize, 3), cars.items.len);
    }

    // M2M: alice belongs to g1 (g2 is soft-deleted).
    {
        var groups = try client.qt_user.QueryEdge("groups", &.{alice});
        defer {
            for (groups.items) |*e| zent.codegen.deinitEntity(infos, group_info, e, allocator);
            groups.deinit();
        }
        try testing.expectEqual(@as(usize, 1), groups.items.len);
        try testing.expectEqual(g1, groups.items[0].id);
    }

    // M2M: bob belongs to g3.
    {
        var groups = try client.qt_user.QueryEdge("groups", &.{bob});
        defer {
            for (groups.items) |*e| zent.codegen.deinitEntity(infos, group_info, e, allocator);
            groups.deinit();
        }
        try testing.expectEqual(@as(usize, 1), groups.items.len);
        try testing.expectEqual(g3, groups.items[0].id);
    }

    // M2O inverse: car -> owner.
    {
        var owners = try client.qt_car.QueryEdge("owner", &.{bob_car});
        defer {
            for (owners.items) |*e| zent.codegen.deinitEntity(infos, user_info, e, allocator);
            owners.deinit();
        }
        try testing.expectEqual(@as(usize, 1), owners.items.len);
        try testing.expectEqualStrings("bob", owners.items[0].name);
    }

    // Empty parent list short-circuits without touching the database.
    {
        var none = try client.qt_user.QueryEdge("cars", &[_]i64{});
        defer none.deinit();
        try testing.expectEqual(@as(usize, 0), none.items.len);
    }
}

test "SQLite: queryTargetsByValue traverses UUID-keyed parents" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const ItemBase = schema("UqvItem", .{
        .fields = &.{ field.String("model"), field.UUID("uqv_user_id") },
    });
    const UserBase = schema("UqvUser", .{
        .fields = &.{ field.UUID("id"), field.String("name") },
        .edges = &.{edge.To("items", ItemBase).Field("uqv_user_id")},
    });
    // An integer-keyed pair in the same graph exercises the i64 bridge.
    const BudgetBase = schema("UqvBudget", .{
        .fields = &.{ field.Int("amount"), field.Int("uqv_owner_id") },
    });
    const OwnerBase = schema("UqvOwner", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("budgets", BudgetBase).Field("uqv_owner_id")},
    });

    const infos = comptime buildGraph(&.{ UserBase, ItemBase, OwnerBase, BudgetBase }).types;
    const user_info = infos[0];
    const item_info = infos[1];
    const budget_info = infos[3];

    _ = try drv.exec("DROP TABLE IF EXISTS uqv_item", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS uqv_budget", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS uqv_user", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS uqv_owner", &.{});
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer {
        _ = drv.exec("DROP TABLE IF EXISTS uqv_item", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS uqv_budget", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS uqv_user", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS uqv_owner", &.{}) catch {};
    }

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    const alice_id = "01920000-0000-7000-8000-000000000001";
    const bob_id = "01920000-0000-7000-8000-000000000002";
    const users = [_][]const u8{ alice_id, bob_id };
    for (users, 0..) |uid, i| {
        var b = try client.uqv_user.Create();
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
        var b = try client.uqv_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("uqv_user_id", item[0]);
        _ = try b.setFieldValue("model", item[1]);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, item_info, &e, allocator);
    }

    // UUID/textual parents travel as `.string` values.
    {
        var rows = try Client.queryTargetsByValueUnscoped(infos, "UqvUser", "items", &.{.{ .string = alice_id }}, allocator, drv.asDriver());
        defer {
            for (rows.items) |*r| zent.codegen.deinitEntity(infos, item_info, r, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 2), rows.items.len);
        var saw_a1 = false;
        var saw_a2 = false;
        for (rows.items) |r| {
            if (std.mem.eql(u8, r.model, "a1")) saw_a1 = true;
            if (std.mem.eql(u8, r.model, "a2")) saw_a2 = true;
        }
        try testing.expect(saw_a1 and saw_a2);
    }

    // Multi-parent IN list spans both UUID keys.
    {
        var rows = try Client.queryTargetsByValueUnscoped(infos, "UqvUser", "items", &.{
            .{ .string = alice_id },
            .{ .string = bob_id },
        }, allocator, drv.asDriver());
        defer {
            for (rows.items) |*r| zent.codegen.deinitEntity(infos, item_info, r, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 3), rows.items.len);
    }

    // Empty parent list short-circuits without touching the database.
    {
        var rows = try Client.queryTargetsByValueUnscoped(infos, "UqvUser", "items", &[_]zent.sql.Value{}, allocator, drv.asDriver());
        defer rows.deinit();
        try testing.expectEqual(@as(usize, 0), rows.items.len);
    }

    // The integer bridge still binds `.int` parents.
    _ = try drv.exec("INSERT INTO uqv_owner (id, name) VALUES (1, 'o1')", &.{});
    _ = try drv.exec("INSERT INTO uqv_budget (id, amount, uqv_owner_id) VALUES (1, 10, 1)", &.{});
    _ = try drv.exec("INSERT INTO uqv_budget (id, amount, uqv_owner_id) VALUES (2, 20, 1)", &.{});
    {
        var rows = try Client.queryTargetsUnscoped(infos, "UqvOwner", "budgets", &.{1}, allocator, drv.asDriver());
        defer {
            for (rows.items) |*r| zent.codegen.deinitEntity(infos, budget_info, r, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 2), rows.items.len);
    }
}

test "SQLite: QueryEdge applies the target read contract (interceptor + privacy)" {
    // Regression guard for the fail-open/fail-closed split between the two
    // bulk neighbour readers: `WithEdge` scoped eager-loaded targets while
    // `queryTargets`/`QueryEdge` returned every target row. Both now funnel
    // through `codegen.query.appendTargetScopePreds`.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const ScChildBase = schema("ScChild", .{
        .fields = &.{
            field.Int("parent_id"),
            field.String("name"),
            field.Int("tenant_id"),
        },
    });
    const ScParentBase = schema("ScParent", .{
        .fields = &.{
            field.String("name"),
            field.Int("tenant_id"),
        },
        .edges = &.{edge.To("children", ScChildBase).Field("parent_id")},
    });
    // A second edge whose target carries a policy, so the deny path is
    // exercised by an entity that is otherwise reachable.
    const ScSecretBase = schema("ScSecret", .{
        .fields = &.{
            field.Int("parent_id"),
            field.String("body"),
            field.Int("owner_id"),
            // The interceptor injects `tenant_id` into every statement the
            // client runs, including this schema's writes, so the column has
            // to exist here too.
            field.Int("tenant_id"),
        },
        .policy = zent.privacy.Policy{
            .rules = &.{
                zent.privacy.Allow,
                zent.privacy.Filter(ownerFilter),
            },
        },
    });
    const ScParent = struct {
        pub const schema_name = ScParentBase.schema_name;
        pub const fields = ScParentBase.fields;
        pub const edges = &.{
            edge.To("children", ScChildBase).Field("parent_id"),
            edge.To("secrets", ScSecretBase).Field("parent_id"),
        };
        pub const indexes = ScParentBase.indexes;
    };

    const graph = comptime buildGraph(&.{ ScParent, ScChildBase, ScSecretBase });
    const infos = graph.types;
    const parent_info = infos[0];
    const child_info = infos[1];
    const secret_info = infos[2];

    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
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

    var parent_id: i64 = 0;
    {
        var b = try client.sc_parent.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "p1");
        _ = try b.setFieldValue("tenant_id", @as(i64, 1));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, parent_info, &e, allocator);
        parent_id = e.id;
    }
    for ([_]struct { name: []const u8, t: i64 }{
        .{ .name = "c-t1", .t = 1 },
        .{ .name = "c-t2", .t = 2 },
    }) |s| {
        var b = try client.sc_child.Create();
        defer b.deinit();
        _ = try b.setFieldValue("parent_id", parent_id);
        _ = try b.setFieldValue("name", s.name);
        _ = try b.setFieldValue("tenant_id", s.t);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, child_info, &e, allocator);
    }
    for ([_]struct { body: []const u8, owner: i64 }{
        .{ .body = "mine", .owner = 7 },
        .{ .body = "theirs", .owner = 8 },
    }) |s| {
        // The policy also gates writes, so the seeding client needs a context.
        client.sc_secret = client.sc_secret.withContext(zent.privacy.PrivacyContext{ .user_id = s.owner });
        var b = try client.sc_secret.Create();
        defer b.deinit();
        _ = try b.setFieldValue("parent_id", parent_id);
        _ = try b.setFieldValue("body", s.body);
        _ = try b.setFieldValue("owner_id", s.owner);
        _ = try b.setFieldValue("tenant_id", @as(i64, 1));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, secret_info, &e, allocator);
    }

    // QueryEdge now honors the interceptor: only the tenant-1 child.
    {
        var rows = try client.sc_parent.QueryEdge("children", &.{parent_id});
        defer {
            for (rows.items) |*r| zent.codegen.deinitEntity(infos, child_info, r, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 1), rows.items.len);
        try testing.expectEqualStrings("c-t1", rows.items[0].name);
    }

    // The raw helper is still available, and still soft-delete-only: it
    // returns both tenants. This is the documented escape hatch, not an
    // accident — the name is the audit marker.
    {
        var rows = try Client.queryTargetsUnscoped(infos, "ScParent", "children", &.{parent_id}, allocator, drv.asDriver());
        defer {
            for (rows.items) |*r| zent.codegen.deinitEntity(infos, child_info, r, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 2), rows.items.len);
    }

    // A policy-bearing target denies traversal without a privacy context
    // instead of silently returning rows the policy would filter.
    try testing.expectError(error.PrivacyDenied, Client.queryTargets(
        infos,
        "ScParent",
        "secrets",
        &.{parent_id},
        allocator,
        drv.asDriver(),
        null,
        null,
    ));

    // With a context the policy filter is applied to the target rows.
    {
        const ctx = zent.privacy.PrivacyContext{ .user_id = 7 };
        var rows = try Client.queryTargets(infos, "ScParent", "secrets", &.{parent_id}, allocator, drv.asDriver(), ctx, null);
        defer {
            for (rows.items) |*r| zent.codegen.deinitEntity(infos, secret_info, r, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 1), rows.items.len);
        try testing.expectEqualStrings("mine", rows.items[0].body);
    }

    // The unscoped helper bypasses the policy as well — spelled out here so
    // the difference between the two helpers is pinned by a test.
    {
        var rows = try Client.queryTargetsUnscoped(infos, "ScParent", "secrets", &.{parent_id}, allocator, drv.asDriver());
        defer {
            for (rows.items) |*r| zent.codegen.deinitEntity(infos, secret_info, r, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 2), rows.items.len);
    }
}

test "SQLite: the nullability self-check reports schema/DDL drift" {
    // The fourth consumer report: the database and the schema can disagree about
    // NULL, silently, until a read fails. `migrateSchema` adds what is missing
    // but never touches an existing column's nullability, and this is the moment
    // the two are known to meet — so the check runs there and is callable
    // directly (this test uses the direct form, since a logged warning is not
    // assertable).
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const DriftBase = schema("NullDriftRow", .{
        .fields = &.{
            field.String("strict_col"),
            field.String("loose_col").Optional(),
        },
    });
    const graph = comptime buildGraph(&.{DriftBase});
    const infos = graph.types;

    // A legacy table: the column the schema declares NOT NULL is nullable here,
    // and the one the schema declares optional is NOT NULL.
    _ = try drv.exec(
        "CREATE TABLE null_drift_row (id INTEGER PRIMARY KEY AUTOINCREMENT, strict_col TEXT, loose_col TEXT NOT NULL)",
        &.{},
    );

    const drifts = try migrate.checkNullability(allocator, drv.asDriver(), infos);
    defer migrate.freeNullabilityDrift(allocator, drifts);

    try testing.expectEqual(@as(usize, 2), drifts.len);
    var saw_strict = false;
    var saw_loose = false;
    for (drifts) |d| {
        try testing.expectEqualStrings("null_drift_row", d.table);
        if (std.mem.eql(u8, d.column, "strict_col")) {
            saw_strict = true;
            try testing.expect(!d.schema_optional);
            try testing.expect(d.db_nullable);
            // This is the direction that fails at read time.
            try testing.expect(d.breaksReads());
        } else if (std.mem.eql(u8, d.column, "loose_col")) {
            saw_loose = true;
            try testing.expect(d.schema_optional);
            try testing.expect(!d.db_nullable);
            try testing.expect(!d.breaksReads());
        }
    }
    try testing.expect(saw_strict and saw_loose);

    // The same check also runs inside `migrateSchema` (that is the point: it is
    // the moment the schema and the database are known to meet), reported as a
    // warning rather than a return value.
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    // As a gate: the drifted table above has the read-breaking direction, so
    // both strictness levels refuse it. This is the form a consumer whose DDL is
    // Flyway-style can actually use — `migrateSchema` never runs for them.
    try testing.expectError(
        error.NullabilityDrift,
        migrate.assertNullability(allocator, drv.asDriver(), infos, .read_breaking_only),
    );
    try testing.expectError(
        error.NullabilityDrift,
        migrate.assertNullability(allocator, drv.asDriver(), infos, .any),
    );

    // A benign-only disagreement (schema optional, column NOT NULL) is refused
    // by `.any` and allowed by `.read_breaking_only`: inserting a NULL fails
    // loudly there, so it is not worth blocking a deploy over.
    {
        const BenignBase = schema("NullBenignRow", .{
            .fields = &.{field.String("optional_col").Optional()},
        });
        const benign_graph = comptime buildGraph(&.{BenignBase});
        const benign_infos = benign_graph.types;
        _ = try drv.exec("CREATE TABLE null_benign_row (id INTEGER PRIMARY KEY AUTOINCREMENT, optional_col TEXT NOT NULL)", &.{});
        try testing.expectError(
            error.NullabilityDrift,
            migrate.assertNullability(allocator, drv.asDriver(), benign_infos, .any),
        );
        try migrate.assertNullability(allocator, drv.asDriver(), benign_infos, .read_breaking_only);
        _ = try drv.exec("DROP TABLE null_benign_row", &.{});
    }

    // An agreed schema reports nothing.
    _ = try drv.exec("DROP TABLE null_drift_row", &.{});
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    const clean = try migrate.checkNullability(allocator, drv.asDriver(), infos);
    defer migrate.freeNullabilityDrift(allocator, clean);
    try testing.expectEqual(@as(usize, 0), clean.len);
}

test "SQLite: a raw predicate's OR cannot escape an injected scope predicate" {
    // The WHERE list is joined with a bare `" AND "`, so an unparenthesised raw
    // fragment containing `OR` used to bind the injected scope predicate to the
    // second operand only: `WHERE a = 1 OR b = 2 AND app_id = ?` returns rows
    // whose `a = 1` regardless of tenant. Raw predicates are rendered inside
    // parentheses now; this test proves it with rows, not with SQL text.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const RowBase = schema("RawOrRow", .{
        .fields = &.{
            field.String("code"),
            field.Int("app_id"),
            field.Int("a"),
            field.Int("b"),
        },
    });

    const graph = comptime buildGraph(&.{RowBase});
    const infos = graph.types;

    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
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

    // Tenant 2 owns the row that `a = 1` matches; the OR branch would find it.
    for ([_]struct { code: []const u8, app: i64, a: i64, b: i64 }{
        .{ .code = "t1", .app = 1, .a = 0, .b = 2 },
        .{ .code = "t2", .app = 2, .a = 1, .b = 0 },
    }) |seed| {
        var b = try client.raw_or_row.Create();
        defer b.deinit();
        _ = try b.setFieldValue("code", seed.code);
        _ = try b.setFieldValue("app_id", seed.app);
        _ = try b.setFieldValue("a", seed.a);
        _ = try b.setFieldValue("b", seed.b);
        var e = try b.Save();
        defer client.raw_or_row.deinitRow(&e);
    }

    {
        var q = client.raw_or_row.Query();
        defer q.deinit();
        _ = try q.Where(&.{zent.sql.Raw("a = 1 OR b = 2")});
        var rows = try q.All();
        defer client.raw_or_row.deinitRows(&rows);
        // Tenant 1's own row only: `t2` satisfies `a = 1`, and must not survive
        // the injected `app_id = 1`.
        try testing.expectEqual(@as(usize, 1), rows.items.len);
        try testing.expectEqualStrings("t1", rows.items[0].code);
    }

    // The same fragment written with `?` placeholders goes through the same
    // path.
    {
        var q = client.raw_or_row.Query();
        defer q.deinit();
        _ = try q.Where(&.{zent.sql.RawArgs("a = ? OR b = ?", &.{ .{ .int = 1 }, .{ .int = 2 } })});
        var rows = try q.All();
        defer client.raw_or_row.deinitRows(&rows);
        try testing.expectEqual(@as(usize, 1), rows.items.len);
        try testing.expectEqualStrings("t1", rows.items[0].code);
    }
}

test "SQLite: checkSchema reports every kind of schema/DDL drift" {
    // The reason this exists: a column the schema believes in but the database
    // does not have makes every query mentioning it fail, and a handler that
    // swallows errors reports "empty result" for months. `migrateSchema` adds
    // what is missing, but a consumer whose DDL lives in `.sql` files never runs
    // it — they call this instead (see ZENT_IMPROVEMENTS.md item 6).
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const DriftBase = schema("SchemaDriftRow", .{
        .fields = &.{
            field.String("kept_col"),
            field.Int("absent_col"), // schema has it, the table will not
            field.String("nul_col"),
            field.Int("typed_col"),
        },
    });
    const graph = comptime buildGraph(&.{DriftBase});
    const infos = graph.types;

    // A legacy table: `absent_col` is missing, `extra_col` is unknown to the
    // schema, `nul_col` is nullable where the schema says NOT NULL, and
    // `typed_col` is TEXT where the schema says INTEGER.
    _ = try drv.exec(
        "CREATE TABLE schema_drift_row (id INTEGER PRIMARY KEY AUTOINCREMENT, kept_col TEXT NOT NULL, nul_col TEXT, typed_col TEXT, extra_col TEXT)",
        &.{},
    );

    const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
    defer migrate.freeSchemaDrift(allocator, drifts);

    var seen_missing_col = false;
    var seen_extra_col = false;
    var seen_nullable = false;
    var seen_type = false;
    for (drifts) |d| {
        try testing.expectEqualStrings("schema_drift_row", d.table);
        if (std.mem.eql(u8, d.column, "absent_col")) {
            seen_missing_col = d.kind == .missing_column;
        } else if (std.mem.eql(u8, d.column, "extra_col")) {
            seen_extra_col = d.kind == .extra_column;
        } else if (std.mem.eql(u8, d.column, "nul_col")) {
            seen_nullable = d.kind == .nullability and d.schema_optional == false and d.db_nullable;
            try testing.expect(d.breaksReads());
        } else if (std.mem.eql(u8, d.column, "typed_col")) {
            seen_type = d.kind == .type_mismatch;
        }
    }
    try testing.expect(seen_missing_col and seen_extra_col and seen_nullable and seen_type);

    // A table the schema knows and the database does not.
    {
        const AbsentBase = schema("SchemaDriftAbsent", .{ .fields = &.{field.String("body")} });
        const absent_graph = comptime buildGraph(&.{AbsentBase});
        const absent_infos = absent_graph.types;
        const absent = try migrate.checkSchema(allocator, drv.asDriver(), absent_infos);
        defer migrate.freeSchemaDrift(allocator, absent);
        try testing.expectEqual(@as(usize, 1), absent.len);
        try testing.expectEqual(migrate.SchemaDrift.Kind.missing_table, absent[0].kind);
        // The gate form fails on any of it under `.any`, and only the
        // read-breaking kinds under `.read_breaking_only`.
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), absent_infos, .any));
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), absent_infos, .read_breaking_only));
    }

    // `checkNullability` is the same traversal, filtered (it drives
    // `assertNullability` and the report inside `migrateSchema`).
    const nulls = try migrate.checkNullability(allocator, drv.asDriver(), infos);
    defer migrate.freeNullabilityDrift(allocator, nulls);
    // Two: `nul_col` is nullable in the DDL, and so is `typed_col` — whose type
    // is also wrong, which is why one column can appear under two kinds.
    try testing.expectEqual(@as(usize, 2), nulls.len);
    try testing.expectEqualStrings("nul_col", nulls[0].column);
    try testing.expectEqualStrings("typed_col", nulls[1].column);
}

test "SQLite: checkSchema reports a UNIQUE column and a foreign key the database lacks" {
    // The two gaps a `.sql`-file consumer never hears about: `Unique()` is
    // inlined into CREATE TABLE (it is not one of `info.indexes`, so the index
    // comparison cannot see it) and a foreign key is added to `CREATE TABLE`
    // only — `migrateSchema` never ALTERs an existing table to add a
    // constraint, by design.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // The names avoid the `sqlite_` prefix: SQLite reserves it for itself and
    // refuses to create the table at all.
    const SqDriftOwner = schema("SqDriftOwner", .{ .fields = &.{field.String("name")} });

    // The table as it was built: no UNIQUE on `vin`, and no edge yet.
    const SqDriftCarBefore = schema("SqDriftCar", .{
        .fields = &.{ field.String("model"), field.String("vin") },
    });
    const before_graph = comptime buildGraph(&.{ SqDriftOwner, SqDriftCarBefore });
    try migrate.migrateSchema(allocator, drv.asDriver(), before_graph.types);

    // The schema as it is now: `vin` declared UNIQUE, the edge declared.
    const SqDriftCarAfter = schema("SqDriftCar", .{
        .fields = &.{ field.String("model"), field.String("vin").Unique() },
        .edges = &.{edge.From("owner", SqDriftOwner)},
    });
    const after_graph = comptime buildGraph(&.{ SqDriftOwner, SqDriftCarAfter });
    const infos = after_graph.types;

    // The edge's column exists (added out of band, matching type and
    // nullability), the constraint does not.
    _ = try drv.exec("ALTER TABLE sq_drift_car ADD COLUMN owner_id INTEGER", &.{});

    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);

        var unique_drift: ?migrate.SchemaDrift = null;
        var fk_drift: ?migrate.SchemaDrift = null;
        for (drifts) |d| {
            try testing.expectEqualStrings("sq_drift_car", d.table);
            if (d.kind == .unique_constraint) unique_drift = d;
            if (d.kind == .missing_foreign_key) fk_drift = d;
        }
        try testing.expectEqual(@as(usize, 2), drifts.len);
        try testing.expect(unique_drift != null);
        try testing.expectEqualStrings("vin", unique_drift.?.column);
        try testing.expectEqualStrings(
            "schema declares the column UNIQUE, database has no unique constraint covering it",
            unique_drift.?.index_detail,
        );
        try testing.expect(fk_drift != null);
        try testing.expectEqualStrings("owner_id", fk_drift.?.column);
        try testing.expectEqualStrings(
            "schema declares FOREIGN KEY (owner_id) REFERENCES sq_drift_owner (id), database has none",
            fk_drift.?.index_detail,
        );
        try testing.expect(!unique_drift.?.breaksReads());
        try testing.expect(!fk_drift.?.breaksReads());
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .read_breaking_only);
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .any));
    }

    // The same declarations on a table the schema built itself: `migrateSchema`
    // emits both the inline UNIQUE and the FOREIGN KEY clause, `checkSchema`
    // reads them back, and the pair agrees.
    const SqDriftCarOk = schema("SqDriftCarOk", .{
        .fields = &.{ field.String("model"), field.String("vin").Unique() },
        .edges = &.{edge.From("owner", SqDriftOwner)},
    });
    const ok_graph = comptime buildGraph(&.{ SqDriftOwner, SqDriftCarOk });
    try migrate.migrateSchema(allocator, drv.asDriver(), ok_graph.types);

    const agreeing = try migrate.checkSchema(allocator, drv.asDriver(), ok_graph.types);
    defer migrate.freeSchemaDrift(allocator, agreeing);
    try testing.expectEqual(@as(usize, 0), agreeing.len);
}

test "SQLite: add_missing_foreign_keys is a no-op, and the drift stays a report" {
    // SQLite has no `ALTER TABLE ADD CONSTRAINT`, so the only way to add a
    // foreign key to a table that exists is to rebuild the table — a feature of
    // its own, deliberately not part of this option. So the option changes
    // nothing here: no statement is planned, the migration runs clean, the key
    // is still absent, and `checkSchema` keeps reporting it. The boundary is
    // asserted rather than assumed, so a future table-rebuild feature has to
    // change this case on purpose.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const SqFkOwner = schema("SqFkOwner", .{ .fields = &.{field.String("name")} });
    const SqFkCarBefore = schema("SqFkCar", .{
        .fields = &.{ field.String("model"), field.String("vin") },
    });
    const before_graph = comptime buildGraph(&.{ SqFkOwner, SqFkCarBefore });
    try migrate.migrateSchema(allocator, drv.asDriver(), before_graph.types);

    const SqFkCar = schema("SqFkCar", .{
        .fields = &.{ field.String("model"), field.String("vin") },
        .edges = &.{edge.From("owner", SqFkOwner)},
    });
    const graph = comptime buildGraph(&.{ SqFkOwner, SqFkCar });
    const infos = graph.types;

    _ = try drv.exec("ALTER TABLE sq_fk_car ADD COLUMN owner_id INTEGER", &.{});

    // The plan, with the option on: nothing that adds a constraint, on SQLite.
    var plan = try migrate.planMigrateStatements(allocator, drv.asDriver(), infos, .{ .add_missing_foreign_keys = true }, &.{});
    defer migrate.freePlannedStatements(allocator, &plan);
    for (plan.items) |st| {
        try testing.expect(std.mem.indexOf(u8, st.sql, "ADD CONSTRAINT") == null);
        try testing.expect(std.mem.indexOf(u8, st.sql, "VALIDATE CONSTRAINT") == null);
        // A `CREATE TABLE`'s inline `FOREIGN KEY` is the only place one may
        // appear: no ALTER was planned for it.
        if (std.mem.indexOf(u8, st.sql, "ALTER TABLE") != null) {
            try testing.expect(std.mem.indexOf(u8, st.sql, "FOREIGN KEY") == null);
        }
    }

    // The real run is clean (the option is not an error here) and adds nothing.
    try migrate.migrateSchemaWithOptions(allocator, drv.asDriver(), infos, .{ .add_missing_foreign_keys = true });
    var keys = try migrate.getExistingForeignKeys(allocator, drv.asDriver(), "sq_fk_car");
    defer migrate.freeExistingForeignKeys(allocator, &keys);
    try testing.expectEqual(@as(usize, 0), keys.items.len);

    const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
    defer migrate.freeSchemaDrift(allocator, drifts);
    try testing.expectEqual(@as(usize, 1), drifts.len);
    try testing.expectEqual(migrate.SchemaDrift.Kind.missing_foreign_key, drifts[0].kind);
}

test "SQLite: checkSchema reports a view the database does not have, and getExistingViews reads one it does" {
    // Views were the one declared shape `checkSchema` never looked at (the
    // entity loop skipped `is_view` outright). The failure that let through:
    // the view is declared, `migrateSchema` records `create_view`, the view is
    // later dropped out of band — and nothing re-checked it, so `SELECT … FROM
    // the_view` errored while `assertSchema` stayed green.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const SqViewBase = schema("SqViewBase", .{ .fields = &.{field.String("name")} });
    const SqActiveView = schema("SqActiveView", .{
        .view = true,
        .view_sql = "SELECT id, name FROM sq_view_base",
        .fields = &.{field.String("name")},
    });
    const graph = comptime buildGraph(&.{ SqViewBase, SqActiveView });
    const infos = graph.types;

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    // The view `migrateSchema` built is a relation `checkSchema` can see, on
    // both gates. Until this change the check never asked the question.
    {
        const agreeing = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, agreeing);
        try testing.expectEqual(@as(usize, 0), agreeing.len);
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .any);

        var views = try migrate.getExistingViews(allocator, drv.asDriver(), "sq_active_view");
        defer migrate.freeExistingViews(allocator, &views);
        try testing.expectEqual(@as(usize, 1), views.items.len);
        try testing.expectEqualStrings("sq_active_view", views.items[0].name);
        // SQLite keeps the statement text, so what comes back is the whole
        // `CREATE VIEW IF NOT EXISTS …` — not `view_sql`. Nothing compares the
        // two (see `getExistingViews`), and this is the assertion saying why.
        try testing.expect(!std.mem.eql(u8, views.items[0].definition, SqActiveView.view_sql.?));
        try testing.expect(std.mem.indexOf(u8, views.items[0].definition, "SELECT id, name FROM sq_view_base") != null);

        // A name that is not a view answers an empty list, not an error — the
        // table beside it included.
        var base_is_not_a_view = try migrate.getExistingViews(allocator, drv.asDriver(), "sq_view_base");
        defer migrate.freeExistingViews(allocator, &base_is_not_a_view);
        try testing.expectEqual(@as(usize, 0), base_is_not_a_view.items.len);
    }

    // Dropped out of band: reported, and the gate that exists to stop a deploy
    // that breaks reads has to fail on it.
    _ = try drv.exec("DROP VIEW sq_active_view", &.{});
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 1), drifts.len);
        try testing.expectEqual(migrate.SchemaDrift.Kind.missing_view, drifts[0].kind);
        try testing.expectEqualStrings("sq_active_view", drifts[0].table);
        try testing.expect(drifts[0].breaksReads());
        // The read really does fail; that is the stake behind `breaksReads`.
        try testing.expectError(error.SqlitePrepareFailed, drv.query("SELECT id, name FROM sq_active_view", &.{}));
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .read_breaking_only));
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .any));
    }

    // `migrateSchema` heals it: it re-creates a view whose recorded version is
    // present but whose relation is gone — the out-of-band-drop path it already
    // has for tables. The report and the repair are separate, which is the
    // point of a check the `.sql`-file consumer can call.
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    const healed = try migrate.checkSchema(allocator, drv.asDriver(), infos);
    defer migrate.freeSchemaDrift(allocator, healed);
    try testing.expectEqual(@as(usize, 0), healed.len);
}

test "SQLite: checkSchema reports a missing M2M junction table" {
    // An M2M edge is joined through a junction table that is not an entity, so
    // the loop `checkSchema` walks — `infos` — never looked at it. The failure
    // that let through: the edge is declared, `migrateSchema` records
    // `create_junction`, the table is later dropped out of band — and nothing
    // re-checked it, so a query over the edge errored while `assertSchema`
    // stayed green. Same silent class as the view case above.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const SqJcMemberBase = schema("SqJcMember", .{ .fields = &.{field.String("name")} });
    const SqJcTagBase = schema("SqJcTag", .{ .fields = &.{field.String("label")} });
    // Both sides declare the edge, which is what makes it M2M — and what makes
    // an absent junction table a single report rather than two.
    const SqJcMember = struct {
        pub const schema_name = SqJcMemberBase.schema_name;
        pub const fields = SqJcMemberBase.fields;
        pub const edges = &.{edge.To("tags", SqJcTagBase)};
        pub const indexes = SqJcMemberBase.indexes;
    };
    const SqJcTag = struct {
        pub const schema_name = SqJcTagBase.schema_name;
        pub const fields = SqJcTagBase.fields;
        pub const edges = &.{edge.To("members", SqJcMemberBase)};
        pub const indexes = SqJcTagBase.indexes;
    };
    const graph = comptime buildGraph(&.{ SqJcMember, SqJcTag });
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

    // Dropped out of band: reported, and the gate that exists to stop a deploy
    // that breaks reads has to fail on it.
    _ = try drv.exec("DROP TABLE sq_jc_member_sq_jc_tag", &.{});
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 1), drifts.len);
        try testing.expectEqual(migrate.SchemaDrift.Kind.missing_junction_table, drifts[0].kind);
        try testing.expectEqualStrings("sq_jc_member_sq_jc_tag", drifts[0].table);
        // No column semantics for this kind: the relation is what is missing,
        // the edge that needs it and its expected columns are in the detail.
        try testing.expectEqualStrings("", drifts[0].column);
        try testing.expect(std.mem.indexOf(u8, drifts[0].index_detail, "sq_jc_member <-> sq_jc_tag") != null);
        try testing.expect(std.mem.indexOf(u8, drifts[0].index_detail, "database has no relation named sq_jc_member_sq_jc_tag") != null);
        try testing.expect(drifts[0].breaksReads());
        // The relation query really does fail; that is the stake behind
        // `breaksReads`.
        try testing.expectError(error.SqlitePrepareFailed, drv.query("SELECT sq_jc_member_id, sq_jc_tag_id FROM sq_jc_member_sq_jc_tag", &.{}));
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .read_breaking_only));
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .any));
    }

    // `migrateSchema` heals it: the recorded `create_junction` version is
    // present but the relation is gone, so the junction table is re-created —
    // the out-of-band-drop path it already has for tables and views.
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    const healed = try migrate.checkSchema(allocator, drv.asDriver(), infos);
    defer migrate.freeSchemaDrift(allocator, healed);
    try testing.expectEqual(@as(usize, 0), healed.len);
}

test "SQLite: checkSchema reports a present M2M junction table whose shape is wrong" {
    // The other half of the junction check, and the failure that motivated it:
    // a table of the right *name* is not a junction table. Columns the relation
    // query names but the table does not have fail the query with
    // `no such column`, and a table with no key over the pair accepts the same
    // link twice — so the relation query answers with the same neighbour twice.
    // Both were silent: the v0.62.0 check compared the relation's existence and
    // nothing else.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const SqJsMemberBase = schema("SqJsMember", .{ .fields = &.{field.String("name")} });
    const SqJsTagBase = schema("SqJsTag", .{ .fields = &.{field.String("label")} });
    const SqJsMember = struct {
        pub const schema_name = SqJsMemberBase.schema_name;
        pub const fields = SqJsMemberBase.fields;
        pub const edges = &.{edge.To("tags", SqJsTagBase)};
        pub const indexes = SqJsMemberBase.indexes;
    };
    const SqJsTag = struct {
        pub const schema_name = SqJsTagBase.schema_name;
        pub const fields = SqJsTagBase.fields;
        pub const edges = &.{edge.To("members", SqJsMemberBase)};
        pub const indexes = SqJsTagBase.indexes;
    };
    const graph = comptime buildGraph(&.{ SqJsMember, SqJsTag });
    const infos = graph.types;

    // The junction table `migrateSchema` builds is the reference shape: its two
    // columns, its composite primary key and its two foreign keys satisfy all
    // three comparisons. (If they did not, every consumer with an M2M edge would
    // see a drift the moment they upgraded.)
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    {
        const agreeing = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, agreeing);
        try testing.expectEqual(@as(usize, 0), agreeing.len);
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .any);
    }

    // A hand-created table under the junction's name with neither the columns
    // nor the keys.
    _ = try drv.exec("DROP TABLE sq_js_member_sq_js_tag", &.{});
    _ = try drv.exec("CREATE TABLE sq_js_member_sq_js_tag (id INTEGER PRIMARY KEY)", &.{});
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 5), drifts.len);

        var missing_columns: usize = 0;
        var pair_uniqueness: usize = 0;
        var missing_fks: usize = 0;
        var read_breaking: usize = 0;
        for (drifts) |d| {
            try testing.expectEqualStrings("sq_js_member_sq_js_tag", d.table);
            switch (d.kind) {
                .missing_column => {
                    missing_columns += 1;
                    try testing.expect(d.breaksReads());
                    read_breaking += 1;
                },
                .junction_pair_uniqueness => pair_uniqueness += 1,
                .missing_foreign_key => missing_fks += 1,
                else => return error.TestUnexpectedResult,
            }
        }
        try testing.expectEqual(@as(usize, 2), missing_columns);
        try testing.expectEqual(@as(usize, 1), pair_uniqueness);
        try testing.expectEqual(@as(usize, 2), missing_fks);
        try testing.expectEqual(@as(usize, 2), read_breaking);
        // The two constraint kinds are write-side: only the missing columns may
        // stop a deploy, and they are why `read_breaking_only` fails here.
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .read_breaking_only));
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .any));
    }

    // The columns are right, so every query over the edge runs — but nothing
    // keys the pair and nothing points the columns at the two entity tables.
    // `read_breaking_only` now passes and `.any` still reports, which is the
    // split this check is built on.
    _ = try drv.exec("DROP TABLE sq_js_member_sq_js_tag", &.{});
    _ = try drv.exec("CREATE TABLE sq_js_member_sq_js_tag (sq_js_member_id INTEGER NOT NULL, sq_js_tag_id INTEGER NOT NULL)", &.{});
    {
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 3), drifts.len);
        for (drifts) |d| {
            try testing.expect(d.kind == .junction_pair_uniqueness or d.kind == .missing_foreign_key);
            try testing.expect(!d.breaksReads());
        }
        // The relation query really does run: the stake behind `breaksReads`
        // being false for these two kinds.
        var rows = try drv.query("SELECT sq_js_member_id, sq_js_tag_id FROM sq_js_member_sq_js_tag", &.{});
        rows.deinit();
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .read_breaking_only);
        try testing.expectError(error.SchemaDrift, migrate.assertSchema(allocator, drv.asDriver(), infos, .any));
    }

    // The shape the junction should have had, created by hand the way a consumer
    // with a `.sql` DDL would create it — and the only thing that makes the
    // check green again. `migrateSchema` deliberately does not reshape a junction
    // table, so nothing else would.
    _ = try drv.exec("DROP TABLE sq_js_member_sq_js_tag", &.{});
    _ = try drv.exec(
        "CREATE TABLE sq_js_member_sq_js_tag (" ++
            "sq_js_member_id INTEGER NOT NULL, sq_js_tag_id INTEGER NOT NULL, " ++
            "PRIMARY KEY (sq_js_member_id, sq_js_tag_id), " ++
            "FOREIGN KEY (sq_js_member_id) REFERENCES sq_js_member (id) ON DELETE CASCADE ON UPDATE CASCADE, " ++
            "FOREIGN KEY (sq_js_tag_id) REFERENCES sq_js_tag (id) ON DELETE CASCADE ON UPDATE CASCADE)",
        &.{},
    );
    {
        const agreeing = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, agreeing);
        try testing.expectEqual(@as(usize, 0), agreeing.len);
        try migrate.assertSchema(allocator, drv.asDriver(), infos, .any);
    }
}

test "SQLite: a scan failure names the table and the offending column" {
    // `error.TypeMismatch` on its own names neither, which is the third of four
    // consumer reports in this batch. The diagnosis is emitted through
    // `std.log` on the failure path only (the happy path does no extra work),
    // so this test asserts the error and the build log carries the message.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const ReportBase = schema("ScanDiagRow", .{
        .fields = &.{
            field.String("name"),
            field.Int("count"),
        },
    });

    const graph = comptime buildGraph(&.{ReportBase});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // A legacy database that allows NULL where the schema does not — the shape
    // this diagnosis exists for. (The schema's own DDL is NOT NULL, so writing
    // it through raw SQL is the only way to produce it.)
    _ = try drv.exec("PRAGMA writable_schema = ON", &.{});
    _ = try drv.exec("DROP TABLE scan_diag_row", &.{});
    _ = try drv.exec("CREATE TABLE scan_diag_row (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, count INTEGER NOT NULL)", &.{});
    _ = try drv.exec("INSERT INTO scan_diag_row (name, count) VALUES (NULL, 1)", &.{});

    var q = client.scan_diag_row.Query();
    defer q.deinit();
    var rows = q.All() catch |err| {
        // The message itself is in the log; the contract is the error type.
        try testing.expectEqual(error.TypeMismatch, err);
        return;
    };
    defer client.scan_diag_row.deinitRows(&rows);
    return error.ExpectedScanFailure;
}

test "SQLite: Has{Edge}() cannot be satisfied by a soft-deleted neighbor" {
    // `Has{Edge}()`, `NotHas{Edge}()` and `Has{Edge}With()` are EXISTS
    // subqueries over the target table, and they used to ignore the target's
    // soft-delete scope — so a trashed row satisfied an existence filter. That is
    // the same leak the eager-loading path closed in v0.35, in the one place that
    // went around it. ent scopes `Has*` the same way.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const ChildBase = schema("HasScopeChild", .{
        .fields = &.{ field.Int("parent_id"), field.String("name") },
        .mixins = &.{zent.core.mixin.SoftDeleteMixin},
        .soft_delete = true,
    });
    const ParentBase = schema("HasScopeParent", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("children", ChildBase).Field("parent_id")},
    });

    const graph = comptime buildGraph(&.{ ParentBase, ChildBase });
    const infos = graph.types;
    const parent_info = infos[0];
    const child_info = infos[1];

    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    // Two parents: one with a trashed child only, one with a live child.
    var trashed_parent: i64 = 0;
    var live_parent: i64 = 0;
    for ([_][]const u8{ "trashed-only", "live" }) |name| {
        var b = try client.has_scope_parent.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", name);
        var e = try b.Save();
        defer client.has_scope_parent.deinitRow(&e);
        if (std.mem.eql(u8, name, "trashed-only")) trashed_parent = e.id else live_parent = e.id;
    }
    var trashed_child: i64 = 0;
    {
        var b = try client.has_scope_child.Create();
        defer b.deinit();
        _ = try b.setFieldValue("parent_id", trashed_parent);
        _ = try b.setFieldValue("name", "gone");
        var e = try b.Save();
        defer client.has_scope_child.deinitRow(&e);
        trashed_child = e.id;
    }
    {
        var b = try client.has_scope_child.Create();
        defer b.deinit();
        _ = try b.setFieldValue("parent_id", live_parent);
        _ = try b.setFieldValue("name", "here");
        var e = try b.Save();
        defer client.has_scope_child.deinitRow(&e);
    }
    {
        var d = client.has_scope_child.Delete();
        defer d.deinit();
        _ = try d.Where(.{client.has_scope_child.predicates.idEQ(.{ .int = trashed_child })});
        try testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    const preds = client.has_scope_parent.predicates;

    // `Has`: the trashed-only parent does not have children any more.
    {
        var q = client.has_scope_parent.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.HasChildren()});
        var rows = try q.All();
        defer client.has_scope_parent.deinitRows(&rows);
        try testing.expectEqual(@as(usize, 1), rows.items.len);
        try testing.expectEqualStrings("live", rows.items[0].name);
    }
    // `NotHas`: and it is the one that has none.
    {
        var q = client.has_scope_parent.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.NotHasChildren()});
        var rows = try q.All();
        defer client.has_scope_parent.deinitRows(&rows);
        try testing.expectEqual(@as(usize, 1), rows.items.len);
        try testing.expectEqualStrings("trashed-only", rows.items[0].name);
    }
    // `Has…With`: the caller's predicate is ANDed to the scope, not instead of it.
    {
        var q = client.has_scope_parent.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.HasChildrenWith(&.{client.has_scope_child.predicates.nameEQ(.{ .string = "gone" })})});
        var rows = try q.All();
        defer client.has_scope_parent.deinitRows(&rows);
        try testing.expectEqual(@as(usize, 0), rows.items.len);
    }
    {
        var q = client.has_scope_parent.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.HasChildrenWith(&.{client.has_scope_child.predicates.nameEQ(.{ .string = "here" })})});
        var rows = try q.All();
        defer client.has_scope_parent.deinitRows(&rows);
        try testing.expectEqual(@as(usize, 1), rows.items.len);
    }
    _ = parent_info;
    _ = child_info;
}

test "SQLite: zent.scope scopes a raw SELECT that bypasses the builders" {
    // End-to-end proof of the raw-SQL scope entry point: the statement is
    // written by hand, so nothing in the fluent path is involved. Without the
    // fragment the same statement returns every tenant's rows (asserted
    // below), which is the shape of the cross-tenant reads zapi reported.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const OrderBase = schema("ScopeRawOrder", .{
        .fields = &.{
            field.String("code"),
            field.Int("app_id"),
        },
        .mixins = &.{zent.core.mixin.SoftDeleteMixin},
        .soft_delete = true,
    });

    const graph = comptime buildGraph(&.{OrderBase});
    const infos = graph.types;
    const info = infos[0];

    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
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

    var ids: [3]i64 = undefined;
    for (&ids, 0..) |*out, i| {
        var b = try client.scope_raw_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("code", if (i == 0) "o1" else if (i == 1) "o2" else "o3");
        _ = try b.setFieldValue("app_id", @as(i64, if (i == 1) 2 else 1));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, info, &e, allocator);
        out.* = e.id;
    }
    // Soft-delete the third order: the raw scope must hide it the way the
    // builders do.
    {
        var d = client.scope_raw_order.Delete();
        defer d.deinit();
        _ = try d.Where(.{client.scope_raw_order.predicates.idEQ(.{ .int = ids[2] })});
        try testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    // The hand-written statement, unscoped — the leak, for contrast.
    {
        var rows = try drv.query("SELECT code FROM scope_raw_order", &.{});
        defer rows.deinit();
        var n: usize = 0;
        while (rows.next()) |_| n += 1;
        if (rows.nextError()) |err| return err;
        try testing.expectEqual(@as(usize, 3), n);
    }

    // The same statement with the fragment spliced in.
    {
        var scope = try zent.scope.forClient(infos, "scope_raw_order", &client.scope_raw_order, .{});
        defer scope.deinit();

        const stmt = try zent.scope.withClause(scope, allocator, "SELECT code FROM scope_raw_order", false);
        defer allocator.free(stmt);

        var rows = try drv.query(stmt, scope.args);
        defer rows.deinit();
        var n: usize = 0;
        var saw_o1 = false;
        while (rows.next()) |row| {
            n += 1;
            if (std.mem.eql(u8, row.getText(0).?, "o1")) saw_o1 = true;
        }
        if (rows.nextError()) |err| return err;
        // Only tenant 1's live row survives: `o2` belongs to tenant 2 and
        // `o3` is soft-deleted.
        try testing.expectEqual(@as(usize, 1), n);
        try testing.expect(saw_o1);
    }

    // `forClient` accepts the client by value as well as by pointer (its
    // parameter is `anytype`, and only the pointer form had coverage) — the
    // statement it produces must be identical.
    {
        var by_ptr = try zent.scope.forClient(infos, "scope_raw_order", &client.scope_raw_order, .{});
        defer by_ptr.deinit();
        var by_value = try zent.scope.forClient(infos, "scope_raw_order", client.scope_raw_order, .{});
        defer by_value.deinit();
        try testing.expectEqualStrings(by_ptr.sql, by_value.sql);
        try testing.expect(by_ptr.sql.len > 0);
    }

    // Tenant 2 sees its own row, which is what makes this a scope rather than
    // a hardcoded filter.
    tenant = 2;
    {
        var scope = try zent.scope.forClient(infos, "scope_raw_order", &client.scope_raw_order, .{});
        defer scope.deinit();

        const stmt = try zent.scope.withClause(scope, allocator, "SELECT code FROM scope_raw_order WHERE 1 = 1", true);
        defer allocator.free(stmt);

        var rows = try drv.query(stmt, scope.args);
        defer rows.deinit();
        var n: usize = 0;
        while (rows.next()) |row| {
            n += 1;
            try testing.expectEqualStrings("o2", row.getText(0).?);
        }
        if (rows.nextError()) |err| return err;
        try testing.expectEqual(@as(usize, 1), n);
    }

    // `WithTrashed` mirrors the fluent flag: tenant 1 gets its soft-deleted
    // order back (2 rows instead of the 1 asserted above), and still not
    // tenant 2's.
    tenant = 1;
    {
        var scope = try zent.scope.forClient(infos, "scope_raw_order", &client.scope_raw_order, .{ .with_trashed = true });
        defer scope.deinit();

        const stmt = try zent.scope.withClause(scope, allocator, "SELECT code FROM scope_raw_order", false);
        defer allocator.free(stmt);

        var rows = try drv.query(stmt, scope.args);
        defer rows.deinit();
        var n: usize = 0;
        while (rows.next()) |row| {
            // `getText` borrows the driver's row buffer, so assert per row
            // instead of keeping the slice.
            try testing.expectEqualStrings(if (n == 0) "o1" else "o3", row.getText(0).?);
            n += 1;
        }
        if (rows.nextError()) |err| return err;
        try testing.expectEqual(@as(usize, 2), n);
    }
}

test "SQLite: zent.scope composes with crud_helpers.queryRows on raw SQL" {
    // `crud_helpers.queryRows` is the typed-mapper layer consumers actually
    // reach for, and it runs the statement as written — the same bypass class
    // as the raw `driver.query` path, one layer up. It cannot apply a scope
    // itself (a statement may join several tables), so the contract is the
    // composition below; this test is what makes that claim checkable rather
    // than a doc comment.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const ItemBase = schema("ScopeRowsItem", .{
        .fields = &.{
            field.String("code"),
            field.Int("app_id"),
        },
        .mixins = &.{zent.core.mixin.SoftDeleteMixin},
        .soft_delete = true,
    });

    const graph = comptime buildGraph(&.{ItemBase});
    const infos = graph.types;

    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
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

    var ids: [3]i64 = undefined;
    for (&ids, 0..) |*out, i| {
        var b = try client.scope_rows_item.Create();
        defer b.deinit();
        _ = try b.setFieldValue("code", if (i == 0) "i1" else if (i == 1) "i2" else "i3");
        _ = try b.setFieldValue("app_id", @as(i64, if (i == 1) 2 else 1));
        var e = try b.Save();
        defer client.scope_rows_item.deinitRow(&e);
        out.* = e.id;
    }
    {
        var d = client.scope_rows_item.Delete();
        defer d.deinit();
        _ = try d.Where(.{client.scope_rows_item.predicates.idEQ(.{ .int = ids[2] })});
        try testing.expectEqual(@as(usize, 1), try d.Exec());
    }

    const Row = struct { code: []const u8 };

    // Unscoped: the mapper layer happily returns every tenant's rows — and the
    // soft-deleted one. This is the "before" the composition has to fix.
    {
        var r = try zent.crud_helpers.queryRows(Row, drv.asDriver(), "SELECT code FROM scope_rows_item", &.{}, allocator, struct {
            fn f(a: std.mem.Allocator, row: zent.sql_driver.Row) !Row {
                return .{ .code = try a.dupe(u8, row.getText(0) orelse "") };
            }
        }.f);
        defer r.deinit();
        try testing.expectEqual(@as(usize, 3), r.items.len);
    }

    // Scoped: same helper, same statement, with the fragment spliced in.
    {
        var scope = try zent.scope.forClient(infos, "scope_rows_item", &client.scope_rows_item, .{});
        defer scope.deinit();
        const stmt = try zent.scope.withClause(scope, allocator, "SELECT code FROM scope_rows_item", false);
        defer allocator.free(stmt);

        var r = try zent.crud_helpers.queryRows(Row, drv.asDriver(), stmt, scope.args, allocator, struct {
            fn f(a: std.mem.Allocator, row: zent.sql_driver.Row) !Row {
                return .{ .code = try a.dupe(u8, row.getText(0) orelse "") };
            }
        }.f);
        defer r.deinit();
        try testing.expectEqual(@as(usize, 1), r.items.len);
        try testing.expectEqualStrings("i1", r.items[0].code);
    }
}

test "SQLite: a raw statement bound with the wrong number of arguments is refused" {
    // The quiet failure: SQLite reads an unbound parameter as NULL, so
    // `WHERE code = ? AND app_id = ?` with a single binding answered *some*
    // rows (matching nothing, since `app_id = NULL` is never true) — the
    // caller sees an empty page, which reads exactly like "no such row". The
    // surplus direction was dropped on the floor. Both are now refused before
    // the statement runs, on the layer consumers reach for.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE zent_pc_rows (code TEXT, app_id INTEGER)", &.{});
    _ = try drv.exec("INSERT INTO zent_pc_rows (code, app_id) VALUES (?, ?)", &.{ .{ .string = "i1" }, .{ .int = 1 } });

    const Row = struct { code: []const u8 };
    const mapper = struct {
        fn f(a: std.mem.Allocator, row: zent.sql_driver.Row) !Row {
            return .{ .code = try a.dupe(u8, row.getText(0) orelse "") };
        }
    }.f;
    const stmt = "SELECT code FROM zent_pc_rows WHERE code = ? AND app_id = ?";

    // The list that fits is answered as before.
    {
        var r = try zent.crud_helpers.queryRows(Row, drv.asDriver(), stmt, &.{ .{ .string = "i1" }, .{ .int = 1 } }, allocator, mapper);
        defer r.deinit();
        try testing.expectEqual(@as(usize, 1), r.items.len);
        try testing.expectEqualStrings("i1", r.items[0].code);
    }
    try testing.expectError(
        error.ParamCountMismatch,
        zent.crud_helpers.queryRows(Row, drv.asDriver(), stmt, &.{.{ .string = "i1" }}, allocator, mapper),
    );
    try testing.expectError(
        error.ParamCountMismatch,
        zent.crud_helpers.queryRows(Row, drv.asDriver(), stmt, &.{
            .{ .string = "i1" },
            .{ .int = 1 },
            .{ .int = 2 },
        }, allocator, mapper),
    );
}

test "SQLite: Update edge writes maintain M2M and O2M associations" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const CarBase = schema("EwCar", .{
        .fields = &.{ field.String("model"), field.Int("owner_id").Optional() },
    });
    const GroupBase = schema("EwGroup", .{
        .fields = &.{field.String("name")},
    });
    const UserBase = schema("EwUser", .{
        .fields = &.{field.String("name")},
    });
    const UserGroup = schema("EwUserGroup", .{
        .fields = &.{ field.Int("ew_user_id"), field.Int("ew_group_id") },
        // The junction needs a uniqueness guarantee for idempotent inserts;
        // the auto-created junction gets a composite primary key, but an
        // explicit through schema must declare its own unique index.
        .indexes = &.{index.Fields(&.{ "ew_user_id", "ew_group_id" }).Unique()},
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

    _ = try drv.exec("DROP TABLE IF EXISTS ew_user_group", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS ew_car", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS ew_group", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS ew_user", &.{});
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer {
        _ = drv.exec("DROP TABLE IF EXISTS ew_user_group", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS ew_car", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS ew_group", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS ew_user", &.{}) catch {};
    }

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var uids: [2]i64 = undefined;
    for (&uids, 0..) |*out, i| {
        var b = try client.ew_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", if (i == 0) "u1" else "u2");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, user_info, &e, allocator);
        out.* = e.id;
    }
    var gids: [3]i64 = undefined;
    for (&gids, 0..) |*out, i| {
        var b = try client.ew_group.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", if (i == 0) "g1" else if (i == 1) "g2" else "g3");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, group_info, &e, allocator);
        out.* = e.id;
    }
    var cids: [3]i64 = undefined;
    for (&cids, 0..) |*out, i| {
        var b = try client.ew_car.Create();
        defer b.deinit();
        _ = try b.setFieldValue("model", if (i == 0) "c1" else if (i == 1) "c2" else "c3");
        // c1 → u1, c2 → u2, c3 unowned.
        if (i == 0) {
            _ = try b.setFieldValue("owner_id", uids[0]);
        } else if (i == 1) {
            _ = try b.setFieldValue("owner_id", uids[1]);
        }
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, car_info, &e, allocator);
        out.* = e.id;
    }

    const preds = client.ew_user.predicates;

    // M2M Add is idempotent: applying the same ids twice keeps two rows.
    for (0..2) |_| {
        var u = client.ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u1");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[0] })});
        _ = try u.AddEdgeIDs("groups", &.{ gids[0], gids[1] });
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var groups = try client.ew_user.QueryEdge("groups", &.{uids[0]});
        defer {
            for (groups.items) |*e| zent.codegen.deinitEntity(infos, group_info, e, allocator);
            groups.deinit();
        }
        try testing.expectEqual(@as(usize, 2), groups.items.len);
    }

    // Seed u2 with g3 so we can prove scope isolation.
    {
        var u = client.ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u2");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[1] })});
        _ = try u.AddEdgeIDs("groups", &.{gids[2]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }

    // Remove one association from u1 only.
    {
        var u = client.ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u1");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[0] })});
        _ = try u.RemoveEdgeIDs("groups", &.{gids[0]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var groups = try client.ew_user.QueryEdge("groups", &.{uids[0]});
        defer {
            for (groups.items) |*e| zent.codegen.deinitEntity(infos, group_info, e, allocator);
            groups.deinit();
        }
        try testing.expectEqual(@as(usize, 1), groups.items.len);
        try testing.expectEqual(gids[1], groups.items[0].id);
    }

    // Give u2 g1 too, then Clear u1: u2 must keep both associations.
    {
        var u = client.ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u2");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[1] })});
        _ = try u.AddEdgeIDs("groups", &.{gids[0]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var u = client.ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u1");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[0] })});
        _ = try u.ClearEdge("groups");
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var groups = try client.ew_user.QueryEdge("groups", &.{uids[0]});
        defer {
            for (groups.items) |*e| zent.codegen.deinitEntity(infos, group_info, e, allocator);
            groups.deinit();
        }
        try testing.expectEqual(@as(usize, 0), groups.items.len);
    }
    {
        var groups = try client.ew_user.QueryEdge("groups", &.{uids[1]});
        defer {
            for (groups.items) |*e| zent.codegen.deinitEntity(infos, group_info, e, allocator);
            groups.deinit();
        }
        try testing.expectEqual(@as(usize, 2), groups.items.len);
    }

    // O2M Set: detaches c1 from u1 and attaches c3 to u1.
    {
        var u = client.ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u1");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[0] })});
        _ = try u.SetEdgeIDs("cars", &.{cids[2]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectCarOwner(&client, infos, car_info, cids[0], null);
    try expectCarOwner(&client, infos, car_info, cids[2], uids[0]);
    try expectCarOwner(&client, infos, car_info, cids[1], uids[1]);

    // O2M Clear nulls u1's FK; u2's car is untouched.
    {
        var u = client.ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u1");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[0] })});
        _ = try u.ClearEdge("cars");
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectCarOwner(&client, infos, car_info, cids[2], null);
    try expectCarOwner(&client, infos, car_info, cids[1], uids[1]);

    // Set with empty ids is replace-with-empty: detach only.
    {
        var u = client.ew_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "u2");
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[1] })});
        _ = try u.SetEdgeIDs("cars", &.{});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectCarOwner(&client, infos, car_info, cids[1], null);

    // An edge-only update needs no companion field at all. Until Z19 was fixed
    // this produced `UPDATE … WHERE …` (no SET) and failed to prepare, which is
    // why every block above pairs its edge call with a `setFieldValue`. The
    // statement now touches the matched rows with a primary-key self-assignment,
    // so `rows_affected` keeps meaning "rows the predicate matched". c1 is
    // unowned at this point, so this is a real change and `1` is the honest
    // count.
    {
        try expectCarOwner(&client, infos, car_info, cids[0], null);
        var u = client.ew_user.Update();
        defer u.deinit();
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[0] })});
        _ = try u.SetEdgeIDs("cars", &.{cids[0]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectCarOwner(&client, infos, car_info, cids[0], uids[0]);

    // With nothing to set *and* no edge action, an UPDATE has no meaning: it is
    // a named error now instead of a driver syntax error.
    {
        var u = client.ew_user.Update();
        defer u.deinit();
        _ = try u.Where(.{preds.idEQ(.{ .int = uids[0] })});
        try testing.expectError(error.NoFieldsToUpdate, u.Save());
    }

    // A `From` edge — `EwCar.owner`, whose FK is a column of the row being
    // updated — is writable too, and it needs no companion `setFieldValue`:
    // the association *is* a SET field, so the statement is valid on its own.
    // Before this the only spelling was `setFieldValue("owner_id", …)`.
    {
        var u = client.ew_car.Update();
        defer u.deinit();
        _ = try u.Where(.{client.ew_car.predicates.idEQ(.{ .int = cids[0] })});
        _ = try u.SetEdgeIDs("owner", &.{uids[0]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectCarOwner(&client, infos, car_info, cids[0], uids[0]);
    // Re-point it at the other user: a From edge replaces by writing the column,
    // so no detach step is involved.
    {
        var u = client.ew_car.Update();
        defer u.deinit();
        _ = try u.Where(.{client.ew_car.predicates.idEQ(.{ .int = cids[0] })});
        _ = try u.SetEdgeIDs("owner", &.{uids[1]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectCarOwner(&client, infos, car_info, cids[0], uids[1]);
    // The row's own predicate decides which rows are touched: c1 is the only
    // car moved, and c2 was left unowned by the M2M/O2M part above.
    try expectCarOwner(&client, infos, car_info, cids[1], null);

    // `ClearEdge` NULLs the FK (nullable in this schema).
    {
        var u = client.ew_car.Update();
        defer u.deinit();
        _ = try u.Where(.{client.ew_car.predicates.idEQ(.{ .int = cids[0] })});
        _ = try u.ClearEdge("owner");
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectCarOwner(&client, infos, car_info, cids[0], null);

    // An empty id list is the same write as `ClearEdge`; more than one id is
    // rejected, because a From edge points at a single row.
    {
        var u = client.ew_car.Update();
        defer u.deinit();
        _ = try u.Where(.{client.ew_car.predicates.idEQ(.{ .int = cids[0] })});
        _ = try u.SetEdgeIDs("owner", &.{});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    try expectCarOwner(&client, infos, car_info, cids[0], null);
    {
        var u = client.ew_car.Update();
        defer u.deinit();
        _ = try u.Where(.{client.ew_car.predicates.idEQ(.{ .int = cids[0] })});
        // Rejected at the call, not at Save — the mistake is in the argument.
        try testing.expectError(error.TooManyEdgeTargets, u.SetEdgeIDs("owner", &.{ uids[0], uids[1] }));
    }
}

fn expectCarOwner(
    client: anytype,
    comptime infos: []const zent.codegen.graph.TypeInfo,
    comptime car_info: zent.codegen.graph.TypeInfo,
    car_id: i64,
    expected: ?i64,
) !void {
    var q = client.ew_car.Query();
    defer q.deinit();
    _ = try q.Where(.{client.ew_car.predicates.idEQ(.{ .int = car_id })});
    var car = (try q.First()) orelse return error.NoRow;
    defer zent.codegen.deinitEntity(infos, car_info, &car, std.testing.allocator);
    try std.testing.expectEqual(expected, car.owner_id);
}

test "SQLite: Update edge writes honor interceptor tenant scope" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const TenantUserBase = schema("EwTenantUser", .{
        .fields = &.{ field.String("name"), field.Int("tenant_id") },
    });
    const TenantGroupBase = schema("EwTenantGroup", .{
        .fields = &.{field.String("name")},
    });
    const TenantUser = struct {
        pub const schema_name = TenantUserBase.schema_name;
        pub const fields = TenantUserBase.fields;
        pub const edges = &.{edge.To("groups", TenantGroupBase)};
        pub const indexes = TenantUserBase.indexes;
    };
    const TenantGroup = struct {
        pub const schema_name = TenantGroupBase.schema_name;
        pub const fields = TenantGroupBase.fields;
        pub const edges = &.{edge.To("users", TenantUserBase)};
        pub const indexes = TenantGroupBase.indexes;
    };

    const graph = comptime buildGraph(&.{ TenantUser, TenantGroup });
    const infos = graph.types;
    const user_info = infos[0];
    const group_info = infos[1];

    _ = try drv.exec("DROP TABLE IF EXISTS ew_tenant_group_ew_tenant_user", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS ew_tenant_group", &.{});
    _ = try drv.exec("DROP TABLE IF EXISTS ew_tenant_user", &.{});
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    defer {
        _ = drv.exec("DROP TABLE IF EXISTS ew_tenant_group_ew_tenant_user", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS ew_tenant_group", &.{}) catch {};
        _ = drv.exec("DROP TABLE IF EXISTS ew_tenant_user", &.{}) catch {};
    }

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    var tenant: i64 = 1;
    try Client.UseInterceptor(infos, &client, .{
        .ctx = &tenant,
        .intercept = struct {
            fn f(ctx: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
                // Only the tenant-scoped user table carries tenant_id.
                if (!std.mem.eql(u8, view.table_name, "ew_tenant_user")) return;
                const id: *i64 = @ptrCast(@alignCast(ctx.?));
                try view.whereEq("tenant_id", .{ .int = id.* });
            }
        }.f,
    });

    var uids: [2]i64 = undefined;
    for (&uids, 0..) |*out, i| {
        var b = try client.ew_tenant_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", if (i == 0) "t1u" else "t2u");
        _ = try b.setFieldValue("tenant_id", @as(i64, @intCast(i + 1)));
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, user_info, &e, allocator);
        out.* = e.id;
    }
    var gids: [2]i64 = undefined;
    for (&gids, 0..) |*out, i| {
        var b = try client.ew_tenant_group.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", if (i == 0) "g1" else "g2");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, group_info, &e, allocator);
        out.* = e.id;
    }

    // Each tenant links its own group, under its own interceptor scope.
    tenant = 1;
    {
        var u = client.ew_tenant_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "t1u");
        _ = try u.Where(.{client.ew_tenant_user.predicates.idEQ(.{ .int = uids[0] })});
        _ = try u.AddEdgeIDs("groups", &.{gids[0]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    tenant = 2;
    {
        var u = client.ew_tenant_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "t2u");
        _ = try u.Where(.{client.ew_tenant_user.predicates.idEQ(.{ .int = uids[1] })});
        _ = try u.AddEdgeIDs("groups", &.{gids[1]});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }

    // Clear with no Where under tenant 1: tenant 2's junction must survive,
    // proving the edge statement reuses the interceptor-scoped predicates.
    tenant = 1;
    {
        var u = client.ew_tenant_user.Update();
        defer u.deinit();
        _ = try u.setFieldValue("name", "t1u");
        _ = try u.ClearEdge("groups");
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }

    try testing.expectEqual(@as(i64, 0), try junctionCount(drv.asDriver(), "ew_tenant_group_ew_tenant_user", "ew_tenant_user_id", uids[0]));
    try testing.expectEqual(@as(i64, 1), try junctionCount(drv.asDriver(), "ew_tenant_group_ew_tenant_user", "ew_tenant_user_id", uids[1]));
}

fn junctionCount(driver: zent.sql_driver.Driver, table: []const u8, source_col: []const u8, source_id: i64) !i64 {
    var buf: [256]u8 = undefined;
    const sql_text = try std.fmt.bufPrint(&buf, "SELECT COUNT(*) FROM \"{s}\" WHERE \"{s}\" = ?", .{ table, source_col });
    var rows = try driver.query(sql_text, &.{.{ .int = source_id }});
    defer rows.deinit();
    if (rows.next()) |row| return row.getInt(0) orelse 0;
    return 0;
}

test "SQLite: StorageKey maps field names to distinct column names" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // Field names intentionally differ from column names (ent `StorageKey`).
    const Account = schema("StorageAccount", .{
        .table_name = "storage_account",
        .fields = &.{
            field.String("userName").StorageKey("user_name"),
            field.String("emailAddr").StorageKey("email_address"),
            field.Int("loginCount").StorageKey("login_count"),
        },
        .mixins = &.{zent.core.mixin.SoftDeleteMixin},
        .soft_delete = true,
        .indexes = &.{index.Fields(&.{"loginCount"})},
    });
    const graph = comptime buildGraph(&.{Account});
    const infos = graph.types;
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    var client = Client.makeClient(infos, allocator, drv.asDriver());
    const preds = client.storage_account.predicates;

    // DDL and the index must reference physical columns, not field names.
    {
        var rows = try drv.query("SELECT user_name, email_address, login_count FROM storage_account", &.{});
        rows.deinit();
    }
    {
        var rows = try drv.query(
            "SELECT sql FROM sqlite_master WHERE type = 'index' AND tbl_name = 'storage_account'",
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

    // Insert: user-facing APIs take field names; SQL uses mapped columns.
    var b1 = try client.storage_account.Create();
    defer b1.deinit();
    _ = try b1.setFieldValue("userName", "alice");
    _ = try b1.setFieldValue("emailAddr", "alice@example.com");
    _ = try b1.setFieldValue("loginCount", @as(i64, 3));
    var a1 = try b1.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &a1, allocator);

    var b2 = try client.storage_account.Create();
    defer b2.deinit();
    _ = try b2.setFieldValue("userName", "bob");
    _ = try b2.setFieldValue("emailAddr", "bob@example.com");
    _ = try b2.setFieldValue("loginCount", @as(i64, 7));
    var a2 = try b2.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &a2, allocator);

    // Raw read proves the values landed in the mapped columns.
    {
        var rows = try drv.query(
            "SELECT user_name, email_address, login_count FROM storage_account WHERE user_name = ?",
            &.{.{ .string = "alice" }},
        );
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqualStrings("alice", row.getText(0).?);
        try testing.expectEqualStrings("alice@example.com", row.getText(1).?);
        try testing.expectEqual(@as(i64, 3), row.getInt(2).?);
    }

    // Fetch by primary key.
    {
        var q = client.storage_account.Query();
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

    // Typed predicate filtering by field name.
    {
        var q = client.storage_account.Query();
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

    // ORDER BY field name maps to the physical column.
    {
        var q = client.storage_account.Query();
        defer q.deinit();
        _ = try q.OrderBy(&.{zent.sql.OrderAsc("userName")});
        var found = try q.All();
        defer {
            for (found.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            found.deinit();
        }
        try testing.expectEqual(@as(usize, 2), found.items.len);
        try testing.expectEqualStrings("alice", found.items[0].userName);
        try testing.expectEqualStrings("bob", found.items[1].userName);
    }

    // Partial projection (`Select`) with field names.
    {
        var q = client.storage_account.Query();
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

    // Update by field name.
    {
        var u = client.storage_account.Update();
        defer u.deinit();
        _ = try u.setFieldValue("emailAddr", "alice2@example.com");
        _ = try u.Where(.{preds.userNameEQ(.{ .string = "alice" })});
        try testing.expectEqual(@as(usize, 1), try u.Save());
    }
    {
        var q = client.storage_account.Query();
        defer q.deinit();
        _ = try q.Where(.{preds.emailAddrEQ(.{ .string = "alice2@example.com" })});
        var found = try q.All();
        defer {
            for (found.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            found.deinit();
        }
        try testing.expectEqual(@as(usize, 1), found.items.len);
    }

    // Soft delete by field name (soft_delete → UPDATE deleted_at).
    {
        var d = client.storage_account.Delete();
        defer d.deinit();
        _ = try d.Where(.{preds.userNameEQ(.{ .string = "bob" })});
        try testing.expectEqual(@as(usize, 1), try d.Exec());
    }
    {
        var q = client.storage_account.Query();
        defer q.deinit();
        var found = try q.All();
        defer {
            for (found.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            found.deinit();
        }
        // Soft-deleted "bob" is filtered out of the default query scope.
        try testing.expectEqual(@as(usize, 1), found.items.len);
        try testing.expectEqualStrings("alice", found.items[0].userName);
    }

    // Hard delete by field name.
    {
        var d = client.storage_account.Delete();
        defer d.deinit();
        _ = try d.Where(.{preds.userNameEQ(.{ .string = "alice" })});
        try testing.expectEqual(@as(usize, 1), try d.ForceExec());
    }
}

test "SQLite: createAllTables keeps a UUID primary key typed as UUID" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // DDL comes from the library rather than raw SQL: the auto-increment
    // rewrite used to mark every id column as auto-increment, which turned a
    // UUID primary key into SERIAL on PostgreSQL and into an unindexable TEXT
    // key on MySQL. On SQLite the column stays TEXT with a PRIMARY KEY, so the
    // round-trip through the generated client is the assertion.
    const DocBase = schema("UuidDoc", .{
        .fields = &.{ field.UUID("id"), field.String("title") },
    });
    const infos = comptime buildGraph(&.{DocBase}).types;
    const doc_info = infos[0];

    try Client.createAllTables(allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());
    var b = try client.uuid_doc.Create();
    defer b.deinit();
    _ = try b.setFieldValue("id", "01920000-0000-7000-8000-0000000000f3");
    _ = try b.setFieldValue("title", "t");
    var saved = try b.Save();
    defer zent.codegen.deinitEntity(infos, doc_info, &saved, allocator);
    try testing.expectEqualStrings("01920000-0000-7000-8000-0000000000f3", saved.id);
}

test "SQLite: BulkInsert honours an explicit chunk size across boundaries" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const Chunked = schema("ChunkedRow", .{
        .fields = &.{
            field.String("name"),
            field.Int("score"),
        },
    });

    const graph = comptime buildGraph(&.{Chunked});
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Five rows in chunks of two means three statements (2 + 2 + 1): the test
    // pins the boundary behaviour deterministically instead of relying on the
    // server's bound-parameter limit, which varies by SQLite build. Each chunk
    // reports its own ids, so the caller must still see one id per row and the
    // ids must keep accumulating across statements.
    const row_count: usize = 5;
    var b = try client.chunked_row.BulkInsert();
    defer b.deinit();
    _ = b.chunkRows(2);
    for (0..row_count) |i| {
        if (i > 0) _ = try b.Next();
        _ = try b.setFieldValue("name", "row");
        _ = try b.setFieldValue("score", @as(i64, @intCast(i)));
    }

    const ids = try b.Save();
    defer ids.deinit();
    try testing.expectEqual(row_count, ids.items.len);
    for (ids.items, 0..) |id, i| {
        try testing.expectEqual(@as(i64, @intCast(i + 1)), id);
    }

    var rows = try drv.query("SELECT COUNT(*) FROM chunked_row", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, @intCast(row_count)), row.getInt(0).?);
}

/// Counts statements reaching the driver so a test can assert how many queries
/// an eager load issues. Every vtable entry delegates to the wrapped driver.
const CountingDriver = struct {
    inner: zent.sql_driver.Driver,
    queries: usize = 0,
    execs: usize = 0,

    fn borrowed(self: *@This()) zent.sql_driver.Driver {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn execFn(ptr: *anyopaque, ctx: ?*const zent.sql_driver.ExecutionContext, q: []const u8, a: []const zent.sql.Value) zent.sql_driver.Error!zent.sql_driver.Result {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        self.execs += 1;
        return self.inner.execCtx(ctx, q, a);
    }
    fn queryFn(ptr: *anyopaque, ctx: ?*const zent.sql_driver.ExecutionContext, q: []const u8, a: []const zent.sql.Value) zent.sql_driver.Error!zent.sql_driver.Rows {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        self.queries += 1;
        return self.inner.queryCtx(ctx, q, a);
    }
    fn beginTxFn(ptr: *anyopaque) zent.sql_driver.Error!zent.sql_driver.Tx {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        return self.inner.beginTx();
    }
    fn beginSavepointFn(ptr: *anyopaque, name: []const u8) zent.sql_driver.Error!zent.sql_driver.Tx {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        return self.inner.beginSavepoint(name);
    }
    fn closeFn(ptr: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        self.inner.close();
    }
    fn dialectFn(ptr: *anyopaque) zent.sql_dialect.Dialect {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        return self.inner.dialect();
    }
    fn pingFn(ptr: *anyopaque) zent.sql_driver.Error!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        return self.inner.ping();
    }
    fn inTxFn(ptr: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        return self.inner.inTransaction();
    }

    const vtable = zent.sql_driver.Driver.VTable{
        .exec = execFn,
        .query = queryFn,
        .beginTx = beginTxFn,
        .beginSavepoint = beginSavepointFn,
        .close = closeFn,
        .dialect = dialectFn,
        .ping = pingFn,
        .inTransaction = inTxFn,
    };
};

test "SQLite: nested eager loading batches each level into one query" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // The FK columns are declared fields named after the parent table, which is
    // what the edge inference expects (same shape as the query.zig nested test).
    const NoteBase = schema("NitNote", .{
        .fields = &.{ field.Int("nit_item_id"), field.String("body") },
    });
    const ItemBase = schema("NitItem", .{
        .fields = &.{ field.Int("nit_owner_id"), field.String("label") },
        .edges = &.{edge.To("notes", NoteBase)},
    });
    const OwnerBase = schema("NitOwner", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("items", ItemBase)},
    });

    const infos = comptime buildGraph(&.{ OwnerBase, ItemBase, NoteBase }).types;
    const owner_info = infos[0];
    const item_info = infos[1];
    const note_info = infos[2];
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());

    var counting = CountingDriver{ .inner = drv.asDriver() };
    var client = Client.makeClient(infos, allocator, counting.borrowed());

    // Three owners, each with one item carrying one note.
    const names = [_][]const u8{ "o1", "o2", "o3" };
    for (names, 0..) |name, i| {
        var ob = try client.nit_owner.Create();
        defer ob.deinit();
        _ = try ob.setFieldValue("name", name);
        var owner = try ob.Save();
        defer zent.codegen.deinitEntity(infos, owner_info, &owner, allocator);

        var ib = try client.nit_item.Create();
        defer ib.deinit();
        _ = try ib.setFieldValue("nit_owner_id", owner.id);
        _ = try ib.setFieldValue("label", name);
        var item = try ib.Save();
        defer zent.codegen.deinitEntity(infos, item_info, &item, allocator);

        var nb = try client.nit_note.Create();
        defer nb.deinit();
        _ = try nb.setFieldValue("nit_item_id", item.id);
        _ = try nb.setFieldValue("body", name);
        var note = try nb.Save();
        defer zent.codegen.deinitEntity(infos, note_info, &note, allocator);
        _ = i;
    }

    counting.queries = 0;
    counting.execs = 0;

    var q = client.nit_owner.Query();
    defer q.deinit();
    _ = try q.WithEdge("items.notes");
    var result = try q.All();
    defer {
        for (result.items) |*e| zent.codegen.deinitEntity(infos, owner_info, e, allocator);
        result.deinit();
    }

    // One query for the owners, one for the items, one for the notes —
    // independent of how many owners there are. Recursing per parent issued
    // one query per owner for the second level.
    try testing.expectEqual(@as(usize, 3), counting.queries);
    try testing.expectEqual(@as(usize, 3), result.items.len);
    // The nested level really did load (a batching bug that dropped it would
    // still show 3 queries).
    for (result.items) |owner| {
        const items = owner.edges.items.?;
        try testing.expectEqual(@as(usize, 1), items.len);
        const notes = items[0].edges.notes.?;
        try testing.expectEqual(@as(usize, 1), notes.len);
        try testing.expectEqualStrings(owner.name, notes[0].body);
    }
}

test "SQLite: the caller's arena is the only release for AllIn/FirstIn/SaveIn/queryRowsIn" {
    // One arena owns the page: the row slice, every string field, the JSON
    // payload and the eager-loaded edge. `arena.deinit()` is the whole
    // teardown — no `deinitRows`, no per-entity `deinitEntity`. Which is why
    // the assertions below are backed by the leak check rather than written
    // as frees: `std.testing.allocator` is both the client's allocator and
    // the arena's backing allocator, so a byte that landed on the client
    // allocator while the arena claims to own it is reported as a leak when
    // the test ends. Reading `page.items[0].name` only pins that the memory
    // survived; the leak detector pins who owns it.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const Settings = struct { theme: []const u8 };

    const ArenaChildBase = schema("ArenaChildRow", .{
        .fields = &.{ field.Int("parent_id"), field.String("name") },
    });
    const ArenaParentBase = schema("ArenaParentRow", .{
        .fields = &.{ field.String("name"), field.JSON("settings", Settings) },
        .edges = &.{edge.To("children", ArenaChildBase).Field("parent_id")},
    });

    const graph = comptime buildGraph(&.{ ArenaParentBase, ArenaChildBase });
    const infos = graph.types;
    try Client.createAllTables(testing.allocator, infos, drv.asDriver());
    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // SaveIn: the created entity comes back arena-owned, so a handler that
    // owns one arena can write and read through it without a second owner.
    var parent_id: i64 = 0;
    {
        var b = try client.arena_parent_row.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "parent");
        _ = try b.setFieldValue("settings", Settings{ .theme = "dark" });
        const e = try b.SaveIn(&arena);
        try testing.expectEqualStrings("parent", e.name);
        try testing.expectEqualStrings("dark", e.settings.theme);
        parent_id = e.id;
    }
    {
        var b = try client.arena_child_row.Create();
        defer b.deinit();
        _ = try b.setFieldValue("parent_id", parent_id);
        _ = try b.setFieldValue("name", "child");
        const e = try b.SaveIn(&arena);
        try testing.expectEqualStrings("child", e.name);
    }

    // AllIn with an eager-loaded edge: rows, strings, JSON and the edge slice
    // all belong to `arena`. Deliberately no `deinitRows` — the arena is the
    // release, and a second free here would be a double free.
    {
        var q = client.arena_parent_row.Query();
        defer q.deinit();
        _ = try q.WithEdge("children");
        const page = try q.AllIn(&arena);
        try testing.expectEqual(@as(usize, 1), page.len);
        try testing.expectEqualStrings("parent", page[0].name);
        try testing.expectEqualStrings("dark", page[0].settings.theme);
        try testing.expectEqual(1, page[0].id);
        const children = page[0].edges.children.?;
        try testing.expectEqual(@as(usize, 1), children.len);
        try testing.expectEqualStrings("child", children[0].name);
        try testing.expectEqual(parent_id, children[0].parent_id);
    }

    // FirstIn: the same contract for a single row.
    {
        var q = client.arena_child_row.Query();
        defer q.deinit();
        const one = try q.FirstIn(&arena);
        try testing.expect(one != null);
        try testing.expectEqualStrings("child", one.?.name);
    }

    // queryRowsIn: the bare-DTO path. `mapRow` is handed the arena's own
    // allocator, so its dupes are owned by the arena too — the hand-written
    // mapper that motivated this stops needing a `deinitXxx` of its own.
    {
        const Row = struct { id: i64, name: []const u8 };
        const rows = try zent.crud_helpers.queryRowsIn(Row, drv.asDriver(), "SELECT id, name FROM arena_parent_row ORDER BY id", &.{}, &arena, struct {
            fn f(a: std.mem.Allocator, row: zent.sql_driver.Row) !Row {
                return .{ .id = row.getInt(0) orelse 0, .name = try a.dupe(u8, row.getText(1) orelse "") };
            }
        }.f);
        try testing.expectEqual(@as(usize, 1), rows.len);
        try testing.expectEqualStrings("parent", rows[0].name);
    }
}

// ------------------------------------------------------------------
// checkStatement: prepare-and-discard validation of a raw statement
// ------------------------------------------------------------------

test "SQLite: checkStatement accepts a valid statement and its parameter list" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE zent_chk_sq (id INTEGER PRIMARY KEY, name TEXT)", &.{});

    var d = try sql_statement.checkStatement(
        allocator,
        drv.asDriver(),
        "SELECT name FROM zent_chk_sq WHERE id = ?",
        &.{.{ .int = 1 }},
    );
    defer sql_statement.freeStatementDiagnosis(allocator, &d);

    try testing.expectEqual(sql_statement.Status.ok, d.status());
    try testing.expectEqual(sql_statement.Problem.none, d.problem);
    try testing.expectEqual(@as(?usize, 1), d.param_count);
    try testing.expect(d.message == null);
}

test "SQLite: checkStatement rejects a syntax error" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    var d = try sql_statement.checkStatement(allocator, drv.asDriver(), "SELEC 1", &.{});
    defer sql_statement.freeStatementDiagnosis(allocator, &d);

    try testing.expectEqual(sql_statement.Status.failed, d.status());
    try testing.expectEqual(sql_statement.Problem.syntax, d.problem);
    // SQLite reports every prepare failure as SQLITE_ERROR, so the class comes
    // from the message — and the diagnosis says so rather than pretending the
    // label is structured.
    try testing.expectEqual(@as(i32, 1), d.native_code);
    try testing.expect(d.problem_heuristic);
    try testing.expect(std.mem.indexOf(u8, d.message.?, "syntax error") != null);
}

test "SQLite: checkStatement rejects a statement naming a missing table" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    var d = try sql_statement.checkStatement(allocator, drv.asDriver(), "SELECT * FROM zent_chk_absent", &.{});
    defer sql_statement.freeStatementDiagnosis(allocator, &d);

    try testing.expectEqual(sql_statement.Problem.missing_relation, d.problem);
    try testing.expectEqual(sql_statement.Status.failed, d.status());
    try testing.expectEqualStrings("no such table: zent_chk_absent", d.message.?);
    try testing.expect(d.problem_heuristic);
}

test "SQLite: checkStatement rejects a statement naming a missing column" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE zent_chk_sq (id INTEGER PRIMARY KEY, name TEXT)", &.{});

    var d = try sql_statement.checkStatement(allocator, drv.asDriver(), "SELECT zent_chk_bogus FROM zent_chk_sq", &.{});
    defer sql_statement.freeStatementDiagnosis(allocator, &d);

    try testing.expectEqual(sql_statement.Problem.missing_column, d.problem);
    try testing.expectEqualStrings("no such column: zent_chk_bogus", d.message.?);
    try testing.expect(d.problem_heuristic);
}

test "SQLite: checkStatement reports a parameter that does not match the statement" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE zent_chk_sq (id INTEGER PRIMARY KEY, name TEXT)", &.{});

    var d = try sql_statement.checkStatement(allocator, drv.asDriver(), "SELECT name FROM zent_chk_sq WHERE id = ?", &.{});
    defer sql_statement.freeStatementDiagnosis(allocator, &d);

    try testing.expectEqual(sql_statement.Problem.parameter_mismatch, d.problem);
    try testing.expectEqual(@as(?usize, 1), d.param_count);
    try testing.expect(std.mem.indexOf(u8, d.message.?, "takes 1") != null);
}

test "SQLite: a checked INSERT, UPDATE or DELETE changes nothing" {
    // The claim this whole entry point rests on: the statement is prepared and
    // thrown away, never run. Each checked statement is followed by the row
    // count it would have moved — the INSERT adds none, the UPDATE and DELETE
    // (which do match a real row) leave it alone.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE zent_chk_sq (id INTEGER PRIMARY KEY, name TEXT)", &.{});

    var ins = try sql_statement.checkStatement(allocator, drv.asDriver(), "INSERT INTO zent_chk_sq (id, name) VALUES (999, 'x')", &.{});
    defer sql_statement.freeStatementDiagnosis(allocator, &ins);
    try testing.expectEqual(sql_statement.Status.ok, ins.status());

    var rows = try drv.query("SELECT COUNT(*) FROM zent_chk_sq", &.{});
    defer rows.deinit();
    try testing.expectEqual(@as(i64, 0), (rows.next() orelse return error.NoRow).getInt(0).?);

    // A row that the checked UPDATE/DELETE below really would hit.
    _ = try drv.exec("INSERT INTO zent_chk_sq (id, name) VALUES (1, 'real')", &.{});

    var upd = try sql_statement.checkStatement(allocator, drv.asDriver(), "UPDATE zent_chk_sq SET name = 'changed' WHERE id = 1", &.{});
    defer sql_statement.freeStatementDiagnosis(allocator, &upd);
    try testing.expectEqual(sql_statement.Status.ok, upd.status());

    var del = try sql_statement.checkStatement(allocator, drv.asDriver(), "DELETE FROM zent_chk_sq WHERE id = 1", &.{});
    defer sql_statement.freeStatementDiagnosis(allocator, &del);
    try testing.expectEqual(sql_statement.Status.ok, del.status());

    var rows2 = try drv.query("SELECT COUNT(*), name FROM zent_chk_sq WHERE id = 1", &.{});
    defer rows2.deinit();
    const row = rows2.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 1), row.getInt(0).?);
    try testing.expectEqualStrings("real", row.getText(1).?);
}

test "SQLite: exec counts the statement it ran, not the last DML on the connection" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    const d = drv.asDriver();

    _ = try d.exec("CREATE TABLE rowcount_t (id INTEGER PRIMARY KEY, v TEXT)", &.{});
    _ = try d.exec("INSERT INTO rowcount_t VALUES (1,'a'),(2,'b'),(3,'c')", &.{});

    // The statements the optimistic-lock check and the NotFound paths act on:
    // a count the driver obtained, the zero an UPDATE that matched nothing
    // reports included.
    const updated = try d.exec("UPDATE rowcount_t SET v = 'z' WHERE id = 2", &.{});
    try testing.expectEqual(@as(usize, 1), updated.rows_affected);
    try testing.expect(updated.rows_affected_known);

    const matched_none = try d.exec("UPDATE rowcount_t SET v = 'z' WHERE id = 999", &.{});
    try testing.expectEqual(@as(usize, 0), matched_none.rows_affected);
    try testing.expect(matched_none.rows_affected_known);

    const deleted = try d.exec("DELETE FROM rowcount_t WHERE id = 3", &.{});
    try testing.expectEqual(@as(usize, 1), deleted.rows_affected);
    try testing.expect(deleted.rows_affected_known);

    // `sqlite3_changes` still holds the DELETE's 1 here and a SELECT does not
    // reset it, so exec used to hand that number back as the SELECT's own.
    const selected = try d.exec("SELECT * FROM rowcount_t", &.{});
    try testing.expectEqual(@as(usize, 0), selected.rows_affected);
    try testing.expect(!selected.rows_affected_known);

    // DDL is the case a read-only check alone misses: not read-only, and still
    // no count of its own.
    const ddl = try d.exec("CREATE INDEX idx_rowcount_t ON rowcount_t(v)", &.{});
    try testing.expectEqual(@as(usize, 0), ddl.rows_affected);
    try testing.expect(!ddl.rows_affected_known);
}

test "SQLite: Restore answers from the count UPDATE reported" {
    const allocator = testing.allocator;
    const Post = schema("RestoreCountPost", .{
        .fields = &.{
            field.Int("id"),
            field.String("title"),
        },
        .mixins = &.{zent.core.mixin.SoftDeleteMixin},
        .soft_delete = true,
    });

    const graph = comptime buildGraph(&.{Post});
    const infos = graph.types;

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var b = try client.restore_count_post.Create();
    defer b.deinit();
    _ = try b.setFieldValue("title", "hello");
    var created = try b.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &created, allocator);

    // Restore's own UPDATE is `SET deleted_at = NULL WHERE id = ?`, so a live
    // row — and an already-restored one — match it: SQLite counts the rows an
    // UPDATE *matched*, not the ones whose value changed. What this test is
    // about is the other half of the answer: the false that comes from a count
    // of zero must keep coming from a count.
    {
        var db = client.restore_count_post.Delete();
        defer db.deinit();
        try testing.expect(!try db.Restore(created.id + 1000));
    }

    {
        var db = client.restore_count_post.Delete();
        defer db.deinit();
        _ = try db.Where(.{client.restore_count_post.predicates.idEQ(.{ .int = created.id })});
        try testing.expectEqual(@as(usize, 1), try db.Exec());
    }

    {
        var db = client.restore_count_post.Delete();
        defer db.deinit();
        try testing.expect(try db.Restore(created.id));
    }
    {
        var db = client.restore_count_post.Delete();
        defer db.deinit();
        try testing.expect(!try db.Restore(created.id + 1000));
    }
}

test "SQLite: an eager-loaded target is scanned by field order, not the table's column order" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const OwningBase = schema("ReproOwning", .{
        .fields = &.{ field.String("code"), field.Int("stock") },
    });
    const TargetBase = schema("ReproTarget", .{
        .fields = &.{ field.Int("app_id"), field.String("label"), field.Int("qty") },
    });
    const Owning = struct {
        pub const schema_name = OwningBase.schema_name;
        pub const fields = OwningBase.fields;
        pub const edges = &.{edge.From("thing", TargetBase).Field("thing_id")};
        pub const indexes = OwningBase.indexes;
    };
    const graph = comptime buildGraph(&.{ TargetBase, Owning });
    const infos = graph.types;
    const owning_info = infos[1];

    // Both tables are hand-built so the PHYSICAL column order differs from the
    // schema's field order — exactly what `ALTER TABLE ... ADD COLUMN` leaves
    // behind on a long-migrated database (the new column lands last, while the
    // schema keeps it where the author declared it).
    _ = try drv.exec(
        "CREATE TABLE repro_target (id INTEGER PRIMARY KEY AUTOINCREMENT, label TEXT NOT NULL, app_id INTEGER NOT NULL, qty INTEGER NOT NULL)",
        &.{},
    );
    _ = try drv.exec(
        "CREATE TABLE repro_owning (id INTEGER PRIMARY KEY AUTOINCREMENT, thing_id INTEGER NOT NULL, stock INTEGER NOT NULL, code TEXT NOT NULL)",
        &.{},
    );

    _ = try drv.exec("INSERT INTO repro_target (label, app_id, qty) VALUES ('widget', 1, 5)", &.{});
    _ = try drv.exec("INSERT INTO repro_owning (thing_id, stock, code) VALUES (1, 9, 'own-1')", &.{});

    const client = Client.makeClient(infos, allocator, drv.asDriver());

    // Control: the SOURCE read is fine — it lists columns explicitly.
    {
        var q = client.repro_owning.Query();
        defer q.deinit();
        var rows = try q.All();
        defer {
            for (rows.items) |*e| zent.codegen.deinitEntity(infos, owning_info, e, allocator);
            rows.deinit();
        }
        try testing.expectEqual(@as(usize, 1), rows.items.len);
        try testing.expectEqualStrings("own-1", rows.items[0].code);
        try testing.expectEqual(@as(i64, 9), rows.items[0].stock);
    }

    // The eager-loaded TARGET is scanned positionally. With `target.*` the
    // projection follows the table order above, so each field takes the wrong
    // column. The SYMPTOM differs by dialect: SQLite coerces (an integer field
    // reading '"widget"' gets 0), so this test sees wrong values, while MySQL's
    // binary protocol makes the getter answer null and the scan fails with
    // error.TypeMismatch — the shape reported against a live cart. Same defect,
    // and the SELECT list is now the target's columns in field order.
    {
        var q = client.repro_owning.Query();
        defer q.deinit();
        _ = try q.WithEdge("thing");
        var rows = try q.All();
        defer {
            for (rows.items) |*e| zent.codegen.deinitEntity(infos, owning_info, e, allocator);
            rows.deinit();
        }
        const t = rows.items[0].edges.thing.?[0];
        try testing.expectEqualStrings("widget", t.label);
        try testing.expectEqual(@as(i64, 5), t.qty);
        try testing.expectEqual(@as(i64, 1), t.app_id);
    }
}

// ------------------------------------------------------------------
// Foreign keys: declared is not the same as enforced
// ------------------------------------------------------------------

test "SQLite: migrateSchema's foreign keys are enforced, not just declared" {
    // `checkSchema` compares the DDL shape and cannot see `PRAGMA foreign_keys`,
    // so a clean `assertSchema` has always meant "the constraint is declared" —
    // never "it is enforced". SQLite ships the pragma OFF and the driver's
    // `open` turns it on; this is the end-to-end half: the DDL `migrateSchema`
    // emits now refuses a reference to a row that is not there.
    const allocator = testing.allocator;

    const FkOwner = schema("FkOwner", .{
        .fields = &.{ field.Int("id"), field.String("name") },
    });
    const FkPet = schema("FkPet", .{
        .fields = &.{ field.Int("id"), field.String("name") },
        .edges = &.{edge.From("owner", FkOwner).Required()},
    });

    const graph = comptime buildGraph(&.{ FkOwner, FkPet });
    const infos = graph.types;

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    // A pet whose owner does not exist. Before the pragma was issued this
    // insert landed, and the row stayed invisible to every join the edge
    // produces while `checkSchema` reported the schema as clean.
    try testing.expectError(
        error.ForeignKeyViolation,
        drv.exec("INSERT INTO fk_pet (id, name, owner_id) VALUES (1, 'rex', 4242)", &.{}),
    );

    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var ob = try client.fk_owner.Create();
    defer ob.deinit();
    _ = try ob.setFieldValue("name", "alice");
    var owner = try ob.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &owner, allocator);

    var pb = try client.fk_pet.Create();
    defer pb.deinit();
    _ = try pb.setFieldValue("name", "rex");
    _ = try pb.setFieldValue("owner_id", owner.id);
    var pet = try pb.Save();
    defer zent.codegen.deinitEntity(infos, infos[1], &pet, allocator);

    // The DDL is `ON DELETE CASCADE ON UPDATE CASCADE` — `ForeignKeyDef`'s
    // defaults, which `createTableSQLAlloc` emits for every dialect — so
    // deleting the owner takes the pet with it, the same answer PostgreSQL and
    // MySQL give for the same DDL (pinned across all three in
    // `dialect_matrix.zig`).
    _ = try drv.exec("DELETE FROM fk_owner WHERE id = 1", &.{});
    var rows = try drv.query("SELECT COUNT(*) FROM fk_pet", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(@as(i64, 0), row.getInt(0).?);
}

test "SQLite: migrateSchema creates a child table before its parent and the FK still bites" {
    // A `REFERENCES` clause whose parent table does not exist yet is *recorded*,
    // not checked: SQLite resolves the parent when a statement runs, and
    // `CREATE TABLE` is not such a statement. That is what makes
    // `createTables`' order — declaration order, junction tables afterwards —
    // work with the pragma on, and it is measured here rather than assumed: the
    // graph below lists the dependent entity first, so its table is created
    // before the one it points at.
    const allocator = testing.allocator;

    const User = schema("FkUserSecond", .{
        .fields = &.{ field.Int("id"), field.String("name") },
    });
    const Order = schema("FkOrderFirst", .{
        .fields = &.{field.Int("id")},
        .edges = &.{edge.From("user", User).Required()},
    });

    const graph = comptime buildGraph(&.{ Order, User });
    const infos = graph.types;
    try testing.expectEqualStrings("fk_order_first", infos[0].table_name);

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    // Both tables exist (the child's `REFERENCES` to a non-existent parent did
    // not stop `CREATE TABLE`), and the constraint is live now that the parent
    // is there: a row naming a missing user is refused, a row naming a real one
    // is accepted.
    try testing.expectError(
        error.ForeignKeyViolation,
        drv.exec("INSERT INTO fk_order_first (id, user_id) VALUES (1, 99)", &.{}),
    );
    _ = try drv.exec("INSERT INTO fk_user_second (id, name) VALUES (99, 'alice')", &.{});
    _ = try drv.exec("INSERT INTO fk_order_first (id, user_id) VALUES (1, 99)", &.{});

    // Nothing was left half-created: the schema check agrees.
    const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
    defer migrate.freeSchemaDrift(allocator, drifts);
    try testing.expectEqual(@as(usize, 0), drifts.len);
}

test "SQLite: a pooled connection enforces foreign keys too" {
    // `PRAGMA foreign_keys` is per connection, so a pool whose factory opened a
    // handle by any route other than `SQLiteDriver.open` would hand out
    // unenforced connections — and the pool is where "some connections accept
    // dangling references and others do not" would be hardest to notice. The
    // pool's factory here is the ordinary `open`, which is the point.
    const allocator = testing.allocator;

    const pool_path = "tests/integration/.fk_pragma_pool.db";
    std.Io.Dir.cwd().deleteFile(testing.io, pool_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(testing.io, pool_path) catch {};

    var pool = try ConnPool(SQLiteDriver).init(allocator, .{
        .connect = struct {
            fn f(a: std.mem.Allocator) !SQLiteDriver {
                return SQLiteDriver.open(a, pool_path);
            }
        }.f,
        .min_connections = 2,
        .max_connections = 2,
        .io = testing.io,
    });
    defer pool.deinit();

    // Both warm connections, held at once: with one still borrowed, the second
    // borrow cannot hand the first one back.
    const first = try pool.borrow();
    defer pool.release(first);
    try testing.expect(try first.foreignKeysEnforced());

    const second = try pool.borrow();
    defer pool.release(second);
    try testing.expect(second != first);
    try testing.expect(try second.foreignKeysEnforced());

    // And it is live on a borrowed handle, not merely reported: the same
    // dangling insert the driver-level test refuses.
    _ = try first.exec("CREATE TABLE fk_pool_parent (id INTEGER PRIMARY KEY)", &.{});
    _ = try first.exec("CREATE TABLE fk_pool_child (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES fk_pool_parent (id))", &.{});
    try testing.expectError(
        error.ForeignKeyViolation,
        first.exec("INSERT INTO fk_pool_child (id, parent_id) VALUES (1, 7)", &.{}),
    );
}

// ------------------------------------------------------------------
// Index creation on SQLite: measured, not assumed
// ------------------------------------------------------------------
//
// A consumer reported "L0 (SQLite) creates no UNIQUE/secondary indexes, so a
// duplicate `uk_biz_no` cannot be tested here". That is a claim about the DDL
// layer, and the DDL layer has two entry points that both walk `info.indexes`
// (`createAllTables` after `createTables`, and `planMigrateStatements`'s
// per-entity index step), plus the inlined column-level `UNIQUE`. The probes
// below read `PRAGMA index_list` — the same introspection `checkSchema` uses —
// and then try the duplicate insert, so the assertion is about the constraint
// the server enforces, not about the statement that was sent.

/// One row of `PRAGMA index_list(<table>)`: `name`, whether the index is
/// UNIQUE, its origin — `c` for a `CREATE INDEX`, `u` for a UNIQUE constraint
/// declared in the table definition, `pk` for the primary key — and whether it
/// is a partial index (`WHERE …`).
const SqliteListedIndex = struct {
    name: []const u8,
    unique: bool,
    origin: []const u8,
    partial: bool,
};

/// `PRAGMA index_list(<table>)` as owned rows. The names live in the returned
/// arena, so a failure part-way through cannot leak one.
const SqliteIndexList = struct {
    arena: std.heap.ArenaAllocator,
    items: []const SqliteListedIndex,

    fn deinit(self: *SqliteIndexList) void {
        self.arena.deinit();
    }

    fn find(self: *const SqliteIndexList, name: []const u8) ?SqliteListedIndex {
        for (self.items) |item| {
            if (std.mem.eql(u8, item.name, name)) return item;
        }
        return null;
    }
};

fn readIndexList(allocator: std.mem.Allocator, drv: *SQLiteDriver, table: []const u8) !SqliteIndexList {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const sql = try a.print("PRAGMA index_list('{s}')", .{table});
    var rows = try drv.query(sql, &.{});
    defer rows.deinit();

    var items = std.array_list.Managed(SqliteListedIndex).init(a);
    while (rows.next()) |row| {
        const name = row.getText(1) orelse continue;
        try items.append(.{
            .name = try a.dupe(u8, name),
            .unique = (row.getInt(2) orelse 0) != 0,
            .origin = try a.dupe(u8, row.getText(3) orelse "c"),
            .partial = (row.getInt(4) orelse 0) != 0,
        });
    }
    if (rows.nextError()) |err| return err;

    return .{ .arena = arena, .items = items.items };
}

/// True when some UNIQUE index in `list` has `column` as its **only** key —
/// the question `PRAGMA index_info` answers, and the one that decides whether
/// the column-level `UNIQUE` is really enforced. The index cannot be looked up
/// by name: on a fresh table SQLite inlines the constraint and generates an
/// automatic index name (`sqlite_autoindex_…`, origin `u`), while on a table
/// the migration had to repair it is the named `uq_<table>_<column>` index
/// `planUniqueColumnIndex` builds.
///
/// A partial index is skipped: it constrains only the rows its `WHERE` admits,
/// so it is not the same question (the schema cannot declare one through
/// `info.indexes` yet, but the helper must not answer a wider question than it
/// was asked just because nothing in this test produces one).
fn uniqueIndexOverColumn(
    allocator: std.mem.Allocator,
    drv: *SQLiteDriver,
    list: *const SqliteIndexList,
    column: []const u8,
) !bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for (list.items) |item| {
        if (!item.unique or item.partial) continue;
        const sql = try a.print("PRAGMA index_info('{s}')", .{item.name});
        var rows = try drv.query(sql, &.{});
        defer rows.deinit();

        // Columns: seqno, cid, name.
        var key_count: usize = 0;
        var first_is_column = false;
        while (rows.next()) |row| {
            if (key_count == 0) {
                first_is_column = if (row.getText(2)) |name| std.mem.eql(u8, name, column) else false;
            }
            key_count += 1;
        }
        if (rows.nextError()) |err| return err;
        if (key_count == 1 and first_is_column) return true;
    }
    return false;
}

/// The probe schema: (a) a named UNIQUE index, (b) a column-level `UNIQUE`
/// (inlined into `CREATE TABLE`, no `info.indexes` entry), (c) a plain
/// secondary index. One schema, three answers.
const LedgerIndexProbe = schema("LedgerIndexProbe", .{
    .fields = &.{
        field.Int("id"),
        field.String("biz_no"),
        field.String("code").Unique(),
        field.String("note"),
    },
    .indexes = &.{
        index.Named("uk_biz_no", &.{"biz_no"}).Unique(),
        index.Named("idx_note", &.{"note"}),
    },
});

/// Assert (a), (b) and (c) exist with the right uniqueness, whatever entry
/// point built the table.
fn expectLedgerIndexShape(allocator: std.mem.Allocator, drv: *SQLiteDriver, table: []const u8) !void {
    var list = try readIndexList(allocator, drv, table);
    defer list.deinit();

    // (a) the named UNIQUE index.
    const uk = list.find("uk_biz_no");
    try testing.expect(uk != null);
    try testing.expect(uk.?.unique);
    try testing.expectEqualStrings("c", uk.?.origin);

    // (b) the column-level UNIQUE, which has no name in the schema: the
    // assertion is on the shape — some UNIQUE index whose only key is `code` —
    // because SQLite inlines the constraint and generates an automatic index
    // name on a fresh table, while the repair path builds a named one. The
    // insert probe below is what proves the index is enforced.
    try testing.expect(try uniqueIndexOverColumn(allocator, drv, &list, "code"));

    // (c) the plain secondary index.
    const note = list.find("idx_note");
    try testing.expect(note != null);
    try testing.expect(!note.?.unique);
}

/// The behavioural half: a duplicate under (a) and under (b) is refused, a
/// duplicate under (c) is not.
fn expectLedgerUniquenessEnforced(drv: *SQLiteDriver, table: []const u8) !void {
    const first = try std.testing.allocator.print(
        "INSERT INTO {s} (id, biz_no, code, note) VALUES (1, 'B-1', 'C-1', 'shared')",
        .{table},
    );
    defer std.testing.allocator.free(first);
    _ = try drv.exec(first, &.{});

    // (c) a non-unique index does not constrain anything: the same note twice.
    const second = try std.testing.allocator.print(
        "INSERT INTO {s} (id, biz_no, code, note) VALUES (2, 'B-2', 'C-2', 'shared')",
        .{table},
    );
    defer std.testing.allocator.free(second);
    _ = try drv.exec(second, &.{});

    // (a) a repeated biz_no.
    const dup_biz = try std.testing.allocator.print(
        "INSERT INTO {s} (id, biz_no, code, note) VALUES (3, 'B-1', 'C-3', 'other')",
        .{table},
    );
    defer std.testing.allocator.free(dup_biz);
    try testing.expectError(error.UniqueViolation, drv.exec(dup_biz, &.{}));

    // (b) a repeated code.
    const dup_code = try std.testing.allocator.print(
        "INSERT INTO {s} (id, biz_no, code, note) VALUES (4, 'B-3', 'C-1', 'other')",
        .{table},
    );
    defer std.testing.allocator.free(dup_code);
    try testing.expectError(error.UniqueViolation, drv.exec(dup_code, &.{}));
}

test "SQLite: both entry points create a named UNIQUE index, a column UNIQUE and a secondary index" {
    const allocator = testing.allocator;
    const infos = comptime buildGraph(&.{LedgerIndexProbe}).types;
    const table = infos[0].table_name;

    // Path 1: `createAllTables` — `createTables` builds the table (with the
    // column UNIQUE inlined) and the index loop after it builds `info.indexes`.
    {
        var drv = try SQLiteDriver.open(allocator, ":memory:");
        defer drv.close();
        try Client.createAllTables(allocator, infos, drv.asDriver());

        try expectLedgerIndexShape(allocator, &drv, table);
        try expectLedgerUniquenessEnforced(&drv, table);
    }

    // Path 2: `migrateSchema` — indexes are planned by `planMigrateStatements`
    // after the CREATE TABLE for the same entity.
    {
        var drv = try SQLiteDriver.open(allocator, ":memory:");
        defer drv.close();
        try migrate.migrateSchema(allocator, drv.asDriver(), infos);

        try expectLedgerIndexShape(allocator, &drv, table);
        try expectLedgerUniquenessEnforced(&drv, table);

        // And the drift report agrees with what was built: nothing is missing.
        const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
        defer migrate.freeSchemaDrift(allocator, drifts);
        try testing.expectEqual(@as(usize, 0), drifts.len);
    }
}

test "SQLite: migrateSchema adds the indexes a pre-existing table is missing" {
    // The other half of the same question, and the reason the two paths must
    // stay in step: a table created before the declaration existed (here: by
    // hand, which is what a table from an older deployment looks like) gets
    // its indexes from the *existing table* branch — the named ones from the
    // `info.indexes` step and the column-level UNIQUE from
    // `planUniqueColumnIndex`, which exists precisely because
    // `ALTER TABLE ADD COLUMN` cannot carry a column `UNIQUE`.
    const allocator = testing.allocator;
    const infos = comptime buildGraph(&.{LedgerIndexProbe}).types;
    const table = infos[0].table_name;

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // The table without any of the three indexes — and, on purpose, without
    // the NOT NULLs either, so the only thing this migration has to repair is
    // the indexes. (The DDL is otherwise the shape `createTableSQLAlloc`
    // emits for this entity, so no other drift kind fires.)
    const create = try allocator.print(
        "CREATE TABLE {s} (id INTEGER PRIMARY KEY AUTOINCREMENT, biz_no TEXT NOT NULL, code TEXT NOT NULL, note TEXT NOT NULL)",
        .{table},
    );
    defer allocator.free(create);
    _ = try drv.exec(create, &.{});

    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    try expectLedgerIndexShape(allocator, &drv, table);

    // The column-level UNIQUE is now a real named index (not an automatic
    // one): the migration cannot rebuild the table, so it adds the
    // dialect-neutral unique index over the one column.
    var list = try readIndexList(allocator, &drv, table);
    defer list.deinit();
    const uq = list.find("uq_ledger_index_probe_code");
    try testing.expect(uq != null);
    try testing.expect(uq.?.unique);

    try expectLedgerUniquenessEnforced(&drv, table);

    const drifts = try migrate.checkSchema(allocator, drv.asDriver(), infos);
    defer migrate.freeSchemaDrift(allocator, drifts);
    try testing.expectEqual(@as(usize, 0), drifts.len);
}

test "SQLite: the column type does not enforce VarChar(n), the write path does" {
    // SQLite's `VARCHAR(n)` is TEXT affinity: the width is not enforced by the
    // DDL at all (and this driver maps `field.String` to `TEXT` in the first
    // place). So an over-long value that arrives through raw SQL lands — which
    // is the shape a consumer described as "the over-long number cannot be
    // caught at L0". It *is* caught, but one layer up: `validateSqlValue`
    // refuses a value longer than the declared `VarChar(n)` on the builder
    // write path (v0.86), on every dialect including this one — so a caller
    // that goes through `Create()`/`Save()` gets a named error here instead of
    // the server-side 1406 it would get on MySQL.
    const allocator = testing.allocator;
    const VarCharProbe = schema("VarCharProbe", .{
        .fields = &.{ field.Int("id"), field.String("code").VarChar(8) },
    });
    const infos = comptime buildGraph(&.{VarCharProbe}).types;

    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);

    // Raw SQL: no ceiling. The DDL is `code TEXT`/`VARCHAR(8)` and SQLite
    // takes the value.
    _ = try drv.exec("INSERT INTO var_char_probe (id, code) VALUES (1, 'far-longer-than-eight')", &.{});

    // The builder path: refused before a statement is built, on this dialect
    // too — the L0 answer to the same question.
    var client = Client.makeClient(infos, allocator, drv.asDriver());
    var b = try client.var_char_probe.Create();
    defer b.deinit();
    _ = try b.setFieldValue("code", "far-longer-than-eight");
    try testing.expectError(error.ValidationFailed, b.Save());

    // A value inside the ceiling still saves, so the check is the length and
    // not the call.
    var ok = try client.var_char_probe.Create();
    defer ok.deinit();
    _ = try ok.setFieldValue("code", "short");
    var saved = try ok.Save();
    defer zent.codegen.deinitEntity(infos, infos[0], &saved, allocator);
    try testing.expectEqualStrings("short", saved.code);
}

/// Whether `name` is a table on this connection. `sqlite_master` is the only
/// catalog that answers before any user table exists, which is exactly the
/// question a rollback test asks.
fn tableExists(drv: *SQLiteDriver, name: []const u8) !bool {
    var rows = try drv.query(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
        &.{.{ .string = name }},
    );
    defer rows.deinit();
    const found = rows.next() != null;
    if (rows.nextError()) |err| return err;
    return found;
}

test "SQLite: migrateSchemaInTx leaves the transaction boundary with the caller" {
    // The reported shape: a caller that migrates several schema groups in a
    // loop gets one transaction *per group* from `migrateSchema`, so group 1 is
    // already durable when group 3 fails and the database holds a schema that
    // matches none of the groups — with nothing afterwards to say which groups
    // landed. `migrateSchemaInTx` reuses the caller's transaction instead, so
    // several calls become one unit. This test is that unit: two calls, one
    // rollback, nothing left; then two calls, one commit, both there.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const GroupOne = schema("TxGroupOne", .{
        .fields = &.{ field.Int("id"), field.String("name") },
    });
    const GroupTwo = schema("TxGroupTwo", .{
        .fields = &.{ field.Int("id"), field.String("label") },
    });
    const one = comptime buildGraph(&.{GroupOne});
    const two = comptime buildGraph(&.{GroupTwo});

    // Rollback path: the DDL is visible on this connection's transaction while
    // it is open (same connection, so the same transaction sees it) ...
    {
        var tx = try drv.beginTx();
        defer tx.deinit();
        try migrate.migrateSchemaInTx(allocator, tx, one.types, .{});
        try migrate.migrateSchemaInTx(allocator, tx, two.types, .{});
        try testing.expect(try tableExists(&drv, "tx_group_one"));
        try testing.expect(try tableExists(&drv, "tx_group_two"));
        try tx.rollback();
    }
    // ... and gone when the caller rolls the whole unit back. The history table
    // goes with it, because `migrateSchemaInTx` bootstraps it inside the
    // transaction: a run that was undone leaves no trace that says otherwise.
    try testing.expect(!try tableExists(&drv, "tx_group_one"));
    try testing.expect(!try tableExists(&drv, "tx_group_two"));
    try testing.expect(!try tableExists(&drv, "zent_schema_migrations"));

    // Commit path: the same two calls, committed by the caller, both survive.
    {
        var tx = try drv.beginTx();
        defer tx.deinit();
        try migrate.migrateSchemaInTx(allocator, tx, one.types, .{});
        try migrate.migrateSchemaInTx(allocator, tx, two.types, .{});
        try tx.commit();
    }
    try testing.expect(try tableExists(&drv, "tx_group_one"));
    try testing.expect(try tableExists(&drv, "tx_group_two"));

    // The second call read the first call's history table — the same
    // transaction — so both groups are recorded, which is what makes a re-run
    // of either one a no-op.
    const recorded = try migrationRowCount(&drv);
    try testing.expect(recorded >= 2);

    // And a third call in a *new* transaction sees both, so its plan is empty
    // rather than re-issued: the count does not move.
    {
        var tx = try drv.beginTx();
        defer tx.deinit();
        try migrate.migrateSchemaInTx(allocator, tx, one.types, .{});
        try migrate.migrateSchemaInTx(allocator, tx, two.types, .{});
        try tx.commit();
    }
    try testing.expectEqual(recorded, try migrationRowCount(&drv));
}

// The `interceptor × eager-load` matrix, in one place, because the cells are
// what escape: a fix to one (the eager target's scope) has broken another (an
// unconditional `whereEq` on a table that has no such column) before.
//
// | edge | shared column | covered by |
// |------|---------------|------------|
// | o2m  | `tenant_id` on both sides | "eager-loaded children respect interceptor tenant scope" |
// | m2o  | `app_id` on both sides, junction-free | "…the neighbour query joins the junction…" (xj_* m2o half) |
// | m2m  | `app_id` on both sides **and** on the junction | the xj_* m2m half |
// | o2m  | privacy filter instead of an interceptor | "eager-loaded children respect privacy filters" |
// | m2o  | **the target has no scoped column at all** | this test |
//
// The last cell is the interesting one: `whereEq` adds a predicate the target's
// builder renders, so injecting a column the target does not have fails
// (`UnknownField`) rather than silently widening. An interceptor that scopes
// several tables therefore has to look at `view.table_name` — which is what the
// working half below does.
test "SQLite: an interceptor scopes the eager load by table, not by wishful column" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    // The owner carries no tenant column: a shared-tenant deployment styles the
    // reference data that way.
    const OwnerBase = schema("MatrixOwner", .{
        .fields = &.{field.String("name")},
    });
    const DocBase = schema("MatrixDoc", .{
        .fields = &.{
            field.String("title"),
            field.Int("owner_id"),
            field.Int("tenant_id"),
        },
        .edges = &.{edge.From("owner", OwnerBase).Field("owner_id")},
    });

    const graph = comptime buildGraph(&.{ DocBase, OwnerBase });
    const infos = graph.types;
    try Client.createAllTables(std.testing.allocator, infos, drv.asDriver());
    var client = Client.makeClient(infos, allocator, drv.asDriver());
    defer Client.DeinitClient(infos, &client);

    var tenant: i64 = 1;
    try Client.UseInterceptor(infos, &client, .{
        .ctx = &tenant,
        .intercept = struct {
            fn f(ctx: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
                const id: *i64 = @ptrCast(@alignCast(ctx.?));
                // Only the table that carries the column is scoped. `whereEq`
                // on any other table would add a predicate the target cannot
                // render — the documented failure this test's second half pins.
                if (std.mem.indexOf(u8, view.table_name, "matrix_doc") != null) {
                    try view.whereEq("tenant_id", .{ .int = id.* });
                }
            }
        }.f,
    });

    var owner_id: i64 = 0;
    {
        var b = try client.matrix_owner.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "shared owner");
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[1], &e, allocator);
        owner_id = e.id;
    }
    for ([_]i64{ 1, 2 }) |t| {
        var b = try client.matrix_doc.Create();
        defer b.deinit();
        _ = try b.setFieldValue("title", if (t == 1) "t1 doc" else "t2 doc");
        _ = try b.setFieldValue("owner_id", owner_id);
        _ = try b.setFieldValue("tenant_id", t);
        var e = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &e, allocator);
    }

    // The scoped table filters, and the unscoped target still loads: the eager
    // load crosses from a tenant-scoped table into a shared one.
    {
        var q = client.matrix_doc.Query();
        defer q.deinit();
        _ = try q.WithEdge("owner");
        const docs = try q.All();
        defer {
            for (docs.items) |*e| zent.codegen.deinitEntity(infos, infos[0], e, allocator);
            docs.deinit();
        }
        try testing.expectEqual(@as(usize, 1), docs.items.len);
        try testing.expectEqualStrings("t1 doc", docs.items[0].title);
        // An m2o edge eager-loads as a list too (the same shape every edge
        // projection uses), so the reference is its single element.
        const owners = docs.items[0].edges.owner orelse return error.OwnerNotLoaded;
        try testing.expectEqual(@as(usize, 1), owners.len);
        try testing.expectEqualStrings("shared owner", owners[0].name);
    }

    // The boundary, pinned: injecting the column unconditionally reaches the
    // owner's builder, which cannot render `tenant_id`, and the query fails
    // loudly instead of returning every owner.
    tenant = 1;
    {
        var q2 = client.matrix_doc.Query();
        defer q2.deinit();
        _ = try q2.WithEdge("owner");
        // A second interceptor on the same client would stack; use a scoped
        // client instead so this assertion is about the column, not ordering.
        var drv2 = try SQLiteDriver.open(allocator, ":memory:");
        defer drv2.close();
        try Client.createAllTables(std.testing.allocator, infos, drv2.asDriver());
        var client2 = Client.makeClient(infos, allocator, drv2.asDriver());
        defer Client.DeinitClient(infos, &client2);
        // Seeded before the interceptor is registered: an unconditional
        // `whereEq` also runs on the create path (where it means "set this
        // column"), and the owner has no such column either.
        var b = try client2.matrix_owner.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "shared owner");
        var oe = try b.Save();
        defer zent.codegen.deinitEntity(infos, infos[1], &oe, allocator);
        var d = try client2.matrix_doc.Create();
        defer d.deinit();
        _ = try d.setFieldValue("title", "t1 doc");
        _ = try d.setFieldValue("owner_id", oe.id);
        _ = try d.setFieldValue("tenant_id", @as(i64, 1));
        var de = try d.Save();
        defer zent.codegen.deinitEntity(infos, infos[0], &de, allocator);

        var wound_up: i64 = 1;
        try Client.UseInterceptor(infos, &client2, .{
            .ctx = &wound_up,
            .intercept = struct {
                fn f(_: ?*anyopaque, view: *zent.runtime.intercept.QueryView) anyerror!void {
                    try view.whereEq("tenant_id", .{ .int = 1 });
                }
            }.f,
        });

        var wq = client2.matrix_doc.Query();
        defer wq.deinit();
        _ = try wq.WithEdge("owner");
        // `InterceptFailed` is the chain's wrapper; the cause is the target's
        // `UnknownField` (the warning `whereEq` emits names the column and the
        // table). What matters here is the direction: it fails rather than
        // dropping the predicate and returning every owner.
        try testing.expectError(error.InterceptFailed, wq.All());
    }
}

test "SQLite: a changed view definition is rebuilt, and an unchanged one is left alone" {
    // Z31's remaining half: PostgreSQL and MySQL converge with
    // `CREATE OR REPLACE VIEW`, while SQLite's `CREATE VIEW IF NOT EXISTS`
    // meant a changed `view_sql` never landed. Only a *changed* definition is
    // rebuilt — the second run with the same schema must not drop anything.
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const ViewA = schema("ViewChanged", .{
        .table_name = "v_changed",
        .view = true,
        .view_sql = "SELECT 1 AS one",
    });
    const ViewB = schema("ViewChanged", .{
        .table_name = "v_changed",
        .view = true,
        .view_sql = "SELECT 2 AS one",
    });

    try migrate.migrateSchema(allocator, drv.asDriver(), comptime buildGraph(&.{ViewA}).types);

    const graph_b = comptime buildGraph(&.{ViewB});
    try migrate.migrateSchema(allocator, drv.asDriver(), graph_b.types);

    {
        var rows = try drv.query("SELECT one FROM v_changed", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        try testing.expectEqual(@as(i64, 2), row.getInt(0).?);
    }

    // Third run, same schema: the definition matches, so nothing is planned or
    // emitted and the history table does not grow.
    const before = try migrationRowCount(&drv);
    const ver: i64 = blk: {
        var rows = try drv.query("SELECT version FROM zent_schema_migrations LIMIT 1", &.{});
        defer rows.deinit();
        const row = rows.next() orelse return error.NoRow;
        break :blk row.getInt(0).?;
    };
    const applied = [_]migrate.AppliedMigration{.{ .version = ver, .checksum = null }};
    var plan = try migrate.planMigrateStatements(allocator, drv.asDriver(), graph_b.types, .{}, &applied);
    defer migrate.freePlannedStatements(allocator, &plan);
    try testing.expectEqual(@as(usize, 0), plan.items.len);
    try migrate.migrateSchema(allocator, drv.asDriver(), graph_b.types);
    try testing.expectEqual(before, try migrationRowCount(&drv));
}

/// How many versions `zent_schema_migrations` holds — the observation that says
/// whether a migration recorded work or found it already done.
fn migrationRowCount(drv: *SQLiteDriver) !i64 {
    var rows = try drv.query("SELECT COUNT(*) FROM zent_schema_migrations", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    const count = row.getInt(0) orelse return error.NoRow;
    if (rows.nextError()) |err| return err;
    return count;
}

test "SQLite: Modify GroupBy Aggregate ScanStrict report DTO" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const Order = schema("ItgModOrder", .{
        .fields = &.{ field.String("status"), field.Int("amount") },
    });
    const graph = comptime buildGraph(&.{Order});
    const infos = graph.types;
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    inline for (.{ .{ "paid", @as(i64, 10) }, .{ "paid", @as(i64, 5) }, .{ "open", @as(i64, 100) } }) |spec| {
        var b = try client.itg_mod_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("status", spec[0]);
        _ = try b.setFieldValue("amount", spec[1]);
        var row = try b.Save();
        defer client.itg_mod_order.deinitRow(&row);
    }

    const Report = struct {
        status: []const u8 = "",
        total: i64 = 0,
    };
    var q = client.itg_mod_order.Query();
    defer q.deinit();
    _ = try q.GroupBy(&.{"status"});
    _ = try q.Aggregate(&.{zent.codegen.AggExpr.sum("amount", "total")});
    var rows = try q.ScanStrict(Report);
    defer client.itg_mod_order.deinitScanRows(Report, &rows);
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

test "SQLite: Modify appendSelectAs + selectValue" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const User = schema("ItgValUser", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });
    const graph = comptime buildGraph(&.{User});
    const infos = graph.types;
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    {
        var b = try client.itg_val_user.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "alice");
        _ = try b.setFieldValue("age", @as(i64, 30));
        var row = try b.Save();
        defer client.itg_val_user.deinitRow(&row);
    }

    var q = client.itg_val_user.Query();
    defer q.deinit();
    _ = q.Modify(null, struct {
        fn modify(_: ?*anyopaque, s: *zent.sql.Selector) anyerror!void {
            _ = try s.appendSelectAs("LENGTH(name)", "name_length");
        }
    }.modify);
    const maybe = try q.First();
    try testing.expect(maybe != null);
    var row = maybe.?;
    defer client.itg_val_user.deinitRow(&row);
    const v = try client.itg_val_user.selectValue(&row, "name_length");
    try testing.expectEqual(@as(i64, 5), v.int);
    try testing.expectError(error.ValueNotSelected, client.itg_val_user.selectValue(&row, "missing"));
}

test "SQLite: Update.Modify as+join multi-table SET" {
    const allocator = testing.allocator;
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const Customer = schema("ItgUpdCustomer", .{
        .fields = &.{field.String("name")},
    });
    const Order = schema("ItgUpdOrder", .{
        .fields = &.{ field.Int("buyer_id"), field.String("status"), field.Int("amount") },
        .edges = &.{edge.From("buyer", Customer).Field("buyer_id")},
    });
    const graph = comptime buildGraph(&.{ Customer, Order });
    const infos = graph.types;
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    var cust = blk: {
        var b = try client.itg_upd_customer.Create();
        defer b.deinit();
        _ = try b.setFieldValue("name", "acme");
        break :blk try b.Save();
    };
    defer client.itg_upd_customer.deinitRow(&cust);

    {
        var b = try client.itg_upd_order.Create();
        defer b.deinit();
        _ = try b.setFieldValue("buyer_id", cust.id);
        _ = try b.setFieldValue("status", "open");
        _ = try b.setFieldValue("amount", @as(i64, 10));
        var row = try b.Save();
        defer client.itg_upd_order.deinitRow(&row);
    }

    var u = client.itg_upd_order.Update();
    defer u.deinit();
    _ = u.Modify(null, struct {
        fn modify(_: ?*anyopaque, b: *zent.sql.UpdateBuilder) anyerror!void {
            _ = b.as("o");
            _ = try b.join(.{
                .kind = .inner,
                .table = .{ .name = "itg_upd_customer", .alias = "c" },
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

    var q = client.itg_upd_order.Query();
    defer q.deinit();
    var row = (try q.First()).?;
    defer client.itg_upd_order.deinitRow(&row);
    try testing.expectEqualStrings("paid", row.status);
}

test "SQLite: Row.columnType reports cell storage classes across a mixed table" {
    const allocator = testing.allocator;
    var drv = try zent.sql_sqlite.SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    _ = try drv.exec("CREATE TABLE itg_coltype (id INTEGER, f REAL, t TEXT, b BLOB, n INTEGER)", &.{});
    _ = try drv.exec(
        "INSERT INTO itg_coltype VALUES (?, ?, ?, ?, ?)",
        &.{ .{ .int = 7 }, .{ .float = 1.25 }, .{ .string = "abc" }, .{ .bytes = "\x00\xff" }, .null },
    );

    var rows = try drv.query("SELECT id, f, t, b, n FROM itg_coltype", &.{});
    defer rows.deinit();
    const row = rows.next() orelse return error.NoRow;
    try testing.expectEqual(zent.sql_driver.ColumnType.int, row.columnType(0));
    try testing.expectEqual(zent.sql_driver.ColumnType.float, row.columnType(1));
    try testing.expectEqual(zent.sql_driver.ColumnType.text, row.columnType(2));
    try testing.expectEqual(zent.sql_driver.ColumnType.blob, row.columnType(3));
    try testing.expectEqual(zent.sql_driver.ColumnType.null, row.columnType(4));
    try testing.expectEqual(zent.sql_driver.ColumnType.unknown, row.columnType(5));
}
