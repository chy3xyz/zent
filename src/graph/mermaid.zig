const std = @import("std");
const budget = @import("../base/budget.zig");
const TypeInfo = @import("../ir.zig").TypeInfo;

/// Generates a Mermaid.js ER diagram string (`erDiagram`) for the given schemas.
/// Caller owns the returned string memory and must free it with `allocator.free()`.
pub fn toMermaid(allocator: std.mem.Allocator, comptime infos: []const TypeInfo) ![]const u8 {
    @setEvalBranchQuota(comptime budget.graph(infos.len));
    var buf = try std.array_list.Managed(u8).initCapacity(allocator, 512);
    defer buf.deinit();

    try buf.appendSlice("erDiagram\n");

    // 1. Render entities and their fields
    inline for (infos) |info| {
        try buf.appendSlice("    ");
        try buf.appendSlice(info.name);
        try buf.appendSlice(" {\n");

        inline for (info.fields) |f| {
            try buf.appendSlice("        ");
            try buf.appendSlice(@tagName(f.field_type));
            try buf.appendSlice(" ");
            try buf.appendSlice(f.name);
            if (f.is_id) {
                try buf.appendSlice(" PK");
            } else if (f.unique) {
                try buf.appendSlice(" UK");
            }
            try buf.appendSlice("\n");
        }

        try buf.appendSlice("    }\n");
    }

    // 2. Render relationships (edges)
    inline for (infos) |info| {
        inline for (info.edges) |e| {
            const rel_symbol = switch (e.relation) {
                .o2o => "||--||",
                .o2m => "||--o{",
                .m2o => "}o--||",
                .m2m => "}o--o{",
            };
            try buf.appendSlice("    ");
            try buf.appendSlice(info.name);
            try buf.appendSlice(" ");
            try buf.appendSlice(rel_symbol);
            try buf.appendSlice(" ");
            try buf.appendSlice(e.target_name);
            try buf.appendSlice(" : \"");
            try buf.appendSlice(e.name);
            try buf.appendSlice("\"\n");
        }
    }

    return allocator.dupe(u8, buf.items);
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "Mermaid ER diagram generation" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;

    const Post = schema("Post", .{
        .fields = &.{
            field.String("title"),
        },
    });

    const User = schema("User", .{
        .fields = &.{
            field.String("name").Unique(),
            field.Int("age"),
        },
        .edges = &.{
            edge.To("posts", Post),
        },
    });

    const user_info = comptime fromSchema(User);
    const post_info = comptime fromSchema(Post);

    const diagram = try toMermaid(std.testing.allocator, &.{ user_info, post_info });
    defer std.testing.allocator.free(diagram);

    try std.testing.expect(std.mem.startsWith(u8, diagram, "erDiagram\n"));
    try std.testing.expect(std.mem.indexOf(u8, diagram, "User {") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagram, "Post {") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagram, "User ||--o{ Post : \"posts\"") != null);
}

test "Mermaid ER diagram renders M2M and M2O relation symbols accurately" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const buildGraph = @import("../codegen/graph.zig").buildGraph;

    const AuthorBase = schema("Author", .{ .fields = &.{field.String("name")} });
    const BookBase = schema("Book", .{ .fields = &.{field.String("title")} });
    const TagBase = schema("Tag", .{ .fields = &.{field.String("name")} });

    const Author = struct {
        pub const schema_name = AuthorBase.schema_name;
        pub const fields = AuthorBase.fields;
        pub const edges = &.{edge.To("books", BookBase)};
        pub const indexes = AuthorBase.indexes;
    };
    const Book = struct {
        pub const schema_name = BookBase.schema_name;
        pub const fields = BookBase.fields;
        pub const edges = &.{
            edge.From("author", AuthorBase).Ref("books").Unique(),
            edge.To("tags", TagBase),
        };
        pub const indexes = BookBase.indexes;
    };
    const Tag = struct {
        pub const schema_name = TagBase.schema_name;
        pub const fields = TagBase.fields;
        pub const edges = &.{edge.To("books", BookBase)};
        pub const indexes = TagBase.indexes;
    };

    const graph = comptime buildGraph(&.{ Author, Book, Tag });
    const diagram = try toMermaid(std.testing.allocator, graph.types);
    defer std.testing.allocator.free(diagram);

    try std.testing.expect(std.mem.indexOf(u8, diagram, "Author ||--o{ Book : \"books\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagram, "Book }o--|| Author : \"author\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagram, "Book }o--o{ Tag : \"tags\"") != null);
}

test "Mermaid ER diagram handles 64-table graph without exceeding eval branch quota" {
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;

    const infos = comptime blk: {
        @setEvalBranchQuota(budget.graph(64));
        var arr: [64]TypeInfo = undefined;
        for (0..64) |i| {
            const name = std.fmt.comptimePrint("Entity{d}", .{i});
            const S = schema(name, .{
                .fields = &.{
                    field.String("name"),
                    field.Int("count"),
                },
            });
            arr[i] = fromSchema(S);
        }
        const final = arr;
        break :blk &final;
    };

    const diagram = try toMermaid(std.testing.allocator, infos);
    defer std.testing.allocator.free(diagram);

    try std.testing.expect(std.mem.indexOf(u8, diagram, "Entity0 {") != null);
    try std.testing.expect(std.mem.indexOf(u8, diagram, "Entity63 {") != null);
}
