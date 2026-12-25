// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// A number that changes when the process forks.
//
// `fork` copies the state of every ID generator, so parent and child would
// create the same IDs. The generators mix this token into each ID.
//
// Linux clears a page marked MADV_WIPEONFORK in the child, which costs a few
// memory reads to check, works without libc and also sees raw system calls.
// Where that is missing (before Linux 4.14, macOS, the BSDs) the process ID
// is compared for each ID; `pthread_atfork` would be faster but needs libc
// and, on FreeBSD, silently does nothing without libthr.
//
// Comparing process IDs misses one case: a process that got the ID of an
// ancestor again, when no process between the two created an ID. It continues
// with the IDs of that ancestor.

const std = @import("std");
const builtin = @import("builtin");
const id = @import("id.zig");

const linux = std.os.linux;
/// `usize`, because 32-bit systems have no 64-bit atomics.
const Word = std.atomic.Value(usize);
const Words = [128 / @bitSizeOf(usize)]Word;

const can_fork = switch (builtin.os.tag) {
    .linux, .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => true,
    .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

const first_process = 1;

/// Either a page that the kernel clears on fork, or `pid_words`.
var source: std.atomic.Value(?*Words) = .init(null);
var pid_words: Words = @splat(.init(0));

/// Two numbers that stay the same until the process forks. The child's are
/// random and independent of each other: 128 bits, or where process IDs are
/// compared, 84 bits (40 on 32-bit systems) and the process ID. No 32 bits of
/// them that form a `usize` are all zero. Safe to call from any thread.
pub fn current() [2]u64 {
    if (!can_fork) return @splat(first_process);
    const words = source.load(.acquire) orelse install();
    if (words == &pid_words) return pidToken();
    var token: [words.len]usize = undefined;
    for (words, &token) |*word, *value| value.* = renewIfCleared(word);
    return @bitCast(token);
}

/// Threads may race here, and the first decides. Each word is settled on its
/// own, so all threads still see the same token.
fn renewIfCleared(word: *Word) usize {
    const seen = word.load(.monotonic);
    if (seen != 0) return seen;
    const fresh = @max(randomWord(), 1);
    return word.cmpxchgStrong(0, fresh, .monotonic, .monotonic) orelse fresh;
}

fn randomWord() usize {
    return @truncate(id.csprngU64());
}

fn install() *Words {
    const page = if (builtin.os.tag == .linux) mapWipedPage() else null;
    const chosen = page orelse &pid_words;
    const winner = source.cmpxchgStrong(null, chosen, .acq_rel, .acquire) orelse return chosen;
    if (page) |unused| _ = linux.munmap(@ptrCast(unused), std.heap.page_size_min);
    return winner.?;
}

fn mapWipedPage() ?*Words {
    const len = std.heap.page_size_min;
    const address = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (linux.errno(address) != .SUCCESS) return null;
    const page: [*]u8 = @ptrFromInt(address);
    const wiped = linux.errno(linux.madvise(page, len, linux.MADV.WIPEONFORK)) == .SUCCESS;
    // Emulators such as QEMU may accept any advice and ignore it.
    const ignored = linux.errno(linux.madvise(page, len, std.math.maxInt(u32))) == .SUCCESS;
    if (!wiped or ignored) {
        _ = linux.munmap(page, len);
        return null;
    }
    const words: *Words = @ptrCast(@alignCast(page));
    words.* = @splat(.init(first_process));
    return words;
}

/// Process IDs on the supported systems fit in 22 bits. The other bits are
/// random, so that a reused process ID does not bring back an old token.
const pid_mask: usize = (1 << 22) - 1;

fn pidToken() [2]u64 {
    const pid = processId() & pid_mask;
    var token: [pid_words.len]usize = undefined;
    for (&pid_words, &token) |*word, *value| value.* = renewIfForeign(word, pid);
    return @bitCast(token);
}

fn renewIfForeign(word: *Word, pid: usize) usize {
    var seen = word.load(.monotonic);
    if (isFrom(pid, seen)) return seen;
    const fresh = (randomWord() & ~pid_mask) | pid;
    while (!isFrom(pid, seen)) {
        seen = word.cmpxchgWeak(seen, fresh, .monotonic, .monotonic) orelse return fresh;
    }
    return seen;
}

fn isFrom(pid: usize, word: usize) bool {
    return word != 0 and word & pid_mask == pid;
}

/// 0 on systems without process IDs.
pub fn processId() usize {
    return switch (builtin.os.tag) {
        .linux => @intCast(linux.getpid()),
        .windows => std.os.windows.GetCurrentProcessId(),
        else => if (can_fork) @intCast(std.c.getpid()) else 0,
    };
}

test "the token is stable within a process" {
    try std.testing.expectEqual(current(), current());
}

test "the token of a forked child differs in every word" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    inline for (.{ current, pidToken }) |tokenFn| {
        const before = tokenFn();
        try std.testing.expectEqual(before, tokenFn());

        const pid = linux.fork();
        try std.testing.expectEqual(.SUCCESS, linux.errno(pid));
        if (pid == 0) {
            const child = tokenFn();
            const stable = std.meta.eql(child, tokenFn());
            var changed = true;
            for (@as([pid_words.len]usize, @bitCast(before)), @as([pid_words.len]usize, @bitCast(child))) |old, new| {
                if (old == new) changed = false;
            }
            linux.exit_group(@intFromBool(!stable or !changed));
        }
        try expectSuccess(pid);
    }
}

fn expectSuccess(pid: usize) !void {
    var status: u32 = undefined;
    try std.testing.expectEqual(pid, linux.waitpid(@intCast(pid), &status, 0));
    try std.testing.expectEqual(@as(u32, 0), status);
}
