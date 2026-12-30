//! Export a machine-readable JSON schema snapshot for one comptime graph.
//!
//!   zig build export-schema > schema.json
//!
//! The demo graph is `examples/start/schema.zig`. To snapshot your own graph,
//! copy this file and swap the `buildGraph(&.{…})` argument; the JSON lists
//! logical field names, physical `column_name`s, per-dialect SQL types, edges,
//! indexes and views — everything an AI needs to write correct SQL without
//! guessing column spellings.
//!
//! `zent.graph.doc_exporter.toJsonDoc` is itself exported by the library, so
//! consumers can call it from their own build tool or test harness.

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

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const doc = try zent.graph.doc_exporter.toJsonDoc(gpa, infos);
    defer gpa.free(doc);

    var buffer: [8 * 1024]u8 = undefined;
    var file = std.Io.File.stdout().writer(init.io, &buffer);
    const stdout = &file.interface;
    try stdout.writeAll(doc);
    try stdout.writeByte('\n');
    try stdout.flush();
}
