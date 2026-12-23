// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// A number that changes when the process forks.
//
// `fork` copies the state of every ID generator, so parent and child would
// create the same IDs. The generators mix this token into each ID.
//
// Linux clears a page marked MADV_WIPEONFORK in the child, which costs two
// memory reads to check, works without libc and also sees raw system calls.
// Where that is missing (before Linux 4.14, macOS, the BSDs) the process ID
// is compared for each ID; `pthread_atfork` would be faster but needs libc
// and, on FreeBSD, silently does nothing without libthr.

const std = @import("std");
const builtin = @import("builtin");
const id = @import("id.zig");

const linux = std.os.linux;
const Token = std.atomic.Value(usize);

const can_fork = switch (builtin.os.tag) {
    .linux, .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => true,
    .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};

const first_process: usize = 1;

/// Either a page that the kernel clears on fork, or `pid_token`.
var source: std.atomic.Value(?*Token) = .init(null);
var pid_token: Token = .init(0);

/// Stays the same until the process forks. Safe to call from any thread.
pub fn current() usize {
    if (!can_fork) return first_process;
    const token = source.load(.acquire) orelse install();
    if (token == &pid_token) return pidToken();
    const value = token.load(.monotonic);
    if (value != 0) return value;
    // Cleared by a fork. Threads may race here; the first one decides.
    const fresh = randomToken();
    return token.cmpxchgStrong(0, fresh, .monotonic, .monotonic) orelse fresh;
}

fn randomToken() usize {
    return @as(usize, @truncate(id.csprngU64())) | 1;
}

fn install() *Token {
    const page = if (builtin.os.tag == .linux) mapWipedPage() else null;
    const chosen = page orelse &pid_token;
    const winner = source.cmpxchgStrong(null, chosen, .acq_rel, .acquire) orelse return chosen;
    if (page) |unused| _ = linux.munmap(@ptrCast(unused), std.heap.page_size_min);
    return winner.?;
}

fn mapWipedPage() ?*Token {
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
    const token: *Token = @ptrCast(@alignCast(page));
    token.* = .init(first_process);
    return token;
}

/// Process IDs on the supported systems fit in 22 bits. The other bits are
/// random, so that a reused process ID does not bring back an old token.
const pid_mask: usize = (1 << 22) - 1;

fn pidToken() usize {
    const pid = processId() & pid_mask;
    var seen = pid_token.load(.monotonic);
    if (seen != 0 and seen & pid_mask == pid) return seen;
    const fresh = (randomToken() & ~pid_mask) | pid;
    while (seen == 0 or seen & pid_mask != pid) {
        seen = pid_token.cmpxchgWeak(seen, fresh, .monotonic, .monotonic) orelse return fresh;
    }
    return seen;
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

test "the process ID token changes in a forked child" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const before = pidToken();
    try std.testing.expectEqual(before, pidToken());

    const pid = linux.fork();
    try std.testing.expectEqual(.SUCCESS, linux.errno(pid));
    if (pid == 0) {
        const child = pidToken();
        linux.exit_group(@intFromBool(child == before or child != pidToken()));
    }
    var status: u32 = undefined;
    try std.testing.expectEqual(pid, linux.waitpid(@intCast(pid), &status, 0));
    try std.testing.expectEqual(@as(u32, 0), status);
}
