//! AI-friendly diagnostics for `error.UnknownField`.
//!
//! A typo in a runtime field name (an interceptor's `whereEq`, an EntQL filter,
//! a dynamic column) used to come back as a bare `error.UnknownField`. These
//! helpers emit a warning naming the entity and the closest declared field or
//! physical `column_name`, so a human or an AI can fix it in one step. Pure
//! data + `zent_log.warn`; no allocation and no change to the error value.

const std = @import("std");
const zent_log = @import("../base/log.zig");
const TypeInfo = @import("../ir.zig").TypeInfo;

const max_name_len = 96;

/// Bounded Levenshtein distance; returns `maxInt(usize)` for names longer than
/// `max_name_len` so this diagnostic never allocates on the error path.
fn distance(a: []const u8, b: []const u8) usize {
    if (a.len > max_name_len or b.len > max_name_len) return std.math.maxInt(usize);
    var prev: [max_name_len + 1]usize = undefined;
    var curr: [max_name_len + 1]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        curr[0] = i + 1;
        for (b, 0..) |cb, j| {
            const cost: usize = if (ca == cb) 0 else 1;
            curr[j + 1] = @min(
                @min(prev[j + 1] + 1, curr[j] + 1),
                prev[j] + cost,
            );
        }
        @memcpy(prev[0 .. b.len + 1], curr[0 .. b.len + 1]);
    }
    return prev[b.len];
}

/// Closest candidate within a tolerance (≤ 3 edits or ≤ half the needle's
/// length); `null` when nothing is close enough to be a plausible typo.
pub fn closestName(candidates: []const []const u8, needle: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_dist: usize = std.math.maxInt(usize);
    for (candidates) |cand| {
        const d = distance(cand, needle);
        if (d < best_dist) {
            best_dist = d;
            best = cand;
        }
    }
    if (best == null) return null;
    if (best_dist <= 3 or best_dist <= needle.len / 2) return best;
    return null;
}

/// Warn with the closest declared field/column name before returning
/// `error.UnknownField` from a runtime field-name sink. `context` names the
/// call site (e.g. "interceptor whereEq").
pub fn warnUnknownField(comptime info: TypeInfo, field_name: []const u8, context: []const u8) void {
    var best: ?[]const u8 = null;
    var best_dist: usize = std.math.maxInt(usize);
    inline for (info.fields) |f| {
        for ([_][]const u8{ f.name, f.column_name }) |cand| {
            const d = distance(cand, field_name);
            if (d < best_dist) {
                best_dist = d;
                best = cand;
            }
        }
    }
    if (best) |hint| {
        if (best_dist <= 3 or best_dist <= field_name.len / 2) {
            zent_log.warn("zent: unknown field '{s}' on '{s}' ({s}); did you mean '{s}'?", .{
                field_name, info.name, context, hint,
            });
            return;
        }
    }
    zent_log.warn("zent: unknown field '{s}' on '{s}' ({s})", .{
        field_name, info.name, context,
    });
}

test "closestName suggests near-miss field names and stays silent on unrelated ones" {
    const names = [_][]const u8{ "id", "tenant_id", "created_at", "email" };
    try std.testing.expectEqualStrings("tenant_id", closestName(&names, "tenat_id").?);
    try std.testing.expectEqualStrings("created_at", closestName(&names, "created_ad").?);
    try std.testing.expectEqual(@as(?[]const u8, null), closestName(&names, "zzzzzzzz"));
    // Overlong names never allocate and simply answer "no suggestion".
    var long_buf: [120]u8 = @splat('x');
    try std.testing.expectEqual(@as(?[]const u8, null), closestName(&names, long_buf[0..]));
}
