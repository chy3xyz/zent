const TypeInfo = @import("graph.zig").TypeInfo;
const budget = @import("../base/budget.zig");

/// Generate meta constants for an entity.
pub fn Meta(comptime info: TypeInfo) type {
    return struct {
        pub const Table = info.table_name;
        pub const Label = info.name;

        // Field name constants
        pub const FieldID = info.pk_field;

        // Physical SQL column names array.
        pub const Columns = blk: {
            @setEvalBranchQuota(budget.flat);
            var cols: [info.fields.len][]const u8 = undefined;
            for (info.fields, 0..) |f, i| cols[i] = f.column_name;
            break :blk cols;
        };

        // Edge name constants
        pub const Edges = blk: {
            @setEvalBranchQuota(budget.flat);
            var edges: [info.edges.len][]const u8 = undefined;
            for (info.edges, 0..) |e, i| edges[i] = e.name;
            // Lift into comptime constant storage so runtime callers can
            // read/iterate `Meta.Edges` without referencing a comptime var.
            const edges_const = edges;
            break :blk &edges_const;
        };

        // Helper to check if a column is valid
        pub fn ValidColumn(col: []const u8) bool {
            for (Columns) |c| {
                if (std.mem.eql(u8, c, col)) return true;
            }
            return false;
        }
    };
}

const std = @import("std");

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "Meta constants" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const User = schema("User", .{
        .fields = &.{ field.String("name"), field.Int("age") },
    });

    const info = comptime fromSchema(User);
    const UserMeta = comptime Meta(info);

    try std.testing.expectEqualStrings("user", UserMeta.Table);
    try std.testing.expectEqualStrings("User", UserMeta.Label);
    try std.testing.expectEqualStrings("id", UserMeta.FieldID);
    try std.testing.expectEqual(@as(usize, 3), UserMeta.Columns.len);
    try std.testing.expect(UserMeta.ValidColumn("name"));
    try std.testing.expect(!UserMeta.ValidColumn("invalid"));
}

test "Meta.Edges is readable at runtime without comptime-var reference error" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("graph.zig").fromSchema;

    const Pet = schema("MetaPet", .{ .fields = &.{field.String("name")} });
    const Owner = schema("MetaOwner", .{
        .fields = &.{field.String("name")},
        .edges = &.{edge.To("pets", Pet)},
    });

    const info = comptime fromSchema(Owner);
    const OwnerMeta = comptime Meta(info);

    // Force runtime indexing and iteration over `OwnerMeta.Edges`.
    var idx: usize = 0;
    _ = &idx;
    const edges: []const []const u8 = OwnerMeta.Edges;
    try std.testing.expectEqual(@as(usize, 1), edges.len);
    try std.testing.expectEqualStrings("pets", edges[idx]);
}
