// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// A point in time by which the work of the current thread has to end.
//
// `forceFlush` and shutdown have one limit for everything they do, but reach
// the network through exporter functions that take no limit, some of them
// written by users of the SDK. They therefore set the limit for their
// thread, and the OTLP exporters observe it in addition to their own timeout.

const std = @import("std");
const sync = @import("sync.zig");

/// What a provider may spend on its last exports when it is shut down.
pub const shutdown_timeout_ms: u64 = 5_000;

threadlocal var limit: std.Io.Timeout = .none;

/// The limit of the current thread, `.none` or a deadline.
pub fn current() std.Io.Timeout {
    return limit;
}

/// Restores the previous limit with `end`.
pub const Scope = struct {
    previous: std.Io.Timeout,

    pub fn end(self: Scope) void {
        limit = self.previous;
    }
};

/// Limit the current thread to `timeout_ms` from now. An earlier limit that
/// is already set stays in force.
pub fn start(timeout_ms: u64) Scope {
    return startUntil(after(timeout_ms));
}

pub fn startUntil(deadline: std.Io.Timeout) Scope {
    const scope: Scope = .{ .previous = limit };
    limit = earliest(limit, deadline);
    return scope;
}

/// The point in time `timeout_ms` from now.
pub fn after(timeout_ms: u64) std.Io.Timeout {
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(std.math.lossyCast(i64, timeout_ms)),
        .clock = .awake,
    } };
    return timeout.toDeadline(sync.io());
}

/// The earlier of two limits made by this file.
pub fn earliest(a: std.Io.Timeout, b: std.Io.Timeout) std.Io.Timeout {
    if (a == .none) return b;
    if (b == .none) return a;
    return if (a.deadline.raw.nanoseconds <= b.deadline.raw.nanoseconds) a else b;
}

/// Nanoseconds until `deadline`, 0 when it has passed.
pub fn remainingNs(deadline: std.Io.Timeout) u64 {
    const left = deadline.toDurationFromNow(sync.io()) orelse return std.math.maxInt(u64);
    return std.math.lossyCast(u64, left.raw.nanoseconds);
}

/// Like `remainingNs`, in milliseconds and rounded up.
pub fn remainingMs(deadline: std.Io.Timeout) u64 {
    const ns = remainingNs(deadline);
    return ns / std.time.ns_per_ms + @intFromBool(ns % std.time.ns_per_ms != 0);
}

pub fn hasPassed(deadline: std.Io.Timeout) bool {
    return remainingNs(deadline) == 0;
}

/// Wait for `event`. False when `deadline` passed first. Other wake-ups, for
/// example by a signal, do not end the wait.
pub fn waitUntil(event: *std.Io.Event, deadline: std.Io.Timeout) bool {
    const io = sync.io();
    var canceled = false;
    // The caller may run in a task that is canceled. The wait is short, so it
    // goes on, and the next cancelation point of the task sees the request.
    defer if (canceled) io.recancel();
    while (!event.isSet()) {
        if (hasPassed(deadline)) return false;
        event.waitTimeout(io, deadline) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => canceled = true,
        };
    }
    return true;
}

test "the earliest limit is in force until its scope ends" {
    try std.testing.expectEqual(std.Io.Timeout.none, current());
    const outer = start(0);
    {
        const inner = start(60_000);
        defer inner.end();
        try std.testing.expect(hasPassed(current()));
    }
    outer.end();
    try std.testing.expectEqual(std.Io.Timeout.none, current());
    try std.testing.expect(!hasPassed(current()));
    try std.testing.expect(remainingMs(after(60_000)) > 50_000);
}
