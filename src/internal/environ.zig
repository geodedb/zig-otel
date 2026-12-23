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
// into a foreign program, or a custom entry point), nothing records the block,
// and a program that replaces `std.Options.debug_threaded_io` discards it.
// Those cases return `error.EnvironmentUnavailable` rather than an empty map,
// which would look like "no OTEL_* variables set".
//
// With libc, `capture` walks the array `setenv` and `putenv` modify. No other
// thread may call those meanwhile; libc offers no lock to prevent it.

const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");

const Environ = std.process.Environ;

pub const CaptureError = Environ.CreateMapError || error{EnvironmentUnavailable};

/// Copy the process environment into a map owned by the caller.
pub fn capture(allocator: std.mem.Allocator) CaptureError!Environ.Map {
    if (comptime !targetHasEnvironment()) return error.EnvironmentUnavailable;
    const block = try processBlock();
    if (comptime @hasDecl(Environ.Block, "global")) return Environ.createMap(.{ .block = block }, allocator);
    return mapFromEntries(allocator, block.slice);
}

/// The value of `name`, or null when it is unset or empty. The OpenTelemetry
/// specification gives both the same meaning.
pub fn lookup(env_map: *const Environ.Map, name: []const u8) ?[]const u8 {
    const value = env_map.get(name) orelse return null;
    return if (value.len > 0) value else null;
}

/// `Environ.createMap` for entries that may not have the form `name=value`.
/// `execve` passes on any string, and std panics on one without a `=`.
fn mapFromEntries(allocator: std.mem.Allocator, entries: []const ?[*:0]const u8) std.mem.Allocator.Error!Environ.Map {
    var map = Environ.Map.init(allocator);
    errdefer map.deinit();
    for (entries) |entry| {
        const text = std.mem.span(entry orelse continue);
        const eq = std.mem.indexOfScalar(u8, text, '=') orelse continue;
        if (eq == 0) continue;
        try map.put(text[0..eq], text[eq + 1 ..]);
    }
    return map;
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
    return recordedBlock(threaded.environ.process_environ.block);
}

/// `Block.empty` is what `std.Io.Threaded` holds until startup code records
/// an environment. One that was recorded and has no entries is an empty slice
/// too, but points to the process's stack.
fn recordedBlock(block: Environ.Block) error{EnvironmentUnavailable}!Environ.Block {
    if (block.slice.ptr == Environ.Block.empty.slice.ptr) return error.EnvironmentUnavailable;
    return block;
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

test "entries without a name or a value separator are skipped" {
    const entries = [_]?[*:0]const u8{ "A=1", "novalue", "=noname", "", "B=x=y", "C=" };
    var map = try mapFromEntries(std.testing.allocator, &entries);
    defer map.deinit();
    try std.testing.expectEqual(3, map.count());
    try std.testing.expectEqualStrings("1", map.get("A").?);
    try std.testing.expectEqualStrings("x=y", map.get("B").?);
    try std.testing.expectEqualStrings("", map.get("C").?);
}

test "an empty environment is told apart from an unrecorded one" {
    if (comptime @hasDecl(Environ.Block, "global")) return error.SkipZigTest;
    try std.testing.expectError(error.EnvironmentUnavailable, recordedBlock(.empty));
    var none = [_:null]?[*:0]const u8{};
    const recorded = try recordedBlock(.{ .slice = &none });
    try std.testing.expectEqual(0, recorded.slice.len);
}
