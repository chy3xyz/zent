//! Shared helpers for generated entity builders (`CreateBuilder`,
//! `UpdateBuilder`, `BulkInsertBuilder`, `BulkUpdateBuilder`, `QueryBuilder`).

const std = @import("std");

fn OptionChild(comptime T: type) type {
    return if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
}

/// Unwrap an option field that may be written either as a bare value or as an
/// optional (`null` = option not set). Returns `null` when an optional field
/// is `null`; a non-optional value is promoted.
pub fn optionValue(comptime T: type, value: T) ?OptionChild(T) {
    if (comptime @typeInfo(T) == .optional) return value;
    return value;
}

/// Set several fields on a builder from a struct value.
///
/// Accepted shape: a struct value — an anonymous struct literal or a named
/// struct — whose field names are the entity's field names. Each field
/// delegates to the builder's `setFieldValue`, so compile-time name/type
/// validation, immutable-field rejection (`UpdateBuilder`), JSON/vector
/// encoding, and owned-string cleanup stay in `setFieldValue`. An empty struct
/// is a no-op.
///
/// Fields are applied in struct declaration order. On error, fields already
/// applied remain on the builder; discard/deinit the builder on error, the
/// same contract as repeated `setFieldValue` calls.
///
/// `BulkInsertBuilder.setFields` applies to the current row (the builder starts
/// with one row; call `Next()` between rows), just as for `setFieldValue`.
pub fn setFields(builder: anytype, fields: anytype) !void {
    const Fields = @TypeOf(fields);
    comptime {
        switch (@typeInfo(Fields)) {
            .@"struct" => {},
            else => @compileError("setFields expects a struct of field values, got " ++ @typeName(Fields)),
        }
    }
    inline for (@typeInfo(Fields).@"struct".field_names) |name| {
        _ = try builder.setFieldValue(name, @field(fields, name));
    }
}
