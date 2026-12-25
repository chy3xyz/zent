//! Wall-clock readings — the public `zent.walltime`.
//!
//! Zig 0.17 removed the wall-clock readers from `std.time`, and the library
//! answered one need at a time: `driver.monotonicNs` grew a `CLOCK_REALTIME`
//! fallback, `outbox` a `gettimeofday`-based `nowMs`, `pool` a libc `time()`
//! `unixTimestamp`. Meanwhile `sql_logger.nowUs` is deliberately **monotonic**
//! (it measures query durations, see v0.83), so the consumers who had been
//! calling it for a stored `created_at` were left stamping uptime microseconds
//! with no public replacement. This module is that replacement: one
//! `CLOCK_REALTIME` read, one failure policy, four unit adapters, and the three
//! private readers above now delegate here.
//!
//! It sits in `src/sql/` because two of the three readers it replaces do
//! (`driver.zig`, `pool.zig`), and it is exported at the top level as
//! `zent.walltime` because a consumer needs it without reaching into the
//! driver.
//!
//! **This is the wall clock.** NTP, a leap second or a manual `date` steps it,
//! and it can be rolled *backwards*, so the difference of two readings is not a
//! duration. For durations and deadlines use the monotonic clock —
//! `zent.sql_logger.nowUs()` or `zent.sql_driver.monotonicNs()`.
//!
//! Failure policy: a failed `clock_gettime` answers **0** and warns — the same
//! shape `driver.monotonicNs` documents for its own fallback, rather than a
//! second answer (`null`, `-1`) for the same syscall. Note that 0 is the Unix
//! epoch and not "now": a caller that must not confuse the two has to read the
//! clock itself.

const std = @import("std");
const builtin = @import("builtin");
const zent_log = @import("../base/log.zig");

const FILETIME = extern struct {
    dwLowDateTime: u32,
    dwHighDateTime: u32,
};

const win32 = if (builtin.target.os.tag == .windows) struct {
    extern "kernel32" fn GetSystemTimePreciseAsFileTime(lpSystemTimeAsFileTime: *FILETIME) callconv(.winapi) void;
} else struct {};

/// 100ns ticks between Windows FILETIME epoch (1601-01-01) and Unix epoch (1970-01-01).
const windows_epoch_ticks: u64 = 116_444_736_000_000_000;

fn timespecToNs(sec: i64, nsec: i64) ?i64 {
    const sec_ns = std.math.mul(i64, sec, std.time.ns_per_s) catch return null;
    return std.math.add(i64, sec_ns, nsec) catch return null;
}

fn filetimeTicksToUnixNs(ticks: u64) ?i64 {
    const diff_ticks: i128 = @as(i128, ticks) - @as(i128, windows_epoch_ticks);
    return std.math.cast(i64, diff_ticks * 100);
}

fn filetimeTicksToUnixSecs(ticks: u64) ?i64 {
    const diff_ticks: i128 = @as(i128, ticks) - @as(i128, windows_epoch_ticks);
    return std.math.cast(i64, @divTrunc(diff_ticks, 10_000_000));
}

/// Read the wall clock as nanoseconds since the Unix epoch, or null when the
/// syscall fails or the result overflows `i64`.
fn readRealtimeNs() ?i64 {
    if (comptime builtin.target.os.tag == .windows) {
        var ft: FILETIME = undefined;
        win32.GetSystemTimePreciseAsFileTime(&ft);
        const ticks: u64 = (@as(u64, ft.dwHighDateTime) << 32) | @as(u64, ft.dwLowDateTime);
        return filetimeTicksToUnixNs(ticks);
    } else {
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) return null;
        return timespecToNs(@as(i64, ts.sec), @as(i64, ts.nsec));
    }
}

/// Read the wall clock as whole seconds since the Unix epoch without going
/// through `sec * 1e9 / 1e9` (which overflows `i64` past year 2262).
fn readRealtimeSecs() ?i64 {
    if (comptime builtin.target.os.tag == .windows) {
        var ft: FILETIME = undefined;
        win32.GetSystemTimePreciseAsFileTime(&ft);
        const ticks: u64 = (@as(u64, ft.dwHighDateTime) << 32) | @as(u64, ft.dwLowDateTime);
        return filetimeTicksToUnixSecs(ticks);
    } else {
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) return null;
        return @as(i64, ts.sec);
    }
}

/// The one failure path: warn, then answer the epoch.
fn failed() i64 {
    zent_log.warn("clock_gettime(CLOCK_REALTIME) failed; wall-clock reads answer 0 (the Unix epoch)", .{});
    return 0;
}

/// Nanoseconds since the Unix epoch on the wall clock. The primitive the other
/// three units are truncated from, and what `driver.monotonicNs` falls back to
/// when `CLOCK_MONOTONIC` is unavailable.
pub fn nowNanos() i64 {
    return readRealtimeNs() orelse failed();
}

/// Microseconds since the Unix epoch on the wall clock.
pub fn nowMicros() i64 {
    return @divTrunc(nowNanos(), std.time.ns_per_us);
}

/// Milliseconds since the Unix epoch on the wall clock — the unit
/// `outbox.nowMs` stamps `created_at` and `claimed_at` with.
pub fn nowMilli() i64 {
    return @divTrunc(nowNanos(), std.time.ns_per_ms);
}

/// The fail-closed form of `nowMilli`, for a caller for whom **0 is not a
/// timestamp**. `nowMilli` answers 0 and warns on a failed syscall because that
/// is the driver's fallback shape; an outbox cannot accept it: `created_at` of 0
/// sorts a row behind every other row forever, and `requeueStale`'s age test
/// (`claimed_at < now - older_than_secs * 1000`) would then match every
/// never-claimed row on the next sweep — i.e. a transient clock failure turns
/// into a permanently mis-ordered queue. So this variant returns
/// `error.ClockUnavailable` and the outbox propagates it instead of writing an
/// epoch it did not read.
pub const ClockError = error{ClockUnavailable};

pub fn nowMilliChecked() ClockError!i64 {
    const ns = readRealtimeNs() orelse {
        _ = failed(); // the one warning, in the same words as everywhere else
        return error.ClockUnavailable;
    };
    return @divTrunc(ns, std.time.ns_per_ms);
}

/// Whole seconds since the Unix epoch on the wall clock — the unit
/// `pool.unixTimestamp` measures connection age in, the unit the migration
/// history's `applied_at` is written in, and the unit zent's `.time` columns
/// (and the `TimeMixin` audit columns) store.
pub fn nowSecs() i64 {
    return readRealtimeSecs() orelse failed();
}

/// True when the reading is where this module expects one: far enough from 0
/// that a monotonic reading, the epoch or a negative is excluded.
fn isEpochScale(ns: i64) bool {
    return ns >= 1_600_000_000 * std.time.ns_per_s and ns <= 4_000_000_000 * std.time.ns_per_s;
}

test "wall-clock readings are epoch-scale and unit-consistent" {
    // A plausible *window*, not a pinned value: the wall clock is whatever the
    // machine's is, so asserting "2026" would fail on a host with a wrong clock
    // and prove nothing about this module. 2020..2096 is wide enough that only
    // a wrong source falls outside it — a monotonic reading (boot-relative,
    // seconds), 0 (the failure answer), or a negative.
    const secs = nowSecs();
    try std.testing.expect(isEpochScale(secs * std.time.ns_per_s));

    // Units, not values: bracket each coarser unit with `nowNanos()` so OS
    // scheduling jitter between two syscalls (common on virtualised CI runners,
    // where a 2µs fixed window flakes) cannot cause false failures, while a
    // swapped unit (three orders of magnitude off) or wrong truncation unit
    // still fails deterministically. Allow 1ms for NTP backward step.
    const nanos = nowNanos();
    try std.testing.expect(isEpochScale(nanos));
    try std.testing.expect(@abs(nanos - secs * std.time.ns_per_s) < 2 * std.time.ns_per_s);

    const us_before = nowNanos();
    const micros_ns = nowMicros() * std.time.ns_per_us;
    const us_after = nowNanos();
    try std.testing.expect(micros_ns >= us_before - std.time.ns_per_ms);
    try std.testing.expect(micros_ns <= us_after + std.time.ns_per_ms);

    const ms_before = nowNanos();
    const millis_ns = nowMilli() * std.time.ns_per_ms;
    const ms_after = nowNanos();
    try std.testing.expect(millis_ns >= ms_before - 2 * std.time.ns_per_ms);
    try std.testing.expect(millis_ns <= ms_after + 2 * std.time.ns_per_ms);
}

test "the wall clock does not step backwards between two consecutive reads" {
    // Consecutive reads of one clock can only decrease if the clock was
    // *stepped* (NTP correction, a manual `date`, a leap second), which is a
    // property of the machine rather than of this module — so the tolerance is
    // exactly that step and no more. Without it the test would be flaky on a
    // host whose clock was just corrected, and a flaky test is worse than none;
    // with it, a clock wired to the wrong source still fails (a monotonic
    // reading is seconds, not epoch-scale, so the test above catches it).
    const before = nowNanos();
    const after = nowNanos();
    try std.testing.expect(after >= before - std.time.ns_per_ms);

    // Whole-unit truncation keeps the same order, which is what the
    // `staleCutoffMs` / pool-age callers rely on.
    const before_ms = nowMilli();
    const after_ms = nowMilli();
    try std.testing.expect(after_ms >= before_ms - 1);

    const before_s = nowSecs();
    const after_s = nowSecs();
    try std.testing.expect(after_s >= before_s - 1);
}

test "nowMilliChecked answers in milliseconds, not nanoseconds" {
    // The one way this wrapper can be wrong without looking wrong: dropping the
    // unit conversion. `requeueStale`'s age test is in the same unit, so a
    // nanosecond answer would call every claimed row stale.
    const checked = try nowMilliChecked();
    const plain = nowMilli();
    const delta = if (checked > plain) checked - plain else plain - checked;
    // Two reads of the same clock may legitimately differ by a tick, never by
    // a second: an ns-vs-ms mix-up is three orders of magnitude apart.
    try std.testing.expect(delta < 1000);
}

test "timespecToNs and Windows FILETIME helpers guard against i64 overflow" {
    // Overflowing seconds must return null instead of panicking in safe builds.
    try std.testing.expectEqual(@as(?i64, null), timespecToNs(std.math.maxInt(i64), 0));
    try std.testing.expectEqual(@as(?i64, null), timespecToNs(std.math.minInt(i64), 0));
    const max_whole_sec = @divTrunc(std.math.maxInt(i64), std.time.ns_per_s);
    try std.testing.expectEqual(@as(?i64, null), timespecToNs(max_whole_sec, std.time.ns_per_s - 1));
    try std.testing.expectEqual(@as(?i64, 1_700_000_000 * std.time.ns_per_s + 123), timespecToNs(1_700_000_000, 123));

    // Windows FILETIME at Unix epoch (1970-01-01T00:00:00Z) maps to 0.
    try std.testing.expectEqual(@as(?i64, 0), filetimeTicksToUnixNs(windows_epoch_ticks));
    try std.testing.expectEqual(@as(?i64, 0), filetimeTicksToUnixSecs(windows_epoch_ticks));

    // 1.5 seconds after Unix epoch.
    const t_1_5s = windows_epoch_ticks + 15_000_000;
    try std.testing.expectEqual(@as(?i64, 1_500_000_000), filetimeTicksToUnixNs(t_1_5s));
    try std.testing.expectEqual(@as(?i64, 1), filetimeTicksToUnixSecs(t_1_5s));

    // Pre-1970 FILETIME produces negative Unix timestamps without unsigned underflow.
    try std.testing.expectEqual(@as(?i64, -1_000_000_000), filetimeTicksToUnixNs(windows_epoch_ticks - 10_000_000));
    try std.testing.expectEqual(@as(?i64, -1), filetimeTicksToUnixSecs(windows_epoch_ticks - 10_000_000));

    // Far-future FILETIME overflows i64 ns (returns null) but still converts cleanly to i64 seconds.
    try std.testing.expectEqual(@as(?i64, null), filetimeTicksToUnixNs(std.math.maxInt(u64)));
    try std.testing.expect(filetimeTicksToUnixSecs(std.math.maxInt(u64)) != null);
}
