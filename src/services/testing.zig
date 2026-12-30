//! Small SQLite test fixture so every SQL test is ~10 lines instead of 60.
//!
//! ```zig
//! const Fixture = zent.sql_testing;
//! const User = Schema("User", .{ .fields = &.{ field.String("name") } });
//! const infos = comptime buildGraph(&.{User}).types;
//!
//! test "create and read" {
//!     try Fixture.withSqliteMemory(std.testing.allocator, infos, struct {
//!         fn run(f: *Fixture.SqliteFixture) !void {
//!             var client = zent.codegen.client.makeClient(infos, f.allocator, f.asDriver());
//!             var b = try client.user.Create();
//!             defer b.deinit();
//!             _ = try b.setFieldValue("name", "ada");
//!             var e = try b.Save();
//!             defer client.user.deinitRow(&e);
//!             var q = client.user.Query();
//!             defer q.deinit();
//!             var rows = try q.All();
//!             defer q.deinitRows(&rows);
//!             try std.testing.expectEqual(@as(usize, 1), rows.items.len);
//!         }
//!     }.run);
//! }
//! ```
//!
//! `deinit()` closes the driver; pair the allocator with `std.testing.allocator`
//! so leaks fail the test. Nothing here applies privacy or interceptors — those
//! are the caller's to configure on the client.

const std = @import("std");
const driver = @import("../sql/driver.zig");
const SQLiteDriver = @import("../sql/sqlite.zig").SQLiteDriver;
const migrate = @import("../migrate.zig");
const TypeInfo = @import("../ir.zig").TypeInfo;

/// An in-memory SQLite database migrated from `infos`.
pub const SqliteFixture = struct {
    allocator: std.mem.Allocator,
    driver: SQLiteDriver,

    pub fn asDriver(self: *SqliteFixture) driver.Driver {
        return self.driver.asDriver();
    }

    pub fn deinit(self: *SqliteFixture) void {
        self.driver.close();
    }
};

/// Open `:memory:` and run `migrateSchema` for `infos`. Caller owns the
/// fixture and must `deinit()` it exactly once.
pub fn openSqliteMemory(allocator: std.mem.Allocator, comptime infos: []const TypeInfo) !SqliteFixture {
    var drv = try SQLiteDriver.open(allocator, ":memory:");
    errdefer drv.close();
    try migrate.migrateSchema(allocator, drv.asDriver(), infos);
    return .{ .allocator = allocator, .driver = drv };
}

/// One-call form: open + migrate + `body(&fixture)` + close, even on error.
pub fn withSqliteMemory(
    allocator: std.mem.Allocator,
    comptime infos: []const TypeInfo,
    body: anytype,
) !void {
    var fixture = try openSqliteMemory(allocator, infos);
    defer fixture.deinit();
    try body(&fixture);
}

test "withSqliteMemory migrates the schema and releases every allocation" {
    const field = @import("../core/field.zig");
    const Schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("../codegen/graph.zig").buildGraph;
    const client_mod = @import("../codegen/client.zig");

    const User = Schema("FixtureUser", .{
        .table_name = "fixture_user",
        .fields = &.{field.String("name")},
    });
    const infos = comptime buildGraph(&.{User}).types;
    const allocator = std.testing.allocator;

    try withSqliteMemory(allocator, infos, struct {
        fn run(f: *SqliteFixture) !void {
            var client = client_mod.makeClient(infos, f.allocator, f.asDriver());
            var b = try client.fixture_user.Create();
            defer b.deinit();
            _ = try b.setFieldValue("name", "ada");
            var e = try b.Save();
            defer client.fixture_user.deinitRow(&e);
            try std.testing.expectEqual(@as(i64, 1), e.id);

            var q = client.fixture_user.Query();
            defer q.deinit();
            var rows = try q.All();
            defer q.deinitRows(&rows);
            try std.testing.expectEqual(@as(usize, 1), rows.items.len);
            try std.testing.expectEqualStrings("ada", rows.items[0].name);
        }
    }.run);
}
