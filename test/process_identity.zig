// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// ENG-8142: processes started one after the other must not repeat trace or
// span IDs. Without arguments this program starts itself twice with `child`,
// which prints the first IDs and the time, and compares the output.

const std = @import("std");
const otel = @import("otel");

const id = otel.internal.id;
const trace_hex_len = 32;
const span_hex_len = 16;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 1 and std.mem.eql(u8, args[1], "child")) return printIdentity(init.io);

    const first = try runChild(init);
    const second = try runChild(init);
    std.debug.print("first:  {s}\nsecond: {s}\n", .{ first, second });
    try expectDistinct(first, second);
}

fn printIdentity(io: std.Io) !void {
    var random = id.Random.initFromCsprng();
    const generator = random.generator();
    var buffer: [128]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    try stdout.interface.print("{s} {s} {d}", .{
        generator.nextTraceId().toHex(),
        generator.nextSpanId().toHex(),
        otel.internal.clock.unixNanoNow(),
    });
    try stdout.interface.flush();
}

fn runChild(init: std.process.Init) ![]const u8 {
    const allocator = init.arena.allocator();
    const path = try std.process.executablePathAlloc(init.io, allocator);
    const result = try std.process.run(allocator, init.io, .{ .argv = &.{ path, "child" } });
    switch (result.term) {
        .exited => |code| if (code != 0) return error.ChildFailed,
        else => return error.ChildFailed,
    }
    return result.stdout;
}

fn expectDistinct(first: []const u8, second: []const u8) !void {
    const a = try parse(first);
    const b = try parse(second);
    if (std.mem.eql(u8, &a.trace.bytes, &b.trace.bytes)) return error.RepeatedTraceId;
    if (std.mem.eql(u8, &a.span.bytes, &b.span.bytes)) return error.RepeatedSpanId;
    if (a.unix_nano == 0 or b.unix_nano <= a.unix_nano) return error.ClockDidNotAdvance;
}

const Identity = struct { trace: id.TraceId, span: id.SpanId, unix_nano: u64 };

fn parse(line: []const u8) !Identity {
    if (line.len <= trace_hex_len + span_hex_len + 2) return error.MalformedOutput;
    const identity: Identity = .{
        .trace = try id.TraceId.parseHex(line[0..trace_hex_len]),
        .span = try id.SpanId.parseHex(line[trace_hex_len + 1 ..][0..span_hex_len]),
        .unix_nano = try std.fmt.parseInt(u64, line[trace_hex_len + span_hex_len + 2 ..], 10),
    };
    if (!identity.trace.isValid() or !identity.span.isValid()) return error.InvalidId;
    return identity;
}
