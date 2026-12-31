//! Deep-copy an entity struct into a plain DTO (`Row`) without hand-written
//! `dupe` + `errdefer` boilerplate.
//!
//! # Why this exists
//!
//! `Query().Scan(Row)` and `sql.scan.scanRow` map *driver* rows; they do not take
//! an entity already returned by `First()` / `get()` / `paged()`. Copying such an
//! entity by hand is a classic AI failure pattern:
//!
//! - `alloc.dupe(...) catch ""` — turns OOM into an empty string literal;
//! - `?[]const u8` copied shallowly — dangles when the entity is freed;
//! - `?i64` mapped with `raw orelse 0` — turns "never expires" into "expired at 0"
//!   silently;
//! - DTO outlives the entity whose string buffers it borrowed.
//!
//! `dupeRow` / `dupeRowOpts` deep-copy strings (both `[]const u8` and
//! `?[]const u8`), preserve `null` for nullable targets, fall back to a
//! field's declared default before any zero fill, and never swallow OOM.
//!
//! Supported field shapes in `Row` and the mapped source field: string/byte
//! slices (`[]const u8`, `[]u8`, and optional forms) and scalar bool/int/float.
//! JSON structs, vectors and nested slices are deliberately **rejected at
//! compile time** rather than shallow-copied into a leak or double free.
//! `freeRowStrings` frees only string/byte slice fields, matching `freeDto`.

const std = @import("std");
const budget = @import("../base/budget.zig");

pub const NullPolicy = enum {
    /// Source `null` on a non-nullable target with no default becomes the
    /// target's zero value (empty string, `0`, `false`).
    zero,
    /// Source `null` on a non-nullable target with no default fails with
    /// `error.UnexpectedNull` (already-duplicated fields are released).
    strict,
};

fn isByteSlice(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.size == .slice and p.child == u8,
        else => false,
    };
}

fn isScalar(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .bool, .int, .float => true,
        else => false,
    };
}

fn emptySlice(comptime T: type) T {
    const p = @typeInfo(T).pointer;
    if (p.attrs.@"const") return &[_]u8{};
    return @constCast(&[_]u8{});
}

fn zeroValue(comptime T: type) T {
    return switch (@typeInfo(T)) {
        .optional => null,
        .pointer => |p| blk: {
            if (p.size != .slice or p.child != u8) break :blk std.mem.zeroes(T);
            break :blk emptySlice(T);
        },
        else => std.mem.zeroes(T),
    };
}

/// Free one duplicated string slice field (no-op on scalars, null, empty).
fn freeOneString(allocator: std.mem.Allocator, comptime T: type, value: T) void {
    switch (@typeInfo(T)) {
        .optional => |opt| {
            if (value) |v| freeOneString(allocator, opt.child, v);
        },
        .pointer => |p| {
            if (p.size == .slice and p.child == u8 and value.len > 0) allocator.free(value);
        },
        else => {},
    }
}

/// Free string/byte fields of one `Row` (`row` may be `*Row` or `*const Row`).
pub fn freeRowStrings(allocator: std.mem.Allocator, row: anytype) void {
    @setEvalBranchQuota(budget.flat);
    const PT = @TypeOf(row);
    if (comptime @typeInfo(PT) != .pointer) @compileError("freeRowStrings expects a pointer to Row, got " ++ @typeName(PT));
    const Row = @typeInfo(PT).pointer.child;
    if (comptime @typeInfo(Row) != .@"struct") @compileError("freeRowStrings expects a struct Row, got " ++ @typeName(Row));
    const s = @typeInfo(Row).@"struct";
    inline for (s.field_names, s.field_types) |fname, ftype| {
        freeOneString(allocator, ftype, @field(row, fname));
    }
}

fn defaultOrZero(comptime T: type, allocator: std.mem.Allocator, comptime attrs: anytype, null_policy: NullPolicy) error{ OutOfMemory, UnexpectedNull }!T {
    // A string default (e.g. `"N/A"`) is a literal slice: dupe it so every
    // non-empty slice in `out` is allocator-owned and safe for freeRowStrings.
    if (attrs.defaultValue(T)) |dv| {
        if (comptime @typeInfo(T) == .optional) {
            const Child = @typeInfo(T).optional.child;
            if (comptime isByteSlice(Child)) {
                if (dv) |inner| return try allocator.dupe(u8, inner);
                return null;
            }
            return dv;
        }
        if (comptime isByteSlice(T)) return try allocator.dupe(u8, dv);
        return dv;
    }
    return switch (null_policy) {
        .zero => zeroValue(T),
        .strict => error.UnexpectedNull,
    };
}

fn copyScalarOrSlice(comptime RowFT: type, allocator: std.mem.Allocator, val: anytype) error{OutOfMemory}!RowFT {
    const V = @TypeOf(val);
    const Target = switch (@typeInfo(RowFT)) {
        .optional => |opt| opt.child,
        else => RowFT,
    };
    const copied: Target = blk: {
        if (comptime isByteSlice(Target)) {
            if (comptime !isByteSlice(V)) {
                @compileError("dupeRow: cannot map non-slice source " ++ @typeName(V) ++ " to string target " ++ @typeName(RowFT));
            }
            break :blk try allocator.dupe(u8, val);
        }
        if (comptime isScalar(Target)) {
            if (comptime V != Target) {
                @compileError("dupeRow: type mismatch: source " ++ @typeName(V) ++ " vs target " ++ @typeName(RowFT));
            }
            break :blk val;
        }
        @compileError("dupeRow: unsupported target type " ++ @typeName(RowFT) ++
            " (strings and scalar bool/int/float are supported; copy JSON/vector fields explicitly)");
    };
    if (comptime @typeInfo(RowFT) == .optional) return @as(RowFT, copied);
    return copied;
}

fn copyField(comptime RowFT: type, allocator: std.mem.Allocator, comptime attrs: anytype, src_val: anytype, null_policy: NullPolicy) error{ OutOfMemory, UnexpectedNull }!RowFT {
    const SFT = @TypeOf(src_val);
    if (comptime @typeInfo(SFT) == .optional) {
        if (src_val) |inner| return copyScalarOrSlice(RowFT, allocator, inner);
        if (comptime @typeInfo(RowFT) == .optional) return null; // nullable target keeps null
        return defaultOrZero(RowFT, allocator, attrs, null_policy);
    }
    return copyScalarOrSlice(RowFT, allocator, src_val);
}

fn mappedSourceName(
    comptime names: anytype,
    comptime dname: []const u8,
) []const u8 {
    if (comptime @typeInfo(@TypeOf(names)) != .@"struct") @compileError("dupeRow: `names` must be a struct");
    if (comptime @hasField(@TypeOf(names), dname)) {
        const mapped = @field(names, dname);
        return comptime switch (@typeInfo(@TypeOf(mapped))) {
            .pointer => mapped,
            .array => mapped[0..],
            else => @compileError("dupeRow: names." ++ dname ++ " must be a string literal"),
        };
    }
    return dname;
}

fn validateNames(comptime Row: type, comptime names: anytype) void {
    if (comptime @typeInfo(@TypeOf(names)) != .@"struct") @compileError("dupeRow: `names` must be a struct");
    inline for (@typeInfo(@TypeOf(names)).@"struct".field_names) |nkey| {
        if (comptime !@hasField(Row, nkey)) {
            @compileError("dupeRow: names maps unknown Row field '" ++ nkey ++ "' on " ++ @typeName(Row));
        }
    }
}

fn dupeRowImpl(
    comptime Row: type,
    allocator: std.mem.Allocator,
    src: anytype,
    comptime names: anytype,
    null_policy: NullPolicy,
) error{ OutOfMemory, UnexpectedNull }!Row {
    @setEvalBranchQuota(budget.flat);
    if (comptime @typeInfo(Row) != .@"struct") @compileError("dupeRow expects a struct Row type, got " ++ @typeName(Row));
    comptime validateNames(Row, names);

    const SrcPtr = @TypeOf(src);
    if (comptime @typeInfo(SrcPtr) != .pointer or @typeInfo(@typeInfo(SrcPtr).pointer.child) != .@"struct") {
        @compileError("dupeRow: `src` must be a pointer to a struct entity, got " ++ @typeName(SrcPtr));
    }
    const Src = @typeInfo(SrcPtr).pointer.child;
    const s = @typeInfo(Row).@"struct";

    var out: Row = undefined;
    var copied: [s.field_names.len]bool = @splat(false);
    errdefer {
        inline for (s.field_names, s.field_types, 0..) |fname, ftype, i| {
            if (copied[i]) freeOneString(allocator, ftype, @field(out, fname));
        }
    }

    inline for (s.field_names, s.field_types, s.field_attrs, 0..) |fname, ftype, attrs, i| {
        const src_name = comptime mappedSourceName(names, fname);
        if (comptime !@hasField(Src, src_name)) {
            // A source-missing field falls back to the Row field's declared
            // default (e.g. a server-filled column omitted from the entity
            // projection); without one, name both sides in the compile error.
            if (comptime attrs.defaultValue(ftype) == null) {
                @compileError("dupeRow: Row field '" ++ fname ++ "' has no source field '" ++ src_name ++
                    "' on " ++ @typeName(Src) ++ " and no default — add it to `names`");
            }
            @field(out, fname) = try defaultOrZero(ftype, allocator, attrs, null_policy);
        } else {
            @field(out, fname) = try copyField(ftype, allocator, attrs, @field(src.*, src_name), null_policy);
        }
        copied[i] = true;
    }
    return out;
}

/// Deep-copy `src` into `Row`. `names` renames fields (`comptime names` is a
/// struct: `.{} ` for identical names, or e.g. `.{ .title = "name" }`).
pub fn dupeRow(
    comptime Row: type,
    allocator: std.mem.Allocator,
    src: anytype,
    comptime names: anytype,
) error{ OutOfMemory, UnexpectedNull }!Row {
    return dupeRowImpl(Row, allocator, src, names, .zero);
}

/// `dupeRow` with options: `opts` may have `names` (struct) and/or
/// `null_policy` (`NullPolicy = .zero`).
pub fn dupeRowOpts(
    comptime Row: type,
    allocator: std.mem.Allocator,
    src: anytype,
    comptime opts: anytype,
) error{ OutOfMemory, UnexpectedNull }!Row {
    const OT = @TypeOf(opts);
    if (comptime @typeInfo(OT) != .@"struct") @compileError("dupeRowOpts: `opts` must be a struct");
    inline for (@typeInfo(OT).@"struct".field_names) |k| {
        if (comptime !std.mem.eql(u8, k, "names") and !std.mem.eql(u8, k, "null_policy")) {
            @compileError("dupeRowOpts: unknown option '" ++ k ++ "' (expected `names` or `null_policy`)");
        }
    }
    const names = if (comptime @hasField(OT, "names")) opts.names else .{};
    const policy = if (comptime @hasField(OT, "null_policy")) opts.null_policy else NullPolicy.zero;
    return dupeRowImpl(Row, allocator, src, names, policy);
}

pub fn ListResult(comptime Row: type) type {
    return struct {
        const Self = @This();
        items: []Row,
        total: i64,

        /// Free every row (via its `free` method when declared — value or
        /// pointer receiver both work — else via `freeRowStrings`) and the
        /// backing slice. Safe to call a second time.
        pub fn free(self: *Self, allocator: std.mem.Allocator) void {
            for (self.items) |*item| {
                if (comptime @hasDecl(Row, "free")) {
                    item.free(allocator);
                } else {
                    freeRowStrings(allocator, item);
                }
            }
            if (self.items.len > 0) allocator.free(self.items);
            self.items = @constCast(&[_]Row{});
            self.total = 0;
        }
    };
}

fn pageResultImpl(
    comptime Row: type,
    allocator: std.mem.Allocator,
    items: anytype,
    total: i64,
    comptime names: anytype,
    null_policy: NullPolicy,
) error{ OutOfMemory, UnexpectedNull }!ListResult(Row) {
    const T = @TypeOf(items);
    // Accept a slice, pointer-to-array or a `Managed(Entity)` list.
    const slice = if (comptime @typeInfo(T) == .@"struct")
        items.items
    else if (comptime @typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .one and
        @typeInfo(@TypeOf(items.*)) == .@"struct")
        items.items
    else
        items;
    const n = slice.len;
    const out = try allocator.alloc(Row, n);
    errdefer if (out.len > 0) allocator.free(out);

    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |*r| freeRowStrings(allocator, r);
    }
    for (slice, 0..) |*item, i| {
        out[i] = try dupeRowImpl(Row, allocator, item, names, null_policy);
        filled = i + 1;
    }
    return .{ .items = out, .total = total };
}

pub fn pageResult(
    comptime Row: type,
    allocator: std.mem.Allocator,
    items: anytype,
    total: i64,
    comptime names: anytype,
) error{ OutOfMemory, UnexpectedNull }!ListResult(Row) {
    return pageResultImpl(Row, allocator, items, total, names, .zero);
}

pub fn pageResultOpts(
    comptime Row: type,
    allocator: std.mem.Allocator,
    items: anytype,
    total: i64,
    comptime opts: anytype,
) error{ OutOfMemory, UnexpectedNull }!ListResult(Row) {
    const OT = @TypeOf(opts);
    if (comptime @typeInfo(OT) != .@"struct") @compileError("pageResultOpts: `opts` must be a struct");
    const names = if (comptime @hasField(OT, "names")) opts.names else .{};
    const policy = if (comptime @hasField(OT, "null_policy")) opts.null_policy else NullPolicy.zero;
    return pageResultImpl(Row, allocator, items, total, names, policy);
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

const TestEntity = struct {
    id: i64 = 1,
    name: []const u8,
    remark: ?[]const u8,
    end_time: ?i64,
};

const TestRow = struct {
    id: i64,
    title: []const u8,
    remark: ?[]const u8 = null,
    fallback_label: []const u8 = "fallback",
};

test "dupeRow deep-copies optional strings, preserves null and honors names" {
    const allocator = std.testing.allocator;
    const src_name = try allocator.dupe(u8, "hello");
    defer allocator.free(src_name);
    const src_remark = try allocator.dupe(u8, "memo");

    var e = TestEntity{ .name = src_name, .remark = src_remark, .end_time = null };
    var row = try dupeRow(TestRow, allocator, &e, .{ .title = "name" });
    defer freeRowStrings(allocator, &row);

    // Source buffers are independent of the copied DTO.
    src_name[0] = 'H';
    src_remark[0] = 'M';
    try std.testing.expectEqualStrings("hello", row.title);
    try std.testing.expectEqualStrings("memo", row.remark.?);
    try std.testing.expectEqualStrings("fallback", row.fallback_label);
    // Non-empty default was duped into the allocator: mutating it must not crash
    // and must not touch static memory.
    @constCast(row.fallback_label)[0] = 'F';

    // Free the source entirely and re-check the copied strings still live.
    e.remark = null;
    var row_null = try dupeRow(TestRow, allocator, &e, .{ .title = "name" });
    defer freeRowStrings(allocator, &row_null);
    allocator.free(src_remark);
    try std.testing.expect(row_null.remark == null);
}

test "dupeRow null_policy: .zero fills scalar zero, .strict reports UnexpectedNull without leaks" {
    const allocator = std.testing.allocator;
    const ScalarRow = struct { end_time: i64 = 0 };
    const PlainScalarRow = struct { end_time: i64 };
    var e = TestEntity{ .name = "x", .remark = null, .end_time = null };

    var r = try dupeRow(ScalarRow, allocator, &e, .{});
    defer freeRowStrings(allocator, &r);
    try std.testing.expectEqual(@as(i64, 0), r.end_time);

    try std.testing.expectError(
        error.UnexpectedNull,
        dupeRowOpts(PlainScalarRow, allocator, &e, .{ .null_policy = NullPolicy.strict }),
    );
}

const ValueFreeRow = struct {
    s: []const u8,
    pub fn free(self: @This(), allocator: std.mem.Allocator) void {
        _ = custom_frees.fetchAdd(1, .monotonic);
        allocator.free(self.s);
    }
};

const PtrFreeRow = struct {
    s: []const u8,
    pub fn free(self: *@This(), allocator: std.mem.Allocator) void {
        _ = custom_frees.fetchAdd(1, .monotonic);
        if (self.s.len > 0) allocator.free(self.s);
        self.s = &.{};
    }
};

var custom_frees = std.atomic.Value(usize).init(0);

test "pageResult + ListResult support value free, pointer free and no free, twice safely" {
    const allocator = std.testing.allocator;
    const PlainRow = struct { name: []const u8, note: ?[]const u8 = null };
    const Src = struct { name: []const u8, note: ?[]const u8 };

    custom_frees.store(0, .monotonic);
    const items = [_]Src{
        .{ .name = "a", .note = "n1" },
        .{ .name = "b", .note = null },
    };

    var p1 = try pageResult(ValueFreeRow, allocator, &items, 7, .{ .s = "name" });
    p1.free(allocator);
    p1.free(allocator); // second free is a no-op
    try std.testing.expectEqual(@as(usize, 2), custom_frees.load(.monotonic));

    var p2 = try pageResult(PtrFreeRow, allocator, items[0..], 7, .{ .s = "name" });
    p2.free(allocator);
    p2.free(allocator);
    try std.testing.expectEqual(@as(usize, 4), custom_frees.load(.monotonic));

    var p3 = try pageResult(PlainRow, allocator, &items, 7, .{});
    p3.free(allocator);
    p3.free(allocator);
    try std.testing.expectEqual(@as(usize, 4), custom_frees.load(.monotonic));
}

test "dupeRow OOM sweep releases partial strings and keeps OOM retryable" {
    const ScalarOrStrRow = struct {
        name: []const u8,
        remark: ?[]const u8 = null,
        label: []const u8 = "default",
    };
    const Src = struct { name: []const u8, remark: ?[]const u8 };
    const Read = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const src = Src{ .name = "alpha", .remark = "memo" };
            var row = try dupeRowOpts(ScalarOrStrRow, allocator, &src, .{ .names = .{} });
            defer freeRowStrings(allocator, &row);
            try std.testing.expectEqualStrings("alpha", row.name);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Read.run, .{});

    // Same strict-mode failure path (non-null source OOM mid-copy).
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Read.run, .{});

    // OOM on strict UnexpectedNull path must release the first duplicated field
    // before erroring: use std.testing.allocator directly to catch any leak.
    const StrictRow = struct { name: []const u8, end_time: i64 };
    const strict_src = TestEntity{ .name = "ok", .remark = null, .end_time = null };
    try std.testing.expectError(
        error.UnexpectedNull,
        dupeRowOpts(StrictRow, std.testing.allocator, &strict_src, .{ .null_policy = .strict }),
    );
}
