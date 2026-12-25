// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// ENG-8173: two threads change a variable without a lock, on purpose.
// `zig build test -Dtsan=true` fails unless ThreadSanitizer reports it, so
// that a sanitizer that checks nothing does not pass for one that found
// nothing.

const std = @import("std");
const racy_counter = @import("racy_counter");

pub fn main() !void {
    const thread = try std.Thread.spawn(.{}, racy_counter.increment, .{});
    racy_counter.increment();
    thread.join();
    std.debug.print("count: {d}\n", .{racy_counter.count});
}
