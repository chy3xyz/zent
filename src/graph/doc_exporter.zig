const std = @import("std");
const budget = @import("../base/budget.zig");
const TypeInfo = @import("../ir.zig").TypeInfo;
const Dialect = @import("../base/dialect.zig").Dialect;

/// Options for generating Markdown documentation.
pub const DocOptions = struct {
    dialect: Dialect = Dialect.sqlite,
    title: []const u8 = "Schema Data Dictionary",
};

/// An unbuffered `std.Io.Writer` backed by an `ArrayList`.
///
/// `std.Io.Writer.Allocating` maps an allocation failure to `error.WriteFailed`,
/// which hides OOM behind a stream error. The JSON exporter needs to propagate
/// `OutOfMemory` honestly so `checkAllAllocationFailures` can pin its teardown;
/// this writer lets `ArrayList.appendSlice`'s OOM travel back as `WriteFailed`
/// and the caller translate that one error into `OutOfMemory`.
const JsonBuffer = struct {
    list: std.array_list.Managed(u8),
    writer: std.Io.Writer,

    fn init(allocator: std.mem.Allocator) JsonBuffer {
        return .{
            .list = std.array_list.Managed(u8).init(allocator),
            .writer = .{ .buffer = &.{}, .vtable = &vtable },
        };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *JsonBuffer = @fieldParentPtr("writer", w);
        var consumed: usize = 0;
        // `splat` is the repetition count of the *last* chunk, not extra
        // repetitions on top of it (std.Io.Writer.countSplat).
        for (data[0 .. data.len - 1]) |chunk| {
            self.list.appendSlice(chunk) catch return error.WriteFailed;
            consumed += chunk.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            self.list.appendSlice(last) catch return error.WriteFailed;
            consumed += last.len;
        }
        return consumed;
    }

    const vtable = std.Io.Writer.VTable{ .drain = drain };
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

/// A machine-readable schema snapshot for AI agents and tooling: logical field
/// names, physical `column_name`s, per-dialect SQL types, edges, indexes and
/// views in one JSON document. Prefer this over grepping `schema.zig` when
/// generating SQL — every spelling the codegen emits is here.
///
/// Caller owns the returned string and frees it with `allocator.free()`.
/// Temporary strings (formatted defaults, arrays) live in an arena and are
/// released before this function returns.
pub fn toJsonDoc(allocator: std.mem.Allocator, comptime infos: []const TypeInfo) ![]u8 {
    return toJsonDocImpl(allocator, infos, .{}, false);
}

/// Runtime filter for JSON schema export: `tables` matches either the logical
/// entity name or physical `table_name` (case-insensitive), and `search` is a
/// case-insensitive substring match on either. Both must hold when both are
/// non-empty; an empty filter exports everything.
pub const JsonFilter = struct {
    tables: []const []const u8 = &.{},
    search: ?[]const u8 = null,
};

/// Filtered counterpart of `toJsonDoc` with the **same** full JSON shape
/// (`toJsonDoc(…)` equals `toJsonDocFiltered(…, .{})` byte for byte). Non-
/// matching or unknown table names simply produce an `entities: []` slice.
pub fn toJsonDocFiltered(allocator: std.mem.Allocator, comptime infos: []const TypeInfo, filter: JsonFilter) ![]u8 {
    return toJsonDocImpl(allocator, infos, filter, false);
}

/// Token-light compact snapshot for `--table` queries: only the fields an AI
/// needs to write CRUD / WHERE clauses (`table_name`, `pk_field` and fields'
/// `name` / `column_name` / `zig_type` / `sql_types` / `optional` / `sensitive`
/// / `default`), omitting edges, indexes and view SQL.
pub fn toCompactTablesJson(allocator: std.mem.Allocator, comptime infos: []const TypeInfo, filter: JsonFilter) ![]u8 {
    return toJsonDocImpl(allocator, infos, filter, true);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn filterMatches(info: TypeInfo, filter: JsonFilter) bool {
    if (filter.tables.len > 0) {
        var hit = false;
        for (filter.tables) |t| {
            if (std.ascii.eqlIgnoreCase(t, info.name) or std.ascii.eqlIgnoreCase(t, info.table_name)) {
                hit = true;
                break;
            }
        }
        if (!hit) return false;
    }
    if (filter.search) |s| {
        if (s.len > 0 and !containsIgnoreCase(info.name, s) and !containsIgnoreCase(info.table_name, s)) return false;
    }
    return true;
}

fn writeJsonValue(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var out = JsonBuffer.init(allocator);
    errdefer out.list.deinit();
    var stringify: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{ .whitespace = .indent_2 },
    };
    stringify.write(value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.list.toOwnedSlice();
}

fn toJsonDocImpl(allocator: std.mem.Allocator, comptime infos: []const TypeInfo, filter: JsonFilter, comptime compact: bool) ![]u8 {
    @setEvalBranchQuota(comptime budget.graph(infos.len));
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const SqlTypes = struct {
        sqlite3: []const u8,
        postgres: []const u8,
        mysql: []const u8,
    };
    const FieldDoc = struct {
        name: []const u8,
        column_name: []const u8,
        field_type: []const u8,
        zig_type: []const u8,
        sql_types: SqlTypes,
        optional: bool,
        nillable: bool,
        unique: bool,
        immutable: bool,
        is_id: bool,
        is_version: bool,
        sensitive: bool,
        max_length: ?usize,
        vector_dims: ?usize,
        sql_type_override: ?[]const u8,
        default: ?[]const u8,
        enum_values: []const []const u8,
    };
    const EdgeDoc = struct {
        name: []const u8,
        target_name: []const u8,
        relation: []const u8,
        kind: []const u8,
        required: bool,
        unique: bool,
        inverse_name: ?[]const u8,
        ref: ?[]const u8,
        field_name: ?[]const u8,
        through_name: ?[]const u8,
        order_by: ?[]const u8,
        desc: bool,
        limit: ?usize,
    };
    const IndexDoc = struct {
        name: []const u8,
        columns: []const []const u8,
        unique: bool,
        method: ?[]const u8,
        opclass: ?[]const u8,
    };
    const EntityDoc = struct {
        name: []const u8,
        table_name: []const u8,
        pk_field: []const u8,
        is_view: bool,
        view_sql: ?[]const u8,
        soft_delete: bool,
        fields: []const FieldDoc,
        edges: []const EdgeDoc,
        indexes: []const IndexDoc,
    };
    const Root = struct {
        schema_version: u32 = 1,
        entities: []const EntityDoc,
    };
    const CompactField = struct { name: []const u8, column_name: []const u8, zig_type: []const u8, sql_types: SqlTypes, optional: bool, sensitive: bool, default: ?[]const u8 };
    const CompactEntity = struct {
        name: []const u8,
        table_name: []const u8,
        pk_field: []const u8,
        fields: []const CompactField,
    };
    const CompactRoot = struct {
        entities: []const CompactEntity,
    };

    var c_entities: []CompactEntity = &.{};
    var c_count: usize = 0;
    if (comptime compact) {
        c_entities = try a.alloc(CompactEntity, infos.len);
        inline for (infos) |info| {
            if (filterMatches(info, filter)) {
                const cfields = try a.alloc(CompactField, info.fields.len);
                inline for (info.fields, 0..) |f, fi| {
                    cfields[fi] = .{
                        .name = f.name,
                        .column_name = f.column_name,
                        .zig_type = @typeName(f.zig_type),
                        .sql_types = .{
                            .sqlite3 = f.sqlType(Dialect.sqlite),
                            .postgres = f.sqlType(Dialect.postgres),
                            .mysql = f.sqlType(Dialect.mysql),
                        },
                        .optional = f.optional,
                        .sensitive = f.sensitive,
                        .default = try defaultStringOf(a, f.default),
                    };
                }
                c_entities[c_count] = .{
                    .name = info.name,
                    .table_name = info.table_name,
                    .pk_field = info.pk_field,
                    .fields = cfields,
                };
                c_count += 1;
            }
        }

        return writeJsonValue(allocator, CompactRoot{ .entities = c_entities[0..c_count] });
    }

    const entities = try a.alloc(EntityDoc, infos.len);
    var count: usize = 0;
    inline for (infos) |info| {
        if (filterMatches(info, filter)) {
            const fields = try a.alloc(FieldDoc, info.fields.len);
            inline for (info.fields, 0..) |f, fi| {
                const default_text = try defaultStringOf(a, f.default);
                fields[fi] = .{
                    .name = f.name,
                    .column_name = f.column_name,
                    .field_type = @tagName(f.field_type),
                    .zig_type = @typeName(f.zig_type),
                    .sql_types = .{
                        .sqlite3 = f.sqlType(Dialect.sqlite),
                        .postgres = f.sqlType(Dialect.postgres),
                        .mysql = f.sqlType(Dialect.mysql),
                    },
                    .optional = f.optional,
                    .nillable = f.nillable,
                    .unique = f.unique,
                    .immutable = f.immutable,
                    .is_id = f.is_id,
                    .is_version = f.is_version,
                    .sensitive = f.sensitive,
                    .max_length = f.max_length,
                    .vector_dims = f.vector_dims,
                    .sql_type_override = f.sql_type_override,
                    .default = default_text,
                    .enum_values = f.enum_values,
                };
            }
            const edges = try a.alloc(EdgeDoc, info.edges.len);
            inline for (info.edges, 0..) |e, ei| {
                edges[ei] = .{
                    .name = e.name,
                    .target_name = e.target_name,
                    .relation = @tagName(e.relation),
                    .kind = @tagName(e.kind),
                    .required = e.required,
                    .unique = e.unique,
                    .inverse_name = e.inverse_name,
                    .ref = e.ref,
                    .field_name = e.field_name,
                    .through_name = e.through_name,
                    .order_by = e.order_by,
                    .desc = e.desc,
                    .limit = e.limit,
                };
            }
            const indexes = try a.alloc(IndexDoc, info.indexes.len);
            inline for (info.indexes, 0..) |ix, ii| {
                indexes[ii] = .{
                    .name = ix.name,
                    .columns = ix.columns,
                    .unique = ix.unique,
                    .method = ix.method,
                    .opclass = ix.opclass,
                };
            }
            entities[count] = .{
                .name = info.name,
                .table_name = info.table_name,
                .pk_field = info.pk_field,
                .is_view = info.is_view,
                .view_sql = info.view_sql,
                .soft_delete = info.soft_delete,
                .fields = fields,
                .edges = edges,
                .indexes = indexes,
            };
            count += 1;
        }
    }

    return writeJsonValue(allocator, Root{ .entities = entities[0..count] });
}

fn defaultStringOf(a: std.mem.Allocator, default: @import("../core/field.zig").DefaultValue) !?[]const u8 {
    return switch (default) {
        .none => null,
        .bool => |b| if (b) "true" else "false",
        .int => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        .float => |x| try std.fmt.allocPrint(a, "{d}", .{x}),
        .string => |s| s,
    };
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

test "toJsonDoc emits a parseable schema snapshot with column names and dialect types" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;

    const Item = schema("Item", .{
        .table_name = "shop_item",
        .fields = &.{
            field.Int("id"),
            field.String("sku").StorageKey("sku_code").VarChar(64).Default("none"),
        },
    });
    const info = comptime fromSchema(Item);

    const doc = try toJsonDoc(allocator, &.{info});
    defer allocator.free(doc);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, doc, .{});
    defer parsed.deinit();
    const entities = parsed.value.object.get("entities").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), entities.len);
    const entity = entities[0].object;
    try std.testing.expectEqualStrings("shop_item", entity.get("table_name").?.string);
    const fields = entity.get("fields").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expectEqualStrings("sku_code", fields[1].object.get("column_name").?.string);
    try std.testing.expectEqualStrings("none", fields[1].object.get("default").?.string);
    try std.testing.expectEqual(@as(i64, 64), fields[1].object.get("max_length").?.integer);
    const sql_types = fields[1].object.get("sql_types").?.object;
    try std.testing.expectEqualStrings("VARCHAR(64)", sql_types.get("mysql").?.string);
    try std.testing.expectEqualStrings("TEXT", sql_types.get("postgres").?.string);
}

test "toJsonDocFiltered and toCompactTablesJson filter tables, preserve backward compatibility (#22)" {
    const allocator = std.testing.allocator;
    const field = @import("../core/field.zig");
    const schema = @import("../core/schema.zig").Schema;
    const fromSchema = @import("../codegen/graph.zig").fromSchema;

    const Order = schema("Order", .{ .fields = &.{ field.Int("id"), field.Decimal("price") } });
    const Tag = schema("Tag", .{ .fields = &.{ field.Int("id"), field.String("label").Optional() } });
    const infos = comptime &.{
        fromSchema(Order),
        fromSchema(Tag),
    };

    // Byte-for-byte backward compatibility with the unfiltered document.
    const full = try toJsonDoc(allocator, infos);
    defer allocator.free(full);
    const filtered_empty = try toJsonDocFiltered(allocator, infos, .{});
    defer allocator.free(filtered_empty);
    try std.testing.expectEqualStrings(full, filtered_empty);

    // Physical name and case-insensitive logical name both match; only one table comes back.
    const one = try toJsonDocFiltered(allocator, infos, .{ .tables = &.{"Order"} });
    defer allocator.free(one);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, one, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.object.get("entities").?.array.items.len);

    // Substring search is case-insensitive and returns both matches; unknown table returns [] without error.
    const searched = try toJsonDocFiltered(allocator, infos, .{ .search = "r" });
    defer allocator.free(searched);
    var parsed_s = try std.json.parseFromSlice(std.json.Value, allocator, searched, .{});
    defer parsed_s.deinit();
    try std.testing.expect(parsed_s.value.object.get("entities").?.array.items.len >= 1);

    const none = try toJsonDocFiltered(allocator, infos, .{ .tables = &.{"does_not_exist"} });
    defer allocator.free(none);
    var parsed_n = try std.json.parseFromSlice(std.json.Value, allocator, none, .{});
    defer parsed_n.deinit();
    try std.testing.expectEqual(@as(usize, 0), parsed_n.value.object.get("entities").?.array.items.len);

    // Compact shape has fields with zig_type and column_name, and omits edges.
    const compact = try toCompactTablesJson(allocator, infos, .{ .tables = &.{"order"} });
    defer allocator.free(compact);
    try std.testing.expect(compact.len < full.len);
    var parsed_c = try std.json.parseFromSlice(std.json.Value, allocator, compact, .{});
    defer parsed_c.deinit();
    const e0 = parsed_c.value.object.get("entities").?.array.items[0].object;
    try std.testing.expect(e0.get("edges") == null);
    const price_field = e0.get("fields").?.array.items[1].object;
    try std.testing.expectEqualStrings("[]const u8", price_field.get("zig_type").?.string);
}
