// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// ENG-8119: a program without libc may replace the `std.Io.Threaded` in which
// Zig's startup code recorded the environment. The replacement knows no
// environment, and `resolve` must say so instead of reporting an empty one.
//
// A program of its own, because the override has to sit in the root module.
// `build.zig` sets OTEL_SERVICE_NAME; a non-zero exit code is a failure.

const std = @import("std");
const builtin = @import("builtin");
const otel = @import("otel");

var threaded: std.Io.Threaded = .init_single_threaded;
pub const std_options_debug_threaded_io: ?*std.Io.Threaded = &threaded;

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    var cfg = try otel.sdk.config.resolve(allocator, null);
    defer cfg.deinit(allocator);
    try std.testing.expectEqualStrings("eng-8119-service", cfg.service_name);

    // With libc, or on Windows, the environment does not come from here.
    if (builtin.link_libc or builtin.os.tag != .linux) return;
    threaded = .init(allocator, .{});
    try std.testing.expectError(error.EnvironmentUnavailable, otel.sdk.config.resolve(allocator, null));
}
