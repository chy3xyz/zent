//! Exact fixed-point decimal text ↔ integer helpers — no `f64` involved.
//!
//! `field.Decimal` scans into a Zig string slice of exact decimal wire text
//! (e.g. `"123.45"`). Business arithmetic belongs on integers (cents / scaled
//! ints), never `std.fmt.parseFloat(f64)` multiplied by 100 (float rounding is
//! how `"0.1" + "0.2"` stops equalling `"0.3"`).

const std = @import("std");

pub const DecimalError = error{
    InvalidDecimal,
    PrecisionOverflow,
    OutOfRange,
};

/// Parse a decimal string into an `i128` scaled by `scale` decimal places
/// (`scale` in `0..18`). Grammar: optional `+`/`-`, integer digits, optional
/// `.` + fractional digits. Fractional digits beyond `scale` must be zero
/// (exact truncation of trailing zeros only); otherwise returns
/// `error.PrecisionOverflow`. Malformed text → `error.InvalidDecimal`.
pub fn parseScaledInt(comptime scale: usize, s: []const u8) DecimalError!i128 {
    comptime {
        if (scale > 18) @compileError("decimal scale must be in 0..18");
    }
    var i: usize = 0;
    var neg = false;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) {
        neg = s[i] == '-';
        i += 1;
    }
    var int_part: i128 = 0;
    var int_digits: usize = 0;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
        const d: i128 = s[i] - '0';
        int_part = std.math.mul(i128, int_part, 10) catch return error.PrecisionOverflow;
        int_part = std.math.add(i128, int_part, d) catch return error.PrecisionOverflow;
        int_digits += 1;
    }
    var frac_part: i128 = 0;
    var frac_digits: usize = 0;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
            if (frac_digits < scale) {
                const d: i128 = s[i] - '0';
                frac_part = std.math.mul(i128, frac_part, 10) catch return error.PrecisionOverflow;
                frac_part = std.math.add(i128, frac_part, d) catch return error.PrecisionOverflow;
            } else if (s[i] != '0') {
                // Non-zero digit beyond the requested scale cannot be kept exactly.
                return error.PrecisionOverflow;
            }
            frac_digits += 1;
        }
    }
    if (i != s.len) return error.InvalidDecimal;
    if (int_digits == 0) return error.InvalidDecimal;

    var scaled = int_part;
    for (0..scale) |_| {
        scaled = std.math.mul(i128, scaled, 10) catch return error.PrecisionOverflow;
    }
    // Pad frac_part to `scale` digits (frac_digits may exceed `scale` with zeros).
    const kept_frac_digits = @min(frac_digits, scale);
    for (kept_frac_digits..scale) |_| {
        frac_part = std.math.mul(i128, frac_part, 10) catch return error.PrecisionOverflow;
    }
    scaled = std.math.add(i128, scaled, frac_part) catch return error.PrecisionOverflow;
    if (neg) {
        return std.math.negate(scaled) catch return error.PrecisionOverflow;
    }
    return scaled;
}

/// Parse an exact decimal amount into integer cents (2 decimal places, `i64`).
pub fn parseCents(s: []const u8) DecimalError!i64 {
    const v = try parseScaledInt(2, s);
    return std.math.cast(i64, v) orelse error.OutOfRange;
}

/// Format an integer scaled by `scale` decimal places (`0..18`) back into a
/// decimal string, e.g. `(scale = 2, 123)` → `"1.23"`. Caller frees with
/// `allocator.free()`.
pub fn formatScaledInt(allocator: std.mem.Allocator, scale: usize, value: i128) (std.mem.Allocator.Error || error{InvalidDecimal})![]u8 {
    if (scale > 18) return error.InvalidDecimal;
    const mag: u128 = if (value < 0) blk: {
        // Avoid negating minInt(i128).
        break :blk @as(u128, @intCast(-(value + 1))) + 1;
    } else @intCast(value);

    var digits_buf: [40]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{mag}) catch unreachable;

    // Ensure at least scale+1 digits for the integer-part `0`.
    var zeros: [18]u8 = undefined;
    const pad_len = if (digits.len <= scale) scale + 1 - digits.len else 0;
    @memset(zeros[0..pad_len], '0');

    const total_len = pad_len + digits.len;
    var padded: [40]u8 = undefined;
    @memcpy(padded[0..pad_len], zeros[0..pad_len]);
    @memcpy(padded[pad_len..total_len], digits);

    const int_len = total_len - scale;
    if (scale == 0) {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ if (value < 0) "-" else "", padded[0..int_len] });
    }
    return std.fmt.allocPrint(allocator, "{s}{s}.{s}", .{
        if (value < 0) "-" else "",
        padded[0..int_len],
        padded[int_len..total_len],
    });
}

/// Format integer cents back into a two-decimal string (`1234` → `"12.34"`).
pub fn formatCents(allocator: std.mem.Allocator, cents: i64) ![]u8 {
    return formatScaledInt(allocator, 2, cents);
}

test "Decimal parse/scale round-trips exactly without float" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // "0.1" + "0.2" == "0.30" in integer cents.
    const a = try parseCents("0.1");
    const b = try parseCents("0.2");
    try testing.expectEqual(@as(i64, 30), a + b);
    const sum_text = try formatCents(allocator, a + b);
    defer allocator.free(sum_text);
    try testing.expectEqualStrings("0.30", sum_text);

    // Trailing zeros beyond scale truncate exactly; non-zero ones refuse.
    try testing.expectEqual(@as(i128, 123), try parseScaledInt(2, "1.230"));
    try testing.expectError(error.PrecisionOverflow, parseScaledInt(2, "1.234"));

    // Negatives and zero padding.
    try testing.expectEqual(@as(i64, -1234), try parseCents("-12.34"));
    const neg = try formatCents(allocator, -5);
    defer allocator.free(neg);
    try testing.expectEqualStrings("-0.05", neg);

    try testing.expectEqual(@as(i128, 5), try parseScaledInt(0, "5"));
    const whole = try formatScaledInt(allocator, 0, -42);
    defer allocator.free(whole);
    try testing.expectEqualStrings("-42", whole);

    // Bad formats and overflow.
    for ([_][]const u8{ "", "-", ".5", "abc", "1.2x", "1 2" }) |bad| {
        try testing.expectError(error.InvalidDecimal, parseScaledInt(2, bad));
    }
    const huge = "99999999999999999999999999999999999999999999999.99";
    try testing.expectError(error.PrecisionOverflow, parseCents(huge));
    try testing.expectError(error.OutOfRange, parseCents("9223372036854775808.00"));

    // OOM on formatting never leaks.
    try testing.checkAllAllocationFailures(allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            const s = try formatScaledInt(alloc, 2, 12345);
            defer alloc.free(s);
        }
    }.run, .{});
}
