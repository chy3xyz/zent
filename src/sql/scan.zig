const std = @import("std");
const field_mod = @import("../core/field.zig");
const budget = @import("../base/budget.zig");
const driver_mod = @import("driver.zig");
const Row = driver_mod.Row;
const Rows = driver_mod.Rows;
const Driver = driver_mod.Driver;
const Value = @import("../base/value.zig").Value;

/// Parse options for every JSON column this file scans.
///
/// `.alloc_always`, not the `.alloc_if_needed` default. The default leaves a
/// JSON string that needs no unescaping as a slice of the input text, and the
/// input text here is the driver's column buffer — memory the statement owns
/// and frees at `rows.deinit()`. The scanned value outlives the rows, so those
/// strings used to dangle and be silently overwritten by the next statement on
/// the same connection (found via `{"theme":"dark"}` reading back as bytes of
/// a later query's SQL text). Allocating unconditionally is what makes the
/// ownership statements around this file true: whoever the value was parsed
/// with owns every string in it.
const json_parse_options: std.json.ParseOptions = .{ .allocate = .alloc_always };

/// Scan a database row into a value of type T.
/// Supports primitives, optional primitives, and structs.
/// String slices are duplicated using the provided allocator.
///
/// For struct types, columns are assumed to be in declaration order
/// matching the SELECT projection — no name-based lookup is performed.
/// This eliminates O(n*m) string comparisons per row.
///
/// NOTE: bare scanRow has no access to the entity, so JSON struct fields
/// parsed here are allocated into `allocator` and are NOT freed by
/// deinitEntity. Entity scans must use `scanRowWithArena` (or the named/
/// offset variants), which routes JSON parsing into a per-entity arena that
/// deinitEntity frees — see src/codegen/query.zig.
pub fn scanRow(comptime T: type, allocator: std.mem.Allocator, row: Row) !T {
    return scanRowWithArena(T, allocator, row, null);
}

/// Like `scanRow`, but JSON struct fields are parsed into `json_arena` so a
/// single arena deinit releases them. Used by entity scans; the entity's
/// json_arena field is set to `json_arena` so deinitEntity can free it.
///
/// A result set narrower than the struct's data fields fails with
/// `error.ColumnCountMismatch` instead of reading past the end of the row.
pub fn scanRowWithArena(comptime T: type, allocator: std.mem.Allocator, row: Row, json_arena: ?*std.heap.ArenaAllocator) !T {
    // Per-field `inline for` + `scanColumn` type switches; a wide entity /
    // Scan DTO exceeds the default 1000 without this (innermost quota wins —
    // a caller's `@setEvalBranchQuota` cannot rescue a helper that sets none).
    @setEvalBranchQuota(budget.flat);
    const info = @typeInfo(T);
    switch (info) {
        .int, .float, .bool, .pointer, .optional, .@"enum", .@"union" => {
            try requireColumns(row, 0, 1);
            return try scanColumn(T, allocator, row, 0, json_arena);
        },
        .@"struct" => |s| {
            try requireColumns(row, 0, dataFieldCount(s));
            var value: T = undefined;
            var scanned: usize = 0;
            // A failure on the k-th field strands the k-1 fields the scanner has
            // already duplicated: the caller receives neither the value nor a
            // partial one, so releasing them is this frame's job. Asserted by
            // `checkAllAllocationFailures` in `src/test/allocation_failures_read.zig`.
            errdefer freeScannedFields(T, allocator, &value, scanned);
            var col_idx: usize = 0;
            inline for (s.field_names, s.field_types) |field_name, field_type| {
                if (comptime std.mem.eql(u8, field_name, "json_arena")) {
                    @field(value, field_name) = json_arena;
                } else if (comptime isSyntheticField(field_name)) {
                    @field(value, field_name) = .{};
                } else {
                    @field(value, field_name) = try scanColumn(field_type, allocator, row, col_idx, json_arena);
                    col_idx += 1;
                    scanned += 1;
                }
            }
            return value;
        },
        else => @compileError("Unsupported type for scanning: " ++ @typeName(T)),
    }
}

/// Like scanRow but resolves columns by name (Row.findColumnIndex), so a
/// partial projection (`QueryBuilder.Select`) scans only the selected
/// columns; unselected fields keep their zero value and must not be freed
/// (treat projected entities as read-only).
pub fn scanRowNamed(comptime T: type, allocator: std.mem.Allocator, row: Row) !T {
    return scanRowNamedWithArena(T, allocator, row, null);
}

/// Recursive safe zero/default initializer that handles `std.json.Value`,
/// non-optional slices, non-zero-based enums, and structs/arrays nesting them
/// without hitting `std.mem.zeroes` compile errors.
fn zeroValue(comptime F: type) F {
    @setEvalBranchQuota(budget.flat);
    if (comptime F == std.json.Value) return .null;
    return switch (@typeInfo(F)) {
        .optional => null,
        .pointer => |p| if (p.size == .slice) &.{} else std.mem.zeroes(F),
        .@"enum" => |e| blk: {
            if (comptime std.enums.fromInt(F, 0)) |zero_tag| break :blk zero_tag;
            if (comptime e.field_names.len > 0) break :blk @field(F, e.field_names[0]);
            break :blk std.mem.zeroes(F);
        },
        .@"struct" => |s| blk: {
            if (comptime s.layout != .auto) break :blk std.mem.zeroes(F);
            var out: F = undefined;
            inline for (s.field_names, s.field_types) |fname, ftype| {
                @field(out, fname) = zeroValue(ftype);
            }
            break :blk out;
        },
        .array => |a| @as(F, @splat(zeroValue(a.child))),
        else => std.mem.zeroes(F),
    };
}

/// Field-by-field zero-initialization. `std.mem.zeroes` rejects structs that
/// carry a `std.json.Value` field or a non-zero-based enum, so those delegate
/// to `zeroValue`. Used by entity scans and the create path.
pub fn zeroInit(comptime T: type) T {
    @setEvalBranchQuota(budget.flat);
    var value: T = undefined;
    const ei = @typeInfo(T).@"struct";
    inline for (ei.field_names, ei.field_types) |fname, ftype| {
        if (comptime isSyntheticField(fname) and !std.mem.eql(u8, fname, "json_arena")) {
            // `edges` / `select_values`: empty default. Do not `zeroes` a
            // slice field — that yields a null pointer with len 0.
            @field(value, fname) = .{};
        } else {
            @field(value, fname) = zeroValue(ftype);
        }
    }
    return value;
}

/// Like `zeroInit`, but a field carrying a declared Zig default keeps that
/// default instead of being zeroed. This is the "default value" the lenient
/// scanners fall back to, so a DTO can express what an absent column means
/// (`retries: u32 = 3`) without an explicit conversion step.
///
/// `std.json.Value` and non-zero-based enums delegate to `zeroValue`.
fn defaultInit(comptime T: type) T {
    @setEvalBranchQuota(budget.flat);
    var value: T = undefined;
    const ei = @typeInfo(T).@"struct";
    inline for (ei.field_names, ei.field_types, ei.field_attrs) |fname, ftype, attrs| {
        if (attrs.defaultValue(ftype)) |declared| {
            @field(value, fname) = declared;
        } else {
            @field(value, fname) = zeroValue(ftype);
        }
    }
    return value;
}

/// Scan a database row with the **NULL-is-absent** policy: a NULL column
/// leaves its struct field at the default value from `defaultInit` (declared
/// Zig default, else zero; `null` for optionals, `.null` for
/// `std.json.Value`) instead of failing with `error.TypeMismatch`.
///
/// Every other scanner here is strict, which is the right default for entity
/// reads — a NULL in a non-optional schema column means the row does not
/// match the schema. This variant exists for the other, equally common
/// contract: ad-hoc queries and DTOs whose columns are genuinely nullable
/// (`LEFT JOIN`ed lookups, aggregate outputs, PHP-style "absent means
/// default" tables). Without it, callers hand-roll a scanner to get that
/// behaviour.
///
/// Only the NULL policy differs: column mapping stays positional
/// (declaration order), and a NULL for an optional field still yields `null`.
/// Scalar `T` reads a single column and yields its zero value on NULL.
pub fn scanRowLenient(comptime T: type, allocator: std.mem.Allocator, row: Row) !T {
    return scanRowLenientWithArena(T, allocator, row, null);
}

/// Like `scanRowLenient`, but JSON struct fields are parsed into
/// `json_arena`, matching `scanRowWithArena`.
///
/// Three differences from `scanRowWithArena`, all of them the "absent value"
/// contract:
///  - a **NULL** column leaves the field at its default (see `defaultInit`);
///  - a **value that does not fit the field** (a DECIMAL column read into an
///    int field, say) does the same instead of failing with `TypeMismatch`;
///  - a string default is handed back **owned**, so the caller frees every
///    string field uniformly (a declared default like `"0.00"` is a comptime
///    literal, and freeing that would be an invalid free).
///
/// A **structural** mismatch is still an error: if the result set has fewer
/// columns than the struct has data fields the scan fails with
/// `error.ColumnCountMismatch`. Positional scanning would otherwise read past
/// the end of the row, and the drivers do not all bounds-check (`MySQL` and
/// `libpq` index a bind/null array directly). Keeping that check while
/// tolerating value mismatches is the point: wrong projection = error, absent
/// value = default.
///
/// Because value mismatches are tolerated, this scanner can mask a wrong
/// column mapping. Use the strict scanners for entity reads, where a mismatch
/// means the schema and the database disagree.
pub fn scanRowLenientWithArena(comptime T: type, allocator: std.mem.Allocator, row: Row, json_arena: ?*std.heap.ArenaAllocator) !T {
    @setEvalBranchQuota(budget.flat);
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |s| {
            try requireColumns(row, 0, dataFieldCount(s));
            var value: T = defaultInit(T);
            var scanned: usize = 0;
            // The fields below `scanned` have each been replaced by owned
            // memory — a duplicated value or an owned copy of the default
            // (`ownDefault`); a failure on the next one must not strand them.
            // The ones above it still hold `defaultInit`'s comptime literals,
            // which are deliberately not freed, and the counter is what keeps
            // the two apart (`freeScannedFields`).
            errdefer freeScannedFields(T, allocator, &value, scanned);
            var col_idx: usize = 0;
            inline for (s.field_names, s.field_types) |field_name, field_type| {
                if (comptime std.mem.eql(u8, field_name, "json_arena")) {
                    @field(value, field_name) = json_arena;
                } else if (comptime isSyntheticField(field_name)) {
                    @field(value, field_name) = .{};
                } else {
                    if (row.isNull(col_idx)) {
                        if (comptime @typeInfo(field_type) == .optional) {
                            @field(value, field_name) = null;
                        } else {
                            @field(value, field_name) = try ownDefault(field_type, allocator, @field(value, field_name));
                        }
                    } else {
                        // An ill-fitting value leaves the field at (an owned
                        // copy of) its default; anything else — OutOfMemory in
                        // particular — propagates.
                        @field(value, field_name) = scanColumn(field_type, allocator, row, col_idx, json_arena) catch |err|
                            if (err == error.TypeMismatch)
                                try ownDefault(field_type, allocator, @field(value, field_name))
                            else
                                return err;
                    }
                    col_idx += 1;
                    scanned += 1;
                }
            }
            return value;
        },
        else => {
            try requireColumns(row, 0, 1);
            if (row.isNull(0)) return zeroScalar(T);
            return scanColumn(T, allocator, row, 0, json_arena) catch |err|
                if (err == error.TypeMismatch) zeroScalar(T) else return err;
        },
    }
}

/// Zero/empty fallback for a lenient scalar scan (`NULL` or `TypeMismatch`).
/// Delegates to `zeroValue` so `std.json.Value`, slices, non-zero-based enums,
/// and nested structs all work without `std.mem.zeroes` errors.
fn zeroScalar(comptime T: type) T {
    return zeroValue(T);
}

/// Number of result-set columns a positional scan of `T` consumes: the struct
/// fields minus the synthetic ones (`edges`, `json_arena`, `select_values`).
fn dataFieldCount(comptime s: std.lang.Type.Struct) usize {
    @setEvalBranchQuota(budget.flat);
    var n: usize = 0;
    inline for (s.field_names) |fname| {
        if (comptime isSyntheticField(fname)) continue;
        n += 1;
    }
    return n;
}

/// `edges`, `json_arena` and `select_values` are injected by codegen rather
/// than read from a column, so they are not part of a positional scan and own
/// nothing that `freeDtoValue` releases.
pub fn isSyntheticField(comptime name: []const u8) bool {
    // Called once per field from every scan/free walk; without a quota the
    // monomorphised caller hits the default 1000 mid-`eql` (see the wide-struct
    // regression below).
    @setEvalBranchQuota(budget.flat);
    return std.mem.eql(u8, name, "edges") or std.mem.eql(u8, name, "json_arena") or std.mem.eql(u8, name, "select_values");
}

/// Release the fields a scan has already produced when a later one fails.
///
/// `scanned` is the number of **data** fields the scan has finished, so the walk
/// stops before the first field it never reached: that one is still `undefined`
/// in the strict scanners and still holds a comptime default — possibly a
/// literal, which must not be freed — in the lenient ones. Reading it at all
/// would be reading memory the scan never wrote.
///
/// Every field below `scanned` is owned by this frame, because the caller
/// received neither the value nor a partial one: the scanner either `dupe`d it
/// or handed back an owned copy of its default (`ownDefault`), which is exactly
/// what `freeDtoValue` releases. Fields the scan did *not* allocate — the
/// arena-held JSON documents — are skipped there, and the entity's arena owner
/// releases them.
///
/// The scan loop is a fixed, comptime-unrolled sequence, so a shared
/// `errdefer` plus a counter is the shape that fits: a set of per-iteration
/// `errdefer`s would be dropped at the end of each iteration and would not
/// cover a failure in a later one.
fn freeScannedFields(comptime T: type, allocator: std.mem.Allocator, value: *const T, scanned: usize) void {
    @setEvalBranchQuota(budget.flat);
    const s = @typeInfo(T).@"struct";
    var done: usize = 0;
    inline for (s.field_names, s.field_types) |field_name, field_type| {
        if (comptime isSyntheticField(field_name)) continue;
        if (done >= scanned) return;
        freeDtoValue(field_type, allocator, @field(value.*, field_name));
        done += 1;
    }
}

/// Reject a result set too narrow for a positional scan before any driver
/// `getInt`/`isNull` call. `index` is the first column the scan reads, so
/// `scanRowOffset` counts from its own offset; extra trailing columns are
/// allowed (`target.*` projections append a computed `__fk`).
inline fn requireColumns(row: Row, index: usize, need: usize) error{ColumnCountMismatch}!void {
    if (row.columnCount() < index + need) return error.ColumnCountMismatch;
}

/// Hand back a slice-shaped default as owned memory, so a lenient scan's caller
/// can free every slice field without knowing whether the scanner allocated it.
/// Empty slices are returned as-is: `std.mem.Allocator.free` treats a
/// zero-length slice as a no-op, so there is nothing to own.
///
/// Every slice child, not just `u8`, and a **shallow** copy — the exact mirror
/// of `freeDtoValue`, which frees every slice child shallowly. The two must
/// agree on which fields are owned, and on `field.Vector`'s `[]const f32` they
/// did not: `freeDtoValue` would have released a caller's literal while
/// `ownDefault` had handed it back unchanged.
/// True for slice types that `scanColumn` allocates directly on the backing
/// `allocator` (`[]const u8`/`[]u8` strings/bytes and `[]const f32`/`[]f32`
/// vectors). Every other slice type (`[]const i64`, `[]const []const u8`, ...)
/// is a slice-typed `field.JSON` parsed into `json_arena` via
/// `std.json.parseFromSliceLeaky`, so `freeDtoValue` must NOT pass it to
/// `allocator.free` (which would invalid-free arena memory on scan error or
/// `freeDto`), and `ownDefault` stays symmetric with `freeDtoValue`.
fn isAllocatorOwnedSlice(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |ptr| ptr.size == .slice and (ptr.child == u8 or ptr.child == f32),
        else => false,
    };
}

fn ownDefault(comptime T: type, allocator: std.mem.Allocator, value: T) error{OutOfMemory}!T {
    @setEvalBranchQuota(budget.flat);
    switch (@typeInfo(T)) {
        .pointer => |ptr| {
            if (comptime isAllocatorOwnedSlice(T)) {
                if (value.len > 0) return try allocator.dupe(ptr.child, value);
            }
        },
        .optional => |opt| {
            if (value) |inner| {
                const owned = try ownDefault(opt.child, allocator, inner);
                return owned;
            }
        },
        else => {},
    }
    return value;
}

/// Maps a Zig struct field to the physical column it is read from.
pub const ColumnMap = struct {
    /// Zig struct field name (the struct field the value is written to).
    name: []const u8,
    /// Physical SQL column name (the result-set column to read).
    column: []const u8,
};

/// Like `scanRowNamed`, but columns are resolved through an explicit
/// `columns` mapping: `ColumnMap.column` is looked up in the row and the
/// value is written to `ColumnMap.name`. Used for entities whose Zig field
/// names differ from their SQL column names (`StorageKey`).
pub fn scanRowNamedMapped(comptime T: type, allocator: std.mem.Allocator, row: Row, columns: []const ColumnMap) !T {
    return scanRowNamedMappedWithArena(T, allocator, row, columns, null);
}

/// Like `scanRowNamedMapped`, but JSON struct fields are parsed into
/// `json_arena`.
pub fn scanRowNamedMappedWithArena(comptime T: type, allocator: std.mem.Allocator, row: Row, columns: []const ColumnMap, json_arena: ?*std.heap.ArenaAllocator) !T {
    return scanRowNamedImpl(T, allocator, row, columns, json_arena, false, false);
}

fn mappedColumn(columns: []const ColumnMap, field_name: []const u8) ?[]const u8 {
    for (columns) |c| {
        if (std.mem.eql(u8, c.name, field_name)) return c.column;
    }
    return null;
}

/// Like `scanRowNamed`, but JSON struct fields are parsed into `json_arena`.
pub fn scanRowNamedWithArena(comptime T: type, allocator: std.mem.Allocator, row: Row, json_arena: ?*std.heap.ArenaAllocator) !T {
    return scanRowNamedImpl(T, allocator, row, &.{}, json_arena, false, false);
}

/// Like `scanRowNamed`, but every data field must resolve to a result column
/// (or `ColumnMap` entry). A missing alias / column answers
/// `error.MissingColumn` instead of leaving the field at its zero value —
/// the fail-loud twin for report DTOs whose `AggExpr.as` must match.
pub fn scanRowNamedRequire(comptime T: type, allocator: std.mem.Allocator, row: Row) !T {
    return scanRowNamedRequireWithArena(T, allocator, row, null);
}

/// Like `scanRowNamedRequire`, with JSON fields parsed into `json_arena`.
pub fn scanRowNamedRequireWithArena(comptime T: type, allocator: std.mem.Allocator, row: Row, json_arena: ?*std.heap.ArenaAllocator) !T {
    return scanRowNamedImpl(T, allocator, row, &.{}, json_arena, false, true);
}

/// Like `scanRowNamedLenient`, but JSON struct fields are parsed into
/// `json_arena`.
pub fn scanRowNamedLenientWithArena(comptime T: type, allocator: std.mem.Allocator, row: Row, json_arena: ?*std.heap.ArenaAllocator) !T {
    return scanRowNamedImpl(T, allocator, row, &.{}, json_arena, true, false);
}

/// Name-resolved counterpart of `scanRowLenient`, and the variant most
/// partial projections want: a column absent from the result set *or* NULL
/// leaves its field at the default, so a `SELECT` that omits columns and a
/// `LEFT JOIN` that produces NULLs behave the same way.
pub fn scanRowNamedLenient(comptime T: type, allocator: std.mem.Allocator, row: Row) !T {
    return scanRowNamedLenientWithArena(T, allocator, row, null);
}

/// Like `scanRowNamedLenientWithArena`, but columns are resolved through an
/// explicit `columns` mapping (`ColumnMap.column` is read, `ColumnMap.name` is
/// written), matching `scanRowNamedMappedWithArena`.
pub fn scanRowNamedLenientMappedWithArena(comptime T: type, allocator: std.mem.Allocator, row: Row, columns: []const ColumnMap, json_arena: ?*std.heap.ArenaAllocator) !T {
    return scanRowNamedImpl(T, allocator, row, columns, json_arena, true, false);
}

/// Like `scanRowNamedLenientMappedWithArena` with the caller's allocator for
/// JSON fields.
pub fn scanRowNamedLenientMapped(comptime T: type, allocator: std.mem.Allocator, row: Row, columns: []const ColumnMap) !T {
    return scanRowNamedImpl(T, allocator, row, columns, null, true, false);
}

/// Pre-resolved column indices for a named struct scan. Compute once on the
/// first row of a result set via `resolveNamedColumns` and pass to
/// `scanRowWithPlan` for every row to avoid repeating O(fields × cols)
/// `columnName` vtable lookups per row. Zero heap allocation.
pub fn NamedColumnPlan(comptime T: type) type {
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("NamedColumnPlan supports structs only");
    return struct {
        indices: [info.@"struct".field_names.len]?usize,
    };
}

/// Resolve every data field of `T` to its result-set column index once.
/// Pass an empty `columns` slice when Zig field names match SQL column names.
pub fn resolveNamedColumns(comptime T: type, row: Row, columns: []const ColumnMap) NamedColumnPlan(T) {
    @setEvalBranchQuota(budget.flat);
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("resolveNamedColumns supports structs only");
    var plan: NamedColumnPlan(T) = .{ .indices = undefined };
    inline for (info.@"struct".field_names, 0..) |field_name, fi| {
        if (comptime isSyntheticField(field_name)) {
            plan.indices[fi] = null;
        } else {
            const lookup = mappedColumn(columns, field_name) orelse field_name;
            plan.indices[fi] = findColumnIndex(row, lookup);
        }
    }
    return plan;
}

/// Scan a row using a `NamedColumnPlan(T)` resolved on the first row of the
/// result set. Shares the exact `lenient` / `require_columns` / `errdefer`
/// contract of `scanRowNamed*`.
pub fn scanRowWithPlan(
    comptime T: type,
    allocator: std.mem.Allocator,
    row: Row,
    plan: *const NamedColumnPlan(T),
    json_arena: ?*std.heap.ArenaAllocator,
    comptime lenient: bool,
    comptime require_columns: bool,
) !T {
    @setEvalBranchQuota(budget.flat);
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("scanRowWithPlan supports structs only");
    var value: T = if (lenient) defaultInit(T) else zeroInit(T);
    var scanned: usize = 0;
    // Same contract as `scanRowWithArena`: the fields below `scanned` are owned
    // by this frame (duplicated, or an owned copy of a default), the ones above
    // it are untouched — and must not be read.
    errdefer freeScannedFields(T, allocator, &value, scanned);

    inline for (info.@"struct".field_names, info.@"struct".field_types, 0..) |field_name, field_type, fi| {
        if (comptime std.mem.eql(u8, field_name, "json_arena")) {
            @field(value, field_name) = json_arena;
        } else if (comptime isSyntheticField(field_name)) {
            @field(value, field_name) = .{};
        } else {
            if (plan.indices[fi]) |idx| {
                if (row.isNull(idx)) {
                    if (lenient) {
                        if (comptime @typeInfo(field_type) == .optional) {
                            @field(value, field_name) = null;
                        } else {
                            @field(value, field_name) = try ownDefault(field_type, allocator, @field(value, field_name));
                        }
                    } else {
                        @field(value, field_name) = try scanColumn(field_type, allocator, row, idx, json_arena);
                    }
                } else {
                    @field(value, field_name) = scanColumn(field_type, allocator, row, idx, json_arena) catch |err|
                        if (err == error.TypeMismatch and lenient)
                            try ownDefault(field_type, allocator, @field(value, field_name))
                        else
                            return err;
                }
            } else if (require_columns) {
                return error.MissingColumn;
            } else if (lenient) {
                // Absent column: the field keeps its default, but a string
                // default still has to become owned memory.
                @field(value, field_name) = try ownDefault(field_type, allocator, @field(value, field_name));
            }
            // Counted even when the column was absent: an unselected field's
            // zero/empty value frees as a no-op, and counting it keeps the
            // counter aligned with the loop rather than with the row.
            scanned += 1;
        }
    }
    return value;
}

/// Shared body of the name-resolved scanners. `lenient` picks the NULL /
/// type-mismatch contract: strict keeps `zeroInit` and fails on a NULL,
/// lenient uses `defaultInit`, tolerates a NULL or an ill-fitting value, and
/// hands back owned string defaults (see `scanRowLenientWithArena`).
/// `require_columns` fails with `error.MissingColumn` when a data field has
/// no matching result column — report DTOs want that; entity `Select`
/// projections leave it false so unselected fields stay at zero. An empty
/// `columns` slice means "field name is the column name".
fn scanRowNamedImpl(
    comptime T: type,
    allocator: std.mem.Allocator,
    row: Row,
    columns: []const ColumnMap,
    json_arena: ?*std.heap.ArenaAllocator,
    comptime lenient: bool,
    comptime require_columns: bool,
) !T {
    const plan = resolveNamedColumns(T, row, columns);
    return scanRowWithPlan(T, allocator, row, &plan, json_arena, lenient, require_columns);
}

/// Like scanRow but uses the column `offset` to map struct fields to
/// result-set columns. The struct's i-th non-edge field maps to row
/// column `offset + i`. Used when the entity is part of a larger
/// multi-table projection.
pub fn scanRowOffset(comptime T: type, allocator: std.mem.Allocator, row: Row, comptime offset: usize) !T {
    return scanRowInner(T, allocator, row, offset, null);
}

/// Like `scanRowOffset`, but JSON struct fields are parsed into `json_arena`.
pub fn scanRowOffsetWithArena(comptime T: type, allocator: std.mem.Allocator, row: Row, comptime offset: usize, json_arena: ?*std.heap.ArenaAllocator) !T {
    return scanRowInner(T, allocator, row, offset, json_arena);
}

/// Scan a database row into a value of type T without using an allocator.
///
/// Only primitive, non-allocating types are supported:
///   - signed integers up to 64 bits
///   - floats up to 64 bits
///   - booleans
///   - optionals of the above
///   - structs whose fields are exclusively the above
///
/// String slices, nested structs, and JSON-decoded fields are rejected at
/// compile time. This is intended for hot paths where every allocation matters.
pub fn scanRowNoAlloc(comptime T: type, row: Row) !T {
    comptime {
        const info = @typeInfo(T);
        if (info != .@"struct") {
            @compileError("scanRowNoAlloc only supports structs; got " ++ @typeName(T));
        }
        for (info.@"struct".field_types) |FieldType| {
            switch (@typeInfo(FieldType)) {
                .int, .float, .bool => {},
                .optional => |opt| {
                    switch (@typeInfo(opt.child)) {
                        .int, .float, .bool => {},
                        else => @compileError("scanRowNoAlloc does not support allocating types in optional: " ++ @typeName(FieldType)),
                    }
                },
                else => @compileError("scanRowNoAlloc does not support allocating types: " ++ @typeName(FieldType)),
            }
        }
    }
    return scanRowInnerNoAlloc(T, row, 0);
}

fn scanColumnNoAlloc(comptime T: type, row: Row, index: usize) !T {
    const info = @typeInfo(T);
    switch (info) {
        .int => |int| {
            if (int.bits <= 64 and int.signedness == .signed) {
                const v = row.getInt(index) orelse return error.TypeMismatch;
                return std.math.cast(T, v) orelse return error.TypeMismatch;
            }
            @compileError("Unsupported integer type for scanning: " ++ @typeName(T));
        },
        .float => |float| {
            if (float.bits <= 64) {
                const v = row.getFloat(index) orelse return error.TypeMismatch;
                if (T != f64) return @floatCast(v);
                return v;
            }
            @compileError("Unsupported float type for scanning: " ++ @typeName(T));
        },
        .bool => {
            const v = row.getBool(index) orelse return error.TypeMismatch;
            return v;
        },
        .optional => |opt| {
            if (row.isNull(index)) return null;
            return try scanColumnNoAlloc(opt.child, row, index);
        },
        else => @compileError("Unsupported type for no-alloc scanning: " ++ @typeName(T)),
    }
}

fn scanRowInnerNoAlloc(comptime T: type, row: Row, comptime offset: usize) !T {
    @setEvalBranchQuota(budget.flat);
    const info = @typeInfo(T);
    try requireColumns(row, offset, dataFieldCount(info.@"struct"));
    var value: T = undefined;
    var col_idx: usize = offset;
    inline for (info.@"struct".field_names, info.@"struct".field_types) |field_name, field_type| {
        if (comptime std.mem.eql(u8, field_name, "json_arena")) {
            @field(value, field_name) = @as(@TypeOf(@field(value, field_name)), null);
        } else if (comptime isSyntheticField(field_name)) {
            @field(value, field_name) = .{};
        } else {
            @field(value, field_name) = try scanColumnNoAlloc(field_type, row, col_idx);
            col_idx += 1;
        }
    }
    return value;
}

fn scanRowInner(comptime T: type, allocator: std.mem.Allocator, row: Row, comptime offset: usize, json_arena: ?*std.heap.ArenaAllocator) !T {
    @setEvalBranchQuota(budget.flat);
    const info = @typeInfo(T);
    switch (info) {
        .int, .float, .bool, .pointer, .optional, .@"enum", .@"union" => {
            try requireColumns(row, offset, 1);
            return try scanColumn(T, allocator, row, offset, json_arena);
        },
        .@"struct" => |s| {
            try requireColumns(row, offset, dataFieldCount(s));
            var value: T = undefined;
            var scanned: usize = 0;
            // Same contract as `scanRowWithArena`, for the offset projection
            // an eager-loaded entity is scanned through.
            errdefer freeScannedFields(T, allocator, &value, scanned);
            var col_idx: usize = offset;
            inline for (s.field_names, s.field_types) |field_name, field_type| {
                if (comptime std.mem.eql(u8, field_name, "json_arena")) {
                    @field(value, field_name) = json_arena;
                } else if (comptime isSyntheticField(field_name)) {
                    @field(value, field_name) = .{};
                } else {
                    @field(value, field_name) = try scanColumn(field_type, allocator, row, col_idx, json_arena);
                    col_idx += 1;
                    scanned += 1;
                }
            }
            return value;
        },
        else => @compileError("Unsupported type for scanning: " ++ @typeName(T)),
    }
}

pub fn findColumnIndex(row: Row, name: []const u8) ?usize {
    const n = row.columnCount();
    for (0..n) |i| {
        if (std.mem.eql(u8, row.columnName(i), name)) {
            return i;
        }
    }
    return null;
}

pub fn scanColumn(comptime T: type, allocator: std.mem.Allocator, row: Row, index: usize, json_arena: ?*std.heap.ArenaAllocator) !T {
    @setEvalBranchQuota(budget.flat);
    const info = @typeInfo(T);
    switch (info) {
        .int => |int| {
            if (int.bits <= 64 and int.signedness == .signed) {
                const v = row.getInt(index) orelse {
                    @branchHint(.cold);
                    return error.TypeMismatch;
                };
                return std.math.cast(T, v) orelse {
                    @branchHint(.cold);
                    return error.TypeMismatch;
                };
            }
            @compileError("Unsupported integer type for scanning: " ++ @typeName(T));
        },
        .float => |float| {
            if (float.bits <= 64) {
                const v = row.getFloat(index) orelse {
                    @branchHint(.cold);
                    return error.TypeMismatch;
                };
                if (T != f64) return @floatCast(v);
                return v;
            }
            @compileError("Unsupported float type for scanning: " ++ @typeName(T));
        },
        .bool => {
            const v = row.getBool(index) orelse {
                @branchHint(.cold);
                return error.TypeMismatch;
            };
            return v;
        },
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == f32) {
                return try scanVectorColumn(allocator, row, index);
            }
            if (ptr.size == .slice and ptr.child == u8) {
                // Every `[]const u8` field comes through here, and `field.Bytes`
                // is one of them: `zigType` maps `.string` and `.bytes` to the
                // same Zig type, so this layer cannot tell them apart and reads
                // both with `getText`. A driver whose binary column's text form
                // is an encoding of the value therefore has to decode it in
                // `getText` — PostgreSQL's `bytea` (`\xdeadbeef` for four
                // bytes) is exactly that case, and the read path's only pin is
                // the round-trip test in tests/integration/postgres.zig.
                const text = row.getText(index) orelse {
                    @branchHint(.cold);
                    return error.TypeMismatch;
                };
                return try allocator.dupe(u8, text);
            }
            if (ptr.size == .slice) {
                // Slice-typed `field.JSON` (e.g. `[]const []const u8`, `[]const i64`):
                // parsed into the entity's `json_arena` so `deinitEntity` releases
                // the outer slice and every nested string in one shot.
                const text = row.getText(index) orelse {
                    @branchHint(.cold);
                    return error.TypeMismatch;
                };
                const a = if (json_arena) |arena| arena.allocator() else allocator;
                return std.json.parseFromSliceLeaky(T, a, text, json_parse_options) catch |err| switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.TypeMismatch,
                };
            }
            @compileError("Unsupported pointer type for scanning: " ++ @typeName(T));
        },
        .optional => |opt| {
            if (row.isNull(index)) return null;
            return try scanColumn(opt.child, allocator, row, index, json_arena);
        },
        .@"struct" => {
            const text = row.getText(index) orelse {
                @branchHint(.cold);
                return error.TypeMismatch;
            };
            // Entity scans pass a per-entity arena so deinitEntity frees the
            // parsed JSON in one shot; bare scans (json_arena == null) fall
            // back to the caller's allocator, so those strings stay
            // caller-owned (unfreed by deinitEntity).
            const a = if (json_arena) |arena| arena.allocator() else allocator;
            // A malformed document is a *value* problem (`TypeMismatch`); an
            // allocation failure inside the parse is not, and must not be
            // folded into one. It used to be: the lenient scanners then turned
            // it into the field's default, i.e. an out-of-memory became data,
            // and the allocation sweep could not tell the two apart.
            return std.json.parseFromSliceLeaky(T, a, text, json_parse_options) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.TypeMismatch,
            };
        },
        .@"union" => {
            // Only std.json.Value (field.JSONValue) is supported as an
            // untyped JSON document.
            if (T != std.json.Value)
                @compileError("Unsupported union type for scanning: " ++ @typeName(T));
            const text = row.getText(index) orelse {
                @branchHint(.cold);
                return error.TypeMismatch;
            };
            const a = if (json_arena) |arena| arena.allocator() else allocator;
            // As above: an OOM while parsing is an OOM, not a bad value.
            return std.json.parseFromSliceLeaky(std.json.Value, a, text, json_parse_options) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.TypeMismatch,
            };
        },
        .@"enum" => {
            // Check text first: on SQLite expressions/views, `getInt` coerces
            // non-numeric text (e.g. `"deleted"`) to `0`, which would silently
            // decode into tag 0 instead of matching the tag name or returning
            // `TypeMismatch`. Numeric text (e.g. `"1"`) still falls back to
            // strict integer parsing into `fromInt`.
            if (row.getText(index)) |text| {
                if (std.meta.stringToEnum(T, text)) |matched| return matched;
                const Tag = @typeInfo(T).@"enum".tag_type;
                const trimmed = std.mem.trim(u8, text, " \t");
                if (std.fmt.parseInt(Tag, trimmed, 10)) |v| {
                    return std.enums.fromInt(T, v) orelse {
                        @branchHint(.cold);
                        return error.TypeMismatch;
                    };
                } else |_| {
                    @branchHint(.cold);
                    return error.TypeMismatch;
                }
            }
            if (row.getInt(index)) |v| {
                return std.enums.fromInt(T, v) orelse {
                    @branchHint(.cold);
                    return error.TypeMismatch;
                };
            }
            return error.TypeMismatch;
        },
        else => @compileError("Unsupported column type for scanning: " ++ @typeName(T)),
    }
}

/// Decode one `field.Vector` column into owned `[]f32`.
///
/// The column holds pgvector's text form (`[1,2,3]`), whichever dialect it is:
/// PostgreSQL stores a real `vector(n)`, MySQL and SQLite the `TEXT` mapping
/// (`field.sqlType`), and all three reach the driver as text to parse. Malformed
/// text is the value problem `TypeMismatch` already names; an allocation failure
/// stays `OutOfMemory` rather than being folded into it — the same split the
/// JSON branch below makes, and for the same reason (an OOM that reads as a bad
/// value is an OOM nothing reports).
///
/// The declared dimension is deliberately **not** re-checked here
/// (`expected_dims` is null): this scanner dispatches on the Zig type alone, and
/// a `[]const f32` carries no dimension — the schema's `FieldInfo` is not among
/// this layer's inputs. The dimension is a **write-path** invariant instead
/// (`codegen.field_value.vectorTextAlloc`, which every typed write reaches), so
/// a value zent wrote always has the declared length; a column populated
/// outside zent with a different dimension reads back as the elements the server
/// really holds, which is the truthful answer, and is also the only one
/// `checkSchema` can form (the catalog reports `vector`, never the dimension).
///
/// Ownership is the ordinary one for the scan layer: `allocator`-owned, released
/// by `deinitEntity` / `freeDto` like any other slice field.
fn scanVectorColumn(allocator: std.mem.Allocator, row: Row, index: usize) ![]f32 {
    const text = row.getText(index) orelse {
        @branchHint(.cold);
        return error.TypeMismatch;
    };
    return field_mod.parseVectorAlloc(allocator, text, null) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TypeMismatch => error.TypeMismatch,
    };
}

/// Run `sql_text` on `driver` and scan every row into the DTO type `T`,
/// mapping result columns to struct fields by name (`scanRowNamed`
/// semantics: unselected fields keep zero values).
///
/// Ownership: string fields are duplicated with `allocator`. Release each
/// item with `freeDto(T, allocator, &item)`, then `list.deinit()`. DTOs
/// carrying JSON-struct / `std.json.Value` fields are parsed leaky into
/// `allocator` — scan those under an arena instead of freeing per item.
pub fn queryAll(
    comptime T: type,
    allocator: std.mem.Allocator,
    driver: Driver,
    sql_text: []const u8,
    args: []const Value,
) !std.array_list.Managed(T) {
    return queryAllImpl(T, allocator, driver, sql_text, args, false);
}

/// `queryAll` under the **NULL-is-absent** contract: a NULL column, an absent
/// column, or a value that does not fit its field leaves the field at its
/// default (`scanRowNamedLenient`). This is the variant ad-hoc reporting
/// queries want; `queryAll` stays strict for the same reason the strict
/// scanners do.
///
/// Ownership is unchanged: release items with `freeDto`, then `list.deinit()`.
/// String defaults come back owned, so every string field frees uniformly.
pub fn queryAllLenient(
    comptime T: type,
    allocator: std.mem.Allocator,
    driver: Driver,
    sql_text: []const u8,
    args: []const Value,
) !std.array_list.Managed(T) {
    return queryAllImpl(T, allocator, driver, sql_text, args, true);
}

fn queryAllImpl(
    comptime T: type,
    allocator: std.mem.Allocator,
    driver: Driver,
    sql_text: []const u8,
    args: []const Value,
    comptime lenient: bool,
) !std.array_list.Managed(T) {
    var rows = try driver.query(sql_text, args);
    defer rows.deinit();
    var list = std.array_list.Managed(T).init(allocator);
    errdefer {
        for (list.items) |*item| freeDto(T, allocator, item);
        list.deinit();
    }
    var plan: ?NamedColumnPlan(T) = null;
    while (rows.next()) |row| {
        if (plan == null) plan = resolveNamedColumns(T, row, &.{});
        const item = try scanRowWithPlan(T, allocator, row, &plan.?, null, lenient, false);
        // Ownership passes to `list` on the next line: if the append itself
        // fails, the item is still this frame's to release — the caller gets an
        // error, not a short page. The same shape as the entity readers in
        // `codegen/query.zig` (`errdefer deinitEntity` before `result.append`).
        // The `errdefer` below is scoped to this iteration, so it is gone by the
        // time the next row's scan runs.
        errdefer freeDto(T, allocator, &item);
        try list.append(item);
    }
    if (rows.nextError()) |err| return err;
    return list;
}

/// Like `queryAll`, but scans at most the first row; `null` when the
/// result set is empty. Release with `freeDto(T, allocator, &item)`.
pub fn queryOne(
    comptime T: type,
    allocator: std.mem.Allocator,
    driver: Driver,
    sql_text: []const u8,
    args: []const Value,
) !?T {
    return queryOneImpl(T, allocator, driver, sql_text, args, false);
}

/// `queryOne` under the NULL-is-absent contract — see `queryAllLenient`.
pub fn queryOneLenient(
    comptime T: type,
    allocator: std.mem.Allocator,
    driver: Driver,
    sql_text: []const u8,
    args: []const Value,
) !?T {
    return queryOneImpl(T, allocator, driver, sql_text, args, true);
}

fn queryOneImpl(
    comptime T: type,
    allocator: std.mem.Allocator,
    driver: Driver,
    sql_text: []const u8,
    args: []const Value,
    comptime lenient: bool,
) !?T {
    var rows = try driver.query(sql_text, args);
    defer rows.deinit();
    const row = rows.next() orelse {
        if (rows.nextError()) |err| return err;
        return null;
    };
    return if (lenient) try scanRowNamedLenient(T, allocator, row) else try scanRowNamed(T, allocator, row);
}

/// Free the memory owned by a DTO scanned with `scanRowNamed`, `queryAll`,
/// or `queryOne`: every `[]u8` / `[]const u8` field (including optionals)
/// duplicated at scan time. Unselected fields are zero-initialized empty
/// slices, which free as no-ops. JSON-struct / `std.json.Value` fields are
/// skipped — those are parsed leaky; use an arena for such DTOs.
pub fn freeDto(comptime T: type, allocator: std.mem.Allocator, dto: *const T) void {
    @setEvalBranchQuota(budget.flat);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (comptime isSyntheticField(field_name)) continue;
        freeDtoValue(field_type, allocator, @field(dto, field_name));
    }
}

fn freeDtoValue(comptime T: type, allocator: std.mem.Allocator, value: T) void {
    switch (@typeInfo(T)) {
        .pointer => {
            // Only string/bytes (`[]u8`) and vector (`[]f32`) slices are owned
            // by the backing `allocator`. Slice-typed JSON fields (e.g.
            // `[]const i64`, `[]const []const u8`) are parsed into `json_arena`
            // and must never be handed to `allocator.free`.
            if (comptime isAllocatorOwnedSlice(T)) {
                if (value.len > 0) allocator.free(value);
            }
        },
        .optional => |opt| {
            if (value) |v| freeDtoValue(opt.child, allocator, v);
        },
        else => {},
    }
}

// ------------------------------------------------------------------
// Tests
// ------------------------------------------------------------------

const MockRowData = struct {
    ints: []const ?i64,
    floats: []const ?f64,
    texts: []const ?[]const u8,
    bools: []const ?bool,
    nulls: []const bool,

    fn columnCountFn(ptr: *anyopaque) usize {
        const self: *const MockRowData = @ptrCast(@alignCast(ptr));
        return self.ints.len;
    }

    fn columnNameFn(ptr: *anyopaque, index: usize) []const u8 {
        _ = ptr;
        const names = [_][]const u8{ "id", "name", "age", "score", "bio" };
        return names[index];
    }

    fn getIntFn(ptr: *anyopaque, index: usize) ?i64 {
        const self: *const MockRowData = @ptrCast(@alignCast(ptr));
        return self.ints[index];
    }

    fn getFloatFn(ptr: *anyopaque, index: usize) ?f64 {
        const self: *const MockRowData = @ptrCast(@alignCast(ptr));
        return self.floats[index];
    }

    fn getBoolFn(ptr: *anyopaque, index: usize) ?bool {
        const self: *const MockRowData = @ptrCast(@alignCast(ptr));
        return self.bools[index];
    }

    fn getTextFn(ptr: *anyopaque, index: usize) ?[]const u8 {
        const self: *const MockRowData = @ptrCast(@alignCast(ptr));
        return self.texts[index];
    }

    fn getBlobFn(_: *anyopaque, _: usize) ?[]const u8 {
        return null;
    }

    fn isNullFn(ptr: *anyopaque, index: usize) bool {
        const self: *const MockRowData = @ptrCast(@alignCast(ptr));
        return self.nulls[index];
    }
};

const mock_vtable = Row.VTable{
    .columnCount = MockRowData.columnCountFn,
    .columnName = MockRowData.columnNameFn,
    .getBool = MockRowData.getBoolFn,
    .getInt = MockRowData.getIntFn,
    .getFloat = MockRowData.getFloatFn,
    .getText = MockRowData.getTextFn,
    .getBlob = MockRowData.getBlobFn,
    .isNull = MockRowData.isNullFn,
};

test "scan primitive" {
    const data = MockRowData{
        .ints = &.{42},
        .floats = &.{null},
        .texts = &.{null},
        .bools = &.{null},
        .nulls = &.{false},
    };
    const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };
    const v = try scanRow(i32, std.testing.allocator, row);
    try std.testing.expectEqual(@as(i32, 42), v);
}

test "scan struct" {
    const User = struct {
        id: i64,
        name: []const u8,
        age: i32,
    };
    const data = MockRowData{
        .ints = &.{ 1, null, 30 },
        .floats = &.{ null, null, null },
        .texts = &.{ null, "alice", null },
        .bools = &.{ null, null, null },
        .nulls = &.{ false, false, false },
    };
    const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };
    const user = try scanRow(User, std.testing.allocator, row);
    defer std.testing.allocator.free(user.name);
    try std.testing.expectEqual(@as(i64, 1), user.id);
    try std.testing.expectEqualStrings("alice", user.name);
    try std.testing.expectEqual(@as(i32, 30), user.age);
}

test "scan optional null" {
    const data = MockRowData{
        .ints = &.{null},
        .floats = &.{null},
        .texts = &.{null},
        .bools = &.{null},
        .nulls = &.{true},
    };
    const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };
    const v = try scanRow(?i32, std.testing.allocator, row);
    try std.testing.expectEqual(@as(?i32, null), v);
}

test "scan a field.Vector column out of pgvector's text form" {
    // The read half of `field.Vector`, pinned without a server: the column
    // carries pgvector's text form on every dialect (PostgreSQL a real
    // `vector(n)`, MySQL/SQLite the `TEXT` mapping), and the scan parses it
    // into an owned `[]f32`. The MockRow's `getBlob` answers null, so this is
    // purely the `getText` path.
    const allocator = std.testing.allocator;
    {
        const data = MockRowData{
            .ints = &.{null},
            .floats = &.{null},
            .texts = &.{"[1,2.5,-3]"},
            .bools = &.{null},
            .nulls = &.{false},
        };
        const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };
        const v = try scanRow([]const f32, allocator, row);
        defer allocator.free(v);
        try std.testing.expectEqualSlices(f32, &[_]f32{ 1, 2.5, -3 }, v);
    }
    {
        // A NULL vector is null (the optional contract every other field has).
        const data = MockRowData{
            .ints = &.{null},
            .floats = &.{null},
            .texts = &.{null},
            .bools = &.{null},
            .nulls = &.{true},
        };
        const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };
        try std.testing.expectEqual(@as(?[]const f32, null), try scanRow(?[]const f32, allocator, row));
    }
    {
        // Malformed text is a `TypeMismatch`, not a silent zero vector: a
        // column written by something other than zent must not read as data.
        const bad = [_][]const u8{ "[1,2,]", "1,2", "[1,a]", "[]]" };
        for (bad) |text| {
            const data = MockRowData{
                .ints = &.{null},
                .floats = &.{null},
                .texts = &.{text},
                .bools = &.{null},
                .nulls = &.{false},
            };
            const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };
            try std.testing.expectError(error.TypeMismatch, scanRow([]const f32, allocator, row));
        }
    }
    {
        // An empty vector round-trips as an empty slice, and `freeDto` releases
        // every slice child — `[]const f32` included. The testing allocator is
        // the ledger: a `u8`-only free would report the leak here.
        const Dto = struct { id: i64, embedding: []const f32 };
        const data = MockRowData{
            .ints = &.{ 7, null },
            .floats = &.{ null, null },
            .texts = &.{ null, "[]" },
            .bools = &.{ null, null },
            .nulls = &.{ false, false },
        };
        const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };
        const dto = try scanRow(Dto, allocator, row);
        try std.testing.expectEqual(@as(usize, 0), dto.embedding.len);
        freeDto(Dto, allocator, &dto);
        // And a non-empty one, through the same release.
        const data2 = MockRowData{
            .ints = &.{ 7, null },
            .floats = &.{ null, null },
            .texts = &.{ null, "[1,2,3]" },
            .bools = &.{ null, null },
            .nulls = &.{ false, false },
        };
        const row2 = Row{ .ptr = @ptrCast(@constCast(&data2)), .vtable = &mock_vtable };
        const dto2 = try scanRow(Dto, allocator, row2);
        try std.testing.expectEqualSlices(f32, &[_]f32{ 1, 2, 3 }, dto2.embedding);
        freeDto(Dto, allocator, &dto2);
    }
}

test "scanRowLenient leaves NULL fields at their default instead of failing" {
    const Dto = struct {
        id: i64,
        name: []const u8,
        age: i32,
        score: i32,
        retries: i32 = 3,
    };
    const data = MockRowData{
        .ints = &.{ 7, null, null, 42, null },
        .floats = &.{ null, null, null, null, null },
        .texts = &.{ null, null, null, null, null },
        .bools = &.{ null, null, null, null, null },
        // `name`, `age` and `retries` are NULL; `id` and `score` are not.
        .nulls = &.{ false, true, true, false, true },
    };
    const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };

    // The strict contract is unchanged: a NULL in a non-optional field is an
    // error, which is what keeps the lenient variant opt-in.
    try std.testing.expectError(error.TypeMismatch, scanRow(Dto, std.testing.allocator, row));

    const dto = try scanRowLenient(Dto, std.testing.allocator, row);
    try std.testing.expectEqual(@as(i64, 7), dto.id);
    try std.testing.expectEqual(@as(i32, 42), dto.score);
    try std.testing.expectEqualStrings("", dto.name);
    try std.testing.expectEqual(@as(i32, 0), dto.age);
    // A declared Zig default wins over the zero value.
    try std.testing.expectEqual(@as(i32, 3), dto.retries);
}

test "scanRowLenient keeps null for optional fields and reads scalars" {
    const Dto = struct {
        id: i64,
        nickname: ?[]const u8,
        age: ?i32,
    };
    const data = MockRowData{
        .ints = &.{ 9, null, null },
        .floats = &.{ null, null, null },
        .texts = &.{ null, null, null },
        .bools = &.{ null, null, null },
        .nulls = &.{ false, true, true },
    };
    const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };
    const dto = try scanRowLenient(Dto, std.testing.allocator, row);
    try std.testing.expectEqual(@as(i64, 9), dto.id);
    try std.testing.expectEqual(@as(?[]const u8, null), dto.nickname);
    try std.testing.expectEqual(@as(?i32, null), dto.age);

    // Scalar reads: NULL yields the zero value rather than an error.
    const null_scalar = MockRowData{
        .ints = &.{null},
        .floats = &.{null},
        .texts = &.{null},
        .bools = &.{null},
        .nulls = &.{true},
    };
    const srow = Row{ .ptr = @ptrCast(@constCast(&null_scalar)), .vtable = &mock_vtable };
    try std.testing.expectEqual(@as(i64, 0), try scanRowLenient(i64, std.testing.allocator, srow));
}

test "scanRowNamedLenient tolerates NULL and missing columns alike" {
    const Dto = struct {
        id: i64,
        name: []const u8,
    };
    // `name` is NULL; `age`/`score`/`bio` exist in the row but not in the DTO,
    // so they are simply never looked up.
    const data = MockRowData{
        .ints = &.{ 4, null, null, null, null },
        .floats = &.{ null, null, null, null, null },
        .texts = &.{ null, null, null, null, null },
        .bools = &.{ null, null, null, null, null },
        .nulls = &.{ false, true, true, true, true },
    };
    const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };

    // Strict named scanning tolerates a *missing* column but not a NULL one —
    // which is exactly the split the lenient scanner removes.
    try std.testing.expectError(error.TypeMismatch, scanRowNamed(Dto, std.testing.allocator, row));

    const dto = try scanRowNamedLenient(Dto, std.testing.allocator, row);
    try std.testing.expectEqual(@as(i64, 4), dto.id);
    try std.testing.expectEqualStrings("", dto.name);

    // The mapped variant resolves physical column names through `columns`.
    const Mapped = struct {
        primary: i64,
        label: []const u8,
    };
    const mapping = [_]ColumnMap{
        .{ .name = "primary", .column = "id" },
        .{ .name = "label", .column = "name" },
    };
    const mapped = try scanRowNamedLenientMapped(Mapped, std.testing.allocator, row, &mapping);
    try std.testing.expectEqual(@as(i64, 4), mapped.primary);
    try std.testing.expectEqualStrings("", mapped.label);
}

test "positional scan rejects a result set narrower than the struct" {
    // Positional scanning indexes the row by field order, and the drivers do
    // not all bounds-check (`MySQL`/`libpq` index a bind/null array directly),
    // so a narrow projection used to be an out-of-bounds read. Both families
    // must reject it up front instead.
    const Dto = struct {
        id: i64,
        name: []const u8,
        age: i32,
    };
    // Both present columns are non-NULL, so nothing fails before the scan
    // reaches the missing third column — that is where the out-of-bounds read
    // would happen.
    const narrow = MockRowData{
        .ints = &.{ 1, null },
        .floats = &.{ null, null },
        .texts = &.{ null, "alice" },
        .bools = &.{ null, null },
        .nulls = &.{ false, false },
    };
    const row = Row{ .ptr = @ptrCast(@constCast(&narrow)), .vtable = &mock_vtable };

    try std.testing.expectError(error.ColumnCountMismatch, scanRow(Dto, std.testing.allocator, row));
    try std.testing.expectError(error.ColumnCountMismatch, scanRowLenient(Dto, std.testing.allocator, row));
    try std.testing.expectError(error.ColumnCountMismatch, scanRowOffset(Dto, std.testing.allocator, row, 1));

    // Extra trailing columns stay fine: entity projections are `target.*`
    // followed by a computed `__fk`.
    const wide = MockRowData{
        .ints = &.{ 1, null, 30, 99 },
        .floats = &.{ null, null, null, null },
        .texts = &.{ null, "alice", null, null },
        .bools = &.{ null, null, null, null },
        .nulls = &.{ false, false, false, false },
    };
    const wrow = Row{ .ptr = @ptrCast(@constCast(&wide)), .vtable = &mock_vtable };
    const dto = try scanRow(Dto, std.testing.allocator, wrow);
    defer std.testing.allocator.free(dto.name);
    try std.testing.expectEqualStrings("alice", dto.name);
    try std.testing.expectEqual(@as(i32, 30), dto.age);

    // Scaffolding rows may legitimately be empty, so the `__fk` allowance is
    // not a blanket exemption — a zero-column row is still a mismatch.
    const empty = MockRowData{
        .ints = &.{},
        .floats = &.{},
        .texts = &.{},
        .bools = &.{},
        .nulls = &.{},
    };
    const erow = Row{ .ptr = @ptrCast(@constCast(&empty)), .vtable = &mock_vtable };
    try std.testing.expectError(error.ColumnCountMismatch, scanRowLenient(i64, std.testing.allocator, erow));
}

test "scanRowLenient hands back owned string defaults" {
    // A declared string default is a comptime literal. Handing that straight
    // to the caller means their `freeDto` frees a literal — an invalid free.
    // The lenient scanners must return an owned copy instead.
    const Dto = struct {
        id: i64,
        amount: []const u8 = "0.00",
    };
    const data = MockRowData{
        .ints = &.{ 5, null },
        .floats = &.{ null, null },
        .texts = &.{ null, null },
        .bools = &.{ null, null },
        .nulls = &.{ false, true },
    };
    const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };

    const dto = try scanRowLenient(Dto, std.testing.allocator, row);
    try std.testing.expectEqualStrings("0.00", dto.amount);
    // `std.testing.allocator` rejects a free of the literal, so this line is
    // the assertion that the copy is owned.
    freeDto(Dto, std.testing.allocator, &dto);

    // Same for the named variant, and for a column that is present but does
    // not fit the field.
    const NDto = struct {
        id: i64,
        amount: []const u8 = "0.00",
    };
    const ndto = try scanRowNamedLenient(NDto, std.testing.allocator, row);
    try std.testing.expectEqualStrings("0.00", ndto.amount);
    freeDto(NDto, std.testing.allocator, &ndto);

    // An empty default needs no copy, and releasing it stays harmless.
    const EmptyDto = struct {
        id: i64,
        note: []const u8,
    };
    const edto = try scanRowLenient(EmptyDto, std.testing.allocator, row);
    try std.testing.expectEqualStrings("", edto.note);
    freeDto(EmptyDto, std.testing.allocator, &edto);
}

test "scanRowLenient falls back to the default for values that do not fit" {
    // The PHP-port contract this scanner exists for: a column the field cannot
    // hold (DECIMAL text read into an int, say) means "absent", not "abort".
    // The strict scanner keeps its hard failure.
    const Dto = struct {
        id: i64,
        age: i32,
        name: []const u8,
    };
    const data = MockRowData{
        // `age` is not NULL but `getInt` yields null → the value does not fit.
        .ints = &.{ 8, null, null },
        .floats = &.{ null, null, null },
        .texts = &.{ null, null, null },
        .bools = &.{ null, null, null },
        .nulls = &.{ false, false, true },
    };
    const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };

    try std.testing.expectError(error.TypeMismatch, scanRow(Dto, std.testing.allocator, row));

    const dto = try scanRowLenient(Dto, std.testing.allocator, row);
    try std.testing.expectEqual(@as(i64, 8), dto.id);
    try std.testing.expectEqual(@as(i32, 0), dto.age);
    try std.testing.expectEqualStrings("", dto.name);
}

test "scan enum from int and string" {
    const Status = enum { active, pending, deleted };

    // Scan enum from integer index 1 (pending)
    {
        const data = MockRowData{
            .ints = &.{1},
            .floats = &.{null},
            .texts = &.{null},
            .bools = &.{null},
            .nulls = &.{false},
        };
        const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };
        const st = try scanRow(Status, std.testing.allocator, row);
        try std.testing.expectEqual(Status.pending, st);
    }

    // Scan enum from string "deleted"
    {
        const data = MockRowData{
            .ints = &.{null},
            .floats = &.{null},
            .texts = &.{"deleted"},
            .bools = &.{null},
            .nulls = &.{false},
        };
        const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };
        const st = try scanRow(Status, std.testing.allocator, row);
        try std.testing.expectEqual(Status.deleted, st);
    }
}

// ------------------------------------------------------------------
// queryAll / queryOne / freeDto tests
// ------------------------------------------------------------------

const NamedRowData = struct {
    names: []const []const u8,
    ints: []const ?i64,
    texts: []const ?[]const u8,
    nulls: []const bool,

    fn columnCountFn(ptr: *anyopaque) usize {
        const self: *const NamedRowData = @ptrCast(@alignCast(ptr));
        return self.names.len;
    }

    fn columnNameFn(ptr: *anyopaque, index: usize) []const u8 {
        const self: *const NamedRowData = @ptrCast(@alignCast(ptr));
        return self.names[index];
    }

    fn getIntFn(ptr: *anyopaque, index: usize) ?i64 {
        const self: *const NamedRowData = @ptrCast(@alignCast(ptr));
        return self.ints[index];
    }

    fn getTextFn(ptr: *anyopaque, index: usize) ?[]const u8 {
        const self: *const NamedRowData = @ptrCast(@alignCast(ptr));
        return self.texts[index];
    }

    fn nullFn(_: *anyopaque, _: usize) ?f64 {
        return null;
    }

    fn nullBoolFn(_: *anyopaque, _: usize) ?bool {
        return null;
    }

    fn nullBlobFn(_: *anyopaque, _: usize) ?[]const u8 {
        return null;
    }

    fn isNullFn(ptr: *anyopaque, index: usize) bool {
        const self: *const NamedRowData = @ptrCast(@alignCast(ptr));
        return self.nulls[index];
    }
};

const named_row_vtable = Row.VTable{
    .columnCount = NamedRowData.columnCountFn,
    .columnName = NamedRowData.columnNameFn,
    .getBool = NamedRowData.nullBoolFn,
    .getInt = NamedRowData.getIntFn,
    .getFloat = NamedRowData.nullFn,
    .getText = NamedRowData.getTextFn,
    .getBlob = NamedRowData.nullBlobFn,
    .isNull = NamedRowData.isNullFn,
};

const ListRows = struct {
    data: []const NamedRowData,
    cursor: usize = 0,

    const rows_vtable = Rows.VTable{
        .next = nextFn,
        .deinit = deinitFn,
        .nextError = null,
    };

    fn nextFn(ptr: *anyopaque) ?Row {
        const self: *ListRows = @ptrCast(@alignCast(ptr));
        if (self.cursor >= self.data.len) return null;
        defer self.cursor += 1;
        return Row{ .ptr = @ptrCast(@constCast(&self.data[self.cursor])), .vtable = &named_row_vtable };
    }

    fn deinitFn(ptr: *anyopaque) void {
        std.testing.allocator.destroy(@as(*ListRows, @ptrCast(@alignCast(ptr))));
    }
};

const ListDriver = struct {
    rows_data: []const NamedRowData,
    last_sql: ?[]const u8 = null,

    const driver_vtable = Driver.VTable{
        .exec = execFn,
        .query = queryFn,
        .beginTx = txFailFn,
        .close = closeFn,
        .dialect = dialectFn,
        .ping = pingFn,
        .inTransaction = inTxFn,
        .beginSavepoint = savepointFailFn,
    };

    fn asDriver(self: *ListDriver) Driver {
        return Driver{ .ptr = self, .vtable = &driver_vtable };
    }

    fn execFn(_: *anyopaque, _: ?*const driver_mod.ExecutionContext, _: []const u8, _: []const Value) driver_mod.Error!driver_mod.Result {
        return .{ .rows_affected = 0, .last_insert_id = null };
    }

    fn queryFn(ptr: *anyopaque, _: ?*const driver_mod.ExecutionContext, sql_text: []const u8, _: []const Value) driver_mod.Error!Rows {
        const self: *ListDriver = @ptrCast(@alignCast(ptr));
        self.last_sql = sql_text;
        const rows = try std.testing.allocator.create(ListRows);
        rows.* = .{ .data = self.rows_data };
        return Rows{ .ptr = rows, .vtable = &ListRows.rows_vtable };
    }

    fn txFailFn(_: *anyopaque) driver_mod.Error!driver_mod.Tx {
        return error.TxFailed;
    }

    fn savepointFailFn(_: *anyopaque, _: []const u8) driver_mod.Error!driver_mod.Tx {
        return error.TxFailed;
    }

    fn closeFn(_: *anyopaque) void {}

    fn dialectFn(_: *anyopaque) @import("../base/dialect.zig").Dialect {
        return .sqlite;
    }

    fn pingFn(_: *anyopaque) driver_mod.Error!void {}

    fn inTxFn(_: *anyopaque) bool {
        return false;
    }
};

test "queryAll scans all rows into DTOs by column name and frees cleanly" {
    const allocator = std.testing.allocator;
    const Item = struct {
        sku_id: i64,
        title: []const u8,
        memo: ?[]const u8,
        unselected: i64,
    };
    const rows_data = &[_]NamedRowData{
        .{
            .names = &.{ "sku_id", "title", "memo" },
            .ints = &.{ 1, null, null },
            .texts = &.{ null, "apple", "fresh" },
            .nulls = &.{ false, false, false },
        },
        .{
            .names = &.{ "sku_id", "title", "memo" },
            .ints = &.{ 2, null, null },
            .texts = &.{ null, "banana", null },
            .nulls = &.{ false, false, true },
        },
    };
    var drv = ListDriver{ .rows_data = rows_data };
    var list = try queryAll(Item, allocator, drv.asDriver(), "SELECT sku_id, title, memo FROM sku", &.{});
    defer {
        for (list.items) |*item| freeDto(Item, allocator, item);
        list.deinit();
    }
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqual(@as(i64, 1), list.items[0].sku_id);
    try std.testing.expectEqualStrings("apple", list.items[0].title);
    try std.testing.expectEqualStrings("fresh", list.items[0].memo.?);
    try std.testing.expectEqual(@as(i64, 0), list.items[0].unselected);
    try std.testing.expectEqual(@as(i64, 2), list.items[1].sku_id);
    try std.testing.expectEqual(@as(?[]const u8, null), list.items[1].memo);
    try std.testing.expectEqualStrings("SELECT sku_id, title, memo FROM sku", drv.last_sql.?);
}

test "queryAllLenient and queryOneLenient carry the absent-value contract" {
    // The cheap path a PHP-style port actually uses: `queryAll` used to be
    // strict-only, so a NULL or an absent column in an ad-hoc report query
    // forced callers back to hand-rolled `rows.next()` loops.
    const allocator = std.testing.allocator;
    const Item = struct {
        sku_id: i64,
        title: []const u8,
        memo: []const u8 = "0.00",
        unselected: i64,
    };
    const rows_data = &[_]NamedRowData{
        .{
            // `title` is NULL, `memo` is absent from the projection entirely.
            .names = &.{ "sku_id", "title" },
            .ints = &.{ 1, null },
            .texts = &.{ null, null },
            .nulls = &.{ false, true },
        },
    };
    var drv = ListDriver{ .rows_data = rows_data };

    // Strict: a NULL `title` is an error, which is why the wrapper exists.
    try std.testing.expectError(error.TypeMismatch, queryAll(Item, allocator, drv.asDriver(), "SELECT ...", &.{}));

    var list = try queryAllLenient(Item, allocator, drv.asDriver(), "SELECT sku_id, title FROM sku", &.{});
    defer {
        for (list.items) |*item| freeDto(Item, allocator, item);
        list.deinit();
    }
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    try std.testing.expectEqual(@as(i64, 1), list.items[0].sku_id);
    try std.testing.expectEqualStrings("", list.items[0].title);
    // The declared default arrives, and `freeDto` above proves it is owned.
    try std.testing.expectEqualStrings("0.00", list.items[0].memo);

    const one = (try queryOneLenient(Item, allocator, drv.asDriver(), "SELECT ...", &.{})) orelse return error.ExpectedRow;
    try std.testing.expectEqual(@as(i64, 1), one.sku_id);
    freeDto(Item, allocator, &one);
}

test "queryOne scans the first row and returns null when empty" {
    const allocator = std.testing.allocator;
    const Item = struct {
        sku_id: i64,
        title: []const u8,
    };
    const rows_data = &[_]NamedRowData{
        .{
            .names = &.{ "sku_id", "title" },
            .ints = &.{ 7, null },
            .texts = &.{ null, "pear" },
            .nulls = &.{ false, false },
        },
    };
    var drv = ListDriver{ .rows_data = rows_data };
    const one = (try queryOne(Item, allocator, drv.asDriver(), "SELECT ...", &.{})) orelse return error.ExpectedRow;
    defer freeDto(Item, allocator, &one);
    try std.testing.expectEqual(@as(i64, 7), one.sku_id);
    try std.testing.expectEqualStrings("pear", one.title);

    var drv_empty = ListDriver{ .rows_data = &.{} };
    try std.testing.expect((try queryOne(Item, allocator, drv_empty.asDriver(), "SELECT ...", &.{})) == null);
}

test "queryAll frees scanned items when a later row fails" {
    const allocator = std.testing.allocator;
    const Item = struct {
        sku_id: i64,
        title: []const u8,
    };
    // Second row has sku_id NULL → scanRowNamed raises TypeMismatch after the
    // first item (with an owned string) was already appended; errdefer must
    // free it. std.testing.allocator turns any leak into a test failure.
    const rows_data = &[_]NamedRowData{
        .{
            .names = &.{ "sku_id", "title" },
            .ints = &.{ 1, null },
            .texts = &.{ null, "apple" },
            .nulls = &.{ false, false },
        },
        .{
            .names = &.{ "sku_id", "title" },
            .ints = &.{ null, null },
            .texts = &.{ null, "bad" },
            .nulls = &.{ true, false },
        },
    };
    var drv = ListDriver{ .rows_data = rows_data };
    try std.testing.expectError(error.TypeMismatch, queryAll(Item, allocator, drv.asDriver(), "SELECT ...", &.{}));
}

test "named scan specializes a wide struct without blowing the comptime quota" {
    // Regression: scanRowNamedImpl / zeroInit / freeScannedFields walk every
    // field with inline fors and never set @setEvalBranchQuota — a consumer
    // entity (or Scan DTO) with tens of fields fails compile with
    // "evaluation exceeded N backwards branches" pointing at sql/scan.zig.
    // The quota is a ceiling; small structs are unaffected.
    const allocator = std.testing.allocator;
    const Wide = struct {
        f0: i64,
        f1: i64,
        f2: i64,
        f3: i64,
        f4: i64,
        f5: i64,
        f6: i64,
        f7: i64,
        f8: i64,
        f9: i64,
        f10: i64,
        f11: i64,
        f12: i64,
        f13: i64,
        f14: i64,
        f15: i64,
        f16: i64,
        f17: i64,
        f18: i64,
        f19: i64,
        f20: i64,
        f21: i64,
        f22: i64,
        f23: i64,
        f24: i64,
        f25: i64,
        f26: i64,
        f27: i64,
        f28: i64,
        f29: i64,
        f30: i64,
        f31: i64,
        f32: i64,
        f33: i64,
        f34: i64,
        f35: i64,
        f36: i64,
        f37: i64,
        f38: i64,
        f39: i64,
        f40: i64,
        f41: i64,
        f42: i64,
        f43: i64,
        f44: i64,
        f45: i64,
        f46: i64,
        f47: i64,
        f48: i64,
        f49: i64,
        f50: i64,
        f51: i64,
        f52: i64,
        f53: i64,
        f54: i64,
        f55: i64,
        f56: i64,
        f57: i64,
        f58: i64,
        f59: i64,
        f60: i64,
        f61: i64,
        f62: i64,
        f63: i64,
        f64: i64,
        f65: i64,
        f66: i64,
        f67: i64,
        f68: i64,
        f69: i64,
        f70: i64,
        f71: i64,
        f72: i64,
        f73: i64,
        f74: i64,
        f75: i64,
        f76: i64,
        f77: i64,
        f78: i64,
        f79: i64,
        f80: i64,
        f81: i64,
        f82: i64,
        f83: i64,
        f84: i64,
        f85: i64,
        f86: i64,
        f87: i64,
        f88: i64,
        f89: i64,
        f90: i64,
        f91: i64,
        f92: i64,
        f93: i64,
        f94: i64,
        f95: i64,
        f96: i64,
        f97: i64,
        f98: i64,
        f99: i64,
        f100: i64,
        f101: i64,
        f102: i64,
        f103: i64,
        f104: i64,
        f105: i64,
        f106: i64,
        f107: i64,
        f108: i64,
        f109: i64,
        f110: i64,
        f111: i64,
        f112: i64,
        f113: i64,
        f114: i64,
        f115: i64,
        f116: i64,
        f117: i64,
        f118: i64,
        f119: i64,
    };
    const names = [_][]const u8{ "f0", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12", "f13", "f14", "f15", "f16", "f17", "f18", "f19", "f20", "f21", "f22", "f23", "f24", "f25", "f26", "f27", "f28", "f29", "f30", "f31", "f32", "f33", "f34", "f35", "f36", "f37", "f38", "f39", "f40", "f41", "f42", "f43", "f44", "f45", "f46", "f47", "f48", "f49", "f50", "f51", "f52", "f53", "f54", "f55", "f56", "f57", "f58", "f59", "f60", "f61", "f62", "f63", "f64", "f65", "f66", "f67", "f68", "f69", "f70", "f71", "f72", "f73", "f74", "f75", "f76", "f77", "f78", "f79", "f80", "f81", "f82", "f83", "f84", "f85", "f86", "f87", "f88", "f89", "f90", "f91", "f92", "f93", "f94", "f95", "f96", "f97", "f98", "f99", "f100", "f101", "f102", "f103", "f104", "f105", "f106", "f107", "f108", "f109", "f110", "f111", "f112", "f113", "f114", "f115", "f116", "f117", "f118", "f119" };
    const data = NamedRowData{
        .names = &names,
        .ints = &[_]?i64{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 },
        .texts = &[_]?[]const u8{ null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null, null },
        .nulls = &[_]bool{ false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false, false },
    };
    const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &named_row_vtable };
    const v = try scanRowNamedLenient(Wide, allocator, row);
    try std.testing.expectEqual(@as(i64, 1), v.f0);
    try std.testing.expectEqual(@as(i64, 1), v.f119);
}

test "scanRowWithPlan resolves column names once across multiple rows" {
    const Dto = struct {
        total: i64,
        label: []const u8,
    };
    const CountingRow = struct {
        names: []const []const u8,
        ints: []const ?i64,
        texts: []const ?[]const u8,
        name_calls: usize = 0,

        fn columnCountFn(ptr: *anyopaque) usize {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.names.len;
        }
        fn columnNameFn(ptr: *anyopaque, idx: usize) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.name_calls += 1;
            return self.names[idx];
        }
        fn getIntFn(ptr: *anyopaque, idx: usize) ?i64 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.ints[idx];
        }
        fn getFloatFn(_: *anyopaque, _: usize) ?f64 {
            return null;
        }
        fn getTextFn(ptr: *anyopaque, idx: usize) ?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.texts[idx];
        }
        fn getBlobFn(_: *anyopaque, _: usize) ?[]const u8 {
            return null;
        }
        fn getBoolFn(_: *anyopaque, _: usize) ?bool {
            return null;
        }
        fn isNullFn(_: *anyopaque, _: usize) bool {
            return false;
        }
        const vt = Row.VTable{
            .columnCount = columnCountFn,
            .columnName = columnNameFn,
            .getInt = getIntFn,
            .getFloat = getFloatFn,
            .getText = getTextFn,
            .getBlob = getBlobFn,
            .getBool = getBoolFn,
            .isNull = isNullFn,
        };
    };

    const alloc = std.testing.allocator;
    const names = [_][]const u8{ "label", "total" };
    var data = CountingRow{
        .names = &names,
        .ints = &[_]?i64{ null, 10 },
        .texts = &[_]?[]const u8{ "a", null },
    };
    const row = Row{ .ptr = &data, .vtable = &CountingRow.vt };

    const plan = resolveNamedColumns(Dto, row, &.{});
    const calls_after_resolve = data.name_calls;
    try std.testing.expect(calls_after_resolve > 0);

    for (0..5) |i| {
        const ints = [_]?i64{ null, @intCast(i + 1) };
        data.ints = &ints;
        const item = try scanRowWithPlan(Dto, alloc, row, &plan, null, false, true);
        defer freeDto(Dto, alloc, &item);
        try std.testing.expectEqual(@as(i64, @intCast(i + 1)), item.total);
        try std.testing.expectEqualStrings("a", item.label);
    }
    // Reusing `plan` must not re-query column names on subsequent rows.
    try std.testing.expectEqual(calls_after_resolve, data.name_calls);
}

test "scan: scalar bounds/offset/bool, no-alloc bounds, narrow int overflow, and invalid enum tag" {
    const allocator = std.testing.allocator;

    // 1. scanRowNoAlloc enforces ColumnCountMismatch on narrow result sets.
    const WideNoAlloc = struct { a: i64, b: i64, c: i64 };
    const narrow_data = MockRowData{
        .ints = &.{ 1, 2 },
        .floats = &.{ null, null },
        .texts = &.{ null, null },
        .bools = &.{ null, null },
        .nulls = &.{ false, false },
    };
    const narrow_row = Row{ .ptr = @ptrCast(@constCast(&narrow_data)), .vtable = &mock_vtable };
    try std.testing.expectError(error.ColumnCountMismatch, scanRowNoAlloc(WideNoAlloc, narrow_row));

    // 2. Scalar scanRow enforces ColumnCountMismatch on 0-column rows.
    const empty_data = MockRowData{
        .ints = &.{},
        .floats = &.{},
        .texts = &.{},
        .bools = &.{},
        .nulls = &.{},
    };
    const empty_row = Row{ .ptr = @ptrCast(@constCast(&empty_data)), .vtable = &mock_vtable };
    try std.testing.expectError(error.ColumnCountMismatch, scanRow(i64, allocator, empty_row));
    try std.testing.expectError(error.ColumnCountMismatch, scanRow(bool, allocator, empty_row));

    // 3. scanRowOffset on scalars reads column `offset`, not column 0;
    //    scalar `bool` uses `getBool` (handles PG "t"/"f" where getInt is null).
    const multi_data = MockRowData{
        .ints = &.{ 10, null, 30 },
        .floats = &.{ null, null, null },
        .texts = &.{ "zero", "t", "two" },
        .bools = &.{ null, true, false },
        .nulls = &.{ false, false, false },
    };
    const multi_row = Row{ .ptr = @ptrCast(@constCast(&multi_data)), .vtable = &mock_vtable };
    try std.testing.expectEqual(@as(i64, 30), try scanRowOffset(i64, allocator, multi_row, 2));
    try std.testing.expectEqual(true, try scanRowOffset(bool, allocator, multi_row, 1));
    const s2 = try scanRowOffset([]const u8, allocator, multi_row, 2);
    defer allocator.free(s2);
    try std.testing.expectEqualStrings("two", s2);

    const pg_bool_data = MockRowData{
        .ints = &.{null},
        .floats = &.{null},
        .texts = &.{"t"},
        .bools = &.{true},
        .nulls = &.{false},
    };
    const pg_bool_row = Row{ .ptr = @ptrCast(@constCast(&pg_bool_data)), .vtable = &mock_vtable };
    try std.testing.expectEqual(true, try scanRow(bool, allocator, pg_bool_row));

    // 4. Out-of-range narrow signed integers return TypeMismatch instead of panicking,
    //    and lenient scanning falls back to the field default.
    const NarrowDto = struct { code: i16 = 7 };
    const overflow_data = MockRowData{
        .ints = &.{100_000},
        .floats = &.{null},
        .texts = &.{null},
        .bools = &.{null},
        .nulls = &.{false},
    };
    const overflow_row = Row{ .ptr = @ptrCast(@constCast(&overflow_data)), .vtable = &mock_vtable };
    try std.testing.expectError(error.TypeMismatch, scanRow(i16, allocator, overflow_row));
    try std.testing.expectError(error.TypeMismatch, scanRow(NarrowDto, allocator, overflow_row));
    try std.testing.expectError(error.TypeMismatch, scanRowNoAlloc(NarrowDto, overflow_row));
    const lenient_val = try scanRowLenient(NarrowDto, allocator, overflow_row);
    try std.testing.expectEqual(@as(i16, 7), lenient_val.code);

    // 5. Undeclared enum integer tag returns TypeMismatch instead of panicking.
    const Status = enum(u8) { pending = 0, active = 1 };
    const bad_enum_data = MockRowData{
        .ints = &.{99},
        .floats = &.{null},
        .texts = &.{null},
        .bools = &.{null},
        .nulls = &.{false},
    };
    const bad_enum_row = Row{ .ptr = @ptrCast(@constCast(&bad_enum_data)), .vtable = &mock_vtable };
    try std.testing.expectError(error.TypeMismatch, scanRow(Status, allocator, bad_enum_row));
}

test "scanRowWithArena error after slice-typed JSON field does not invalid-free arena memory" {
    const allocator = std.testing.allocator;
    const EntityWithJsonSlice = struct {
        label: []const u8,
        ids: []const i64,
        tags: []const []const u8,
        count: i64,
        json_arena: ?*std.heap.ArenaAllocator,
    };

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // Columns 0..2 succeed (`label` on `allocator`, `ids` & `tags` on `arena`);
    // column 3 (`count`) fails with TypeMismatch. `errdefer freeScannedFields`
    // must free `label` on `allocator` and leave `ids`/`tags` for `arena.deinit()`.
    const data = MockRowData{
        .ints = &.{ null, null, null, null },
        .floats = &.{ null, null, null, null },
        .texts = &.{ "hello", "[1,2,3]", "[\"a\",\"b\"]", "not-an-int" },
        .bools = &.{ null, null, null, null },
        .nulls = &.{ false, false, false, false },
    };
    const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };
    try std.testing.expectError(
        error.TypeMismatch,
        scanRowWithArena(EntityWithJsonSlice, allocator, row, &arena),
    );

    // Also pin freeDto on a DTO carrying an arena-owned JSON slice.
    const ok_data = MockRowData{
        .ints = &.{ null, null, null, 42 },
        .floats = &.{ null, null, null, null },
        .texts = &.{ "ok", "[7,8]", "[\"x\"]", null },
        .bools = &.{ null, null, null, null },
        .nulls = &.{ false, false, false, false },
    };
    const ok_row = Row{ .ptr = @ptrCast(@constCast(&ok_data)), .vtable = &mock_vtable };
    const dto = try scanRowWithArena(EntityWithJsonSlice, allocator, ok_row, &arena);
    defer freeDto(EntityWithJsonSlice, allocator, &dto);
    try std.testing.expectEqualStrings("ok", dto.label);
    try std.testing.expectEqualSlices(i64, &.{ 7, 8 }, dto.ids);
    try std.testing.expectEqual(@as(i64, 42), dto.count);
}

test "scanRowLenient scalars fall back to zero on NULL and TypeMismatch, including std.json.Value" {
    const allocator = std.testing.allocator;

    const mismatch_data = MockRowData{
        .ints = &.{null},
        .floats = &.{null},
        .texts = &.{"not-a-number-or-json"},
        .bools = &.{null},
        .nulls = &.{false},
    };
    const mismatch_row = Row{ .ptr = @ptrCast(@constCast(&mismatch_data)), .vtable = &mock_vtable };
    try std.testing.expectEqual(@as(i64, 0), try scanRowLenient(i64, allocator, mismatch_row));

    const null_data = MockRowData{
        .ints = &.{null},
        .floats = &.{null},
        .texts = &.{null},
        .bools = &.{null},
        .nulls = &.{true},
    };
    const null_row = Row{ .ptr = @ptrCast(@constCast(&null_data)), .vtable = &mock_vtable };
    const empty_str = try scanRowLenient([]const u8, allocator, null_row);
    try std.testing.expectEqualStrings("", empty_str);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try std.testing.expectEqual(std.json.Value.null, try scanRowLenientWithArena(std.json.Value, allocator, null_row, &arena));
    try std.testing.expectEqual(std.json.Value.null, try scanRowLenientWithArena(std.json.Value, allocator, mismatch_row, &arena));

    const json_data = MockRowData{
        .ints = &.{null},
        .floats = &.{null},
        .texts = &.{"{\"k\":1}"},
        .bools = &.{null},
        .nulls = &.{false},
    };
    const json_row = Row{ .ptr = @ptrCast(@constCast(&json_data)), .vtable = &mock_vtable };
    const val = try scanRowWithArena(std.json.Value, allocator, json_row, &arena);
    try std.testing.expectEqual(@as(i64, 1), val.object.get("k").?.integer);
}

test "scanRow enum checks text before int and zeroInit handles non-zero-based enums" {
    const allocator = std.testing.allocator;
    const Status = enum(u8) { active = 0, deleted = 1 };
    const NonZero = enum(u8) { first = 1, second = 2 };
    const Wrapper = struct {
        status: NonZero,
        payload: std.json.Value,
    };

    // Simulate SQLite returning both text "deleted" and coerced int 0:
    // enum scan must decode text "deleted" -> .deleted, NOT 0 -> .active.
    const text_coerced = MockRowData{
        .ints = &.{0},
        .floats = &.{null},
        .texts = &.{"deleted"},
        .bools = &.{null},
        .nulls = &.{false},
    };
    const row1 = Row{ .ptr = @ptrCast(@constCast(&text_coerced)), .vtable = &mock_vtable };
    try std.testing.expectEqual(Status.deleted, try scanRow(Status, allocator, row1));

    // Invalid text must fail with TypeMismatch even if getInt returns 0.
    const bad_text = MockRowData{
        .ints = &.{0},
        .floats = &.{null},
        .texts = &.{"bogus"},
        .bools = &.{null},
        .nulls = &.{false},
    };
    const row2 = Row{ .ptr = @ptrCast(@constCast(&bad_text)), .vtable = &mock_vtable };
    try std.testing.expectError(error.TypeMismatch, scanRow(Status, allocator, row2));

    // Numeric text still maps via fromInt.
    const num_text = MockRowData{
        .ints = &.{1},
        .floats = &.{null},
        .texts = &.{"1"},
        .bools = &.{null},
        .nulls = &.{false},
    };
    const row3 = Row{ .ptr = @ptrCast(@constCast(&num_text)), .vtable = &mock_vtable };
    try std.testing.expectEqual(Status.deleted, try scanRow(Status, allocator, row3));

    // zeroInit / zeroScalar / defaultInit must compile and succeed for non-zero-based enums & nested json.Value.
    const z = zeroInit(Wrapper);
    try std.testing.expectEqual(NonZero.first, z.status);
    try std.testing.expectEqual(std.json.Value.null, z.payload);
    try std.testing.expectEqual(NonZero.first, zeroScalar(NonZero));
}

test "scanRow and scanRowNoAlloc support f16 columns" {
    const allocator = std.testing.allocator;
    const HalfRow = struct {
        a: f16,
        b: ?f16,
        c: f32,
        d: f64,
    };

    const data = MockRowData{
        .ints = &.{ null, null, null, null },
        .floats = &.{ 1.5, null, -2.25, 3.125 },
        .texts = &.{ null, null, null, null },
        .bools = &.{ null, null, null, null },
        .nulls = &.{ false, true, false, false },
    };
    const row = Row{ .ptr = @ptrCast(@constCast(&data)), .vtable = &mock_vtable };

    const r1 = try scanRow(HalfRow, allocator, row);
    try std.testing.expectEqual(@as(f16, 1.5), r1.a);
    try std.testing.expectEqual(@as(?f16, null), r1.b);
    try std.testing.expectEqual(@as(f32, -2.25), r1.c);
    try std.testing.expectEqual(@as(f64, 3.125), r1.d);

    const r2 = try scanRowNoAlloc(HalfRow, row);
    try std.testing.expectEqual(@as(f16, 1.5), r2.a);
    try std.testing.expectEqual(@as(?f16, null), r2.b);
    try std.testing.expectEqual(@as(f32, -2.25), r2.c);
    try std.testing.expectEqual(@as(f64, 3.125), r2.d);

    // Scalar f16 scan directly through scanRow.
    const scalar_data = MockRowData{
        .ints = &.{null},
        .floats = &.{4.5},
        .texts = &.{null},
        .bools = &.{null},
        .nulls = &.{false},
    };
    const scalar_row = Row{ .ptr = @ptrCast(@constCast(&scalar_data)), .vtable = &mock_vtable };
    try std.testing.expectEqual(@as(f16, 4.5), try scanRow(f16, allocator, scalar_row));
}
