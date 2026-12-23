// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// Snapshot of the live process environment for callers that were not handed
// one.
//
// Zig 0.16 passes the environment to `main` and removed the global accessors.
// Where a library can still find it depends on the target:
//
//   - Windows, and WASI without libc: std queries the OS (`Block.global`).
//   - Any target with libc (always the case on macOS): the `environ` symbol.
//   - Linux without libc: Zig's startup code records the block it received
//     from the kernel in `std.Options.debug_threaded_io`.
//
// Without libc and without Zig's startup code (a library or object linked
// into a foreign program, or a custom `_start`), nothing records the block.
// That case returns `error.EnvironmentUnavailable` rather than an empty map,
// which would look like "no OTEL_* variables set".

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");

const Environ = std.process.Environ;

pub const CaptureError = Environ.CreateMapError || error{EnvironmentUnavailable};

/// Copy the process environment into a map owned by the caller.
pub fn capture(allocator: std.mem.Allocator) CaptureError!Environ.Map {
    if (comptime !targetHasEnvironment()) return error.EnvironmentUnavailable;
    return Environ.createMap(.{ .block = try processBlock() }, allocator);
}

fn targetHasEnvironment() bool {
    return switch (builtin.os.tag) {
        .freestanding, .other => false,
        else => true,
    };
}

fn processBlock() error{EnvironmentUnavailable}!Environ.Block {
    if (comptime @hasDecl(Environ.Block, "global")) return .global;
    if (comptime builtin.link_libc) return libcBlock();
    if (comptime builtin.output_mode != .Exe or @hasDecl(root, "_start")) {
        return error.EnvironmentUnavailable;
    }
    const threaded = std.Options.debug_threaded_io orelse return error.EnvironmentUnavailable;
    return threaded.environ.process_environ.block;
}

fn libcBlock() Environ.Block {
    // Declared here because `std.c.environ` is typed non-null, while
    // `clearenv(3)` sets the pointer to null.
    const environ = @extern(*const ?[*:null]const ?[*:0]const u8, .{ .name = "environ" });
    const entries = environ.* orelse return .empty;
    return .{ .slice = std.mem.span(entries) };
}

test "capture returns the environment the test runner received" {
    var expected = try std.testing.environ.createMap(std.testing.allocator);
    defer expected.deinit();
    var actual = try capture(std.testing.allocator);
    defer actual.deinit();

    try std.testing.expectEqual(expected.count(), actual.count());
    for (expected.keys(), expected.values()) |key, value| {
        try std.testing.expectEqualStrings(value, actual.get(key).?);
    }
}
