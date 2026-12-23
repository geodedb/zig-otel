// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// A point in time by which the work of the current thread has to end.
//
// `forceFlush` and shutdown have one limit for everything they do, but reach
// the network through exporter functions that take no limit, some of them
// written by users of the SDK. They therefore set the limit for their
// thread, and whatever waits below them asks for it with `current`.
//
// A thread can also follow a `Deadline`, which other threads may bring
// forward. That is how shutdown ends an export that is already running. Waits
// look at it every `poll_ms`, so nobody has to know who is waiting.

const std = @import("std");
const sync = @import("sync.zig");

/// What a provider may spend on its last exports when it is shut down.
pub const shutdown_timeout_ms: u64 = 5_000;

/// How long a wait may overlook that its `Deadline` was brought forward.
pub const poll_ms: u64 = 20;

/// A limit that every thread may shorten, but nobody can extend.
pub const Deadline = struct {
    awake_ns: std.atomic.Value(i64) = .init(never),

    const never = std.math.maxInt(i64);

    pub fn init(limit: std.Io.Timeout) Deadline {
        return .{ .awake_ns = .init(toNs(limit)) };
    }

    pub fn shorten(self: *Deadline, limit: std.Io.Timeout) void {
        _ = self.awake_ns.fetchMin(toNs(limit), .acq_rel);
    }

    pub fn get(self: *const Deadline) std.Io.Timeout {
        const ns = self.awake_ns.load(.acquire);
        if (ns == never) return .none;
        return .{ .deadline = .{ .raw = .{ .nanoseconds = ns }, .clock = .awake } };
    }

    fn toNs(limit: std.Io.Timeout) i64 {
        return if (limit == .none) never else std.math.lossyCast(i64, limit.deadline.raw.nanoseconds);
    }
};

threadlocal var fixed: std.Io.Timeout = .none;
threadlocal var followed: ?*const Deadline = null;

/// The limit of the current thread, `.none` or a deadline. Ask again after
/// waiting: it may come forward.
pub fn current() std.Io.Timeout {
    return if (followed) |deadline| earliest(fixed, deadline.get()) else fixed;
}

/// Restores the previous limit with `end`.
pub const Scope = struct {
    fixed: std.Io.Timeout,
    followed: ?*const Deadline,

    pub fn end(self: Scope) void {
        fixed = self.fixed;
        followed = self.followed;
    }
};

/// Limit the current thread to `timeout_ms` from now. An earlier limit that
/// is already set stays in force.
pub fn start(timeout_ms: u64) Scope {
    const scope: Scope = .{ .fixed = fixed, .followed = followed };
    fixed = earliest(fixed, after(timeout_ms));
    return scope;
}

/// Limit the current thread to `deadline`, wherever it moves. One that the
/// thread already follows stays in force as it is now.
pub fn follow(deadline: *const Deadline) Scope {
    const scope: Scope = .{ .fixed = fixed, .followed = followed };
    fixed = current();
    followed = deadline;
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

/// When a wait until `deadline` has to look at the thread's limit again.
pub fn nextCheck(deadline: std.Io.Timeout) std.Io.Timeout {
    return if (followed == null) deadline else earliest(deadline, after(poll_ms));
}

/// Wait for `event`. False when `deadline` or the limit of the thread passed
/// first. Other wake-ups, for example by a signal, do not end the wait.
pub fn waitUntil(event: *std.Io.Event, deadline: std.Io.Timeout) bool {
    const io = sync.io();
    var canceled = false;
    // The caller may run in a task that is canceled. The wait is short, so it
    // goes on, and the next cancelation point of the task sees the request.
    defer if (canceled) io.recancel();
    while (!event.isSet()) {
        const limit = earliest(deadline, current());
        if (hasPassed(limit)) return false;
        event.waitTimeout(io, nextCheck(limit)) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => canceled = true,
        };
    }
    return true;
}

/// Sleep for `ns`. False when the limit of the thread passed first.
pub fn sleep(ns: u64) bool {
    const io = sync.io();
    const wake: std.Io.Timeout = .{ .deadline = .{
        .raw = std.Io.Clock.awake.now(io).addDuration(.fromNanoseconds(ns)),
        .clock = .awake,
    } };
    var canceled = false;
    defer if (canceled) io.recancel();
    while (!hasPassed(wake)) {
        const limit = current();
        if (hasPassed(limit)) return false;
        nextCheck(earliest(wake, limit)).sleep(io) catch |err| switch (err) {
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

test "a followed deadline comes forward for a thread that waits already" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var deadline: Deadline = .{};
    const Waiter = struct {
        started: std.Io.Event = .unset,
        completed: bool = true,

        fn run(self: *@This(), limit: *const Deadline, sleeps: bool) void {
            const scope = follow(limit);
            defer scope.end();
            self.started.set(sync.io());
            var never: std.Io.Event = .unset;
            self.completed = if (sleeps) sleep(std.time.ns_per_hour) else waitUntil(&never, .none);
        }
    };
    var waiters = [_]Waiter{ .{}, .{} };
    var threads: [2]std.Thread = undefined;
    for (&threads, &waiters, 0..) |*thread, *waiter, i| {
        thread.* = try std.Thread.spawn(.{}, Waiter.run, .{ waiter, &deadline, i == 1 });
    }
    for (&waiters) |*waiter| waiter.started.waitUncancelable(sync.io());
    deadline.shorten(after(0));
    for (threads) |thread| thread.join();
    for (waiters) |waiter| try std.testing.expect(!waiter.completed);
    // Nobody can put it off again.
    deadline.shorten(after(60_000));
    try std.testing.expect(hasPassed(deadline.get()));
}

test "sleep ends early only at the limit" {
    try std.testing.expect(sleep(1));
    const scope = start(0);
    defer scope.end();
    try std.testing.expect(!sleep(std.time.ns_per_hour));
}
