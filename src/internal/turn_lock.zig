// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// A mutex that threads get in the order in which they came, and that they
// stop waiting for at their time limit.
//
// A plain mutex goes to whichever thread asks at the right moment. Threads
// that keep asking, such as producers of spans, then get it again and again,
// and `forceFlush` waits longer than its limit although each export is short.

const std = @import("std");
const builtin = @import("builtin");
const fork_token = @import("fork_token.zig");
const sync = @import("sync.zig");
const time_limit = @import("time_limit.zig");

/// The address of this variable stands for the thread.
threadlocal var this_thread: u8 = 0;

/// Must not be locked again by the thread that has it.
pub const TurnLock = struct {
    guard: Guard = .{},
    /// The process that the fields below are about. `fork` copies them, but
    /// none of the threads they name except the one that called it, so a child
    /// starts anew. A thread that had the lock when it called `fork` does not
    /// have it in the child.
    process: usize = 0,
    holder: ?*const u8 = null,
    first: ?*Waiter = null,
    last: ?*Waiter = null,
    /// The lock was in use before a `fork`, so a thread may unlock what only
    /// its counterpart in the parent has.
    forked: bool = false,
    /// Threads that still use what the lock belongs to, for its owner.
    users: u32 = 0,
    /// How long `lockInTime` waits on a thread without a time limit. Set it
    /// before the first use.
    wait_ms: u64 = default_wait_ms,

    pub const default_wait_ms: u64 = 5_000;

    /// Lives on the stack of its thread, and is only touched under `guard`
    /// once it is in the queue.
    const Waiter = struct {
        thread: *const u8,
        next: ?*Waiter = null,
        turn: std.Io.Event = .unset,
    };

    /// False when the time limit of the thread passed first, or `wait_ms` if
    /// it has none: what holds the lock may wait for this very thread.
    pub fn lockInTime(self: *TurnLock) bool {
        const limit = if (time_limit.current() == .none) time_limit.after(self.wait_ms) else .none;
        var waiter: Waiter = .{ .thread = &this_thread };
        if (self.takeOrQueue(&waiter)) return true;
        _ = time_limit.waitUntil(&waiter.turn, limit);
        self.open();
        defer self.close();
        // It may have come just after the limit.
        if (waiter.turn.isSet()) return true;
        self.remove(&waiter);
        return false;
    }

    /// Wait for as long as it takes.
    pub fn lock(self: *TurnLock) void {
        var waiter: Waiter = .{ .thread = &this_thread };
        if (self.takeOrQueue(&waiter)) return;
        waiter.turn.waitUncancelable(sync.io());
        // The other thread may still be using `waiter`.
        self.open();
        self.close();
    }

    pub fn unlock(self: *TurnLock) void {
        self.open();
        defer self.close();
        self.unlockOpened();
    }

    /// `unlock` for a caller that has called `open`.
    pub fn unlockOpened(self: *TurnLock) void {
        if (self.holder != &this_thread) {
            // Otherwise a thread would unlock what another one has.
            std.debug.assert(self.forked);
            return;
        }
        const next = self.first orelse {
            self.holder = null;
            return;
        };
        self.remove(next);
        self.holder = next.thread;
        next.turn.set(sync.io());
    }

    /// Whether the current thread has the lock.
    pub fn isMine(self: *TurnLock) bool {
        self.open();
        defer self.close();
        return self.holder == &this_thread;
    }

    /// Access to the fields until `close`. Not for longer than a few
    /// instructions, because others may wait busily.
    pub fn open(self: *TurnLock) void {
        const process = currentProcess();
        self.guard.lock(process);
        if (self.process == process) return;
        // 0 before the first use.
        self.forked = self.process != 0;
        self.process = process;
        self.holder = null;
        self.first = null;
        self.last = null;
        self.users = 0;
    }

    pub fn close(self: *TurnLock) void {
        self.guard.unlock();
    }

    fn takeOrQueue(self: *TurnLock, waiter: *Waiter) bool {
        self.open();
        defer self.close();
        if (self.holder == null) {
            self.holder = waiter.thread;
            return true;
        }
        if (self.last) |last| last.next = waiter else self.first = waiter;
        self.last = waiter;
        return false;
    }

    fn remove(self: *TurnLock, waiter: *Waiter) void {
        var before: ?*Waiter = null;
        var link = &self.first;
        while (link.*) |found| : (link = &found.next) {
            if (found == waiter) {
                link.* = waiter.next;
                if (self.last == waiter) self.last = before;
                return;
            }
            before = found;
        }
    }
};

/// Like the lock in `id.zig`, it names the process of its holder, so a forked
/// child takes over one that was held by a thread of its parent.
const Guard = struct {
    holder: std.atomic.Value(usize) = .init(unlocked),

    const unlocked = 0;

    fn lock(self: *Guard, process: usize) void {
        while (true) {
            const seen = self.holder.load(.monotonic);
            if (seen != process and self.holder.cmpxchgWeak(seen, process, .acquire, .monotonic) == null) return;
            // The holder may wait for this processor.
            if (can_yield) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *Guard) void {
        self.holder.store(unlocked, .release);
    }

    const can_yield = switch (builtin.os.tag) {
        .linux, .windows => true,
        else => false,
    };
};

/// Never 0.
fn currentProcess() usize {
    return @truncate(fork_token.current()[0]);
}

fn queued(self: *TurnLock) usize {
    self.open();
    defer self.close();
    var count: usize = 0;
    var next = self.first;
    while (next) |waiter| : (next = waiter.next) count += 1;
    return count;
}

const Visitor = struct {
    turns: *TurnLock,
    order: *std.ArrayList(u8),
    name: u8,
    timeout_ms: ?u64 = null,
    got_it: bool = false,

    fn run(self: *Visitor) void {
        const scope = time_limit.start(self.timeout_ms orelse 60_000);
        defer scope.end();
        self.got_it = self.turns.lockInTime();
        if (!self.got_it) return;
        self.order.appendAssumeCapacity(self.name);
        self.turns.unlock();
    }
};

test "threads get the lock in the order in which they came" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var turns: TurnLock = .{};
    var buffer: [4]u8 = undefined;
    var order: std.ArrayList(u8) = .initBuffer(&buffer);
    // The second gives up, also when it is the last one in the queue.
    var visitors = [_]Visitor{
        .{ .turns = &turns, .order = &order, .name = 'a' },
        .{ .turns = &turns, .order = &order, .name = 'b', .timeout_ms = 1 },
        .{ .turns = &turns, .order = &order, .name = 'c' },
        .{ .turns = &turns, .order = &order, .name = 'd' },
    };
    turns.lock();
    try std.testing.expect(turns.isMine());
    var threads: [visitors.len]std.Thread = undefined;
    for (&threads, &visitors, [_]usize{ 1, 1, 2, 3 }) |*thread, *visitor, expected| {
        thread.* = try std.Thread.spawn(.{}, Visitor.run, .{visitor});
        if (visitor.name == 'b') thread.join();
        while (queued(&turns) < expected) _ = time_limit.sleep(std.time.ns_per_ms);
    }
    turns.unlock();
    try std.testing.expect(!turns.isMine());
    for (threads, &visitors) |thread, *visitor| if (visitor.name != 'b') thread.join();
    try std.testing.expectEqualStrings("acd", order.items);
    try std.testing.expect(!visitors[1].got_it);
}

test "a thread without a time limit does not wait for ever" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var turns: TurnLock = .{ .wait_ms = 1 };
    turns.lock();
    defer turns.unlock();
    const Other = struct {
        fn run(lock: *TurnLock, got_it: *bool) void {
            got_it.* = lock.lockInTime();
        }
    };
    var got_it = true;
    const other = try std.Thread.spawn(.{}, Other.run, .{ &turns, &got_it });
    other.join();
    try std.testing.expect(!got_it);
    try std.testing.expectEqual(0, queued(&turns));
}

test "a forked child does not wait for the threads of its parent" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    var turns: TurnLock = .{};
    // As if other threads used it, one of them also the guard.
    const other_thread: u8 = 0;
    var absent: TurnLock.Waiter = .{ .thread = &other_thread };
    turns.open();
    turns.users = 2;
    turns.holder = &other_thread;
    turns.first = &absent;
    turns.last = &absent;
    const pid = linux.fork();
    if (pid == 0) {
        turns.wait_ms = 1;
        // Twice, because the first unlock hands the lock on if the queue of
        // the parent is still there.
        for (0..2) |_| {
            if (!turns.lockInTime()) linux.exit_group(1);
            turns.unlock();
        }
        linux.exit_group(@intFromBool(turns.users != 0 or turns.isMine()));
    }
    turns.close();
    try std.testing.expectEqual(0, try exitStatus(pid));
}

fn exitStatus(pid: usize) !u32 {
    const linux = std.os.linux;
    try std.testing.expectEqual(.SUCCESS, linux.errno(pid));
    var status: u32 = undefined;
    try std.testing.expectEqual(pid, linux.waitpid(@intCast(pid), &status, 0));
    return status;
}

test "only the thread that has the lock may unlock it, except after fork" {
    if (builtin.os.tag != .linux or !std.debug.runtime_safety) return error.SkipZigTest;
    const linux = std.os.linux;
    // The failed assertion ends the process, so a child has to run into it.
    const pid = linux.fork();
    if (pid == 0) {
        _ = linux.close(2);
        _ = linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
        const other_thread: u8 = 0;
        var theirs: TurnLock = .{};
        theirs.open();
        theirs.holder = &other_thread;
        theirs.close();
        theirs.unlock();
        linux.exit_group(0);
    }
    try std.testing.expect(try exitStatus(pid) != 0);

    // A thread that had the lock when it called `fork` unlocks it there, too.
    var mine: TurnLock = .{};
    mine.lock();
    const holder = linux.fork();
    if (holder == 0) {
        mine.unlock();
        linux.exit_group(0);
    }
    mine.unlock();
    try std.testing.expectEqual(0, try exitStatus(holder));
}
