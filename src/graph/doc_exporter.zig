const std = @import("std");
const budget = @import("../base/budget.zig");
const TypeInfo = @import("../ir.zig").TypeInfo;
const Dialect = @import("../base/dialect.zig").Dialect;

/// Options for generating Markdown documentation.
pub const DocOptions = struct {
    dialect: Dialect = Dialect.sqlite,
    title: []const u8 = "Schema Data Dictionary",
};

/// Generates a comprehensive Markdown Data Dictionary for the given schemas.
/// Caller owns the returned string and must free it with `allocator.free()`.
pub fn toMarkdownDoc(allocator: std.mem.Allocator, comptime infos: []const TypeInfo, options: DocOptions) ![]const u8 {
    @setEvalBranchQuota(comptime budget.graph(infos.len));
    var buf = try std.array_list.Managed(u8).initCapacity(allocator, 1024);
    defer buf.deinit();

    try buf.print("# {s}\n\n", .{options.title});

    inline for (infos) |info| {
        try buf.print("## Entity: `{s}` (Table: `{s}`)\n\n", .{ info.name, info.table_name });

        // Fields table
        try buf.appendSlice("### Fields\n\n");
        try buf.appendSlice("| Field | Type | SQL Type | Key | Unique | Nullable | Sensitive |\n");
        try buf.appendSlice("| :--- | :--- | :--- | :---: | :---: | :---: | :---: |\n");

        inline for (info.fields) |f| {
            const key_str = if (f.is_id) "PK" else "";
            const uniq_str = if (f.unique) "Yes" else "No";
            const null_str = if (f.optional or f.nillable) "Yes" else "No";
            const sens_str = if (f.sensitive) "Yes" else "No";
            const sql_t = f.sqlType(options.dialect);

            try buf.print("| `{s}` | `{s}` | `{s}` | {s} | {s} | {s} | {s} |\n", .{
                f.name,
                @tagName(f.field_type),
                sql_t,
                key_str,
                uniq_str,
                null_str,
                sens_str,
            });
        }
        try buf.appendSlice("\n");

        // Edges table
        if (info.edges.len > 0) {
            try buf.appendSlice("### Edges (Relationships)\n\n");
            try buf.appendSlice("| Edge | Target Entity | Type | Required |\n");
            try buf.appendSlice("| :--- | :--- | :--- | :---: |\n");

            inline for (info.edges) |e| {
                const edge_t = switch (e.relation) {
                    .o2o => "One-to-One",
                    .o2m => "One-to-Many",
                    .m2o => "Many-to-One",
                    .m2m => "Many-to-Many",
                };
                const req_str = if (e.required) "Yes" else "No";

                try buf.print("| `{s}` | `{s}` | {s} | {s} |\n", .{
                    e.name,
                    e.target_name,
                    edge_t,
                    req_str,
                });
            }
            try buf.appendSlice("\n");
        }

        try buf.appendSlice("---\n\n");
    }

    return allocator.dupe(u8, buf.items);
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

test "Markdown data dictionary generation" {
    const field = @import("../core/field.zig");
    const edge = @import("../core/edge.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;

    const Order = schema("Order", .{
        .fields = &.{
            field.String("order_number").Unique(),
            field.Int("amount"),
        },
    });

    const User = schema("User", .{
        .fields = &.{
            field.String("email").Unique(),
            field.String("password").Sensitive(),
        },
        .edges = &.{
            edge.To("orders", Order),
        },
    });

    const user_info = comptime fromSchema(User);
    const order_info = comptime fromSchema(Order);

    const doc = try toMarkdownDoc(std.testing.allocator, &.{ user_info, order_info }, .{});
    defer std.testing.allocator.free(doc);

    try std.testing.expect(std.mem.indexOf(u8, doc, "# Schema Data Dictionary") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "## Entity: `User`") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "| `email` | `string` |") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "| `password` | `string` |") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "### Edges (Relationships)") != null);
}

test "Markdown data dictionary labels M2O and M2M relations accurately" {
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
    const doc = try toMarkdownDoc(std.testing.allocator, graph.types, .{});
    defer std.testing.allocator.free(doc);

    try std.testing.expect(std.mem.indexOf(u8, doc, "| `books` | `Book` | One-to-Many |") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "| `author` | `Author` | Many-to-One |") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "| `tags` | `Tag` | Many-to-Many |") != null);
}

test "Markdown data dictionary handles 64-table graph without exceeding eval branch quota" {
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

    const doc = try toMarkdownDoc(std.testing.allocator, infos, .{});
    defer std.testing.allocator.free(doc);

    try std.testing.expect(std.mem.indexOf(u8, doc, "## Entity: `Entity0`") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "## Entity: `Entity63`") != null);
}
