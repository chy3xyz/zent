//! `gen_schema` — command line entry point for SQL -> Zig schema reverse generation.
//!
//! Build and run:
//!   zig build run-gen-schema                 (converts examples/gen_schema/sample.sql)
//!   zig-out/bin/gen_schema --help
//!   zig-out/bin/gen_schema schema.sql -o src/schemas.zig
//!   zig-out/bin/gen_schema --dsn sqlite:app.db -o src/schemas.zig

const std = @import("std");
const cli = @import("gen_schema_cli");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buffer: [8 * 1024]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    const stdout = &stdout_file.interface;

    var stderr_buffer: [4 * 1024]u8 = undefined;
    var stderr_file = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    const stderr = &stderr_file.interface;

    var code = cli.run(gpa, init.io, stdout, stderr, argv) catch |e| blk: {
        stderr.print("gen_schema: fatal error: {s}\n", .{@errorName(e)}) catch {};
        break :blk cli.exit_error;
    };

    stdout.flush() catch |e| {
        stderr.print("gen_schema: failed to flush stdout: {s}\n", .{@errorName(e)}) catch {};
        if (code == cli.exit_ok) code = cli.exit_error;
    };
    stderr.flush() catch {};
    if (code != cli.exit_ok) std.process.exit(code);
}
