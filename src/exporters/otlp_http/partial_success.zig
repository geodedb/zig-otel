// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// Reads from an accepted export how many of its items the collector rejected.
//
// The body of the response is an `Export{Trace,Metrics,Logs}ServiceResponse`,
// in the encoding of the request. All three have the same shape: field 1 is
// `partial_success`, and in it field 1 is the number of rejected spans, data
// points or log records. An exporter must not send them again.

const std = @import("std");

const json_names = [_][]const u8{ "rejectedSpans", "rejectedDataPoints", "rejectedLogRecords" };

/// The number of rejected items, 0 if `body` does not say. It may be cut off.
pub fn rejectedItems(allocator: std.mem.Allocator, encoding: enum { protobuf, json }, body: []const u8) u64 {
    const rejected = switch (encoding) {
        .protobuf => fromProtobuf(body),
        .json => fromJson(allocator, body),
    } catch return 0;
    return std.math.lossyCast(u64, rejected);
}

fn fromProtobuf(body: []const u8) !i64 {
    var response: std.Io.Reader = .fixed(body);
    while (try nextField(&response)) |field| {
        if (field.number != 1 or field.value != .bytes) continue;
        var partial: std.Io.Reader = .fixed(field.value.bytes);
        while (try nextField(&partial)) |inner| {
            if (inner.number == 1 and inner.value == .varint) return @bitCast(inner.value.varint);
        }
    }
    return 0;
}

const Field = struct {
    number: u64,
    value: union(enum) { varint: u64, bytes: []const u8, fixed },
};

fn nextField(reader: *std.Io.Reader) !?Field {
    if (reader.bufferedLen() == 0) return null;
    const tag = try reader.takeLeb128(u64);
    return .{ .number = tag >> 3, .value = switch (tag & 7) {
        0 => .{ .varint = try reader.takeLeb128(u64) },
        1 => fixed: {
            _ = try reader.take(8);
            break :fixed .fixed;
        },
        2 => bytes: {
            const len = try reader.takeLeb128(u64);
            break :bytes .{ .bytes = try reader.take(@min(len, reader.bufferedLen())) };
        },
        5 => fixed: {
            _ = try reader.take(4);
            break :fixed .fixed;
        },
        else => return error.InvalidWireType,
    } };
}

fn fromJson(allocator: std.mem.Allocator, body: []const u8) !i64 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return 0;
    const partial = parsed.value.object.get("partialSuccess") orelse return 0;
    if (partial != .object) return 0;
    for (json_names) |name| switch (partial.object.get(name) orelse continue) {
        .integer => |count| return count,
        // How JSON encodes an int64 of protobuf.
        .string => |digits| return std.fmt.parseInt(i64, digits, 10),
        else => return 0,
    };
    return 0;
}

test "rejected items of a protobuf response" {
    const cases = [_]struct { []const u8, u64 }{
        .{ "", 0 },
        .{ "\x0a\x00", 0 },
        .{ "\x0a\x02\x08\x05", 5 },
        .{ "\x0a\x03\x08\xac\x02", 300 },
        // The message comes first, and there are fields of a later version.
        .{ "\x12\x01x\x0a\x0d\x12\x02no\x1d\x00\x00\x00\x00\x20\x01\x08\x07", 7 },
        // Only a warning.
        .{ "\x0a\x04\x12\x02hm", 0 },
        // Cut off after the number, or within it.
        .{ "\x0a\x7f\x08\x05\x12\x70abc", 5 },
        .{ "\x0a\x7f\x08\xac", 0 },
        // Negative, and not protobuf at all.
        .{ "\x0a\x0b\x08\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01", 0 },
        .{ "\x0a\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff", 0 },
        .{ "<html>", 0 },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], rejectedItems(std.testing.allocator, .protobuf, case[0]));
}

test "rejected items of a JSON response" {
    const cases = [_]struct { []const u8, u64 }{
        .{ "", 0 },
        .{ "{}", 0 },
        .{ "{\"partialSuccess\":{}}", 0 },
        .{ "{\"partialSuccess\":null}", 0 },
        .{ "{\"partialSuccess\":{\"rejectedSpans\":\"5\",\"errorMessage\":\"no\"}}", 5 },
        .{ "{\"partialSuccess\":{\"rejectedDataPoints\":6}}", 6 },
        .{ "{\"partialSuccess\":{\"rejectedLogRecords\":\"7\"}}", 7 },
        .{ "{\"partialSuccess\":{\"rejectedSpans\":\"-1\"}}", 0 },
        .{ "{\"partialSuccess\":{\"rejectedSpans\":\"x\"}}", 0 },
        .{ "{\"partialSuccess\":{\"rejectedSpans\":\"5\"", 0 },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], rejectedItems(std.testing.allocator, .json, case[0]));
}
