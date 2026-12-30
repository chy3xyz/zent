const std = @import("std");
const zent = @import("zent");

const sql = zent.sql;
const Dialect = zent.sql_dialect.Dialect;
const SQLiteDriver = zent.sql_sqlite.SQLiteDriver;
const scanRow = zent.sql_scan.scanRow;
const fromSchema = zent.codegen.graph.fromSchema;
const buildGraph = zent.codegen.graph.buildGraph;
const Entity = zent.codegen.entity;
const Client = zent.codegen.client;
const migrate = zent.sql_schema;

const start_schema = @import("schema.zig");

const User = start_schema.User;
const Car = start_schema.Car;
const Group = start_schema.Group;
const UserGroup = start_schema.UserGroup;
const UserSettings = start_schema.UserSettings;
const ActiveUserView = start_schema.ActiveUserView;

pub fn main() !void {
    // This demo uses page_allocator for clarity, but query pages still follow
    // the ownership contract: an `All()` page is released with the pairing
    // `q.deinitRows(&rows)` (entities + list in one call), a `QueryEdge` page
    // with `client.user.deinitEdgeRows("cars", &cars)`, and an eager-loaded
    // page with `qeager.deinitRows(&users)` — that one call also frees every
    // eager-loaded edge slice. The single entities a Create/Only returns are
    // left to the allocator; real callers wire `client.<entity>.deinitRow(&e)`
    // (see docs/ARCHITECTURE.md, and tests/integration/sqlite.zig for the
    // SafeAllocator-checked end-to-end shape).
    const allocator = std.heap.page_allocator;

    // --- Phase 1: Schema definition and comptime introspection ---
    const graph = comptime buildGraph(&.{ User, Car, Group, ActiveUserView, UserGroup });
    const user_info = graph.types[0];
    const car_info = graph.types[1];
    const group_info = graph.types[2];
    const view_info = graph.types[3];
    const user_group_info = graph.types[4];

    std.debug.print("=== Phase 1: Schema Introspection ===\n", .{});
    std.debug.print("Entity: {s}, Table: {s}, Fields: {d}, Edges: {d}\n", .{
        user_info.name, user_info.table_name, user_info.fields.len, user_info.edges.len,
    });
    inline for (user_info.fields) |f| {
        std.debug.print("  Field: {s} (sql={s}, zig={s})\n", .{ f.name, f.sql_type, @typeName(f.zig_type) });
    }
    inline for (user_info.edges) |e| {
        std.debug.print("  Edge: {s} -> {s} (relation={s}, inverse={s})\n", .{
            e.name,
            e.target_name,
            @tagName(e.relation),
            e.inverse_name orelse "none",
        });
    }

    std.debug.print("Entity: {s}, Table: {s}, Fields: {d}, Edges: {d}\n", .{
        car_info.name, car_info.table_name, car_info.fields.len, car_info.edges.len,
    });

    std.debug.print("Entity: {s}, Table: {s}, Fields: {d}, Edges: {d}\n", .{
        group_info.name, group_info.table_name, group_info.fields.len, group_info.edges.len,
    });
    std.debug.print("View: {s}, Table: {s}, Fields: {d}, is_view={}\n", .{
        view_info.name, view_info.table_name, view_info.fields.len, view_info.is_view,
    });
    std.debug.print("Edge Schema: {s}, Table: {s}, Fields: {d}\n", .{
        user_group_info.name, user_group_info.table_name, user_group_info.fields.len,
    });

    // --- Phase 0: SQL Builder Demo ---
    std.debug.print("\n=== Phase 0: SQL Builder ===\n", .{});
    const t = sql.Table("users");
    var query = try sql.Select(allocator, Dialect.sqlite, &.{
        t.c("id"),
        t.c("name"),
    });
    defer query.deinit();
    _ = query.from(t);
    _ = try query.where(sql.EQ("age", .{ .int = 30 }));
    const q = try query.query();
    std.debug.print("SQL: {s}\n", .{q.sql});
    std.debug.print("Args count: {d}\n", .{q.args.len});

    // --- Phase 4: Migration (Create Tables) ---
    std.debug.print("\n=== Phase 4: Migration ===\n", .{});
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    defer drv.close();

    const infos = graph.types;

    // Use automatic migration instead of manual CREATE TABLE
    std.debug.print("Creating tables via migration...\n", .{});
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    std.debug.print("Tables created successfully.\n", .{});

    // Debug: show table structure. sqlite_master is SQLite's own catalog, not
    // a tenant-scoped entity table, so no privacy/interceptor scope applies.
    // zent-scope: pass-through catalog inspection
    var table_check = try drv.query("SELECT sql FROM sqlite_master WHERE type='table'", &.{});
    defer table_check.deinit();
    while (table_check.next()) |row| {
        if (row.getText(0)) |sql_text| {
            std.debug.print("  Table SQL: {s}\n", .{sql_text});
        }
    }
    // `next() == null` means "finished" or "broke"; only nextError() separates
    // them, so a failed step is not reported as an empty list of tables.
    if (table_check.nextError()) |err| return err;

    // --- Phase 2: Generated Client + CRUD ---
    std.debug.print("\n=== Phase 2: Generated CRUD ===\n", .{});
    var client = Client.makeClient(infos, allocator, drv.asDriver());

    // Attach a simple hook to the user client for demonstration
    const user_hooks = &[_]zent.runtime.hook.Hook{
        .{ .op = .create, .before = struct {
            fn f(ctx: *zent.runtime.hook.HookContext) zent.runtime.hook.HookError!void {
                std.debug.print("[HOOK] Before {s} on {s}\n", .{ @tagName(ctx.op), ctx.table_name });
            }
        }.f },
        .{ .op = .create, .after = struct {
            fn f(ctx: *zent.runtime.hook.HookContext) zent.runtime.hook.HookError!void {
                std.debug.print("[HOOK] After {s} on {s}\n", .{ @tagName(ctx.op), ctx.table_name });
            }
        }.f },
    };
    client.user = client.user.withHooks(user_hooks);

    // CREATE Group
    std.debug.print("-- CREATE Group --\n", .{});
    var group1_builder = try client.group.Create();
    defer group1_builder.deinit();
    _ = try group1_builder.setFieldValue("name", "Admins");
    const group1 = try group1_builder.Save();
    std.debug.print("Created group: id={d}, name={s}\n", .{ group1.id, group1.name });

    var group2_builder = try client.group.Create();
    defer group2_builder.deinit();
    _ = try group2_builder.setFieldValue("name", "Users");
    const group2 = try group2_builder.Save();
    std.debug.print("Created group: id={d}, name={s}\n", .{ group2.id, group2.name });

    // VALIDATION demo
    std.debug.print("\n-- VALIDATION --\n", .{});
    var invalid_builder = try client.user.Create();
    defer invalid_builder.deinit();
    _ = try invalid_builder.setFieldValue("name", "Invalid");
    _ = try invalid_builder.setFieldValue("age", -1);
    _ = try invalid_builder.setFieldValue("status", "active");
    _ = try invalid_builder.setFieldValue("settings", UserSettings{ .theme = "red", .notifications = false });
    if (invalid_builder.Save()) |_| {
        std.debug.print("Unexpected success for invalid data\n", .{});
        return error.ExpectedValidationFailure;
    } else |err| switch (err) {
        error.ValidationFailed => std.debug.print("Validation failed for negative age (expected)\n", .{}),
        else => return err,
    }

    // CREATE User with M2M edge adder
    std.debug.print("\n-- CREATE User --\n", .{});
    var create_builder1 = try client.user.Create();
    defer create_builder1.deinit();
    _ = try create_builder1.setFieldValue("name", "Alice");
    _ = try create_builder1.setFieldValue("age", 30);
    _ = try create_builder1.setFieldValue("status", "active");
    _ = try create_builder1.setFieldValue("settings", UserSettings{ .theme = "dark", .notifications = true });
    _ = try create_builder1.AddEdge("groups", &.{group1.id});
    const alice = try create_builder1.Save();
    std.debug.print("Created user: id={d}, name={s}, age={d}, status={s}, theme={s}\n", .{ alice.id, alice.name, alice.age, alice.status, alice.settings.theme });

    var create_builder2 = try client.user.Create();
    defer create_builder2.deinit();
    _ = try create_builder2.setFieldValue("name", "Bob");
    _ = try create_builder2.setFieldValue("age", 25);
    _ = try create_builder2.setFieldValue("status", "inactive");
    _ = try create_builder2.setFieldValue("settings", UserSettings{ .theme = "light", .notifications = false });
    _ = try create_builder2.AddEdge("groups", &.{group2.id});
    const bob = try create_builder2.Save();
    std.debug.print("Created user: id={d}, name={s}, age={d}, status={s}, theme={s}\n", .{ bob.id, bob.name, bob.age, bob.status, bob.settings.theme });

    // CREATE Car (with O2M owner edge)
    std.debug.print("\n-- CREATE Car --\n", .{});
    var car1_builder = try client.car.Create();
    defer car1_builder.deinit();
    _ = try car1_builder.setFieldValue("model", "Tesla Model S");
    _ = try car1_builder.setFieldValue("registered_at", 1705318200);
    // The owner_id FK column was auto-generated by migration
    _ = try car1_builder.setFieldValue("owner_id", alice.id);
    const car1 = try car1_builder.Save();
    std.debug.print("Created car: id={d}, model={s}\n", .{ car1.id, car1.model });

    var car2_builder = try client.car.Create();
    defer car2_builder.deinit();
    _ = try car2_builder.setFieldValue("model", "Toyota Camry");
    _ = try car2_builder.setFieldValue("registered_at", 1687269600);
    _ = try car2_builder.setFieldValue("owner_id", alice.id);
    const car2 = try car2_builder.Save();
    std.debug.print("Created car: id={d}, model={s}\n", .{ car2.id, car2.model });

    std.debug.print("Added users to groups via AddEdge.\n", .{});

    // CREATE UserGroup edge record directly (edge schema with extra field)
    std.debug.print("\n-- CREATE UserGroup edge record --\n", .{});
    var ug_builder = try client.user_group.Create();
    defer ug_builder.deinit();
    _ = try ug_builder.setFieldValue("user_id", alice.id);
    _ = try ug_builder.setFieldValue("group_id", group2.id);
    _ = try ug_builder.setFieldValue("joined_at", 1705318200);
    const ug = try ug_builder.Save();
    std.debug.print("Created user_group: user_id={d}, group_id={d}, joined_at={d}\n", .{ ug.user_id, ug.group_id, ug.joined_at.? });

    const user_preds = client.user.predicates;

    // TRANSACTION demo
    std.debug.print("\n-- TRANSACTION --\n", .{});
    var tx = try zent.codegen.client.beginTx(infos, client);
    // Released exactly once, commit or not: deinit frees the TxClient's event
    // list and the driver Tx (a pool rolls the connection back rather than
    // lending it out with someone else's transaction still open).
    defer tx.deinit();
    var tx_group_builder = try tx.client.group.Create();
    defer tx_group_builder.deinit();
    _ = try tx_group_builder.setFieldValue("name", "TX Group");
    const tx_group = try tx_group_builder.Save();
    std.debug.print("Created group in tx: id={d}, name={s}\n", .{ tx_group.id, tx_group.name });

    var tx_user_builder = try tx.client.user.Create();
    defer tx_user_builder.deinit();
    _ = try tx_user_builder.setFieldValue("name", "TX User");
    _ = try tx_user_builder.setFieldValue("age", 99);
    _ = try tx_user_builder.setFieldValue("status", "active");
    _ = try tx_user_builder.setFieldValue("settings", UserSettings{ .theme = "tx", .notifications = false });
    const tx_user = try tx_user_builder.Save();
    std.debug.print("Created user in tx: id={d}, name={s}\n", .{ tx_user.id, tx_user.name });

    try tx.commit();
    std.debug.print("Transaction committed.\n", .{});

    // Verify tx data is visible outside tx
    var qtx = client.user.Query();
    defer qtx.deinit();
    _ = try qtx.Where(.{user_preds.nameEQ(.{ .string = "TX User" })});
    const tx_user_outside = try qtx.Only();
    std.debug.print("Verified tx user outside tx: id={d}, name={s}\n", .{ tx_user_outside.id, tx_user_outside.name });

    // QUERY with predicates
    std.debug.print("\n-- QUERY Users --\n", .{});

    var qbuilder = client.user.Query();
    defer qbuilder.deinit();
    _ = try qbuilder.Where(.{user_preds.ageEQ(.{ .int = 30 })});
    var users = try qbuilder.All();
    defer qbuilder.deinitRows(&users);
    std.debug.print("Users with age=30: {d}\n", .{users.items.len});
    for (users.items) |u| {
        std.debug.print("  id={d}, name={s}, age={d}, status={s}, theme={s}\n", .{ u.id, u.name, u.age, u.status, u.settings.theme });
    }

    // RAW PREDICATE demo
    std.debug.print("\n-- RAW PREDICATE --\n", .{});
    var qraw = client.user.Query();
    defer qraw.deinit();
    _ = try qraw.Where(&[_]sql.Predicate{sql.Raw("age > 20")});
    var raw_users = try qraw.All();
    defer qraw.deinitRows(&raw_users);
    std.debug.print("Users with raw predicate (age > 20): {d}\n", .{raw_users.items.len});

    // SUBQUERY predicates demo
    std.debug.print("\n-- SUBQUERY PREDICATES --\n", .{});
    var qsub = client.user.Query();
    defer qsub.deinit();
    _ = try qsub.Where(&[_]sql.Predicate{sql.ExistsSubquery("SELECT 1 FROM \"car\" WHERE \"owner_id\" = \"user\".\"id\"")});
    var sub_users = try qsub.All();
    defer qsub.deinitRows(&sub_users);
    std.debug.print("Users who own at least one car (EXISTS subquery): {d}\n", .{sub_users.items.len});

    // EDGE PREDICATES demo (HasNeighbors via generated predicates)
    std.debug.print("\n-- EDGE PREDICATES (HasNeighbors) --\n", .{});
    var qhas = client.user.Query();
    defer qhas.deinit();
    _ = try qhas.Where(.{user_preds.HasCars()});
    var has_cars_users = try qhas.All();
    defer qhas.deinitRows(&has_cars_users);
    std.debug.print("Users who have at least one car (HasCars predicate): {d}\n", .{has_cars_users.items.len});
    for (has_cars_users.items) |u| {
        std.debug.print("  id={d}, name={s}\n", .{ u.id, u.name });
    }

    // EDGE PREDICATES WITH FILTER (HasNeighborsWith)
    std.debug.print("\n-- EDGE PREDICATES WITH FILTER (HasNeighborsWith) --\n", .{});
    var qhas_with = client.user.Query();
    defer qhas_with.deinit();
    const tesla_pred = client.car.predicates.modelEQ(.{ .string = "Tesla Model S" });
    _ = try qhas_with.Where(.{user_preds.HasCarsWith(&.{tesla_pred})});
    var has_tesla_users = try qhas_with.All();
    defer qhas_with.deinitRows(&has_tesla_users);
    std.debug.print("Users who own a Tesla Model S (HasCarsWith predicate): {d}\n", .{has_tesla_users.items.len});
    for (has_tesla_users.items) |u| {
        std.debug.print("  id={d}, name={s}\n", .{ u.id, u.name });
    }

    // FIRST / ONLY
    var q2 = client.user.Query();
    defer q2.deinit();
    _ = try q2.Where(.{user_preds.nameEQ(.{ .string = "Alice" })});
    const only_alice = try q2.Only();
    std.debug.print("Only Alice: id={d}, name={s}, status={s}, theme={s}\n", .{ only_alice.id, only_alice.name, only_alice.status, only_alice.settings.theme });

    // FOR UPDATE demo (SQLite does not support SELECT FOR UPDATE, so we catch the error)
    std.debug.print("\n-- FOR UPDATE --\n", .{});
    var qlock = client.user.Query();
    defer qlock.deinit();
    _ = try qlock.Where(.{user_preds.nameEQ(.{ .string = "Alice" })});
    _ = qlock.ForUpdate();
    if (qlock.Only()) |locked_alice| {
        std.debug.print("Locked Alice: id={d}, name={s}\n", .{ locked_alice.id, locked_alice.name });
    } else |err| switch (err) {
        error.PrepareFailed => std.debug.print("SELECT FOR UPDATE is not supported by SQLite (expected)\n", .{}),
        else => return err,
    }

    // QUERY View (read-only entity)
    std.debug.print("\n-- QUERY ActiveUserView (view) --\n", .{});
    var view_query = client.active_user_view.Query();
    defer view_query.deinit();
    var active_users = try view_query.All();
    defer view_query.deinitRows(&active_users);
    std.debug.print("Active users from view: {d}\n", .{active_users.items.len});
    for (active_users.items) |u| {
        std.debug.print("  id={d}, name={s}, status={s}\n", .{ u.id, u.name, u.status });
    }

    // QUERY Cars by owner (O2M edge traversal)
    std.debug.print("\n-- QUERY Cars (edge traversal) --\n", .{});
    var cars = try client.user.QueryEdge("cars", &.{alice.id});
    // Edge pages hold the *target* entity, so the release is the client call
    // that resolves the target's TypeInfo from the edge — not `cars.deinit()`.
    defer client.user.deinitEdgeRows("cars", &cars);
    std.debug.print("Cars owned by Alice: {d}\n", .{cars.items.len});
    for (cars.items) |c| {
        std.debug.print("  id={d}, model={s}\n", .{ c.id, c.model });
    }

    // QUERY Groups by user (M2M edge traversal)
    std.debug.print("\n-- QUERY Groups (M2M edge traversal) --\n", .{});
    var groups = try client.user.QueryEdge("groups", &.{alice.id});
    defer client.user.deinitEdgeRows("groups", &groups);
    std.debug.print("Groups Alice belongs to: {d}\n", .{groups.items.len});
    for (groups.items) |g| {
        std.debug.print("  id={d}, name={s}\n", .{ g.id, g.name });
    }

    // EAGER LOADING demo
    std.debug.print("\n-- EAGER LOADING --\n", .{});
    var qeager = client.user.Query();
    defer qeager.deinit();
    _ = try qeager.WithEdge("cars");
    _ = try qeager.WithEdge("groups");
    var eager_users = try qeager.All();
    // One call frees the rows, the list *and* every eager-loaded edge slice
    // (deinitRows -> deinitEntity recurses into edges) — no separate
    // `deinitEdges` + list `deinit` pair to keep in step.
    defer qeager.deinitRows(&eager_users);
    std.debug.print("Eager loaded users: {d}\n", .{eager_users.items.len});
    for (eager_users.items) |u| {
        std.debug.print("User: {s}\n", .{u.name});
        if (u.edges.cars) |uc| {
            std.debug.print("  Cars: {d}\n", .{uc.len});
            for (uc) |c| {
                std.debug.print("    id={d}, model={s}\n", .{ c.id, c.model });
            }
        }
        if (u.edges.groups) |user_groups| {
            std.debug.print("  Groups: {d}\n", .{user_groups.len});
            for (user_groups) |g| {
                std.debug.print("    id={d}, name={s}\n", .{ g.id, g.name });
            }
        }
    }

    // COUNT
    var q3 = client.user.Query();
    defer q3.deinit();
    const count = try q3.Count();
    std.debug.print("\nTotal users: {d}\n", .{count});

    // AGGREGATION
    std.debug.print("\n-- AGGREGATION --\n", .{});
    var qagg = client.user.Query();
    defer qagg.deinit();
    const age_sum = try qagg.Sum("age");
    std.debug.print("Sum of ages: {d}\n", .{age_sum});

    var qavg = client.user.Query();
    defer qavg.deinit();
    const age_avg = try qavg.Avg("age");
    std.debug.print("Avg of ages: {d}\n", .{@as(i64, @intFromFloat(age_avg))});

    var qmax = client.user.Query();
    defer qmax.deinit();
    const age_max = try qmax.Max("age");
    std.debug.print("Max age: {d}\n", .{age_max.int});

    var qmin = client.user.Query();
    defer qmin.deinit();
    const age_min = try qmin.Min("age");
    std.debug.print("Min age: {d}\n", .{age_min.int});

    // PAGINATION
    std.debug.print("\n-- PAGINATION --\n", .{});
    var qpage = client.user.Query();
    defer qpage.deinit();
    _ = qpage.Page(1, 2);
    var page1 = try qpage.All();
    defer qpage.deinitRows(&page1);
    std.debug.print("Page 1 (2 per page): {d} users\n", .{page1.items.len});

    // DISTINCT
    std.debug.print("\n-- DISTINCT --\n", .{});
    var qdistinct = client.user.Query();
    defer qdistinct.deinit();
    _ = qdistinct.Distinct();
    var distinct_users = try qdistinct.All();
    defer qdistinct.deinitRows(&distinct_users);
    std.debug.print("Distinct users: {d}\n", .{distinct_users.items.len});

    // GROUP BY
    std.debug.print("\n-- GROUP BY --\n", .{});
    var qg = client.user.Query();
    defer qg.deinit();
    _ = try qg.GroupBy(&.{"status"});
    var grouped = try qg.All();
    defer qg.deinitRows(&grouped);
    std.debug.print("Unique statuses: {d}\n", .{grouped.items.len});
    for (grouped.items) |u| {
        std.debug.print("  status={s}\n", .{u.status});
    }

    // HAVING
    std.debug.print("\n-- HAVING --\n", .{});
    var qh = client.user.Query();
    defer qh.deinit();
    _ = try qh.GroupBy(&.{"status"});
    // Aggregate expressions in HAVING need Raw (GTE quotes the column name).
    _ = qh.Having(sql.Raw("COUNT(*) >= 2"));
    var having = try qh.All();
    defer qh.deinitRows(&having);
    std.debug.print("Statuses with >= 2 users: {d}\n", .{having.items.len});
    for (having.items) |u| {
        std.debug.print("  status={s}\n", .{u.status});
    }

    // GroupBy + Aggregate + ScanStrict (report DTO)
    std.debug.print("\n-- GROUP BY status Aggregate ScanStrict --\n", .{});
    {
        const Report = struct {
            status: []const u8 = "",
            n: i64 = 0,
            ids: i64 = 0,
        };
        var qa = client.user.Query();
        defer qa.deinit();
        _ = try qa.GroupBy(&.{"status"});
        _ = try qa.Aggregate(&.{
            zent.codegen.AggExpr.count("n"),
            zent.codegen.AggExpr.countDistinct("id", "ids"),
        });
        var rows = try qa.ScanStrict(Report);
        defer client.user.deinitScanRows(Report, &rows);
        for (rows.items) |r| {
            std.debug.print("  status={s} n={d} distinct_ids={d}\n", .{ r.status, r.n, r.ids });
        }
    }

    // Modify appendSelectAs + selectValue (ent entity.Value)
    std.debug.print("\n-- Modify appendSelectAs selectValue --\n", .{});
    {
        var qv = client.user.Query();
        defer qv.deinit();
        _ = try qv.Where(.{sql.EQ("name", .{ .string = "Alice" })});
        _ = qv.Modify(null, struct {
            fn modify(_: ?*anyopaque, s: *sql.Selector) anyerror!void {
                _ = try s.appendSelectAs("LENGTH(name)", "name_length");
            }
        }.modify);
        var maybe = try qv.First();
        if (maybe) |*u| {
            defer client.user.deinitRow(u);
            const n = try client.user.selectValue(u, "name_length");
            std.debug.print("  Alice name_length={d}\n", .{n.int});
        }
    }

    // ORDER BY EDGE COUNT
    std.debug.print("\n-- ORDER BY EDGE COUNT --\n", .{});
    var q_by_edge = client.user.Query();
    defer q_by_edge.deinit();
    _ = try q_by_edge.OrderByEdgeCount("cars", true);
    var users_by_cars = try q_by_edge.All();
    defer q_by_edge.deinitRows(&users_by_cars);
    std.debug.print("Users ordered by car count (desc):\n", .{});
    for (users_by_cars.items) |u| {
        std.debug.print("  id={d}, name={s}\n", .{ u.id, u.name });
    }

    // ORDER BY EDGE COUNT using generated order terms
    std.debug.print("\n-- ORDER BY EDGE COUNT (orders field) --\n", .{});
    var q_by_edge2 = client.user.Query();
    defer q_by_edge2.deinit();
    _ = try q_by_edge2.OrderBy(&.{client.user.orders.byCarsCount(false)});
    var users_by_cars_asc = try q_by_edge2.All();
    defer q_by_edge2.deinitRows(&users_by_cars_asc);
    std.debug.print("Users ordered by car count (asc):\n", .{});
    for (users_by_cars_asc.items) |u| {
        std.debug.print("  id={d}, name={s}\n", .{ u.id, u.name });
    }

    // BULK INSERT
    std.debug.print("\n-- BULK INSERT --\n", .{});
    var bulk = try client.user.BulkInsert();
    defer bulk.deinit();
    _ = try bulk.setFieldValue("name", "Bulk1");
    _ = try bulk.setFieldValue("age", 10);
    _ = try bulk.setFieldValue("status", "active");
    _ = try bulk.setFieldValue("settings", UserSettings{ .theme = "red", .notifications = false });
    _ = try bulk.Next();
    _ = try bulk.setFieldValue("name", "Bulk2");
    _ = try bulk.setFieldValue("age", 20);
    _ = try bulk.setFieldValue("status", "inactive");
    _ = try bulk.setFieldValue("settings", UserSettings{ .theme = "blue", .notifications = true });
    const bulk_ids = try bulk.Save();
    defer bulk_ids.deinit();
    std.debug.print("Bulk inserted {d} users, ids: ", .{bulk_ids.items.len});
    for (bulk_ids.items) |id| {
        std.debug.print("{d} ", .{id});
    }
    std.debug.print("\n", .{});

    // UPSERT
    std.debug.print("\n-- UPSERT --\n", .{});
    var upsert_builder = try client.group.Create();
    defer upsert_builder.deinit();
    _ = try upsert_builder.setFieldValue("id", group1.id);
    _ = try upsert_builder.setFieldValue("name", "AdminsUpdated");
    const upserted = try upsert_builder.SaveOrUpdate();
    std.debug.print("Upserted group: id={d}, name={s}\n", .{ upserted.id, upserted.name });

    var q_upsert = client.group.Query();
    defer q_upsert.deinit();
    _ = try q_upsert.Where(.{client.group.predicates.nameEQ(.{ .string = "AdminsUpdated" })});
    const found_upsert = try q_upsert.Only();
    std.debug.print("Verified upsert: id={d}, name={s}\n", .{ found_upsert.id, found_upsert.name });

    // UPDATE
    std.debug.print("\n-- UPDATE --\n", .{});
    var upd = client.user.Update();
    defer upd.deinit();
    _ = try upd.setFieldValue("age", 31);
    _ = try upd.setFieldValue("settings", UserSettings{ .theme = "auto", .notifications = true });
    _ = try upd.Where(.{user_preds.nameEQ(.{ .string = "Alice" })});
    const updated = try upd.Save();
    std.debug.print("Updated {d} row(s)\n", .{updated});

    // UPDATE one row exactly
    var upd_one = client.user.Update();
    defer upd_one.deinit();
    _ = try upd_one.setFieldValue("age", 32);
    _ = try upd_one.Where(.{user_preds.nameEQ(.{ .string = "Alice" })});
    try upd_one.SaveOne();
    std.debug.print("Updated exactly one row via SaveOne\n", .{});

    // BULK UPDATE
    std.debug.print("\n-- BULK UPDATE --\n", .{});
    var bulk_upd = client.user.BulkUpdate();
    defer bulk_upd.deinit();
    _ = try bulk_upd.Row(alice.id);
    _ = try bulk_upd.setFieldValue("age", 40);
    _ = try bulk_upd.Row(bob.id);
    _ = try bulk_upd.setFieldValue("age", 35);
    const bulk_updated = try bulk_upd.Save();
    std.debug.print("Bulk updated {d} row(s)\n", .{bulk_updated});

    var qbulk = client.user.Query();
    defer qbulk.deinit();
    _ = try qbulk.Where(.{user_preds.nameEQ(.{ .string = "Alice" })});
    const bulk_alice = try qbulk.Only();
    std.debug.print("Verified Alice age after bulk update: {d}\n", .{bulk_alice.age});

    // BULK DELETE (on Car, which has no privacy policy or soft_delete)
    std.debug.print("\n-- BULK DELETE --\n", .{});
    var bulk_del = try client.car.BulkDelete();
    defer bulk_del.deinit();
    _ = try bulk_del.Where(.{client.car.predicates.modelEQ(.{ .string = "Tesla Model S" })});
    _ = try bulk_del.Next();
    _ = try bulk_del.Where(.{client.car.predicates.modelEQ(.{ .string = "Toyota Camry" })});
    const bulk_deleted = try bulk_del.Exec();
    std.debug.print("Bulk deleted {d} row(s)\n", .{bulk_deleted});

    var qcars = client.car.Query();
    defer qcars.deinit();
    const car_count = try qcars.Count();
    std.debug.print("Cars remaining after bulk delete: {d}\n", .{car_count});

    // IMMUTABLE field demo
    std.debug.print("\n-- IMMUTABLE FIELD --\n", .{});
    var ug_upd = client.user_group.Update();
    defer ug_upd.deinit();
    _ = try ug_upd.set("joined_at", .{ .int = 9999 });
    _ = try ug_upd.Where(.{client.user_group.predicates.user_idEQ(.{ .int = ug.user_id })});
    const ug_updated = ug_upd.Save() catch |err| switch (err) {
        error.ImmutableField => blk: {
            std.debug.print("Update of immutable field denied (expected)\n", .{});
            break :blk @as(usize, 0);
        },
        else => return err,
    };
    std.debug.print("Updated {d} row(s)\n", .{ug_updated});

    // DELETE (User has no privacy policy, so delete succeeds)
    std.debug.print("\n-- DELETE --\n", .{});
    var del = client.user.Delete();
    defer del.deinit();
    _ = try del.Where(.{user_preds.nameEQ(.{ .string = "Bob" })});
    const deleted = try del.Exec();
    std.debug.print("Deleted {d} row(s)\n", .{deleted});

    var q4 = client.user.Query();
    defer q4.deinit();
    const count_after = try q4.Count();
    std.debug.print("Users after delete attempt: {d}\n", .{count_after});

    // SOFT DELETE demo (on Group which has soft_delete mixin)
    std.debug.print("\n-- SOFT DELETE (Group) --\n", .{});
    var gq1 = client.group.Query();
    defer gq1.deinit();
    var groups_before = try gq1.All();
    defer gq1.deinitRows(&groups_before);
    std.debug.print("Groups before soft delete: {d}\n", .{groups_before.items.len});

    var gdel = client.group.Delete();
    defer gdel.deinit();
    _ = try gdel.Where(.{client.group.predicates.nameEQ(.{ .string = "TX Group" })});
    const soft_deleted = try gdel.Exec();
    std.debug.print("Soft deleted {d} group(s)\n", .{soft_deleted});

    var gq2 = client.group.Query();
    defer gq2.deinit();
    var groups_after = try gq2.All();
    defer gq2.deinitRows(&groups_after);
    std.debug.print("Groups after soft delete: {d}\n", .{groups_after.items.len});

    var gq3 = client.group.Query();
    defer gq3.deinit();
    _ = gq3.WithTrashed();
    var groups_trashed = try gq3.All();
    defer gq3.deinitRows(&groups_trashed);
    std.debug.print("Groups with trashed: {d}\n", .{groups_trashed.items.len});

    var gdel_force = client.group.Delete();
    defer gdel_force.deinit();
    _ = try gdel_force.Where(.{client.group.predicates.nameEQ(.{ .string = "TX Group" })});
    try gdel_force.ForceExecOne();
    std.debug.print("Force deleted exactly one group via ForceExecOne\n", .{});

    var gq4 = client.group.Query();
    defer gq4.deinit();
    _ = gq4.WithTrashed();
    var groups_final = try gq4.All();
    defer gq4.deinitRows(&groups_final);
    std.debug.print("Groups after force delete (with trashed): {d}\n", .{groups_final.items.len});

    std.debug.print("\nAll phases (0-4) completed successfully.\n", .{});
}
