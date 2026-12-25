// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// Pluggable clock. The SDK never reads wall time directly; everything that
// needs a timestamp pulls from a Clock so tests get deterministic output.

const std = @import("std");
const builtin = @import("builtin");

pub const Clock = struct {
    ctx: ?*anyopaque,
    nowFn: *const fn (?*anyopaque) u64,

    pub fn now(self: Clock) u64 {
        return self.nowFn(self.ctx);
    }
};

/// Whether `std.c` provides `clock_gettime` and `nanosleep` for this system.
/// illumos, Haiku and Serenity are absent because `std.c` of Zig 0.16 does not
/// compile for them.
const has_libc_clock = switch (builtin.os.tag) {
    .driverkit,
    .ios,
    .maccatalyst,
    .macos,
    .tvos,
    .visionos,
    .watchos,
    .freebsd,
    .netbsd,
    .openbsd,
    .dragonfly,
    => true,
    else => false,
};

/// Wall-clock time in nanoseconds since the Unix epoch. Returns 0 if the OS
/// rejects the query; downstream code treats 0 as "no timestamp available"
/// and keeps going.
///
/// Systems without a clock source here always return 0. On freestanding and
/// UEFI targets programs must pass their own `Clock` and explicit timestamps.
/// On Emscripten, Haiku, illumos and Serenity only the API can be used, with
/// explicit timestamps: the tracer provider and the OTLP exporters do not
/// compile there for lack of a random source (see `id.zig`).
pub fn unixNanoNow() u64 {
    switch (builtin.os.tag) {
        .linux => {
            var ts: std.os.linux.timespec = undefined;
            if (std.os.linux.clock_gettime(.REALTIME, &ts) != 0) return 0;
            return unixNanoFromTimespec(ts.sec, ts.nsec);
        },
        .windows => return unixNanoFromFileTime(std.os.windows.ntdll.RtlGetSystemTimePrecise()),
        .wasi => {
            var ns: std.os.wasi.timestamp_t = undefined;
            if (std.os.wasi.clock_time_get(.REALTIME, 1, &ns) != .SUCCESS) return 0;
            return ns;
        },
        else => if (has_libc_clock) {
            var ts: std.c.timespec = undefined;
            if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
            return unixNanoFromTimespec(ts.sec, ts.nsec);
        } else return 0,
    }
}

fn unixNanoFromTimespec(sec: anytype, nsec: anytype) u64 {
    if (sec < 0) return 0;
    const sec_ns = std.math.mul(u64, @intCast(sec), std.time.ns_per_s) catch return 0;
    return sec_ns +| (if (nsec < 0) 0 else @as(u64, @intCast(nsec)));
}

const ns_per_filetime_tick = 100;
const unix_epoch_filetime_ticks = -std.time.epoch.windows * (std.time.ns_per_s / ns_per_filetime_tick);

/// Converts a Windows FILETIME (100 ns ticks since 1601-01-01 UTC). Times
/// before the Unix epoch become 0, times past the range of u64 its maximum.
fn unixNanoFromFileTime(ticks: i64) u64 {
    if (ticks <= unix_epoch_filetime_ticks) return 0;
    const unix_ticks: u64 = @intCast(ticks - unix_epoch_filetime_ticks);
    return unix_ticks *| ns_per_filetime_tick;
}

fn defaultNow(_: ?*anyopaque) u64 {
    return unixNanoNow();
}

pub const default: Clock = .{ .ctx = null, .nowFn = defaultNow };

/// Block the calling OS thread for `ns` nanoseconds. Used by export
/// pipelines to honor backoff between retries; never called from a
/// user hot path. EINTR is retried with the remaining duration.
///
/// Windows counts in timer ticks (15.6 ms unless a program asks for finer
/// ones), so a sleep there can end up to one tick early or late. Systems
/// without a clock source return at once; the retry loop's bounded attempt
/// count still prevents a permanent CPU spin.
pub fn sleepNs(ns: u64) void {
    if (ns == 0) return;
    switch (builtin.os.tag) {
        .linux => {
            var req: std.os.linux.timespec = .{
                .sec = @intCast(ns / std.time.ns_per_s),
                .nsec = @intCast(ns % std.time.ns_per_s),
            };
            var rem: std.os.linux.timespec = undefined;
            while (true) {
                const rc = std.os.linux.nanosleep(&req, &rem);
                if (rc == 0) return;
                // -EINTR returns as a non-zero usize; retry with rem.
                req = rem;
            }
        },
        .windows => {
            // Negative means relative, which changes to the wall clock do not affect.
            const interval = -filetimeTicksCeil(ns);
            // Not alertable, so nothing ends the wait early.
            _ = std.os.windows.ntdll.NtDelayExecution(.FALSE, &interval);
        },
        .wasi => sleepWasi(ns),
        else => if (has_libc_clock) {
            var req: std.c.timespec = .{
                .sec = @intCast(ns / std.time.ns_per_s),
                .nsec = @intCast(ns % std.time.ns_per_s),
            };
            var rem: std.c.timespec = undefined;
            while (std.c.nanosleep(&req, &rem) != 0) req = rem;
        },
    }
}

/// Rounds up, so that a short sleep does not become none at all.
fn filetimeTicksCeil(ns: u64) i64 {
    return @intCast(ns / ns_per_filetime_tick + @intFromBool(ns % ns_per_filetime_tick != 0));
}

fn sleepWasi(ns: u64) void {
    const wasi = std.os.wasi;
    const subscription: wasi.subscription_t = .{
        .userdata = 0,
        .u = .{
            .tag = .CLOCK,
            .u = .{ .clock = .{ .id = .MONOTONIC, .timeout = ns, .precision = 0, .flags = 0 } },
        },
    };
    var event: wasi.event_t = undefined;
    var event_count: usize = undefined;
    _ = wasi.poll_oneoff(&subscription, &event, 1, &event_count);
}

/// Deterministic clock used by tests and the golden harness.
pub const Fixed = struct {
    value: u64,

    pub fn init(value: u64) Fixed {
        return .{ .value = value };
    }

    pub fn clock(self: *Fixed) Clock {
        return .{ .ctx = self, .nowFn = fixedNow };
    }

    pub fn advance(self: *Fixed, by: u64) void {
        self.value +%= by;
    }
};

fn fixedNow(ctx: ?*anyopaque) u64 {
    const self: *Fixed = @ptrCast(@alignCast(ctx.?));
    return self.value;
}

/// Monotonically increasing stepped clock — each call returns prev + step.
pub const Stepped = struct {
    next: u64,
    step: u64,

    pub fn init(start: u64, step: u64) Stepped {
        return .{ .next = start, .step = step };
    }

    pub fn clock(self: *Stepped) Clock {
        return .{ .ctx = self, .nowFn = steppedNow };
    }
};

fn steppedNow(ctx: ?*anyopaque) u64 {
    const self: *Stepped = @ptrCast(@alignCast(ctx.?));
    const v = self.next;
    self.next +%= self.step;
    return v;
}

test "fixed clock returns constant" {
    var f = Fixed.init(42);
    const c = f.clock();
    try std.testing.expectEqual(@as(u64, 42), c.now());
    try std.testing.expectEqual(@as(u64, 42), c.now());
}

test "stepped clock advances each call" {
    var s = Stepped.init(100, 10);
    const c = s.clock();
    try std.testing.expectEqual(@as(u64, 100), c.now());
    try std.testing.expectEqual(@as(u64, 110), c.now());
    try std.testing.expectEqual(@as(u64, 120), c.now());
}

test "FILETIME converts to Unix nanoseconds" {
    const epoch: i64 = 116_444_736_000_000_000;
    try std.testing.expectEqual(@as(u64, 0), unixNanoFromFileTime(epoch));
    try std.testing.expectEqual(@as(u64, 100), unixNanoFromFileTime(epoch + 1));
    // 2009-07-25 23:00:00 UTC.
    try std.testing.expectEqual(@as(u64, 1_248_562_800 * std.time.ns_per_s), unixNanoFromFileTime(128_930_364_000_000_000));
}

test "FILETIME outside the Unix range is clamped" {
    try std.testing.expectEqual(@as(u64, 0), unixNanoFromFileTime(0));
    try std.testing.expectEqual(@as(u64, 0), unixNanoFromFileTime(std.math.minInt(i64)));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), unixNanoFromFileTime(std.math.maxInt(i64)));
}

test "timespec converts to Unix nanoseconds" {
    try std.testing.expectEqual(@as(u64, 1_500_000_000), unixNanoFromTimespec(@as(i64, 1), @as(i64, 500_000_000)));
    try std.testing.expectEqual(@as(u64, 0), unixNanoFromTimespec(@as(i64, -1), @as(i64, 0)));
    try std.testing.expectEqual(@as(u64, 0), unixNanoFromTimespec(@as(i64, std.math.maxInt(i64)), @as(i64, 0)));
}

test "sleep durations round up to whole ticks" {
    try std.testing.expectEqual(@as(i64, 1), filetimeTicksCeil(1));
    try std.testing.expectEqual(@as(i64, 1), filetimeTicksCeil(100));
    try std.testing.expectEqual(@as(i64, 2), filetimeTicksCeil(101));
    try std.testing.expectEqual(@as(i64, 184_467_440_737_095_517), filetimeTicksCeil(std.math.maxInt(u64)));
}
