//! Export a machine-readable JSON schema snapshot for one comptime graph.
//!
//!   zig build export-schema                            # full JSON (all tables)
//!   zig build export-schema -- --search order          # matching table names (1 line each)
//!   zig build export-schema -- --table orders          # compact field JSON for one/more tables
//!   zig build export-schema -- --table orders --table users
//!
//! The demo graph is `examples/start/schema.zig`. To snapshot your own graph,
//! swap the `buildGraph(&.{…})` list. To use your own graph without editing
//! this file, call `zent.graph.doc_exporter.toJsonDocFiltered` or
//! `toCompactTablesJson` from your own tool/test.
//!
//! For AI agents: prefer `--search` then `--table` over reading a full
//! multi-hundred-KB schema.json — single-table output is ~1–3 KB instead of
//! tens of thousands of tokens.

const std = @import("std");
const zent = @import("zent");
const start_schema = @import("start_schema");

const buildGraph = zent.codegen.graph.buildGraph;

const graph = buildGraph(&.{
    start_schema.User,
    start_schema.Car,
    start_schema.Group,
    start_schema.ActiveUserView,
    start_schema.UserGroup,
});
const infos = graph.types;

fn usage(out: *std.Io.Writer) !void {
    try out.writeAll(
        \\export_schema — machine-readable schema snapshot for AI/tooling
        \\  (no flags)               Full JSON snapshot of the whole graph
        \\  --table <name>           Compact field JSON for matching tables (repeatable;
        \\                           matches logical entity name or physical table_name)
        \\  --search <substr>        Print matching table names only (case-insensitive)
        \\  -h, --help               Show this help
        \\
    );
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var tables: std.ArrayListUnmanaged([]const u8) = .empty;
    defer tables.deinit(gpa);
    var search: ?[]const u8 = null;
    var help = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            help = true;
            break;
        } else if (std.mem.eql(u8, arg, "--table")) {
            if (i + 1 >= args.len) return error.MissingTableName;
            i += 1;
            try tables.append(gpa, args[i]);
        } else if (std.mem.eql(u8, arg, "--search")) {
            if (i + 1 >= args.len) return error.MissingSearchString;
            i += 1;
            search = args[i];
        } else {
            return error.UnknownArgument;
        }
    }

    var stdout_buf: [8 * 1024]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(init.io, &stdout_buf);
    const stdout = &stdout_file.interface;

    if (help) {
        try usage(stdout);
        try stdout.flush();
        return;
    }

    if (tables.items.len == 0 and search == null) {
        const doc = try zent.graph.doc_exporter.toJsonDoc(gpa, infos);
        defer gpa.free(doc);
        try stdout.writeAll(doc);
        try stdout.writeByte('\n');
        try stdout.flush();
        return;
    }

    const filter = zent.graph.doc_exporter.JsonFilter{ .tables = tables.items, .search = search };
    if (tables.items.len > 0) {
        const compact = try zent.graph.doc_exporter.toCompactTablesJson(gpa, infos, filter);
        defer gpa.free(compact);
        try stdout.writeAll(compact);
        try stdout.writeByte('\n');
    } else if (search) |s| {
        // Table-name discovery mode: `table_name` (and logical name when different).
        // One line per table — minimal tokens before a follow-up `--table` call.
        for (infos) |info| {
            if (!containsIgnoreCase(info.name, s) and !containsIgnoreCase(info.table_name, s)) continue;
            try stdout.print("{s}", .{info.table_name});
            if (!std.mem.eql(u8, info.table_name, info.name)) {
                try stdout.print(" ({s})", .{info.name});
            }
            try stdout.writeByte('\n');
        }
    }
    try stdout.flush();
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}
